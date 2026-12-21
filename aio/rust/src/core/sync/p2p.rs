use crate::core::util::is_inside_root;
use anyhow::{anyhow, Result};
use iroh::{
    endpoint::presets, tls::CaTlsConfig, Endpoint, EndpointAddr, EndpointId, RelayMap, RelayMode,
    RelayUrl, SecretKey,
};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::io::SeekFrom;
use std::path::{Path, PathBuf};
use std::str::FromStr;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime};
use tokio::fs::{self, File, OpenOptions};
use tokio::io::{AsyncReadExt, AsyncSeekExt, AsyncWriteExt};
use tokio::sync::{Mutex as AsyncMutex, Notify, RwLock};
use walkdir::WalkDir;

pub const AIO_SYNC_ALPN: &[u8] = b"aio/sync/1";
const STREAM_IDLE_TIMEOUT: Duration = Duration::from_secs(12);
const POOLED_HEADER_TIMEOUT: Duration = Duration::from_secs(6);
const DIRECT_UPGRADE_WAIT_MS: u64 = 750;
static NEXT_UPLOAD_SEQ: AtomicU64 = AtomicU64::new(1);

/// Long-lived per-peer QUIC connection pool so hole-punched P2P Direct paths
/// persist across transfers instead of resetting back to Relay on every file.
pub type PeerConnPool = Arc<AsyncMutex<HashMap<EndpointId, iroh::endpoint::Connection>>>;

pub fn new_conn_pool() -> PeerConnPool {
    Arc::new(AsyncMutex::new(HashMap::new()))
}

pub async fn clear_conn_pool(pool: &PeerConnPool) {
    let mut guard = pool.lock().await;
    for (_, conn) in guard.drain() {
        conn.close(0u32.into(), b"net_change");
    }
}

pub async fn evict_peer_conn(pool: &PeerConnPool, peer_id: &EndpointId) {
    let mut guard = pool.lock().await;
    if let Some(conn) = guard.remove(peer_id) {
        conn.close(0u32.into(), b"stale_evict");
    }
}

/// Ensures `EndpointAddr` always carries a relay URL fallback if the peer's published
/// address omitted one (e.g. registered before initial relay handshake finished or after Doze).
pub fn ensure_relay_url(addr: EndpointAddr, fallback_relay_url: Option<&str>) -> EndpointAddr {
    if addr.relay_urls().next().is_some() {
        return addr;
    }
    if let Some(raw) = fallback_relay_url {
        if let Ok(relay_url) = RelayUrl::from_str(raw.trim()) {
            return addr.with_relay_url(relay_url);
        }
    }
    addr
}

#[derive(Debug, Clone)]
pub enum UploadEvent {
    Started {
        transfer_id: String,
        remote_node_id: String,
        rel_path: String,
        total_bytes: u64,
        resumed_offset: u64,
        route_kind: String,
    },
    Progress {
        transfer_id: String,
        sent_bytes: u64,
        total_bytes: u64,
        speed_bps: u64,
        route_kind: String,
    },
    Finished {
        transfer_id: String,
        ok: bool,
        sent_bytes: u64,
        total_bytes: u64,
        route_kind: String,
        error: Option<String>,
    },
}

#[derive(Debug, Serialize, Deserialize)]
struct PullRequest {
    rel_path: String,
    is_dir: bool,
    sidecars: Vec<String>,
    /// Optional byte resume offset for single-file transfers (backward compatible).
    #[serde(default)]
    start_offset: u64,
    /// When true, stream ONLY `sidecars` (e.g. updated cover.* / ComicInfo.xml / .lrc)
    /// without retransmitting the main file or directory.
    #[serde(default)]
    sidecars_only: bool,
}

#[derive(Debug, Serialize, Deserialize)]
struct TransferFileMeta {
    rel_path: String,
    size: u64,
}

#[derive(Debug, Serialize, Deserialize)]
struct PullResponseHeader {
    ok: bool,
    error: Option<String>,
    files: Vec<TransferFileMeta>,
    /// Actual byte offset the sender resumed from on file 0 (0 = full transfer).
    #[serde(default)]
    resumed_offset: u64,
}

pub fn load_or_create_secret_key(hex_opt: Option<&str>) -> (SecretKey, String) {
    if let Some(hex_str) = hex_opt {
        if hex_str.len() == 64 {
            let mut bytes = [0u8; 32];
            let mut ok = true;
            for i in 0..32 {
                if let Ok(b) = u8::from_str_radix(&hex_str[i * 2..i * 2 + 2], 16) {
                    bytes[i] = b;
                } else {
                    ok = false;
                    break;
                }
            }
            if ok {
                let sk = SecretKey::from_bytes(&bytes);
                return (sk, hex_str.to_string());
            }
        }
    }
    let sk = SecretKey::generate();
    let hex: String = sk.to_bytes().iter().map(|b| format!("{:02x}", b)).collect();
    (sk, hex)
}

/// Accepts self-signed IP certificates ONLY for QAD (QUIC Address Discovery on UDP 7842)
/// on user-configured plain-HTTP self-hosted relays. Actual peer-to-peer sync connections
/// are independently authenticated by iroh's mutual Ed25519 QUIC keys + XChaCha20-Poly1305.
#[derive(Debug)]
struct QadSelfSignedVerifier {
    crypto_provider: Arc<rustls::crypto::CryptoProvider>,
}

impl rustls::client::danger::ServerCertVerifier for QadSelfSignedVerifier {
    fn verify_server_cert(
        &self,
        _end_entity: &rustls::pki_types::CertificateDer<'_>,
        _intermediates: &[rustls::pki_types::CertificateDer<'_>],
        _server_name: &rustls::pki_types::ServerName<'_>,
        _ocsp_response: &[u8],
        _now: rustls::pki_types::UnixTime,
    ) -> std::result::Result<rustls::client::danger::ServerCertVerified, rustls::Error> {
        Ok(rustls::client::danger::ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        _message: &[u8],
        _cert: &rustls::pki_types::CertificateDer<'_>,
        _dss: &rustls::DigitallySignedStruct,
    ) -> std::result::Result<rustls::client::danger::HandshakeSignatureValid, rustls::Error> {
        Ok(rustls::client::danger::HandshakeSignatureValid::assertion())
    }

    fn verify_tls13_signature(
        &self,
        _message: &[u8],
        _cert: &rustls::pki_types::CertificateDer<'_>,
        _dss: &rustls::DigitallySignedStruct,
    ) -> std::result::Result<rustls::client::danger::HandshakeSignatureValid, rustls::Error> {
        Ok(rustls::client::danger::HandshakeSignatureValid::assertion())
    }

    fn supported_verify_schemes(&self) -> Vec<rustls::SignatureScheme> {
        self.crypto_provider
            .signature_verification_algorithms
            .supported_schemes()
    }
}

pub async fn bind_iroh_endpoint(secret_key: SecretKey, relay_url_str: &str) -> Result<Endpoint> {
    let relay_url = RelayUrl::from_str(relay_url_str)
        .map_err(|e| anyhow!("中继地址无效 ({}): {}", relay_url_str, e))?;
    let relay_map = RelayMap::from(relay_url);

    let mut builder = Endpoint::builder(presets::Minimal)
        .secret_key(secret_key)
        .alpns(vec![AIO_SYNC_ALPN.to_vec()])
        .relay_mode(RelayMode::Custom(relay_map));

    if relay_url_str.trim().to_ascii_lowercase().starts_with("http://") {
        builder = builder.ca_tls_config(CaTlsConfig::custom_server_cert_verifier(Arc::new(
            |crypto_provider| Ok(Arc::new(QadSelfSignedVerifier { crypto_provider })),
        )));
    }

    let endpoint = builder
        .bind()
        .await
        .map_err(|e| anyhow!("绑定 iroh P2P 端点失败: {}", e))?;

    // Return immediately after local socket bind (~5-15ms) instead of blocking up to 4s on
    // relay/QAD discovery. `register_self_on_server` attaches our relay URL via `ensure_relay_url`
    // immediately, and `endpoint.watch_addr()` publishes public NAT/direct addresses asynchronously.
    Ok(endpoint)
}

async fn wait_for_direct_upgrade(conn: &iroh::endpoint::Connection, max_wait: Duration) {
    if detect_route_kind(conn) == "direct" {
        return;
    }
    let deadline = Instant::now() + max_wait;
    while Instant::now() < deadline {
        tokio::time::sleep(Duration::from_millis(35)).await;
        if conn.close_reason().is_some() || detect_route_kind(conn) == "direct" {
            return;
        }
    }
}

async fn get_or_connect_peer_ex(
    endpoint: &Endpoint,
    pool: &PeerConnPool,
    peer_addr: EndpointAddr,
    wait_direct: bool,
    force_fresh: bool,
) -> Result<(iroh::endpoint::Connection, bool)> {
    let peer_id = peer_addr.id;
    {
        let mut guard = pool.lock().await;
        if force_fresh {
            if let Some(old) = guard.remove(&peer_id) {
                old.close(0u32.into(), b"force_fresh");
            }
        } else if let Some(existing) = guard.get(&peer_id) {
            if existing.close_reason().is_none() {
                return Ok((existing.clone(), true));
            }
            guard.remove(&peer_id);
        }
    }

    let conn = tokio::time::timeout(
        Duration::from_secs(12),
        endpoint.connect(peer_addr, AIO_SYNC_ALPN),
    )
    .await
    .map_err(|_| anyhow!("连接对端超时"))?
    .map_err(|e| anyhow!("P2P/中继连接失败: {}", e))?;

    if wait_direct {
        wait_for_direct_upgrade(&conn, Duration::from_millis(DIRECT_UPGRADE_WAIT_MS)).await;
    }

    {
        let mut guard = pool.lock().await;
        guard.insert(peer_id, conn.clone());
    }
    Ok((conn, false))
}

async fn open_pull_stream_once(
    conn: &iroh::endpoint::Connection,
    req: &PullRequest,
    header_timeout: Duration,
) -> Result<(iroh::endpoint::RecvStream, PullResponseHeader)> {
    let (mut send, mut recv) = tokio::time::timeout(header_timeout, conn.open_bi())
        .await
        .map_err(|_| anyhow!("建立传输通道超时"))??;

    tokio::time::timeout(header_timeout, write_frame_json(&mut send, req))
        .await
        .map_err(|_| anyhow!("发送同步请求超时"))??;
    send.finish()?;

    let resp: PullResponseHeader = tokio::time::timeout(header_timeout, read_frame_json(&mut recv))
        .await
        .map_err(|_| anyhow!("等待对端响应超时"))??;

    Ok((recv, resp))
}

/// Opens a pull bi-stream and reads the response header, transparently evicting and replacing
/// half-open zombie QUIC connections from `conn_pool` (where `open_bi` + `write` succeed locally
/// in 0ms but `read_frame_json` hangs because the remote NAT/relay socket died).
async fn open_pull_stream_with_retry(
    endpoint: &Endpoint,
    conn_pool: &PeerConnPool,
    peer_addr: EndpointAddr,
    req: &PullRequest,
) -> Result<(iroh::endpoint::Connection, iroh::endpoint::RecvStream, PullResponseHeader)> {
    let peer_id = peer_addr.id;
    let (conn, was_pooled) =
        get_or_connect_peer_ex(endpoint, conn_pool, peer_addr.clone(), true, false).await?;
    let first_timeout = if was_pooled {
        POOLED_HEADER_TIMEOUT
    } else {
        STREAM_IDLE_TIMEOUT
    };

    match open_pull_stream_once(&conn, req, first_timeout).await {
        Ok((recv, resp)) => Ok((conn, recv, resp)),
        Err(first_err) => {
            evict_peer_conn(conn_pool, &peer_id).await;
            if !was_pooled {
                return Err(first_err);
            }
            // Pooled connection was half-open/stale: transparently redial once on a fresh QUIC conn!
            let (fresh_conn, _) =
                get_or_connect_peer_ex(endpoint, conn_pool, peer_addr, true, true).await?;
            match open_pull_stream_once(&fresh_conn, req, STREAM_IDLE_TIMEOUT).await {
                Ok((recv, resp)) => Ok((fresh_conn, recv, resp)),
                Err(e) => {
                    evict_peer_conn(conn_pool, &peer_id).await;
                    Err(e)
                }
            }
        }
    }
}

/// Quietly establishes and holds a QUIC connection to an online peer in the background
/// so UDP hole-punching upgrades to Direct P2P before actual file transfers start.
pub async fn prewarm_peer(
    endpoint: Endpoint,
    pool: PeerConnPool,
    peer_addr_json: String,
    fallback_relay_url: Option<String>,
) {
    let Ok(parsed_addr) = serde_json::from_str::<EndpointAddr>(&peer_addr_json) else {
        return;
    };
    let peer_addr = ensure_relay_url(parsed_addr, fallback_relay_url.as_deref());
    let peer_id = peer_addr.id;
    {
        let guard = pool.lock().await;
        if let Some(existing) = guard.get(&peer_id) {
            if existing.close_reason().is_none() {
                return;
            }
        }
    }
    if let Ok((conn, _)) = get_or_connect_peer_ex(&endpoint, &pool, peer_addr, false, false).await {
        wait_for_direct_upgrade(&conn, Duration::from_secs(3)).await;
    }
}

/// Cleans up abandoned `.aio_tmp` partial transfer files older than 48 hours.
pub fn cleanup_stale_tmp(library_root: &Path) {
    let tmp_dir = library_root.join(".aio_tmp");
    let Ok(entries) = std::fs::read_dir(&tmp_dir) else {
        return;
    };
    let max_age = Duration::from_secs(48 * 3600);
    let now = SystemTime::now();
    for entry in entries.flatten() {
        let p = entry.path();
        let expired = entry
            .metadata()
            .and_then(|m| m.modified())
            .ok()
            .and_then(|mt| now.duration_since(mt).ok())
            .map(|age| age > max_age)
            .unwrap_or(false);
        if expired {
            if p.is_dir() {
                let _ = std::fs::remove_dir_all(&p);
            } else {
                let _ = std::fs::remove_file(&p);
            }
        }
    }
}

fn safe_join_rel(root: &Path, rel_path: &str) -> Result<PathBuf> {
    let mut path = root.to_path_buf();
    for seg in rel_path.replace('\\', "/").split('/') {
        if seg.is_empty() || seg == "." {
            continue;
        }
        if seg == ".." || seg.contains(':') {
            return Err(anyhow!("非法路径段: {}", seg));
        }
        path.push(seg);
    }
    Ok(path)
}

pub fn spawn_accept_loop(
    endpoint: Endpoint,
    library_root: PathBuf,
    trusted_peers: Arc<RwLock<HashSet<String>>>,
    refresh_notify: Option<Arc<Notify>>,
    on_upload: Arc<dyn Fn(UploadEvent) + Send + Sync>,
) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        while let Some(incoming) = endpoint.accept().await {
            let root = library_root.clone();
            let peers = trusted_peers.clone();
            let notify = refresh_notify.clone();
            let upload_cb = on_upload.clone();
            tokio::spawn(async move {
                let Ok(conn) = incoming.await else { return };
                let remote_id = conn.remote_id().to_string();
                let mut is_trusted = peers.read().await.contains(&remote_id);
                if !is_trusted {
                    // Newly paired device may connect before our WS triggers a snapshot refresh.
                    if let Some(n) = &notify {
                        n.notify_one();
                    }
                    for _ in 0..8 {
                        tokio::time::sleep(Duration::from_millis(250)).await;
                        if peers.read().await.contains(&remote_id) {
                            is_trusted = true;
                            break;
                        }
                    }
                }
                if !is_trusted {
                    conn.close(1u32.into(), b"untrusted");
                    return;
                }
                while let Ok((mut send, mut recv)) = conn.accept_bi().await {
                    let root_clone = root.clone();
                    let conn_clone = conn.clone();
                    let remote_clone = remote_id.clone();
                    let cb_clone = upload_cb.clone();
                    tokio::spawn(async move {
                        let _ = handle_pull_stream(
                            &root_clone,
                            &conn_clone,
                            &remote_clone,
                            &mut send,
                            &mut recv,
                            cb_clone,
                        )
                        .await;
                    });
                }
            });
        }
    })
}

async fn write_frame_json<T: Serialize>(send: &mut iroh::endpoint::SendStream, val: &T) -> Result<()> {
    let bytes = serde_json::to_vec(val)?;
    let len = bytes.len() as u32;
    send.write_all(&len.to_be_bytes()).await?;
    send.write_all(&bytes).await?;
    Ok(())
}

async fn read_frame_json<T: for<'de> Deserialize<'de>>(
    recv: &mut iroh::endpoint::RecvStream,
) -> Result<T> {
    let mut len_buf = [0u8; 4];
    recv.read_exact(&mut len_buf).await?;
    let len = u32::from_be_bytes(len_buf) as usize;
    if len > 4 * 1024 * 1024 {
        return Err(anyhow!("控制帧过大"));
    }
    let mut buf = vec![0u8; len];
    recv.read_exact(&mut buf).await?;
    Ok(serde_json::from_slice(&buf)?)
}

async fn handle_pull_stream(
    library_root: &Path,
    conn: &iroh::endpoint::Connection,
    remote_node_id: &str,
    send: &mut iroh::endpoint::SendStream,
    recv: &mut iroh::endpoint::RecvStream,
    on_upload: Arc<dyn Fn(UploadEvent) + Send + Sync>,
) -> Result<()> {
    let req: PullRequest = tokio::time::timeout(STREAM_IDLE_TIMEOUT, read_frame_json(recv))
        .await
        .map_err(|_| anyhow!("等待请求超时"))??;
    let target = safe_join_rel(library_root, &req.rel_path)?;

    if !target.exists() || !is_inside_root(library_root, &target) {
        let _ = write_frame_json(
            send,
            &PullResponseHeader {
                ok: false,
                error: Some("文件不存在".to_string()),
                files: vec![],
                resumed_offset: 0,
            },
        )
        .await;
        let _ = send.finish();
        return Ok(());
    }

    let mut files_to_send: Vec<(PathBuf, String, u64)> = Vec::new();
    let mut seen_rels: HashSet<String> = HashSet::new();
    if !req.sidecars_only {
        if req.is_dir && target.is_dir() {
            for entry in WalkDir::new(&target).into_iter().flatten() {
                if entry.file_type().is_file() {
                    let p = entry.path().to_path_buf();
                    if let Ok(m) = std::fs::metadata(&p) {
                        let rel = crate::core::util::normalize_rel_path(library_root, &p);
                        if seen_rels.insert(rel.clone()) {
                            files_to_send.push((p, rel, m.len()));
                        }
                    }
                }
            }
        } else if target.is_file() {
            let m = std::fs::metadata(&target)?;
            seen_rels.insert(req.rel_path.clone());
            files_to_send.push((target.clone(), req.rel_path.clone(), m.len()));
        }
    }
    for sc_rel in &req.sidecars {
        if seen_rels.contains(sc_rel) {
            continue;
        }
        if let Ok(sc_path) = safe_join_rel(library_root, sc_rel) {
            if sc_path.is_file() && is_inside_root(library_root, &sc_path) {
                if let Ok(sm) = std::fs::metadata(&sc_path) {
                    seen_rels.insert(sc_rel.clone());
                    files_to_send.push((sc_path, sc_rel.clone(), sm.len()));
                }
            }
        }
    }

    let resumed_offset = if !req.is_dir
        && !req.sidecars_only
        && !files_to_send.is_empty()
        && req.start_offset > 0
        && req.start_offset < files_to_send[0].2
    {
        req.start_offset
    } else {
        0
    };

    let total_bytes: u64 = files_to_send.iter().map(|(_, _, sz)| *sz).sum();
    let header = PullResponseHeader {
        ok: true,
        error: None,
        files: files_to_send
            .iter()
            .map(|(_, rel, sz)| TransferFileMeta {
                rel_path: rel.clone(),
                size: *sz,
            })
            .collect(),
        resumed_offset,
    };
    write_frame_json(send, &header).await?;

    let seq = NEXT_UPLOAD_SEQ.fetch_add(1, Ordering::Relaxed);
    let transfer_id = format!("up_{}", seq);
    let mut sent_bytes: u64 = resumed_offset;
    let started_at = Instant::now();
    let mut last_emit = Instant::now();
    let mut last_emit_bytes: u64 = resumed_offset;
    let mut route_kind = detect_route_kind(conn);

    on_upload(UploadEvent::Started {
        transfer_id: transfer_id.clone(),
        remote_node_id: remote_node_id.to_string(),
        rel_path: req.rel_path.clone(),
        total_bytes,
        resumed_offset,
        route_kind: route_kind.clone(),
    });

    let send_res: Result<()> = async {
        let mut buf = vec![0u8; 64 * 1024];
        for (idx, (abs_p, _, _)) in files_to_send.into_iter().enumerate() {
            let mut f = File::open(&abs_p).await?;
            if idx == 0 && resumed_offset > 0 {
                f.seek(SeekFrom::Start(resumed_offset)).await?;
            }
            loop {
                let n = f.read(&mut buf).await?;
                if n == 0 {
                    break;
                }
                tokio::time::timeout(STREAM_IDLE_TIMEOUT, send.write_all(&buf[..n]))
                    .await
                    .map_err(|_| anyhow!("发送数据超时"))??;
                sent_bytes += n as u64;

                let dt = last_emit.elapsed();
                if dt >= Duration::from_millis(180) {
                    let delta_b = sent_bytes.saturating_sub(last_emit_bytes);
                    let dt_ms = dt.as_millis().max(1) as u64;
                    let instant_bps = delta_b.saturating_mul(1000) / dt_ms;
                    let new_bytes = sent_bytes.saturating_sub(resumed_offset);
                    let avg_ms = started_at.elapsed().as_millis().max(1) as u64;
                    let avg_bps = new_bytes.saturating_mul(1000) / avg_ms;
                    let smooth_bps = if instant_bps > 0 {
                        (instant_bps * 7 + avg_bps * 3) / 10
                    } else {
                        avg_bps
                    };
                    route_kind = detect_route_kind(conn);
                    on_upload(UploadEvent::Progress {
                        transfer_id: transfer_id.clone(),
                        sent_bytes,
                        total_bytes,
                        speed_bps: smooth_bps,
                        route_kind: route_kind.clone(),
                    });
                    last_emit = Instant::now();
                    last_emit_bytes = sent_bytes;
                }
            }
        }
        send.finish()?;
        Ok(())
    }
    .await;

    route_kind = detect_route_kind(conn);
    match send_res {
        Ok(()) => {
            on_upload(UploadEvent::Finished {
                transfer_id,
                ok: true,
                sent_bytes: total_bytes.max(sent_bytes),
                total_bytes,
                route_kind,
                error: None,
            });
            Ok(())
        }
        Err(e) => {
            on_upload(UploadEvent::Finished {
                transfer_id,
                ok: false,
                sent_bytes,
                total_bytes,
                route_kind,
                error: Some(e.to_string()),
            });
            Err(e)
        }
    }
}

fn detect_route_kind(conn: &iroh::endpoint::Connection) -> String {
    let paths = conn.paths();
    for p in paths.iter() {
        if p.is_selected() {
            if p.is_ip() {
                return "direct".to_string();
            } else if p.is_relay() {
                return "relay".to_string();
            }
        }
    }
    if paths.iter().any(|p| p.is_ip()) {
        "direct".to_string()
    } else if paths.iter().any(|p| p.is_relay()) {
        "relay".to_string()
    } else {
        String::new()
    }
}

fn make_stage_key(rel_path: &str, expected_blake3: &str) -> String {
    if expected_blake3.len() >= 16 {
        expected_blake3[..16].to_string()
    } else {
        let h = blake3::hash(rel_path.as_bytes()).to_hex();
        h[..16].to_string()
    }
}

async fn atomic_place_file(src: &Path, dest: &Path) -> Result<()> {
    if let Some(parent) = dest.parent() {
        fs::create_dir_all(parent).await?;
    }
    if dest.exists() {
        let _ = fs::remove_file(dest).await;
    }
    if fs::rename(src, dest).await.is_err() {
        fs::copy(src, dest).await?;
        let _ = fs::remove_file(src).await;
    }
    fs::metadata(dest)
        .await
        .map_err(|e| anyhow!("文件落盘校验失败: {}", e))?;
    Ok(())
}

pub async fn pull_item_from_peer<F>(
    endpoint: &Endpoint,
    conn_pool: &PeerConnPool,
    peer_addr_json: &str,
    fallback_relay_url: Option<&str>,
    library_root: &Path,
    rel_path: &str,
    expected_blake3: &str,
    is_dir: bool,
    sidecars: Vec<String>,
    mut on_progress: F,
) -> Result<String>
where
    F: FnMut(u64, u64, u64, &str),
{
    let parsed_addr: EndpointAddr = serde_json::from_str(peer_addr_json)
        .map_err(|e| anyhow!("解析对端 iroh 地址失败: {}", e))?;
    let peer_addr = ensure_relay_url(parsed_addr, fallback_relay_url);
    let peer_id = peer_addr.id;

    let tmp_root = library_root.join(".aio_tmp");
    fs::create_dir_all(&tmp_root).await?;
    let stage_key = make_stage_key(rel_path, expected_blake3);
    let primary_part = tmp_root.join(format!("{}.part", stage_key));

    // If a single-file partial download exists inside hidden `.aio_tmp/`, request byte-range resume
    let existing_part_len = if !is_dir && primary_part.is_file() {
        tokio::fs::metadata(&primary_part)
            .await
            .map(|m| m.len())
            .unwrap_or(0)
    } else {
        0
    };

    let pull_req = PullRequest {
        rel_path: rel_path.to_string(),
        is_dir,
        sidecars,
        start_offset: existing_part_len,
        sidecars_only: false,
    };

    // Reuse pooled live P2P connection, transparently evicting half-open zombie connections on failure
    let (conn, mut recv, resp) =
        open_pull_stream_with_retry(endpoint, conn_pool, peer_addr, &pull_req).await?;
    if !resp.ok || resp.files.is_empty() {
        return Err(anyhow!(
            "对端拒绝或未找到文件: {}",
            resp.error.unwrap_or_else(|| "对端返回空文件列表".to_string())
        ));
    }

    let total_bytes: u64 = resp.files.iter().map(|f| f.size).sum();
    let resumed_bytes: u64 = if !is_dir
        && !resp.files.is_empty()
        && resp.resumed_offset > 0
        && resp.resumed_offset <= existing_part_len
        && resp.resumed_offset < resp.files[0].size
    {
        resp.resumed_offset
    } else {
        0
    };

    let mut transferred_bytes: u64 = resumed_bytes;
    let started_at = Instant::now();
    let mut last_emit = Instant::now();
    let mut last_emit_bytes: u64 = resumed_bytes;
    let mut route_kind = detect_route_kind(&conn);
    on_progress(transferred_bytes, total_bytes, 0, &route_kind);

    let mut buf = vec![0u8; 64 * 1024];

    if is_dir {
        // Atomic folder staging inside `.aio_tmp/<stage_key>_dir/` so mid-transfer disconnects
        // NEVER leave broken half-chapters visible in Comics/ or Music/.
        let stage_dir = tmp_root.join(format!("{}_dir", stage_key));
        if stage_dir.exists() {
            let _ = fs::remove_dir_all(&stage_dir).await;
        }
        fs::create_dir_all(&stage_dir).await?;

        let mut staged_pairs: Vec<(PathBuf, PathBuf)> = Vec::with_capacity(resp.files.len());
        let dir_res: Result<()> = async {
            for meta in &resp.files {
                let final_dest = safe_join_rel(library_root, &meta.rel_path)?;
                let staged_file = safe_join_rel(&stage_dir, &meta.rel_path)?;
                if let Some(parent) = staged_file.parent() {
                    fs::create_dir_all(parent).await?;
                }
                let mut out_file = File::create(&staged_file).await?;
                let mut remaining = meta.size;
                while remaining > 0 {
                    let to_read = (remaining as usize).min(buf.len());
                    let read_res = tokio::time::timeout(
                        STREAM_IDLE_TIMEOUT,
                        recv.read(&mut buf[..to_read]),
                    )
                    .await
                    .map_err(|_| anyhow!("发送端断开或响应超时"))?;
                    let n = read_res?.ok_or_else(|| anyhow!("发送端中断连接"))?;
                    if n == 0 {
                        return Err(anyhow!("发送端提前中断"));
                    }
                    out_file.write_all(&buf[..n]).await?;
                    remaining -= n as u64;
                    transferred_bytes += n as u64;

                    let dt = last_emit.elapsed();
                    if dt >= Duration::from_millis(180) {
                        let delta_b = transferred_bytes.saturating_sub(last_emit_bytes);
                        let dt_ms = dt.as_millis().max(1) as u64;
                        let instant_bps = delta_b.saturating_mul(1000) / dt_ms;
                        let avg_ms = started_at.elapsed().as_millis().max(1) as u64;
                        let avg_bps = transferred_bytes.saturating_mul(1000) / avg_ms;
                        let smooth_bps = if instant_bps > 0 {
                            (instant_bps * 7 + avg_bps * 3) / 10
                        } else {
                            avg_bps
                        };
                        route_kind = detect_route_kind(&conn);
                        on_progress(transferred_bytes, total_bytes, smooth_bps, &route_kind);
                        last_emit = Instant::now();
                        last_emit_bytes = transferred_bytes;
                    }
                }
                out_file.flush().await?;
                drop(out_file);
                staged_pairs.push((staged_file, final_dest));
            }
            Ok(())
        }
        .await;

        if let Err(e) = dir_res {
            let _ = fs::remove_dir_all(&stage_dir).await;
            evict_peer_conn(conn_pool, &peer_id).await;
            return Err(e);
        }
        for (src, dst) in staged_pairs {
            atomic_place_file(&src, &dst).await?;
        }
        let _ = fs::remove_dir_all(&stage_dir).await;
    } else {
        // Single primary file (with byte-range resume in `.aio_tmp/<key>.part`) + optional sidecars
        let mut staged_sidecars: Vec<(PathBuf, PathBuf)> = Vec::new();

        for (idx, meta) in resp.files.iter().enumerate() {
            let dest = safe_join_rel(library_root, &meta.rel_path)?;
            let tmp = if idx == 0 {
                primary_part.clone()
            } else {
                tmp_root.join(format!("{}_sc_{}.part", stage_key, idx))
            };

            let mut hasher = blake3::Hasher::new();
            let mut out_file;
            let mut remaining;

            if idx == 0 && resumed_bytes > 0 {
                // Hash existing prefix into BLAKE3, then resume appending at exact offset
                let mut existing = File::open(&tmp).await?;
                let mut left_to_hash = resumed_bytes;
                while left_to_hash > 0 {
                    let take = (left_to_hash as usize).min(buf.len());
                    let n = existing.read(&mut buf[..take]).await?;
                    if n == 0 {
                        return Err(anyhow!("断点缓存文件读取异常"));
                    }
                    hasher.update(&buf[..n]);
                    left_to_hash -= n as u64;
                }
                drop(existing);

                out_file = OpenOptions::new().write(true).open(&tmp).await?;
                out_file.set_len(resumed_bytes).await?;
                out_file.seek(SeekFrom::Start(resumed_bytes)).await?;
                remaining = meta.size.saturating_sub(resumed_bytes);
            } else {
                out_file = File::create(&tmp).await?;
                remaining = meta.size;
            }

            let stream_res: Result<()> = async {
                while remaining > 0 {
                    let to_read = (remaining as usize).min(buf.len());
                    let read_res = tokio::time::timeout(
                        STREAM_IDLE_TIMEOUT,
                        recv.read(&mut buf[..to_read]),
                    )
                    .await
                    .map_err(|_| anyhow!("发送端断开或响应超时"))?;
                    let n = read_res?.ok_or_else(|| anyhow!("发送端中断连接"))?;
                    if n == 0 {
                        return Err(anyhow!("发送端提前中断"));
                    }
                    out_file.write_all(&buf[..n]).await?;
                    if idx == 0 {
                        hasher.update(&buf[..n]);
                    }
                    remaining -= n as u64;
                    transferred_bytes += n as u64;

                    let dt = last_emit.elapsed();
                    if dt >= Duration::from_millis(180) {
                        let delta_b = transferred_bytes.saturating_sub(last_emit_bytes);
                        let dt_ms = dt.as_millis().max(1) as u64;
                        let instant_bps = delta_b.saturating_mul(1000) / dt_ms;
                        let new_bytes = transferred_bytes.saturating_sub(resumed_bytes);
                        let avg_ms = started_at.elapsed().as_millis().max(1) as u64;
                        let avg_bps = new_bytes.saturating_mul(1000) / avg_ms;
                        let smooth_bps = if instant_bps > 0 {
                            (instant_bps * 7 + avg_bps * 3) / 10
                        } else {
                            avg_bps
                        };
                        route_kind = detect_route_kind(&conn);
                        on_progress(transferred_bytes, total_bytes, smooth_bps, &route_kind);
                        last_emit = Instant::now();
                        last_emit_bytes = transferred_bytes;
                    }
                }
                Ok(())
            }
            .await;

            let _ = out_file.flush().await;
            drop(out_file);

            if let Err(e) = stream_res {
                // Keep primary `.part` inside hidden `.aio_tmp/` for seamless byte-range resume!
                // Remove incomplete sidecar temp files cleanly and evict the dead QUIC connection.
                if idx > 0 {
                    let _ = fs::remove_file(&tmp).await;
                }
                for (sc_tmp, _) in staged_sidecars {
                    let _ = fs::remove_file(&sc_tmp).await;
                }
                evict_peer_conn(conn_pool, &peer_id).await;
                return Err(e);
            }

            if idx == 0 {
                if !expected_blake3.is_empty() {
                    let actual = hasher.finalize().to_hex().to_string();
                    if actual != expected_blake3 {
                        let _ = fs::remove_file(&tmp).await;
                        return Err(anyhow!("BLAKE3 完整性校验不匹配，已丢弃损坏缓存"));
                    }
                }
                atomic_place_file(&tmp, &dest).await?;
            } else {
                staged_sidecars.push((tmp, dest));
            }
        }

        for (src, dst) in staged_sidecars {
            atomic_place_file(&src, &dst).await?;
        }
    }

    let elapsed_ms = started_at.elapsed().as_millis().max(1) as u64;
    let new_bytes = transferred_bytes.saturating_sub(resumed_bytes);
    let final_bps = new_bytes.saturating_mul(1000) / elapsed_ms;
    route_kind = detect_route_kind(&conn);
    on_progress(total_bytes, total_bytes, final_bps, &route_kind);

    // Keep the live QUIC connection pooled so the hole-punched P2P Direct path
    // stays warm across subsequent files and sync cycles!
    Ok(route_kind)
}

/// Incrementally pulls ONLY updated sidecar files (`cover.*`, `ComicInfo.xml`, `.lrc`) from a peer
/// without retransmitting the large primary `.cbz` / `.epub` / `.flac` file, verifying the combined
/// sidecar BLAKE3 digest before atomically placing them on disk.
#[allow(clippy::too_many_arguments)]
pub async fn pull_sidecars_from_peer<F>(
    endpoint: &Endpoint,
    conn_pool: &PeerConnPool,
    peer_addr_json: &str,
    fallback_relay_url: Option<&str>,
    library_root: &Path,
    rel_path: &str,
    sidecars: Vec<String>,
    expected_sidecars_hash: &str,
    mut on_progress: F,
) -> Result<String>
where
    F: FnMut(u64, u64, u64, &str),
{
    if sidecars.is_empty() {
        return Ok(String::new());
    }
    let parsed_addr: EndpointAddr = serde_json::from_str(peer_addr_json)
        .map_err(|e| anyhow!("解析对端 iroh 地址失败: {}", e))?;
    let peer_addr = ensure_relay_url(parsed_addr, fallback_relay_url);
    let peer_id = peer_addr.id;

    let tmp_root = library_root.join(".aio_tmp");
    fs::create_dir_all(&tmp_root).await?;
    let stage_key = make_stage_key(rel_path, expected_sidecars_hash);

    let pull_req = PullRequest {
        rel_path: rel_path.to_string(),
        is_dir: false,
        sidecars: sidecars.clone(),
        start_offset: 0,
        sidecars_only: true,
    };

    let (conn, mut recv, resp) =
        open_pull_stream_with_retry(endpoint, conn_pool, peer_addr, &pull_req).await?;
    if !resp.ok || resp.files.is_empty() {
        return Err(anyhow!(
            "对端未提供附属文件: {}",
            resp.error.unwrap_or_else(|| "空文件列表".to_string())
        ));
    }

    let total_bytes: u64 = resp.files.iter().map(|f| f.size).sum();
    let mut transferred_bytes: u64 = 0;
    let started_at = Instant::now();
    let mut route_kind = detect_route_kind(&conn);
    on_progress(0, total_bytes, 0, &route_kind);

    let mut buf = vec![0u8; 64 * 1024];
    let mut staged: Vec<(String, PathBuf, PathBuf)> = Vec::with_capacity(resp.files.len());

    let stream_res: Result<()> = async {
        for (idx, meta) in resp.files.iter().enumerate() {
            let dest = safe_join_rel(library_root, &meta.rel_path)?;
            let tmp = tmp_root.join(format!("{}_inc_sc_{}.part", stage_key, idx));
            let mut out_file = File::create(&tmp).await?;
            let mut remaining = meta.size;
            while remaining > 0 {
                let to_read = (remaining as usize).min(buf.len());
                let read_res = tokio::time::timeout(
                    STREAM_IDLE_TIMEOUT,
                    recv.read(&mut buf[..to_read]),
                )
                .await
                .map_err(|_| anyhow!("发送端断开或响应超时"))?;
                let n = read_res?.ok_or_else(|| anyhow!("发送端中断连接"))?;
                if n == 0 {
                    return Err(anyhow!("发送端提前中断"));
                }
                out_file.write_all(&buf[..n]).await?;
                remaining -= n as u64;
                transferred_bytes += n as u64;
            }
            out_file.flush().await?;
            drop(out_file);
            staged.push((meta.rel_path.replace('\\', "/"), tmp, dest));
        }
        Ok(())
    }
    .await;

    if let Err(e) = stream_res {
        for (_, tmp, _) in &staged {
            let _ = fs::remove_file(tmp).await;
        }
        evict_peer_conn(conn_pool, &peer_id).await;
        return Err(e);
    }

    // Verify combined sidecar BLAKE3 so stale peers NEVER overwrite newer local covers/metadata
    if !expected_sidecars_hash.is_empty() {
        let mut sorted: Vec<(String, PathBuf)> = staged
            .iter()
            .map(|(rel, tmp, _)| (rel.clone(), tmp.clone()))
            .collect();
        sorted.sort_by(|a, b| a.0.cmp(&b.0));
        let mut hasher = blake3::Hasher::new();
        for (rel, tmp) in &sorted {
            hasher.update(rel.as_bytes());
            hasher.update(b"\0");
            if let Ok(data) = std::fs::read(tmp) {
                hasher.update(&data);
            }
            hasher.update(b"\n");
        }
        let actual = hasher.finalize().to_hex().to_string();
        if actual != expected_sidecars_hash {
            for (_, tmp, _) in &staged {
                let _ = fs::remove_file(tmp).await;
            }
            return Err(anyhow!("BLAKE3 附属文件校验不匹配（对端版本较旧）"));
        }
    }

    for (_, tmp, dest) in staged {
        atomic_place_file(&tmp, &dest).await?;
    }

    let elapsed_ms = started_at.elapsed().as_millis().max(1) as u64;
    let final_bps = transferred_bytes.saturating_mul(1000) / elapsed_ms;
    route_kind = detect_route_kind(&conn);
    on_progress(total_bytes, total_bytes, final_bps, &route_kind);
    Ok(route_kind)
}

/// Pulls a single file (`remote_rel_path` inside peer's library root, e.g. `.aio-transfer/outbox/<id>.blob`)
/// directly to an explicit local `final_dest` path (e.g. `Library/Inbox/<safe_name>`),
/// reusing pooled P2P Direct / Relay QUIC connections, byte-range resume, and BLAKE3 verification.
pub async fn pull_file_to_dest<F>(
    endpoint: &Endpoint,
    conn_pool: &PeerConnPool,
    peer_addr_json: &str,
    fallback_relay_url: Option<&str>,
    library_root: &Path,
    remote_rel_path: &str,
    final_dest: &Path,
    expected_blake3: &str,
    mut on_progress: F,
) -> Result<String>
where
    F: FnMut(u64, u64, u64, &str),
{
    let parsed_addr: EndpointAddr = serde_json::from_str(peer_addr_json)
        .map_err(|e| anyhow!("解析对端 iroh 地址失败: {}", e))?;
    let peer_addr = ensure_relay_url(parsed_addr, fallback_relay_url);
    let peer_id = peer_addr.id;

    let tmp_root = library_root.join(".aio_tmp");
    fs::create_dir_all(&tmp_root).await?;
    let stage_key = make_stage_key(remote_rel_path, expected_blake3);
    let primary_part = tmp_root.join(format!("drop_{}.part", stage_key));

    let existing_part_len = if primary_part.is_file() {
        tokio::fs::metadata(&primary_part)
            .await
            .map(|m| m.len())
            .unwrap_or(0)
    } else {
        0
    };

    let pull_req = PullRequest {
        rel_path: remote_rel_path.to_string(),
        is_dir: false,
        sidecars: Vec::new(),
        start_offset: existing_part_len,
        sidecars_only: false,
    };
    let (conn, mut recv, resp) =
        open_pull_stream_with_retry(endpoint, conn_pool, peer_addr, &pull_req).await?;
    if !resp.ok || resp.files.is_empty() {
        return Err(anyhow!(
            "发送端拒绝或未找到暂存文件: {}",
            resp.error.unwrap_or_default()
        ));
    }

    let meta = &resp.files[0];
    let total_bytes = meta.size;
    let resumed_bytes = if resp.resumed_offset > 0
        && resp.resumed_offset <= existing_part_len
        && resp.resumed_offset < total_bytes
    {
        resp.resumed_offset
    } else {
        0
    };

    let mut transferred_bytes: u64 = resumed_bytes;
    let started_at = Instant::now();
    let mut last_emit = Instant::now();
    let mut last_emit_bytes: u64 = resumed_bytes;
    let mut route_kind = detect_route_kind(&conn);
    on_progress(transferred_bytes, total_bytes, 0, &route_kind);

    let mut buf = vec![0u8; 64 * 1024];
    let mut hasher = blake3::Hasher::new();
    let mut out_file;
    let mut remaining;

    if resumed_bytes > 0 {
        let mut existing = File::open(&primary_part).await?;
        let mut left_to_hash = resumed_bytes;
        while left_to_hash > 0 {
            let take = (left_to_hash as usize).min(buf.len());
            let n = existing.read(&mut buf[..take]).await?;
            if n == 0 {
                return Err(anyhow!("断点缓存文件读取异常"));
            }
            hasher.update(&buf[..n]);
            left_to_hash -= n as u64;
        }
        drop(existing);

        out_file = OpenOptions::new().write(true).open(&primary_part).await?;
        out_file.set_len(resumed_bytes).await?;
        out_file.seek(SeekFrom::Start(resumed_bytes)).await?;
        remaining = total_bytes.saturating_sub(resumed_bytes);
    } else {
        out_file = File::create(&primary_part).await?;
        remaining = total_bytes;
    }

    let stream_res: Result<()> = async {
        while remaining > 0 {
            let to_read = (remaining as usize).min(buf.len());
            let read_res =
                tokio::time::timeout(STREAM_IDLE_TIMEOUT, recv.read(&mut buf[..to_read]))
                    .await
                    .map_err(|_| anyhow!("发送端断开或响应超时"))?;
            let n = read_res?.ok_or_else(|| anyhow!("发送端中断连接"))?;
            if n == 0 {
                return Err(anyhow!("发送端提前中断"));
            }
            out_file.write_all(&buf[..n]).await?;
            hasher.update(&buf[..n]);
            remaining -= n as u64;
            transferred_bytes += n as u64;

            let dt = last_emit.elapsed();
            if dt >= Duration::from_millis(180) {
                let delta_b = transferred_bytes.saturating_sub(last_emit_bytes);
                let dt_ms = dt.as_millis().max(1) as u64;
                let instant_bps = delta_b.saturating_mul(1000) / dt_ms;
                let new_bytes = transferred_bytes.saturating_sub(resumed_bytes);
                let avg_ms = started_at.elapsed().as_millis().max(1) as u64;
                let avg_bps = new_bytes.saturating_mul(1000) / avg_ms;
                let smooth_bps = if instant_bps > 0 {
                    (instant_bps * 7 + avg_bps * 3) / 10
                } else {
                    avg_bps
                };
                route_kind = detect_route_kind(&conn);
                on_progress(transferred_bytes, total_bytes, smooth_bps, &route_kind);
                last_emit = Instant::now();
                last_emit_bytes = transferred_bytes;
            }
        }
        Ok(())
    }
    .await;

    let _ = out_file.flush().await;
    drop(out_file);

    if let Err(e) = stream_res {
        evict_peer_conn(conn_pool, &peer_id).await;
        return Err(e);
    }

    if !expected_blake3.is_empty() {
        let actual = hasher.finalize().to_hex().to_string();
        if actual != expected_blake3 {
            let _ = fs::remove_file(&primary_part).await;
            return Err(anyhow!("BLAKE3 完整性校验不匹配，已丢弃损坏缓存"));
        }
    }

    atomic_place_file(&primary_part, final_dest).await?;

    let elapsed_ms = started_at.elapsed().as_millis().max(1) as u64;
    let new_bytes = transferred_bytes.saturating_sub(resumed_bytes);
    let final_bps = new_bytes.saturating_mul(1000) / elapsed_ms;
    route_kind = detect_route_kind(&conn);
    on_progress(total_bytes, total_bytes, final_bps, &route_kind);

    Ok(route_kind)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ensure_relay_url_injects_fallback_only_when_missing() {
        let sk = SecretKey::generate();
        let bare = EndpointAddr::new(sk.public());
        assert!(bare.relay_urls().next().is_none());

        let with_fb = ensure_relay_url(bare, Some("http://127.0.0.1:18444"));
        let relays: Vec<String> = with_fb.relay_urls().map(|u| u.to_string()).collect();
        assert_eq!(relays.len(), 1);
        assert!(relays[0].starts_with("http://127.0.0.1:18444"));

        // Preserves existing relay URL without duplicating or overwriting it
        let preserved = ensure_relay_url(with_fb, Some("http://10.0.0.1:18444"));
        let relays2: Vec<String> = preserved.relay_urls().map(|u| u.to_string()).collect();
        assert_eq!(relays2.len(), 1);
        assert!(relays2[0].starts_with("http://127.0.0.1:18444"));
    }
}

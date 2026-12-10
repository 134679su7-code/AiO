use crate::core::util::is_inside_root;
use anyhow::{anyhow, Result};
use iroh::{endpoint::presets, Endpoint, EndpointAddr, RelayMap, RelayMode, RelayUrl, SecretKey};
use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::str::FromStr;
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::fs::{self, File};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::sync::{Notify, RwLock};
use walkdir::WalkDir;

pub const AIO_SYNC_ALPN: &[u8] = b"aio/sync/1";
const STREAM_IDLE_TIMEOUT: Duration = Duration::from_secs(18);

#[derive(Debug, Serialize, Deserialize)]
struct PullRequest {
    rel_path: String,
    is_dir: bool,
    sidecars: Vec<String>,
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

pub async fn bind_iroh_endpoint(secret_key: SecretKey, relay_url_str: &str) -> Result<Endpoint> {
    let relay_url = RelayUrl::from_str(relay_url_str)
        .map_err(|e| anyhow!("中继地址无效 ({}): {}", relay_url_str, e))?;
    let relay_map = RelayMap::from(relay_url);

    let endpoint = Endpoint::builder(presets::Minimal)
        .secret_key(secret_key)
        .alpns(vec![AIO_SYNC_ALPN.to_vec()])
        .relay_mode(RelayMode::Custom(relay_map))
        .bind()
        .await
        .map_err(|e| anyhow!("绑定 iroh P2P 端点失败: {}", e))?;

    // Give relay handshake up to 4s to register addresses, without blocking forever if offline
    let _ = tokio::time::timeout(std::time::Duration::from_secs(4), endpoint.online()).await;
    Ok(endpoint)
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
) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        while let Some(incoming) = endpoint.accept().await {
            let root = library_root.clone();
            let peers = trusted_peers.clone();
            let notify = refresh_notify.clone();
            tokio::spawn(async move {
                let Ok(conn) = incoming.await else { return };
                let remote_id = conn.remote_id().to_string();
                let mut is_trusted = peers.read().await.contains(&remote_id);
                if !is_trusted {
                    // Newly paired device may connect before our WS triggers a snapshot refresh.
                    // Trigger an immediate refresh and wait briefly before rejecting.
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
                    tokio::spawn(async move {
                        let _ = handle_pull_stream(&root_clone, &mut send, &mut recv).await;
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
    send: &mut iroh::endpoint::SendStream,
    recv: &mut iroh::endpoint::RecvStream,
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
            },
        )
        .await;
        let _ = send.finish();
        return Ok(());
    }

    let mut files_to_send: Vec<(PathBuf, String, u64)> = Vec::new();
    if req.is_dir && target.is_dir() {
        for entry in WalkDir::new(&target).into_iter().flatten() {
            if entry.file_type().is_file() {
                let p = entry.path().to_path_buf();
                if let Ok(m) = std::fs::metadata(&p) {
                    let rel = crate::core::util::normalize_rel_path(library_root, &p);
                    files_to_send.push((p, rel, m.len()));
                }
            }
        }
    } else if target.is_file() {
        let m = std::fs::metadata(&target)?;
        files_to_send.push((target.clone(), req.rel_path.clone(), m.len()));
        for sc_rel in &req.sidecars {
            if let Ok(sc_path) = safe_join_rel(library_root, sc_rel) {
                if sc_path.is_file() && is_inside_root(library_root, &sc_path) {
                    if let Ok(sm) = std::fs::metadata(&sc_path) {
                        files_to_send.push((sc_path, sc_rel.clone(), sm.len()));
                    }
                }
            }
        }
    }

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
    };
    write_frame_json(send, &header).await?;

    let mut buf = vec![0u8; 64 * 1024];
    for (abs_p, _, _) in files_to_send {
        let mut f = File::open(&abs_p).await?;
        loop {
            let n = f.read(&mut buf).await?;
            if n == 0 {
                break;
            }
            tokio::time::timeout(STREAM_IDLE_TIMEOUT, send.write_all(&buf[..n]))
                .await
                .map_err(|_| anyhow!("发送数据超时"))??;
        }
    }
    send.finish()?;
    Ok(())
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

pub async fn pull_item_from_peer<F>(
    endpoint: &Endpoint,
    peer_addr_json: &str,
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
    let peer_addr: EndpointAddr = serde_json::from_str(peer_addr_json)
        .map_err(|e| anyhow!("解析对端 iroh 地址失败: {}", e))?;

    let conn = tokio::time::timeout(
        Duration::from_secs(18),
        endpoint.connect(peer_addr, AIO_SYNC_ALPN),
    )
    .await
    .map_err(|_| anyhow!("连接对端超时"))?
    .map_err(|e| anyhow!("P2P/中继连接失败: {}", e))?;

    let (mut send, mut recv) = tokio::time::timeout(STREAM_IDLE_TIMEOUT, conn.open_bi())
        .await
        .map_err(|_| anyhow!("建立传输通道超时"))??;

    tokio::time::timeout(
        STREAM_IDLE_TIMEOUT,
        write_frame_json(
            &mut send,
            &PullRequest {
                rel_path: rel_path.to_string(),
                is_dir,
                sidecars,
            },
        ),
    )
    .await
    .map_err(|_| anyhow!("发送同步请求超时"))??;
    send.finish()?;

    let resp: PullResponseHeader =
        tokio::time::timeout(STREAM_IDLE_TIMEOUT, read_frame_json(&mut recv))
            .await
            .map_err(|_| anyhow!("等待对端响应超时"))??;
    if !resp.ok {
        return Err(anyhow!(
            "对端拒绝或未找到文件: {}",
            resp.error.unwrap_or_default()
        ));
    }

    let total_bytes: u64 = resp.files.iter().map(|f| f.size).sum();
    let mut transferred_bytes: u64 = 0;
    let started_at = Instant::now();
    let mut last_emit = Instant::now();
    let mut last_emit_bytes: u64 = 0;
    let mut route_kind = detect_route_kind(&conn);
    on_progress(0, total_bytes, 0, &route_kind);

    let mut buf = vec![0u8; 64 * 1024];
    for (idx, meta) in resp.files.iter().enumerate() {
        let dest = safe_join_rel(library_root, &meta.rel_path)?;
        if let Some(parent) = dest.parent() {
            fs::create_dir_all(parent).await?;
        }
        let tmp = dest.with_extension(format!(
            "{}.aio_part",
            dest.extension()
                .and_then(|e| e.to_str())
                .unwrap_or("tmp")
        ));
        let mut out_file = File::create(&tmp).await?;
        let mut hasher = blake3::Hasher::new();
        let mut remaining = meta.size;

        while remaining > 0 {
            let to_read = (remaining as usize).min(buf.len());
            let read_res = tokio::time::timeout(
                STREAM_IDLE_TIMEOUT,
                recv.read(&mut buf[..to_read]),
            )
            .await
            .map_err(|_| anyhow!("接收数据停滞超时（已自动切换）"))?;
            let n = read_res?
                .ok_or_else(|| anyhow!("传输意外中断"))?;
            if n == 0 {
                return Err(anyhow!("传输提前结束"));
            }
            out_file.write_all(&buf[..n]).await?;
            if !is_dir && idx == 0 {
                hasher.update(&buf[..n]);
            }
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

        // Verify BLAKE3 integrity for primary file before atomic rename
        if !is_dir && idx == 0 && !expected_blake3.is_empty() {
            let actual = hasher.finalize().to_hex().to_string();
            if actual != expected_blake3 {
                let _ = fs::remove_file(&tmp).await;
                return Err(anyhow!("BLAKE3 完整性校验不匹配，已丢弃损坏文件"));
            }
        }

        if dest.exists() {
            let _ = fs::remove_file(&dest).await;
        }
        fs::rename(&tmp, &dest).await?;
    }

    let elapsed_ms = started_at.elapsed().as_millis().max(1) as u64;
    let final_bps = total_bytes.saturating_mul(1000) / elapsed_ms;
    route_kind = detect_route_kind(&conn);
    on_progress(total_bytes, total_bytes, final_bps, &route_kind);

    conn.close(0u32.into(), b"done");
    Ok(route_kind)
}

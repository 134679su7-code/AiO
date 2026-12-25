use crate::api::sync::{
    DropTransferItem, PendingOfflineItem, ServerHealthInfo, SyncDeviceInfo, SyncStartConfig,
    SyncStatusSnapshot, SyncTransferItem,
};
use crate::core::sync::{crypto, drop as quick_drop, p2p};
use crate::core::{comic, util, vault};
use anyhow::{anyhow, Result};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine as _};
use futures_util::{SinkExt, StreamExt};
use iroh::{Endpoint, EndpointAddr, EndpointId};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicI64, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};
use tokio::runtime::Runtime;
use tokio::sync::{watch, Notify, RwLock};
use tokio_tungstenite::tungstenite::Message as WsMessage;
use walkdir::WalkDir;

// ─────────────────────────────────────────────────────────────────────────────
// Coordinator Wire Models (match server/src/main.rs)
// ─────────────────────────────────────────────────────────────────────────────

#[derive(Debug, Clone, Serialize, Deserialize)]
struct DeviceRecordWire {
    device_id: String,
    enc_name: String,
    node_id: String,
    iroh_addr_json: String,
    subscribed_categories: Vec<String>,
    online: bool,
    last_seen_ms: i64,
    #[serde(default)]
    registered_at_ms: i64,
    #[serde(default)]
    device_type: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct CatalogItemWire {
    item_id: String,
    category: String,
    content_hash: String,
    size_bytes: u64,
    is_dir: bool,
    revision: u64,
    deleted: bool,
    deleted_by: Option<String>,
    enc_meta: String,
    holders: Vec<String>,
    updated_at_ms: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct GlobalStateBlobWire {
    revision: u64,
    enc_payload: String,
    updated_by: String,
    updated_at_ms: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct DropRecordWire {
    drop_id: String,
    from_device_id: String,
    target_device_ids: Vec<String>,
    kind: String,
    enc_meta: String,
    size_bytes: u64,
    created_at_ms: i64,
    #[serde(default)]
    acked_device_ids: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct DropListResponseWire {
    devices: Vec<DeviceRecordWire>,
    drops: Vec<DropRecordWire>,
    server_time_ms: i64,
}

#[derive(Debug, Serialize)]
struct CreateDropReqWire {
    drop_id: String,
    from_device_id: String,
    target_device_ids: Vec<String>,
    kind: String,
    enc_meta: String,
    size_bytes: u64,
}

#[derive(Debug, Serialize)]
struct AckDropReqWire {
    drop_id: String,
    device_id: String,
}

#[derive(Debug, Serialize)]
struct CancelDropReqWire {
    drop_id: String,
    device_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct SnapshotResponseWire {
    devices: Vec<DeviceRecordWire>,
    items: Vec<CatalogItemWire>,
    global_state: Option<GlobalStateBlobWire>,
    #[serde(default)]
    drops: Vec<DropRecordWire>,
    server_time_ms: i64,
}

#[derive(Debug, Serialize)]
struct RegisterDeviceReq {
    device_id: String,
    enc_name: String,
    node_id: String,
    iroh_addr_json: String,
    subscribed_categories: Vec<String>,
    force_rejoin: bool,
    device_type: String,
}

#[derive(Debug, Serialize)]
struct IncomingManifestItemReq {
    item_id: String,
    category: String,
    content_hash: String,
    size_bytes: u64,
    is_dir: bool,
    revision: u64,
    deleted: bool,
    enc_meta: String,
}

#[derive(Debug, Serialize)]
struct PushManifestReq {
    device_id: String,
    present_item_ids: Vec<String>,
    mutations: Vec<IncomingManifestItemReq>,
    acked_deleted_item_ids: Vec<String>,
}

#[derive(Debug, Serialize)]
struct AckHolderReq {
    device_id: String,
    item_id: String,
}

#[derive(Debug, Serialize)]
struct PushGlobalStateReq {
    device_id: String,
    revision: u64,
    enc_payload: String,
}

#[derive(Debug, Deserialize)]
struct WsPushEventWire {
    event: String,
    device_id: Option<String>,
    #[allow(dead_code)]
    revision: Option<u64>,
}

/// Encrypted client-side inside `CatalogItem.enc_meta`
#[derive(Debug, Clone, Serialize, Deserialize)]
struct DecryptedItemMeta {
    rel_path: String,
    title: String,
    sidecars: Vec<String>,
    /// Combined BLAKE3 digest of `sidecars` (cover.* / ComicInfo.xml / .lrc) so cover & metadata
    /// edits trigger lightweight sidecar-only sync without retransmitting large main files.
    #[serde(default)]
    sidecars_hash: String,
    /// Device ID that produced the latest `sidecars_hash` (preferred holder during sidecar pulls).
    #[serde(default)]
    sidecars_holder_id: String,
}

// ─────────────────────────────────────────────────────────────────────────────
// Local Manifest Persistence (<config_dir>/sync_manifest.json)
// ─────────────────────────────────────────────────────────────────────────────

#[derive(Debug, Clone, Serialize, Deserialize)]
struct LocalManifestEntry {
    item_id: String,
    category: String,
    rel_path: String,
    title: String,
    content_hash: String,
    size_bytes: u64,
    modified_ms: i64,
    is_dir: bool,
    sidecars: Vec<String>,
    #[serde(default)]
    sidecars_hash: String,
    #[serde(default)]
    sidecars_holder_id: String,
    #[serde(default)]
    sidecars_size_bytes: u64,
    #[serde(default)]
    sidecars_mtime_ms: i64,
    revision: u64,
    deleted: bool,
    /// True ONLY when this device initiated a deletion that has not yet been confirmed pushed.
    /// Remote-applied tombstones stay `false` so devices NEVER resurrect purged tombstones.
    #[serde(default)]
    pending_delete_push: bool,
    /// Local wall-clock timestamp when this item was first scanned or pulled onto this device.
    /// Protects brand-new imported/pulled items from spurious implicit missing-file deletion.
    #[serde(default)]
    synced_at_ms: i64,
}

#[derive(Debug, Default, Serialize, Deserialize)]
struct LocalManifestFile {
    entries: HashMap<String, LocalManifestEntry>,
    /// Monotonic high-water revisions for purged tombstones so re-importing the same path
    /// always beats any older un-updated peer's stale tombstone revision.
    #[serde(default)]
    high_water_revs: HashMap<String, u64>,
}

const IMPLICIT_DELETE_GRACE_MS: i64 = 120_000;
const IMPLICIT_DELETE_CONFIRM_MS: i64 = 15_000;
static MANIFEST_IO_LOCK: OnceLock<Mutex<()>> = OnceLock::new();
static MANIFEST_SAVE_SEQ: AtomicU64 = AtomicU64::new(1);
static LOCAL_LIBRARY_WRITES_IN_FLIGHT: std::sync::atomic::AtomicUsize =
    std::sync::atomic::AtomicUsize::new(0);

/// RAII guard held while local organizers or importers write/replace files under `Library/`.
/// Background sync cycles wait for active local writes to finish before scanning disk so they
/// never hash half-written files or record transient missing-file strikes.
pub struct LocalLibraryWriteGuard {
    _private: (),
}

pub fn begin_local_library_write() -> LocalLibraryWriteGuard {
    LOCAL_LIBRARY_WRITES_IN_FLIGHT.fetch_add(1, Ordering::AcqRel);
    LocalLibraryWriteGuard { _private: () }
}

impl Drop for LocalLibraryWriteGuard {
    fn drop(&mut self) {
        let prev = LOCAL_LIBRARY_WRITES_IN_FLIGHT.fetch_sub(1, Ordering::AcqRel);
        if prev == 1 {
            if let Ok(slot) = session_slot().lock() {
                if let Some(ref s) = *slot {
                    s.trigger_notify.notify_one();
                }
            }
        }
    }
}

fn manifest_io_lock() -> &'static Mutex<()> {
    MANIFEST_IO_LOCK.get_or_init(|| Mutex::new(()))
}

fn manifest_file_path(config_dir: &str) -> PathBuf {
    Path::new(config_dir).join("sync_manifest.json")
}

fn load_local_manifest(config_dir: &str) -> LocalManifestFile {
    let _io_guard = manifest_io_lock().lock().ok();
    let p = manifest_file_path(config_dir);
    if !p.is_file() {
        return LocalManifestFile::default();
    }
    for attempt in 0..4 {
        if let Ok(raw) = fs::read_to_string(&p) {
            if let Ok(parsed) = serde_json::from_str::<LocalManifestFile>(&raw) {
                return parsed;
            }
        }
        if attempt < 3 {
            std::thread::sleep(Duration::from_millis(15));
        }
    }
    LocalManifestFile::default()
}

fn save_local_manifest(config_dir: &str, mf: &LocalManifestFile) {
    let _io_guard = manifest_io_lock().lock().ok();
    let p = manifest_file_path(config_dir);
    if let Some(parent) = p.parent() {
        let _ = fs::create_dir_all(parent);
    }
    let Ok(json) = serde_json::to_string(mf) else {
        return;
    };
    let seq = MANIFEST_SAVE_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp = p.with_extension(format!("json.{}.tmp", seq));
    if fs::write(&tmp, &json).is_ok() {
        let mut renamed = false;
        for attempt in 0..5 {
            if fs::rename(&tmp, &p).is_ok() {
                renamed = true;
                break;
            }
            if attempt < 4 {
                std::thread::sleep(Duration::from_millis(15));
            }
        }
        if !renamed {
            let _ = fs::write(&p, &json);
            let _ = fs::remove_file(&tmp);
        }
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// Global Singleton Tokio Runtime & Running Session Handle
// ─────────────────────────────────────────────────────────────────────────────

static TOKIO_RT: OnceLock<Runtime> = OnceLock::new();

fn runtime() -> &'static Runtime {
    TOKIO_RT.get_or_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .thread_name("aio-sync")
            .build()
            .expect("Failed to create AiO sync tokio runtime")
    })
}

fn build_http_client() -> Result<reqwest::Client> {
    Ok(reqwest::Client::builder()
        .tcp_nodelay(true)
        .connect_timeout(Duration::from_secs(5))
        .timeout(Duration::from_secs(15))
        .pool_idle_timeout(Duration::from_secs(12))
        .build()?)
}

struct ActiveSession {
    config: SyncStartConfig,
    auth_token: String,
    http: std::sync::RwLock<reqwest::Client>,
    shutdown_tx: watch::Sender<bool>,
    trigger_notify: Arc<Notify>,
    drop_notify: Arc<Notify>,
    reconnect_notify: Arc<Notify>,
    device_name_lock: Arc<Mutex<String>>,
    last_registered_sig: Mutex<String>,
    last_net_reset_ms: AtomicI64,
    manifest_lock: Arc<Mutex<LocalManifestFile>>,
    missing_strikes: Arc<Mutex<HashMap<String, (u32, i64)>>>,
    download_tracker: Arc<Mutex<DownloadTracker>>,
    node_id: EndpointId,
    endpoint_tx: watch::Sender<Option<Endpoint>>,
    endpoint_rx: watch::Receiver<Option<Endpoint>>,
    conn_pool: p2p::PeerConnPool,
    allow_rejoin_once: AtomicBool,
}

impl ActiveSession {
    fn http_client(&self) -> reqwest::Client {
        self.http
            .read()
            .map(|g| g.clone())
            .unwrap_or_else(|_| reqwest::Client::new())
    }

    fn reset_http_client(&self) {
        if let Ok(fresh) = build_http_client() {
            if let Ok(mut g) = self.http.write() {
                *g = fresh;
            }
        }
    }

    fn endpoint_now(&self) -> Option<Endpoint> {
        self.endpoint_rx.borrow().clone()
    }

    fn current_published_addr(&self) -> EndpointAddr {
        let base = match self.endpoint_now() {
            Some(ep) => ep.addr(),
            None => EndpointAddr::new(self.node_id),
        };
        p2p::ensure_relay_url(base, Some(&self.config.relay_url))
    }

    async fn wait_endpoint(&self) -> Result<Endpoint> {
        if let Some(ep) = self.endpoint_now() {
            return Ok(ep);
        }
        let mut rx = self.endpoint_rx.clone();
        let mut shutdown = self.shutdown_tx.subscribe();
        loop {
            if let Some(ep) = rx.borrow().clone() {
                return Ok(ep);
            }
            if *shutdown.borrow() {
                return Err(anyhow!("同步引擎已停止"));
            }
            tokio::select! {
                _ = shutdown.changed() => {
                    return Err(anyhow!("同步引擎已停止"));
                }
                res = rx.changed() => {
                    if res.is_err() {
                        return Err(anyhow!("P2P 端点初始化失败"));
                    }
                }
            }
        }
    }
}

#[derive(Default)]
struct GlobalDropHistory {
    config_dir: String,
    items: Vec<DropTransferItem>,
    loaded: bool,
}

static ACTIVE_SESSION: OnceLock<Mutex<Option<Arc<ActiveSession>>>> = OnceLock::new();
static LATEST_STATUS: OnceLock<Mutex<SyncStatusSnapshot>> = OnceLock::new();
static GLOBAL_DROP_HISTORY: OnceLock<Mutex<GlobalDropHistory>> = OnceLock::new();
static COMPLETED_SILENT_VAULT_DROPS: OnceLock<Mutex<HashSet<String>>> = OnceLock::new();
static DROP_SEND_GEN: AtomicU64 = AtomicU64::new(0);
static ACTIVE_DROP_SENDS: AtomicU64 = AtomicU64::new(0);

fn completed_silent_drops() -> &'static Mutex<HashSet<String>> {
    COMPLETED_SILENT_VAULT_DROPS.get_or_init(|| Mutex::new(HashSet::new()))
}

/// RAII fence around `drop_send_text` / `drop_send_files` so an in-flight `GET /api/v1/drop/list`
/// that started BEFORE `POST /api/v1/drop/create` can NEVER mistake the brand-new drop for a
/// server-purged/completed drop and prematurely delete its local outbox blob.
struct DropSendFence;

impl DropSendFence {
    fn enter() -> Self {
        ACTIVE_DROP_SENDS.fetch_add(1, Ordering::SeqCst);
        DROP_SEND_GEN.fetch_add(1, Ordering::SeqCst);
        Self
    }
}

impl Drop for DropSendFence {
    fn drop(&mut self) {
        DROP_SEND_GEN.fetch_add(1, Ordering::SeqCst);
        ACTIVE_DROP_SENDS.fetch_sub(1, Ordering::SeqCst);
    }
}

fn is_permanent_missing_blob_error(err_msg: &str) -> bool {
    err_msg.contains("发送端拒绝或未找到暂存文件")
        || err_msg.contains("文件不存在")
        || err_msg.contains("暂存文件已失效")
}

/// Decides whether an outgoing drop absent from `/api/v1/drop/list` can be safely treated as
/// confirmed & purged by the server (never true when a concurrent send overlapped the list call
/// or when the list snapshot is older than the drop's server creation timestamp).
fn can_treat_outgoing_drop_as_purged(
    list_snapshot_fresh: bool,
    server_time_ms: i64,
    item_created_at_ms: i64,
) -> bool {
    if !list_snapshot_fresh {
        return false;
    }
    if server_time_ms > 0 && item_created_at_ms > 0 && server_time_ms < item_created_at_ms {
        return false;
    }
    true
}

fn session_slot() -> &'static Mutex<Option<Arc<ActiveSession>>> {
    ACTIVE_SESSION.get_or_init(|| Mutex::new(None))
}

fn status_slot() -> &'static Mutex<SyncStatusSnapshot> {
    LATEST_STATUS.get_or_init(|| Mutex::new(SyncStatusSnapshot::default()))
}

fn drop_history_slot() -> &'static Mutex<GlobalDropHistory> {
    GLOBAL_DROP_HISTORY.get_or_init(|| Mutex::new(GlobalDropHistory::default()))
}

fn is_current_session(session: &Arc<ActiveSession>) -> bool {
    session_slot()
        .lock()
        .ok()
        .and_then(|slot| slot.as_ref().map(|cur| Arc::ptr_eq(cur, session)))
        .unwrap_or(false)
}

fn update_status<F: FnOnce(&mut SyncStatusSnapshot)>(f: F) {
    if let Ok(mut guard) = status_slot().lock() {
        f(&mut guard);
    }
}

pub fn get_status() -> SyncStatusSnapshot {
    let mut snap = status_slot()
        .lock()
        .map(|g| g.clone())
        .unwrap_or_default();
    if snap.drop_items.is_empty() {
        if let Ok(hist) = drop_history_slot().lock() {
            if !hist.items.is_empty() {
                let recovered = hist.items.clone();
                drop(hist);
                publish_drop_items_to_status(&recovered);
                snap = status_slot()
                    .lock()
                    .map(|g| g.clone())
                    .unwrap_or(snap);
            }
        }
    }
    snap
}

#[derive(Debug, Clone)]
struct ActiveUploadState {
    sent_bytes: u64,
    total_bytes: u64,
    route_kind: String,
    drop_id: Option<String>,
    is_vault: bool,
}

#[derive(Default)]
struct UploadTracker {
    active: HashMap<String, ActiveUploadState>,
    burst_done: u64,
    burst_total: u64,
    last_finished: Option<Instant>,
    vault_burst_done: u64,
    vault_burst_total: u64,
    vault_last_finished: Option<Instant>,
}

#[derive(Debug, Clone, Default)]
struct ActiveDropDownload {
    done_bytes: u64,
    total_bytes: u64,
    route_kind: String,
}

/// Coordinates download counters across library sync, Quick Drop, and silent Vault transfers
/// so normal progress and amber-gold silent Vault progress track independently in parallel.
#[derive(Default)]
struct DownloadTracker {
    lib_active_count: u32,
    lib_done_bytes: u64,
    lib_total_bytes: u64,
    lib_route_kind: String,
    drop_active: HashMap<String, ActiveDropDownload>,
    vault_active: HashMap<String, ActiveDropDownload>,
}

impl DownloadTracker {
    fn snapshot_totals(&self) -> (u32, u64, u64, String) {
        let count = self.lib_active_count + self.drop_active.len() as u32;
        if count == 0 {
            return (0, 0, 0, String::new());
        }
        let drop_done: u64 = self.drop_active.values().map(|d| d.done_bytes).sum();
        let drop_total: u64 = self.drop_active.values().map(|d| d.total_bytes).sum();
        let done = self.lib_done_bytes.saturating_add(drop_done);
        let total = self.lib_total_bytes.saturating_add(drop_total).max(done);
        let mut route = String::new();
        let all_routes = std::iter::once(self.lib_route_kind.as_str())
            .filter(|_| self.lib_active_count > 0)
            .chain(self.drop_active.values().map(|d| d.route_kind.as_str()));
        for r in all_routes {
            if r == "relay" {
                route = "relay".to_string();
                break;
            }
            if r == "direct" {
                route = "direct".to_string();
            }
        }
        (count, done, total, route)
    }

    fn snapshot_vault_totals(&self) -> (u32, u64, u64) {
        let count = self.vault_active.len() as u32;
        if count == 0 {
            return (0, 0, 0);
        }
        let done: u64 = self.vault_active.values().map(|d| d.done_bytes).sum();
        let total: u64 = self
            .vault_active
            .values()
            .map(|d| d.total_bytes)
            .sum::<u64>()
            .max(done);
        (count, done, total)
    }
}

fn apply_download_tracker_to_status(tracker: &Arc<Mutex<DownloadTracker>>) {
    let Ok(tr) = tracker.lock() else { return };
    let (count, done, total, route) = tr.snapshot_totals();
    let (v_count, v_done, v_total) = tr.snapshot_vault_totals();
    drop(tr);
    update_status(|s| {
        s.active_download_count = count;
        s.download_done_bytes = done;
        s.download_total_bytes = total;
        s.download_route_kind = route;
        s.vault_active_download_count = v_count;
        s.vault_download_done_bytes = v_done;
        s.vault_download_total_bytes = v_total;
    });
}

fn infer_category_and_title(rel_path: &str) -> (String, String) {
    let norm = rel_path.replace('\\', "/");
    let trimmed = norm.trim_matches('/');
    let first = trimmed.split('/').next().unwrap_or("");
    let category = match first.to_lowercase().as_str() {
        "novels" | "小说" => "novel",
        "comics" | "漫画" => "comic",
        "music" | "音乐" => "music",
        _ => "",
    }
    .to_string();

    let p = Path::new(trimmed);
    let title = p
        .file_stem()
        .or_else(|| p.file_name())
        .map(|s| s.to_string_lossy().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| trimmed.to_string());
    (category, title)
}

fn pick_normal_upload_route(active: &HashMap<String, ActiveUploadState>) -> String {
    let mut found_direct = false;
    for st in active.values().filter(|s| !s.is_vault) {
        if st.route_kind == "relay" {
            return "relay".to_string();
        }
        if st.route_kind == "direct" {
            found_direct = true;
        }
    }
    if found_direct {
        "direct".to_string()
    } else {
        String::new()
    }
}

fn snapshot_upload_tracks(tr: &UploadTracker) -> (u32, u64, u64, String, u32, u64, u64) {
    let norm_count = tr.active.values().filter(|a| !a.is_vault).count() as u32;
    let (norm_done, norm_total, norm_route) = if norm_count == 0 {
        (0u64, 0u64, String::new())
    } else {
        let d = tr.burst_done
            + tr.active
                .values()
                .filter(|a| !a.is_vault)
                .map(|a| a.sent_bytes)
                .sum::<u64>();
        let t = tr.burst_total
            + tr.active
                .values()
                .filter(|a| !a.is_vault)
                .map(|a| a.total_bytes)
                .sum::<u64>();
        (d, t.max(d), pick_normal_upload_route(&tr.active))
    };

    let vault_count = tr.active.values().filter(|a| a.is_vault).count() as u32;
    let (vault_done, vault_total) = if vault_count == 0 {
        (0u64, 0u64)
    } else {
        let d = tr.vault_burst_done
            + tr.active
                .values()
                .filter(|a| a.is_vault)
                .map(|a| a.sent_bytes)
                .sum::<u64>();
        let t = tr.vault_burst_total
            + tr.active
                .values()
                .filter(|a| a.is_vault)
                .map(|a| a.total_bytes)
                .sum::<u64>();
        (d, t.max(d))
    };

    (
        norm_count,
        norm_done,
        norm_total,
        norm_route,
        vault_count,
        vault_done,
        vault_total,
    )
}

fn handle_upload_event(
    ev: p2p::UploadEvent,
    tracker: &Arc<Mutex<UploadTracker>>,
    peer_names: &Arc<std::sync::RwLock<HashMap<String, String>>>,
) {
    let Ok(mut tr) = tracker.lock() else { return };
    match ev {
        p2p::UploadEvent::Started {
            transfer_id,
            remote_node_id,
            rel_path,
            total_bytes,
            resumed_offset,
            route_kind,
        } => {
            let drop_id_opt = quick_drop::extract_drop_id_from_outbox_rel(&rel_path);
            let is_vault = drop_id_opt
                .as_deref()
                .map(quick_drop::is_vault_drop_id)
                .unwrap_or(false);

            if is_vault {
                if !tr.active.values().any(|a| a.is_vault) {
                    let expired = tr
                        .vault_last_finished
                        .map(|t| t.elapsed() > Duration::from_millis(2500))
                        .unwrap_or(true);
                    if expired {
                        tr.vault_burst_done = 0;
                        tr.vault_burst_total = 0;
                    }
                }
            } else if !tr.active.values().any(|a| !a.is_vault) {
                let expired = tr
                    .last_finished
                    .map(|t| t.elapsed() > Duration::from_millis(2500))
                    .unwrap_or(true);
                if expired {
                    tr.burst_done = 0;
                    tr.burst_total = 0;
                }
            }

            tr.active.insert(
                transfer_id.clone(),
                ActiveUploadState {
                    sent_bytes: resumed_offset,
                    total_bytes,
                    route_kind: route_kind.clone(),
                    drop_id: drop_id_opt.clone(),
                    is_vault,
                },
            );
            let (
                active_count,
                done_sum,
                total_sum,
                agg_route,
                v_count,
                v_done,
                v_total,
            ) = snapshot_upload_tracks(&tr);
            drop(tr);

            if is_vault {
                update_status(|s| {
                    s.vault_active_upload_count = v_count;
                    s.vault_upload_done_bytes = v_done;
                    s.vault_upload_total_bytes = v_total;
                });
                return;
            }

            let peer_name = peer_names
                .read()
                .ok()
                .and_then(|m| m.get(&remote_node_id).cloned())
                .unwrap_or_else(|| "其他设备".to_string());
            let (category, title) = infer_category_and_title(&rel_path);

            update_status(|s| {
                s.active_upload_count = active_count;
                s.upload_done_bytes = done_sum;
                s.upload_total_bytes = total_sum;
                s.upload_route_kind = agg_route;
                s.vault_active_upload_count = v_count;
                s.vault_upload_done_bytes = v_done;
                s.vault_upload_total_bytes = v_total;
                if let Some(did) = drop_id_opt {
                    if let Some(d) = s.drop_items.iter_mut().find(|d| d.drop_id == did) {
                        d.state = "transferring".to_string();
                        d.transferred_bytes = resumed_offset;
                        if total_bytes > 0 {
                            d.total_bytes = total_bytes;
                        }
                        if !route_kind.is_empty() {
                            d.route_kind = route_kind;
                        }
                        d.updated_at_ms = util::now_ms();
                    }
                } else {
                    s.transfer_tasks.retain(|t| t.item_id != transfer_id);
                    s.transfer_tasks.insert(
                        0,
                        SyncTransferItem {
                            item_id: transfer_id,
                            category,
                            title,
                            rel_path,
                            direction: "upload".to_string(),
                            state: "uploading".to_string(),
                            transferred_bytes: resumed_offset,
                            total_bytes,
                            speed_bps: 0,
                            source_device: peer_name,
                            route_kind,
                            error: None,
                            updated_at_ms: util::now_ms(),
                        },
                    );
                }
            });
        }
        p2p::UploadEvent::Progress {
            transfer_id,
            sent_bytes,
            total_bytes,
            speed_bps,
            route_kind,
        } => {
            let mut drop_id_opt = None;
            let mut is_vault = false;
            if let Some(entry) = tr.active.get_mut(&transfer_id) {
                entry.sent_bytes = sent_bytes;
                if total_bytes > 0 {
                    entry.total_bytes = total_bytes;
                }
                if !route_kind.is_empty() {
                    entry.route_kind = route_kind.clone();
                }
                drop_id_opt = entry.drop_id.clone();
                is_vault = entry.is_vault;
            }
            let (
                active_count,
                done_sum,
                total_sum,
                agg_route,
                v_count,
                v_done,
                v_total,
            ) = snapshot_upload_tracks(&tr);
            drop(tr);

            if is_vault {
                update_status(|s| {
                    s.vault_active_upload_count = v_count;
                    s.vault_upload_done_bytes = v_done;
                    s.vault_upload_total_bytes = v_total;
                });
                return;
            }

            update_status(|s| {
                s.active_upload_count = active_count;
                s.upload_done_bytes = done_sum;
                s.upload_total_bytes = total_sum;
                s.upload_route_kind = agg_route;
                s.vault_active_upload_count = v_count;
                s.vault_upload_done_bytes = v_done;
                s.vault_upload_total_bytes = v_total;
                if let Some(did) = drop_id_opt {
                    if let Some(d) = s.drop_items.iter_mut().find(|d| d.drop_id == did) {
                        d.state = "transferring".to_string();
                        d.transferred_bytes = sent_bytes;
                        if total_bytes > 0 {
                            d.total_bytes = total_bytes;
                        }
                        d.speed_bps = speed_bps;
                        if !route_kind.is_empty() {
                            d.route_kind = route_kind;
                        }
                        d.updated_at_ms = util::now_ms();
                    }
                } else if let Some(t) =
                    s.transfer_tasks.iter_mut().find(|t| t.item_id == transfer_id)
                {
                    t.transferred_bytes = sent_bytes;
                    if total_bytes > 0 {
                        t.total_bytes = total_bytes;
                    }
                    t.speed_bps = speed_bps;
                    if !route_kind.is_empty() {
                        t.route_kind = route_kind;
                    }
                    t.updated_at_ms = util::now_ms();
                }
            });
        }
        p2p::UploadEvent::Finished {
            transfer_id,
            ok,
            sent_bytes,
            total_bytes,
            route_kind,
            error,
        } => {
            let removed_entry = tr.active.remove(&transfer_id);
            let is_vault = removed_entry.as_ref().map(|e| e.is_vault).unwrap_or(false);
            let drop_id_opt = removed_entry.and_then(|e| e.drop_id);
            if is_vault {
                if ok {
                    let completed_sz = total_bytes.max(sent_bytes);
                    tr.vault_burst_done += completed_sz;
                    tr.vault_burst_total += completed_sz;
                }
                tr.vault_last_finished = Some(Instant::now());
            } else {
                if ok {
                    let completed_sz = total_bytes.max(sent_bytes);
                    tr.burst_done += completed_sz;
                    tr.burst_total += completed_sz;
                }
                tr.last_finished = Some(Instant::now());
            }
            let (
                active_count,
                done_sum,
                total_sum,
                agg_route,
                v_count,
                v_done,
                v_total,
            ) = snapshot_upload_tracks(&tr);
            drop(tr);

            if is_vault {
                update_status(|s| {
                    s.vault_active_upload_count = v_count;
                    s.vault_upload_done_bytes = v_done;
                    s.vault_upload_total_bytes = v_total;
                });
                return;
            }

            update_status(|s| {
                s.active_upload_count = active_count;
                s.upload_done_bytes = done_sum;
                s.upload_total_bytes = total_sum;
                s.upload_route_kind = agg_route;
                s.vault_active_upload_count = v_count;
                s.vault_upload_done_bytes = v_done;
                s.vault_upload_total_bytes = v_total;
                if let Some(did) = drop_id_opt {
                    if let Some(d) = s.drop_items.iter_mut().find(|d| d.drop_id == did) {
                        if d.state != "completed" {
                            d.state = "waiting".to_string();
                        }
                        d.transferred_bytes = if ok {
                            total_bytes.max(sent_bytes)
                        } else {
                            sent_bytes
                        };
                        d.speed_bps = 0;
                        if !route_kind.is_empty() {
                            d.route_kind = route_kind;
                        }
                        d.updated_at_ms = util::now_ms();
                    }
                } else if let Some(t) =
                    s.transfer_tasks.iter_mut().find(|t| t.item_id == transfer_id)
                {
                    t.state = if ok {
                        "completed".to_string()
                    } else {
                        "failed".to_string()
                    };
                    t.transferred_bytes = if ok {
                        total_bytes.max(sent_bytes)
                    } else {
                        sent_bytes
                    };
                    if total_bytes > 0 {
                        t.total_bytes = total_bytes;
                    }
                    t.speed_bps = 0;
                    if !route_kind.is_empty() {
                        t.route_kind = route_kind;
                    }
                    t.error = error;
                    t.updated_at_ms = util::now_ms();
                }
            });
        }
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// Public Sync Control Functions
// ─────────────────────────────────────────────────────────────────────────────

pub fn test_server(server_url: &str, relay_url: &str) -> Result<ServerHealthInfo> {
    let s_url = server_url.trim().trim_end_matches('/').to_string();
    let r_url = relay_url.trim().trim_end_matches('/').to_string();
    if s_url.is_empty() {
        return Err(anyhow!("请填写协调服务器地址"));
    }

    runtime().block_on(async move {
        let client = reqwest::Client::builder()
            .tcp_nodelay(true)
            .connect_timeout(Duration::from_secs(4))
            .timeout(Duration::from_secs(6))
            .build()?;

        let started = Instant::now();
        let coord_fut = async {
            let res = client.get(format!("{}/health", s_url)).send().await;
            let ms = started.elapsed().as_millis() as u64;
            (res, ms)
        };
        let relay_fut = async {
            if r_url.is_empty() {
                None
            } else {
                Some(client.get(format!("{}/ping", r_url)).send().await)
            }
        };
        let ((coord_res, latency_ms), relay_res_opt) = tokio::join!(coord_fut, relay_fut);

        let (coordinator_ok, coord_err) = match coord_res {
            Ok(resp) if resp.status().is_success() => (true, None),
            Ok(resp) => (false, Some(format!("HTTP {}", resp.status().as_u16()))),
            Err(e) => (false, Some(e.to_string())),
        };

        let (relay_ok, relay_err) = match relay_res_opt {
            None => (false, Some("未填写中继地址".to_string())),
            Some(Ok(resp)) if resp.status().is_success() => (true, None),
            Some(Ok(resp)) => (false, Some(format!("HTTP {}", resp.status().as_u16()))),
            Some(Err(e)) => (false, Some(e.to_string())),
        };

        let message = match (coordinator_ok, relay_ok) {
            (true, true) => format!("连接正常（延迟 {} ms）", latency_ms),
            (true, false) => format!(
                "协调服正常，但中继服不可达（{}）",
                relay_err.unwrap_or_default()
            ),
            (false, true) => format!(
                "中继服正常，但协调服不可达（{}）",
                coord_err.unwrap_or_default()
            ),
            (false, false) => format!(
                "协调服不可达（{}）",
                coord_err.unwrap_or_default()
            ),
        };

        Ok(ServerHealthInfo {
            coordinator_ok,
            relay_ok,
            latency_ms,
            message,
        })
    })
}

pub fn stop_sync() -> Result<bool> {
    let prev = {
        let mut slot = session_slot()
            .lock()
            .map_err(|_| anyhow!("同步锁状态异常"))?;
        slot.take()
    };

    if let Some(session) = prev {
        let _ = session.shutdown_tx.send(true);
        session.trigger_notify.notify_waiters();
        session.drop_notify.notify_waiters();
        runtime().spawn(async move {
            p2p::clear_conn_pool(&session.conn_pool).await;
            if let Some(ep) = session.endpoint_now() {
                ep.close().await;
            }
            drop(session);
        });
    }

    update_status(|s| {
        let seq = s.library_changed_seq;
        let rev = s.remote_state_revision;
        let key_hex = s.iroh_secret_key_hex.clone();
        let kept_drops = s.drop_items.clone();
        let drop_seq = s.latest_incoming_drop_seq;
        let vault_seq = s.vault_incoming_seq;
        *s = SyncStatusSnapshot {
            running: false,
            phase: "disconnected".to_string(),
            ws_connected: false,
            iroh_secret_key_hex: key_hex,
            library_changed_seq: seq,
            remote_state_revision: rev,
            drop_items: kept_drops,
            latest_incoming_drop_seq: drop_seq,
            vault_incoming_seq: vault_seq,
            ..Default::default()
        };
    });

    Ok(true)
}

pub fn trigger_sync_now() -> bool {
    if let Ok(slot) = session_slot().lock() {
        if let Some(session) = slot.as_ref() {
            session.trigger_notify.notify_one();
            session.drop_notify.notify_one();
            return true;
        }
    }
    false
}

pub fn clear_completed_transfers() -> bool {
    update_status(|s| {
        s.transfer_tasks.retain(|t| t.state != "completed");
    });
    true
}

fn trigger_async_p2p_network_reset(session: &Arc<ActiveSession>) {
    let now = util::now_ms();
    let prev = session.last_net_reset_ms.load(Ordering::Acquire);
    if now.saturating_sub(prev) < 1500 {
        return;
    }
    if session
        .last_net_reset_ms
        .compare_exchange(prev, now, Ordering::AcqRel, Ordering::Acquire)
        .is_err()
    {
        return;
    }
    let sess_bg = session.clone();
    runtime().spawn(async move {
        p2p::clear_conn_pool(&sess_bg.conn_pool).await;
        if let Some(ep) = sess_bg.endpoint_now() {
            ep.network_change().await;
        }
    });
}

pub fn notify_network_changed() -> bool {
    let session = session_slot().lock().ok().and_then(|s| s.clone());
    if let Some(session) = session {
        // Immediately rebuild HTTP client (clears stale VPN/proxy pools) and wake WS reconnect
        // with ZERO blocking wait. iroh's UDP/relay socket re-bind runs concurrently in the
        // background and `watch_addr()` publishes any updated NAT/direct address once ready.
        session.reset_http_client();
        session.reconnect_notify.notify_one();
        trigger_async_p2p_network_reset(&session);
        return true;
    }
    false
}

pub fn update_device_name(name: String) -> Result<bool> {
    let trimmed = name.trim().to_string();
    if trimmed.is_empty() {
        return Ok(false);
    }
    let session = {
        let slot = session_slot()
            .lock()
            .map_err(|_| anyhow!("同步锁状态异常"))?;
        slot.clone()
    };
    let Some(session) = session else {
        return Ok(false);
    };

    if let Ok(mut guard) = session.device_name_lock.lock() {
        *guard = trimmed.clone();
    }
    update_status(|s| {
        for d in &mut s.devices {
            if d.is_self {
                d.name = trimmed.clone();
            }
        }
    });

    runtime().block_on(async move {
        match register_self_on_server(&session).await {
            Ok(_) => {
                session.trigger_notify.notify_one();
                Ok(true)
            }
            Err(RegisterError::Revoked) => {
                revoke_self_session(&session);
                Ok(false)
            }
            Err(RegisterError::Other(e)) => Err(e),
        }
    })
}

pub fn start_sync(mut config: SyncStartConfig) -> Result<SyncStatusSnapshot> {
    // Cleanly stop any existing sync session before starting a new one
    let _ = stop_sync();

    config.server_url = config.server_url.trim().trim_end_matches('/').to_string();
    config.relay_url = config.relay_url.trim().trim_end_matches('/').to_string();
    config.family_key = config.family_key.trim().to_string();

    if config.server_url.is_empty() || config.relay_url.is_empty() || config.family_key.is_empty() {
        return Err(anyhow!("请先配置服务器地址、中继地址和家庭主密钥"));
    }
    if config.relay_url.parse::<iroh::RelayUrl>().is_err() {
        return Err(anyhow!("中继地址无效 ({})", config.relay_url));
    }

    let auth_token = crypto::derive_auth_token(&config.family_key)?;

    let (secret_key, key_hex) = p2p::load_or_create_secret_key(
        if config.iroh_secret_key_hex.trim().is_empty() {
            None
        } else {
            Some(config.iroh_secret_key_hex.trim())
        },
    );
    config.iroh_secret_key_hex = key_hex.clone();

    let relay_url_clone = config.relay_url.clone();
    let config_for_rt = config.clone();

    runtime().block_on(async move {
        let node_id_key = secret_key.public();
        let node_id = node_id_key.to_string();

        let http = std::sync::RwLock::new(build_http_client()?);

        let (shutdown_tx, shutdown_rx) = watch::channel(false);
        let (endpoint_tx, endpoint_rx) = watch::channel(None);
        let trigger_notify = Arc::new(Notify::new());
        let drop_notify = Arc::new(Notify::new());
        let reconnect_notify = Arc::new(Notify::new());
        let device_name_lock = Arc::new(Mutex::new(config_for_rt.device_name.clone()));
        let trusted_peers = Arc::new(RwLock::new(HashSet::<String>::new()));
        let peer_names = Arc::new(std::sync::RwLock::new(HashMap::<String, String>::new()));
        let upload_tracker = Arc::new(Mutex::new(UploadTracker::default()));
        let download_tracker = Arc::new(Mutex::new(DownloadTracker::default()));
        let manifest = load_local_manifest(&config_for_rt.config_dir);
        let manifest_lock = Arc::new(Mutex::new(manifest));
        let missing_strikes = Arc::new(Mutex::new(HashMap::new()));
        let drop_history = sync_global_drop_history_from_disk(&config_for_rt.config_dir);
        let cleanup_lib_root = PathBuf::from(&config_for_rt.library_root);
        let cleanup_drop_history = drop_history.clone();

        update_status(|s| {
            s.running = true;
            s.phase = "connecting".to_string();
            s.ws_connected = false;
            s.node_id = node_id.clone();
            s.iroh_secret_key_hex = key_hex.clone();
            s.active_transfer = None;
            s.last_error = None;
            s.warning = None;
            s.drop_items = drop_history;
            s.active_download_count = 0;
            s.active_upload_count = 0;
            s.download_done_bytes = 0;
            s.download_total_bytes = 0;
            s.download_route_kind.clear();
            s.upload_done_bytes = 0;
            s.upload_total_bytes = 0;
            s.upload_route_kind.clear();
            s.vault_active_download_count = 0;
            s.vault_active_upload_count = 0;
            s.vault_download_done_bytes = 0;
            s.vault_download_total_bytes = 0;
            s.vault_upload_done_bytes = 0;
            s.vault_upload_total_bytes = 0;
            if s.remote_state_revision < config_for_rt.last_applied_state_revision {
                s.remote_state_revision = config_for_rt.last_applied_state_revision;
            }
        });

        let session = Arc::new(ActiveSession {
            config: config_for_rt.clone(),
            auth_token,
            http,
            shutdown_tx,
            trigger_notify: trigger_notify.clone(),
            drop_notify: drop_notify.clone(),
            reconnect_notify,
            device_name_lock,
            last_registered_sig: Mutex::new(String::new()),
            last_net_reset_ms: AtomicI64::new(0),
            manifest_lock,
            missing_strikes,
            download_tracker,
            node_id: node_id_key,
            endpoint_tx,
            endpoint_rx,
            conn_pool: p2p::new_conn_pool(),
            allow_rejoin_once: AtomicBool::new(config_for_rt.force_rejoin),
        });

        {
            let mut slot = session_slot()
                .lock()
                .map_err(|_| anyhow!("同步锁状态异常"))?;
            *slot = Some(session.clone());
        }

        // Spawn WebSocket listener + reconnect loop FIRST (runs immediately in parallel with
        // iroh P2P socket binding so Windows WMI / Android netmon NEVER delays coordinator login!)
        let ws_session = session.clone();
        let ws_trusted = trusted_peers.clone();
        let ws_peer_names = peer_names.clone();
        let mut ws_shutdown = shutdown_rx.clone();
        tokio::spawn(async move {
            run_ws_loop(ws_session, ws_trusted, ws_peer_names, &mut ws_shutdown).await;
        });

        // Spawn dedicated Quick Drop loop (never blocked by large library sync transfers!)
        let drop_session = session.clone();
        let drop_trusted = trusted_peers.clone();
        let mut drop_shutdown = shutdown_rx.clone();
        tokio::spawn(async move {
            run_drop_loop(drop_session, drop_trusted, &mut drop_shutdown).await;
        });

        // Spawn main reconciliation + P2P sync loop
        let sync_session = session.clone();
        let sync_trusted = trusted_peers.clone();
        let sync_peer_names = peer_names.clone();
        let mut sync_shutdown = shutdown_rx.clone();
        tokio::spawn(async move {
            run_sync_loop(sync_session, sync_trusted, sync_peer_names, &mut sync_shutdown).await;
        });

        // Bind iroh P2P endpoint completely off the critical startup path (avoids Windows WMI /
        // Android netlink cold-start stalls blocking coordinator registration & WebSocket).
        let bind_session = session.clone();
        let bind_trusted = trusted_peers;
        let bind_peer_names = peer_names;
        let bind_upload_tracker = upload_tracker;
        let mut bind_shutdown = shutdown_rx;
        tokio::spawn(async move {
            let ep = tokio::select! {
                _ = bind_shutdown.changed() => { return; }
                res = p2p::bind_iroh_endpoint(secret_key, &relay_url_clone) => {
                    match res {
                        Ok(ep) => ep,
                        Err(e) => {
                            update_status(|s| {
                                if s.warning.is_none() {
                                    s.warning = Some(format!("P2P 端点初始化失败: {}", e));
                                }
                            });
                            return;
                        }
                    }
                }
            };
            if *bind_shutdown.borrow() || !is_current_session(&bind_session) {
                ep.close().await;
                return;
            }
            let _ = bind_session.endpoint_tx.send(Some(ep.clone()));

            // Spawn iroh incoming P2P/relay file-serving loop
            let accept_handle = p2p::spawn_accept_loop(
                ep.clone(),
                PathBuf::from(&bind_session.config.library_root),
                bind_trusted,
                Some(bind_session.trigger_notify.clone()),
                Arc::new(move |ev| handle_upload_event(ev, &bind_upload_tracker, &bind_peer_names)),
            );

            // If WS already completed initial registration using the relay-only EndpointAddr,
            // publish our newly bound LAN/local addresses right away.
            let already_registered = bind_session
                .last_registered_sig
                .lock()
                .map(|g| !g.is_empty())
                .unwrap_or(false);
            if already_registered {
                if let Ok((_, _, cur_sig)) = current_registration_signature(&bind_session) {
                    let unchanged = bind_session
                        .last_registered_sig
                        .lock()
                        .map(|g| *g == cur_sig)
                        .unwrap_or(false);
                    if !unchanged {
                        let _ = register_self_on_server(&bind_session).await;
                    }
                }
            }

            // Watch iroh EndpointAddr changes (e.g. when QAD discovers public NAT IP:port)
            // and publish coalesced address updates to the coordinator so peers can hole-punch!
            use iroh::Watcher as _;
            let mut watcher = ep.watch_addr();
            loop {
                tokio::select! {
                    _ = bind_shutdown.changed() => { break; }
                    res = watcher.updated() => {
                        if res.is_err() {
                            break;
                        }
                        let debounce = tokio::time::sleep(Duration::from_millis(180));
                        tokio::pin!(debounce);
                        loop {
                            tokio::select! {
                                _ = bind_shutdown.changed() => {
                                    accept_handle.abort();
                                    return;
                                }
                                _ = &mut debounce => { break; }
                                r2 = watcher.updated() => {
                                    if r2.is_err() {
                                        accept_handle.abort();
                                        return;
                                    }
                                }
                            }
                        }
                        let has_registered = bind_session
                            .last_registered_sig
                            .lock()
                            .map(|g| !g.is_empty())
                            .unwrap_or(false);
                        if !has_registered {
                            continue;
                        }
                        if let Ok((_, _, cur_sig)) = current_registration_signature(&bind_session) {
                            let unchanged = bind_session
                                .last_registered_sig
                                .lock()
                                .map(|g| *g == cur_sig)
                                .unwrap_or(false);
                            if !unchanged {
                                let _ = register_self_on_server(&bind_session).await;
                            }
                        }
                    }
                }
            }
            accept_handle.abort();
        });

        // Defer stale temp & orphan outbox housekeeping off the critical startup path
        tokio::task::spawn_blocking(move || {
            p2p::cleanup_stale_tmp(&cleanup_lib_root);
            quick_drop::cleanup_orphan_outbox_blobs_with_grace(
                &cleanup_lib_root,
                &cleanup_drop_history,
                Duration::from_secs(60),
            );
        });

        Ok(get_status())
    })
}

pub fn push_global_state(json_payload: String, known_revision: u64) -> Result<u64> {
    let session = {
        let slot = session_slot()
            .lock()
            .map_err(|_| anyhow!("同步锁状态异常"))?;
        slot.clone()
    }
    .ok_or_else(|| anyhow!("云同步未开启"))?;

    let enc_payload = crypto::encrypt_str(&session.config.family_key, &json_payload)?;
    let url = format!("{}/api/v1/state/push", session.config.server_url);
    let bearer = format!("Bearer {}", session.auth_token);
    let req_body = PushGlobalStateReq {
        device_id: session.config.device_id.clone(),
        revision: known_revision + 1,
        enc_payload,
    };

    let blob: GlobalStateBlobWire = runtime().block_on(async move {
        let resp = session
            .http_client()
            .post(&url)
            .header("Authorization", bearer)
            .json(&req_body)
            .send()
            .await?;
        if !resp.status().is_success() {
            return Err(anyhow!("推送全局状态失败: HTTP {}", resp.status().as_u16()));
        }
        Ok::<GlobalStateBlobWire, anyhow::Error>(resp.json().await?)
    })?;

    update_status(|s| {
        if blob.revision > s.remote_state_revision {
            s.remote_state_revision = blob.revision;
        }
    });
    Ok(blob.revision)
}

pub fn emit_delete(rel_paths: Vec<String>) -> Result<u32> {
    let session = {
        let slot = session_slot()
            .lock()
            .map_err(|_| anyhow!("同步锁状态异常"))?;
        slot.clone()
    };

    let Some(session) = session else {
        return Ok(0);
    };

    if !session.config.sync_delete_enabled {
        return Ok(0);
    }

    let normalized_targets: Vec<String> = rel_paths
        .into_iter()
        .map(|p| p.replace('\\', "/").trim_matches('/').to_string())
        .filter(|p| !p.is_empty())
        .collect();

    if normalized_targets.is_empty() {
        return Ok(0);
    }

    let subscribed: HashSet<&str> = session
        .config
        .subscribed_categories
        .iter()
        .map(|s| s.as_str())
        .collect();

    let mut marked = 0u32;
    let mut removed_unsubscribed = false;
    {
        let mut mf = session
            .manifest_lock
            .lock()
            .map_err(|_| anyhow!("本地清单锁异常"))?;
        let mut unsubscribed_ids_to_drop: Vec<String> = Vec::new();
        for entry in mf.entries.values_mut() {
            let entry_rel = entry.rel_path.replace('\\', "/");
            let matches = normalized_targets.iter().any(|t| {
                entry_rel == *t || entry_rel.starts_with(&format!("{}/", t))
            });
            if matches && !entry.deleted {
                if !subscribed.contains(entry.category.as_str()) {
                    // Category sync is turned OFF on this device: NEVER plant a dormant deletion tombstone
                    // (which would otherwise wipe other devices if the user re-enables this category later!).
                    unsubscribed_ids_to_drop.push(entry.item_id.clone());
                    continue;
                }
                entry.deleted = true;
                entry.revision += 1;
                entry.pending_delete_push = true;
                entry.modified_ms = util::now_ms();
                if let Ok(mut strikes) = session.missing_strikes.lock() {
                    strikes.remove(&entry.item_id);
                }
                marked += 1;
            }
        }
        for drop_id in unsubscribed_ids_to_drop {
            mf.entries.remove(&drop_id);
            if let Ok(mut strikes) = session.missing_strikes.lock() {
                strikes.remove(&drop_id);
            }
            removed_unsubscribed = true;
        }
        if marked > 0 || removed_unsubscribed {
            save_local_manifest(&session.config.config_dir, &mf);
        }
    }

    if marked > 0 {
        session.trigger_notify.notify_one();
    }
    Ok(marked)
}

pub fn remove_device(device_id: String) -> Result<bool> {
    let target = device_id.trim().to_string();
    if target.is_empty() {
        return Ok(false);
    }
    let session = {
        let slot = session_slot()
            .lock()
            .map_err(|_| anyhow!("同步锁状态异常"))?;
        slot.clone()
    }
    .ok_or_else(|| anyhow!("云同步未开启"))?;

    let url = format!("{}/api/v1/device/remove", session.config.server_url);
    let bearer = format!("Bearer {}", session.auth_token);
    let body = serde_json::json!({ "device_id": target });

    runtime().block_on(async move {
        let resp = session
            .http_client()
            .post(&url)
            .header("Authorization", bearer)
            .json(&body)
            .send()
            .await?;
        if !resp.status().is_success() {
            return Err(anyhow!("注销设备失败: HTTP {}", resp.status().as_u16()));
        }
        Ok::<(), anyhow::Error>(())
    })?;

    update_status(|s| {
        s.devices.retain(|d| d.device_id != device_id);
    });
    if let Ok(slot) = session_slot().lock() {
        if let Some(sess) = slot.as_ref() {
            sess.trigger_notify.notify_one();
            sess.drop_notify.notify_one();
        }
    }
    Ok(true)
}

// ─────────────────────────────────────────────────────────────────────────────
// Quick Drop (AiO 互传) — Zero-Cloud-Storage E2EE Staging & History APIs
// ─────────────────────────────────────────────────────────────────────────────

fn publish_drop_items_to_status(items: &[DropTransferItem]) {
    let mut sorted = items.to_vec();
    quick_drop::sort_and_trim_history(&mut sorted);
    update_status(|s| {
        let mut merged = sorted;
        // Preserve transient incoming waiting/transferring items AND live outgoing upload progress
        for existing in &s.drop_items {
            if existing.direction == "incoming"
                && (existing.state == "waiting" || existing.state == "transferring")
                && !merged.iter().any(|m| m.drop_id == existing.drop_id)
            {
                merged.push(existing.clone());
            } else if existing.direction == "outgoing" && existing.state == "transferring" {
                if let Some(m) = merged.iter_mut().find(|m| m.drop_id == existing.drop_id) {
                    if m.state == "waiting" {
                        m.state = "transferring".to_string();
                        m.transferred_bytes = existing.transferred_bytes.max(m.transferred_bytes);
                        m.speed_bps = existing.speed_bps;
                        if !existing.route_kind.is_empty() {
                            m.route_kind = existing.route_kind.clone();
                        }
                    }
                }
            }
        }
        quick_drop::sort_and_trim_history(&mut merged);
        s.drop_items = merged;
    });
}

/// Loads `drop_history.json` into the process-wide store, merging with any in-memory entries
/// (never wiping memory on transient Windows file read locks) and publishing to `LATEST_STATUS`.
fn sync_global_drop_history_from_disk(config_dir: &str) -> Vec<DropTransferItem> {
    let trimmed = config_dir.trim();
    let Ok(mut store) = drop_history_slot().lock() else {
        return Vec::new();
    };
    if !trimmed.is_empty() {
        let switching_dir = !store.config_dir.is_empty() && store.config_dir != trimmed;
        match quick_drop::load_drop_history_strict(trimmed) {
            Ok(Some(disk_items)) => {
                if switching_dir || !store.loaded {
                    store.items = if switching_dir {
                        disk_items
                    } else {
                        quick_drop::merge_drop_histories(&store.items, &disk_items)
                    };
                } else if !disk_items.is_empty() {
                    store.items = quick_drop::merge_drop_histories(&store.items, &disk_items);
                }
                store.config_dir = trimmed.to_string();
                store.loaded = true;
            }
            Ok(None) => {
                if switching_dir {
                    store.items.clear();
                }
                store.config_dir = trimmed.to_string();
                store.loaded = true;
            }
            Err(_) => {
                // Transient read lock on Windows: keep existing in-memory history intact!
                if store.config_dir.is_empty() {
                    store.config_dir = trimmed.to_string();
                }
            }
        }
    }
    let snapshot = store.items.clone();
    drop(store);
    publish_drop_items_to_status(&snapshot);
    snapshot
}

/// Atomically mutates the process-wide Quick Drop history under one mutex, persists it to disk,
/// and publishes it to `LATEST_STATUS`.
fn mutate_global_drop_history<F>(config_dir: &str, mutator: F) -> Vec<DropTransferItem>
where
    F: FnOnce(&mut Vec<DropTransferItem>) -> bool,
{
    let trimmed = config_dir.trim();
    let Ok(mut store) = drop_history_slot().lock() else {
        return Vec::new();
    };
    if !trimmed.is_empty() && (!store.loaded || store.config_dir != trimmed) {
        let switching_dir = !store.config_dir.is_empty() && store.config_dir != trimmed;
        if let Ok(Some(disk_items)) = quick_drop::load_drop_history_strict(trimmed) {
            store.items = if switching_dir {
                disk_items
            } else {
                quick_drop::merge_drop_histories(&store.items, &disk_items)
            };
        } else if switching_dir {
            store.items.clear();
        }
        store.config_dir = trimmed.to_string();
        store.loaded = true;
    }
    let effective_dir = if !trimmed.is_empty() {
        trimmed.to_string()
    } else {
        store.config_dir.clone()
    };
    let dirty = mutator(&mut store.items);
    quick_drop::sort_and_trim_history(&mut store.items);
    let snapshot = store.items.clone();
    if dirty && !effective_dir.is_empty() {
        quick_drop::save_drop_history(&effective_dir, &snapshot);
    }
    drop(store);
    if dirty {
        publish_drop_items_to_status(&snapshot);
    }
    snapshot
}

fn has_completed_drop_in_history(drop_id: &str) -> bool {
    drop_history_slot()
        .lock()
        .ok()
        .map(|store| {
            store
                .items
                .iter()
                .any(|x| x.drop_id == drop_id && x.state == "completed")
        })
        .unwrap_or(false)
}

pub fn load_drop_history_snapshot(config_dir: &str) -> Vec<DropTransferItem> {
    sync_global_drop_history_from_disk(config_dir);
    get_status().drop_items
}

fn current_device_name(session: &ActiveSession) -> String {
    session
        .device_name_lock
        .lock()
        .map(|g| g.clone())
        .unwrap_or_else(|_| session.config.device_name.clone())
}

fn resolve_device_names(target_ids: &[String]) -> Vec<String> {
    let devices = get_status().devices;
    target_ids
        .iter()
        .map(|tid| {
            devices
                .iter()
                .find(|d| d.device_id == *tid)
                .map(|d| d.name.clone())
                .unwrap_or_else(|| "其他设备".to_string())
        })
        .collect()
}

pub fn drop_send_text(target_device_ids: Vec<String>, text: String) -> Result<DropTransferItem> {
    if text.trim().is_empty() {
        return Err(anyhow!("发送内容不能为空"));
    }
    let session = {
        let slot = session_slot()
            .lock()
            .map_err(|_| anyhow!("同步锁状态异常"))?;
        slot.clone()
    }
    .ok_or_else(|| anyhow!("请先在设置中连接私有云后再使用 AiO 互传"))?;

    let _send_fence = DropSendFence::enter();
    let drop_id = quick_drop::generate_drop_id();
    let _send_fence = DropSendFence::enter();
    let lib_root = PathBuf::from(&session.config.library_root);
    let now = util::now_ms();
    let bytes = text.as_bytes();
    let is_inline = bytes.len() <= quick_drop::MAX_INLINE_TEXT_BYTES;

    let (kind, title, local_path, size_bytes, enc_meta, staged_blob) = if is_inline {
        let hash = blake3::hash(bytes).to_hex().to_string();
        let meta = quick_drop::DecryptedDropMeta {
            filename: String::new(),
            kind: "text".to_string(),
            size_bytes: bytes.len() as u64,
            content_hash: hash,
            text_body: Some(text.clone()),
            outbox_rel_path: String::new(),
            vault_pkg_key_b64: None,
        };
        let enc = crypto::encrypt_json(&session.config.family_key, &meta)?;
        (
            "text".to_string(),
            quick_drop::make_text_preview_title(&text),
            None,
            bytes.len() as u64,
            enc,
            false,
        )
    } else {
        // Large text paste (> 64KB): stage automatically as a UTF-8 .txt file via P2P outbox
        let fname = format!("文本片段_{}.txt", now);
        let (sz, hash, _) = quick_drop::stage_bytes_to_outbox(&lib_root, &drop_id, bytes)?;
        let rel = quick_drop::outbox_rel_path(&drop_id);
        let meta = quick_drop::DecryptedDropMeta {
            filename: fname.clone(),
            kind: "file".to_string(),
            size_bytes: sz,
            content_hash: hash,
            text_body: None,
            outbox_rel_path: rel,
            vault_pkg_key_b64: None,
        };
        let enc = crypto::encrypt_json(&session.config.family_key, &meta)?;
        ("file".to_string(), fname, None, sz, enc, true)
    };

    let req_body = CreateDropReqWire {
        drop_id: drop_id.clone(),
        from_device_id: session.config.device_id.clone(),
        target_device_ids,
        kind: kind.clone(),
        enc_meta,
        size_bytes,
    };
    let url = format!("{}/api/v1/drop/create", session.config.server_url);
    let bearer = format!("Bearer {}", session.auth_token);

    let created_res: Result<DropRecordWire> = runtime().block_on(async {
        let resp = session
            .http_client()
            .post(&url)
            .header("Authorization", bearer)
            .json(&req_body)
            .send()
            .await?;
        if resp.status() == reqwest::StatusCode::BAD_REQUEST {
            return Err(anyhow!("当前房间暂无可接收的其他已配对设备"));
        }
        if resp.status() == reqwest::StatusCode::NOT_FOUND {
            return Err(anyhow!("私有云服务端尚未升级至支持互传的版本（需 v0.4.0+）"));
        }
        if !resp.status().is_success() {
            return Err(anyhow!("发起互传失败: HTTP {}", resp.status().as_u16()));
        }
        Ok(resp.json::<DropRecordWire>().await?)
    });

    let rec = match created_res {
        Ok(r) => r,
        Err(e) => {
            if staged_blob {
                quick_drop::remove_outbox_blob(&lib_root, &drop_id);
            }
            return Err(e);
        }
    };

    let target_names = resolve_device_names(&rec.target_device_ids);
    let item = DropTransferItem {
        drop_id: rec.drop_id,
        direction: "outgoing".to_string(),
        kind,
        title,
        text_content: if is_inline { Some(text) } else { None },
        local_path,
        from_device_id: session.config.device_id.clone(),
        from_device_name: current_device_name(&session),
        target_device_ids: rec.target_device_ids,
        target_device_names: target_names,
        acked_device_ids: rec.acked_device_ids,
        state: "waiting".to_string(),
        transferred_bytes: if is_inline { size_bytes } else { 0 },
        total_bytes: size_bytes,
        speed_bps: 0,
        route_kind: String::new(),
        error: None,
        created_at_ms: if rec.created_at_ms > 0 { rec.created_at_ms } else { now },
        updated_at_ms: now,
    };

    mutate_global_drop_history(&session.config.config_dir, |hist| {
        hist.retain(|x| x.drop_id != item.drop_id);
        hist.insert(0, item.clone());
        true
    });
    session.drop_notify.notify_one();
    Ok(item)
}

pub fn drop_send_files(
    target_device_ids: Vec<String>,
    abs_paths: Vec<String>,
) -> Result<Vec<DropTransferItem>> {
    let session = {
        let slot = session_slot()
            .lock()
            .map_err(|_| anyhow!("同步锁状态异常"))?;
        slot.clone()
    }
    .ok_or_else(|| anyhow!("请先在设置中连接私有云后再使用 AiO 互传"))?;

    let valid_files: Vec<PathBuf> = abs_paths
        .into_iter()
        .map(PathBuf::from)
        .filter(|p| p.is_file())
        .collect();
    if valid_files.is_empty() {
        return Err(anyhow!("未找到可发送的有效文件（暂不支持直接发送文件夹）"));
    }

    let _send_fence = DropSendFence::enter();
    let lib_root = PathBuf::from(&session.config.library_root);
    let self_name = current_device_name(&session);
    let url = format!("{}/api/v1/drop/create", session.config.server_url);
    let bearer = format!("Bearer {}", session.auth_token);

    let mut created_items = Vec::with_capacity(valid_files.len());

    for src_path in valid_files {
        let _send_fence = DropSendFence::enter();
    let drop_id = quick_drop::generate_drop_id();
        let raw_name = src_path
            .file_name()
            .map(|s| s.to_string_lossy().to_string())
            .unwrap_or_else(|| "file".to_string());
        let safe_name = quick_drop::sanitize_drop_filename(&raw_name);
        let kind = if util::is_image_ext(&src_path) {
            "image".to_string()
        } else {
            "file".to_string()
        };

        let (size_bytes, content_hash, _) =
            quick_drop::stage_file_to_outbox(&lib_root, &drop_id, &src_path)?;
        let outbox_rel = quick_drop::outbox_rel_path(&drop_id);
        let meta = quick_drop::DecryptedDropMeta {
            filename: safe_name.clone(),
            kind: kind.clone(),
            size_bytes,
            content_hash,
            text_body: None,
            outbox_rel_path: outbox_rel,
            vault_pkg_key_b64: None,
        };
        let enc_meta = match crypto::encrypt_json(&session.config.family_key, &meta) {
            Ok(enc) => enc,
            Err(e) => {
                quick_drop::remove_outbox_blob(&lib_root, &drop_id);
                return Err(e);
            }
        };

        let req_body = CreateDropReqWire {
            drop_id: drop_id.clone(),
            from_device_id: session.config.device_id.clone(),
            target_device_ids: target_device_ids.clone(),
            kind: kind.clone(),
            enc_meta,
            size_bytes,
        };

        let rec_res: Result<DropRecordWire> = runtime().block_on(async {
            let resp = session
                .http_client()
                .post(&url)
                .header("Authorization", &bearer)
                .json(&req_body)
                .send()
                .await?;
            if resp.status() == reqwest::StatusCode::BAD_REQUEST {
                return Err(anyhow!("当前房间暂无可接收的其他已配对设备"));
            }
            if resp.status() == reqwest::StatusCode::NOT_FOUND {
                return Err(anyhow!("私有云服务端尚未升级至支持互传的版本（需 v0.4.0+）"));
            }
            if !resp.status().is_success() {
                return Err(anyhow!("发起互传失败: HTTP {}", resp.status().as_u16()));
            }
            Ok(resp.json::<DropRecordWire>().await?)
        });

        let rec = match rec_res {
            Ok(r) => r,
            Err(e) => {
                quick_drop::remove_outbox_blob(&lib_root, &drop_id);
                return Err(e);
            }
        };

        let now = util::now_ms();
        let target_names = resolve_device_names(&rec.target_device_ids);
        let item = DropTransferItem {
            drop_id: rec.drop_id,
            direction: "outgoing".to_string(),
            kind,
            title: safe_name,
            text_content: None,
            local_path: Some(src_path.to_string_lossy().to_string()),
            from_device_id: session.config.device_id.clone(),
            from_device_name: self_name.clone(),
            target_device_ids: rec.target_device_ids,
            target_device_names: target_names,
            acked_device_ids: rec.acked_device_ids,
            state: "waiting".to_string(),
            transferred_bytes: 0,
            total_bytes: size_bytes,
            speed_bps: 0,
            route_kind: String::new(),
            error: None,
            created_at_ms: if rec.created_at_ms > 0 { rec.created_at_ms } else { now },
            updated_at_ms: now,
        };

        mutate_global_drop_history(&session.config.config_dir, |hist| {
            hist.retain(|x| x.drop_id != item.drop_id);
            hist.insert(0, item.clone());
            true
        });
        created_items.push(item);
    }

    session.drop_notify.notify_one();
    Ok(created_items)
}

/// Silently packages an unlocked Vault work into an AIOV-encrypted transfer blob and sends it
/// directly to explicitly chosen paired device(s) — zero drop history, zero public library files.
pub fn vault_drop_send(
    category: String,
    item_id: String,
    target_device_ids: Vec<String>,
) -> Result<bool> {
    if !vault::is_unlocked() {
        return Err(anyhow!("隐私空间尚未解锁"));
    }
    let targets: Vec<String> = target_device_ids
        .into_iter()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect();
    if targets.is_empty() {
        return Err(anyhow!("请至少选择一台目标接收设备"));
    }
    let session = {
        let slot = session_slot()
            .lock()
            .map_err(|_| anyhow!("同步锁状态异常"))?;
        slot.clone()
    }
    .ok_or_else(|| anyhow!("请先连接私有云后再使用隐私互传"))?;

    let _send_fence = DropSendFence::enter();
    let drop_id = quick_drop::generate_vault_drop_id();
    let lib_root = PathBuf::from(&session.config.library_root);
    let outbox_abs = quick_drop::outbox_abs_path(&lib_root, &drop_id);

    let (size_bytes, content_hash, mut pkg_key) =
        vault::export_vault_item_to_encrypted_package(&category, &item_id, &outbox_abs)?;
    let pkg_key_b64 = URL_SAFE_NO_PAD.encode(pkg_key);
    for b in &mut pkg_key {
        unsafe { std::ptr::write_volatile(b, 0) };
    }

    let outbox_rel = quick_drop::outbox_rel_path(&drop_id);
    let meta = quick_drop::DecryptedDropMeta {
        filename: "vault_pkg.bin".to_string(),
        kind: "vault_pkg".to_string(),
        size_bytes,
        content_hash,
        text_body: None,
        outbox_rel_path: outbox_rel,
        vault_pkg_key_b64: Some(pkg_key_b64),
    };
    let enc_meta = match crypto::encrypt_json(&session.config.family_key, &meta) {
        Ok(enc) => enc,
        Err(e) => {
            quick_drop::remove_outbox_blob(&lib_root, &drop_id);
            return Err(e);
        }
    };

    // Wire `kind` stays "file" so existing coordinator deployments require zero server changes
    // and cannot even distinguish silent vault drops from regular file drops.
    let req_body = CreateDropReqWire {
        drop_id: drop_id.clone(),
        from_device_id: session.config.device_id.clone(),
        target_device_ids: targets,
        kind: "file".to_string(),
        enc_meta,
        size_bytes,
    };
    let url = format!("{}/api/v1/drop/create", session.config.server_url);
    let bearer = format!("Bearer {}", session.auth_token);

    let send_res: Result<()> = runtime().block_on(async {
        let resp = session
            .http_client()
            .post(&url)
            .header("Authorization", &bearer)
            .json(&req_body)
            .send()
            .await?;
        if resp.status() == reqwest::StatusCode::BAD_REQUEST {
            return Err(anyhow!("所选接收设备不可用或已离线注销"));
        }
        if resp.status() == reqwest::StatusCode::NOT_FOUND {
            return Err(anyhow!("私有云服务端版本过旧，暂不支持隐私互传"));
        }
        if !resp.status().is_success() {
            return Err(anyhow!("发起隐私互传失败: HTTP {}", resp.status().as_u16()));
        }
        Ok(())
    });

    if let Err(e) = send_res {
        quick_drop::remove_outbox_blob(&lib_root, &drop_id);
        return Err(e);
    }

    session.drop_notify.notify_one();
    Ok(true)
}

pub fn drop_cancel(drop_id: String) -> Result<bool> {
    let clean_id = drop_id.trim().to_string();
    if clean_id.is_empty() {
        return Ok(false);
    }
    let session = {
        let slot = session_slot()
            .lock()
            .map_err(|_| anyhow!("同步锁状态异常"))?;
        slot.clone()
    };

    if let Some(session) = session {
        let url = format!("{}/api/v1/drop/cancel", session.config.server_url);
        let bearer = format!("Bearer {}", session.auth_token);
        let body = CancelDropReqWire {
            drop_id: clean_id.clone(),
            device_id: session.config.device_id.clone(),
        };
        let _ = runtime().block_on(async {
            let _ = session
                .http_client()
                .post(&url)
                .header("Authorization", bearer)
                .json(&body)
                .send()
                .await;
        });

        quick_drop::remove_outbox_blob(Path::new(&session.config.library_root), &clean_id);
        quick_drop::remove_drop_thumb(&session.config.config_dir, &clean_id);
        mutate_global_drop_history(&session.config.config_dir, |hist| {
            let before = hist.len();
            hist.retain(|x| x.drop_id != clean_id);
            hist.len() != before
        });
        update_status(|s| {
            s.drop_items.retain(|x| x.drop_id != clean_id);
        });
        session.drop_notify.notify_one();
        return Ok(true);
    }

    update_status(|s| {
        s.drop_items.retain(|x| x.drop_id != clean_id);
    });
    Ok(true)
}

pub fn drop_clear_history(config_dir: &str, drop_id: Option<String>) -> bool {
    let target = drop_id
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());

    let effective_dir = if !config_dir.trim().is_empty() {
        config_dir.trim().to_string()
    } else {
        session_slot()
            .lock()
            .ok()
            .and_then(|s| s.as_ref().map(|sess| sess.config.config_dir.clone()))
            .unwrap_or_default()
    };

    if let Some(ref tid) = target {
        quick_drop::remove_drop_thumb(&effective_dir, tid);
    }

    mutate_global_drop_history(&effective_dir, |hist| {
        if let Some(ref tid) = target {
            hist.retain(|x| {
                x.drop_id != *tid || x.state == "waiting" || x.state == "transferring"
            });
        } else {
            hist.retain(|x| x.state == "waiting" || x.state == "transferring");
        }
        true
    });
    true
}

// ─────────────────────────────────────────────────────────────────────────────
// Background Loops (WebSocket Presence + Periodic/Triggered Sync Engine)
// ─────────────────────────────────────────────────────────────────────────────

fn revoke_self_session(session: &Arc<ActiveSession>) {
    let _ = session.shutdown_tx.send(true);
    session.trigger_notify.notify_waiters();
    session.drop_notify.notify_waiters();
    if let Ok(mut slot) = session_slot().lock() {
        if let Some(cur) = slot.as_ref() {
            if Arc::ptr_eq(cur, session) {
                slot.take();
            }
        }
    }
    if let Some(ep) = session.endpoint_now() {
        tokio::spawn(async move {
            ep.close().await;
        });
    }
    update_status(|s| {
        s.running = false;
        s.ws_connected = false;
        s.phase = "revoked".to_string();
        s.active_transfer = None;
        s.active_download_count = 0;
        s.active_upload_count = 0;
        s.download_done_bytes = 0;
        s.download_total_bytes = 0;
        s.download_route_kind.clear();
        s.upload_done_bytes = 0;
        s.upload_total_bytes = 0;
        s.upload_route_kind.clear();
        s.vault_active_download_count = 0;
        s.vault_active_upload_count = 0;
        s.vault_download_done_bytes = 0;
        s.vault_download_total_bytes = 0;
        s.vault_upload_done_bytes = 0;
        s.vault_upload_total_bytes = 0;
        s.last_error = Some("本机已被其他设备注销".to_string());
    });
}

enum RegisterError {
    Revoked,
    Other(anyhow::Error),
}

fn current_registration_signature(session: &ActiveSession) -> Result<(String, String, String)> {
    let current_name = session
        .device_name_lock
        .lock()
        .map(|g| g.clone())
        .unwrap_or_else(|_| session.config.device_name.clone());
    let published_addr = session.current_published_addr();
    let raw_addr_json = serde_json::to_string(&published_addr)?;
    let sig = format!("{}|{}", current_name, raw_addr_json);
    Ok((current_name, raw_addr_json, sig))
}

async fn register_self_on_server(
    session: &ActiveSession,
) -> std::result::Result<SnapshotResponseWire, RegisterError> {
    let (current_name, raw_addr_json, sig) =
        current_registration_signature(session).map_err(RegisterError::Other)?;
    let enc_name = crypto::encrypt_str(&session.config.family_key, &current_name)
        .map_err(RegisterError::Other)?;
    let enc_addr_json = crypto::encrypt_str(&session.config.family_key, &raw_addr_json)
        .map_err(RegisterError::Other)?;
    let force_rejoin = session.allow_rejoin_once.swap(false, Ordering::AcqRel);

    let body = RegisterDeviceReq {
        device_id: session.config.device_id.clone(),
        enc_name,
        node_id: session.node_id.to_string(),
        iroh_addr_json: enc_addr_json,
        subscribed_categories: session.config.subscribed_categories.clone(),
        force_rejoin,
        device_type: session.config.device_type.clone(),
    };

    let resp = session
        .http_client()
        .post(format!("{}/api/v1/device/register", session.config.server_url))
        .header("Authorization", format!("Bearer {}", session.auth_token))
        .json(&body)
        .send()
        .await
        .map_err(|e| RegisterError::Other(e.into()))?;

    if resp.status() == reqwest::StatusCode::GONE {
        return Err(RegisterError::Revoked);
    }
    if !resp.status().is_success() {
        return Err(RegisterError::Other(anyhow!(
            "注册设备失败: HTTP {}",
            resp.status().as_u16()
        )));
    }
    let snap: SnapshotResponseWire = resp
        .json()
        .await
        .map_err(|e| RegisterError::Other(e.into()))?;
    if let Ok(mut guard) = session.last_registered_sig.lock() {
        *guard = sig;
    }
    Ok(snap)
}

async fn apply_snapshot_devices_and_state(
    session: &Arc<ActiveSession>,
    trusted_peers: &Arc<RwLock<HashSet<String>>>,
    peer_names: &Arc<std::sync::RwLock<HashMap<String, String>>>,
    snapshot: &SnapshotResponseWire,
    update_status_devices: bool,
) -> (
    Vec<SyncDeviceInfo>,
    HashMap<String, String>,
    HashMap<String, String>,
) {
    let cfg = &session.config;
    let mut device_infos = Vec::with_capacity(snapshot.devices.len());
    let mut device_name_map: HashMap<String, String> = HashMap::new();
    let mut online_peer_addrs: HashMap<String, String> = HashMap::new();

    {
        let mut peer_set = trusted_peers.write().await;
        for dev in &snapshot.devices {
            if !dev.node_id.is_empty() {
                peer_set.insert(dev.node_id.clone());
            }
        }
    }

    for dev in &snapshot.devices {
        let name = crypto::decrypt_str(&cfg.family_key, &dev.enc_name)
            .unwrap_or_else(|_| "未知设备".to_string());
        device_name_map.insert(dev.device_id.clone(), name.clone());
        if !dev.node_id.is_empty() {
            if let Ok(mut pm) = peer_names.write() {
                pm.insert(dev.node_id.clone(), name.clone());
            }
        }

        if dev.online && dev.device_id != cfg.device_id {
            if let Ok(plain_addr) = crypto::decrypt_str(&cfg.family_key, &dev.iroh_addr_json) {
                online_peer_addrs.insert(dev.device_id.clone(), plain_addr);
            } else if dev.iroh_addr_json.trim_start().starts_with('{') {
                online_peer_addrs.insert(dev.device_id.clone(), dev.iroh_addr_json.clone());
            }
        }

        let inferred_type = if !dev.device_type.trim().is_empty() {
            dev.device_type.trim().to_string()
        } else if dev.device_id.starts_with("win_") {
            "pc".to_string()
        } else {
            "phone".to_string()
        };

        device_infos.push(SyncDeviceInfo {
            device_id: dev.device_id.clone(),
            name,
            device_type: inferred_type,
            online: dev.online,
            last_seen_ms: dev.last_seen_ms,
            registered_at_ms: if dev.registered_at_ms > 0 {
                dev.registered_at_ms
            } else {
                dev.last_seen_ms
            },
            subscribed_categories: dev.subscribed_categories.clone(),
            is_self: dev.device_id == cfg.device_id,
        });
    }
    device_infos.sort_by(|a, b| {
        a.registered_at_ms
            .cmp(&b.registered_at_ms)
            .then_with(|| a.device_id.cmp(&b.device_id))
    });

    if update_status_devices && !device_infos.is_empty() {
        let mut status_devices = device_infos.clone();
        update_status(|s| {
            if s.ws_connected {
                for d in &mut status_devices {
                    if d.is_self {
                        d.online = true;
                    }
                }
            }
            s.devices = status_devices;
        });
    }

    // Quietly pre-warm pooled P2P connections to online peers so UDP hole-punching
    // finishes in the background before actual file transfers start.
    for addr_json in online_peer_addrs.values() {
        let sess_pw = session.clone();
        let addr_clone = addr_json.clone();
        let relay_clone = Some(cfg.relay_url.clone());
        tokio::spawn(async move {
            if let Ok(ep) = sess_pw.wait_endpoint().await {
                p2p::prewarm_peer(ep, sess_pw.conn_pool.clone(), addr_clone, relay_clone).await;
            }
        });
    }

    // Decrypt remote GlobalState if newer than local, then ACK asynchronously so
    // coordinator purges once all devices sync without adding an extra serial RTT.
    if let Some(gs) = &snapshot.global_state {
        let current_known_rev = get_status().remote_state_revision;
        let mut should_ack = false;
        if gs.revision > current_known_rev && gs.updated_by != cfg.device_id {
            if let Ok(plain_json) = crypto::decrypt_str(&cfg.family_key, &gs.enc_payload) {
                update_status(|s| {
                    s.remote_state_revision = gs.revision;
                    s.remote_state_json = Some(plain_json);
                });
                should_ack = true;
            }
        } else if gs.revision > current_known_rev {
            update_status(|s| {
                s.remote_state_revision = gs.revision;
            });
            should_ack = true;
        } else {
            should_ack = true;
        }

        if should_ack {
            let http = session.http_client();
            let ack_url = format!("{}/api/v1/state/ack", cfg.server_url);
            let bearer = format!("Bearer {}", session.auth_token);
            let ack_body = serde_json::json!({
                "device_id": cfg.device_id,
                "revision": gs.revision,
            });
            tokio::spawn(async move {
                let _ = http
                    .post(ack_url)
                    .header("Authorization", bearer)
                    .json(&ack_body)
                    .send()
                    .await;
            });
        }
    }

    (device_infos, device_name_map, online_peer_addrs)
}

fn build_ws_url(server_url: &str, token: &str, device_id: &str) -> String {
    let base = if let Some(rest) = server_url.strip_prefix("https://") {
        format!("wss://{}", rest)
    } else if let Some(rest) = server_url.strip_prefix("http://") {
        format!("ws://{}", rest)
    } else {
        format!("ws://{}", server_url)
    };
    format!(
        "{}/api/v1/ws?token={}&device_id={}",
        base.trim_end_matches('/'),
        urlencoding::encode(token),
        urlencoding::encode(device_id),
    )
}

async fn run_ws_loop(
    session: Arc<ActiveSession>,
    trusted_peers: Arc<RwLock<HashSet<String>>>,
    peer_names: Arc<std::sync::RwLock<HashMap<String, String>>>,
    shutdown_rx: &mut watch::Receiver<bool>,
) {
    let mut backoff_secs = 1u64;
    let mut has_connected_once = false;

    loop {
        if *shutdown_rx.borrow() {
            break;
        }

        // On reconnect (e.g. after Android Doze, VPN toggle, or VPS relay restart),
        // flush stale QUIC pool entries & kick iroh network_change() asynchronously in parallel
        // so HTTP/WS reconnection NEVER blocks waiting on UDP/relay discovery!
        if has_connected_once {
            trigger_async_p2p_network_reset(&session);
        }

        // Register before opening WS so server immediately flips `online = true`, and hydrate
        // devices, trusted peers, global state & P2P prewarm immediately from the response!
        match register_self_on_server(&session).await {
            Ok(snapshot) => {
                if !is_current_session(&session) {
                    return;
                }
                apply_snapshot_devices_and_state(
                    &session,
                    &trusted_peers,
                    &peer_names,
                    &snapshot,
                    true,
                )
                .await;
            }
            Err(RegisterError::Revoked) => {
                revoke_self_session(&session);
                return;
            }
            Err(RegisterError::Other(e)) => {
                update_status(|s| {
                    s.ws_connected = false;
                    s.phase = "error".to_string();
                    s.last_error = Some(format!("连接服务器失败: {}", e));
                });
                tokio::select! {
                    _ = tokio::time::sleep(Duration::from_secs(backoff_secs)) => {}
                    _ = session.reconnect_notify.notified() => {
                        backoff_secs = 1;
                        continue;
                    }
                    _ = shutdown_rx.changed() => { break; }
                }
                backoff_secs = (backoff_secs * 2).min(15);
                continue;
            }
        }

        let ws_url = build_ws_url(
            &session.config.server_url,
            &session.auth_token,
            &session.config.device_id,
        );

        let ws_connect_res = tokio::time::timeout(
            Duration::from_secs(10),
            tokio_tungstenite::connect_async_with_config(&ws_url, None, true),
        )
        .await;

        match ws_connect_res {
            Ok(Ok((ws_stream, _))) => {
                backoff_secs = 1;
                has_connected_once = true;
                let mut immediate_reconnect = false;
                update_status(|s| {
                    s.ws_connected = true;
                    s.last_error = None;
                    if s.phase == "connecting" || s.phase == "error" {
                        s.phase = "idle".to_string();
                    }
                    for d in &mut s.devices {
                        if d.is_self {
                            d.online = true;
                        }
                    }
                });
                // Trigger sync & drop cleanly once online
                session.trigger_notify.notify_one();
                session.drop_notify.notify_one();

                let (mut writer, mut reader) = ws_stream.split();
                let mut ping_interval = tokio::time::interval_at(
                    tokio::time::Instant::now() + Duration::from_secs(15),
                    Duration::from_secs(15),
                );
                ping_interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
                // Track when the first unanswered ping was actually sent rather than elapsed
                // wall-clock since last pong, so a brief OS background pause never kills a
                // still-healthy socket before even sending a probe ping.
                let mut awaiting_pong_since: Option<Instant> = None;

                loop {
                    tokio::select! {
                        _ = shutdown_rx.changed() => {
                            let _ = writer.close().await;
                            return;
                        }
                        _ = ping_interval.tick() => {
                            if awaiting_pong_since
                                .is_some_and(|sent| sent.elapsed() >= Duration::from_secs(18))
                            {
                                // Half-open zombie socket (no reply to an actual ping for >=18s)
                                let _ = writer.close().await;
                                break;
                            }
                            if writer.send(WsMessage::Text("ping".into())).await.is_err() {
                                break;
                            }
                            awaiting_pong_since.get_or_insert_with(Instant::now);
                        }
                        _ = session.reconnect_notify.notified() => {
                            // OS network or VPN hot-toggle detected: cleanly reset socket immediately
                            let _ = writer.close().await;
                            immediate_reconnect = true;
                            break;
                        }
                        incoming = reader.next() => {
                            match incoming {
                                Some(Ok(WsMessage::Text(txt))) => {
                                    awaiting_pong_since = None;
                                    if txt.as_str() == "pong" {
                                        continue;
                                    }
                                    if let Ok(ev) = serde_json::from_str::<WsPushEventWire>(&txt) {
                                        let is_self_ev = ev.device_id.as_deref() == Some(&session.config.device_id);
                                        if ev.event == "device_removed" && is_self_ev {
                                            let _ = writer.close().await;
                                            revoke_self_session(&session);
                                            return;
                                        }
                                        if ev.event == "drop_updated" {
                                            session.drop_notify.notify_one();
                                        } else if !is_self_ev
                                            || ev.event == "device_online"
                                            || ev.event == "device_offline"
                                        {
                                            session.trigger_notify.notify_one();
                                            if ev.event == "device_online"
                                                || ev.event == "device_updated"
                                                || ev.event == "device_removed"
                                            {
                                                session.drop_notify.notify_one();
                                            }
                                        }
                                    }
                                }
                                Some(Ok(WsMessage::Pong(_))) => {
                                    awaiting_pong_since = None;
                                }
                                Some(Ok(WsMessage::Close(_))) | None => break,
                                Some(Err(_)) => break,
                                _ => {}
                            }
                        }
                    }
                }

                update_status(|s| {
                    s.ws_connected = false;
                });
                if immediate_reconnect {
                    backoff_secs = 1;
                    continue;
                }
            }
            Ok(Err(e)) => {
                update_status(|s| {
                    s.ws_connected = false;
                    s.last_error = Some(format!("实时通道连接失败: {}", e));
                });
                // HTTP registration already succeeded; still trigger sync & drop fallback
                session.trigger_notify.notify_one();
                session.drop_notify.notify_one();
            }
            Err(_) => {
                update_status(|s| {
                    s.ws_connected = false;
                    s.last_error = Some("实时通道连接超时".to_string());
                });
                session.trigger_notify.notify_one();
                session.drop_notify.notify_one();
            }
        }

        tokio::select! {
            _ = tokio::time::sleep(Duration::from_secs(backoff_secs)) => {}
            _ = session.reconnect_notify.notified() => {
                backoff_secs = 1;
                continue;
            }
            _ = shutdown_rx.changed() => { break; }
        }
        backoff_secs = (backoff_secs * 2).min(15);
    }
}

async fn run_drop_loop(
    session: Arc<ActiveSession>,
    trusted_peers: Arc<RwLock<HashSet<String>>>,
    shutdown_rx: &mut watch::Receiver<bool>,
) {
    let mut periodic = tokio::time::interval_at(
        tokio::time::Instant::now() + Duration::from_secs(25),
        Duration::from_secs(25),
    );
    periodic.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);

    loop {
        tokio::select! {
            _ = shutdown_rx.changed() => { break; }
            _ = session.drop_notify.notified() => {}
            _ = periodic.tick() => {}
        }

        if *shutdown_rx.borrow() {
            break;
        }

        let _ = perform_drop_cycle(&session, &trusted_peers).await;
    }
}

async fn ack_drop_on_server(session: &ActiveSession, drop_id: &str) {
    let url = format!("{}/api/v1/drop/ack", session.config.server_url);
    let bearer = format!("Bearer {}", session.auth_token);
    let body = AckDropReqWire {
        drop_id: drop_id.to_string(),
        device_id: session.config.device_id.clone(),
    };
    let _ = session
        .http_client()
        .post(&url)
        .header("Authorization", bearer)
        .json(&body)
        .send()
        .await;
}

async fn cancel_drop_for_self_on_server(session: &ActiveSession, drop_id: &str) {
    let url = format!("{}/api/v1/drop/cancel", session.config.server_url);
    let bearer = format!("Bearer {}", session.auth_token);
    let body = CancelDropReqWire {
        drop_id: drop_id.to_string(),
        device_id: session.config.device_id.clone(),
    };
    let _ = session
        .http_client()
        .post(&url)
        .header("Authorization", bearer)
        .json(&body)
        .send()
        .await;
}

async fn perform_drop_cycle(
    session: &Arc<ActiveSession>,
    trusted_peers: &Arc<RwLock<HashSet<String>>>,
) -> Result<()> {
    if !is_current_session(session) {
        return Ok(());
    }
    // Wait briefly if a local organizer overwrite or drag-drop import is actively mutating Library/
    let mut write_wait_iters = 0u32;
    while LOCAL_LIBRARY_WRITES_IN_FLIGHT.load(Ordering::Acquire) > 0 && write_wait_iters < 240 {
        if !is_current_session(session) {
            return Ok(());
        }
        tokio::time::sleep(Duration::from_millis(250)).await;
        write_wait_iters += 1;
    }
    let cfg = &session.config;
    let lib_root = PathBuf::from(&cfg.library_root);

    let send_gen_before = DROP_SEND_GEN.load(Ordering::SeqCst);
    let active_sends_before = ACTIVE_DROP_SENDS.load(Ordering::SeqCst);

    let resp = session
        .http_client()
        .get(format!("{}/api/v1/drop/list", cfg.server_url))
        .header("Authorization", format!("Bearer {}", session.auth_token))
        .send()
        .await?;

    if !is_current_session(session) {
        return Ok(());
    }

    // Gracefully skip if connected to an older coordinator (< v0.4.0) without drop endpoints.
    if resp.status() == reqwest::StatusCode::NOT_FOUND {
        return Ok(());
    }
    if !resp.status().is_success() {
        return Ok(());
    }
    let payload: DropListResponseWire = resp.json().await?;

    let list_snapshot_fresh = active_sends_before == 0
        && ACTIVE_DROP_SENDS.load(Ordering::SeqCst) == 0
        && DROP_SEND_GEN.load(Ordering::SeqCst) == send_gen_before;

    let mut device_name_map: HashMap<String, String> = HashMap::new();
    let mut online_peer_addrs: HashMap<String, String> = HashMap::new();
    let mut fresh_devices: Vec<SyncDeviceInfo> = Vec::with_capacity(payload.devices.len());
    {
        let mut peer_set = trusted_peers.write().await;
        for dev in &payload.devices {
            if !dev.node_id.is_empty() {
                peer_set.insert(dev.node_id.clone());
            }
        }
    }
    for dev in &payload.devices {
        let name = crypto::decrypt_str(&cfg.family_key, &dev.enc_name)
            .unwrap_or_else(|_| "未知设备".to_string());
        let dev_type = if !dev.device_type.trim().is_empty() {
            dev.device_type.trim().to_string()
        } else if dev.device_id.starts_with("win_") {
            "pc".to_string()
        } else {
            "phone".to_string()
        };
        fresh_devices.push(SyncDeviceInfo {
            device_id: dev.device_id.clone(),
            name: name.clone(),
            device_type: dev_type,
            online: dev.online,
            last_seen_ms: dev.last_seen_ms,
            registered_at_ms: dev.registered_at_ms,
            subscribed_categories: dev.subscribed_categories.clone(),
            is_self: dev.device_id == cfg.device_id,
        });
        device_name_map.insert(dev.device_id.clone(), name);
        if dev.online && dev.device_id != cfg.device_id {
            if let Ok(plain_addr) = crypto::decrypt_str(&cfg.family_key, &dev.iroh_addr_json) {
                online_peer_addrs.insert(dev.device_id.clone(), plain_addr);
            } else if dev.iroh_addr_json.trim_start().starts_with('{') {
                online_peer_addrs.insert(dev.device_id.clone(), dev.iroh_addr_json.clone());
            }
        }
    }
    fresh_devices.sort_by(|a, b| {
        a.registered_at_ms
            .cmp(&b.registered_at_ms)
            .then_with(|| a.device_id.cmp(&b.device_id))
    });
    if !fresh_devices.is_empty() {
        update_status(|s| {
            if s.ws_connected {
                for d in &mut fresh_devices {
                    if d.is_self {
                        d.online = true;
                    }
                }
            }
            s.devices = fresh_devices;
        });
    }

    let server_map: HashMap<String, &DropRecordWire> = payload
        .drops
        .iter()
        .map(|d| (d.drop_id.clone(), d))
        .collect();

    // 1. Reconcile outgoing drops: sync ACKs & auto-purge outbox blobs ONLY when the snapshot
    // strictly post-dates all local sends (eliminating premature completion/blob-deletion race!).
    let mut missing_blob_cancels: Vec<String> = Vec::new();
    let mut need_followup_cycle = !list_snapshot_fresh;
    mutate_global_drop_history(&cfg.config_dir, |hist| {
        let mut dirty = false;
        let now = util::now_ms();
        for item in hist.iter_mut() {
            if item.direction != "outgoing"
                || (item.state != "waiting" && item.state != "transferring")
            {
                continue;
            }
            if let Some(srv) = server_map.get(&item.drop_id) {
                let next_names: Vec<String> = srv
                    .target_device_ids
                    .iter()
                    .map(|id| {
                        device_name_map
                            .get(id)
                            .cloned()
                            .unwrap_or_else(|| "其他设备".to_string())
                    })
                    .collect();
                if item.acked_device_ids != srv.acked_device_ids
                    || item.target_device_ids != srv.target_device_ids
                {
                    item.acked_device_ids = srv.acked_device_ids.clone();
                    item.target_device_ids = srv.target_device_ids.clone();
                    item.target_device_names = next_names;
                    item.updated_at_ms = now;
                    dirty = true;
                }
                // Guard against manually deleted outbox blob on disk
                if item.kind != "text"
                    && !quick_drop::outbox_abs_path(&lib_root, &item.drop_id).is_file()
                {
                    item.state = "failed".to_string();
                    item.error = Some("本地暂存文件已被清理，请重新发送".to_string());
                    item.updated_at_ms = now;
                    missing_blob_cancels.push(item.drop_id.clone());
                    dirty = true;
                }
            } else if can_treat_outgoing_drop_as_purged(
                list_snapshot_fresh,
                payload.server_time_ms,
                item.created_at_ms,
            ) {
                // Server genuinely purged this drop -> every target device confirmed receipt!
                // Immediately delete our local outbox copy so zero duplicate disk space remains.
                quick_drop::remove_outbox_blob(&lib_root, &item.drop_id);
                item.state = "completed".to_string();
                item.transferred_bytes = item.total_bytes;
                item.acked_device_ids = item.target_device_ids.clone();
                item.speed_bps = 0;
                item.error = None;
                item.updated_at_ms = now;
                dirty = true;
            } else {
                need_followup_cycle = true;
            }
        }
        dirty
    });

    if need_followup_cycle {
        session.drop_notify.notify_one();
    }

    // 1b. Auto-purge completed silent vault outbox blobs (`vdrp_*.blob`) once absent from a
    // fresh `/api/v1/drop/list` snapshot and past a 15-second safety age threshold.
    if list_snapshot_fresh {
        let outbox_dir = lib_root.join(".aio-transfer").join("outbox");
        if let Ok(entries) = fs::read_dir(&outbox_dir) {
            for entry in entries.flatten() {
                let p = entry.path();
                if !p.is_file() {
                    continue;
                }
                let name = entry.file_name().to_string_lossy().to_string();
                let Some(id) = name
                    .strip_suffix(".blob")
                    .filter(|s| quick_drop::is_vault_drop_id(s))
                else {
                    continue;
                };
                if server_map.contains_key(id) {
                    continue;
                }
                let old_enough = entry
                    .metadata()
                    .ok()
                    .and_then(|m| m.modified().ok())
                    .and_then(|t| t.elapsed().ok())
                    .map(|age| age >= Duration::from_secs(15))
                    .unwrap_or(false);
                if old_enough {
                    let _ = fs::remove_file(&p);
                }
            }
        }
    }

    for cancel_id in missing_blob_cancels {
        let _ = session
            .http_client()
            .post(format!("{}/api/v1/drop/cancel", cfg.server_url))
            .header("Authorization", format!("Bearer {}", session.auth_token))
            .json(&CancelDropReqWire {
                drop_id: cancel_id,
                device_id: cfg.device_id.clone(),
            })
            .send()
            .await;
    }

    // 2. Collect incoming pending drops addressed to this device
    let incoming_records: Vec<&DropRecordWire> = payload
        .drops
        .iter()
        .filter(|d| {
            d.from_device_id != cfg.device_id
                && d.target_device_ids.iter().any(|t| t == &cfg.device_id)
                && !d.acked_device_ids.iter().any(|a| a == &cfg.device_id)
        })
        .collect();

    let active_incoming_ids: HashSet<&str> = incoming_records
        .iter()
        .map(|d| d.drop_id.as_str())
        .collect();

    // Drop any transient incoming waiting cards whose sender canceled them remotely
    update_status(|s| {
        s.drop_items.retain(|item| {
            !(item.direction == "incoming"
                && item.state == "waiting"
                && !active_incoming_ids.contains(item.drop_id.as_str()))
        });
    });

    // 3. Process each incoming drop (inline text immediately, files/images via pooled P2P/Relay)
    for rec in incoming_records {
        if !is_current_session(session) {
            return Ok(());
        }
        let already_completed = has_completed_drop_in_history(&rec.drop_id);
        if already_completed {
            ack_drop_on_server(session, &rec.drop_id).await;
            continue;
        }

        let Ok(meta) =
            crypto::decrypt_json::<quick_drop::DecryptedDropMeta>(&cfg.family_key, &rec.enc_meta)
        else {
            continue;
        };

        // 3-vault. Silent Vault-to-Vault encrypted package transfer (Scheme A: X25519 Sealed Box).
        // Zero drop history, zero `Library/Inbox/`, zero locked-state toasts, dedicated amber-gold ring track.
        if meta.kind == "vault_pkg" {
            let already_done = completed_silent_drops()
                .lock()
                .map(|set| set.contains(&rec.drop_id))
                .unwrap_or(false);
            if already_done {
                ack_drop_on_server(session, &rec.drop_id).await;
                continue;
            }
            // Device has never initialized a Vault: quietly opt out without pulling payload bytes.
            if !vault::is_configured(&lib_root) {
                cancel_drop_for_self_on_server(session, &rec.drop_id).await;
                continue;
            }
            let unlocked_before = vault::is_unlocked();
            // Upgrade safety: if this device has a v50 vault not yet unlocked once since upgrading,
            // wait silently without ACKing or canceling until the user unlocks once to mint X25519 keys.
            if !unlocked_before && !vault::has_inbox_public_key(&lib_root) {
                continue;
            }
            let Some(sender_addr) = online_peer_addrs.get(&rec.from_device_id) else {
                // Sender offline -> silently wait, NEVER insert a waiting card into `drop_items`!
                continue;
            };
            let pkg_key_opt: Option<[u8; 32]> = meta.vault_pkg_key_b64.as_deref().and_then(|b64| {
                let raw = URL_SAFE_NO_PAD.decode(b64.trim()).ok()?;
                if raw.len() != 32 {
                    return None;
                }
                let mut k = [0u8; 32];
                k.copy_from_slice(&raw);
                Some(k)
            });
            let Some(mut pkg_key) = pkg_key_opt else {
                cancel_drop_for_self_on_server(session, &rec.drop_id).await;
                continue;
            };

            let expected_size = meta.size_bytes.max(rec.size_bytes);
            let remote_rel = if meta.outbox_rel_path.is_empty() {
                quick_drop::outbox_rel_path(&rec.drop_id)
            } else {
                meta.outbox_rel_path.clone()
            };
            let tmp_dir = lib_root.join(".aio_tmp");
            let _ = fs::create_dir_all(&tmp_dir);
            let tmp_dest = tmp_dir.join(format!("vdrop_{}.aiovpkg", rec.drop_id));

            if let Ok(mut tr) = session.download_tracker.lock() {
                tr.vault_active.insert(
                    rec.drop_id.clone(),
                    ActiveDropDownload {
                        done_bytes: 0,
                        total_bytes: expected_size,
                        route_kind: String::new(),
                    },
                );
            }
            apply_download_tracker_to_status(&session.download_tracker);

            let drop_id_cb = rec.drop_id.clone();
            let dl_tracker_cb = session.download_tracker.clone();
            let pull_res = match session.wait_endpoint().await {
                Ok(ep) => {
                    p2p::pull_file_to_dest(
                        &ep,
                        &session.conn_pool,
                        sender_addr,
                        Some(cfg.relay_url.as_str()),
                        &lib_root,
                        &remote_rel,
                        &tmp_dest,
                        &meta.content_hash,
                        |done_bytes, total_bytes, _speed_bps, route_kind| {
                            if let Ok(mut tr) = dl_tracker_cb.lock() {
                                if let Some(slot) = tr.vault_active.get_mut(&drop_id_cb) {
                                    slot.done_bytes = done_bytes;
                                    if total_bytes > 0 {
                                        slot.total_bytes = total_bytes;
                                    }
                                    if !route_kind.is_empty() {
                                        slot.route_kind = route_kind.to_string();
                                    }
                                }
                            }
                            apply_download_tracker_to_status(&dl_tracker_cb);
                        },
                    )
                    .await
                }
                Err(e) => Err(e),
            };

            if let Ok(mut tr) = session.download_tracker.lock() {
                tr.vault_active.remove(&rec.drop_id);
            }
            apply_download_tracker_to_status(&session.download_tracker);

            match pull_res {
                Ok(_) => {
                    let lib_root_op = lib_root.clone();
                    let tmp_dest_op = tmp_dest.clone();
                    let key_op = pkg_key;
                    let ingest_res = tokio::task::spawn_blocking(move || -> Result<bool> {
                        if vault::is_unlocked() {
                            vault::import_vault_package_file(&tmp_dest_op, &key_op)?;
                            let _ = fs::remove_file(&tmp_dest_op);
                            Ok(true) // imported live into unlocked vault
                        } else {
                            vault::seal_incoming_vault_package(&lib_root_op, &tmp_dest_op, &key_op)?;
                            Ok(false) // sealed O(1) into inbox_sealed/ while locked
                        }
                    })
                    .await;

                    for b in &mut pkg_key {
                        unsafe { std::ptr::write_volatile(b, 0) };
                    }

                    match ingest_res {
                        Ok(Ok(imported_live)) => {
                            if let Ok(mut set) = completed_silent_drops().lock() {
                                set.insert(rec.drop_id.clone());
                            }
                            if imported_live {
                                update_status(|s| {
                                    s.vault_incoming_seq += 1;
                                });
                            }
                            ack_drop_on_server(session, &rec.drop_id).await;
                        }
                        _ => {
                            let _ = fs::remove_file(&tmp_dest);
                        }
                    }
                }
                Err(e) => {
                    for b in &mut pkg_key {
                        unsafe { std::ptr::write_volatile(b, 0) };
                    }
                    let _ = fs::remove_file(&tmp_dest);
                    if is_permanent_missing_blob_error(&e.to_string()) {
                        cancel_drop_for_self_on_server(session, &rec.drop_id).await;
                    }
                }
            }
            continue;
        }

        let from_name = device_name_map
            .get(&rec.from_device_id)
            .cloned()
            .unwrap_or_else(|| "其他设备".to_string());
        let self_name = current_device_name(session);
        let now = util::now_ms();

        // 3a. Inline encrypted text/link -> instant delivery even if sender went offline!
        if meta.kind == "text" {
            let text_body = meta.text_body.unwrap_or_default();
            let completed_item = DropTransferItem {
                drop_id: rec.drop_id.clone(),
                direction: "incoming".to_string(),
                kind: "text".to_string(),
                title: quick_drop::make_text_preview_title(&text_body),
                text_content: Some(text_body),
                local_path: None,
                from_device_id: rec.from_device_id.clone(),
                from_device_name: from_name,
                target_device_ids: vec![cfg.device_id.clone()],
                target_device_names: vec![self_name],
                acked_device_ids: vec![cfg.device_id.clone()],
                state: "completed".to_string(),
                transferred_bytes: meta.size_bytes,
                total_bytes: meta.size_bytes,
                speed_bps: 0,
                route_kind: String::new(),
                error: None,
                created_at_ms: rec.created_at_ms,
                updated_at_ms: now,
            };

            mutate_global_drop_history(&cfg.config_dir, |hist| {
                hist.retain(|x| x.drop_id != completed_item.drop_id);
                hist.insert(0, completed_item);
                true
            });
            update_status(|s| {
                s.latest_incoming_drop_seq += 1;
            });
            ack_drop_on_server(session, &rec.drop_id).await;
            continue;
        }

        // 3b. Image / File -> pull directly from sender's staged outbox via pooled iroh P2P/Relay
        let display_name = quick_drop::sanitize_drop_filename(&meta.filename);
        let Some(sender_addr) = online_peer_addrs.get(&rec.from_device_id) else {
            // Sender is currently offline: show clean waiting card
            let waiting_item = DropTransferItem {
                drop_id: rec.drop_id.clone(),
                direction: "incoming".to_string(),
                kind: meta.kind.clone(),
                title: display_name,
                text_content: None,
                local_path: None,
                from_device_id: rec.from_device_id.clone(),
                from_device_name: from_name,
                target_device_ids: vec![cfg.device_id.clone()],
                target_device_names: vec![self_name],
                acked_device_ids: rec.acked_device_ids.clone(),
                state: "waiting".to_string(),
                transferred_bytes: 0,
                total_bytes: meta.size_bytes.max(rec.size_bytes),
                speed_bps: 0,
                route_kind: String::new(),
                error: None,
                created_at_ms: rec.created_at_ms,
                updated_at_ms: now,
            };
            update_status(|s| {
                s.drop_items.retain(|x| x.drop_id != waiting_item.drop_id);
                s.drop_items.insert(0, waiting_item);
                quick_drop::sort_and_trim_history(&mut s.drop_items);
            });
            continue;
        };

        let Ok(final_dest) = quick_drop::allocate_unique_inbox_path(&lib_root, &display_name)
        else {
            continue;
        };
        let final_filename = final_dest
            .file_name()
            .map(|n| n.to_string_lossy().to_string())
            .unwrap_or_else(|| display_name.clone());
        let expected_size = meta.size_bytes.max(rec.size_bytes);
        let remote_rel = if meta.outbox_rel_path.is_empty() {
            quick_drop::outbox_rel_path(&rec.drop_id)
        } else {
            meta.outbox_rel_path.clone()
        };

        let active_card = DropTransferItem {
            drop_id: rec.drop_id.clone(),
            direction: "incoming".to_string(),
            kind: meta.kind.clone(),
            title: final_filename.clone(),
            text_content: None,
            local_path: None,
            from_device_id: rec.from_device_id.clone(),
            from_device_name: from_name.clone(),
            target_device_ids: vec![cfg.device_id.clone()],
            target_device_names: vec![self_name.clone()],
            acked_device_ids: rec.acked_device_ids.clone(),
            state: "transferring".to_string(),
            transferred_bytes: 0,
            total_bytes: expected_size,
            speed_bps: 0,
            route_kind: String::new(),
            error: None,
            created_at_ms: rec.created_at_ms,
            updated_at_ms: now,
        };
        update_status(|s| {
            s.drop_items.retain(|x| x.drop_id != active_card.drop_id);
            s.drop_items.insert(0, active_card);
            quick_drop::sort_and_trim_history(&mut s.drop_items);
        });

        if let Ok(mut tr) = session.download_tracker.lock() {
            tr.drop_active.insert(
                rec.drop_id.clone(),
                ActiveDropDownload {
                    done_bytes: 0,
                    total_bytes: expected_size,
                    route_kind: String::new(),
                },
            );
        }
        apply_download_tracker_to_status(&session.download_tracker);

        let drop_id_cb = rec.drop_id.clone();
        let dl_tracker_cb = session.download_tracker.clone();
        let pull_res = match session.wait_endpoint().await {
            Ok(ep) => {
                p2p::pull_file_to_dest(
                    &ep,
                    &session.conn_pool,
                    sender_addr,
                    Some(cfg.relay_url.as_str()),
                    &lib_root,
                    &remote_rel,
                    &final_dest,
                    &meta.content_hash,
                    |done_bytes, total_bytes, speed_bps, route_kind| {
                        if let Ok(mut tr) = dl_tracker_cb.lock() {
                            if let Some(slot) = tr.drop_active.get_mut(&drop_id_cb) {
                                slot.done_bytes = done_bytes;
                                if total_bytes > 0 {
                                    slot.total_bytes = total_bytes;
                                }
                                if !route_kind.is_empty() {
                                    slot.route_kind = route_kind.to_string();
                                }
                            }
                        }
                        apply_download_tracker_to_status(&dl_tracker_cb);
                        update_status(|s| {
                            if let Some(d) =
                                s.drop_items.iter_mut().find(|d| d.drop_id == drop_id_cb)
                            {
                                d.state = "transferring".to_string();
                                d.transferred_bytes = done_bytes;
                                if total_bytes > 0 {
                                    d.total_bytes = total_bytes;
                                }
                                d.speed_bps = speed_bps;
                                if !route_kind.is_empty() {
                                    d.route_kind = route_kind.to_string();
                                }
                                d.updated_at_ms = util::now_ms();
                            }
                        });
                    },
                )
                .await
            }
            Err(e) => Err(e),
        };

        if let Ok(mut tr) = session.download_tracker.lock() {
            tr.drop_active.remove(&rec.drop_id);
        }
        apply_download_tracker_to_status(&session.download_tracker);

        match pull_res {
            Ok(route_kind) => {
                let completed_item = DropTransferItem {
                    drop_id: rec.drop_id.clone(),
                    direction: "incoming".to_string(),
                    kind: meta.kind.clone(),
                    title: final_filename,
                    text_content: None,
                    local_path: Some(final_dest.to_string_lossy().to_string()),
                    from_device_id: rec.from_device_id.clone(),
                    from_device_name: from_name,
                    target_device_ids: vec![cfg.device_id.clone()],
                    target_device_names: vec![self_name],
                    acked_device_ids: vec![cfg.device_id.clone()],
                    state: "completed".to_string(),
                    transferred_bytes: expected_size,
                    total_bytes: expected_size,
                    speed_bps: 0,
                    route_kind,
                    error: None,
                    created_at_ms: rec.created_at_ms,
                    updated_at_ms: util::now_ms(),
                };
                mutate_global_drop_history(&cfg.config_dir, |hist| {
                    hist.retain(|x| x.drop_id != completed_item.drop_id);
                    hist.insert(0, completed_item);
                    true
                });
                update_status(|s| {
                    s.latest_incoming_drop_seq += 1;
                });
                ack_drop_on_server(session, &rec.drop_id).await;
            }
            Err(e) => {
                let err_msg = e.to_string();
                if is_permanent_missing_blob_error(&err_msg) {
                    // Sender's staged outbox blob no longer exists: fail cleanly and opt out on server
                    // so we never loop `0% -> waiting` forever on a dead drop.
                    let failed_item = DropTransferItem {
                        drop_id: rec.drop_id.clone(),
                        direction: "incoming".to_string(),
                        kind: meta.kind.clone(),
                        title: final_filename,
                        text_content: None,
                        local_path: None,
                        from_device_id: rec.from_device_id.clone(),
                        from_device_name: from_name,
                        target_device_ids: vec![cfg.device_id.clone()],
                        target_device_names: vec![self_name],
                        acked_device_ids: vec![],
                        state: "failed".to_string(),
                        transferred_bytes: 0,
                        total_bytes: expected_size,
                        speed_bps: 0,
                        route_kind: String::new(),
                        error: Some("发送端暂存文件已失效，请让对方重新发送".to_string()),
                        created_at_ms: rec.created_at_ms,
                        updated_at_ms: util::now_ms(),
                    };
                    mutate_global_drop_history(&cfg.config_dir, |hist| {
                        hist.retain(|x| x.drop_id != failed_item.drop_id);
                        hist.insert(0, failed_item);
                        true
                    });
                    cancel_drop_for_self_on_server(session, &rec.drop_id).await;
                } else {
                    update_status(|s| {
                        if let Some(d) = s.drop_items.iter_mut().find(|d| d.drop_id == rec.drop_id) {
                            d.state = "waiting".to_string();
                            d.speed_bps = 0;
                            d.error = Some(err_msg);
                            d.updated_at_ms = util::now_ms();
                        }
                    });
                }
            }
        }
    }

    Ok(())
}

async fn run_sync_loop(
    session: Arc<ActiveSession>,
    trusted_peers: Arc<RwLock<HashSet<String>>>,
    peer_names: Arc<std::sync::RwLock<HashMap<String, String>>>,
    shutdown_rx: &mut watch::Receiver<bool>,
) {
    let mut periodic = tokio::time::interval_at(
        tokio::time::Instant::now() + Duration::from_secs(30),
        Duration::from_secs(30),
    );
    periodic.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);

    loop {
        tokio::select! {
            _ = shutdown_rx.changed() => { break; }
            _ = session.trigger_notify.notified() => {}
            _ = periodic.tick() => {}
        }

        if *shutdown_rx.borrow() {
            break;
        }

        // Refresh our iroh endpoint addr on coordinator ONLY if direct/relay addrs actually changed
        // since the last registration by `run_ws_loop` or `watch_addr`.
        if let Ok((_, _, cur_sig)) = current_registration_signature(&session) {
            let unchanged = session
                .last_registered_sig
                .lock()
                .map(|g| *g == cur_sig)
                .unwrap_or(false);
            if !unchanged {
                match register_self_on_server(&session).await {
                    Ok(_) => {}
                    Err(RegisterError::Revoked) => {
                        revoke_self_session(&session);
                        break;
                    }
                    Err(RegisterError::Other(_)) => {}
                }
            }
        }

        if let Err(e) = perform_sync_cycle(&session, &trusted_peers, &peer_names).await {
            if *shutdown_rx.borrow() {
                break;
            }
            if let Ok(mut tr) = session.download_tracker.lock() {
                tr.lib_active_count = 0;
                tr.lib_done_bytes = 0;
                tr.lib_total_bytes = 0;
                tr.lib_route_kind.clear();
            }
            apply_download_tracker_to_status(&session.download_tracker);
            update_status(|s| {
                s.phase = "error".to_string();
                s.active_transfer = None;
                s.last_error = Some(e.to_string());
            });
        }
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// Core Sync Reconciliation Cycle
// ─────────────────────────────────────────────────────────────────────────────

async fn perform_sync_cycle(
    session: &Arc<ActiveSession>,
    trusted_peers: &Arc<RwLock<HashSet<String>>>,
    peer_names: &Arc<std::sync::RwLock<HashMap<String, String>>>,
) -> Result<()> {
    if !is_current_session(session) {
        return Ok(());
    }
    // Wait briefly if a local organizer overwrite or drag-drop import is actively mutating Library/
    let mut write_wait_iters = 0u32;
    while LOCAL_LIBRARY_WRITES_IN_FLIGHT.load(Ordering::Acquire) > 0 && write_wait_iters < 240 {
        if !is_current_session(session) {
            return Ok(());
        }
        tokio::time::sleep(Duration::from_millis(250)).await;
        write_wait_iters += 1;
    }
    let cfg = &session.config;
    let lib_root = PathBuf::from(&cfg.library_root);
    let subscribed: HashSet<String> = cfg.subscribed_categories.iter().cloned().collect();

    update_status(|s| {
        s.phase = "syncing".to_string();
        s.last_error = None;
    });

    // 1. Scan local disk (blocking IO offloaded to blocking thread pool)
    let lib_root_scan = lib_root.clone();
    let subscribed_scan = subscribed.clone();
    let manifest_lock_scan = session.manifest_lock.clone();
    let missing_strikes_scan = session.missing_strikes.clone();
    let sync_delete_enabled = cfg.sync_delete_enabled;
    let config_dir_scan = cfg.config_dir.clone();
    let self_id_scan = cfg.device_id.clone();

    let (present_ids, mutations, pushed_delete_ids, warning_msg) =
        tokio::task::spawn_blocking(move || {
            scan_and_diff_local(
                &lib_root_scan,
                &config_dir_scan,
                &self_id_scan,
                &subscribed_scan,
                sync_delete_enabled,
                &manifest_lock_scan,
                &missing_strikes_scan,
            )
        })
        .await??;

    if !is_current_session(session) {
        return Ok(());
    }

    update_status(|s| {
        s.warning = warning_msg.clone();
    });

    // 2. Encrypt local mutations and push manifest to coordinator
    let mut wire_mutations = Vec::with_capacity(mutations.len());
    for entry in mutations {
        let meta = DecryptedItemMeta {
            rel_path: entry.rel_path,
            title: entry.title,
            sidecars: entry.sidecars,
            sidecars_hash: entry.sidecars_hash,
            sidecars_holder_id: entry.sidecars_holder_id,
        };
        let enc_meta = crypto::encrypt_json(&cfg.family_key, &meta)?;
        wire_mutations.push(IncomingManifestItemReq {
            item_id: entry.item_id,
            category: entry.category,
            content_hash: entry.content_hash,
            size_bytes: entry.size_bytes,
            is_dir: entry.is_dir,
            revision: entry.revision,
            deleted: entry.deleted,
            enc_meta,
        });
    }

    let acked_deleted_item_ids: Vec<String> = session
        .manifest_lock
        .lock()
        .map(|mf| {
            mf.entries
                .values()
                .filter(|e| e.deleted)
                .map(|e| e.item_id.clone())
                .collect()
        })
        .unwrap_or_default();

    let push_req = PushManifestReq {
        device_id: cfg.device_id.clone(),
        present_item_ids: present_ids,
        mutations: wire_mutations,
        acked_deleted_item_ids,
    };

    let resp = session
        .http_client()
        .post(format!("{}/api/v1/manifest/push", cfg.server_url))
        .header("Authorization", format!("Bearer {}", session.auth_token))
        .json(&push_req)
        .send()
        .await?;

    if resp.status() == reqwest::StatusCode::GONE {
        revoke_self_session(session);
        return Ok(());
    }
    if !resp.status().is_success() {
        return Err(anyhow!("同步目录清单失败: HTTP {}", resp.status().as_u16()));
    }
    let snapshot: SnapshotResponseWire = resp.json().await?;
    if !is_current_session(session) {
        return Ok(());
    }

    // 2b. Confirm pushed local deletions and prune server-purged tombstones so local manifests
    // NEVER accumulate or resurrect stale zombie tombstones!
    {
        let remote_item_ids: HashSet<&str> = snapshot
            .items
            .iter()
            .map(|it| it.item_id.as_str())
            .collect();
        if let Ok(mut mf) = session.manifest_lock.lock() {
            if reconcile_manifest_after_push(&mut mf, &pushed_delete_ids, &remote_item_ids, &subscribed)
            {
                save_local_manifest(&cfg.config_dir, &mf);
            }
        }
    }

    // 3 & 4. Update trusted peer whitelist, decrypt device table, prewarm online peers & hydrate remote GlobalState
    let (device_infos, device_name_map, online_peer_addrs) = apply_snapshot_devices_and_state(
        session,
        trusted_peers,
        peer_names,
        &snapshot,
        true,
    )
    .await;

    // 5. Reconcile remote items: apply tombstones first, then build transfer queue with live per-item progress
    let mut pending_offline: Vec<PendingOfflineItem> = Vec::new();
    let mut wifi_wait_tasks: Vec<SyncTransferItem> = Vec::new();
    let mut tombstone_mutated = false;

    struct PullJob {
        item: CatalogItemWire,
        meta: DecryptedItemMeta,
        /// (device_id, device_name, addr_json) sorted with preferred holder / desktop PCs first
        online_holders: Vec<(String, String, String)>,
        holder_names: Vec<String>,
        sidecars_only: bool,
        prev_sidecars: Vec<String>,
    }

    let mut pull_jobs: Vec<PullJob> = Vec::new();

    for item in &snapshot.items {
        if !subscribed.contains(&item.category) {
            continue;
        }
        let Ok(meta) = crypto::decrypt_json::<DecryptedItemMeta>(&cfg.family_key, &item.enc_meta)
        else {
            continue;
        };

        let local_entry_opt = {
            session
                .manifest_lock
                .lock()
                .ok()
                .and_then(|mf| mf.entries.get(&item.item_id).cloned())
        };

        // 5a. Remote deletion tombstone
        if item.deleted {
            if cfg.sync_delete_enabled {
                let local_rev = local_entry_opt.as_ref().map(|e| e.revision).unwrap_or(0);
                let already_deleted = local_entry_opt.as_ref().map(|e| e.deleted).unwrap_or(false);
                if item.revision >= local_rev && !already_deleted {
                    if apply_remote_delete(&lib_root, &meta, cfg.use_local_trash).is_ok() {
                        tombstone_mutated = true;
                    }
                    if let Ok(mut strikes) = session.missing_strikes.lock() {
                        strikes.remove(&item.item_id);
                    }
                    if let Ok(mut mf) = session.manifest_lock.lock() {
                        mf.entries.insert(
                            item.item_id.clone(),
                            LocalManifestEntry {
                                item_id: item.item_id.clone(),
                                category: item.category.clone(),
                                rel_path: meta.rel_path.clone(),
                                title: meta.title.clone(),
                                content_hash: item.content_hash.clone(),
                                size_bytes: item.size_bytes,
                                modified_ms: util::now_ms(),
                                is_dir: item.is_dir,
                                sidecars: meta.sidecars.clone(),
                                sidecars_hash: String::new(),
                                sidecars_holder_id: String::new(),
                                sidecars_size_bytes: 0,
                                sidecars_mtime_ms: 0,
                                revision: item.revision,
                                deleted: true,
                                pending_delete_push: false,
                                synced_at_ms: util::now_ms(),
                            },
                        );
                        save_local_manifest(&cfg.config_dir, &mf);
                    }
                } else if already_deleted && item.revision > local_rev {
                    if let Ok(mut mf) = session.manifest_lock.lock() {
                        if let Some(e) = mf.entries.get_mut(&item.item_id) {
                            e.revision = item.revision;
                            e.pending_delete_push = false;
                        }
                        save_local_manifest(&cfg.config_dir, &mf);
                    }
                }
            }
            continue;
        }

        // 5a-guard. Ignore legacy parent-directory comic items (e.g. old v25 `Comics/<Series>` with is_dir=true)
        // when the local directory or catalog already holds individual child chapter files under it.
        if item.is_dir && item.category == "comic" {
            let target_abs_check = lib_root.join(&meta.rel_path);
            let norm_parent = meta.rel_path.replace('\\', "/").trim_matches('/').to_string();
            let prefix = format!("{}/", norm_parent);
            let snapshot_has_children = snapshot.items.iter().any(|other| {
                if other.deleted || other.item_id == item.item_id {
                    return false;
                }
                crypto::decrypt_json::<DecryptedItemMeta>(&cfg.family_key, &other.enc_meta)
                    .map(|m| m.rel_path.replace('\\', "/").starts_with(&prefix))
                    .unwrap_or(false)
            });
            if snapshot_has_children || dir_contains_child_comic_volumes(&target_abs_check) {
                continue;
            }
        }

        // 5b. Check if we already have this exact version (both main content AND sidecars) locally
        let target_abs = lib_root.join(&meta.rel_path);
        let have_main = match &local_entry_opt {
            Some(local) => {
                !local.deleted
                    && local.content_hash == item.content_hash
                    && target_abs.exists()
            }
            None => false,
        };
        let prev_sidecars = local_entry_opt
            .as_ref()
            .map(|l| l.sidecars.clone())
            .unwrap_or_default();
        let any_remote_sidecar_missing = meta
            .sidecars
            .iter()
            .any(|sc| !lib_root.join(sc).is_file());
        let sidecars_need_update = if have_main {
            if !meta.sidecars_hash.is_empty() {
                let local_sc_hash = local_entry_opt
                    .as_ref()
                    .map(|l| l.sidecars_hash.as_str())
                    .unwrap_or("");
                local_sc_hash != meta.sidecars_hash
                    || prev_sidecars != meta.sidecars
                    || any_remote_sidecar_missing
            } else {
                let local_rev = local_entry_opt.as_ref().map(|l| l.revision).unwrap_or(0);
                item.revision > local_rev && !prev_sidecars.is_empty() && meta.sidecars.is_empty()
            }
        } else {
            false
        };

        if have_main && !sidecars_need_update {
            // Sync local revision upward if coordinator bumped revision (e.g. resurrection over old tombstone)
            if let Some(local) = &local_entry_opt {
                if item.revision > local.revision {
                    if let Ok(mut mf) = session.manifest_lock.lock() {
                        if let Some(e) = mf.entries.get_mut(&item.item_id) {
                            e.revision = item.revision;
                        }
                        save_local_manifest(&cfg.config_dir, &mf);
                    }
                }
            }
            continue;
        }

        // Fast path: remote cleared all sidecars while main file is identical -> clean local obsolete sidecars immediately
        if have_main && sidecars_need_update && meta.sidecars.is_empty() {
            remove_obsolete_sidecars(
                &lib_root,
                &prev_sidecars,
                &meta.sidecars,
                cfg.use_local_trash,
            );
            tombstone_mutated = true;
            if let Ok(mut mf) = session.manifest_lock.lock() {
                if let Some(e) = mf.entries.get_mut(&item.item_id) {
                    e.sidecars.clear();
                    e.sidecars_hash.clear();
                    e.sidecars_holder_id = meta.sidecars_holder_id.clone();
                    e.sidecars_size_bytes = 0;
                    e.sidecars_mtime_ms = 0;
                    e.revision = item.revision.max(e.revision);
                }
                save_local_manifest(&cfg.config_dir, &mf);
            }
            continue;
        }

        let sidecars_only = have_main && sidecars_need_update && !meta.sidecars.is_empty();

        // 5c. Find online holders vs offline holders (prefer sidecar author / desktop PC holders first)
        let mut online_holders: Vec<(String, String, String)> = Vec::new();
        let mut holder_names: Vec<String> = Vec::new();
        for h_id in &item.holders {
            if h_id == &cfg.device_id {
                continue;
            }
            let h_name = device_name_map
                .get(h_id)
                .cloned()
                .unwrap_or_else(|| "其他设备".to_string());
            if !holder_names.contains(&h_name) {
                holder_names.push(h_name.clone());
            }
            if let Some(addr_json) = online_peer_addrs.get(h_id) {
                online_holders.push((h_id.clone(), h_name, addr_json.clone()));
            }
        }
        if sidecars_only
            && !meta.sidecars_holder_id.is_empty()
            && meta.sidecars_holder_id != cfg.device_id
            && !online_holders.iter().any(|h| h.0 == meta.sidecars_holder_id)
        {
            if let Some(addr_json) = online_peer_addrs.get(&meta.sidecars_holder_id) {
                let h_name = device_name_map
                    .get(&meta.sidecars_holder_id)
                    .cloned()
                    .unwrap_or_else(|| "其他设备".to_string());
                if !holder_names.contains(&h_name) {
                    holder_names.insert(0, h_name.clone());
                }
                online_holders.insert(0, (meta.sidecars_holder_id.clone(), h_name, addr_json.clone()));
            }
        }
        let preferred_sc_holder = meta.sidecars_holder_id.clone();
        online_holders.sort_by(|a, b| {
            let a_pref = sidecars_only && !preferred_sc_holder.is_empty() && a.0 == preferred_sc_holder;
            let b_pref = sidecars_only && !preferred_sc_holder.is_empty() && b.0 == preferred_sc_holder;
            b_pref.cmp(&a_pref).then_with(|| {
                let a_win = a.0.starts_with("win_");
                let b_win = b.0.starts_with("win_");
                b_win.cmp(&a_win)
            })
        });

        if online_holders.is_empty() {
            pending_offline.push(PendingOfflineItem {
                item_id: item.item_id.clone(),
                category: item.category.clone(),
                title: meta.title.clone(),
                rel_path: meta.rel_path.clone(),
                size_bytes: if sidecars_only { 0 } else { item.size_bytes },
                holder_names,
            });
        } else if !sidecars_only
            && cfg.max_auto_pull_bytes > 0
            && item.size_bytes > cfg.max_auto_pull_bytes
        {
            let primary_source = online_holders
                .first()
                .map(|h| h.1.clone())
                .unwrap_or_default();
            wifi_wait_tasks.push(SyncTransferItem {
                item_id: item.item_id.clone(),
                category: item.category.clone(),
                title: meta.title.clone(),
                rel_path: meta.rel_path.clone(),
                direction: "download".to_string(),
                state: "wifi_wait".to_string(),
                transferred_bytes: 0,
                total_bytes: item.size_bytes,
                speed_bps: 0,
                source_device: primary_source,
                route_kind: String::new(),
                error: Some("等待 Wi-Fi（移动流量已暂缓拉取大文件）".to_string()),
                updated_at_ms: util::now_ms(),
            });
        } else {
            pull_jobs.push(PullJob {
                item: item.clone(),
                meta,
                online_holders,
                holder_names,
                sidecars_only,
                prev_sidecars,
            });
        }
    }

    // Update devices, offline list, and initialize full download-style transfer queue before pulling
    let now_ts = util::now_ms();
    let mut batch_download_total: u64 = pull_jobs.iter().map(|j| j.item.size_bytes).sum();
    let mut batch_download_completed: u64 = 0;
    let mut remaining_downloads: u32 = pull_jobs.len() as u32;

    if let Ok(mut tr) = session.download_tracker.lock() {
        tr.lib_active_count = remaining_downloads;
        tr.lib_done_bytes = 0;
        tr.lib_total_bytes = batch_download_total;
        tr.lib_route_kind.clear();
    }
    apply_download_tracker_to_status(&session.download_tracker);

    update_status(|s| {
        s.devices = device_infos.clone();
        s.pending_offline_items = pending_offline.clone();
        if tombstone_mutated {
            s.library_changed_seq += 1;
        }

        // Preserve any active live uploads and up to 25 recently completed items from this session
        let active_uploads: Vec<SyncTransferItem> = s
            .transfer_tasks
            .iter()
            .filter(|t| t.direction == "upload" && t.state == "uploading")
            .cloned()
            .collect();
        let mut recent_completed: Vec<SyncTransferItem> = s
            .transfer_tasks
            .iter()
            .filter(|t| t.state == "completed")
            .cloned()
            .collect();
        recent_completed.truncate(25);

        let mut next_tasks: Vec<SyncTransferItem> = active_uploads;
        for job in &pull_jobs {
            let primary_source = job
                .online_holders
                .first()
                .map(|h| h.1.clone())
                .unwrap_or_default();
            next_tasks.push(SyncTransferItem {
                item_id: job.item.item_id.clone(),
                category: job.item.category.clone(),
                title: job.meta.title.clone(),
                rel_path: job.meta.rel_path.clone(),
                direction: "download".to_string(),
                state: "queued".to_string(),
                transferred_bytes: 0,
                total_bytes: job.item.size_bytes,
                speed_bps: 0,
                source_device: primary_source,
                route_kind: String::new(),
                error: None,
                updated_at_ms: now_ts,
            });
        }
        for off in &pending_offline {
            next_tasks.push(SyncTransferItem {
                item_id: off.item_id.clone(),
                category: off.category.clone(),
                title: off.title.clone(),
                rel_path: off.rel_path.clone(),
                direction: "download".to_string(),
                state: "offline".to_string(),
                transferred_bytes: 0,
                total_bytes: off.size_bytes,
                speed_bps: 0,
                source_device: off.holder_names.join(" / "),
                route_kind: String::new(),
                error: None,
                updated_at_ms: now_ts,
            });
        }
        for w in &wifi_wait_tasks {
            next_tasks.push(w.clone());
        }
        for done in recent_completed {
            if !next_tasks.iter().any(|t| t.item_id == done.item_id) {
                next_tasks.push(done);
            }
        }
        s.transfer_tasks = next_tasks;
    });

    // 5d. Execute pull jobs one by one with live per-item byte progress & instant dead-peer circuit breaker
    let total_jobs = pull_jobs.len();
    let mut dead_peers: HashSet<String> = HashSet::new();
    let mut unsaved_manifest_pulls: u32 = 0;

    for (job_idx, job) in pull_jobs.into_iter().enumerate() {
        if !is_current_session(session) {
            if unsaved_manifest_pulls > 0 {
                if let Ok(mf) = session.manifest_lock.lock() {
                    save_local_manifest(&cfg.config_dir, &mf);
                }
            }
            return Ok(());
        }
        let item = job.item;
        let meta = job.meta;
        let sidecars_only = job.sidecars_only;
        let prev_sidecars = job.prev_sidecars;
        let target_abs = lib_root.join(&meta.rel_path);

        let healthy_holders: Vec<&(String, String, String)> = job
            .online_holders
            .iter()
            .filter(|(h_id, _, _)| !dead_peers.contains(h_id))
            .collect();

        if healthy_holders.is_empty() {
            // Peer exited mid-batch: fail fast in 0ms and move remaining items cleanly to offline queue
            remaining_downloads = remaining_downloads.saturating_sub(1);
            batch_download_total = batch_download_total.saturating_sub(item.size_bytes);
            if let Ok(mut tr) = session.download_tracker.lock() {
                tr.lib_active_count = remaining_downloads;
                tr.lib_total_bytes = batch_download_total.max(batch_download_completed);
            }
            apply_download_tracker_to_status(&session.download_tracker);
            update_status(|s| {
                if let Some(t) = s.transfer_tasks.iter_mut().find(|t| t.item_id == item.item_id) {
                    t.state = "offline".to_string();
                    t.speed_bps = 0;
                    t.error = None;
                    t.updated_at_ms = util::now_ms();
                }
            });
            pending_offline.push(PendingOfflineItem {
                item_id: item.item_id.clone(),
                category: item.category.clone(),
                title: meta.title.clone(),
                rel_path: meta.rel_path.clone(),
                size_bytes: item.size_bytes,
                holder_names: job.holder_names,
            });
            continue;
        }

        update_status(|s| {
            s.active_transfer = Some(format!(
                "正在同步 ({}/{}) {}",
                job_idx + 1,
                total_jobs,
                meta.title
            ));
            if let Some(t) = s.transfer_tasks.iter_mut().find(|t| t.item_id == item.item_id) {
                t.state = "downloading".to_string();
                t.error = None;
                t.updated_at_ms = util::now_ms();
            }
        });

        let mut pulled = false;
        let mut final_route = String::new();
        let mut last_err_msg: Option<String> = None;

        for (holder_id, holder_name, peer_addr_json) in &healthy_holders {
            let item_id_cb = item.item_id.clone();
            let holder_cb = holder_name.clone();
            let base_done = batch_download_completed;
            let base_total = batch_download_total;
            let orig_item_size = item.size_bytes;
            update_status(|s| {
                if let Some(t) = s.transfer_tasks.iter_mut().find(|t| t.item_id == item_id_cb) {
                    t.source_device = holder_cb.clone();
                    t.transferred_bytes = 0;
                    t.speed_bps = 0;
                    t.route_kind.clear();
                }
            });

            let ep = match session.wait_endpoint().await {
                Ok(ep) => ep,
                Err(e) => {
                    last_err_msg = Some(e.to_string());
                    break;
                }
            };

            let pull_res = if sidecars_only {
                p2p::pull_sidecars_from_peer(
                    &ep,
                    &session.conn_pool,
                    peer_addr_json,
                    Some(cfg.relay_url.as_str()),
                    &lib_root,
                    &meta.rel_path,
                    meta.sidecars.clone(),
                    &meta.sidecars_hash,
                    |done_bytes, total_bytes, speed_bps, route_kind| {
                        let agg_done = base_done.saturating_add(done_bytes);
                        if let Ok(mut tr) = session.download_tracker.lock() {
                            tr.lib_done_bytes = agg_done;
                            tr.lib_total_bytes = base_total.max(agg_done);
                            if !route_kind.is_empty() {
                                tr.lib_route_kind = route_kind.to_string();
                            }
                        }
                        apply_download_tracker_to_status(&session.download_tracker);
                        update_status(|s| {
                            if let Some(t) =
                                s.transfer_tasks.iter_mut().find(|t| t.item_id == item_id_cb)
                            {
                                t.transferred_bytes = done_bytes;
                                if total_bytes > 0 {
                                    t.total_bytes = total_bytes;
                                }
                                t.speed_bps = speed_bps;
                                if !route_kind.is_empty() {
                                    t.route_kind = route_kind.to_string();
                                }
                                t.updated_at_ms = util::now_ms();
                            }
                        });
                    },
                )
                .await
            } else {
                p2p::pull_item_from_peer(
                    &ep,
                    &session.conn_pool,
                    peer_addr_json,
                    Some(cfg.relay_url.as_str()),
                    &lib_root,
                    &meta.rel_path,
                    &item.content_hash,
                    item.is_dir,
                    meta.sidecars.clone(),
                    |done_bytes, total_bytes, speed_bps, route_kind| {
                        let effective_item_total = if total_bytes > 0 { total_bytes } else { orig_item_size };
                        let adjusted_batch_total = base_total
                            .saturating_sub(orig_item_size)
                            .saturating_add(effective_item_total);
                        let agg_done = base_done.saturating_add(done_bytes);
                        if let Ok(mut tr) = session.download_tracker.lock() {
                            tr.lib_done_bytes = agg_done;
                            tr.lib_total_bytes = adjusted_batch_total.max(agg_done);
                            if !route_kind.is_empty() {
                                tr.lib_route_kind = route_kind.to_string();
                            }
                        }
                        apply_download_tracker_to_status(&session.download_tracker);
                        update_status(|s| {
                            if let Some(t) =
                                s.transfer_tasks.iter_mut().find(|t| t.item_id == item_id_cb)
                            {
                                t.transferred_bytes = done_bytes;
                                if total_bytes > 0 {
                                    t.total_bytes = total_bytes;
                                }
                                t.speed_bps = speed_bps;
                                if !route_kind.is_empty() {
                                    t.route_kind = route_kind.to_string();
                                }
                                t.updated_at_ms = util::now_ms();
                            }
                        });
                    },
                )
                .await
            };
            match pull_res {
                Ok(rt) => {
                    pulled = true;
                    final_route = rt;
                    break;
                }
                Err(e) => {
                    let msg = e.to_string();
                    // If peer disconnected / timed out mid-transfer, mark it dead for the rest of this batch
                    if !msg.contains("BLAKE3") && !msg.contains("未找到文件") && !msg.contains("附属文件") {
                        dead_peers.insert((*holder_id).clone());
                    }
                    last_err_msg = Some(msg);
                }
            }
        }

        remaining_downloads = remaining_downloads.saturating_sub(1);
        let placed_on_disk = pulled
            && if item.is_dir {
                target_abs.is_dir()
            } else {
                target_abs.is_file()
            };
        if pulled && !placed_on_disk {
            last_err_msg = Some("文件落盘校验失败，请重试".to_string());
        }
        if !is_current_session(session) {
            return Ok(());
        }
        if placed_on_disk {
            remove_obsolete_sidecars(
                &lib_root,
                &prev_sidecars,
                &meta.sidecars,
                cfg.use_local_trash,
            );
            let (sc_size, sc_mtime) = sidecars_stats(&lib_root, &meta.sidecars);
            let actual_sc_hash = if !meta.sidecars_hash.is_empty() {
                meta.sidecars_hash.clone()
            } else {
                hash_sidecars_blake3(&lib_root, &meta.sidecars)
            };

            batch_download_completed = batch_download_completed.saturating_add(item.size_bytes);
            let now_ts_pulled = util::now_ms();
            let mod_ms = fs::metadata(&target_abs)
                .map(|m| util::modified_ms(&m))
                .unwrap_or(now_ts_pulled);

            if let Ok(mut strikes) = session.missing_strikes.lock() {
                strikes.remove(&item.item_id);
            }
            if let Ok(mut mf) = session.manifest_lock.lock() {
                mf.entries.insert(
                    item.item_id.clone(),
                    LocalManifestEntry {
                        item_id: item.item_id.clone(),
                        category: item.category.clone(),
                        rel_path: meta.rel_path.clone(),
                        title: meta.title.clone(),
                        content_hash: item.content_hash.clone(),
                        size_bytes: item.size_bytes,
                        modified_ms: mod_ms,
                        is_dir: item.is_dir,
                        sidecars: meta.sidecars.clone(),
                        sidecars_hash: actual_sc_hash,
                        sidecars_holder_id: meta.sidecars_holder_id.clone(),
                        sidecars_size_bytes: sc_size,
                        sidecars_mtime_ms: sc_mtime,
                        revision: item.revision,
                        deleted: false,
                        pending_delete_push: false,
                        synced_at_ms: now_ts_pulled,
                    },
                );
                mf.high_water_revs.remove(&item.item_id);
                unsaved_manifest_pulls += 1;
                if unsaved_manifest_pulls >= 10 || remaining_downloads == 0 {
                    save_local_manifest(&cfg.config_dir, &mf);
                    unsaved_manifest_pulls = 0;
                }
            }

            // Immediately mark completed & bump library_changed_seq so UI displays this item right away
            if let Ok(mut tr) = session.download_tracker.lock() {
                tr.lib_active_count = remaining_downloads;
                tr.lib_done_bytes = batch_download_completed;
                tr.lib_total_bytes = batch_download_total.max(batch_download_completed);
            }
            apply_download_tracker_to_status(&session.download_tracker);
            update_status(|s| {
                s.library_changed_seq += 1;
                if let Some(t) = s.transfer_tasks.iter_mut().find(|t| t.item_id == item.item_id) {
                    t.state = "completed".to_string();
                    t.transferred_bytes = t.total_bytes.max(item.size_bytes);
                    t.speed_bps = 0;
                    if !final_route.is_empty() {
                        t.route_kind = final_route.clone();
                    }
                    t.error = None;
                    t.updated_at_ms = util::now_ms();
                }
            });

            // Register ourselves as a mesh holder on coordinator
            let _ = session
                .http_client()
                .post(format!("{}/api/v1/manifest/ack_holder", cfg.server_url))
                .header("Authorization", format!("Bearer {}", session.auth_token))
                .json(&AckHolderReq {
                    device_id: cfg.device_id.clone(),
                    item_id: item.item_id.clone(),
                })
                .send()
                .await;
        } else {
            batch_download_total = batch_download_total.saturating_sub(item.size_bytes);
            let all_dead = job
                .online_holders
                .iter()
                .all(|(h_id, _, _)| dead_peers.contains(h_id));
            let err_text = last_err_msg.unwrap_or_else(|| "对端响应超时".to_string());
            if let Ok(mut tr) = session.download_tracker.lock() {
                tr.lib_active_count = remaining_downloads;
                tr.lib_total_bytes = batch_download_total.max(batch_download_completed);
            }
            apply_download_tracker_to_status(&session.download_tracker);
            update_status(|s| {
                if let Some(t) = s.transfer_tasks.iter_mut().find(|t| t.item_id == item.item_id) {
                    t.state = "failed".to_string();
                    t.error = Some(if all_dead {
                        format!("{}（将自动重试）", err_text)
                    } else {
                        err_text.clone()
                    });
                    t.speed_bps = 0;
                    t.updated_at_ms = util::now_ms();
                }
            });
            pending_offline.push(PendingOfflineItem {
                item_id: item.item_id.clone(),
                category: item.category.clone(),
                title: meta.title.clone(),
                rel_path: meta.rel_path.clone(),
                size_bytes: item.size_bytes,
                holder_names: job.holder_names,
            });
        }
    }

    if unsaved_manifest_pulls > 0 {
        if let Ok(mf) = session.manifest_lock.lock() {
            save_local_manifest(&cfg.config_dir, &mf);
        }
    }

    // If any online peer failed to respond (stale NAT/relay socket), quietly refresh our own
    // iroh endpoint sockets once in the background so the next sync cycle recovers immediately.
    if !dead_peers.is_empty() && is_current_session(session) {
        let sess_heal = session.clone();
        tokio::spawn(async move {
            p2p::clear_conn_pool(&sess_heal.conn_pool).await;
            if let Some(ep) = sess_heal.endpoint_now() {
                ep.network_change().await;
                let _ = tokio::time::timeout(Duration::from_secs(2), ep.online()).await;
            }
            let _ = register_self_on_server(&sess_heal).await;
        });
    }

    if let Ok(mut tr) = session.download_tracker.lock() {
        tr.lib_active_count = 0;
        tr.lib_done_bytes = 0;
        tr.lib_total_bytes = 0;
        tr.lib_route_kind.clear();
    }
    apply_download_tracker_to_status(&session.download_tracker);

    let mut final_devices = device_infos;
    update_status(|s| {
        s.phase = "idle".to_string();
        s.active_transfer = None;
        s.last_sync_ms = util::now_ms();
        if s.ws_connected {
            for d in &mut final_devices {
                if d.is_self {
                    d.online = true;
                }
            }
        }
        s.devices = final_devices;
        s.pending_offline_items = pending_offline;
    });

    if tombstone_mutated {
        // Trigger one follow-up manifest push so the coordinator receives our deletion ACK and purges tombstones.
        session.trigger_notify.notify_one();
    }

    Ok(())
}

// ─────────────────────────────────────────────────────────────────────────────
// Local Disk Scanner, Fast BLAKE3 Cache & Mass-Delete Circuit Breaker
// ─────────────────────────────────────────────────────────────────────────────

struct ScannedItem {
    item_id: String,
    category: String,
    rel_path: String,
    title: String,
    abs_path: PathBuf,
    size_bytes: u64,
    modified_ms: i64,
    is_dir: bool,
    sidecars: Vec<String>,
    sidecars_size_bytes: u64,
    sidecars_mtime_ms: i64,
}

fn sidecars_stats(library_root: &Path, sidecars: &[String]) -> (u64, i64) {
    let mut total_size = 0u64;
    let mut max_mtime = 0i64;
    for rel in sidecars {
        let p = library_root.join(rel);
        if let Ok(m) = fs::metadata(&p) {
            total_size = total_size.saturating_add(m.len());
            max_mtime = max_mtime.max(util::modified_ms(&m));
        }
    }
    (total_size, max_mtime)
}

fn hash_sidecars_blake3(library_root: &Path, sidecars: &[String]) -> String {
    if sidecars.is_empty() {
        return String::new();
    }
    let mut sorted: Vec<String> = sidecars.iter().map(|s| s.replace('\\', "/")).collect();
    sorted.sort();
    sorted.dedup();
    let mut hasher = blake3::Hasher::new();
    let mut any_file = false;
    for rel in &sorted {
        let p = library_root.join(rel);
        if let Ok(bytes) = fs::read(&p) {
            hasher.update(rel.as_bytes());
            hasher.update(b"\0");
            hasher.update(&bytes);
            hasher.update(b"\n");
            any_file = true;
        }
    }
    if !any_file {
        return String::new();
    }
    hasher.finalize().to_hex().to_string()
}

/// Removes obsolete sidecar files that existed in `prev_sidecars` but were removed or replaced
/// in `next_sidecars` (e.g., `cover.jpg` replaced by `cover.avif`, or deleted `.lrc`).
/// When `use_local_trash` is true, obsolete files are moved into `.trash/` instead of hard-deleted.
fn remove_obsolete_sidecars(
    library_root: &Path,
    prev_sidecars: &[String],
    next_sidecars: &[String],
    use_local_trash: bool,
) {
    for old_rel in prev_sidecars {
        if next_sidecars.iter().any(|n| n.eq_ignore_ascii_case(old_rel)) {
            continue;
        }
        let p = library_root.join(old_rel);
        if p.is_file() && util::is_inside_root(library_root, &p) {
            if use_local_trash {
                let trash_dir = library_root.join(".trash");
                let _ = fs::create_dir_all(&trash_dir);
                let fname = p
                    .file_name()
                    .map(|n| n.to_string_lossy().to_string())
                    .unwrap_or_else(|| "sidecar".to_string());
                let dest = trash_dir.join(format!("{}_{}", util::now_ms(), fname));
                if fs::rename(&p, &dest).is_err() {
                    let _ = fs::remove_file(&p);
                }
            } else {
                let _ = fs::remove_file(&p);
            }
        }
    }
    for new_rel in next_sidecars {
        let p = library_root.join(new_rel);
        if let (Some(parent), Some(fname)) = (p.parent(), p.file_name()) {
            let fname_str = fname.to_string_lossy();
            let lower = fname_str.to_ascii_lowercase();
            if lower.starts_with("cover.") || lower.starts_with("folder.") {
                comic::remove_existing_series_covers(parent, Some(&fname_str));
            }
        }
    }
}

fn reconcile_manifest_after_push(
    mf: &mut LocalManifestFile,
    pushed_delete_ids: &[String],
    remote_item_ids: &HashSet<&str>,
    subscribed: &HashSet<String>,
) -> bool {
    let mut changed = false;
    for id in pushed_delete_ids {
        if let Some(entry) = mf.entries.get_mut(id) {
            if entry.deleted && entry.pending_delete_push {
                entry.pending_delete_push = false;
                changed = true;
            }
        }
    }
    let to_prune: Vec<(String, u64)> = mf
        .entries
        .iter()
        .filter(|(id, e)| {
            e.deleted
                && !e.pending_delete_push
                && subscribed.contains(&e.category)
                && !remote_item_ids.contains(id.as_str())
        })
        .map(|(id, e)| (id.clone(), e.revision))
        .collect();
    for (id, rev) in to_prune {
        mf.entries.remove(&id);
        let prev_hw = mf.high_water_revs.get(&id).copied().unwrap_or(0);
        if rev > prev_hw {
            mf.high_water_revs.insert(id, rev);
        }
        changed = true;
    }
    if mf.high_water_revs.len() > 500 {
        let excess = mf.high_water_revs.len() - 400;
        let keys: Vec<String> = mf.high_water_revs.keys().take(excess).cloned().collect();
        for k in keys {
            mf.high_water_revs.remove(&k);
        }
    }
    changed
}

struct ManifestComicHint {
    size_bytes: u64,
    modified_ms: i64,
    title: String,
    has_sidecars: bool,
}

fn push_comic_series_sync_items(
    library_root: &Path,
    series: crate::api::models::ComicSeries,
    out: &mut Vec<ScannedItem>,
) {
    let multi = series.volumes.len() > 1;
    let mut series_sidecars = Vec::new();
    let series_dir = library_root.join(&series.rel_path);
    if series_dir.is_dir() {
        if let Some(xml) = comic::find_series_comic_info_xml(&series_dir) {
            series_sidecars.push(util::normalize_rel_path(library_root, &xml));
        }
        if let Some(cov) = comic::find_series_cover_image(&series_dir) {
            series_sidecars.push(util::normalize_rel_path(library_root, &cov));
        }
    }
    series_sidecars.sort();
    for (vol_idx, vol) in series.volumes.into_iter().enumerate() {
        let abs = PathBuf::from(&vol.abs_path);
        let is_dir = vol.kind == "dir";
        let (size_bytes, mod_ms) = if is_dir {
            dir_size_and_latest_mtime(&abs)
        } else {
            fs::metadata(&abs)
                .map(|m| (m.len(), util::modified_ms(&m)))
                .unwrap_or((0, 0))
        };
        let title = if multi {
            format!("{} · {}", series.title, vol.title)
        } else {
            series.title.clone()
        };
        let vol_sidecars = if vol_idx == 0 {
            series_sidecars.clone()
        } else {
            Vec::new()
        };
        let (sc_sz, sc_mt) = sidecars_stats(library_root, &vol_sidecars);
        out.push(ScannedItem {
            item_id: util::make_stable_id("sync_c", &vol.rel_path),
            category: "comic".to_string(),
            rel_path: vol.rel_path,
            title,
            abs_path: abs,
            size_bytes,
            modified_ms: mod_ms,
            is_dir,
            sidecars: vol_sidecars,
            sidecars_size_bytes: sc_sz,
            sidecars_mtime_ms: sc_mt,
        });
    }
}

/// Scans a comic directory for sync with a zero-ZIP-open fast path when all `.cbz` files
/// in a pure-CBZ series folder already match the persisted manifest `(size_bytes, modified_ms)`
/// and the `vol_idx == 0` sidecar owner is unambiguous. Any added, modified, or untracked
/// chapter cleanly falls back to `comic::scan_single_dir_volumes` for that series alone.
fn scan_comic_dir_for_sync(
    library_root: &Path,
    comics_root: &Path,
    dir: &Path,
    comic_hints: &HashMap<String, ManifestComicHint>,
    out: &mut Vec<ScannedItem>,
) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    let mut direct_non_cover_images = 0u32;
    let mut direct_cbzs: Vec<PathBuf> = Vec::new();
    let mut subdirs: Vec<PathBuf> = Vec::new();

    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().to_string();
        if util::is_hidden_or_junk(&name) {
            continue;
        }
        let p = entry.path();
        if p.is_file() {
            if util::is_image_ext(&p) {
                if !comic::is_series_cover_filename(&name) {
                    direct_non_cover_images += 1;
                }
            } else if util::is_comic_archive_ext(&p) {
                direct_cbzs.push(p);
            }
        } else if p.is_dir() {
            subdirs.push(p);
        }
    }

    let mut has_image_subdir = false;
    let mut nested_category_dirs: Vec<PathBuf> = Vec::new();
    for sd in &subdirs {
        if comic::dir_has_direct_images(sd) {
            has_image_subdir = true;
        } else {
            nested_category_dirs.push(sd.clone());
        }
    }

    // Pure-CBZ series folder (standard AiO format): attempt zero-ZIP-open fast path!
    if direct_non_cover_images == 0 && !has_image_subdir && !direct_cbzs.is_empty() {
        let mut series_sidecars = Vec::new();
        if let Some(xml) = comic::find_series_comic_info_xml(dir) {
            series_sidecars.push(util::normalize_rel_path(library_root, &xml));
        }
        if let Some(cov) = comic::find_series_cover_image(dir) {
            series_sidecars.push(util::normalize_rel_path(library_root, &cov));
        }
        series_sidecars.sort();

        struct FastCbzCandidate {
            item_id: String,
            rel_path: String,
            title: String,
            abs_path: PathBuf,
            size_bytes: u64,
            modified_ms: i64,
            had_sidecars: bool,
        }

        let mut candidates = Vec::with_capacity(direct_cbzs.len());
        let mut all_unchanged = true;
        for cbz in &direct_cbzs {
            let Ok(m) = fs::metadata(cbz) else {
                all_unchanged = false;
                break;
            };
            let size_bytes = m.len();
            let mod_ms = util::modified_ms(&m);
            let rel_path = util::normalize_rel_path(library_root, cbz);
            let item_id = util::make_stable_id("sync_c", &rel_path);
            let Some(hint) = comic_hints.get(&item_id) else {
                all_unchanged = false;
                break;
            };
            if hint.size_bytes != size_bytes || hint.modified_ms != mod_ms {
                all_unchanged = false;
                break;
            }
            candidates.push(FastCbzCandidate {
                item_id,
                rel_path,
                title: hint.title.clone(),
                abs_path: cbz.clone(),
                size_bytes,
                modified_ms: mod_ms,
                had_sidecars: hint.has_sidecars,
            });
        }

        if all_unchanged {
            let owner_idx_opt: std::result::Result<Option<usize>, ()> = if series_sidecars.is_empty()
            {
                Ok(None)
            } else if candidates.len() == 1 {
                Ok(Some(0))
            } else {
                let owners: Vec<usize> = candidates
                    .iter()
                    .enumerate()
                    .filter_map(|(idx, c)| if c.had_sidecars { Some(idx) } else { None })
                    .collect();
                if owners.len() == 1 {
                    Ok(Some(owners[0]))
                } else {
                    Err(())
                }
            };

            if let Ok(owner_idx) = owner_idx_opt {
                let (sc_sz, sc_mt) = if owner_idx.is_some() {
                    sidecars_stats(library_root, &series_sidecars)
                } else {
                    (0, 0)
                };
                for (idx, c) in candidates.into_iter().enumerate() {
                    let (vol_sidecars, s_sz, s_mt) = if owner_idx == Some(idx) {
                        (series_sidecars.clone(), sc_sz, sc_mt)
                    } else {
                        (Vec::new(), 0, 0)
                    };
                    out.push(ScannedItem {
                        item_id: c.item_id,
                        category: "comic".to_string(),
                        rel_path: c.rel_path,
                        title: c.title,
                        abs_path: c.abs_path,
                        size_bytes: c.size_bytes,
                        modified_ms: c.modified_ms,
                        is_dir: false,
                        sidecars: vol_sidecars,
                        sidecars_size_bytes: s_sz,
                        sidecars_mtime_ms: s_mt,
                    });
                }
                for nested in nested_category_dirs {
                    scan_comic_dir_for_sync(library_root, comics_root, &nested, comic_hints, out);
                }
                return;
            }
        }
    }

    // Fallback: full per-series scan (handles new/edited chapters, image folders, or first-time sidecar assignment)
    let (series_opt, nested_dirs) = comic::scan_single_dir_volumes(library_root, comics_root, dir);
    if let Some(series) = series_opt {
        push_comic_series_sync_items(library_root, series, out);
    }
    for nested in nested_dirs {
        scan_comic_dir_for_sync(library_root, comics_root, &nested, comic_hints, out);
    }
}

fn scan_comics_for_sync(
    library_root: &Path,
    comics_root: &Path,
    comic_hints: &HashMap<String, ManifestComicHint>,
    out: &mut Vec<ScannedItem>,
) -> bool {
    let Ok(entries) = fs::read_dir(comics_root) else {
        return false;
    };
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().to_string();
        let path = entry.path();
        if util::is_hidden_or_junk(&name) || util::is_library_transfer_dir(library_root, &path) {
            continue;
        }
        if path.is_file() && util::is_comic_archive_ext(&path) {
            let rel_path = util::normalize_rel_path(library_root, &path);
            let item_id = util::make_stable_id("sync_c", &rel_path);
            let fast_hit = fs::metadata(&path).ok().and_then(|m| {
                let sz = m.len();
                let mt = util::modified_ms(&m);
                comic_hints.get(&item_id).and_then(|h| {
                    if h.size_bytes == sz && h.modified_ms == mt {
                        Some((sz, mt, h.title.clone()))
                    } else {
                        None
                    }
                })
            });
            if let Some((size_bytes, modified_ms, title)) = fast_hit {
                out.push(ScannedItem {
                    item_id,
                    category: "comic".to_string(),
                    rel_path,
                    title,
                    abs_path: path,
                    size_bytes,
                    modified_ms,
                    is_dir: false,
                    sidecars: Vec::new(),
                    sidecars_size_bytes: 0,
                    sidecars_mtime_ms: 0,
                });
            } else if let Some(series) = comic::scan_standalone_cbz_series(library_root, &path) {
                push_comic_series_sync_items(library_root, series, out);
            }
        } else if path.is_dir() {
            scan_comic_dir_for_sync(library_root, comics_root, &path, comic_hints, out);
        }
    }
    true
}

fn scan_local_sync_items(
    library_root: &Path,
    subscribed: &HashSet<String>,
    comic_hints: &HashMap<String, ManifestComicHint>,
) -> (Vec<ScannedItem>, HashSet<String>) {
    let mut out = Vec::new();
    let mut io_error_categories: HashSet<String> = HashSet::new();
    if !library_root.is_dir() {
        for cat in subscribed {
            io_error_categories.insert(cat.clone());
        }
        return (out, io_error_categories);
    }

    // 1. Music
    if subscribed.contains("music") {
        let music_dir = if library_root.join("Music").is_dir() {
            Some(library_root.join("Music"))
        } else if library_root.join("音乐").is_dir() {
            Some(library_root.join("音乐"))
        } else {
            None
        };
        if let Some(dir) = music_dir {
            for res in WalkDir::new(&dir)
                .into_iter()
                .filter_entry(|e| !util::is_hidden_or_junk(&e.file_name().to_string_lossy()))
            {
                let entry = match res {
                    Ok(e) => e,
                    Err(_) => {
                        io_error_categories.insert("music".to_string());
                        continue;
                    }
                };
                let p = entry.path();
                if p.is_file() && util::is_audio_ext(p) {
                    match fs::metadata(p) {
                        Ok(m) => {
                            let rel = util::normalize_rel_path(library_root, p);
                            let title = p
                                .file_stem()
                                .map(|s| s.to_string_lossy().to_string())
                                .unwrap_or_else(|| rel.clone());
                            let mut sidecars = Vec::new();
                            let lrc = p.with_extension("lrc");
                            if lrc.is_file() {
                                sidecars.push(util::normalize_rel_path(library_root, &lrc));
                            }
                            if let Some(cov) = util::find_sibling_cover(p) {
                                let cov_rel =
                                    util::normalize_rel_path(library_root, Path::new(&cov));
                                if !sidecars.contains(&cov_rel) {
                                    sidecars.push(cov_rel);
                                }
                            }
                            sidecars.sort();
                            let (sc_sz, sc_mt) = sidecars_stats(library_root, &sidecars);
                            out.push(ScannedItem {
                                item_id: util::make_stable_id("sync_m", &rel),
                                category: "music".to_string(),
                                rel_path: rel,
                                title,
                                abs_path: p.to_path_buf(),
                                size_bytes: m.len(),
                                modified_ms: util::modified_ms(&m),
                                is_dir: false,
                                sidecars,
                                sidecars_size_bytes: sc_sz,
                                sidecars_mtime_ms: sc_mt,
                            });
                        }
                        Err(_) => {
                            io_error_categories.insert("music".to_string());
                        }
                    }
                }
            }
        }
    }

    // 2. Novels
    if subscribed.contains("novel") {
        let novels_dir = if library_root.join("Novels").is_dir() {
            Some(library_root.join("Novels"))
        } else if library_root.join("小说").is_dir() {
            Some(library_root.join("小说"))
        } else {
            None
        };
        if let Some(dir) = novels_dir {
            for res in WalkDir::new(&dir)
                .into_iter()
                .filter_entry(|e| !util::is_hidden_or_junk(&e.file_name().to_string_lossy()))
            {
                let entry = match res {
                    Ok(e) => e,
                    Err(_) => {
                        io_error_categories.insert("novel".to_string());
                        continue;
                    }
                };
                let p = entry.path();
                if p.is_file() && util::is_novel_ext(p).is_some() {
                    match fs::metadata(p) {
                        Ok(m) => {
                            let rel = util::normalize_rel_path(library_root, p);
                            let title = p
                                .file_stem()
                                .map(|s| s.to_string_lossy().to_string())
                                .unwrap_or_else(|| rel.clone());
                            let mut sidecars = Vec::new();
                            if let Some(cov) = util::find_sibling_cover(p) {
                                sidecars
                                    .push(util::normalize_rel_path(library_root, Path::new(&cov)));
                            }
                            sidecars.sort();
                            let (sc_sz, sc_mt) = sidecars_stats(library_root, &sidecars);
                            out.push(ScannedItem {
                                item_id: util::make_stable_id("sync_n", &rel),
                                category: "novel".to_string(),
                                rel_path: rel,
                                title,
                                abs_path: p.to_path_buf(),
                                size_bytes: m.len(),
                                modified_ms: util::modified_ms(&m),
                                is_dir: false,
                                sidecars,
                                sidecars_size_bytes: sc_sz,
                                sidecars_mtime_ms: sc_mt,
                            });
                        }
                        Err(_) => {
                            io_error_categories.insert("novel".to_string());
                        }
                    }
                }
            }
        }
    }

    // 3. Comics (sync at ComicVolume granularity: each CBZ or scatter-image folder)
    if subscribed.contains("comic") {
        let comics_dir = if library_root.join("Comics").is_dir() {
            Some(library_root.join("Comics"))
        } else if library_root.join("漫画").is_dir() {
            Some(library_root.join("漫画"))
        } else {
            None
        };
        if let Some(dir) = comics_dir {
            if !scan_comics_for_sync(library_root, &dir, comic_hints, &mut out) {
                io_error_categories.insert("comic".to_string());
            }
        }
    }

    (out, io_error_categories)
}

fn dir_size_and_latest_mtime(dir: &Path) -> (u64, i64) {
    let mut total_size = 0u64;
    let mut latest = 0i64;
    for entry in WalkDir::new(dir).into_iter().flatten() {
        if entry.file_type().is_file() {
            if let Ok(m) = entry.metadata() {
                total_size = total_size.saturating_add(m.len());
                latest = latest.max(util::modified_ms(&m));
            }
        }
    }
    (total_size, latest)
}

fn hash_file_blake3(path: &Path) -> Result<String> {
    let mut file = File::open(path)?;
    let mut hasher = blake3::Hasher::new();
    let mut buf = vec![0u8; 64 * 1024];
    loop {
        let n = file.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(hasher.finalize().to_hex().to_string())
}

fn hash_dir_blake3(dir: &Path) -> Result<String> {
    let mut files: Vec<(String, PathBuf)> = Vec::new();
    for entry in WalkDir::new(dir).into_iter().flatten() {
        if entry.file_type().is_file() {
            let rel = util::normalize_rel_path(dir, entry.path());
            files.push((rel, entry.path().to_path_buf()));
        }
    }
    files.sort_by(|a, b| a.0.cmp(&b.0));

    let mut hasher = blake3::Hasher::new();
    let mut buf = vec![0u8; 64 * 1024];
    for (rel, abs) in files {
        hasher.update(rel.as_bytes());
        hasher.update(b"\0");
        if let Ok(mut f) = File::open(&abs) {
            loop {
                let n = f.read(&mut buf)?;
                if n == 0 {
                    break;
                }
                hasher.update(&buf[..n]);
            }
        }
        hasher.update(b"\n");
    }
    Ok(hasher.finalize().to_hex().to_string())
}

fn scan_and_diff_local(
    library_root: &Path,
    config_dir: &str,
    self_device_id: &str,
    subscribed: &HashSet<String>,
    sync_delete_enabled: bool,
    manifest_lock: &Arc<Mutex<LocalManifestFile>>,
    missing_strikes: &Arc<Mutex<HashMap<String, (u32, i64)>>>,
) -> Result<(Vec<String>, Vec<LocalManifestEntry>, Vec<String>, Option<String>)> {
    scan_and_diff_local_with_policy(
        library_root,
        config_dir,
        self_device_id,
        subscribed,
        sync_delete_enabled,
        manifest_lock,
        missing_strikes,
        util::now_ms(),
        IMPLICIT_DELETE_GRACE_MS,
        IMPLICIT_DELETE_CONFIRM_MS,
    )
}

#[allow(clippy::too_many_arguments)]
fn scan_and_diff_local_with_policy(
    library_root: &Path,
    config_dir: &str,
    self_device_id: &str,
    subscribed: &HashSet<String>,
    sync_delete_enabled: bool,
    manifest_lock: &Arc<Mutex<LocalManifestFile>>,
    missing_strikes: &Arc<Mutex<HashMap<String, (u32, i64)>>>,
    now_ms: i64,
    implicit_grace_ms: i64,
    missing_confirm_ms: i64,
) -> Result<(Vec<String>, Vec<LocalManifestEntry>, Vec<String>, Option<String>)> {
    let comic_hints: HashMap<String, ManifestComicHint> = manifest_lock
        .lock()
        .map(|mf| {
            mf.entries
                .iter()
                .filter(|(_, e)| !e.deleted && !e.is_dir && e.category == "comic")
                .map(|(id, e)| {
                    (
                        id.clone(),
                        ManifestComicHint {
                            size_bytes: e.size_bytes,
                            modified_ms: e.modified_ms,
                            title: e.title.clone(),
                            has_sidecars: !e.sidecars.is_empty(),
                        },
                    )
                })
                .collect()
        })
        .unwrap_or_default();

    let (scanned, io_error_categories) =
        scan_local_sync_items(library_root, subscribed, &comic_hints);
    let scanned_map: HashMap<String, ScannedItem> = scanned
        .into_iter()
        .map(|s| (s.item_id.clone(), s))
        .collect();

    let mut mf = manifest_lock
        .lock()
        .map_err(|_| anyhow!("本地清单锁异常"))?;

    let mut mutations: Vec<LocalManifestEntry> = Vec::new();
    let mut pushed_delete_ids: Vec<String> = Vec::new();
    let mut present_ids: Vec<String> = Vec::with_capacity(scanned_map.len());
    let mut dirty = false;

    // 0. Prune manifest records belonging to categories currently UNSUBSCRIBED on this device!
    //    This guarantees that deleting local files to free space while a category is disabled
    //    NEVER plants a dormant tombstone or triggers reverse-deletions when re-enabled later.
    let unsub_ids: Vec<String> = mf
        .entries
        .iter()
        .filter(|(_, e)| !subscribed.contains(&e.category))
        .map(|(id, _)| id.clone())
        .collect();
    if !unsub_ids.is_empty() {
        for id in &unsub_ids {
            mf.entries.remove(id);
            if let Ok(mut strikes) = missing_strikes.lock() {
                strikes.remove(id);
            }
        }
        dirty = true;
    }

    // 1. Check present items: compute BLAKE3 only when main content OR sidecars changed
    for (id, item) in &scanned_map {
        present_ids.push(id.clone());
        if let Ok(mut strikes) = missing_strikes.lock() {
            strikes.remove(id);
        }
        let (main_changed, sidecars_changed) = match mf.entries.get(id) {
            Some(prev) => {
                let mc = prev.deleted
                    || prev.content_hash.is_empty()
                    || prev.size_bytes != item.size_bytes
                    || prev.modified_ms != item.modified_ms;
                let sc = prev.deleted
                    || prev.sidecars != item.sidecars
                    || prev.sidecars_size_bytes != item.sidecars_size_bytes
                    || prev.sidecars_mtime_ms != item.sidecars_mtime_ms
                    || (!item.sidecars.is_empty() && prev.sidecars_hash.is_empty());
                (mc, sc)
            }
            None => (true, !item.sidecars.is_empty()),
        };

        if main_changed || sidecars_changed {
            let prev_entry = mf.entries.get(id);
            let hash = if main_changed {
                if item.is_dir {
                    hash_dir_blake3(&item.abs_path).unwrap_or_default()
                } else {
                    hash_file_blake3(&item.abs_path).unwrap_or_default()
                }
            } else {
                prev_entry
                    .map(|e| e.content_hash.clone())
                    .unwrap_or_default()
            };
            if hash.is_empty() {
                continue;
            }
            let sidecars_hash = if sidecars_changed || main_changed {
                hash_sidecars_blake3(library_root, &item.sidecars)
            } else {
                prev_entry
                    .map(|e| e.sidecars_hash.clone())
                    .unwrap_or_default()
            };

            let high_water = mf.high_water_revs.get(id).copied().unwrap_or(0);
            let prev_rev = prev_entry.map(|e| e.revision).unwrap_or(0).max(high_water);
            let prev_hash = prev_entry.map(|e| e.content_hash.as_str()).unwrap_or("");
            let prev_sc_hash = prev_entry.map(|e| e.sidecars_hash.as_str()).unwrap_or("");
            let prev_sc_list_changed = prev_entry
                .map(|e| e.sidecars != item.sidecars)
                .unwrap_or(!item.sidecars.is_empty());
            let prev_deleted = prev_entry.map(|e| e.deleted).unwrap_or(true);
            // Schema-upgrade protection: backfilling `sidecars_hash` from empty on an unchanged
            // legacy manifest entry MUST NEVER bump `revision` or claim `sidecars_holder_id`!
            let is_legacy_sc_backfill = !prev_deleted
                && prev_sc_hash.is_empty()
                && !prev_sc_list_changed
                && prev_entry
                    .map(|e| e.sidecars_size_bytes == 0 && e.sidecars_mtime_ms == 0)
                    .unwrap_or(false);
            let sc_digest_changed =
                !is_legacy_sc_backfill && (prev_sc_hash != sidecars_hash || prev_sc_list_changed);
            let next_rev = if prev_deleted || prev_hash != hash || sc_digest_changed || prev_rev == 0 {
                prev_rev + 1
            } else {
                prev_rev
            };
            let sidecars_holder_id = if sc_digest_changed || prev_deleted {
                self_device_id.to_string()
            } else if is_legacy_sc_backfill {
                prev_entry
                    .map(|e| e.sidecars_holder_id.clone())
                    .unwrap_or_default()
            } else {
                prev_entry
                    .map(|e| e.sidecars_holder_id.clone())
                    .filter(|s| !s.is_empty())
                    .unwrap_or_else(|| self_device_id.to_string())
            };
            let synced_at_ms = if prev_deleted || prev_entry.map(|e| e.synced_at_ms).unwrap_or(0) <= 0
            {
                now_ms
            } else {
                prev_entry.map(|e| e.synced_at_ms).unwrap_or(now_ms)
            };

            let entry = LocalManifestEntry {
                item_id: item.item_id.clone(),
                category: item.category.clone(),
                rel_path: item.rel_path.clone(),
                title: item.title.clone(),
                content_hash: hash,
                size_bytes: item.size_bytes,
                modified_ms: item.modified_ms,
                is_dir: item.is_dir,
                sidecars: item.sidecars.clone(),
                sidecars_hash,
                sidecars_holder_id,
                sidecars_size_bytes: item.sidecars_size_bytes,
                sidecars_mtime_ms: item.sidecars_mtime_ms,
                revision: next_rev,
                deleted: false,
                pending_delete_push: false,
                synced_at_ms,
            };
            mf.entries.insert(id.clone(), entry.clone());
            mf.high_water_revs.remove(id);
            mutations.push(entry);
            dirty = true;
        } else if let Some(existing) = mf.entries.get(id) {
            // Also include in mutations if we want server to know about it (idempotent on server)
            mutations.push(existing.clone());
        }
    }

    // 2. Detect missing items (potential external disk deletions) with multi-layer safety guards:
    //    (a) .sync-root sentinel check & 30% mass-delete circuit breaker
    //    (b) Category IO-error suspension (never delete if WalkDir/metadata saw transient errors)
    //    (c) Direct Path::try_exists double-check (never delete if path still exists or IO errors)
    //    (d) Freshness grace window (120s after local import/pull; explicit UI delete still instant!)
    //    (e) 2-consecutive-scan debounce (>= 15s apart) to eliminate transient FUSE/lock glitches
    let mut warning: Option<String> = None;
    let prev_alive_ids: Vec<String> = mf
        .entries
        .iter()
        .filter(|(_, e)| !e.deleted && subscribed.contains(&e.category))
        .map(|(k, _)| k.clone())
        .collect();

    // Schema-upgrade safety: if a legacy `is_dir: true` entry (e.g. a comic series folder that previously
    // got scanned as a directory volume due to `cover.*`) is now superseded by individual child volumes
    // inside that same directory, silently retire the stale parent entry WITHOUT emitting a tombstone!
    let mut superseded_dir_ids: Vec<String> = Vec::new();
    for id in &prev_alive_ids {
        if scanned_map.contains_key(id) {
            continue;
        }
        if let Some(entry) = mf.entries.get(id) {
            if entry.is_dir {
                let norm = entry.rel_path.replace('\\', "/").trim_matches('/').to_string();
                let prefix = format!("{}/", norm);
                let has_alive_children = scanned_map
                    .values()
                    .any(|s| s.rel_path.replace('\\', "/").starts_with(&prefix));
                if has_alive_children {
                    superseded_dir_ids.push(id.clone());
                }
            }
        }
    }
    if !superseded_dir_ids.is_empty() {
        for id in &superseded_dir_ids {
            mf.entries.remove(id);
            if let Ok(mut strikes) = missing_strikes.lock() {
                strikes.remove(id);
            }
        }
        dirty = true;
    }

    let raw_missing_ids: Vec<String> = prev_alive_ids
        .iter()
        .filter(|id| !scanned_map.contains_key(*id) && !superseded_dir_ids.contains(*id))
        .cloned()
        .collect();

    // Filter out any item whose category had scan IO errors OR whose path still exists / errored on direct check
    let mut verified_missing_ids: Vec<String> = Vec::new();
    for id in &raw_missing_ids {
        let Some(entry) = mf.entries.get(id) else {
            continue;
        };
        if io_error_categories.contains(&entry.category) {
            continue;
        }
        let direct_abs = library_root.join(&entry.rel_path);
        match direct_abs.try_exists() {
            Ok(false) => {
                verified_missing_ids.push(id.clone());
            }
            Ok(true) | Err(_) => {
                // File still exists on disk or filesystem returned a transient error: NEVER delete!
                if let Ok(mut strikes) = missing_strikes.lock() {
                    strikes.remove(id);
                }
            }
        }
    }

    // Clear stale strikes for items no longer missing
    if let Ok(mut strikes) = missing_strikes.lock() {
        let missing_set: HashSet<&str> = verified_missing_ids.iter().map(|s| s.as_str()).collect();
        strikes.retain(|k, _| missing_set.contains(k.as_str()));
    }

    if !verified_missing_ids.is_empty() && sync_delete_enabled {
        let has_sentinel = library_root.join(".sync-root").is_file();
        if !has_sentinel {
            warning = Some("未检测到 .sync-root 标识文件，已暂停删除同步以防磁盘未挂载导致误删".to_string());
        } else if prev_alive_ids.len() >= 10
            && verified_missing_ids.len() * 100 >= prev_alive_ids.len() * 30
        {
            warning = Some(format!(
                "检测到批量消失 {}/{} 个媒体文件（超过 30% 熔断阈值），已保护性暂停删除同步",
                verified_missing_ids.len(),
                prev_alive_ids.len()
            ));
        } else {
            for id in verified_missing_ids {
                let Some(entry) = mf.entries.get_mut(&id) else {
                    continue;
                };
                // Freshly imported or pulled files are protected from implicit disk-missing deletion
                // during the grace window (explicit in-app `emit_delete` still works immediately!).
                if entry.synced_at_ms > 0
                    && now_ms.saturating_sub(entry.synced_at_ms) < implicit_grace_ms
                {
                    continue;
                }
                let confirmed_gone = if let Ok(mut strikes) = missing_strikes.lock() {
                    match strikes.get_mut(&id) {
                        Some((count, first_seen_ms)) => {
                            *count = count.saturating_add(1);
                            if *count >= 2
                                && now_ms.saturating_sub(*first_seen_ms) >= missing_confirm_ms
                            {
                                strikes.remove(&id);
                                true
                            } else {
                                false
                            }
                        }
                        None => {
                            strikes.insert(id.clone(), (1, now_ms));
                            false
                        }
                    }
                } else {
                    false
                };
                if confirmed_gone {
                    entry.deleted = true;
                    entry.revision += 1;
                    entry.pending_delete_push = true;
                    entry.modified_ms = now_ms;
                    pushed_delete_ids.push(entry.item_id.clone());
                    mutations.push(entry.clone());
                    dirty = true;
                }
            }
        }
    }

    // ONLY include local tombstones that THIS device initiated and hasn't confirmed pushed yet!
    // Passive remote-applied tombstones (`pending_delete_push == false`) are reported solely via
    // `acked_deleted_item_ids`, completely eliminating infinite zombie tombstone ping-pong.
    for entry in mf.entries.values() {
        if entry.deleted && entry.pending_delete_push && subscribed.contains(&entry.category) {
            if !pushed_delete_ids.contains(&entry.item_id) {
                pushed_delete_ids.push(entry.item_id.clone());
            }
            if !mutations.iter().any(|m| m.item_id == entry.item_id) {
                mutations.push(entry.clone());
            }
        }
    }

    if dirty {
        save_local_manifest(config_dir, &mf);
    }

    Ok((present_ids, mutations, pushed_delete_ids, warning))
}

fn dir_contains_child_comic_volumes(dir: &Path) -> bool {
    if !dir.is_dir() {
        return false;
    }
    let Ok(entries) = fs::read_dir(dir) else {
        return false;
    };
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().to_string();
        if util::is_hidden_or_junk(&name) {
            continue;
        }
        let p = entry.path();
        if p.is_file() && util::is_comic_archive_ext(&p) {
            return true;
        }
        if p.is_dir() {
            if let Ok(sub) = fs::read_dir(&p) {
                for se in sub.flatten() {
                    let sp = se.path();
                    if sp.is_file() && (util::is_image_ext(&sp) || util::is_comic_archive_ext(&sp)) {
                        return true;
                    }
                }
            }
        }
    }
    false
}

fn is_shared_series_sidecar_name(path: &Path) -> bool {
    let Some(name) = path.file_name().map(|n| n.to_string_lossy().to_ascii_lowercase()) else {
        return false;
    };
    matches!(
        name.as_str(),
        "comicinfo.xml"
            | "cover.jpg"
            | "cover.jpeg"
            | "cover.png"
            | "cover.webp"
            | "cover.avif"
            | "folder.jpg"
            | "folder.jpeg"
            | "folder.png"
            | "folder.webp"
            | "folder.avif"
    )
}

fn apply_remote_delete(
    library_root: &Path,
    meta: &DecryptedItemMeta,
    use_local_trash: bool,
) -> Result<()> {
    let primary_abs = library_root.join(&meta.rel_path);

    // Safety guard 1: NEVER wipe a multi-chapter comic series container folder via a single legacy dir tombstone.
    // Genuine whole-series deletion emits individual chapter tombstones for every child volume.
    if primary_abs.is_dir() && dir_contains_child_comic_volumes(&primary_abs) {
        return Ok(());
    }

    let delete_one = |abs: &Path, rel: &str| {
        if !abs.exists() || !util::is_inside_root(library_root, abs) {
            return;
        }
        if use_local_trash {
            let trash_dir = library_root.join(".trash");
            let _ = fs::create_dir_all(&trash_dir);
            let name = abs
                .file_name()
                .map(|n| n.to_string_lossy().to_string())
                .unwrap_or_else(|| "item".to_string());
            let trash_name = format!("{}_{}", util::now_ms(), name);
            let dest = trash_dir.join(&trash_name);
            if fs::rename(abs, &dest).is_ok() {
                let _ = fs::write(trash_dir.join(format!("{}.aio_meta", trash_name)), rel);
            } else if abs.is_dir() {
                let _ = fs::remove_dir_all(abs);
            } else {
                let _ = fs::remove_file(abs);
            }
        } else if abs.is_dir() {
            let _ = fs::remove_dir_all(abs);
        } else {
            let _ = fs::remove_file(abs);
        }
    };

    // Delete primary target first so remaining-chapter checks for shared sidecars are accurate
    delete_one(&primary_abs, &meta.rel_path);

    for sc in &meta.sidecars {
        let sc_abs = library_root.join(sc);
        // Safety guard 2: NEVER delete series-level ComicInfo.xml / cover.* if sibling chapters still exist!
        if is_shared_series_sidecar_name(&sc_abs) {
            if let Some(parent) = sc_abs.parent() {
                if dir_contains_child_comic_volumes(parent) {
                    continue;
                }
            }
        }
        delete_one(&sc_abs, sc);
    }

    Ok(())
}

// ─────────────────────────────────────────────────────────────────────────────
// Unit & Integration Tests
// ─────────────────────────────────────────────────────────────────────────────

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crypto_roundtrip_and_pairing_uri() {
        let key = crypto::generate_family_key();
        let token = crypto::derive_auth_token(&key).unwrap();
        assert_eq!(token.len(), 64);

        let ct = crypto::encrypt_str(&key, "我的小说《三体》.epub").unwrap();
        assert_ne!(ct, "我的小说《三体》.epub");
        let pt = crypto::decrypt_str(&key, &ct).unwrap();
        assert_eq!(pt, "我的小说《三体》.epub");

        let uri = crypto::build_pairing_uri("http://example.com:18443/", "http://example.com:18444/", &key);
        let (s, r, k) = crypto::parse_pairing_uri(&uri).unwrap();
        assert_eq!(s, "http://example.com:18443");
        assert_eq!(r, "http://example.com:18444");
        assert_eq!(k, key);
    }

    #[test]
    fn wrong_key_cannot_decrypt() {
        let k1 = crypto::generate_family_key();
        let k2 = crypto::generate_family_key();
        let ct = crypto::encrypt_str(&k1, "secret metadata").unwrap();
        assert!(crypto::decrypt_str(&k2, &ct).is_err());
    }

    #[test]
    fn comic_series_delete_guards_preserve_chapters_and_shared_sidecars() {
        let tmp = std::env::temp_dir().join(format!("aio_sync_comic_guard_{}", util::now_ms()));
        let series_dir = tmp.join("Comics").join("星环快车");
        fs::create_dir_all(&series_dir).unwrap();
        fs::write(tmp.join(".sync-root"), "ok").unwrap();

        // Build two tiny valid .cbz chapters + series cover.png + ComicInfo.xml
        let tiny_png: [u8; 24] = [
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48,
            0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
        ];
        fs::write(series_dir.join("cover.png"), &tiny_png).unwrap();
        fs::write(
            series_dir.join("ComicInfo.xml"),
            "<ComicInfo><Series>星环快车</Series></ComicInfo>",
        )
        .unwrap();
        for name in ["001.cbz", "002.cbz"] {
            let f = File::create(series_dir.join(name)).unwrap();
            let mut z = zip::ZipWriter::new(f);
            let opt = zip::write::SimpleFileOptions::default()
                .compression_method(zip::CompressionMethod::Stored);
            z.start_file("001.png", opt).unwrap();
            std::io::Write::write_all(&mut z, &tiny_png).unwrap();
            z.finish().unwrap();
        }

        // Guard B: legacy parent-directory tombstone must NOT wipe a multi-chapter series folder
        let legacy_dir_meta = DecryptedItemMeta {
            rel_path: "Comics/星环快车".to_string(),
            title: "星环快车".to_string(),
            sidecars: vec![],
            sidecars_hash: String::new(),
            sidecars_holder_id: String::new(),
        };
        apply_remote_delete(&tmp, &legacy_dir_meta, true).unwrap();
        assert!(series_dir.join("001.cbz").is_file());
        assert!(series_dir.join("002.cbz").is_file());

        // Guard C: deleting chapter 1 must keep series-level cover.png & ComicInfo.xml while chapter 2 exists
        let ch1_meta = DecryptedItemMeta {
            rel_path: "Comics/星环快车/001.cbz".to_string(),
            title: "001".to_string(),
            sidecars: vec![
                "Comics/星环快车/ComicInfo.xml".to_string(),
                "Comics/星环快车/cover.png".to_string(),
            ],
            sidecars_hash: String::new(),
            sidecars_holder_id: String::new(),
        };
        apply_remote_delete(&tmp, &ch1_meta, true).unwrap();
        assert!(!series_dir.join("001.cbz").exists());
        assert!(series_dir.join("002.cbz").is_file());
        assert!(series_dir.join("cover.png").is_file());
        assert!(series_dir.join("ComicInfo.xml").is_file());

        // Guard A: scan_and_diff_local must retire superseded legacy parent `is_dir` without emitting a tombstone
        let cfg_dir = tmp.join("cfg");
        fs::create_dir_all(&cfg_dir).unwrap();
        let mut mf = LocalManifestFile::default();
        let legacy_id = util::make_stable_id("sync_c", "Comics/星环快车");
        mf.entries.insert(
            legacy_id.clone(),
            LocalManifestEntry {
                item_id: legacy_id.clone(),
                category: "comic".to_string(),
                rel_path: "Comics/星环快车".to_string(),
                title: "星环快车".to_string(),
                content_hash: "old".to_string(),
                size_bytes: 100,
                modified_ms: 1,
                is_dir: true,
                sidecars: vec![],
                sidecars_hash: String::new(),
                sidecars_holder_id: String::new(),
                sidecars_size_bytes: 0,
                sidecars_mtime_ms: 0,
                revision: 1,
                deleted: false,
                pending_delete_push: false,
                synced_at_ms: 0,
            },
        );
        let mf_lock = Arc::new(Mutex::new(mf));
        let strikes = Arc::new(Mutex::new(HashMap::new()));
        let sub: HashSet<String> = ["comic".to_string()].into_iter().collect();
        let (_, mutations, _, _) = scan_and_diff_local(
            &tmp,
            &cfg_dir.to_string_lossy(),
            "win_test",
            &sub,
            true,
            &mf_lock,
            &strikes,
        )
        .unwrap();
        assert!(
            !mutations.iter().any(|m| m.item_id == legacy_id && m.deleted),
            "Must NOT emit a deletion tombstone for superseded parent directory"
        );
        assert!(!mf_lock.lock().unwrap().entries.contains_key(&legacy_id));

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn implicit_delete_requires_grace_and_two_consecutive_missing_scans_and_prunes_tombstones() {
        let tmp = std::env::temp_dir().join(format!("aio_sync_del_guard_{}", util::now_ms()));
        let music_dir = tmp.join("Music");
        let cfg_dir = tmp.join("cfg");
        fs::create_dir_all(&music_dir).unwrap();
        fs::create_dir_all(&cfg_dir).unwrap();
        fs::write(tmp.join(".sync-root"), "ok").unwrap();

        let song_path = music_dir.join("DOUDOU - A Rusty Dream.flac");
        fs::write(&song_path, b"fake flac payload 123456").unwrap();

        let mf_lock = Arc::new(Mutex::new(LocalManifestFile::default()));
        let strikes = Arc::new(Mutex::new(HashMap::new()));
        let sub: HashSet<String> = ["music".to_string()].into_iter().collect();
        let cfg_str = cfg_dir.to_string_lossy().to_string();

        // 1. Initial scan at t = 1_000_000 registers song at rev=1 with synced_at_ms = t0
        let t0 = 1_000_000i64;
        let (present, muts, pushed_dels, _) = scan_and_diff_local_with_policy(
            &tmp, &cfg_str, "win_test", &sub, true, &mf_lock, &strikes, t0, 120_000, 15_000,
        )
        .unwrap();
        assert_eq!(present.len(), 1);
        assert_eq!(muts.len(), 1);
        assert!(pushed_dels.is_empty());
        let song_id = present[0].clone();

        // 2. Remove file from disk while STILL inside 120s freshness grace window -> MUST NOT delete!
        fs::remove_file(&song_path).unwrap();
        let (_, muts_grace, pushed_grace, _) = scan_and_diff_local_with_policy(
            &tmp,
            &cfg_str,
            "win_test",
            &sub,
            true,
            &mf_lock,
            &strikes,
            t0 + 60_000,
            120_000,
            15_000,
        )
        .unwrap();
        assert!(!muts_grace.iter().any(|m| m.deleted));
        assert!(pushed_grace.is_empty());
        assert!(!mf_lock.lock().unwrap().entries[&song_id].deleted);

        // 3. Past grace window (t0 + 130s): Strike #1 records missing, MUST NOT emit tombstone yet!
        let (_, muts_s1, pushed_s1, _) = scan_and_diff_local_with_policy(
            &tmp,
            &cfg_str,
            "win_test",
            &sub,
            true,
            &mf_lock,
            &strikes,
            t0 + 130_000,
            120_000,
            15_000,
        )
        .unwrap();
        assert!(!muts_s1.iter().any(|m| m.deleted));
        assert!(pushed_s1.is_empty());

        // 4. Too soon after Strike #1 (only 5s later < 15s confirm window) -> still NOT deleted!
        let (_, muts_soon, _, _) = scan_and_diff_local_with_policy(
            &tmp,
            &cfg_str,
            "win_test",
            &sub,
            true,
            &mf_lock,
            &strikes,
            t0 + 135_000,
            120_000,
            15_000,
        )
        .unwrap();
        assert!(!muts_soon.iter().any(|m| m.deleted));

        // 5. Second confirmed scan >= 15s after Strike #1 -> emits rev=2 tombstone with pending_delete_push=true!
        let (_, muts_s2, pushed_s2, _) = scan_and_diff_local_with_policy(
            &tmp,
            &cfg_str,
            "win_test",
            &sub,
            true,
            &mf_lock,
            &strikes,
            t0 + 150_000,
            120_000,
            15_000,
        )
        .unwrap();
        assert_eq!(pushed_s2, vec![song_id.clone()]);
        let del_m = muts_s2.iter().find(|m| m.item_id == song_id).unwrap();
        assert!(del_m.deleted);
        assert_eq!(del_m.revision, 2);

        // 6. After coordinator accepts push (tombstone still pending peer ACKs): pending_delete_push becomes false
        //    so subsequent sync cycles NEVER re-push the tombstone as a zombie mutation!
        {
            let mut mf = mf_lock.lock().unwrap();
            let remote_still_has: HashSet<&str> = [song_id.as_str()].into_iter().collect();
            assert!(reconcile_manifest_after_push(&mut mf, &pushed_s2, &remote_still_has, &sub));
            assert!(mf.entries.contains_key(&song_id));
            assert!(!mf.entries[&song_id].pending_delete_push);
        }
        let (_, muts_after_ack, pushed_after_ack, _) = scan_and_diff_local_with_policy(
            &tmp,
            &cfg_str,
            "win_test",
            &sub,
            true,
            &mf_lock,
            &strikes,
            t0 + 180_000,
            120_000,
            15_000,
        )
        .unwrap();
        assert!(muts_after_ack.is_empty(), "Confirmed tombstone must NEVER be re-pushed as zombie");
        assert!(pushed_after_ack.is_empty());

        // 7. Once coordinator purges tombstone (absent from snapshot), local entry is pruned
        //    and high_water_revs remembers rev=2 so re-importing the same file starts at rev=3!
        {
            let mut mf = mf_lock.lock().unwrap();
            let remote_empty: HashSet<&str> = HashSet::new();
            assert!(reconcile_manifest_after_push(&mut mf, &[], &remote_empty, &sub));
            assert!(!mf.entries.contains_key(&song_id));
            assert_eq!(mf.high_water_revs.get(&song_id).copied(), Some(2));
        }

        fs::write(&song_path, b"fake flac payload 123456").unwrap();
        let (_, muts_reimport, _, _) = scan_and_diff_local_with_policy(
            &tmp,
            &cfg_str,
            "win_test",
            &sub,
            true,
            &mf_lock,
            &strikes,
            t0 + 200_000,
            120_000,
            15_000,
        )
        .unwrap();
        let revived = muts_reimport.iter().find(|m| m.item_id == song_id).unwrap();
        assert!(!revived.deleted);
        assert_eq!(revived.revision, 3, "Re-imported file must beat purged tombstone rev=2");

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn updating_comic_cover_bumps_revision_and_sidecars_hash_without_changing_main_hash() {
        use std::io::Write;
        use zip::write::SimpleFileOptions;
        use zip::CompressionMethod;

        let tmp = std::env::temp_dir().join(format!("aio_sync_sidecar_test_{}", util::now_ms()));
        let series_dir = tmp.join("Comics").join("蓝溪测试");
        let cfg_dir = tmp.join("cfg");
        fs::create_dir_all(&series_dir).unwrap();
        fs::create_dir_all(&cfg_dir).unwrap();
        fs::write(tmp.join(".sync-root"), "ok").unwrap();

        let tiny_png: &[u8] = &[
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48,
            0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x00, 0x00,
            0x00, 0x90, 0x77, 0x53, 0xDE,
        ];
        {
            let f = File::create(series_dir.join("001.cbz")).unwrap();
            let mut z = zip::ZipWriter::new(f);
            let stored = SimpleFileOptions::default().compression_method(CompressionMethod::Stored);
            z.start_file("001.png", stored).unwrap();
            z.write_all(tiny_png).unwrap();
            z.finish().unwrap();
        }

        let mf_lock = Arc::new(Mutex::new(LocalManifestFile::default()));
        let strikes = Arc::new(Mutex::new(HashMap::new()));
        let sub: HashSet<String> = ["comic".to_string()].into_iter().collect();
        let cfg_str = cfg_dir.to_string_lossy().to_string();

        // Scan 1: no cover yet -> rev=1, sidecars_hash empty
        let (_, m1, _, _) = scan_and_diff_local(
            &tmp, &cfg_str, "win_pc", &sub, true, &mf_lock, &strikes,
        )
        .unwrap();
        assert_eq!(m1.len(), 1);
        assert_eq!(m1[0].revision, 1);
        assert!(m1[0].sidecars_hash.is_empty());
        let main_hash_1 = m1[0].content_hash.clone();

        // Add cover.avif + ComicInfo.xml via official editor -> rev=2, main_hash UNCHANGED, sidecars_hash populated!
        comic::update_comic_series_metadata(
            &tmp,
            "Comics/蓝溪测试",
            "蓝溪镇".to_string(),
            "MTJJ".to_string(),
            "罗小黑前传".to_string(),
            vec!["国漫".to_string(), "奇幻".to_string()],
            false,
            false,
            Some(crate::core::avif::tests::SAMPLE_QUADRANT_AVIF.to_vec()),
            Some("avif".to_string()),
            false,
        )
        .unwrap();

        let (_, m2, _, _) = scan_and_diff_local(
            &tmp, &cfg_str, "win_pc", &sub, true, &mf_lock, &strikes,
        )
        .unwrap();
        assert_eq!(m2.len(), 1);
        assert_eq!(m2[0].revision, 2);
        assert_eq!(m2[0].content_hash, main_hash_1);
        assert!(!m2[0].sidecars_hash.is_empty());
        assert_eq!(m2[0].sidecars_holder_id, "win_pc");
        let sc_hash_2 = m2[0].sidecars_hash.clone();

        // Replace cover.avif with cover.png -> rev=3, old cover.avif removed, sidecars_hash changes!
        comic::update_comic_series_metadata(
            &tmp,
            "Comics/蓝溪测试",
            "蓝溪镇".to_string(),
            "MTJJ".to_string(),
            "罗小黑前传（修订）".to_string(),
            vec!["国漫".to_string()],
            false,
            false,
            Some(tiny_png.to_vec()),
            Some("png".to_string()),
            false,
        )
        .unwrap();
        assert!(!series_dir.join("cover.avif").exists());
        assert!(series_dir.join("cover.png").is_file());

        let (_, m3, _, _) = scan_and_diff_local(
            &tmp, &cfg_str, "win_pc", &sub, true, &mf_lock, &strikes,
        )
        .unwrap();
        assert_eq!(m3[0].revision, 3);
        assert_eq!(m3[0].content_hash, main_hash_1);
        assert_ne!(m3[0].sidecars_hash, sc_hash_2);

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    #[ignore]
    fn live_p2p_and_coordinator_roundtrip() {
        let server_url = std::env::var("AIO_TEST_SERVER").expect("AIO_TEST_SERVER required");
        let relay_url = std::env::var("AIO_TEST_RELAY").expect("AIO_TEST_RELAY required");

        // 1. Verify coordinator & relay health endpoints
        let health = test_server(&server_url, &relay_url).unwrap();
        assert!(health.coordinator_ok, "Coordinator not OK: {}", health.message);
        assert!(health.relay_ok, "Relay not OK: {}", health.message);

        // 2. Verify two iroh endpoints connect via custom VPS relay & transfer a file with BLAKE3 check
        let tmp = std::env::temp_dir().join(format!("aio_p2p_test_{}", util::now_ms()));
        let dir_a = tmp.join("peer_a");
        let dir_b = tmp.join("peer_b");
        fs::create_dir_all(dir_a.join("Novels")).unwrap();
        fs::create_dir_all(&dir_b).unwrap();

        let payload = "第一章 星海启程\nAiO 端到端加密与 P2P 同步实测内容！".repeat(256);
        let src_file = dir_a.join("Novels").join("test_book.txt");
        fs::write(&src_file, payload.as_bytes()).unwrap();
        let expected_hash = hash_file_blake3(&src_file).unwrap();

        runtime().block_on(async {
            let (sk_a, _) = p2p::load_or_create_secret_key(None);
            let (sk_b, _) = p2p::load_or_create_secret_key(None);
            let ep_a = p2p::bind_iroh_endpoint(sk_a, &relay_url).await.unwrap();
            let ep_b = p2p::bind_iroh_endpoint(sk_b, &relay_url).await.unwrap();
            let _ = tokio::time::timeout(Duration::from_secs(4), ep_a.online()).await;
            let _ = tokio::time::timeout(Duration::from_secs(4), ep_b.online()).await;

            let trusted = Arc::new(RwLock::new(HashSet::from([ep_b.id().to_string()])));
            let upload_events = Arc::new(Mutex::new(Vec::<String>::new()));
            let ev_cb = upload_events.clone();
            let accept_handle = p2p::spawn_accept_loop(
                ep_a.clone(),
                dir_a.clone(),
                trusted,
                None,
                Arc::new(move |ev| {
                    if let Ok(mut list) = ev_cb.lock() {
                        match ev {
                            p2p::UploadEvent::Started { .. } => list.push("started".into()),
                            p2p::UploadEvent::Progress { .. } => list.push("progress".into()),
                            p2p::UploadEvent::Finished { ok, .. } => {
                                list.push(if ok { "ok".into() } else { "err".into() });
                            }
                        }
                    }
                }),
            );

            let addr_a_json = serde_json::to_string(&ep_a.addr()).unwrap();
            let pool = p2p::new_conn_pool();
            let route = p2p::pull_item_from_peer(
                &ep_b,
                &pool,
                &addr_a_json,
                Some(relay_url.as_str()),
                &dir_b,
                "Novels/test_book.txt",
                &expected_hash,
                false,
                vec![],
                |_, _, _, _| {},
            )
            .await
            .unwrap();
            eprintln!("LIVE_P2P_TEST_ROUTE={}", route);
            eprintln!("LIVE_P2P_EP_A_ADDR={}", serde_json::to_string(&ep_a.addr()).unwrap());
            eprintln!("LIVE_P2P_EP_B_ADDR={}", serde_json::to_string(&ep_b.addr()).unwrap());
            p2p::clear_conn_pool(&pool).await;

            accept_handle.abort();
            ep_a.close().await;
            ep_b.close().await;
        });

        let pulled_bytes = fs::read(dir_b.join("Novels").join("test_book.txt")).unwrap();
        assert_eq!(pulled_bytes, payload.as_bytes());
        let _ = fs::remove_dir_all(&tmp);
    }

    static TEST_STATUS_MUTEX: OnceLock<Mutex<()>> = OnceLock::new();

    fn test_status_guard() -> std::sync::MutexGuard<'static, ()> {
        TEST_STATUS_MUTEX
            .get_or_init(|| Mutex::new(()))
            .lock()
            .unwrap_or_else(|e| e.into_inner())
    }

    #[test]
    fn upload_tracker_tracks_active_and_resets_cleanly() {
        let _guard = test_status_guard();
        let tracker = Arc::new(Mutex::new(UploadTracker::default()));
        let peers = Arc::new(std::sync::RwLock::new(HashMap::from([(
            "node_phone".to_string(),
            "Android Phone".to_string(),
        )])));

        handle_upload_event(
            p2p::UploadEvent::Started {
                transfer_id: "up_test_1".into(),
                remote_node_id: "node_phone".into(),
                rel_path: "Music/DemoSong.flac".into(),
                total_bytes: 1000,
                resumed_offset: 0,
                route_kind: "direct".into(),
            },
            &tracker,
            &peers,
        );
        let s1 = get_status();
        assert_eq!(s1.active_upload_count, 1);
        assert_eq!(s1.upload_total_bytes, 1000);
        assert_eq!(s1.upload_route_kind, "direct");

        handle_upload_event(
            p2p::UploadEvent::Progress {
                transfer_id: "up_test_1".into(),
                sent_bytes: 600,
                total_bytes: 1000,
                speed_bps: 500000,
                route_kind: "relay".into(),
            },
            &tracker,
            &peers,
        );
        let s2 = get_status();
        assert_eq!(s2.upload_done_bytes, 600);
        assert_eq!(s2.upload_route_kind, "relay");

        handle_upload_event(
            p2p::UploadEvent::Finished {
                transfer_id: "up_test_1".into(),
                ok: true,
                sent_bytes: 1000,
                total_bytes: 1000,
                route_kind: "relay".into(),
                error: None,
            },
            &tracker,
            &peers,
        );
        let s3 = get_status();
        assert_eq!(s3.active_upload_count, 0);
        assert_eq!(s3.upload_done_bytes, 0);
        assert_eq!(s3.upload_total_bytes, 0);
        assert!(s3.upload_route_kind.is_empty());
        let task = s3.transfer_tasks.iter().find(|t| t.item_id == "up_test_1").unwrap();
        assert_eq!(task.direction, "upload");
        assert_eq!(task.state, "completed");
        assert_eq!(task.source_device, "Android Phone");
        assert_eq!(task.category, "music");
        assert_eq!(task.title, "DemoSong");
        clear_completed_transfers();
    }

    #[test]
    fn drop_purge_fence_blocks_stale_snapshots_and_detects_permanent_blob_loss() {
        // Stale list snapshot taken before or concurrently with a send must NEVER purge/complete the drop
        assert!(!can_treat_outgoing_drop_as_purged(false, 2000, 1000));
        assert!(!can_treat_outgoing_drop_as_purged(true, 1000, 1005));
        assert!(can_treat_outgoing_drop_as_purged(true, 1005, 1005));
        assert!(can_treat_outgoing_drop_as_purged(true, 2000, 1005));

        let gen_before = DROP_SEND_GEN.load(Ordering::SeqCst);
        {
            let _fence = DropSendFence::enter();
            assert!(ACTIVE_DROP_SENDS.load(Ordering::SeqCst) >= 1);
            assert_ne!(DROP_SEND_GEN.load(Ordering::SeqCst), gen_before);
        }
        assert_ne!(DROP_SEND_GEN.load(Ordering::SeqCst), gen_before);

        assert!(is_permanent_missing_blob_error("发送端拒绝或未找到暂存文件: 文件不存在"));
        assert!(!is_permanent_missing_blob_error("连接对端超时"));
        assert!(!is_permanent_missing_blob_error("P2P/中继连接失败: reset"));
    }

    #[test]
    fn simultaneous_normal_and_silent_vault_transfers_track_independently_with_zero_history_leak() {
        let _guard = test_status_guard();
        let up_tracker = Arc::new(Mutex::new(UploadTracker::default()));
        let dl_tracker = Arc::new(Mutex::new(DownloadTracker::default()));
        let peers = Arc::new(std::sync::RwLock::new(HashMap::from([(
            "node_tablet".to_string(),
            "Android Tablet".to_string(),
        )])));

        // Reset snapshot counters before test
        update_status(|s| {
            s.transfer_tasks.clear();
            s.drop_items.clear();
            s.active_upload_count = 0;
            s.upload_done_bytes = 0;
            s.upload_total_bytes = 0;
            s.vault_active_upload_count = 0;
            s.vault_upload_done_bytes = 0;
            s.vault_upload_total_bytes = 0;
            s.active_download_count = 0;
            s.download_done_bytes = 0;
            s.download_total_bytes = 0;
            s.vault_active_download_count = 0;
            s.vault_download_done_bytes = 0;
            s.vault_download_total_bytes = 0;
        });

        // 1. Start simultaneous normal upload + silent vault upload (`vdrp_*`)
        handle_upload_event(
            p2p::UploadEvent::Started {
                transfer_id: "up_norm_sim".into(),
                remote_node_id: "node_tablet".into(),
                rel_path: "Novels/PublicBook.epub".into(),
                total_bytes: 2000,
                resumed_offset: 500,
                route_kind: "direct".into(),
            },
            &up_tracker,
            &peers,
        );
        handle_upload_event(
            p2p::UploadEvent::Started {
                transfer_id: "up_vault_sim".into(),
                remote_node_id: "node_tablet".into(),
                rel_path: ".aio-transfer/outbox/vdrp_12345_abcd.blob".into(),
                total_bytes: 5000,
                resumed_offset: 1000,
                route_kind: "relay".into(),
            },
            &up_tracker,
            &peers,
        );

        // 2. Start simultaneous normal download + silent vault download
        {
            let mut tr = dl_tracker.lock().unwrap();
            tr.lib_active_count = 1;
            tr.lib_done_bytes = 300;
            tr.lib_total_bytes = 1200;
            tr.lib_route_kind = "direct".into();
            tr.vault_active.insert(
                "vdrp_99999_beef".into(),
                ActiveDropDownload {
                    done_bytes: 2500,
                    total_bytes: 10000,
                    route_kind: "relay".into(),
                },
            );
        }
        apply_download_tracker_to_status(&dl_tracker);

        let st = get_status();
        // Normal tracks remain isolated (route stays direct, not polluted by vault relay!)
        assert_eq!(st.active_upload_count, 1);
        assert_eq!(st.upload_done_bytes, 500);
        assert_eq!(st.upload_total_bytes, 2000);
        assert_eq!(st.upload_route_kind, "direct");
        assert_eq!(st.active_download_count, 1);
        assert_eq!(st.download_done_bytes, 300);
        assert_eq!(st.download_total_bytes, 1200);
        assert_eq!(st.download_route_kind, "direct");

        // Silent vault tracks report their own exact independent bytes!
        assert_eq!(st.vault_active_upload_count, 1);
        assert_eq!(st.vault_upload_done_bytes, 1000);
        assert_eq!(st.vault_upload_total_bytes, 5000);
        assert_eq!(st.vault_active_download_count, 1);
        assert_eq!(st.vault_download_done_bytes, 2500);
        assert_eq!(st.vault_download_total_bytes, 10000);

        // ZERO leakage into `transfer_tasks` or `drop_items`!
        assert!(!st.transfer_tasks.iter().any(|t| t.item_id == "up_vault_sim"));
        assert!(st.drop_items.is_empty());

        // 3. Finish normal upload while silent vault upload keeps running -> vault keeps animating!
        handle_upload_event(
            p2p::UploadEvent::Finished {
                transfer_id: "up_norm_sim".into(),
                ok: true,
                sent_bytes: 2000,
                total_bytes: 2000,
                route_kind: "direct".into(),
                error: None,
            },
            &up_tracker,
            &peers,
        );
        let st2 = get_status();
        assert_eq!(st2.active_upload_count, 0);
        assert_eq!(st2.vault_active_upload_count, 1);
        assert_eq!(st2.vault_upload_done_bytes, 1000);

        // 4. Finish silent vault upload & download -> everything returns cleanly to 0
        handle_upload_event(
            p2p::UploadEvent::Finished {
                transfer_id: "up_vault_sim".into(),
                ok: true,
                sent_bytes: 5000,
                total_bytes: 5000,
                route_kind: "relay".into(),
                error: None,
            },
            &up_tracker,
            &peers,
        );
        {
            let mut tr = dl_tracker.lock().unwrap();
            tr.lib_active_count = 0;
            tr.lib_done_bytes = 0;
            tr.lib_total_bytes = 0;
            tr.vault_active.clear();
        }
        apply_download_tracker_to_status(&dl_tracker);

        let st3 = get_status();
        assert_eq!(st3.vault_active_upload_count, 0);
        assert_eq!(st3.vault_active_download_count, 0);
        assert_eq!(st3.active_download_count, 0);
        clear_completed_transfers();
    }

    #[test]
    fn unsubscribed_category_prunes_manifest_and_resubscribe_never_emits_reverse_delete() {
        use std::io::Write;
        use zip::write::SimpleFileOptions;
        use zip::CompressionMethod;

        let tmp = std::env::temp_dir().join(format!("aio_unsub_guard_{}", util::now_ms()));
        let series_dir = tmp.join("Comics").join("测试漫画");
        let cfg_dir = tmp.join("cfg");
        fs::create_dir_all(&series_dir).unwrap();
        fs::create_dir_all(&cfg_dir).unwrap();
        fs::write(tmp.join(".sync-root"), "ok").unwrap();

        let tiny_png: &[u8] = &[
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48,
            0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x00, 0x00,
            0x00, 0x90, 0x77, 0x53, 0xDE,
        ];
        {
            let f = File::create(series_dir.join("001.cbz")).unwrap();
            let mut z = zip::ZipWriter::new(f);
            let stored = SimpleFileOptions::default().compression_method(CompressionMethod::Stored);
            z.start_file("001.png", stored).unwrap();
            z.write_all(tiny_png).unwrap();
            z.finish().unwrap();
        }

        let mf_lock = Arc::new(Mutex::new(LocalManifestFile::default()));
        let strikes = Arc::new(Mutex::new(HashMap::new()));
        let cfg_str = cfg_dir.to_string_lossy().to_string();
        let all_sub: HashSet<String> = ["novel".into(), "comic".into(), "music".into()].into_iter().collect();
        let no_comic: HashSet<String> = ["novel".into(), "music".into()].into_iter().collect();

        // 1. Initially subscribed to comics -> manifest tracks 001.cbz
        let (present1, _, _, _) = scan_and_diff_local_with_policy(
            &tmp, &cfg_str, "phone_1", &all_sub, true, &mf_lock, &strikes, 1_000_000, 0, 0,
        )
        .unwrap();
        assert_eq!(present1.len(), 1);
        assert_eq!(mf_lock.lock().unwrap().entries.len(), 1);

        // 2. User disables comic sync on phone -> manifest prunes comic entry, ZERO tombstones!
        let (_, muts_unsub, dels_unsub, _) = scan_and_diff_local_with_policy(
            &tmp, &cfg_str, "phone_1", &no_comic, true, &mf_lock, &strikes, 1_010_000, 0, 0,
        )
        .unwrap();
        assert!(dels_unsub.is_empty());
        assert!(!muts_unsub.iter().any(|m| m.deleted));
        assert!(mf_lock.lock().unwrap().entries.is_empty());

        // 3. User deletes comic files locally to free phone storage while comic sync is OFF
        fs::remove_dir_all(&series_dir).unwrap();

        // 4. Weeks later, user re-enables comic sync -> MUST emit ZERO deletion tombstones!
        let (present_re, muts_re, dels_re, _) = scan_and_diff_local_with_policy(
            &tmp, &cfg_str, "phone_1", &all_sub, true, &mf_lock, &strikes, 2_000_000, 0, 0,
        )
        .unwrap();
        assert!(present_re.is_empty());
        assert!(dels_re.is_empty());
        assert!(!muts_re.iter().any(|m| m.deleted));

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn legacy_sidecars_hash_backfill_never_bumps_revision_or_claims_holder() {
        use std::io::Write;
        use zip::write::SimpleFileOptions;
        use zip::CompressionMethod;

        let tmp = std::env::temp_dir().join(format!("aio_backfill_guard_{}", util::now_ms()));
        let series_dir = tmp.join("Comics").join("蓝溪测试");
        let cfg_dir = tmp.join("cfg");
        fs::create_dir_all(&series_dir).unwrap();
        fs::create_dir_all(&cfg_dir).unwrap();
        fs::write(tmp.join(".sync-root"), "ok").unwrap();
        fs::write(
            series_dir.join("ComicInfo.xml"),
            "<ComicInfo><Series>蓝溪测试</Series></ComicInfo>",
        )
        .unwrap();
        let cbz_path = series_dir.join("001.cbz");
        let tiny_png: &[u8] = &[
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48,
            0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x00, 0x00,
            0x00, 0x90, 0x77, 0x53, 0xDE,
        ];
        {
            let f = File::create(&cbz_path).unwrap();
            let mut z = zip::ZipWriter::new(f);
            let stored = SimpleFileOptions::default().compression_method(CompressionMethod::Stored);
            z.start_file("001.png", stored).unwrap();
            z.write_all(tiny_png).unwrap();
            z.finish().unwrap();
        }
        let cbz_meta = fs::metadata(&cbz_path).unwrap();
        let rel = "Comics/蓝溪测试/001.cbz".to_string();
        let item_id = util::make_stable_id("sync_c", &rel);
        let main_hash = hash_file_blake3(&cbz_path).unwrap();

        // Simulate legacy pre-v49 manifest entry (revision=2 from peer, empty sidecars_hash)
        let mut mf = LocalManifestFile::default();
        mf.entries.insert(
            item_id.clone(),
            LocalManifestEntry {
                item_id: item_id.clone(),
                category: "comic".to_string(),
                rel_path: rel,
                title: "蓝溪测试".to_string(),
                content_hash: main_hash,
                size_bytes: cbz_meta.len(),
                modified_ms: util::modified_ms(&cbz_meta),
                is_dir: false,
                sidecars: vec!["Comics/蓝溪测试/ComicInfo.xml".to_string()],
                sidecars_hash: String::new(),
                sidecars_holder_id: String::new(),
                sidecars_size_bytes: 0,
                sidecars_mtime_ms: 0,
                revision: 2,
                deleted: false,
                pending_delete_push: false,
                synced_at_ms: 1000,
            },
        );
        let mf_lock = Arc::new(Mutex::new(mf));
        let strikes = Arc::new(Mutex::new(HashMap::new()));
        let sub: HashSet<String> = ["comic".into()].into_iter().collect();

        let (_, muts, _, _) = scan_and_diff_local(
            &tmp,
            &cfg_dir.to_string_lossy(),
            "tablet_upgraded",
            &sub,
            true,
            &mf_lock,
            &strikes,
        )
        .unwrap();
        let m = muts.iter().find(|e| e.item_id == item_id).unwrap();
        assert!(!m.sidecars_hash.is_empty());
        assert_eq!(m.revision, 2, "Legacy sidecar hash backfill must NEVER bump revision to 3!");
        assert!(m.sidecars_holder_id.is_empty(), "Legacy backfill must NEVER claim sidecar authorship!");

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn fast_manifest_comic_sync_scan_matches_full_scan_and_tracks_sidecars() {
        use std::io::Write;
        use zip::write::SimpleFileOptions;
        use zip::CompressionMethod;

        let tmp = std::env::temp_dir().join(format!("aio_fast_comic_sync_{}", util::now_ms()));
        let series_dir = tmp.join("Comics").join("快速扫描漫");
        let cfg_dir = tmp.join("cfg");
        fs::create_dir_all(&series_dir).unwrap();
        fs::create_dir_all(&cfg_dir).unwrap();
        fs::write(tmp.join(".sync-root"), "ok").unwrap();
        fs::write(
            series_dir.join("ComicInfo.xml"),
            "<ComicInfo><Series>快速扫描漫</Series></ComicInfo>",
        )
        .unwrap();
        let tiny_png: &[u8] = &[
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48,
            0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x00, 0x00,
            0x00, 0x90, 0x77, 0x53, 0xDE,
        ];
        fs::write(series_dir.join("cover.png"), tiny_png).unwrap();

        let write_cbz = |fname: &str, title: &str, num: &str| {
            let f = File::create(series_dir.join(fname)).unwrap();
            let mut z = zip::ZipWriter::new(f);
            let stored = SimpleFileOptions::default().compression_method(CompressionMethod::Stored);
            z.start_file("ComicInfo.xml", stored).unwrap();
            z.write_all(
                format!("<ComicInfo><Title>{}</Title><Number>{}</Number></ComicInfo>", title, num)
                    .as_bytes(),
            )
            .unwrap();
            z.start_file("001.png", stored).unwrap();
            z.write_all(tiny_png).unwrap();
            z.finish().unwrap();
        };
        // Filename order is intentionally reversed vs <Number> so vol_idx == 0 is `z_ch1.cbz`!
        write_cbz("z_ch1.cbz", "第1话", "1");
        write_cbz("a_ch2.cbz", "第2话", "2");

        let mf_lock = Arc::new(Mutex::new(LocalManifestFile::default()));
        let strikes = Arc::new(Mutex::new(HashMap::new()));
        let cfg_str = cfg_dir.to_string_lossy().to_string();
        let sub: HashSet<String> = ["comic".into()].into_iter().collect();

        // 1. Cold initial scan populates manifest; z_ch1.cbz owns series sidecars
        let (p1, m1, _, _) =
            scan_and_diff_local(&tmp, &cfg_str, "win_pc", &sub, true, &mf_lock, &strikes).unwrap();
        assert_eq!(p1.len(), 2);
        assert_eq!(m1.len(), 2);
        let ch1_rel = "Comics/快速扫描漫/z_ch1.cbz";
        let ch2_rel = "Comics/快速扫描漫/a_ch2.cbz";
        let ch1_id = util::make_stable_id("sync_c", ch1_rel);
        let ch2_id = util::make_stable_id("sync_c", ch2_rel);
        {
            let mf = mf_lock.lock().unwrap();
            assert_eq!(mf.entries[&ch1_id].sidecars.len(), 2);
            assert!(mf.entries[&ch2_id].sidecars.is_empty());
        }

        // 2. Verify zero-ZIP-open fast path produces exact parity with full scan
        let hints: HashMap<String, ManifestComicHint> = mf_lock
            .lock()
            .unwrap()
            .entries
            .iter()
            .map(|(id, e)| {
                (
                    id.clone(),
                    ManifestComicHint {
                        size_bytes: e.size_bytes,
                        modified_ms: e.modified_ms,
                        title: e.title.clone(),
                        has_sidecars: !e.sidecars.is_empty(),
                    },
                )
            })
            .collect();
        let (fast_items, _) = scan_local_sync_items(&tmp, &sub, &hints);
        let (full_items, _) = scan_local_sync_items(&tmp, &sub, &HashMap::new());
        assert_eq!(fast_items.len(), full_items.len());
        for full in &full_items {
            let fast = fast_items
                .iter()
                .find(|x| x.item_id == full.item_id)
                .expect("fast scan missing item");
            assert_eq!(fast.rel_path, full.rel_path);
            assert_eq!(fast.size_bytes, full.size_bytes);
            assert_eq!(fast.modified_ms, full.modified_ms);
            assert_eq!(fast.sidecars, full.sidecars);
            assert_eq!(fast.sidecars_size_bytes, full.sidecars_size_bytes);
            assert_eq!(fast.sidecars_mtime_ms, full.sidecars_mtime_ms);
        }

        // 3. Updating cover.png while CBZs are unchanged is STILL detected via fast path
        let mut bigger_png = tiny_png.to_vec();
        bigger_png.extend_from_slice(&[0u8; 32]);
        fs::write(series_dir.join("cover.png"), &bigger_png).unwrap();
        let (_, m2, _, _) =
            scan_and_diff_local(&tmp, &cfg_str, "win_pc", &sub, true, &mf_lock, &strikes).unwrap();
        let ch1_m2 = m2.iter().find(|e| e.item_id == ch1_id).unwrap();
        let ch2_m2 = m2.iter().find(|e| e.item_id == ch2_id).unwrap();
        assert_eq!(ch1_m2.revision, 2);
        assert_eq!(ch2_m2.revision, 1);

        // 4. Adding a new earlier chapter (Number=0) automatically falls back and moves sidecars
        write_cbz("000_prologue.cbz", "序章", "0");
        let (p3, m3, _, _) =
            scan_and_diff_local(&tmp, &cfg_str, "win_pc", &sub, true, &mf_lock, &strikes).unwrap();
        assert_eq!(p3.len(), 3);
        let ch0_id = util::make_stable_id("sync_c", "Comics/快速扫描漫/000_prologue.cbz");
        assert!(m3.iter().any(|e| e.item_id == ch0_id && e.sidecars.len() == 2));
        {
            let mf = mf_lock.lock().unwrap();
            assert_eq!(mf.entries[&ch0_id].sidecars.len(), 2);
            assert!(mf.entries[&ch1_id].sidecars.is_empty());
        }

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn start_sync_returns_instantly_without_waiting_for_wmi_or_unreachable_relay() {
        let _guard = test_status_guard();
        let tmp = std::env::temp_dir().join(format!("aio_fast_start_test_{}", util::now_ms()));
        let lib = tmp.join("Library");
        let cfg_dir = tmp.join("config");
        fs::create_dir_all(&lib).unwrap();
        fs::create_dir_all(&cfg_dir).unwrap();

        let started = Instant::now();
        let snap = start_sync(SyncStartConfig {
            device_id: "fast_boot_dev".to_string(),
            device_name: "Fast PC".to_string(),
            device_type: "pc".to_string(),
            iroh_secret_key_hex: String::new(),
            server_url: "http://127.0.0.1:1".to_string(),
            relay_url: "http://127.0.0.1:2".to_string(),
            family_key: crypto::generate_family_key(),
            library_root: lib.to_string_lossy().to_string(),
            config_dir: cfg_dir.to_string_lossy().to_string(),
            subscribed_categories: vec!["novel".into(), "comic".into(), "music".into()],
            sync_delete_enabled: true,
            use_local_trash: true,
            last_applied_state_revision: 0,
            max_auto_pull_bytes: 0,
            force_rejoin: false,
        })
        .expect("start_sync should succeed immediately");
        let elapsed = started.elapsed();

        assert!(snap.running);
        assert!(!snap.node_id.is_empty());
        assert_eq!(snap.iroh_secret_key_hex.len(), 64);
        assert!(
            elapsed < Duration::from_millis(500),
            "start_sync blocked for {:?} (expected < 500ms)",
            elapsed
        );

        let _ = stop_sync();
        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    #[ignore]
    fn live_start_sync_from_non_tokio_thread() {
        let server_url = std::env::var("AIO_TEST_SERVER").expect("AIO_TEST_SERVER required");
        let relay_url = std::env::var("AIO_TEST_RELAY").expect("AIO_TEST_RELAY required");
        let tmp = std::env::temp_dir().join(format!("aio_start_test_{}", util::now_ms()));
        let lib = tmp.join("Library");
        let cfg_dir = tmp.join("config");
        fs::create_dir_all(lib.join("Novels")).unwrap();
        fs::create_dir_all(&cfg_dir).unwrap();
        fs::write(lib.join(".sync-root"), "AiO").unwrap();

        let key = crypto::generate_family_key();
        let snap = start_sync(SyncStartConfig {
            device_id: "test_dev_1".to_string(),
            device_name: "Test PC".to_string(),
            device_type: "pc".to_string(),
            iroh_secret_key_hex: String::new(),
            server_url,
            relay_url,
            family_key: key,
            library_root: lib.to_string_lossy().to_string(),
            config_dir: cfg_dir.to_string_lossy().to_string(),
            subscribed_categories: vec!["novel".to_string(), "comic".to_string(), "music".to_string()],
            sync_delete_enabled: true,
            use_local_trash: true,
            last_applied_state_revision: 0,
            max_auto_pull_bytes: 0,
            force_rejoin: true,
        })
        .unwrap();

        assert!(snap.running);
        assert!(!snap.node_id.is_empty());
        assert_eq!(snap.iroh_secret_key_hex.len(), 64);

        // Wait up to 4s for WebSocket online registration & first sync cycle
        for _ in 0..8 {
            std::thread::sleep(Duration::from_millis(500));
            let st = get_status();
            if st.ws_connected && !st.devices.is_empty() {
                break;
            }
        }
        let st = get_status();
        assert!(st.ws_connected, "Expected WS connected, got err={:?}", st.last_error);
        assert!(!st.devices.is_empty(), "Expected self device in snapshot");
        assert_eq!(st.devices[0].name, "Test PC");

        stop_sync().unwrap();
        let _ = fs::remove_dir_all(&tmp);
    }
}

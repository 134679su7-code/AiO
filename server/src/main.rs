use axum::{
    body::Body,
    extract::{
        ws::{Message, WebSocket, WebSocketUpgrade},
        Path as AxumPath, Query, State,
    },
    http::{header, HeaderMap, HeaderValue, StatusCode},
    response::{IntoResponse, Response},
    routing::{get, post},
    Json, Router,
};
use futures_util::{SinkExt, StreamExt};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::{HashMap, HashSet},
    env, fs,
    net::SocketAddr,
    path::PathBuf,
    sync::Arc,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use tokio::io::AsyncWriteExt;
use tokio::sync::{broadcast, Mutex, RwLock};
use tokio_util::io::ReaderStream;
use tracing::{info, warn};

fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DeviceRecord {
    pub device_id: String,
    pub enc_name: String,
    pub node_id: String,
    pub iroh_addr_json: String,
    pub subscribed_categories: Vec<String>,
    pub online: bool,
    pub last_seen_ms: i64,
    /// First registration timestamp (ms) preserved across reconnects for stable left-to-right ordering.
    #[serde(default)]
    pub registered_at_ms: i64,
    /// Form factor reported by client: "pc" | "phone" | "tablet" (empty for legacy clients).
    #[serde(default)]
    pub device_type: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CatalogItem {
    pub item_id: String,
    pub category: String, // "music" | "novel" | "comic"
    pub content_hash: String,
    pub size_bytes: u64,
    pub is_dir: bool,
    pub revision: u64,
    pub deleted: bool,
    pub deleted_by: Option<String>,
    pub enc_meta: String, // XChaCha20-Poly1305 encrypted metadata JSON (rel_path, title, etc.)
    pub holders: Vec<String>,
    /// Devices that have already applied this deletion tombstone (when `deleted == true`).
    /// Once every registered device subscribing to `category` has ACKed, the tombstone is purged.
    #[serde(default)]
    pub delete_acked_by: Vec<String>,
    pub updated_at_ms: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GlobalStateBlob {
    pub revision: u64,
    pub enc_payload: String, // XChaCha20-Poly1305 encrypted settings + progress + playlists
    pub updated_by: String,
    pub updated_at_ms: i64,
    /// Devices that have already generated or acknowledged this revision.
    /// Once every registered device in the room is in `delivered_to`, the blob is purged from cloud.
    #[serde(default)]
    pub delivered_to: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DropRecord {
    pub drop_id: String,
    pub from_device_id: String,
    pub target_device_ids: Vec<String>,
    /// "text" | "image" | "file"
    pub kind: String,
    /// XChaCha20-Poly1305 encrypted JSON metadata (+ inline text body <= 64KB when kind == "text").
    pub enc_meta: String,
    pub size_bytes: u64,
    pub created_at_ms: i64,
    #[serde(default)]
    pub acked_device_ids: Vec<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct RoomData {
    pub devices: HashMap<String, DeviceRecord>,
    pub items: HashMap<String, CatalogItem>,
    pub global_state: Option<GlobalStateBlob>,
    /// Monotonic state revision counter preserved even after `global_state` is purged.
    #[serde(default)]
    pub last_state_revision: u64,
    /// Recently revoked device IDs blocked from silent zombie reconnect unless explicitly re-paired.
    #[serde(default)]
    pub revoked_device_ids: HashSet<String>,
    /// Ephemeral E2EE Quick Drop manifests (zero file bytes stored; purged immediately once all targets ACK).
    #[serde(default)]
    pub drops: HashMap<String, DropRecord>,
    /// Monotonic high-water revisions of purged tombstones so re-imported files automatically
    /// receive a strictly higher revision and orphan zombie tombstones from older clients are rejected.
    #[serde(default)]
    pub purged_revs: HashMap<String, u64>,
}

#[derive(Debug, Default, Serialize, Deserialize)]
struct PersistedStore {
    rooms: HashMap<String, RoomData>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct WsPushEvent {
    pub event: String,
    pub device_id: Option<String>,
    pub revision: Option<u64>,
    pub server_time_ms: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct ReleaseAssetInfo {
    asset_name: String,
    download_url: String,
    size_bytes: u64,
    sha256: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct CachedReleaseMeta {
    tag_name: String,
    version_name: String,
    version_code: u32,
    notes: String,
    published_at_ms: i64,
    android: Option<ReleaseAssetInfo>,
    windows: Option<ReleaseAssetInfo>,
}

struct ReleaseCacheState {
    fetched_at: Option<Instant>,
    meta: Option<CachedReleaseMeta>,
}

#[derive(Debug, Deserialize)]
struct GhReleaseApi {
    tag_name: String,
    body: Option<String>,
    published_at: Option<String>,
    assets: Vec<GhAssetApi>,
}

#[derive(Debug, Deserialize)]
struct GhAssetApi {
    name: String,
    size: u64,
    browser_download_url: String,
}

#[derive(Debug, Deserialize)]
struct LatestManifestJson {
    version_name: Option<String>,
    version_code: Option<u32>,
    notes: Option<String>,
    published_at_ms: Option<i64>,
    android: Option<ManifestAssetOverride>,
    windows: Option<ManifestAssetOverride>,
}

#[derive(Debug, Deserialize)]
struct ManifestAssetOverride {
    asset_name: Option<String>,
    size_bytes: Option<u64>,
    sha256: Option<String>,
}

struct AppState {
    store: RwLock<PersistedStore>,
    /// Per-room broadcast channels for real-time push notifications.
    channels: RwLock<HashMap<String, broadcast::Sender<String>>>,
    /// Per-room active WS connection count per device_id.
    ws_counts: RwLock<HashMap<String, HashMap<String, usize>>>,
    data_path: PathBuf,
    /// Optional GitHub repo (`owner/repo`) for proxying and caching app updates.
    github_repo: Option<String>,
    github_token: Option<String>,
    update_cache_dir: PathBuf,
    http: reqwest::Client,
    release_cache: RwLock<ReleaseCacheState>,
    download_lock: Mutex<()>,
}

impl AppState {
    fn load(
        data_path: PathBuf,
        github_repo: Option<String>,
        github_token: Option<String>,
        update_cache_dir: PathBuf,
    ) -> Self {
        let mut store: PersistedStore = if data_path.is_file() {
            fs::read_to_string(&data_path)
                .ok()
                .and_then(|s| serde_json::from_str(&s).ok())
                .unwrap_or_default()
        } else {
            PersistedStore::default()
        };
        // Reset online flags cleanly on server restart & backfill legacy registration timestamps
        for room in store.rooms.values_mut() {
            for dev in room.devices.values_mut() {
                dev.online = false;
                if dev.registered_at_ms <= 0 {
                    dev.registered_at_ms = if dev.last_seen_ms > 0 {
                        dev.last_seen_ms
                    } else {
                        1
                    };
                }
            }
        }
        let http = reqwest::Client::builder()
            .user_agent("aio-coordinator/0.2")
            .timeout(Duration::from_secs(300))
            .build()
            .expect("Failed to construct HTTP client");
        Self {
            store: RwLock::new(store),
            channels: RwLock::new(HashMap::new()),
            ws_counts: RwLock::new(HashMap::new()),
            data_path,
            github_repo,
            github_token,
            update_cache_dir,
            http,
            release_cache: RwLock::new(ReleaseCacheState {
                fetched_at: None,
                meta: None,
            }),
            download_lock: Mutex::new(()),
        }
    }

    async fn persist(&self) {
        let snapshot = {
            let guard = self.store.read().await;
            serde_json::to_string(&*guard).ok()
        };
        if let Some(json) = snapshot {
            if let Some(parent) = self.data_path.parent() {
                let _ = fs::create_dir_all(parent);
            }
            let tmp = self.data_path.with_extension("json.tmp");
            if fs::write(&tmp, json).is_ok() {
                let _ = fs::rename(&tmp, &self.data_path);
            }
        }
    }

    async fn room_tx(&self, room_key: &str) -> broadcast::Sender<String> {
        {
            let guard = self.channels.read().await;
            if let Some(tx) = guard.get(room_key) {
                return tx.clone();
            }
        }
        let mut guard = self.channels.write().await;
        guard
            .entry(room_key.to_string())
            .or_insert_with(|| broadcast::channel(64).0)
            .clone()
    }

    async fn broadcast_event(&self, room_key: &str, ev: WsPushEvent) {
        let tx = self.room_tx(room_key).await;
        if let Ok(text) = serde_json::to_string(&ev) {
            let _ = tx.send(text);
        }
    }
}

fn extract_room_token(headers: &HeaderMap) -> Result<String, StatusCode> {
    let raw = headers
        .get("authorization")
        .and_then(|v| v.to_str().ok())
        .ok_or(StatusCode::UNAUTHORIZED)?;
    let token = raw
        .strip_prefix("Bearer ")
        .or_else(|| raw.strip_prefix("bearer "))
        .ok_or(StatusCode::UNAUTHORIZED)?
        .trim();
    if token.len() < 32 {
        return Err(StatusCode::UNAUTHORIZED);
    }
    Ok(token.to_string())
}

#[derive(Serialize)]
struct SnapshotResponse {
    devices: Vec<DeviceRecord>,
    items: Vec<CatalogItem>,
    global_state: Option<GlobalStateBlob>,
    drops: Vec<DropRecord>,
    server_time_ms: i64,
}

fn sorted_drops(room: &RoomData) -> Vec<DropRecord> {
    let mut drops: Vec<DropRecord> = room.drops.values().cloned().collect();
    drops.sort_by(|a, b| {
        b.created_at_ms
            .cmp(&a.created_at_ms)
            .then_with(|| a.drop_id.cmp(&b.drop_id))
    });
    drops
}

fn sorted_devices(room: &RoomData) -> Vec<DeviceRecord> {
    let mut devices: Vec<DeviceRecord> = room.devices.values().cloned().collect();
    devices.sort_by(|a, b| {
        a.registered_at_ms
            .cmp(&b.registered_at_ms)
            .then_with(|| a.device_id.cmp(&b.device_id))
    });
    devices
}

fn build_snapshot(room: &RoomData) -> SnapshotResponse {
    SnapshotResponse {
        devices: sorted_devices(room),
        items: room.items.values().cloned().collect(),
        global_state: room.global_state.clone(),
        drops: sorted_drops(room),
        server_time_ms: now_ms(),
    }
}

fn build_snapshot_for(room: &RoomData, requester_device_id: &str) -> SnapshotResponse {
    let gs = room.global_state.as_ref().and_then(|g| {
        if g.delivered_to.iter().any(|d| d == requester_device_id) {
            None
        } else {
            Some(g.clone())
        }
    });
    SnapshotResponse {
        devices: sorted_devices(room),
        items: room.items.values().cloned().collect(),
        global_state: gs,
        drops: sorted_drops(room),
        server_time_ms: now_ms(),
    }
}

/// Deletes the pending encrypted state blob immediately once every registered device has synced it.
fn purge_global_state_if_fully_delivered(room: &mut RoomData) -> bool {
    let Some(gs) = room.global_state.as_ref() else {
        return false;
    };
    let all_delivered = room
        .devices
        .keys()
        .all(|dev_id| gs.delivered_to.iter().any(|d| d == dev_id));
    if all_delivered {
        room.global_state = None;
        true
    } else {
        false
    }
}

/// Deletes `deleted == true` tombstones once every device subscribed to that category has ACKed.
fn purge_acked_tombstones(room: &mut RoomData) -> bool {
    let before = room.items.len();
    let devices = &room.devices;
    let mut purged: Vec<(String, u64)> = Vec::new();
    room.items.retain(|id, item| {
        if !item.deleted {
            return true;
        }
        let all_acked = devices.values().all(|dev| {
            let interested = dev.subscribed_categories.is_empty()
                || dev.subscribed_categories.iter().any(|c| c == &item.category);
            !interested || item.delete_acked_by.iter().any(|d| d == &dev.device_id)
        });
        if all_acked {
            purged.push((id.clone(), item.revision));
            false
        } else {
            true
        }
    });
    for (id, rev) in purged {
        let prev = room.purged_revs.get(&id).copied().unwrap_or(0);
        if rev > prev {
            room.purged_revs.insert(id, rev);
        }
    }
    if room.purged_revs.len() > 500 {
        let excess = room.purged_revs.len() - 400;
        let keys: Vec<String> = room.purged_revs.keys().take(excess).cloned().collect();
        for k in keys {
            room.purged_revs.remove(&k);
        }
    }
    room.items.len() != before
}

/// Deletes Quick Drop manifests immediately once every still-registered target device has ACKed.
fn purge_completed_drops(room: &mut RoomData) -> bool {
    let before = room.drops.len();
    let devices = &room.devices;
    room.drops.retain(|_, d| {
        if d.target_device_ids.is_empty() {
            return false;
        }
        let has_unacked_target = d.target_device_ids.iter().any(|tid| {
            let exists_or_no_registry = devices.is_empty() || devices.contains_key(tid);
            exists_or_no_registry && !d.acked_device_ids.iter().any(|a| a == tid)
        });
        has_unacked_target
    });
    room.drops.len() != before
}

async fn health(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    Json(serde_json::json!({
        "ok": true,
        "service": "aio-coordinator",
        "version": "0.4.1",
        "update_proxy_enabled": state.github_repo.is_some(),
        "time_ms": now_ms(),
    }))
}

fn parse_version_code_from_tag(tag: &str) -> (String, u32) {
    let clean = tag.trim().trim_start_matches(['v', 'V']);
    if let Some((ver, code_str)) = clean.split_once('+') {
        if let Ok(code) = code_str.parse::<u32>() {
            return (ver.to_string(), code);
        }
    }
    // Derive fallback numeric code from semver a.b.c -> a*10000 + b*100 + c
    let parts: Vec<u32> = clean
        .split('.')
        .filter_map(|p| p.parse::<u32>().ok())
        .collect();
    let code = match parts.as_slice() {
        [a, b, c, ..] => a * 10000 + b * 100 + c,
        [a, b] => a * 10000 + b * 100,
        [a] => *a,
        _ => 1,
    };
    (clean.to_string(), code)
}

async fn resolve_latest_release(
    state: &Arc<AppState>,
    force_refresh: bool,
) -> Result<Option<CachedReleaseMeta>, String> {
    let Some(repo) = state.github_repo.as_ref() else {
        return Ok(None);
    };

    if !force_refresh {
        let guard = state.release_cache.read().await;
        if let (Some(at), Some(meta)) = (guard.fetched_at, guard.meta.as_ref()) {
            if at.elapsed() < Duration::from_secs(300) {
                return Ok(Some(meta.clone()));
            }
        }
    }

    let api_url = format!("https://api.github.com/repos/{}/releases/latest", repo);
    let mut req = state
        .http
        .get(&api_url)
        .header("Accept", "application/vnd.github+json");
    if let Some(tok) = &state.github_token {
        req = req.header("Authorization", format!("Bearer {}", tok));
    }

    let resp = req
        .send()
        .await
        .map_err(|e| format!("查询 GitHub Release 失败: {}", e))?;

    if resp.status() == reqwest::StatusCode::NOT_FOUND {
        return Ok(None);
    }
    if !resp.status().is_success() {
        return Err(format!("GitHub API 返回 HTTP {}", resp.status().as_u16()));
    }

    let gh: GhReleaseApi = resp
        .json()
        .await
        .map_err(|e| format!("解析 GitHub Release JSON 失败: {}", e))?;

    // Check if release includes an explicit `latest.json` manifest with exact version_code & sha256
    let manifest_opt: Option<LatestManifestJson> = if let Some(mf_asset) = gh
        .assets
        .iter()
        .find(|a| a.name.eq_ignore_ascii_case("latest.json"))
    {
        let mut mreq = state.http.get(&mf_asset.browser_download_url);
        if let Some(tok) = &state.github_token {
            mreq = mreq.header("Authorization", format!("Bearer {}", tok));
        }
        match mreq.send().await {
            Ok(r) if r.status().is_success() => r
                .text()
                .await
                .ok()
                .and_then(|t| serde_json::from_str::<LatestManifestJson>(t.trim_start_matches('\u{feff}')).ok()),
            _ => None,
        }
    } else {
        None
    };

    let (fallback_ver, fallback_code) = parse_version_code_from_tag(&gh.tag_name);
    let version_name = manifest_opt
        .as_ref()
        .and_then(|m| m.version_name.clone())
        .unwrap_or(fallback_ver);
    let version_code = manifest_opt
        .as_ref()
        .and_then(|m| m.version_code)
        .unwrap_or(fallback_code);
    let notes = manifest_opt
        .as_ref()
        .and_then(|m| m.notes.clone())
        .or(gh.body)
        .unwrap_or_default();
    let published_at_ms = manifest_opt
        .as_ref()
        .and_then(|m| m.published_at_ms)
        .unwrap_or_else(now_ms);
    let _ = gh.published_at;

    let find_asset = |override_opt: Option<&ManifestAssetOverride>, ext: &str| -> Option<ReleaseAssetInfo> {
        let target_name = override_opt.and_then(|o| o.asset_name.as_deref());
        let asset = if let Some(name) = target_name {
            gh.assets.iter().find(|a| a.name.eq_ignore_ascii_case(name))
        } else {
            gh.assets
                .iter()
                .find(|a| a.name.to_ascii_lowercase().ends_with(ext))
        }?;
        Some(ReleaseAssetInfo {
            asset_name: asset.name.clone(),
            download_url: asset.browser_download_url.clone(),
            size_bytes: override_opt.and_then(|o| o.size_bytes).unwrap_or(asset.size),
            sha256: override_opt.and_then(|o| o.sha256.clone()),
        })
    };

    let meta = CachedReleaseMeta {
        tag_name: gh.tag_name,
        version_name,
        version_code,
        notes,
        published_at_ms,
        android: find_asset(manifest_opt.as_ref().and_then(|m| m.android.as_ref()), ".apk"),
        windows: find_asset(manifest_opt.as_ref().and_then(|m| m.windows.as_ref()), ".zip"),
    };

    {
        let mut guard = state.release_cache.write().await;
        guard.fetched_at = Some(Instant::now());
        guard.meta = Some(meta.clone());
    }

    Ok(Some(meta))
}

#[derive(Deserialize)]
struct LatestUpdateQuery {
    refresh: Option<u8>,
}

async fn get_latest_update(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Query(q): Query<LatestUpdateQuery>,
) -> Result<Json<serde_json::Value>, (StatusCode, String)> {
    extract_room_token(&headers).map_err(|s| (s, "未授权".to_string()))?;
    if state.github_repo.is_none() {
        return Ok(Json(serde_json::json!({
            "configured": false,
            "has_release": false,
        })));
    }

    let force = q.refresh.unwrap_or(0) == 1;
    let meta_opt = resolve_latest_release(&state, force)
        .await
        .map_err(|e| (StatusCode::BAD_GATEWAY, e))?;

    let Some(meta) = meta_opt else {
        return Ok(Json(serde_json::json!({
            "configured": true,
            "has_release": false,
        })));
    };

    Ok(Json(serde_json::json!({
        "configured": true,
        "has_release": true,
        "tag_name": meta.tag_name,
        "version_name": meta.version_name,
        "version_code": meta.version_code,
        "notes": meta.notes,
        "published_at_ms": meta.published_at_ms,
        "android": meta.android.as_ref().map(|a| serde_json::json!({
            "asset_name": a.asset_name,
            "size_bytes": a.size_bytes,
            "sha256": a.sha256,
        })),
        "windows": meta.windows.as_ref().map(|a| serde_json::json!({
            "asset_name": a.asset_name,
            "size_bytes": a.size_bytes,
            "sha256": a.sha256,
        })),
    })))
}

fn sanitize_path_segment(s: &str) -> String {
    s.chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '.' || c == '-' || c == '_' {
                c
            } else {
                '_'
            }
        })
        .collect()
}

fn prune_old_release_caches(cache_root: &PathBuf, keep_dir_name: &str) {
    let Ok(entries) = fs::read_dir(cache_root) else {
        return;
    };
    let mut dirs: Vec<(PathBuf, SystemTime)> = entries
        .flatten()
        .filter_map(|e| {
            let p = e.path();
            if p.is_dir() && e.file_name().to_string_lossy() != keep_dir_name {
                let mtime = e
                    .metadata()
                    .and_then(|m| m.modified())
                    .unwrap_or(UNIX_EPOCH);
                Some((p, mtime))
            } else {
                None
            }
        })
        .collect();
    dirs.sort_by(|a, b| b.1.cmp(&a.1));
    for (old_dir, _) in dirs.into_iter().skip(1) {
        let _ = fs::remove_dir_all(old_dir);
    }
}

async fn download_update(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    AxumPath(platform): AxumPath<String>,
) -> Result<Response, (StatusCode, String)> {
    extract_room_token(&headers).map_err(|s| (s, "未授权".to_string()))?;

    let meta = resolve_latest_release(&state, false)
        .await
        .map_err(|e| (StatusCode::BAD_GATEWAY, e))?
        .ok_or((StatusCode::NOT_FOUND, "暂无可下载的发布版本".to_string()))?;

    let asset = match platform.as_str() {
        "android" => meta.android.clone(),
        "windows" => meta.windows.clone(),
        _ => return Err((StatusCode::BAD_REQUEST, "仅支持 android 或 windows".to_string())),
    }
    .ok_or((StatusCode::NOT_FOUND, format!("当前版本未包含 {} 安装包", platform)))?;

    let safe_tag = sanitize_path_segment(&meta.tag_name);
    let safe_name = sanitize_path_segment(&asset.asset_name);
    let release_dir = state.update_cache_dir.join(&safe_tag);
    let cached_path = release_dir.join(&safe_name);
    let sha_sidecar = release_dir.join(format!("{}.sha256", safe_name));

    // Lazy download + local disk cache guarded by lock so concurrent devices share one fetch
    let computed_sha = {
        let _dl_guard = state.download_lock.lock().await;
        if !cached_path.is_file() {
            let _ = tokio::fs::create_dir_all(&release_dir).await;
            let tmp_path = release_dir.join(format!("{}.part", safe_name));
            info!(tag = %meta.tag_name, asset = %asset.asset_name, "Caching release asset from GitHub");

            let mut req = state.http.get(&asset.download_url);
            if let Some(tok) = &state.github_token {
                req = req.header("Authorization", format!("Bearer {}", tok));
            }
            let resp = req
                .send()
                .await
                .map_err(|e| (StatusCode::BAD_GATEWAY, format!("从 GitHub 拉取安装包失败: {}", e)))?;
            if !resp.status().is_success() {
                return Err((
                    StatusCode::BAD_GATEWAY,
                    format!("GitHub 下载返回 HTTP {}", resp.status().as_u16()),
                ));
            }

            let mut out = tokio::fs::File::create(&tmp_path)
                .await
                .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
            let mut hasher = Sha256::new();
            let mut stream = resp.bytes_stream();
            while let Some(chunk_res) = stream.next().await {
                let chunk = chunk_res
                    .map_err(|e| (StatusCode::BAD_GATEWAY, format!("下载流中断: {}", e)))?;
                hasher.update(&chunk);
                out.write_all(&chunk)
                    .await
                    .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
            }
            out.flush()
                .await
                .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
            drop(out);

            let actual_sha: String = hasher
                .finalize()
                .iter()
                .map(|b| format!("{:02x}", b))
                .collect();

            if let Some(expected) = asset.sha256.as_ref().filter(|s| !s.trim().is_empty()) {
                if !actual_sha.eq_ignore_ascii_case(expected.trim()) {
                    let _ = tokio::fs::remove_file(&tmp_path).await;
                    return Err((
                        StatusCode::BAD_GATEWAY,
                        "安装包 SHA-256 校验失败，已自动丢弃".to_string(),
                    ));
                }
            }

            let _ = tokio::fs::write(&sha_sidecar, &actual_sha).await;
            tokio::fs::rename(&tmp_path, &cached_path)
                .await
                .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
            prune_old_release_caches(&state.update_cache_dir, &safe_tag);
            actual_sha
        } else {
            tokio::fs::read_to_string(&sha_sidecar)
                .await
                .ok()
                .map(|s| s.trim().to_string())
                .or_else(|| asset.sha256.clone())
                .unwrap_or_default()
        }
    };

    let file = tokio::fs::File::open(&cached_path)
        .await
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let file_len = file
        .metadata()
        .await
        .map(|m| m.len())
        .unwrap_or(asset.size_bytes);
    let stream = ReaderStream::with_capacity(file, 64 * 1024);

    let content_type = if platform == "android" {
        "application/vnd.android.package-archive"
    } else {
        "application/zip"
    };

    let mut builder = Response::builder()
        .status(StatusCode::OK)
        .header(header::CONTENT_TYPE, content_type)
        .header(header::CONTENT_LENGTH, file_len.to_string())
        .header(
            header::CONTENT_DISPOSITION,
            format!("attachment; filename=\"{}\"", safe_name),
        );
    if !computed_sha.is_empty() {
        if let Ok(hv) = HeaderValue::from_str(&computed_sha) {
            builder = builder.header("x-aio-sha256", hv);
        }
    }
    builder
        .body(Body::from_stream(stream))
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))
}

async fn get_snapshot(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
) -> Result<Json<SnapshotResponse>, StatusCode> {
    let room_key = extract_room_token(&headers)?;
    let guard = state.store.read().await;
    let room = guard.rooms.get(&room_key).cloned().unwrap_or_default();
    Ok(Json(build_snapshot(&room)))
}

#[derive(Deserialize)]
struct RegisterDeviceReq {
    device_id: String,
    enc_name: String,
    node_id: String,
    iroh_addr_json: String,
    subscribed_categories: Vec<String>,
    #[serde(default)]
    force_rejoin: bool,
    #[serde(default)]
    device_type: String,
}

async fn register_device(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Json(req): Json<RegisterDeviceReq>,
) -> Result<Json<SnapshotResponse>, StatusCode> {
    let room_key = extract_room_token(&headers)?;
    let snap = {
        let mut guard = state.store.write().await;
        let room = guard.rooms.entry(room_key.clone()).or_default();
        if room.revoked_device_ids.contains(&req.device_id) {
            if req.force_rejoin {
                room.revoked_device_ids.remove(&req.device_id);
            } else {
                return Err(StatusCode::GONE);
            }
        }
        let existing = room.devices.get(&req.device_id);
        let was_online = existing.map(|d| d.online).unwrap_or(false);
        let now = now_ms();
        let registered_at_ms = existing
            .map(|d| d.registered_at_ms)
            .filter(|&ts| ts > 0)
            .unwrap_or(now);
        let device_type = if !req.device_type.trim().is_empty() {
            req.device_type.trim().to_string()
        } else {
            existing
                .map(|d| d.device_type.clone())
                .unwrap_or_default()
        };
        room.devices.insert(
            req.device_id.clone(),
            DeviceRecord {
                device_id: req.device_id.clone(),
                enc_name: req.enc_name,
                node_id: req.node_id,
                iroh_addr_json: req.iroh_addr_json,
                subscribed_categories: req.subscribed_categories,
                online: was_online,
                last_seen_ms: now,
                registered_at_ms,
                device_type,
            },
        );
        build_snapshot_for(room, &req.device_id)
    };
    state.persist().await;
    state
        .broadcast_event(
            &room_key,
            WsPushEvent {
                event: "device_updated".to_string(),
                device_id: Some(req.device_id),
                revision: None,
                server_time_ms: now_ms(),
            },
        )
        .await;
    Ok(Json(snap))
}

#[derive(Deserialize)]
struct RemoveDeviceReq {
    device_id: String,
}

fn remove_device_from_room(room: &mut RoomData, device_id: &str) -> bool {
    let removed = room.devices.remove(device_id).is_some();
    for item in room.items.values_mut() {
        item.holders.retain(|h| h != device_id);
        item.delete_acked_by.retain(|d| d != device_id);
    }
    if let Some(gs) = room.global_state.as_mut() {
        gs.delivered_to.retain(|d| d != device_id);
    }
    room.drops.retain(|_, d| {
        d.target_device_ids.retain(|t| t != device_id);
        d.acked_device_ids.retain(|a| a != device_id);
        // File/image drops cannot be fetched if the sender device itself was permanently removed.
        !(d.from_device_id == device_id && d.kind != "text")
    });
    if removed {
        if room.revoked_device_ids.len() >= 200 {
            room.revoked_device_ids.clear();
        }
        room.revoked_device_ids.insert(device_id.to_string());
    }
    purge_global_state_if_fully_delivered(room);
    purge_acked_tombstones(room);
    purge_completed_drops(room);
    removed
}

async fn remove_device(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Json(req): Json<RemoveDeviceReq>,
) -> Result<Json<SnapshotResponse>, StatusCode> {
    let room_key = extract_room_token(&headers)?;
    let (snap, removed) = {
        let mut guard = state.store.write().await;
        let room = guard.rooms.entry(room_key.clone()).or_default();
        let removed = remove_device_from_room(room, &req.device_id);
        (build_snapshot(room), removed)
    };
    {
        let mut counts = state.ws_counts.write().await;
        if let Some(room_map) = counts.get_mut(&room_key) {
            room_map.remove(&req.device_id);
        }
    }
    if removed {
        state.persist().await;
        state
            .broadcast_event(
                &room_key,
                WsPushEvent {
                    event: "device_removed".to_string(),
                    device_id: Some(req.device_id),
                    revision: None,
                    server_time_ms: now_ms(),
                },
            )
            .await;
    }
    Ok(Json(snap))
}

#[derive(Deserialize)]
struct IncomingManifestItem {
    item_id: String,
    category: String,
    content_hash: String,
    size_bytes: u64,
    is_dir: bool,
    revision: u64,
    deleted: bool,
    enc_meta: String,
}

#[derive(Deserialize)]
struct PushManifestReq {
    device_id: String,
    /// Complete list of item_ids currently present on this device (for holder bookkeeping).
    present_item_ids: Vec<String>,
    /// New, updated, or deleted (tombstone) items to merge into global catalog.
    mutations: Vec<IncomingManifestItem>,
    /// Deleted item_ids already applied locally by this device (for tombstone zero-retention purge).
    #[serde(default)]
    acked_deleted_item_ids: Vec<String>,
}

fn merge_manifest_mutation(room: &mut RoomData, device_id: &str, m: IncomingManifestItem) -> bool {
    match room.items.get_mut(&m.item_id) {
        Some(existing) => {
            // A brand-new file placed at a previously deleted path (different content hash)
            // MUST resurrect cleanly instead of being eaten by an older deletion tombstone!
            let resurrect_new_content = existing.deleted
                && !m.deleted
                && !m.content_hash.is_empty()
                && m.content_hash != existing.content_hash;
            if m.revision > existing.revision
                || (m.revision == existing.revision && m.deleted && !existing.deleted)
                || resurrect_new_content
            {
                let prev_rev = existing.revision;
                let prev_deleted = existing.deleted;
                let next_rev = if resurrect_new_content {
                    existing.revision.max(m.revision) + 1
                } else {
                    m.revision
                };
                let hash_changed = existing.content_hash != m.content_hash;
                existing.category = m.category;
                existing.content_hash = m.content_hash;
                existing.size_bytes = m.size_bytes;
                existing.is_dir = m.is_dir;
                existing.revision = next_rev;
                existing.deleted = m.deleted;
                existing.enc_meta = m.enc_meta;
                existing.updated_at_ms = now_ms();
                if m.deleted {
                    if !prev_deleted {
                        info!(
                            device_id = %device_id,
                            item_id = %existing.item_id,
                            category = %existing.category,
                            prev_rev,
                            next_rev,
                            "Manifest item marked deleted"
                        );
                    }
                    existing.deleted_by = Some(device_id.to_string());
                    existing.holders.clear();
                    existing.delete_acked_by = vec![device_id.to_string()];
                } else {
                    if prev_deleted {
                        info!(
                            device_id = %device_id,
                            item_id = %existing.item_id,
                            category = %existing.category,
                            prev_rev,
                            next_rev,
                            "Manifest item resurrected"
                        );
                    }
                    existing.deleted_by = None;
                    existing.delete_acked_by.clear();
                    if hash_changed || resurrect_new_content {
                        existing.holders = vec![device_id.to_string()];
                    } else if !existing.holders.iter().any(|h| h == device_id) {
                        existing.holders.push(device_id.to_string());
                    }
                }
                true
            } else if !m.deleted
                && !existing.deleted
                && existing.content_hash == m.content_hash
                && !existing.holders.iter().any(|h| h == device_id)
            {
                existing.holders.push(device_id.to_string());
                true
            } else {
                false
            }
        }
        None => {
            // Never allow orphan/zombie deletion tombstones to be re-created after purge
            // (e.g. from older clients that still re-broadcast local deleted entries).
            if m.deleted {
                return false;
            }
            let purged_rev = room.purged_revs.remove(&m.item_id).unwrap_or(0);
            let next_rev = m.revision.max(1).max(purged_rev + 1);
            room.items.insert(
                m.item_id.clone(),
                CatalogItem {
                    item_id: m.item_id,
                    category: m.category,
                    content_hash: m.content_hash,
                    size_bytes: m.size_bytes,
                    is_dir: m.is_dir,
                    revision: next_rev,
                    deleted: false,
                    deleted_by: None,
                    enc_meta: m.enc_meta,
                    holders: vec![device_id.to_string()],
                    delete_acked_by: Vec::new(),
                    updated_at_ms: now_ms(),
                },
            );
            true
        }
    }
}

async fn push_manifest(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Json(req): Json<PushManifestReq>,
) -> Result<Json<SnapshotResponse>, StatusCode> {
    let room_key = extract_room_token(&headers)?;
    let present_set: HashSet<String> = req.present_item_ids.into_iter().collect();
    let mut changed = false;

    let snap = {
        let mut guard = state.store.write().await;
        let room = guard.rooms.entry(room_key.clone()).or_default();

        if room.revoked_device_ids.contains(&req.device_id) {
            return Err(StatusCode::GONE);
        }

        // Update device last_seen
        if let Some(dev) = room.devices.get_mut(&req.device_id) {
            dev.last_seen_ms = now_ms();
        }

        // Merge mutations using monotonic revision + new-content resurrection
        for m in req.mutations {
            if merge_manifest_mutation(room, &req.device_id, m) {
                changed = true;
            }
        }

        // Record deletion ACKs from this device
        for ack_id in req.acked_deleted_item_ids {
            if let Some(item) = room.items.get_mut(&ack_id) {
                if item.deleted && !item.delete_acked_by.contains(&req.device_id) {
                    item.delete_acked_by.push(req.device_id.clone());
                    changed = true;
                }
            }
        }

        // Reconcile holders for this device based on present_set
        for item in room.items.values_mut() {
            if item.deleted {
                item.holders.clear();
                continue;
            }
            let has_now = present_set.contains(&item.item_id);
            let had_before = item.holders.contains(&req.device_id);
            if has_now && !had_before {
                item.holders.push(req.device_id.clone());
                changed = true;
            } else if !has_now && had_before {
                item.holders.retain(|h| h != &req.device_id);
                changed = true;
            }
        }

        if purge_acked_tombstones(room) {
            changed = true;
        }

        build_snapshot_for(room, &req.device_id)
    };

    if changed {
        state.persist().await;
        state
            .broadcast_event(
                &room_key,
                WsPushEvent {
                    event: "catalog_updated".to_string(),
                    device_id: Some(req.device_id),
                    revision: None,
                    server_time_ms: now_ms(),
                },
            )
            .await;
    }

    Ok(Json(snap))
}

#[derive(Deserialize)]
struct AckHolderReq {
    device_id: String,
    item_id: String,
}

async fn ack_holder(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Json(req): Json<AckHolderReq>,
) -> Result<StatusCode, StatusCode> {
    let room_key = extract_room_token(&headers)?;
    let mut updated = false;
    {
        let mut guard = state.store.write().await;
        if let Some(room) = guard.rooms.get_mut(&room_key) {
            if let Some(item) = room.items.get_mut(&req.item_id) {
                if !item.deleted && !item.holders.contains(&req.device_id) {
                    item.holders.push(req.device_id.clone());
                    updated = true;
                }
            }
        }
    }
    if updated {
        state.persist().await;
        state
            .broadcast_event(
                &room_key,
                WsPushEvent {
                    event: "holder_updated".to_string(),
                    device_id: Some(req.device_id),
                    revision: None,
                    server_time_ms: now_ms(),
                },
            )
            .await;
    }
    Ok(StatusCode::OK)
}

#[derive(Deserialize)]
struct PushGlobalStateReq {
    device_id: String,
    revision: u64,
    enc_payload: String,
}

#[derive(Deserialize)]
struct AckGlobalStateReq {
    device_id: String,
    revision: u64,
}

async fn push_global_state(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Json(req): Json<PushGlobalStateReq>,
) -> Result<Json<GlobalStateBlob>, StatusCode> {
    let room_key = extract_room_token(&headers)?;
    let (blob, accepted, has_pending_peers) = {
        let mut guard = state.store.write().await;
        let room = guard.rooms.entry(room_key.clone()).or_default();
        let cur_rev = room
            .last_state_revision
            .max(room.global_state.as_ref().map(|g| g.revision).unwrap_or(0));
        if req.revision >= cur_rev || room.global_state.is_none() {
            let next_rev = req.revision.max(cur_rev + 1);
            room.last_state_revision = next_rev;
            let has_other_devices = room.devices.keys().any(|id| id != &req.device_id);
            let now = now_ms();
            if has_other_devices {
                let b = GlobalStateBlob {
                    revision: next_rev,
                    enc_payload: req.enc_payload,
                    updated_by: req.device_id.clone(),
                    updated_at_ms: now,
                    delivered_to: vec![req.device_id.clone()],
                };
                room.global_state = Some(b.clone());
                (b, true, true)
            } else {
                // Single device in room: already synced everywhere, retain nothing in cloud.
                room.global_state = None;
                let resp_blob = GlobalStateBlob {
                    revision: next_rev,
                    enc_payload: String::new(),
                    updated_by: req.device_id.clone(),
                    updated_at_ms: now,
                    delivered_to: vec![req.device_id.clone()],
                };
                (resp_blob, true, false)
            }
        } else {
            (room.global_state.clone().unwrap(), false, false)
        }
    };
    if accepted {
        state.persist().await;
        if has_pending_peers {
            state
                .broadcast_event(
                    &room_key,
                    WsPushEvent {
                        event: "state_updated".to_string(),
                        device_id: Some(req.device_id),
                        revision: Some(blob.revision),
                        server_time_ms: now_ms(),
                    },
                )
                .await;
        }
    }
    Ok(Json(blob))
}

async fn ack_global_state(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Json(req): Json<AckGlobalStateReq>,
) -> Result<StatusCode, StatusCode> {
    let room_key = extract_room_token(&headers)?;
    let mut changed = false;
    {
        let mut guard = state.store.write().await;
        if let Some(room) = guard.rooms.get_mut(&room_key) {
            if let Some(gs) = room.global_state.as_mut() {
                if req.revision >= gs.revision
                    && !gs.delivered_to.iter().any(|d| d == &req.device_id)
                {
                    gs.delivered_to.push(req.device_id.clone());
                    changed = true;
                }
            }
            if purge_global_state_if_fully_delivered(room) {
                changed = true;
            }
        }
    }
    if changed {
        state.persist().await;
    }
    Ok(StatusCode::OK)
}

const MAX_DROP_ENC_META_BYTES: usize = 180 * 1024;
const MAX_PENDING_DROPS_PER_ROOM: usize = 200;

#[derive(Serialize)]
struct DropListResponse {
    devices: Vec<DeviceRecord>,
    drops: Vec<DropRecord>,
    server_time_ms: i64,
}

async fn list_drops(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
) -> Result<Json<DropListResponse>, StatusCode> {
    let room_key = extract_room_token(&headers)?;
    let guard = state.store.read().await;
    let room = guard.rooms.get(&room_key).cloned().unwrap_or_default();
    Ok(Json(DropListResponse {
        devices: sorted_devices(&room),
        drops: sorted_drops(&room),
        server_time_ms: now_ms(),
    }))
}

#[derive(Deserialize)]
struct CreateDropReq {
    drop_id: String,
    from_device_id: String,
    #[serde(default)]
    target_device_ids: Vec<String>,
    kind: String,
    enc_meta: String,
    #[serde(default)]
    size_bytes: u64,
}

fn create_drop_in_room(
    room: &mut RoomData,
    req: CreateDropReq,
) -> Result<DropRecord, StatusCode> {
    let drop_id = req.drop_id.trim().to_string();
    let from_id = req.from_device_id.trim().to_string();
    if drop_id.is_empty()
        || drop_id.len() > 128
        || from_id.is_empty()
        || req.enc_meta.is_empty()
        || req.enc_meta.len() > MAX_DROP_ENC_META_BYTES
    {
        return Err(StatusCode::BAD_REQUEST);
    }
    if room.revoked_device_ids.contains(&from_id) {
        return Err(StatusCode::GONE);
    }
    let kind = match req.kind.trim() {
        "text" | "image" | "file" => req.kind.trim().to_string(),
        _ => return Err(StatusCode::BAD_REQUEST),
    };

    // Resolve target devices: empty list means "all other registered devices in this room".
    let mut resolved_targets: Vec<String> = Vec::new();
    if req.target_device_ids.is_empty() {
        for dev in sorted_devices(room) {
            if dev.device_id != from_id {
                resolved_targets.push(dev.device_id);
            }
        }
    } else {
        for tid in req.target_device_ids {
            let clean = tid.trim();
            if !clean.is_empty()
                && clean != from_id
                && (room.devices.is_empty() || room.devices.contains_key(clean))
                && !resolved_targets.iter().any(|x| x == clean)
            {
                resolved_targets.push(clean.to_string());
            }
        }
    }
    if resolved_targets.is_empty() {
        return Err(StatusCode::BAD_REQUEST);
    }

    // Cap pending room drops cleanly so stale abandoned items never grow unbounded.
    if room.drops.len() >= MAX_PENDING_DROPS_PER_ROOM {
        let mut oldest: Vec<(String, i64)> = room
            .drops
            .iter()
            .map(|(k, v)| (k.clone(), v.created_at_ms))
            .collect();
        oldest.sort_by_key(|(_, ts)| *ts);
        for (old_id, _) in oldest
            .into_iter()
            .take(room.drops.len() + 1 - MAX_PENDING_DROPS_PER_ROOM)
        {
            room.drops.remove(&old_id);
        }
    }

    let rec = DropRecord {
        drop_id: drop_id.clone(),
        from_device_id: from_id,
        target_device_ids: resolved_targets,
        kind,
        enc_meta: req.enc_meta,
        size_bytes: req.size_bytes,
        created_at_ms: now_ms(),
        acked_device_ids: Vec::new(),
    };
    room.drops.insert(drop_id, rec.clone());
    Ok(rec)
}

async fn create_drop(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Json(req): Json<CreateDropReq>,
) -> Result<Json<DropRecord>, StatusCode> {
    let room_key = extract_room_token(&headers)?;
    let from_id = req.from_device_id.clone();
    let rec = {
        let mut guard = state.store.write().await;
        let room = guard.rooms.entry(room_key.clone()).or_default();
        create_drop_in_room(room, req)?
    };
    state.persist().await;
    state
        .broadcast_event(
            &room_key,
            WsPushEvent {
                event: "drop_updated".to_string(),
                device_id: Some(from_id),
                revision: None,
                server_time_ms: now_ms(),
            },
        )
        .await;
    Ok(Json(rec))
}

#[derive(Deserialize)]
struct AckDropReq {
    drop_id: String,
    device_id: String,
}

fn ack_drop_in_room(room: &mut RoomData, drop_id: &str, device_id: &str) -> (bool, bool) {
    let mut changed = false;
    if let Some(d) = room.drops.get_mut(drop_id) {
        if !d.acked_device_ids.iter().any(|a| a == device_id) {
            d.acked_device_ids.push(device_id.to_string());
            changed = true;
        }
    }
    let purged = purge_completed_drops(room);
    (changed || purged, purged)
}

async fn ack_drop(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Json(req): Json<AckDropReq>,
) -> Result<Json<serde_json::Value>, StatusCode> {
    let room_key = extract_room_token(&headers)?;
    let (changed, purged) = {
        let mut guard = state.store.write().await;
        if let Some(room) = guard.rooms.get_mut(&room_key) {
            ack_drop_in_room(room, req.drop_id.trim(), req.device_id.trim())
        } else {
            (false, true)
        }
    };
    if changed {
        state.persist().await;
        state
            .broadcast_event(
                &room_key,
                WsPushEvent {
                    event: "drop_updated".to_string(),
                    device_id: Some(req.device_id),
                    revision: None,
                    server_time_ms: now_ms(),
                },
            )
            .await;
    }
    Ok(Json(serde_json::json!({
        "ok": true,
        "purged": purged,
    })))
}

#[derive(Deserialize)]
struct CancelDropReq {
    drop_id: String,
    device_id: String,
}

fn cancel_drop_in_room(room: &mut RoomData, drop_id: &str, device_id: &str) -> bool {
    let mut changed = false;
    if let Some(d) = room.drops.get_mut(drop_id) {
        if d.from_device_id == device_id {
            room.drops.remove(drop_id);
            return true;
        }
        let prev_len = d.target_device_ids.len();
        d.target_device_ids.retain(|t| t != device_id);
        if d.target_device_ids.len() != prev_len {
            changed = true;
        }
    }
    if purge_completed_drops(room) {
        changed = true;
    }
    changed
}

async fn cancel_drop(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Json(req): Json<CancelDropReq>,
) -> Result<Json<serde_json::Value>, StatusCode> {
    let room_key = extract_room_token(&headers)?;
    let changed = {
        let mut guard = state.store.write().await;
        if let Some(room) = guard.rooms.get_mut(&room_key) {
            cancel_drop_in_room(room, req.drop_id.trim(), req.device_id.trim())
        } else {
            false
        }
    };
    if changed {
        state.persist().await;
        state
            .broadcast_event(
                &room_key,
                WsPushEvent {
                    event: "drop_updated".to_string(),
                    device_id: Some(req.device_id),
                    revision: None,
                    server_time_ms: now_ms(),
                },
            )
            .await;
    }
    Ok(Json(serde_json::json!({ "ok": true })))
}

#[derive(Deserialize)]
struct WsQuery {
    token: String,
    device_id: String,
}

async fn ws_handler(
    ws: WebSocketUpgrade,
    Query(q): Query<WsQuery>,
    State(state): State<Arc<AppState>>,
) -> Result<impl IntoResponse, StatusCode> {
    if q.token.trim().len() < 32 || q.device_id.trim().is_empty() {
        return Err(StatusCode::UNAUTHORIZED);
    }
    Ok(ws.on_upgrade(move |socket| handle_ws(socket, state, q.token, q.device_id)))
}

async fn handle_ws(
    socket: WebSocket,
    state: Arc<AppState>,
    room_key: String,
    device_id: String,
) {
    // Mark device online
    {
        let mut counts = state.ws_counts.write().await;
        let c = counts
            .entry(room_key.clone())
            .or_default()
            .entry(device_id.clone())
            .or_insert(0);
        *c += 1;
    }
    {
        let mut guard = state.store.write().await;
        if let Some(room) = guard.rooms.get_mut(&room_key) {
            if let Some(dev) = room.devices.get_mut(&device_id) {
                dev.online = true;
                dev.last_seen_ms = now_ms();
            }
        }
    }
    state
        .broadcast_event(
            &room_key,
            WsPushEvent {
                event: "device_online".to_string(),
                device_id: Some(device_id.clone()),
                revision: None,
                server_time_ms: now_ms(),
            },
        )
        .await;

    let mut rx = state.room_tx(&room_key).await.subscribe();
    let (mut sender, mut receiver) = socket.split();
    let (direct_tx, mut direct_rx) = tokio::sync::mpsc::unbounded_channel::<Message>();

    let send_task = tokio::spawn(async move {
        loop {
            tokio::select! {
                Some(direct_msg) = direct_rx.recv() => {
                    if sender.send(direct_msg).await.is_err() {
                        break;
                    }
                }
                res = rx.recv() => {
                    match res {
                        Ok(msg) => {
                            if sender.send(Message::Text(msg.into())).await.is_err() {
                                break;
                            }
                        }
                        Err(broadcast::error::RecvError::Lagged(_)) => continue,
                        Err(_) => break,
                    }
                }
            }
        }
    });

    while let Some(Ok(msg)) = receiver.next().await {
        match msg {
            Message::Close(_) => break,
            Message::Ping(payload) => {
                let _ = direct_tx.send(Message::Pong(payload));
            }
            Message::Text(txt) if txt.as_str() == "ping" => {
                let mut guard = state.store.write().await;
                if let Some(room) = guard.rooms.get_mut(&room_key) {
                    if let Some(dev) = room.devices.get_mut(&device_id) {
                        dev.last_seen_ms = now_ms();
                    }
                }
                let _ = direct_tx.send(Message::Text("pong".into()));
            }
            _ => {}
        }
    }

    send_task.abort();

    // Mark device offline if no remaining sockets for this device
    let still_online = {
        let mut counts = state.ws_counts.write().await;
        if let Some(room_map) = counts.get_mut(&room_key) {
            if let Some(c) = room_map.get_mut(&device_id) {
                *c = c.saturating_sub(1);
                *c > 0
            } else {
                false
            }
        } else {
            false
        }
    };

    if !still_online {
        {
            let mut guard = state.store.write().await;
            if let Some(room) = guard.rooms.get_mut(&room_key) {
                if let Some(dev) = room.devices.get_mut(&device_id) {
                    dev.online = false;
                    dev.last_seen_ms = now_ms();
                }
            }
        }
        state
            .broadcast_event(
                &room_key,
                WsPushEvent {
                    event: "device_offline".to_string(),
                    device_id: Some(device_id),
                    revision: None,
                    server_time_ms: now_ms(),
                },
            )
            .await;
    }
}

#[tokio::main]
async fn main() {
    tracing_subscriber::fmt()
        .with_env_filter(
            env::var("RUST_LOG").unwrap_or_else(|_| "aio_coordinator=info".to_string()),
        )
        .init();

    let bind = env::var("AIO_BIND").unwrap_or_else(|_| "0.0.0.0:18443".to_string());
    let data_path = PathBuf::from(
        env::var("AIO_DATA_PATH").unwrap_or_else(|_| "/data/state.json".to_string()),
    );
    let update_cache_dir = PathBuf::from(
        env::var("AIO_UPDATE_CACHE_DIR").unwrap_or_else(|_| {
            data_path
                .parent()
                .map(|p| p.join("releases").to_string_lossy().to_string())
                .unwrap_or_else(|| "/data/releases".to_string())
        }),
    );
    let github_repo = env::var("AIO_GITHUB_REPO")
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    let github_token = env::var("AIO_GITHUB_TOKEN")
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());

    let state = Arc::new(AppState::load(
        data_path.clone(),
        github_repo.clone(),
        github_token,
        update_cache_dir,
    ));

    let app = Router::new()
        .route("/health", get(health))
        .route("/api/v1/snapshot", get(get_snapshot))
        .route("/api/v1/device/register", post(register_device))
        .route("/api/v1/device/remove", post(remove_device))
        .route("/api/v1/manifest/push", post(push_manifest))
        .route("/api/v1/manifest/ack_holder", post(ack_holder))
        .route("/api/v1/state/push", post(push_global_state))
        .route("/api/v1/state/ack", post(ack_global_state))
        .route("/api/v1/drop/list", get(list_drops))
        .route("/api/v1/drop/create", post(create_drop))
        .route("/api/v1/drop/ack", post(ack_drop))
        .route("/api/v1/drop/cancel", post(cancel_drop))
        .route("/api/v1/update/latest", get(get_latest_update))
        .route("/api/v1/update/download/{platform}", get(download_update))
        .route("/api/v1/ws", get(ws_handler))
        .with_state(state);

    let addr: SocketAddr = bind.parse().expect("Invalid AIO_BIND address");
    info!(%addr, ?data_path, ?github_repo, "AiO coordinator listening");
    let listener = tokio::net::TcpListener::bind(addr).await.unwrap();
    if let Err(e) = axum::serve(listener, app).await {
        warn!("Server error: {e}");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mk_dev(id: &str) -> DeviceRecord {
        DeviceRecord {
            device_id: id.to_string(),
            enc_name: String::new(),
            node_id: String::new(),
            iroh_addr_json: String::new(),
            subscribed_categories: vec![],
            online: true,
            last_seen_ms: 0,
            registered_at_ms: 1000,
            device_type: "phone".to_string(),
        }
    }

    #[test]
    fn orders_devices_by_registration_time() {
        let mut room = RoomData::default();
        let mut d3 = mk_dev("tablet");
        d3.registered_at_ms = 300;
        let mut d1 = mk_dev("pc");
        d1.registered_at_ms = 100;
        let mut d2 = mk_dev("phone");
        d2.registered_at_ms = 200;
        room.devices.insert("tablet".into(), d3);
        room.devices.insert("pc".into(), d1);
        room.devices.insert("phone".into(), d2);

        let snap = build_snapshot(&room);
        let ids: Vec<&str> = snap.devices.iter().map(|d| d.device_id.as_str()).collect();
        assert_eq!(ids, vec!["pc", "phone", "tablet"]);
    }

    #[test]
    fn purges_global_state_once_all_devices_ack() {
        let mut room = RoomData::default();
        room.devices.insert("dev_a".into(), mk_dev("dev_a"));
        room.devices.insert("dev_b".into(), mk_dev("dev_b"));
        room.devices.insert("dev_c".into(), mk_dev("dev_c"));
        room.last_state_revision = 5;
        room.global_state = Some(GlobalStateBlob {
            revision: 5,
            enc_payload: "ciphertext".into(),
            updated_by: "dev_a".into(),
            updated_at_ms: 1000,
            delivered_to: vec!["dev_a".into()],
        });

        // dev_a already has it -> snapshot omits payload
        assert!(build_snapshot_for(&room, "dev_a").global_state.is_none());
        // dev_b has not acked yet -> snapshot returns payload
        assert!(build_snapshot_for(&room, "dev_b").global_state.is_some());

        // dev_b acks -> dev_c still offline/unacked -> still retained
        room.global_state.as_mut().unwrap().delivered_to.push("dev_b".into());
        assert!(!purge_global_state_if_fully_delivered(&mut room));
        assert!(room.global_state.is_some());

        // dev_c acks -> all 3 devices delivered -> purged immediately!
        room.global_state.as_mut().unwrap().delivered_to.push("dev_c".into());
        assert!(purge_global_state_if_fully_delivered(&mut room));
        assert!(room.global_state.is_none());
        assert_eq!(room.last_state_revision, 5);
    }

    #[test]
    fn removes_device_from_holders_and_purges_state() {
        let mut room = RoomData::default();
        room.devices.insert("dev_a".into(), mk_dev("dev_a"));
        room.devices.insert("dev_ghost".into(), mk_dev("dev_ghost"));
        room.items.insert(
            "item1".into(),
            CatalogItem {
                item_id: "item1".into(),
                category: "music".into(),
                content_hash: "h".into(),
                size_bytes: 100,
                is_dir: false,
                revision: 1,
                deleted: false,
                deleted_by: None,
                enc_meta: String::new(),
                holders: vec!["dev_a".into(), "dev_ghost".into()],
                delete_acked_by: vec![],
                updated_at_ms: 0,
            },
        );
        room.global_state = Some(GlobalStateBlob {
            revision: 2,
            enc_payload: "cipher".into(),
            updated_by: "dev_a".into(),
            updated_at_ms: 100,
            delivered_to: vec!["dev_a".into()],
        });

        assert!(remove_device_from_room(&mut room, "dev_ghost"));
        assert!(!room.devices.contains_key("dev_ghost"));
        assert!(room.revoked_device_ids.contains("dev_ghost"));
        assert_eq!(room.items["item1"].holders, vec!["dev_a".to_string()]);
        // Removing the only unacked ghost device must immediately purge cloud state!
        assert!(room.global_state.is_none());
    }

    #[test]
    fn purges_delete_tombstone_once_all_subscribed_devices_ack() {
        let mut room = RoomData::default();
        let mut dev_a = mk_dev("dev_a");
        dev_a.subscribed_categories = vec!["music".into(), "novel".into()];
        let mut dev_b = mk_dev("dev_b");
        dev_b.subscribed_categories = vec!["music".into()];
        let mut dev_c = mk_dev("dev_c");
        dev_c.subscribed_categories = vec!["comic".into()]; // Not subscribed to music
        room.devices.insert("dev_a".into(), dev_a);
        room.devices.insert("dev_b".into(), dev_b);
        room.devices.insert("dev_c".into(), dev_c);

        room.items.insert(
            "song1".into(),
            CatalogItem {
                item_id: "song1".into(),
                category: "music".into(),
                content_hash: "h".into(),
                size_bytes: 100,
                is_dir: false,
                revision: 2,
                deleted: true,
                deleted_by: Some("dev_a".into()),
                enc_meta: String::new(),
                holders: vec![],
                delete_acked_by: vec!["dev_a".into()],
                updated_at_ms: 0,
            },
        );

        // dev_b hasn't ACKed yet -> keep tombstone
        assert!(!purge_acked_tombstones(&mut room));
        assert!(room.items.contains_key("song1"));

        // dev_b ACKs -> dev_c isn't subscribed to music -> tombstone purged immediately!
        room.items
            .get_mut("song1")
            .unwrap()
            .delete_acked_by
            .push("dev_b".into());
        assert!(purge_acked_tombstones(&mut room));
        assert!(!room.items.contains_key("song1"));
    }

    #[test]
    fn resurrects_new_file_with_different_hash_over_stale_tombstone() {
        let mut room = RoomData::default();
        room.items.insert(
            "book1".into(),
            CatalogItem {
                item_id: "book1".into(),
                category: "novel".into(),
                content_hash: "old_hash".into(),
                size_bytes: 1000,
                is_dir: false,
                revision: 2,
                deleted: true,
                deleted_by: Some("dev_old".into()),
                enc_meta: String::new(),
                holders: vec![],
                delete_acked_by: vec!["dev_old".into()],
                updated_at_ms: 100,
            },
        );

        // Stale peer with exact same old_hash at rev 1 must NOT resurrect it
        let changed_same = merge_manifest_mutation(
            &mut room,
            "dev_stale",
            IncomingManifestItem {
                item_id: "book1".into(),
                category: "novel".into(),
                content_hash: "old_hash".into(),
                size_bytes: 1000,
                is_dir: false,
                revision: 1,
                deleted: false,
                enc_meta: String::new(),
            },
        );
        assert!(!changed_same);
        assert!(room.items["book1"].deleted);

        // Brand-new file with new_hash at rev 1 MUST resurrect at rev 3!
        let changed_new = merge_manifest_mutation(
            &mut room,
            "dev_pc",
            IncomingManifestItem {
                item_id: "book1".into(),
                category: "novel".into(),
                content_hash: "new_hash".into(),
                size_bytes: 2000,
                is_dir: false,
                revision: 1,
                deleted: false,
                enc_meta: "new_meta".into(),
            },
        );
        assert!(changed_new);
        let item = &room.items["book1"];
        assert!(!item.deleted);
        assert_eq!(item.revision, 3);
        assert_eq!(item.content_hash, "new_hash");
        assert_eq!(item.holders, vec!["dev_pc".to_string()]);
    }

    #[test]
    fn quick_drop_lifecycle_purges_immediately_on_final_ack_and_cancel() {
        let mut room = RoomData::default();
        room.devices.insert("pc_1".into(), mk_dev("pc_1"));
        room.devices.insert("phone_1".into(), mk_dev("phone_1"));
        room.devices.insert("tablet_1".into(), mk_dev("tablet_1"));

        // 1. Broadcast to all other devices (empty target list -> resolves to phone_1 & tablet_1)
        let rec = create_drop_in_room(
            &mut room,
            CreateDropReq {
                drop_id: "drp_1".into(),
                from_device_id: "pc_1".into(),
                target_device_ids: vec![],
                kind: "image".into(),
                enc_meta: "ciphertext_meta".into(),
                size_bytes: 204800,
            },
        )
        .unwrap();
        assert_eq!(rec.target_device_ids.len(), 2);
        assert!(rec.target_device_ids.contains(&"phone_1".to_string()));
        assert!(rec.target_device_ids.contains(&"tablet_1".to_string()));
        assert!(room.drops.contains_key("drp_1"));

        // 2. First target ACKs -> still retained for second target
        let (changed1, purged1) = ack_drop_in_room(&mut room, "drp_1", "phone_1");
        assert!(changed1);
        assert!(!purged1);
        assert!(room.drops.contains_key("drp_1"));

        // 3. Final target ACKs -> immediately purged from cloud!
        let (changed2, purged2) = ack_drop_in_room(&mut room, "drp_1", "tablet_1");
        assert!(changed2);
        assert!(purged2);
        assert!(!room.drops.contains_key("drp_1"));

        // 4. Sender cancels an undelivered drop -> immediately deleted
        create_drop_in_room(
            &mut room,
            CreateDropReq {
                drop_id: "drp_2".into(),
                from_device_id: "pc_1".into(),
                target_device_ids: vec!["tablet_1".into()],
                kind: "file".into(),
                enc_meta: "ciphertext_meta_2".into(),
                size_bytes: 4096,
            },
        )
        .unwrap();
        assert!(cancel_drop_in_room(&mut room, "drp_2", "pc_1"));
        assert!(!room.drops.contains_key("drp_2"));

        // 5. Removing the sole remaining offline target device purges waiting drop automatically
        create_drop_in_room(
            &mut room,
            CreateDropReq {
                drop_id: "drp_3".into(),
                from_device_id: "pc_1".into(),
                target_device_ids: vec!["tablet_1".into()],
                kind: "text".into(),
                enc_meta: "ciphertext_text".into(),
                size_bytes: 42,
            },
        )
        .unwrap();
        assert!(remove_device_from_room(&mut room, "tablet_1"));
        assert!(!room.drops.contains_key("drp_3"));
    }

    #[test]
    fn ignores_orphan_zombie_tombstones_and_bumps_reimport_over_purged_rev() {
        let mut room = RoomData::default();
        room.devices.insert("dev_a".into(), mk_dev("dev_a"));
        room.devices.insert("dev_b".into(), mk_dev("dev_b"));
        room.items.insert(
            "song_doudou".into(),
            CatalogItem {
                item_id: "song_doudou".into(),
                category: "music".into(),
                content_hash: "same_hash".into(),
                size_bytes: 36_000_000,
                is_dir: false,
                revision: 6,
                deleted: true,
                deleted_by: Some("dev_a".into()),
                enc_meta: "m".into(),
                holders: vec![],
                delete_acked_by: vec!["dev_a".into(), "dev_b".into()],
                updated_at_ms: 100,
            },
        );

        // 1. Purge remembers rev=6 in purged_revs
        assert!(purge_acked_tombstones(&mut room));
        assert!(!room.items.contains_key("song_doudou"));
        assert_eq!(room.purged_revs.get("song_doudou").copied(), Some(6));

        // 2. Old v42 peer pushing zombie tombstone for purged item is rejected!
        let zombie_changed = merge_manifest_mutation(
            &mut room,
            "dev_b",
            IncomingManifestItem {
                item_id: "song_doudou".into(),
                category: "music".into(),
                content_hash: "same_hash".into(),
                size_bytes: 36_000_000,
                is_dir: false,
                revision: 6,
                deleted: true,
                enc_meta: "m".into(),
            },
        );
        assert!(!zombie_changed);
        assert!(!room.items.contains_key("song_doudou"));

        // 3. Re-importing the exact same file at local rev=1 gets floored to rev=7 (> purged 6)!
        let reimport_changed = merge_manifest_mutation(
            &mut room,
            "dev_a",
            IncomingManifestItem {
                item_id: "song_doudou".into(),
                category: "music".into(),
                content_hash: "same_hash".into(),
                size_bytes: 36_000_000,
                is_dir: false,
                revision: 1,
                deleted: false,
                enc_meta: "m".into(),
            },
        );
        assert!(reimport_changed);
        assert_eq!(room.items["song_doudou"].revision, 7);
        assert!(!room.items["song_doudou"].deleted);

        // 4. Stale v42 peer spraying rev=6 tombstone CANNOT delete the re-imported rev=7 song!
        let stale_del = merge_manifest_mutation(
            &mut room,
            "dev_b",
            IncomingManifestItem {
                item_id: "song_doudou".into(),
                category: "music".into(),
                content_hash: "same_hash".into(),
                size_bytes: 36_000_000,
                is_dir: false,
                revision: 6,
                deleted: true,
                enc_meta: "m".into(),
            },
        );
        assert!(!stale_del);
        assert!(!room.items["song_doudou"].deleted);
    }
}

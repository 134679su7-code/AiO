use crate::core::sync::{crypto, manager};
use anyhow::Result;
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SyncStartConfig {
    pub device_id: String,
    pub device_name: String,
    /// "pc" | "phone" | "tablet"
    pub device_type: String,
    pub iroh_secret_key_hex: String,
    pub server_url: String,
    pub relay_url: String,
    pub family_key: String,
    pub library_root: String,
    pub config_dir: String,
    pub subscribed_categories: Vec<String>,
    pub sync_delete_enabled: bool,
    pub use_local_trash: bool,
    pub last_applied_state_revision: u64,
    /// 0 = unlimited; > 0 skips auto-pulling items larger than this (e.g. mobile data)
    pub max_auto_pull_bytes: u64,
    /// Set true only on explicit manual connect / pairing so a previously revoked device can rejoin.
    pub force_rejoin: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SyncDeviceInfo {
    pub device_id: String,
    pub name: String,
    /// "pc" | "phone" | "tablet"
    pub device_type: String,
    pub online: bool,
    pub last_seen_ms: i64,
    pub registered_at_ms: i64,
    pub subscribed_categories: Vec<String>,
    pub is_self: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PendingOfflineItem {
    pub item_id: String,
    pub category: String,
    pub title: String,
    pub rel_path: String,
    pub size_bytes: u64,
    pub holder_names: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SyncTransferItem {
    pub item_id: String,
    pub category: String,
    pub title: String,
    pub rel_path: String,
    /// "download" | "upload"
    pub direction: String,
    /// "downloading" | "uploading" | "queued" | "completed" | "offline" | "wifi_wait" | "failed"
    pub state: String,
    pub transferred_bytes: u64,
    pub total_bytes: u64,
    pub speed_bps: u64,
    pub source_device: String,
    /// "direct" (P2P UDP) | "relay" (VPS relay) | ""
    pub route_kind: String,
    pub error: Option<String>,
    pub updated_at_ms: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DropTransferItem {
    pub drop_id: String,
    /// "outgoing" | "incoming"
    pub direction: String,
    /// "text" | "image" | "file"
    pub kind: String,
    /// Display filename (for file/image) or short preview title (for text)
    pub title: String,
    /// Full UTF-8 text payload when `kind == "text"`
    pub text_content: Option<String>,
    /// Absolute local path (`Library/Inbox/<name>` for received files, source path for outgoing)
    pub local_path: Option<String>,
    pub from_device_id: String,
    pub from_device_name: String,
    pub target_device_ids: Vec<String>,
    pub target_device_names: Vec<String>,
    pub acked_device_ids: Vec<String>,
    /// "waiting" | "transferring" | "completed" | "failed"
    pub state: String,
    pub transferred_bytes: u64,
    pub total_bytes: u64,
    pub speed_bps: u64,
    /// "direct" (P2P UDP) | "relay" (VPS relay) | ""
    pub route_kind: String,
    pub error: Option<String>,
    pub created_at_ms: i64,
    pub updated_at_ms: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SyncStatusSnapshot {
    pub running: bool,
    pub phase: String,
    pub ws_connected: bool,
    pub node_id: String,
    pub iroh_secret_key_hex: String,
    pub active_transfer: Option<String>,
    pub last_error: Option<String>,
    pub warning: Option<String>,
    pub last_sync_ms: i64,
    pub devices: Vec<SyncDeviceInfo>,
    pub pending_offline_items: Vec<PendingOfflineItem>,
    pub transfer_tasks: Vec<SyncTransferItem>,
    pub drop_items: Vec<DropTransferItem>,
    pub latest_incoming_drop_seq: u64,
    pub library_changed_seq: u64,
    pub remote_state_revision: u64,
    pub remote_state_json: Option<String>,
    pub active_download_count: u32,
    pub active_upload_count: u32,
    pub download_done_bytes: u64,
    pub download_total_bytes: u64,
    /// "direct" | "relay" | ""
    pub download_route_kind: String,
    pub upload_done_bytes: u64,
    pub upload_total_bytes: u64,
    /// "direct" | "relay" | ""
    pub upload_route_kind: String,
    /// Incremented ONLY when a silent vault package is imported directly into an UNLOCKED vault.
    pub vault_incoming_seq: u64,
    /// Separate silent vault transfer progress tracks (drives amber-gold SyncRingButton animation
    /// independently from normal library sync & Quick Drop for full simultaneous transfer support).
    pub vault_active_download_count: u32,
    pub vault_active_upload_count: u32,
    pub vault_download_done_bytes: u64,
    pub vault_download_total_bytes: u64,
    pub vault_upload_done_bytes: u64,
    pub vault_upload_total_bytes: u64,
}

impl Default for SyncStatusSnapshot {
    fn default() -> Self {
        Self {
            running: false,
            phase: "disconnected".to_string(),
            ws_connected: false,
            node_id: String::new(),
            iroh_secret_key_hex: String::new(),
            active_transfer: None,
            last_error: None,
            warning: None,
            last_sync_ms: 0,
            devices: Vec::new(),
            pending_offline_items: Vec::new(),
            transfer_tasks: Vec::new(),
            drop_items: Vec::new(),
            latest_incoming_drop_seq: 0,
            library_changed_seq: 0,
            remote_state_revision: 0,
            remote_state_json: None,
            active_download_count: 0,
            active_upload_count: 0,
            download_done_bytes: 0,
            download_total_bytes: 0,
            download_route_kind: String::new(),
            upload_done_bytes: 0,
            upload_total_bytes: 0,
            upload_route_kind: String::new(),
            vault_incoming_seq: 0,
            vault_active_download_count: 0,
            vault_active_upload_count: 0,
            vault_download_done_bytes: 0,
            vault_download_total_bytes: 0,
            vault_upload_done_bytes: 0,
            vault_upload_total_bytes: 0,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PairingBundle {
    pub server_url: String,
    pub relay_url: String,
    pub family_key: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ServerHealthInfo {
    pub coordinator_ok: bool,
    pub relay_ok: bool,
    pub latency_ms: u64,
    pub message: String,
}

#[flutter_rust_bridge::frb(sync)]
pub fn sync_generate_family_key() -> String {
    crypto::generate_family_key()
}

#[flutter_rust_bridge::frb(sync)]
pub fn sync_build_pairing_uri(
    server_url: String,
    relay_url: String,
    family_key: String,
) -> String {
    crypto::build_pairing_uri(&server_url, &relay_url, &family_key)
}

#[flutter_rust_bridge::frb(sync)]
pub fn sync_parse_pairing_uri(uri: String) -> Result<PairingBundle> {
    let (server_url, relay_url, family_key) = crypto::parse_pairing_uri(&uri)?;
    Ok(PairingBundle {
        server_url,
        relay_url,
        family_key,
    })
}

#[flutter_rust_bridge::frb(sync)]
pub fn sync_derive_auth_token(family_key: String) -> Result<String> {
    crypto::derive_auth_token(&family_key)
}

pub fn compute_file_sha256(abs_path: String) -> Result<String> {
    use sha2::{Digest, Sha256};
    use std::io::Read;
    let mut file = std::fs::File::open(&abs_path)?;
    let mut hasher = Sha256::new();
    let mut buf = vec![0u8; 64 * 1024];
    loop {
        let n = file.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(hasher
        .finalize()
        .iter()
        .map(|b| format!("{:02x}", b))
        .collect())
}

pub fn sync_test_server(server_url: String, relay_url: String) -> Result<ServerHealthInfo> {
    manager::test_server(&server_url, &relay_url)
}

pub fn sync_start(config: SyncStartConfig) -> Result<SyncStatusSnapshot> {
    manager::start_sync(config)
}

pub fn sync_stop() -> Result<bool> {
    manager::stop_sync()
}

#[flutter_rust_bridge::frb(sync)]
pub fn sync_trigger_now() -> bool {
    manager::trigger_sync_now()
}

#[flutter_rust_bridge::frb(sync)]
pub fn sync_get_status() -> SyncStatusSnapshot {
    manager::get_status()
}

pub fn sync_push_global_state(json_payload: String, known_revision: u64) -> Result<u64> {
    manager::push_global_state(json_payload, known_revision)
}

pub fn sync_emit_delete(rel_paths: Vec<String>) -> Result<u32> {
    manager::emit_delete(rel_paths)
}

pub fn sync_remove_device(device_id: String) -> Result<bool> {
    manager::remove_device(device_id)
}

#[flutter_rust_bridge::frb(sync)]
pub fn sync_clear_completed() -> bool {
    manager::clear_completed_transfers()
}

/// Immediately wakes up the WebSocket reconnect loop (e.g. Android Wi-Fi <-> 5G switch)
/// without waiting for heartbeat timeout or exponential backoff.
#[flutter_rust_bridge::frb(sync)]
pub fn sync_network_changed() -> bool {
    manager::notify_network_changed()
}

/// Updates the local device's displayed name on the coordinator in-place without restarting iroh.
pub fn sync_update_device_name(name: String) -> Result<bool> {
    manager::update_device_name(name)
}

/// Sends encrypted text/link via Quick Drop (inline <= 64KB, auto-file if larger).
pub fn sync_drop_send_text(
    target_device_ids: Vec<String>,
    text: String,
) -> Result<DropTransferItem> {
    manager::drop_send_text(target_device_ids, text)
}

/// Stages one or more local files/images into `.aio-transfer/outbox/` and registers E2EE Quick Drops.
pub fn sync_drop_send_files(
    target_device_ids: Vec<String>,
    abs_paths: Vec<String>,
) -> Result<Vec<DropTransferItem>> {
    manager::drop_send_files(target_device_ids, abs_paths)
}

/// Silently packages an unlocked Vault item with a per-transfer encryption key and dispatches it
/// directly to explicitly chosen paired device(s) without touching drop history or public library.
pub fn sync_vault_drop_send(
    category: String,
    item_id: String,
    target_device_ids: Vec<String>,
) -> Result<bool> {
    manager::vault_drop_send(category, item_id, target_device_ids)
}

/// Cancels a pending Quick Drop on the coordinator and immediately cleans its local outbox blob.
pub fn sync_drop_cancel(drop_id: String) -> Result<bool> {
    manager::drop_cancel(drop_id)
}

/// Clears one completed/failed drop history card (when `drop_id` is Some) or all completed cards.
/// Never deletes user files already saved in `Library/Inbox/`.
#[flutter_rust_bridge::frb(sync)]
pub fn sync_drop_clear_history(config_dir: String, drop_id: Option<String>) -> bool {
    manager::drop_clear_history(&config_dir, drop_id)
}

/// Loads persisted Quick Drop history cards (works even before connecting cloud sync).
#[flutter_rust_bridge::frb(sync)]
pub fn sync_load_drop_history(config_dir: String) -> Vec<DropTransferItem> {
    manager::load_drop_history_snapshot(&config_dir)
}

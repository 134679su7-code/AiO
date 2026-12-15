use crate::api::sync::DropTransferItem;
use crate::core::util;
use anyhow::{anyhow, Result};
use rand::RngCore;
use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use std::fs::{self, File};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};

pub const DROP_OUTBOX_REL_PREFIX: &str = ".aio-transfer/outbox/";
pub const MAX_INLINE_TEXT_BYTES: usize = 64 * 1024;
pub const MAX_HISTORY_ITEMS: usize = 200;

/// E2EE payload encrypted with `family_key` inside `DropRecord.enc_meta`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DecryptedDropMeta {
    pub filename: String,
    /// "text" | "image" | "file" | "vault_pkg"
    pub kind: String,
    pub size_bytes: u64,
    pub content_hash: String,
    #[serde(default)]
    pub text_body: Option<String>,
    /// Relative path inside sender's `library_root` (e.g. `.aio-transfer/outbox/<drop_id>.blob`).
    #[serde(default)]
    pub outbox_rel_path: String,
    /// Per-transfer 32-byte key (base64url) for `kind == "vault_pkg"` silent Vault transfers.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub vault_pkg_key_b64: Option<String>,
}

#[derive(Debug, Default, Serialize, Deserialize)]
struct DropHistoryFile {
    items: Vec<DropTransferItem>,
}

pub const VAULT_DROP_ID_PREFIX: &str = "vdrp_";

pub fn generate_drop_id() -> String {
    let mut rnd = [0u8; 4];
    rand::thread_rng().fill_bytes(&mut rnd);
    let hex: String = rnd.iter().map(|b| format!("{:02x}", b)).collect();
    format!("drp_{}_{}", util::now_ms(), hex)
}

pub fn generate_vault_drop_id() -> String {
    let mut rnd = [0u8; 4];
    rand::thread_rng().fill_bytes(&mut rnd);
    let hex: String = rnd.iter().map(|b| format!("{:02x}", b)).collect();
    format!("{}{}_{}", VAULT_DROP_ID_PREFIX, util::now_ms(), hex)
}

pub fn is_vault_drop_id(drop_id: &str) -> bool {
    drop_id.starts_with(VAULT_DROP_ID_PREFIX)
}

pub fn outbox_rel_path(drop_id: &str) -> String {
    format!("{}{}.blob", DROP_OUTBOX_REL_PREFIX, drop_id)
}

pub fn outbox_abs_path(library_root: &Path, drop_id: &str) -> PathBuf {
    library_root
        .join(".aio-transfer")
        .join("outbox")
        .join(format!("{}.blob", drop_id))
}

pub fn extract_drop_id_from_outbox_rel(rel_path: &str) -> Option<String> {
    let norm = rel_path.replace('\\', "/");
    let rest = norm.strip_prefix(DROP_OUTBOX_REL_PREFIX)?;
    let id = rest.strip_suffix(".blob")?;
    if id.is_empty() || id.contains('/') {
        None
    } else {
        Some(id.to_string())
    }
}

pub fn remove_outbox_blob(library_root: &Path, drop_id: &str) {
    let p = outbox_abs_path(library_root, drop_id);
    if p.is_file() {
        let _ = fs::remove_file(&p);
    }
}

/// Removes orphan `.blob` files in `.aio-transfer/outbox/` that no longer belong to
/// any active/waiting outgoing drop in local history.
pub fn cleanup_orphan_outbox_blobs(library_root: &Path, history: &[DropTransferItem]) {
    cleanup_orphan_outbox_blobs_with_grace(library_root, history, std::time::Duration::ZERO);
}

/// Same as `cleanup_orphan_outbox_blobs`, but skips freshly created blobs younger than `grace`
/// to avoid colliding with a concurrent send staging during a sync engine restart.
pub fn cleanup_orphan_outbox_blobs_with_grace(
    library_root: &Path,
    history: &[DropTransferItem],
    grace: std::time::Duration,
) {
    let outbox_dir = library_root.join(".aio-transfer").join("outbox");
    let Ok(entries) = fs::read_dir(&outbox_dir) else {
        return;
    };
    let active_ids: HashSet<&str> = history
        .iter()
        .filter(|item| {
            item.direction == "outgoing"
                && (item.state == "waiting" || item.state == "transferring")
        })
        .map(|item| item.drop_id.as_str())
        .collect();

    for entry in entries.flatten() {
        let p = entry.path();
        if !p.is_file() {
            continue;
        }
        let name = entry.file_name().to_string_lossy().to_string();
        // Silent vault transfer blobs (`vdrp_*.blob`) intentionally never enter `drop_history.json`;
        // they are reconciled & cleaned directly against `/api/v1/drop/list` in `perform_drop_cycle`.
        if name.starts_with(VAULT_DROP_ID_PREFIX) {
            continue;
        }
        let keep = name
            .strip_suffix(".blob")
            .map(|id| active_ids.contains(id))
            .unwrap_or(false);
        if !keep {
            let recently_created = !grace.is_zero()
                && entry
                    .metadata()
                    .ok()
                    .and_then(|m| m.modified().ok())
                    .and_then(|t| t.elapsed().ok())
                    .map(|age| age < grace)
                    .unwrap_or(false);
            if !recently_created {
                let _ = fs::remove_file(&p);
            }
        }
    }
}

/// Copies a local source file into `Library/.aio-transfer/outbox/<drop_id>.blob`
/// while computing its BLAKE3 hash and byte size in one streaming pass.
pub fn stage_file_to_outbox(
    library_root: &Path,
    drop_id: &str,
    src_path: &Path,
) -> Result<(u64, String, PathBuf)> {
    if !src_path.is_file() {
        return Err(anyhow!("源文件不存在或不是普通文件"));
    }
    let dest = outbox_abs_path(library_root, drop_id);
    if let Some(parent) = dest.parent() {
        fs::create_dir_all(parent)?;
    }
    let tmp = dest.with_extension("blob.tmp");
    let mut reader = File::open(src_path)?;
    let mut writer = File::create(&tmp)?;
    let mut hasher = blake3::Hasher::new();
    let mut buf = vec![0u8; 64 * 1024];
    let mut total: u64 = 0;

    let copy_res: Result<()> = (|| {
        loop {
            let n = reader.read(&mut buf)?;
            if n == 0 {
                break;
            }
            writer.write_all(&buf[..n])?;
            hasher.update(&buf[..n]);
            total += n as u64;
        }
        writer.flush()?;
        Ok(())
    })();

    drop(writer);
    if let Err(e) = copy_res {
        let _ = fs::remove_file(&tmp);
        return Err(e);
    }
    if dest.exists() {
        let _ = fs::remove_file(&dest);
    }
    fs::rename(&tmp, &dest)?;
    let hash = hasher.finalize().to_hex().to_string();
    Ok((total, hash, dest))
}

/// Stages raw UTF-8 bytes (e.g. > 64KB text paste) directly into outbox as a `.txt` blob.
pub fn stage_bytes_to_outbox(
    library_root: &Path,
    drop_id: &str,
    bytes: &[u8],
) -> Result<(u64, String, PathBuf)> {
    let dest = outbox_abs_path(library_root, drop_id);
    if let Some(parent) = dest.parent() {
        fs::create_dir_all(parent)?;
    }
    let tmp = dest.with_extension("blob.tmp");
    fs::write(&tmp, bytes)?;
    if dest.exists() {
        let _ = fs::remove_file(&dest);
    }
    fs::rename(&tmp, &dest)?;
    let hash = blake3::hash(bytes).to_hex().to_string();
    Ok((bytes.len() as u64, hash, dest))
}

pub fn sanitize_drop_filename(raw: &str) -> String {
    let base = raw
        .replace('\\', "/")
        .rsplit('/')
        .next()
        .unwrap_or("")
        .trim()
        .to_string();
    let mut clean: String = base
        .chars()
        .map(|c| {
            if c.is_control()
                || matches!(c, '<' | '>' | ':' | '"' | '/' | '\\' | '|' | '?' | '*')
            {
                '_'
            } else {
                c
            }
        })
        .collect();
    clean = clean.trim_matches(|c| c == '.' || c == ' ').to_string();
    if clean.is_empty() || clean == "." || clean == ".." {
        return format!("received_{}", util::now_ms());
    }
    // Preserve extension while keeping basename within safe filesystem limits
    if clean.chars().count() > 140 {
        let p = Path::new(&clean);
        let ext = p
            .extension()
            .and_then(|e| e.to_str())
            .filter(|e| e.len() <= 12)
            .map(|e| format!(".{}", e))
            .unwrap_or_default();
        let stem: String = p
            .file_stem()
            .map(|s| s.to_string_lossy().to_string())
            .unwrap_or_else(|| clean.clone())
            .chars()
            .take(120)
            .collect();
        return format!("{}{}", stem, ext);
    }
    clean
}

/// Allocates a collision-safe absolute path inside `Library/Inbox/`.
pub fn allocate_unique_inbox_path(library_root: &Path, filename: &str) -> Result<PathBuf> {
    let inbox_dir = library_root.join("Inbox");
    fs::create_dir_all(&inbox_dir)?;
    let safe = sanitize_drop_filename(filename);
    let candidate = inbox_dir.join(&safe);
    if !candidate.exists() {
        return Ok(candidate);
    }

    let p = Path::new(&safe);
    let stem = p
        .file_stem()
        .map(|s| s.to_string_lossy().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "file".to_string());
    let ext = p
        .extension()
        .and_then(|e| e.to_str())
        .map(|e| format!(".{}", e))
        .unwrap_or_default();

    for i in 1..=9999 {
        let next = inbox_dir.join(format!("{} ({}){}", stem, i, ext));
        if !next.exists() {
            return Ok(next);
        }
    }
    Ok(inbox_dir.join(format!("{}_{}{}", stem, util::now_ms(), ext)))
}

pub fn make_text_preview_title(text: &str) -> String {
    let first_line = text
        .lines()
        .map(|l| l.trim())
        .find(|l| !l.is_empty())
        .unwrap_or("文本片段");
    let mut chars = first_line.chars();
    let preview: String = chars.by_ref().take(48).collect();
    if chars.next().is_some() {
        format!("{}…", preview)
    } else {
        preview
    }
}

pub fn history_file_path(config_dir: &str) -> PathBuf {
    Path::new(config_dir).join("drop_history.json")
}

pub fn drop_thumbs_dir(config_dir: &str) -> PathBuf {
    Path::new(config_dir).join("drop_thumbs")
}

fn sanitize_thumb_stem(drop_id: &str) -> String {
    drop_id
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '_' || c == '-' {
                c
            } else {
                '_'
            }
        })
        .collect()
}

/// Removes any cached preview thumbnail for a single `drop_id` inside `config/drop_thumbs/`.
/// Never touches original user files in `Library/Inbox/`.
pub fn remove_drop_thumb(config_dir: &str, drop_id: &str) {
    if config_dir.trim().is_empty() || drop_id.trim().is_empty() {
        return;
    }
    let dir = drop_thumbs_dir(config_dir);
    let stem = sanitize_thumb_stem(drop_id);
    for ext in ["png", "jpg", "jpeg", "webp"] {
        let p = dir.join(format!("{}.{}", stem, ext));
        if p.is_file() {
            let _ = fs::remove_file(&p);
        }
    }
}

/// Removes orphan preview thumbnails in `config/drop_thumbs/` whose `drop_id` is no longer in history.
pub fn cleanup_orphan_drop_thumbs(config_dir: &str, history: &[DropTransferItem]) {
    if config_dir.trim().is_empty() {
        return;
    }
    let dir = drop_thumbs_dir(config_dir);
    let Ok(entries) = fs::read_dir(&dir) else {
        return;
    };
    let keep_stems: HashSet<String> = history
        .iter()
        .map(|item| sanitize_thumb_stem(&item.drop_id))
        .collect();
    for entry in entries.flatten() {
        let p = entry.path();
        if !p.is_file() {
            continue;
        }
        let stem = p
            .file_stem()
            .map(|s| s.to_string_lossy().to_string())
            .unwrap_or_default();
        if !keep_stems.contains(&stem) {
            let _ = fs::remove_file(&p);
        }
    }
}

/// Strictly loads `drop_history.json`, distinguishing "file does not exist yet" (`Ok(None)`)
/// from transient Windows sharing/AV lock errors (`Err(...)`) so callers never wipe in-memory
/// history on a transient read hiccup.
pub fn load_drop_history_strict(config_dir: &str) -> Result<Option<Vec<DropTransferItem>>> {
    if config_dir.trim().is_empty() {
        return Ok(None);
    }
    let p = history_file_path(config_dir);
    if !p.exists() {
        return Ok(None);
    }
    let mut last_err: Option<anyhow::Error> = None;
    for attempt in 0..3 {
        match fs::read_to_string(&p) {
            Ok(raw) => {
                let parsed: DropHistoryFile = serde_json::from_str(&raw)
                    .map_err(|e| anyhow!("解析互传历史失败: {}", e))?;
                let mut items = parsed.items;
                sort_and_trim_history(&mut items);
                return Ok(Some(items));
            }
            Err(e) => {
                last_err = Some(e.into());
                if attempt < 2 {
                    std::thread::sleep(std::time::Duration::from_millis(15));
                }
            }
        }
    }
    Err(last_err.unwrap_or_else(|| anyhow!("读取互传历史失败")))
}

/// Merges two history lists by `drop_id`, always preferring terminal (`completed`/`failed`)
/// or newer `updated_at_ms` entries so records are never lost across session restarts.
pub fn merge_drop_histories(
    primary: &[DropTransferItem],
    secondary: &[DropTransferItem],
) -> Vec<DropTransferItem> {
    let mut by_id: std::collections::HashMap<String, DropTransferItem> =
        std::collections::HashMap::with_capacity(primary.len() + secondary.len());
    let state_priority = |s: &str| -> u8 {
        match s {
            "completed" => 3,
            "failed" => 2,
            "transferring" => 1,
            _ => 0,
        }
    };
    for item in secondary.iter().chain(primary.iter()) {
        by_id
            .entry(item.drop_id.clone())
            .and_modify(|cur| {
                let replace = state_priority(&item.state) > state_priority(&cur.state)
                    || (state_priority(&item.state) == state_priority(&cur.state)
                        && item.updated_at_ms >= cur.updated_at_ms);
                if replace {
                    *cur = item.clone();
                }
            })
            .or_insert_with(|| item.clone());
    }
    let mut merged: Vec<DropTransferItem> = by_id.into_values().collect();
    sort_and_trim_history(&mut merged);
    merged
}

pub fn save_drop_history(config_dir: &str, items: &[DropTransferItem]) -> bool {
    if config_dir.trim().is_empty() {
        return false;
    }
    let p = history_file_path(config_dir);
    if let Some(parent) = p.parent() {
        let _ = fs::create_dir_all(parent);
    }
    let mut trimmed = items.to_vec();
    sort_and_trim_history(&mut trimmed);
    let file = DropHistoryFile {
        items: trimmed.clone(),
    };
    let Ok(json) = serde_json::to_string(&file) else {
        return false;
    };

    let tmp = p.with_file_name(format!(
        "drop_history.{}.{}.tmp",
        std::process::id(),
        util::now_ms()
    ));

    let mut saved = false;
    if fs::write(&tmp, json.as_bytes()).is_ok() {
        for attempt in 0..6 {
            if fs::rename(&tmp, &p).is_ok() {
                saved = true;
                break;
            }
            if attempt < 5 {
                std::thread::sleep(std::time::Duration::from_millis(15));
            }
        }
        if !saved {
            // Fallback for Windows antivirus / indexer sharing locks on rename target
            if fs::write(&p, json.as_bytes()).is_ok() {
                saved = true;
            }
            let _ = fs::remove_file(&tmp);
        }
    } else {
        let _ = fs::remove_file(&tmp);
        if fs::write(&p, json.as_bytes()).is_ok() {
            saved = true;
        }
    }

    if saved {
        cleanup_orphan_drop_thumbs(config_dir, &trimmed);
    }
    saved
}

pub fn sort_and_trim_history(items: &mut Vec<DropTransferItem>) {
    items.sort_by(|a, b| {
        let rank = |s: &str| match s {
            "transferring" => 0,
            "waiting" => 1,
            "failed" => 2,
            _ => 3,
        };
        rank(&a.state)
            .cmp(&rank(&b.state))
            .then_with(|| b.created_at_ms.cmp(&a.created_at_ms))
            .then_with(|| b.updated_at_ms.cmp(&a.updated_at_ms))
    });
    if items.len() > MAX_HISTORY_ITEMS {
        items.truncate(MAX_HISTORY_ITEMS);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::api::media::scan_library;

    #[test]
    fn sanitize_and_allocate_unique_inbox_paths() {
        let tmp = std::env::temp_dir().join(format!("aio_drop_test_{}", util::now_ms()));
        fs::create_dir_all(&tmp).unwrap();

        assert_eq!(sanitize_drop_filename("..\\..\\evil:name?.png"), "evil_name_.png");
        assert_eq!(sanitize_drop_filename("旅行照片.jpg"), "旅行照片.jpg");

        let p1 = allocate_unique_inbox_path(&tmp, "photo.jpg").unwrap();
        assert_eq!(p1.file_name().unwrap().to_string_lossy(), "photo.jpg");
        fs::write(&p1, b"1").unwrap();

        let p2 = allocate_unique_inbox_path(&tmp, "photo.jpg").unwrap();
        assert_eq!(p2.file_name().unwrap().to_string_lossy(), "photo (1).jpg");
        fs::write(&p2, b"2").unwrap();

        let p3 = allocate_unique_inbox_path(&tmp, "photo.jpg").unwrap();
        assert_eq!(p3.file_name().unwrap().to_string_lossy(), "photo (2).jpg");

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn outbox_staging_and_orphan_cleanup_work() {
        let tmp = std::env::temp_dir().join(format!("aio_drop_outbox_{}", util::now_ms()));
        fs::create_dir_all(&tmp).unwrap();
        let src = tmp.join("source.bin");
        fs::write(&src, b"hello quick drop").unwrap();

        let (sz, hash, staged) = stage_file_to_outbox(&tmp, "drp_keep", &src).unwrap();
        assert_eq!(sz, 16);
        assert_eq!(hash, blake3::hash(b"hello quick drop").to_hex().to_string());
        assert!(staged.is_file());
        assert_eq!(
            extract_drop_id_from_outbox_rel(&outbox_rel_path("drp_keep")).as_deref(),
            Some("drp_keep")
        );

        let (_, _, orphan) = stage_file_to_outbox(&tmp, "drp_orphan", &src).unwrap();
        assert!(orphan.is_file());

        let keep_item = DropTransferItem {
            drop_id: "drp_keep".into(),
            direction: "outgoing".into(),
            kind: "file".into(),
            title: "source.bin".into(),
            text_content: None,
            local_path: None,
            from_device_id: "pc_1".into(),
            from_device_name: "电脑 1".into(),
            target_device_ids: vec!["phone_1".into()],
            target_device_names: vec!["手机 1".into()],
            acked_device_ids: vec![],
            state: "waiting".into(),
            transferred_bytes: 0,
            total_bytes: sz,
            speed_bps: 0,
            route_kind: String::new(),
            error: None,
            created_at_ms: 100,
            updated_at_ms: 100,
        };
        cleanup_orphan_outbox_blobs(&tmp, &[keep_item]);
        assert!(staged.is_file(), "Active outgoing blob must be kept");
        assert!(!orphan.exists(), "Orphan blob must be removed");

        remove_outbox_blob(&tmp, "drp_keep");
        assert!(!staged.exists());
        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn inbox_and_transfer_dirs_are_excluded_from_library_scan() {
        let tmp = std::env::temp_dir().join(format!("aio_inbox_iso_{}", util::now_ms()));
        let inbox = tmp.join("Inbox");
        let outbox = tmp.join(".aio-transfer").join("outbox");
        fs::create_dir_all(&inbox).unwrap();
        fs::create_dir_all(&outbox).unwrap();

        // Put media-like files inside Inbox/ and .aio-transfer/outbox/ even WITHOUT Music/Novels/Comics folders
        fs::write(inbox.join("secret_note.txt"), "not a library book").unwrap();
        fs::write(inbox.join("shared_photo.png"), b"\x89PNG\r\n\x1a\n").unwrap();
        fs::write(outbox.join("drp_1.blob"), b"staged").unwrap();

        let res = scan_library(tmp.to_string_lossy().to_string()).unwrap();
        assert!(res.novels.is_empty(), "Inbox txt must NEVER pollute Novels shelf");
        assert!(res.comics.is_empty(), "Inbox images must NEVER pollute Comics shelf");
        assert!(res.tracks.is_empty(), "Inbox files must NEVER pollute Music shelf");

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn history_save_load_merge_and_thumb_cleanup_are_lossless() {
        let tmp = std::env::temp_dir().join(format!("aio_drop_hist_{}", util::now_ms()));
        fs::create_dir_all(&tmp).unwrap();
        let cfg = tmp.to_string_lossy().to_string();

        let mk = |id: &str, state: &str, updated: i64| DropTransferItem {
            drop_id: id.into(),
            direction: "incoming".into(),
            kind: "image".into(),
            title: format!("{}.jpg", id),
            text_content: None,
            local_path: Some(format!("D:\\Inbox\\{}.jpg", id)),
            from_device_id: "tab_1".into(),
            from_device_name: "平板 1".into(),
            target_device_ids: vec!["pc_1".into()],
            target_device_names: vec!["电脑 1".into()],
            acked_device_ids: vec!["pc_1".into()],
            state: state.into(),
            transferred_bytes: 1024,
            total_bytes: 1024,
            speed_bps: 0,
            route_kind: "direct".into(),
            error: None,
            created_at_ms: 1000,
            updated_at_ms: updated,
        };

        let a = mk("drp_a", "completed", 2000);
        let b_waiting = mk("drp_b", "waiting", 2100);
        let b_done = mk("drp_b", "completed", 2200);

        // Create thumbs for drp_a and an orphan drp_old
        let thumbs = drop_thumbs_dir(&cfg);
        fs::create_dir_all(&thumbs).unwrap();
        fs::write(thumbs.join("drp_a.png"), b"thumb_a").unwrap();
        fs::write(thumbs.join("drp_old.png"), b"thumb_old").unwrap();

        assert!(save_drop_history(&cfg, &[a.clone(), b_waiting.clone()]));
        assert!(thumbs.join("drp_a.png").is_file(), "Active thumb must remain");
        assert!(!thumbs.join("drp_old.png").exists(), "Orphan thumb must be cleaned");

        let loaded = load_drop_history_strict(&cfg).unwrap().unwrap();
        assert_eq!(loaded.len(), 2);

        // Merge must never lose drp_a and must prefer completed drp_b over waiting drp_b
        let merged = merge_drop_histories(&[b_done.clone()], &loaded);
        assert_eq!(merged.len(), 2);
        let got_a = merged.iter().find(|x| x.drop_id == "drp_a").unwrap();
        let got_b = merged.iter().find(|x| x.drop_id == "drp_b").unwrap();
        assert_eq!(got_a.state, "completed");
        assert_eq!(got_b.state, "completed");
        assert_eq!(got_b.updated_at_ms, 2200);

        // Repeated overwrite save on Windows must succeed cleanly without leaving .tmp files
        assert!(save_drop_history(&cfg, &merged));
        let has_tmp = fs::read_dir(&tmp)
            .unwrap()
            .flatten()
            .any(|e| e.file_name().to_string_lossy().ends_with(".tmp"));
        assert!(!has_tmp, "No stale .tmp files should remain");

        remove_drop_thumb(&cfg, "drp_a");
        assert!(!thumbs.join("drp_a.png").exists());

        let _ = fs::remove_dir_all(&tmp);
    }
}

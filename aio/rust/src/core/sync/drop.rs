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
    /// "text" | "image" | "file"
    pub kind: String,
    pub size_bytes: u64,
    pub content_hash: String,
    #[serde(default)]
    pub text_body: Option<String>,
    /// Relative path inside sender's `library_root` (e.g. `.aio-transfer/outbox/<drop_id>.blob`).
    #[serde(default)]
    pub outbox_rel_path: String,
}

#[derive(Debug, Default, Serialize, Deserialize)]
struct DropHistoryFile {
    items: Vec<DropTransferItem>,
}

pub fn generate_drop_id() -> String {
    let mut rnd = [0u8; 4];
    rand::thread_rng().fill_bytes(&mut rnd);
    let hex: String = rnd.iter().map(|b| format!("{:02x}", b)).collect();
    format!("drp_{}_{}", util::now_ms(), hex)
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
        let keep = name
            .strip_suffix(".blob")
            .map(|id| active_ids.contains(id))
            .unwrap_or(false);
        if !keep {
            let _ = fs::remove_file(&p);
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

pub fn load_drop_history(config_dir: &str) -> Vec<DropTransferItem> {
    if config_dir.trim().is_empty() {
        return Vec::new();
    }
    let p = history_file_path(config_dir);
    if !p.is_file() {
        return Vec::new();
    }
    let mut items = fs::read_to_string(&p)
        .ok()
        .and_then(|s| serde_json::from_str::<DropHistoryFile>(&s).ok())
        .map(|f| f.items)
        .unwrap_or_default();
    sort_and_trim_history(&mut items);
    items
}

pub fn save_drop_history(config_dir: &str, items: &[DropTransferItem]) {
    if config_dir.trim().is_empty() {
        return;
    }
    let p = history_file_path(config_dir);
    if let Some(parent) = p.parent() {
        let _ = fs::create_dir_all(parent);
    }
    let mut trimmed = items.to_vec();
    sort_and_trim_history(&mut trimmed);
    let file = DropHistoryFile { items: trimmed };
    let tmp = p.with_extension("json.tmp");
    if let Ok(json) = serde_json::to_string(&file) {
        if fs::write(&tmp, json).is_ok() {
            let _ = fs::rename(&tmp, &p);
        }
    }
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
}

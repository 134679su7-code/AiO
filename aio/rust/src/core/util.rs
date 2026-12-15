use encoding_rs::{GB18030, UTF_16BE, UTF_16LE};
use std::cmp::Ordering;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

pub fn normalize_rel_path(root: &Path, path: &Path) -> String {
    let rel = path.strip_prefix(root).unwrap_or(path);
    rel.components()
        .map(|c| c.as_os_str().to_string_lossy().to_string())
        .collect::<Vec<_>>()
        .join("/")
}

pub fn make_stable_id(prefix: &str, rel_path: &str) -> String {
    let mut hasher = blake3::Hasher::new();
    hasher.update(prefix.as_bytes());
    hasher.update(b":");
    hasher.update(rel_path.as_bytes());
    let hex = hasher.finalize().to_hex();
    format!("{}_{}", prefix, &hex[..16])
}

pub fn modified_ms(meta: &std::fs::Metadata) -> i64 {
    meta.modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

pub fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

pub fn decode_text_bytes(bytes: &[u8]) -> String {
    if bytes.starts_with(&[0xEF, 0xBB, 0xBF]) {
        return String::from_utf8_lossy(&bytes[3..]).into_owned();
    }
    if bytes.starts_with(&[0xFF, 0xFE]) {
        let (cow, _, _) = UTF_16LE.decode(&bytes[2..]);
        return cow.into_owned();
    }
    if bytes.starts_with(&[0xFE, 0xFF]) {
        let (cow, _, _) = UTF_16BE.decode(&bytes[2..]);
        return cow.into_owned();
    }
    if let Ok(utf8) = std::str::from_utf8(bytes) {
        return utf8.to_string();
    }
    let (cow, _, _) = GB18030.decode(bytes);
    cow.into_owned()
}

pub fn natural_cmp(a: &str, b: &str) -> Ordering {
    let mut ia = a.chars().peekable();
    let mut ib = b.chars().peekable();

    loop {
        match (ia.peek(), ib.peek()) {
            (None, None) => return Ordering::Equal,
            (None, Some(_)) => return Ordering::Less,
            (Some(_), None) => return Ordering::Greater,
            (Some(&ca), Some(&cb)) => {
                if ca.is_ascii_digit() && cb.is_ascii_digit() {
                    let mut sa = String::new();
                    while let Some(&c) = ia.peek() {
                        if c.is_ascii_digit() {
                            sa.push(c);
                            ia.next();
                        } else {
                            break;
                        }
                    }
                    let mut sb = String::new();
                    while let Some(&c) = ib.peek() {
                        if c.is_ascii_digit() {
                            sb.push(c);
                            ib.next();
                        } else {
                            break;
                        }
                    }
                    let na = sa.trim_start_matches('0');
                    let nb = sb.trim_start_matches('0');
                    let ord = na.len().cmp(&nb.len()).then_with(|| na.cmp(nb)).then_with(|| sa.len().cmp(&sb.len()));
                    if ord != Ordering::Equal {
                        return ord;
                    }
                } else {
                    let la = ca.to_lowercase().to_string();
                    let lb = cb.to_lowercase().to_string();
                    ia.next();
                    ib.next();
                    let ord = la.cmp(&lb);
                    if ord != Ordering::Equal {
                        return ord;
                    }
                }
            }
        }
    }
}

pub fn is_image_ext(path: &Path) -> bool {
    matches!(
        path.extension().and_then(|e| e.to_str()).map(|s| s.to_ascii_lowercase()).as_deref(),
        Some("jpg" | "jpeg" | "png" | "webp" | "gif" | "bmp" | "avif")
    )
}

pub fn is_audio_ext(path: &Path) -> bool {
    matches!(
        path.extension().and_then(|e| e.to_str()).map(|s| s.to_ascii_lowercase()).as_deref(),
        Some("mp3" | "flac" | "m4a" | "wav" | "ogg" | "opus" | "aac" | "ape" | "wv")
    )
}

pub fn is_novel_ext(path: &Path) -> Option<&'static str> {
    match path.extension().and_then(|e| e.to_str()).map(|s| s.to_ascii_lowercase()).as_deref() {
        Some("epub") => Some("epub"),
        Some("txt") => Some("txt"),
        Some("pdf") => Some("pdf"),
        _ => None,
    }
}

pub fn is_comic_archive_ext(path: &Path) -> bool {
    matches!(
        path.extension().and_then(|e| e.to_str()).map(|s| s.to_ascii_lowercase()).as_deref(),
        Some("cbz" | "zip")
    )
}

pub fn is_7z_archive_ext(path: &Path) -> bool {
    matches!(
        path.extension().and_then(|e| e.to_str()).map(|s| s.to_ascii_lowercase()).as_deref(),
        Some("7z" | "cb7")
    )
}

pub fn is_importable_comic_archive_ext(path: &Path) -> bool {
    is_comic_archive_ext(path) || is_7z_archive_ext(path)
}

pub fn is_hidden_or_junk(name: &str) -> bool {
    name.starts_with('.') || name.starts_with("._") || name.eq_ignore_ascii_case("__MACOSX") || name.eq_ignore_ascii_case("thumbs.db")
}

/// Returns true if `entry_path` is inside top-level `Inbox/` or `.aio-transfer/` under `library_root`.
/// Quick Drop received files and staged outbox blobs MUST NEVER pollute Books/Comics/Music shelves.
pub fn is_library_transfer_dir(library_root: &Path, entry_path: &Path) -> bool {
    if let Ok(rel) = entry_path.strip_prefix(library_root) {
        if let Some(first) = rel.components().next() {
            let name = first.as_os_str().to_string_lossy();
            return name.eq_ignore_ascii_case("Inbox")
                || name.eq_ignore_ascii_case(".aio-transfer");
        }
    }
    false
}

pub fn is_inside_root(root: &Path, target: &Path) -> bool {
    let Ok(c_root) = root.canonicalize() else {
        return false;
    };
    let Ok(c_target) = target.canonicalize() else {
        return false;
    };
    c_target.starts_with(&c_root) && c_target != c_root
}

pub fn find_sibling_cover(path: &Path) -> Option<String> {
    let parent = path.parent()?;
    let stem = path.file_stem()?.to_string_lossy();
    let mut candidates: Vec<PathBuf> = Vec::new();
    for ext in ["jpg", "jpeg", "png", "webp", "avif"] {
        candidates.push(parent.join(format!("{}.{}", stem, ext)));
    }
    for name in [
        "cover.jpg",
        "cover.jpeg",
        "cover.png",
        "cover.webp",
        "cover.avif",
        "folder.jpg",
        "folder.png",
    ] {
        candidates.push(parent.join(name));
    }
    candidates
        .into_iter()
        .find(|p| p.is_file())
        .map(|p| p.to_string_lossy().to_string())
}

/// Detects canonical `(extension, mime_type)` from raw image magic bytes, falling back
/// to `fallback_ext` or JPEG if unrecognized.
pub fn detect_image_format(bytes: &[u8], fallback_ext: Option<&str>) -> (&'static str, &'static str) {
    if bytes.len() >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF {
        return ("jpg", "image/jpeg");
    }
    if bytes.len() >= 8 && &bytes[0..8] == b"\x89PNG\r\n\x1A\n" {
        return ("png", "image/png");
    }
    if bytes.len() >= 12 && &bytes[0..4] == b"RIFF" && &bytes[8..12] == b"WEBP" {
        return ("webp", "image/webp");
    }
    if bytes.len() >= 12 && &bytes[4..8] == b"ftyp" {
        let brand = &bytes[8..12];
        if brand == b"avif" || brand == b"avis" || brand == b"mif1" {
            return ("avif", "image/avif");
        }
    }
    if bytes.len() >= 4 && (&bytes[0..4] == b"GIF8") {
        return ("gif", "image/gif");
    }
    if bytes.len() >= 2 && &bytes[0..2] == b"BM" {
        return ("bmp", "image/bmp");
    }
    match fallback_ext
        .map(|s| s.trim().trim_start_matches('.').to_ascii_lowercase())
        .as_deref()
    {
        Some("png") => ("png", "image/png"),
        Some("webp") => ("webp", "image/webp"),
        Some("avif") => ("avif", "image/avif"),
        Some("gif") => ("gif", "image/gif"),
        Some("bmp") => ("bmp", "image/bmp"),
        _ => ("jpg", "image/jpeg"),
    }
}

pub fn xml_escape(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    for ch in input.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&apos;"),
            _ => out.push(ch),
        }
    }
    out
}

pub fn atomic_replace_file(tmp_src: &Path, dest: &Path) -> anyhow::Result<()> {
    if let Some(parent) = dest.parent() {
        std::fs::create_dir_all(parent)?;
    }
    for attempt in 0..5 {
        if dest.exists() {
            let _ = std::fs::remove_file(dest);
        }
        if std::fs::rename(tmp_src, dest).is_ok() {
            return Ok(());
        }
        if attempt < 4 {
            std::thread::sleep(std::time::Duration::from_millis(25));
        }
    }
    std::fs::copy(tmp_src, dest)?;
    let _ = std::fs::remove_file(tmp_src);
    Ok(())
}

pub fn atomic_write_bytes(dest: &Path, bytes: &[u8]) -> anyhow::Result<()> {
    if let Some(parent) = dest.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let fname = dest
        .file_name()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_else(|| "file".to_string());
    let tmp = dest.with_file_name(format!(".{}.aio_tmp_{}", fname, now_ms()));
    std::fs::write(&tmp, bytes)?;
    atomic_replace_file(&tmp, dest)
}

use crate::api::models::{LrcLine, MusicTrack};
use crate::core::util::{
    atomic_write_bytes, decode_text_bytes, detect_image_format, find_sibling_cover, is_audio_ext,
    is_hidden_or_junk, is_inside_root, is_library_transfer_dir, make_stable_id, modified_ms,
    natural_cmp, normalize_rel_path,
};
use crate::core::vault;
use anyhow::{anyhow, Result};
use lofty::config::WriteOptions;
use lofty::file::{AudioFile, TaggedFileExt};
use lofty::picture::{MimeType, Picture, PictureType};
use lofty::probe::Probe;
use lofty::tag::{Accessor, ItemKey, Tag};
use regex::Regex;
use std::fs;
use std::io::Cursor;
use std::path::Path;
use std::sync::OnceLock;
use walkdir::WalkDir;

pub fn scan_music_dir(library_root: &Path, music_root: &Path) -> Vec<MusicTrack> {
    let mut tracks = Vec::new();
    if !music_root.is_dir() {
        return tracks;
    }

    for entry in WalkDir::new(music_root)
        .follow_links(false)
        .into_iter()
        .filter_entry(|e| {
            e.depth() == 0
                || (!is_hidden_or_junk(&e.file_name().to_string_lossy())
                    && !is_library_transfer_dir(library_root, e.path()))
        })
        .flatten()
    {
        if !entry.file_type().is_file() {
            continue;
        }
        let path = entry.path();
        if !is_audio_ext(path) {
            continue;
        }
        if let Ok(track) = parse_track(library_root, music_root, path) {
            tracks.push(track);
        }
    }

    tracks.sort_by(|a, b| {
        natural_cmp(&a.folder, &b.folder)
            .then_with(|| a.track_number.unwrap_or(u32::MAX).cmp(&b.track_number.unwrap_or(u32::MAX)))
            .then_with(|| natural_cmp(&a.title, &b.title))
    });
    tracks
}

/// Parses common Chinese & international audio filenames when ID3/Vorbis tags are incomplete:
/// - `"01 - Song Title"` / `"01. Song Title"` -> `(Some(1), "Song Title", None)`
/// - `"Song Title - Artist Name"` -> `(None, "Song Title", Some("Artist Name"))`
/// - `"02. Song Title - Artist Name"` -> `(Some(2), "Song Title", Some("Artist Name"))`
fn parse_filename_fallback(stem: &str) -> (Option<u32>, String, Option<String>) {
    let trimmed = stem.trim();
    if trimmed.is_empty() {
        return (None, "Unknown Track".to_string(), None);
    }

    let mut track_num: Option<u32> = None;
    let mut rest = trimmed;

    // Strip leading numeric track index like "01. Title", "01 - Title", "1、Title"
    if let Some(pos) = rest.find(|c: char| !c.is_ascii_digit()) {
        if pos > 0 && pos <= 3 {
            let num_part = &rest[..pos];
            let after = &rest[pos..];
            let sep_stripped = if let Some(s) = after.strip_prefix(" - ") {
                Some(s)
            } else if let Some(s) = after.strip_prefix(". ") {
                Some(s)
            } else if let Some(s) = after.strip_prefix('.') {
                Some(s)
            } else if let Some(s) = after.strip_prefix('、') {
                Some(s)
            } else if let Some(s) = after.strip_prefix(' ') {
                Some(s)
            } else {
                None
            };
            if let Some(clean_after) = sep_stripped {
                let candidate = clean_after.trim();
                if !candidate.is_empty() {
                    if let Ok(n) = num_part.parse::<u32>() {
                        if n > 0 && n <= 999 {
                            track_num = Some(n);
                            rest = candidate;
                        }
                    }
                }
            }
        }
    }

    // Split "Title - Artist" (uses rsplit_once so titles with internal " - " stay intact)
    for sep in [" - ", " — ", " – "] {
        if let Some((left, right)) = rest.rsplit_once(sep) {
            let l = left.trim();
            let r = right.trim();
            if !l.is_empty() && !r.is_empty() {
                return (track_num, l.to_string(), Some(r.to_string()));
            }
        }
    }

    (track_num, rest.to_string(), None)
}

fn find_sibling_lrc(audio_path: &Path) -> Option<String> {
    let direct = audio_path.with_extension("lrc");
    if direct.is_file() {
        return Some(direct.to_string_lossy().to_string());
    }
    let parent = audio_path.parent()?;
    let stem = audio_path.file_stem()?.to_string_lossy();
    let entries = fs::read_dir(parent).ok()?;
    for entry in entries.flatten() {
        let p = entry.path();
        if !p.is_file() {
            continue;
        }
        let is_lrc = p
            .extension()
            .map(|e| e.to_string_lossy().eq_ignore_ascii_case("lrc"))
            .unwrap_or(false);
        if !is_lrc {
            continue;
        }
        if let Some(s) = p.file_stem() {
            if s.to_string_lossy().eq_ignore_ascii_case(&stem) {
                return Some(p.to_string_lossy().to_string());
            }
        }
    }
    None
}

pub fn scan_single_track_for_vault(parent: &Path, path: &Path) -> Result<MusicTrack> {
    parse_track(parent, parent, path)
}

fn parse_track(library_root: &Path, music_root: &Path, path: &Path) -> Result<MusicTrack> {
    let meta = fs::metadata(path)?;
    let rel_path = normalize_rel_path(library_root, path);
    let abs_path = path.to_string_lossy().to_string();
    let folder = path
        .parent()
        .map(|p| normalize_rel_path(music_root, p))
        .unwrap_or_default();
    let format = path
        .extension()
        .map(|e| e.to_string_lossy().to_ascii_lowercase())
        .unwrap_or_default();

    let raw_stem = path
        .file_stem()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_else(|| "Unknown Track".to_string());
    let (fn_track_num, fn_title, fn_artist) = parse_filename_fallback(&raw_stem);

    let mut tag_title: Option<String> = None;
    let mut tag_artist: Option<String> = None;
    let mut tag_album: Option<String> = None;
    let mut track_number = None;
    let mut duration_ms = 0u64;
    let mut has_embedded_cover = false;
    let mut sample_rate: Option<u32> = None;
    let mut bit_depth: Option<u8> = None;
    let mut bitrate_kbps: Option<u32> = None;
    let mut channels: Option<u8> = None;

    if let Ok(probe) = Probe::open(path) {
        if let Ok(tagged) = probe.read() {
            let props = tagged.properties();
            duration_ms = props.duration().as_millis() as u64;
            sample_rate = props.sample_rate();
            bit_depth = props.bit_depth();
            bitrate_kbps = props.audio_bitrate().or_else(|| props.overall_bitrate());
            channels = props.channels();

            if let Some(tag) = tagged.primary_tag().or_else(|| tagged.first_tag()) {
                if let Some(t) = tag.title() {
                    let trimmed = t.trim();
                    if !trimmed.is_empty() {
                        tag_title = Some(trimmed.to_string());
                    }
                }
                if let Some(a) = tag.artist() {
                    let trimmed = a.trim();
                    if !trimmed.is_empty() {
                        tag_artist = Some(trimmed.to_string());
                    }
                }
                if let Some(al) = tag.album() {
                    let trimmed = al.trim();
                    if !trimmed.is_empty() {
                        tag_album = Some(trimmed.to_string());
                    }
                }
                track_number = tag.track();
                has_embedded_cover = !tag.pictures().is_empty();
            }
        }
    }

    // If embedded artist is missing AND embedded title is missing (or literally just the raw filename),
    // use the smart "Title - Artist" split so downloaded FLACs organize cleanly by artist.
    let (title, artist) = match (tag_title, tag_artist) {
        (Some(t), Some(a)) => (t, a),
        (Some(t), None) => {
            if t == raw_stem {
                (
                    fn_title,
                    fn_artist.unwrap_or_else(|| "未知歌手".to_string()),
                )
            } else {
                (t, fn_artist.unwrap_or_else(|| "未知歌手".to_string()))
            }
        }
        (None, Some(a)) => (fn_title, a),
        (None, None) => (
            fn_title,
            fn_artist.unwrap_or_else(|| "未知歌手".to_string()),
        ),
    };

    let album = tag_album.unwrap_or_else(|| {
        if folder.is_empty() {
            "默认专辑".to_string()
        } else {
            folder.split('/').next_back().unwrap_or("默认专辑").to_string()
        }
    });

    if track_number.is_none() {
        track_number = fn_track_num;
    }

    let folder_cover_path = find_sibling_cover(path);
    let lrc_path = find_sibling_lrc(path);
    let mut mod_ms = modified_ms(&meta);
    if let Some(ref cov) = folder_cover_path {
        if let Ok(cm) = fs::metadata(cov) {
            mod_ms = mod_ms.max(modified_ms(&cm));
        }
    }
    if let Some(ref lrc) = lrc_path {
        if let Ok(lm) = fs::metadata(lrc) {
            mod_ms = mod_ms.max(modified_ms(&lm));
        }
    }

    Ok(MusicTrack {
        id: make_stable_id("trk", &rel_path),
        rel_path,
        abs_path,
        folder,
        title,
        artist,
        album,
        track_number,
        duration_ms,
        size_bytes: meta.len(),
        modified_ms: mod_ms,
        has_embedded_cover,
        folder_cover_path,
        lrc_path,
        format,
        sample_rate,
        bit_depth,
        bitrate_kbps,
        channels,
    })
}

pub fn get_track_cover_bytes(abs_path: &str, folder_cover_path: Option<String>) -> Result<Option<Vec<u8>>> {
    if vault::is_vault_uri(abs_path) {
        // 1. User-edited or sidecar encrypted vault cover takes priority
        if let Some(ref cover) = folder_cover_path {
            if vault::is_vault_uri(cover) {
                if let Ok(bytes) = vault::read_vault_blob_bytes(cover) {
                    return Ok(Some(crate::core::avif::decode_avif_to_bmp_if_needed(bytes)?));
                }
            }
        }
        // 2. Embedded artwork inside encrypted audio blob
        if let Ok(raw_audio) = vault::read_vault_blob_bytes(abs_path) {
            if let Ok(probe) = Probe::new(Cursor::new(raw_audio)).guess_file_type() {
                if let Ok(tagged) = probe.read() {
                    for tag in tagged.tags() {
                        if let Some(pic) = tag.pictures().first() {
                            let bytes = pic.data().to_vec();
                            return Ok(Some(crate::core::avif::decode_avif_to_bmp_if_needed(bytes)?));
                        }
                    }
                }
            }
        }
        return Ok(None);
    }
    let path = Path::new(abs_path);
    if let Ok(probe) = Probe::open(path) {
        if let Ok(tagged) = probe.read() {
            for tag in tagged.tags() {
                if let Some(pic) = tag.pictures().first() {
                    let bytes = pic.data().to_vec();
                    return Ok(Some(crate::core::avif::decode_avif_to_bmp_if_needed(bytes)?));
                }
            }
        }
    }
    if let Some(cover) = folder_cover_path {
        let p = Path::new(&cover);
        if p.is_file() {
            let bytes = fs::read(p)?;
            return Ok(Some(crate::core::avif::decode_avif_to_bmp_if_needed(bytes)?));
        }
    }
    Ok(None)
}

fn extract_lyrics_from_tagged_file(tagged: &lofty::file::TaggedFile) -> Option<Vec<LrcLine>> {
    for tag in tagged.tags() {
        if let Some(item) = tag.get_string(&ItemKey::Lyrics) {
            let parsed = parse_lrc_text(item);
            if !parsed.is_empty() {
                return Some(parsed);
            }
        }
        for item in tag.items() {
            let is_lyric_key = match item.key() {
                ItemKey::Lyrics => true,
                ItemKey::Unknown(k) => matches!(
                    k.to_ascii_lowercase().as_str(),
                    "lyrics" | "unsyncedlyrics" | "syncedlyrics" | "lyric" | "uslt" | "©lyr"
                ),
                _ => false,
            };
            if is_lyric_key {
                if let Some(raw) = item.value().text() {
                    let parsed = parse_lrc_text(raw);
                    if !parsed.is_empty() {
                        return Some(parsed);
                    }
                }
            }
        }
    }
    None
}

pub fn load_lyrics(abs_path: &str, lrc_path: Option<String>) -> Result<Vec<LrcLine>> {
    if let Some(lrc) = lrc_path {
        if vault::is_vault_uri(&lrc) {
            if let Ok(bytes) = vault::read_vault_blob_bytes(&lrc) {
                let text = decode_text_bytes(&bytes);
                let parsed = parse_lrc_text(&text);
                if !parsed.is_empty() {
                    return Ok(parsed);
                }
            }
        } else {
            let p = Path::new(&lrc);
            if p.is_file() {
                let bytes = fs::read(p)?;
                let text = decode_text_bytes(&bytes);
                let parsed = parse_lrc_text(&text);
                if !parsed.is_empty() {
                    return Ok(parsed);
                }
            }
        }
    }
    if vault::is_vault_uri(abs_path) {
        if let Ok(raw_audio) = vault::read_vault_blob_bytes(abs_path) {
            if let Ok(probe) = Probe::new(Cursor::new(raw_audio)).guess_file_type() {
                if let Ok(tagged) = probe.read() {
                    if let Some(parsed) = extract_lyrics_from_tagged_file(&tagged) {
                        return Ok(parsed);
                    }
                }
            }
        }
        return Ok(Vec::new());
    }
    // Check sibling .lrc dynamically even if added after scan
    let path = Path::new(abs_path);
    if let Some(live_lrc) = find_sibling_lrc(path) {
        let p = Path::new(&live_lrc);
        if p.is_file() {
            if let Ok(bytes) = fs::read(p) {
                let text = decode_text_bytes(&bytes);
                let parsed = parse_lrc_text(&text);
                if !parsed.is_empty() {
                    return Ok(parsed);
                }
            }
        }
    }
    if let Ok(probe) = Probe::open(path) {
        if let Ok(tagged) = probe.read() {
            if let Some(parsed) = extract_lyrics_from_tagged_file(&tagged) {
                return Ok(parsed);
            }
        }
    }
    Ok(Vec::new())
}

fn lrc_regex() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"\[(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?\]").unwrap())
}

fn enhanced_word_ts_regex() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"<\d{1,3}:\d{2}(?:[.:]\d{1,3})?>").unwrap())
}

fn offset_tag_regex() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"(?i)^\[offset:\s*([+-]?\d+)\s*\]$").unwrap())
}

fn meta_tag_regex() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"(?i)^\[(ti|ar|al|au|by|re|ve|length|offset):.*\]$").unwrap())
}

pub fn parse_lrc_text(raw: &str) -> Vec<LrcLine> {
    let re = lrc_regex();
    let word_re = enhanced_word_ts_regex();
    let off_re = offset_tag_regex();
    let meta_re = meta_tag_regex();

    let mut global_offset_ms: i64 = 0;
    for raw_line in raw.lines() {
        let trimmed = raw_line.trim();
        if let Some(cap) = off_re.captures(trimmed) {
            if let Ok(v) = cap[1].parse::<i64>() {
                global_offset_ms = v;
            }
        }
    }

    let mut lines = Vec::new();
    let mut has_timestamps = false;

    for raw_line in raw.lines() {
        let trimmed = raw_line.trim();
        if trimmed.is_empty() || meta_re.is_match(trimmed) {
            continue;
        }
        let mut timestamps = Vec::new();
        for cap in re.captures_iter(trimmed) {
            let mins: u64 = cap[1].parse().unwrap_or(0);
            let secs: u64 = cap[2].parse().unwrap_or(0);
            let frac_ms: u64 = match cap.get(3).map(|m| m.as_str()) {
                Some(s) if s.len() == 1 => s.parse::<u64>().unwrap_or(0) * 100,
                Some(s) if s.len() == 2 => s.parse::<u64>().unwrap_or(0) * 10,
                Some(s) => s.parse::<u64>().unwrap_or(0),
                None => 0,
            };
            let raw_ms = (mins * 60_000 + secs * 1_000 + frac_ms) as i64;
            // Standard LRC spec: positive [offset:+N] shifts lyrics earlier; subtract offset
            let adjusted = (raw_ms - global_offset_ms).max(0) as u64;
            timestamps.push(adjusted);
        }
        if !timestamps.is_empty() {
            has_timestamps = true;
            let stripped = re.replace_all(trimmed, "");
            let text = word_re.replace_all(&stripped, "").trim().to_string();
            if !text.is_empty() {
                for ts in timestamps {
                    lines.push(LrcLine {
                        time_ms: ts,
                        text: text.clone(),
                    });
                }
            }
        }
    }

    if !has_timestamps {
        // Plain unsynced lyrics fallback
        for (i, raw_line) in raw.lines().enumerate() {
            let t = raw_line.trim();
            if !t.is_empty() && !meta_re.is_match(t) {
                lines.push(LrcLine {
                    time_ms: (i as u64) * 3_000,
                    text: t.to_string(),
                });
            }
        }
        return lines;
    }

    // Stable sort preserves original-before-translation order for bilingual LRC lines.
    lines.sort_by_key(|l| l.time_ms);

    // Merge bilingual/multi-language lines sharing the same timestamp (within 20ms).
    let mut merged: Vec<LrcLine> = Vec::with_capacity(lines.len());
    for line in lines {
        if let Some(prev) = merged.last_mut() {
            if line.time_ms.saturating_sub(prev.time_ms) <= 20 {
                let already_present = prev.text.lines().any(|sub| sub.trim() == line.text.trim());
                if !already_present {
                    prev.text.push('\n');
                    prev.text.push_str(&line.text);
                }
                continue;
            }
        }
        merged.push(line);
    }

    merged
}

pub fn read_raw_lyrics_text(abs_path: &str, lrc_path: Option<String>) -> Result<String> {
    if let Some(lrc) = lrc_path {
        if vault::is_vault_uri(&lrc) {
            if let Ok(bytes) = vault::read_vault_blob_bytes(&lrc) {
                return Ok(decode_text_bytes(&bytes));
            }
        } else {
            let p = Path::new(&lrc);
            if p.is_file() {
                let bytes = fs::read(p)?;
                return Ok(decode_text_bytes(&bytes));
            }
        }
    }
    if vault::is_vault_uri(abs_path) {
        if let Ok(raw_audio) = vault::read_vault_blob_bytes(abs_path) {
            if let Ok(probe) = Probe::new(Cursor::new(raw_audio)).guess_file_type() {
                if let Ok(tagged) = probe.read() {
                    for tag in tagged.tags() {
                        if let Some(item) = tag.get_string(&ItemKey::Lyrics) {
                            return Ok(item.to_string());
                        }
                    }
                }
            }
        }
        return Ok(String::new());
    }
    let path = Path::new(abs_path);
    if let Some(live_lrc) = find_sibling_lrc(path) {
        let p = Path::new(&live_lrc);
        if p.is_file() {
            let bytes = fs::read(p)?;
            return Ok(decode_text_bytes(&bytes));
        }
    }
    if let Ok(probe) = Probe::open(path) {
        if let Ok(tagged) = probe.read() {
            for tag in tagged.tags() {
                if let Some(item) = tag.get_string(&ItemKey::Lyrics) {
                    return Ok(item.to_string());
                }
            }
        }
    }
    Ok(String::new())
}

/// Directly writes edited audio metadata & embedded cover back into the audio file via `lofty`
/// (supports FLAC, MP3, M4A, OGG, Opus, WAV, etc.) and optionally updates sibling `.lrc` lyrics.
#[allow(clippy::too_many_arguments)]
pub fn update_music_metadata(
    library_root: &Path,
    abs_path: &str,
    title: String,
    artist: String,
    album: String,
    track_number: Option<u32>,
    cover_bytes: Option<Vec<u8>>,
    clear_cover: bool,
    lyrics_text: Option<String>,
) -> Result<bool> {
    let path = Path::new(abs_path);
    if !path.is_file() || !is_inside_root(library_root, path) {
        return Err(anyhow!("安全拦截：目标音频不在当前媒体库内"));
    }
    if !is_audio_ext(path) {
        return Err(anyhow!("不支持的音频格式"));
    }

    let mut tagged = Probe::open(path)
        .map_err(|e| anyhow!("无法打开音频文件: {}", e))?
        .read()
        .map_err(|e| anyhow!("无法解析音频标签: {}", e))?;

    let primary_type = tagged.primary_tag_type();
    if tagged.tag(primary_type).is_none() {
        tagged.insert_tag(Tag::new(primary_type));
    }

    // Clear old pictures across ALL tags when replacing or clearing cover so stale art never wins
    let replacing_cover = cover_bytes.as_ref().map(|b| !b.is_empty()).unwrap_or(false);
    if clear_cover || replacing_cover {
        let tag_types: Vec<_> = tagged.tags().iter().map(|t| t.tag_type()).collect();
        for tt in tag_types {
            if let Some(tag) = tagged.tag_mut(tt) {
                while !tag.pictures().is_empty() {
                    tag.remove_picture(0);
                }
            }
        }
    }

    let tag = tagged
        .tag_mut(primary_type)
        .ok_or_else(|| anyhow!("无法创建音频主标签"))?;

    if title.trim().is_empty() {
        tag.remove_title();
    } else {
        tag.set_title(title.trim().to_string());
    }
    if artist.trim().is_empty() {
        tag.remove_artist();
    } else {
        tag.set_artist(artist.trim().to_string());
    }
    if album.trim().is_empty() {
        tag.remove_album();
    } else {
        tag.set_album(album.trim().to_string());
    }
    match track_number {
        Some(n) if n > 0 => tag.set_track(n),
        _ => tag.remove_track(),
    }

    if let Some(bytes) = cover_bytes {
        if !bytes.is_empty() {
            let (_, mime_str) = detect_image_format(&bytes, None);
            let mime = match mime_str {
                "image/png" => MimeType::Png,
                "image/gif" => MimeType::Gif,
                "image/bmp" => MimeType::Bmp,
                "image/jpeg" => MimeType::Jpeg,
                other => MimeType::Unknown(other.to_string()),
            };
            let pic = Picture::new_unchecked(PictureType::CoverFront, Some(mime), None, bytes);
            tag.push_picture(pic);
        }
    }

    tagged
        .save_to_path(path, WriteOptions::default())
        .map_err(|e| anyhow!("写入音频标签失败（若正在播放请稍候重试）: {}", e))?;

    if let Some(raw_lrc) = lyrics_text {
        let target_lrc = find_sibling_lrc(path)
            .map(std::path::PathBuf::from)
            .unwrap_or_else(|| path.with_extension("lrc"));
        if raw_lrc.trim().is_empty() {
            if target_lrc.is_file() {
                let _ = fs::remove_file(&target_lrc);
            }
        } else {
            atomic_write_bytes(&target_lrc, raw_lrc.as_bytes())?;
        }
    }

    Ok(true)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn merges_bilingual_lrc_with_same_timestamp() {
        let sample = "\
[ti:Fly Me To The Moon]
[offset:500]
[00:10.50]<00:10.50>Fly <00:10.80>me to the moon
[00:10.50]带我飞向月球
[00:15.20]Let me play among the stars
[00:15.21]让我在星辰间嬉戏
";
        let parsed = parse_lrc_text(sample);
        assert_eq!(parsed.len(), 2);
        assert_eq!(parsed[0].time_ms, 10_000);
        assert_eq!(parsed[0].text, "Fly me to the moon\n带我飞向月球");
        assert_eq!(parsed[1].time_ms, 14_700);
        assert_eq!(parsed[1].text, "Let me play among the stars\n让我在星辰间嬉戏");
    }

    #[test]
    fn parses_title_and_artist_from_filename_fallback() {
        assert_eq!(
            parse_filename_fallback("Viva La Vida - Coldplay"),
            (None, "Viva La Vida".to_string(), Some("Coldplay".to_string()))
        );
        assert_eq!(
            parse_filename_fallback("Purple Girl (I'm Psycho) (feat. Andrea) - EnchantedMob、Andrea"),
            (
                None,
                "Purple Girl (I'm Psycho) (feat. Andrea)".to_string(),
                Some("EnchantedMob、Andrea".to_string())
            )
        );
        assert_eq!(
            parse_filename_fallback("03 - 精卫 - 30年前，50年后"),
            (Some(3), "精卫".to_string(), Some("30年前，50年后".to_string()))
        );
        assert_eq!(
            parse_filename_fallback("07. Night Drive"),
            (Some(7), "Night Drive".to_string(), None)
        );
    }

    #[test]
    fn updates_wav_embedded_tags_cover_and_sibling_lrc_roundtrip() {
        let root = std::env::temp_dir().join(format!(
            "aio_music_edit_test_{}",
            crate::core::util::now_ms()
        ));
        let music_dir = root.join("Music");
        fs::create_dir_all(&music_dir).unwrap();

        // Minimal valid 16-bit mono 8kHz PCM WAV (44-byte header + 16 zero bytes)
        let mut wav = Vec::new();
        wav.extend_from_slice(b"RIFF");
        wav.extend_from_slice(&(36u32 + 16u32).to_le_bytes());
        wav.extend_from_slice(b"WAVE");
        wav.extend_from_slice(b"fmt ");
        wav.extend_from_slice(&16u32.to_le_bytes());
        wav.extend_from_slice(&1u16.to_le_bytes()); // PCM
        wav.extend_from_slice(&1u16.to_le_bytes()); // mono
        wav.extend_from_slice(&8000u32.to_le_bytes());
        wav.extend_from_slice(&16000u32.to_le_bytes());
        wav.extend_from_slice(&2u16.to_le_bytes());
        wav.extend_from_slice(&16u16.to_le_bytes());
        wav.extend_from_slice(b"data");
        wav.extend_from_slice(&16u32.to_le_bytes());
        wav.extend_from_slice(&[0u8; 16]);

        let audio_path = music_dir.join("demo.wav");
        fs::write(&audio_path, &wav).unwrap();

        let tiny_png: &[u8] = &[
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48,
            0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x00, 0x00,
            0x00, 0x90, 0x77, 0x53, 0xDE,
        ];

        update_music_metadata(
            &root,
            audio_path.to_str().unwrap(),
            "篝火旁".to_string(),
            "吕大叶".to_string(),
            "Label 313".to_string(),
            Some(3),
            Some(tiny_png.to_vec()),
            false,
            Some("[00:01.00]第一句歌词\n[00:05.00]第二句歌词".to_string()),
        )
        .unwrap();

        let tracks = scan_music_dir(&root, &music_dir);
        assert_eq!(tracks.len(), 1);
        assert_eq!(tracks[0].title, "篝火旁");
        assert_eq!(tracks[0].artist, "吕大叶");
        assert_eq!(tracks[0].album, "Label 313");
        assert_eq!(tracks[0].track_number, Some(3));
        assert!(tracks[0].has_embedded_cover);
        assert!(tracks[0].lrc_path.is_some());

        let cov = get_track_cover_bytes(&tracks[0].abs_path, None).unwrap().unwrap();
        assert_eq!(cov, tiny_png);

        let raw_lrc = read_raw_lyrics_text(&tracks[0].abs_path, tracks[0].lrc_path.clone()).unwrap();
        assert!(raw_lrc.contains("第一句歌词"));

        let _ = fs::remove_dir_all(&root);
    }
}

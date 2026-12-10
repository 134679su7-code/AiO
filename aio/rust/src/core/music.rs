use crate::api::models::{LrcLine, MusicTrack};
use crate::core::util::{
    decode_text_bytes, find_sibling_cover, is_audio_ext, is_hidden_or_junk, make_stable_id,
    modified_ms, natural_cmp, normalize_rel_path,
};
use anyhow::Result;
use lofty::file::{AudioFile, TaggedFileExt};
use lofty::probe::Probe;
use lofty::tag::{Accessor, ItemKey};
use regex::Regex;
use std::fs;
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
            e.depth() == 0 || !is_hidden_or_junk(&e.file_name().to_string_lossy())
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

fn parse_track(library_root: &Path, music_root: &Path, path: &Path) -> Result<MusicTrack> {
    let meta = fs::metadata(path)?;
    let rel_path = normalize_rel_path(library_root, path);
    let abs_path = path.to_string_lossy().to_string();
    let folder = path
        .parent()
        .map(|p| normalize_rel_path(music_root, p))
        .unwrap_or_default();

    let fallback_title = path
        .file_stem()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_else(|| "Unknown Track".to_string());

    let mut title = fallback_title.clone();
    let mut artist = String::from("未知艺术家");
    let mut album = if folder.is_empty() {
        String::from("默认专辑")
    } else {
        folder.split('/').next_back().unwrap_or("默认专辑").to_string()
    };
    let mut track_number = None;
    let mut duration_ms = 0u64;
    let mut has_embedded_cover = false;

    if let Ok(probe) = Probe::open(path) {
        if let Ok(tagged) = probe.read() {
            duration_ms = tagged.properties().duration().as_millis() as u64;
            if let Some(tag) = tagged.primary_tag().or_else(|| tagged.first_tag()) {
                if let Some(t) = tag.title() {
                    let trimmed = t.trim();
                    if !trimmed.is_empty() {
                        title = trimmed.to_string();
                    }
                }
                if let Some(a) = tag.artist() {
                    let trimmed = a.trim();
                    if !trimmed.is_empty() {
                        artist = trimmed.to_string();
                    }
                }
                if let Some(al) = tag.album() {
                    let trimmed = al.trim();
                    if !trimmed.is_empty() {
                        album = trimmed.to_string();
                    }
                }
                track_number = tag.track();
                has_embedded_cover = !tag.pictures().is_empty();
            }
        }
    }

    let folder_cover_path = find_sibling_cover(path);
    let lrc_candidate = path.with_extension("lrc");
    let lrc_path = if lrc_candidate.is_file() {
        Some(lrc_candidate.to_string_lossy().to_string())
    } else {
        None
    };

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
        modified_ms: modified_ms(&meta),
        has_embedded_cover,
        folder_cover_path,
        lrc_path,
    })
}

pub fn get_track_cover_bytes(abs_path: &str, folder_cover_path: Option<String>) -> Result<Option<Vec<u8>>> {
    let path = Path::new(abs_path);
    if let Ok(probe) = Probe::open(path) {
        if let Ok(tagged) = probe.read() {
            if let Some(tag) = tagged.primary_tag().or_else(|| tagged.first_tag()) {
                if let Some(pic) = tag.pictures().first() {
                    return Ok(Some(pic.data().to_vec()));
                }
            }
        }
    }
    if let Some(cover) = folder_cover_path {
        let p = Path::new(&cover);
        if p.is_file() {
            return Ok(Some(fs::read(p)?));
        }
    }
    Ok(None)
}

pub fn load_lyrics(abs_path: &str, lrc_path: Option<String>) -> Result<Vec<LrcLine>> {
    if let Some(lrc) = lrc_path {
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
    let path = Path::new(abs_path);
    if let Ok(probe) = Probe::open(path) {
        if let Ok(tagged) = probe.read() {
            if let Some(tag) = tagged.primary_tag().or_else(|| tagged.first_tag()) {
                if let Some(item) = tag.get_string(&ItemKey::Lyrics) {
                    return Ok(parse_lrc_text(item));
                }
            }
        }
    }
    Ok(Vec::new())
}

fn lrc_regex() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"\[(\d{1,2}):(\d{2})(?:[.:](\d{1,3}))?\]").unwrap())
}

pub fn parse_lrc_text(raw: &str) -> Vec<LrcLine> {
    let re = lrc_regex();
    let mut lines = Vec::new();
    let mut has_timestamps = false;

    for raw_line in raw.lines() {
        let trimmed = raw_line.trim();
        if trimmed.is_empty() {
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
            timestamps.push(mins * 60_000 + secs * 1_000 + frac_ms);
        }
        if !timestamps.is_empty() {
            has_timestamps = true;
            let text = re.replace_all(trimmed, "").trim().to_string();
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
            if !t.is_empty() {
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn merges_bilingual_lrc_with_same_timestamp() {
        let sample = "\
[00:10.50]Fly me to the moon
[00:10.50]带我飞向月球
[00:15.20]Let me play among the stars
[00:15.21]让我在星辰间嬉戏
";
        let parsed = parse_lrc_text(sample);
        assert_eq!(parsed.len(), 2);
        assert_eq!(parsed[0].time_ms, 10_500);
        assert_eq!(parsed[0].text, "Fly me to the moon\n带我飞向月球");
        assert_eq!(parsed[1].time_ms, 15_200);
        assert_eq!(parsed[1].text, "Let me play among the stars\n让我在星辰间嬉戏");
    }
}

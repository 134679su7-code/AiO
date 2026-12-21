use crate::api::models::{
    ComicBuildRequest, ComicBuildResult, ComicOrganizeChapter, ComicOrganizePreview,
    EpubBuildRequest, EpubBuildResult, EpubChaptersBuildRequest, EpubOrganizePreview,
    EpubPreviewChapter, ExistingEpubChapter, ExistingEpubInspectResult, PastedNovelChapter,
    PastedNovelParseResult,
};
use crate::core::avif::decode_avif_to_bmp_if_needed;
use crate::core::comic_pack::TempDirGuard;
use crate::core::novel;
use crate::core::util::{
    atomic_replace_file, decode_text_bytes, detect_image_format, find_sibling_cover,
    is_7z_archive_ext, is_comic_archive_ext, is_hidden_or_junk, is_image_ext,
    is_importable_comic_archive_ext, natural_cmp, now_ms, xml_escape,
};
use crate::core::vault;
use anyhow::{anyhow, Result};
use base64::Engine as _;
use encoding_rs::{GB18030, UTF_16BE, UTF_16LE};
use quick_xml::events::Event;
use quick_xml::Reader;
use rand::RngCore;
use regex::Regex;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::fs::{self, File};
use std::io::{self, Cursor, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::time::{SystemTime, UNIX_EPOCH};
use walkdir::WalkDir;
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipArchive, ZipWriter};

const DEFAULT_EPUB_CSS: &str = r#"@charset "utf-8";
body {
  font-family: -apple-system, "PingFang SC", "Noto Sans SC", "Microsoft YaHei", serif;
  line-height: 1.8;
  margin: 0;
  padding: 0;
}
h1.chapter-title {
  font-size: 1.35em;
  font-weight: 700;
  margin: 0.4em 0 1.1em 0;
  line-height: 1.4;
}
h2.section-title {
  font-size: 1.12em;
  font-weight: 600;
  margin: 1.1em 0 0.6em 0;
}
p {
  text-indent: 2em;
  margin: 0.65em 0;
}
blockquote {
  margin: 0.9em 0.6em;
  padding: 0.5em 0.9em;
  border-left: 3px solid #999;
  font-style: normal;
}
blockquote p {
  text-indent: 0;
  margin: 0.25em 0;
}
hr.scene-divider {
  border: 0;
  text-align: center;
  margin: 1.2em 0;
}
figure.illustration {
  margin: 1em 0;
  text-align: center;
}
figure.illustration img {
  max-width: 100%;
  height: auto;
}
figcaption {
  font-size: 0.85em;
  color: #666;
  margin-top: 0.35em;
}
"#;

// ---------------------------------------------------------------------------
// Shared Utility Helpers
// ---------------------------------------------------------------------------

fn sanitize_fs_name(raw: &str, fallback: &str) -> String {
    let cleaned: String = raw
        .trim()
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
    let trimmed = cleaned.trim_matches(|c| c == '.' || c == ' ').to_string();
    if trimmed.is_empty() || trimmed == "." || trimmed == ".." {
        fallback.to_string()
    } else {
        trimmed
    }
}

fn strip_invalid_xml_chars(input: &str) -> String {
    input
        .chars()
        .filter(|&c| {
            matches!(
                c as u32,
                0x09 | 0x0A | 0x0D | 0x20..=0xD7FF | 0xE000..=0xFFFD | 0x10000..=0x10FFFF
            )
        })
        .collect()
}

// ---------------------------------------------------------------------------
// High-Precision Unified Chapter / Episode Title Normalizer (`数字 标题名` / `数字`)
// Mirrors `aio/lib/core/utils/chapter_title_formatter.dart` 1:1.
// ---------------------------------------------------------------------------

struct ParsedUnifiedTitle {
    volume_prefix: Option<String>,
    number: Option<String>,
    title: String,
}

impl ParsedUnifiedTitle {
    fn format(&self) -> String {
        let Some(ref num) = self.number else {
            return self.title.clone();
        };
        if num.is_empty() {
            return self.title.clone();
        }
        let prefix = match self.volume_prefix.as_deref() {
            Some(vp) if !vp.is_empty() => format!("{} · {}", vp, num),
            _ => num.clone(),
        };
        if self.title.is_empty() {
            prefix
        } else {
            format!("{} {}", prefix, self.title)
        }
    }
}

fn normalize_arabic_number_exact(raw: &str) -> Option<String> {
    let s = raw.trim();
    if s.is_empty() {
        return None;
    }
    if let Some((int_p, frac_p)) = s.split_once('.') {
        let int_trim = int_p.trim_start_matches('0');
        let int_s = if int_trim.is_empty() { "0" } else { int_trim };
        if frac_p.is_empty() {
            Some(int_s.to_string())
        } else {
            Some(format!("{}.{}", int_s, frac_p))
        }
    } else {
        let int_trim = s.trim_start_matches('0');
        Some(if int_trim.is_empty() {
            "0".to_string()
        } else {
            int_trim.to_string()
        })
    }
}

fn parse_cn_or_arabic_num(raw: &str) -> Option<String> {
    let s = raw.trim();
    if s.is_empty() {
        return None;
    }
    if s.chars().all(|c| c.is_ascii_digit() || c == '.') {
        return normalize_arabic_number_exact(s);
    }

    let digit_val = |c: char| -> Option<u64> {
        match c {
            '零' | '〇' => Some(0),
            '一' => Some(1),
            '二' | '两' | '兩' => Some(2),
            '三' => Some(3),
            '四' => Some(4),
            '五' => Some(5),
            '六' => Some(6),
            '七' => Some(7),
            '八' => Some(8),
            '九' => Some(9),
            _ => None,
        }
    };
    let unit_val = |c: char| -> Option<u64> {
        match c {
            '十' => Some(10),
            '百' => Some(100),
            '千' => Some(1000),
            '万' => Some(10000),
            _ => None,
        }
    };

    let has_unit = s.chars().any(|c| unit_val(c).is_some());
    if !has_unit {
        let mut val = 0u64;
        for c in s.chars() {
            let d = digit_val(c)?;
            val = val.checked_mul(10)?.checked_add(d)?;
        }
        return Some(val.to_string());
    }

    let mut total = 0u64;
    let mut section = 0u64;
    let mut cur_digit = 0u64;
    let mut has_cur = false;

    for c in s.chars() {
        if let Some(d) = digit_val(c) {
            if d == 0 {
                cur_digit = 0;
                has_cur = false;
            } else {
                cur_digit = d;
                has_cur = true;
            }
        } else if let Some(u) = unit_val(c) {
            if u == 10000 {
                section = section.checked_add(if has_cur { cur_digit } else { 0 })?;
                if section == 0 {
                    section = 1;
                }
                total = total.checked_add(section.checked_mul(10000)?)?;
                section = 0;
                cur_digit = 0;
                has_cur = false;
            } else {
                let factor = if has_cur { cur_digit } else { 1 };
                section = section.checked_add(factor.checked_mul(u)?)?;
                cur_digit = 0;
                has_cur = false;
            }
        } else {
            return None;
        }
    }
    total = total
        .checked_add(section)?
        .checked_add(if has_cur { cur_digit } else { 0 })?;
    Some(total.to_string())
}

fn clean_rest_chapter_title(raw: Option<&str>) -> String {
    let Some(s) = raw else {
        return String::new();
    };
    s.trim()
        .trim_start_matches(|c: char| {
            c.is_whitespace() || matches!(c, ':' | '：' | '·' | '-' | '—' | '_' | '、' | '.')
        })
        .trim()
        .to_string()
}

fn parse_explicit_marker_only(s: &str) -> Option<ParsedUnifiedTitle> {
    static RE_VOL_CH: OnceLock<Regex> = OnceLock::new();
    static RE_CN_STRICT: OnceLock<Regex> = OnceLock::new();
    static RE_CN_SEP: OnceLock<Regex> = OnceLock::new();
    static RE_EN: OnceLock<Regex> = OnceLock::new();

    let re_vol = RE_VOL_CH.get_or_init(|| {
        Regex::new(r"^(?:正文\s*)?第\s*([0-9]+(?:\.[0-9]+)?|[零〇一二三四五六七八九十百千万两兩]+)\s*[卷部篇集册冊]\s+第\s*([0-9]+(?:\.[0-9]+)?|[零〇一二三四五六七八九十百千万两兩]+)\s*[章节節回话話集幕](?:[\s:：·\-—_、\.]+(.*))?$").unwrap()
    });
    if let Some(c) = re_vol.captures(s) {
        if let (Some(v), Some(ch)) = (
            parse_cn_or_arabic_num(c.get(1)?.as_str()),
            parse_cn_or_arabic_num(c.get(2)?.as_str()),
        ) {
            return Some(ParsedUnifiedTitle {
                volume_prefix: Some(format!("卷{}", v)),
                number: Some(ch),
                title: clean_rest_chapter_title(c.get(3).map(|m| m.as_str())),
            });
        }
    }

    let re_cn1 = RE_CN_STRICT.get_or_init(|| {
        Regex::new(r"^(?:正文\s*)?第\s*([0-9]+(?:\.[0-9]+)?|[零〇一二三四五六七八九十百千万两兩]+)\s*[章回话話](?:[\s:：·\-—_、\.]*(.*))?$").unwrap()
    });
    if let Some(c) = re_cn1.captures(s) {
        if let Some(n) = parse_cn_or_arabic_num(c.get(1)?.as_str()) {
            return Some(ParsedUnifiedTitle {
                volume_prefix: None,
                number: Some(n),
                title: clean_rest_chapter_title(c.get(2).map(|m| m.as_str())),
            });
        }
    }

    let re_cn2 = RE_CN_SEP.get_or_init(|| {
        Regex::new(r"^(?:正文\s*)?第\s*([0-9]+(?:\.[0-9]+)?|[零〇一二三四五六七八九十百千万两兩]+)\s*[节節集幕卷篇](?:$|[\s:：·\-—_、\.]+(.*))$").unwrap()
    });
    if let Some(c) = re_cn2.captures(s) {
        if let Some(n) = parse_cn_or_arabic_num(c.get(1)?.as_str()) {
            return Some(ParsedUnifiedTitle {
                volume_prefix: None,
                number: Some(n),
                title: clean_rest_chapter_title(c.get(2).map(|m| m.as_str())),
            });
        }
    }

    let re_en = RE_EN.get_or_init(|| {
        Regex::new(r"(?i)^(?:Chapter|Ch\.?|Episode|Ep\.?)\s*([0-9]+(?:\.[0-9]+)?)(?:$|[\s:：·\-—_\.]+(.*))$").unwrap()
    });
    if let Some(c) = re_en.captures(s) {
        if let Some(n) = normalize_arabic_number_exact(c.get(1)?.as_str()) {
            return Some(ParsedUnifiedTitle {
                volume_prefix: None,
                number: Some(n),
                title: clean_rest_chapter_title(c.get(2).map(|m| m.as_str())),
            });
        }
    }

    None
}

fn is_four_digit_year(num_str: &str) -> bool {
    !num_str.contains('.')
        && num_str
            .parse::<u32>()
            .map(|v| (1900..=2100).contains(&v))
            .unwrap_or(false)
}

fn starts_with_unsafe_measure(rest: &str) -> bool {
    static RE_MEASURE: OnceLock<Regex> = OnceLock::new();
    let re = RE_MEASURE.get_or_init(|| {
        Regex::new(
            r"^(?:小时|分钟|公里|千米|厘米|毫米|公斤|年|月|日|天|秒|岁|米|斤|克|吨|元|块|万|亿|%|％)(?:$|的|前|后|内|里|中|来|多|余|左右|以上|以下)",
        )
        .unwrap()
    });
    re.is_match(rest)
}

fn parse_inner_numeric_prefix(rest: &str) -> Option<ParsedUnifiedTitle> {
    if let Some(explicit) = parse_explicit_marker_only(rest) {
        return Some(explicit);
    }
    static RE_INNER_SPACE: OnceLock<Regex> = OnceLock::new();
    static RE_INNER_PUNCT: OnceLock<Regex> = OnceLock::new();
    if let Some(c) = RE_INNER_PUNCT
        .get_or_init(|| Regex::new(r"^([0-9]{1,5}(?:\.[0-9]+)?)\s*[\.、:：\-—_]+\s*(.+)$").unwrap())
        .captures(rest)
    {
        let raw_n = c.get(1)?.as_str();
        let tail = c.get(2)?.as_str().trim();
        let n = normalize_arabic_number_exact(raw_n)?;
        if !tail.is_empty() && !(is_four_digit_year(&n) && tail.starts_with('年')) {
            return Some(ParsedUnifiedTitle {
                volume_prefix: None,
                number: Some(n),
                title: tail.to_string(),
            });
        }
    }
    if let Some(c) = RE_INNER_SPACE
        .get_or_init(|| Regex::new(r"^([0-9]{1,5}(?:\.[0-9]+)?)\s+(.+)$").unwrap())
        .captures(rest)
    {
        let raw_n = c.get(1)?.as_str();
        let tail = c.get(2)?.as_str().trim();
        let n = normalize_arabic_number_exact(raw_n)?;
        if !tail.is_empty()
            && !(is_four_digit_year(&n) && tail.starts_with('年'))
            && (raw_n.starts_with('0') || !starts_with_unsafe_measure(tail))
        {
            return Some(ParsedUnifiedTitle {
                volume_prefix: None,
                number: Some(n),
                title: tail.to_string(),
            });
        }
    }
    None
}

fn parse_unified_chapter_title(raw: &str) -> ParsedUnifiedTitle {
    static RE_PURE: OnceLock<Regex> = OnceLock::new();
    static RE_PUNCT: OnceLock<Regex> = OnceLock::new();
    static RE_SPACE: OnceLock<Regex> = OnceLock::new();

    let s = raw.trim();
    if s.is_empty() {
        return ParsedUnifiedTitle {
            volume_prefix: None,
            number: None,
            title: String::new(),
        };
    }

    if let Some(explicit) = parse_explicit_marker_only(s) {
        return explicit;
    }

    let re_pure = RE_PURE.get_or_init(|| Regex::new(r"^([0-9]+(?:\.[0-9]+)?)$").unwrap());
    if let Some(c) = re_pure.captures(s) {
        if let Some(n) = normalize_arabic_number_exact(c.get(1).unwrap().as_str()) {
            return ParsedUnifiedTitle {
                volume_prefix: None,
                number: Some(n),
                title: String::new(),
            };
        }
    }

    let re_punct = RE_PUNCT
        .get_or_init(|| Regex::new(r"^([0-9]{1,5}(?:\.[0-9]+)?)\s*[\.、:：\-—_]+\s*(.+)$").unwrap());
    if let Some(c) = re_punct.captures(s) {
        let raw_num = c.get(1).unwrap().as_str();
        let rest = c.get(2).unwrap().as_str().trim();
        if let Some(n) = normalize_arabic_number_exact(raw_num) {
            if !rest.is_empty() {
                if !raw_num.starts_with('0') && is_four_digit_year(&n) && rest.starts_with('年') {
                    return ParsedUnifiedTitle {
                        volume_prefix: None,
                        number: None,
                        title: s.to_string(),
                    };
                }
                if let Some(nested) = parse_explicit_marker_only(rest) {
                    if nested.number.as_deref() == Some(n.as_str()) || raw_num.starts_with('0') {
                        return nested;
                    }
                }
                // Unwrap outer zero-padded disk sorting prefix when inner title already starts with its real chapter number
                // e.g. `051 - 411 百鸟朝凤新年会` -> `411 百鸟朝凤新年会`
                if raw_num.starts_with('0') {
                    if let Some(inner) = parse_inner_numeric_prefix(rest) {
                        return inner;
                    }
                }
                return ParsedUnifiedTitle {
                    volume_prefix: None,
                    number: Some(n),
                    title: rest.to_string(),
                };
            }
        }
    }

    let re_space =
        RE_SPACE.get_or_init(|| Regex::new(r"^([0-9]{1,5}(?:\.[0-9]+)?)\s+(.+)$").unwrap());
    if let Some(c) = re_space.captures(s) {
        let raw_num = c.get(1).unwrap().as_str();
        let rest = c.get(2).unwrap().as_str().trim();
        if let Some(n) = normalize_arabic_number_exact(raw_num) {
            if !rest.is_empty() {
                if !raw_num.starts_with('0')
                    && ((is_four_digit_year(&n) && rest.starts_with('年'))
                        || starts_with_unsafe_measure(rest))
                {
                    return ParsedUnifiedTitle {
                        volume_prefix: None,
                        number: None,
                        title: s.to_string(),
                    };
                }
                if let Some(nested) = parse_explicit_marker_only(rest) {
                    if nested.number.as_deref() == Some(n.as_str()) || raw_num.starts_with('0') {
                        return nested;
                    }
                }
                return ParsedUnifiedTitle {
                    volume_prefix: None,
                    number: Some(n),
                    title: rest.to_string(),
                };
            }
        }
    }

    ParsedUnifiedTitle {
        volume_prefix: None,
        number: None,
        title: s.to_string(),
    }
}

pub(crate) fn normalize_unified_chapter_title(raw: &str) -> String {
    parse_unified_chapter_title(raw).format()
}

fn xml_safe_escape(input: &str) -> String {
    xml_escape(&strip_invalid_xml_chars(input))
}

fn generate_uuid_v4() -> String {
    let mut b = [0u8; 16];
    rand::thread_rng().fill_bytes(&mut b);
    b[6] = (b[6] & 0x0F) | 0x40;
    b[8] = (b[8] & 0x3F) | 0x80;
    format!(
        "{:02x}{:02x}{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}{:02x}{:02x}{:02x}{:02x}",
        b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13],
        b[14], b[15]
    )
}

/// Pure-Rust UTC ISO-8601 timestamp (`YYYY-MM-DDTHH:MM:SSZ`) without extra crates.
fn current_utc_iso8601() -> String {
    let secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);
    let days = secs.div_euclid(86_400);
    let sec_of_day = secs.rem_euclid(86_400);
    let hour = sec_of_day / 3600;
    let minute = (sec_of_day % 3600) / 60;
    let second = sec_of_day % 60;

    // Howard Hinnant civil_from_days algorithm
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if m <= 2 { y + 1 } else { y };

    format!(
        "{:04}-{:02}-{:02}T{:02}:{:02}:{:02}Z",
        year, m, d, hour, minute, second
    )
}

fn make_work_temp_dir(prefix: &str) -> Result<TempDirGuard> {
    let mut rnd = [0u8; 4];
    rand::thread_rng().fill_bytes(&mut rnd);
    let hex: String = rnd.iter().map(|b| format!("{:02x}", b)).collect();
    let dir = std::env::temp_dir().join(format!("{}_{}_{}", prefix, now_ms(), hex));
    fs::create_dir_all(&dir)?;
    Ok(TempDirGuard(dir))
}

fn unique_file_path(dir: &Path, stem: &str, ext: &str) -> PathBuf {
    let first = dir.join(format!("{}.{}", stem, ext));
    if !first.exists() {
        return first;
    }
    for i in 2..10000 {
        let next = dir.join(format!("{} ({}).{}", stem, i, ext));
        if !next.exists() {
            return next;
        }
    }
    dir.join(format!("{}_{}.{}", stem, now_ms(), ext))
}

fn copy_dir_recursive(src: &Path, dst: &Path) -> Result<()> {
    fs::create_dir_all(dst)?;
    for entry in fs::read_dir(src)?.flatten() {
        let p = entry.path();
        let target = dst.join(entry.file_name());
        if p.is_dir() {
            copy_dir_recursive(&p, &target)?;
        } else if p.is_file() {
            fs::copy(&p, &target)?;
        }
    }
    Ok(())
}

fn decode_text_with_label(bytes: &[u8]) -> (String, String) {
    if bytes.starts_with(&[0xEF, 0xBB, 0xBF]) {
        return (
            String::from_utf8_lossy(&bytes[3..]).into_owned(),
            "UTF-8 (BOM)".to_string(),
        );
    }
    if bytes.starts_with(&[0xFF, 0xFE]) {
        let (cow, _, _) = UTF_16LE.decode(&bytes[2..]);
        return (cow.into_owned(), "UTF-16 LE".to_string());
    }
    if bytes.starts_with(&[0xFE, 0xFF]) {
        let (cow, _, _) = UTF_16BE.decode(&bytes[2..]);
        return (cow.into_owned(), "UTF-16 BE".to_string());
    }
    if let Ok(utf8) = std::str::from_utf8(bytes) {
        return (utf8.to_string(), "UTF-8".to_string());
    }
    let (cow, _, _) = GB18030.decode(bytes);
    (cow.into_owned(), "GB18030 / GBK".to_string())
}

fn decode_zip_entry_name(raw: &[u8]) -> String {
    if let Ok(s) = std::str::from_utf8(raw) {
        return s.to_string();
    }
    let (cow, _, _) = GB18030.decode(raw);
    cow.into_owned()
}

fn normalize_archive_segments(raw_name: &str) -> Option<Vec<String>> {
    let norm = raw_name.replace('\\', "/");
    let mut segs = Vec::new();
    for part in norm.split('/') {
        let p = part.trim();
        if p.is_empty() || p == "." {
            continue;
        }
        if p == ".." || is_hidden_or_junk(p) {
            return None;
        }
        segs.push(p.to_string());
    }
    if segs.is_empty() {
        None
    } else {
        Some(segs)
    }
}

fn is_series_cover_filename(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    matches!(
        lower.as_str(),
        "cover.jpg"
            | "cover.jpeg"
            | "cover.png"
            | "cover.webp"
            | "cover.avif"
            | "folder.jpg"
            | "folder.jpeg"
            | "folder.png"
            | "folder.webp"
            | "folder.avif"
            | "poster.jpg"
            | "poster.jpeg"
            | "poster.png"
            | "poster.webp"
            | "poster.avif"
    )
}

/// Decodes a local image file for Flutter preview (automatically decodes AVIF to lossless BMP).
pub fn decode_preview_image_file(abs_path: &str) -> Result<Vec<u8>> {
    let raw = fs::read(abs_path)?;
    if raw.is_empty() {
        return Err(anyhow!("图片文件为空"));
    }
    decode_avif_to_bmp_if_needed(raw)
}

// ---------------------------------------------------------------------------
// PART 1: Novel Organizer (TXT / Markdown -> Standard EPUB 3 + EPUB 2 NCX)
// ---------------------------------------------------------------------------

#[derive(Clone)]
enum EpubBlock {
    Text(String),
    Heading(String),
    Quote(String),
    Divider,
    Image { src: String, alt: String },
    InlineImageBytes {
        bytes: Vec<u8>,
        ext: &'static str,
        mime: &'static str,
        alt: String,
    },
}

#[derive(Clone)]
struct ParsedChapter {
    title: String,
    blocks: Vec<EpubBlock>,
    char_count: u32,
    paragraph_count: u32,
}

#[derive(Default)]
struct InferredNovelMeta {
    title: String,
    author: String,
    description: String,
    tags: Vec<String>,
    cover_path: Option<String>,
}

fn preset_regex_pattern(preset: &str) -> Option<&'static str> {
    match preset {
        "auto" => Some(
            r"^(?:(?:正文\s*)?(?:第[零〇一二三四五六七八九十百千万两0-9]{1,8}[卷部篇集]\s*)?第[零〇一二三四五六七八九十百千万两0-9]{1,8}[章节回卷集部篇话节](?:[\s：:·\-—\u{3000}].*)?|(?:序[章言幕]?|引子|楔子|前言|后记|尾声|终章|完结感言|番外)(?:[\s：:·\-—\u{3000}].*)?|(?i:(?:Chapter|Part|Episode)\s+[0-9IVXLC]+(?:[\s：:·\-—].*)?)|(?i:(?:Prologue|Epilogue|Interlude)(?:[\s：:·\-—].*)?))$",
        ),
        "cn_strict" => Some(
            r"^(?:正文\s*)?第[零〇一二三四五六七八九十百千万两0-9]{1,8}[章节回卷集部篇话节](?:[\s：:·\-—\u{3000}].*)?$",
        ),
        "numeric" => Some(
            r"^(?:[0-9]{1,4}[\.、:：\-\s\u{3000}]+.+|[【\[\(（][0-9零〇一二三四五六七八九十百千]{1,6}[】\]\)）].*)$",
        ),
        _ => None,
    }
}

fn infer_title_author_from_filename(stem: &str) -> (String, String) {
    static RE_BOOK_AUTHOR: OnceLock<Regex> = OnceLock::new();
    static RE_BRACKET_AUTHOR: OnceLock<Regex> = OnceLock::new();
    static RE_PAREN_AUTHOR: OnceLock<Regex> = OnceLock::new();
    static RE_DASH_AUTHOR: OnceLock<Regex> = OnceLock::new();

    let s = stem.trim();
    // 1. 《书名》作者：某某  OR  书名 作者：某某
    let re1 = RE_BOOK_AUTHOR.get_or_init(|| {
        Regex::new(r"^[《「\[]?([^》」\]\s][^》」\]]*?)[》」\]]?\s*(?:作者|著者|by|BY)[：:\s]+(.+?)$")
            .unwrap()
    });
    if let Some(c) = re1.captures(s) {
        let t = c.get(1).map(|m| m.as_str().trim()).unwrap_or("");
        let a = c.get(2).map(|m| m.as_str().trim()).unwrap_or("");
        if !t.is_empty() && !a.is_empty() {
            return (t.to_string(), a.to_string());
        }
    }

    // 2. [作者] 书名  or  【作者】书名
    let re2 = RE_BRACKET_AUTHOR
        .get_or_init(|| Regex::new(r"^[\[【]([^\]】]{1,24})[\]】]\s*(.+)$").unwrap());
    if let Some(c) = re2.captures(s) {
        let a = c.get(1).map(|m| m.as_str().trim()).unwrap_or("");
        let t = c
            .get(2)
            .map(|m| m.as_str().trim().trim_matches(|ch| ch == '《' || ch == '》'))
            .unwrap_or("");
        if !t.is_empty() && !a.is_empty() {
            return (t.to_string(), a.to_string());
        }
    }

    // 3. 书名(作者) / 书名（作者）
    let re3 = RE_PAREN_AUTHOR
        .get_or_init(|| Regex::new(r"^(.+?)\s*[\(（]([^\)）]{1,24})[\)）]$").unwrap());
    if let Some(c) = re3.captures(s) {
        let t = c.get(1).map(|m| m.as_str().trim()).unwrap_or("");
        let a = c.get(2).map(|m| m.as_str().trim()).unwrap_or("");
        let lower_a = a.to_ascii_lowercase();
        let is_edition_tag = matches!(
            lower_a.as_str(),
            "精校" | "精校版" | "校对版" | "完结" | "全本" | "全集" | "txt" | "完整版" | "无删减"
        );
        if !t.is_empty() && !a.is_empty() && !is_edition_tag {
            return (t.to_string(), a.to_string());
        }
    }

    // 4. 书名 - 作者 (only when separated with spaces around dash)
    let re4 = RE_DASH_AUTHOR.get_or_init(|| Regex::new(r"^(.+?)\s+[-—_]\s+(.+?)$").unwrap());
    if let Some(c) = re4.captures(s) {
        let t = c.get(1).map(|m| m.as_str().trim()).unwrap_or("");
        let a = c.get(2).map(|m| m.as_str().trim()).unwrap_or("");
        if !t.is_empty() && !a.is_empty() && a.chars().count() <= 24 {
            return (t.to_string(), a.to_string());
        }
    }

    let cleaned = s
        .trim_matches(|ch| ch == '《' || ch == '》')
        .trim()
        .to_string();
    (
        if cleaned.is_empty() {
            "未命名图书".to_string()
        } else {
            cleaned
        },
        String::new(),
    )
}

fn sniff_txt_header_meta(text: &str, meta: &mut InferredNovelMeta) {
    let mut lines_iter = text.lines().take(36).peekable();
    let mut in_synopsis = false;
    let mut synopsis_buf: Vec<String> = Vec::new();
    let auto_re = Regex::new(preset_regex_pattern("auto").unwrap()).unwrap();

    while let Some(raw) = lines_iter.next() {
        let t = raw.trim().trim_start_matches('\u{3000}').trim();
        if t.is_empty() {
            if in_synopsis && !synopsis_buf.is_empty() {
                in_synopsis = false;
            }
            continue;
        }
        if t.chars().count() <= 55 && auto_re.is_match(t) {
            break;
        }

        if let Some(rest) = strip_cn_label(t, &["书名", "作品名", "作品", "小说名", "Title"]) {
            in_synopsis = false;
            let cleaned = rest.trim_matches(|c| c == '《' || c == '》').trim();
            if !cleaned.is_empty() && cleaned.chars().count() <= 60 {
                meta.title = cleaned.to_string();
            }
            continue;
        }
        if let Some(rest) = strip_cn_label(t, &["作者", "著者", "原著", "Author", "By"]) {
            in_synopsis = false;
            if !rest.is_empty() && rest.chars().count() <= 40 {
                meta.author = rest.to_string();
            }
            continue;
        }
        if let Some(rest) = strip_cn_label(t, &["标签", "类型", "分类", "Tags", "Genre"]) {
            in_synopsis = false;
            for part in rest.split(|c| matches!(c, ',' | '，' | ';' | '；' | '/' | '|' | '、' | ' '))
            {
                let clean = part.trim();
                if !clean.is_empty()
                    && clean.chars().count() <= 16
                    && !meta.tags.iter().any(|x| x == clean)
                    && meta.tags.len() < 8
                {
                    meta.tags.push(clean.to_string());
                }
            }
            continue;
        }
        if let Some(rest) = strip_cn_label(
            t,
            &["内容简介", "作品简介", "简介", "文案", "内容提要", "Summary", "Description"],
        ) {
            in_synopsis = true;
            if !rest.is_empty() {
                synopsis_buf.push(rest.to_string());
            }
            continue;
        }

        if in_synopsis {
            if synopsis_buf.len() < 8 {
                synopsis_buf.push(t.to_string());
            } else {
                in_synopsis = false;
            }
        }
    }

    if meta.description.is_empty() && !synopsis_buf.is_empty() {
        meta.description = synopsis_buf.join("\n");
    }
}

fn strip_cn_label<'a>(line: &'a str, labels: &[&str]) -> Option<&'a str> {
    for lbl in labels {
        if let Some(rest) = line.strip_prefix(lbl) {
            let trimmed = rest.trim_start();
            if let Some(val) = trimmed
                .strip_prefix('：')
                .or_else(|| trimmed.strip_prefix(':'))
            {
                return Some(val.trim());
            }
        }
    }
    None
}

fn unquote_yaml(s: &str) -> String {
    let t = s.trim();
    if t.len() >= 2
        && ((t.starts_with('"') && t.ends_with('"')) || (t.starts_with('\'') && t.ends_with('\'')))
    {
        t[1..t.len() - 1].to_string()
    } else {
        t.to_string()
    }
}

fn clean_inline_md(s: &str) -> String {
    static RE_LINK: OnceLock<Regex> = OnceLock::new();
    static RE_BOLD: OnceLock<Regex> = OnceLock::new();
    static RE_ITALIC: OnceLock<Regex> = OnceLock::new();
    static RE_CODE: OnceLock<Regex> = OnceLock::new();

    let r_link = RE_LINK.get_or_init(|| Regex::new(r"\[([^\]]+)\]\([^)]+\)").unwrap());
    let r_bold = RE_BOLD.get_or_init(|| Regex::new(r"\*\*([^*]+)\*\*|__([^_]+)__").unwrap());
    let r_ital = RE_ITALIC.get_or_init(|| Regex::new(r"\*([^*\s][^*]*?)\*").unwrap());
    let r_code = RE_CODE.get_or_init(|| Regex::new(r"`([^`]+)`").unwrap());

    let out = r_link.replace_all(s, "$1");
    let out = r_bold.replace_all(&out, "$1$2");
    let out = r_ital.replace_all(&out, "$1");
    let out = r_code.replace_all(&out, "$1");
    out.trim().to_string()
}

fn clean_paragraph_line(raw: &str, strip_indent: bool) -> String {
    if strip_indent {
        raw.trim()
            .trim_start_matches(|c: char| c.is_whitespace() || c == '\u{3000}' || c == '\u{FEFF}')
            .trim_end()
            .to_string()
    } else {
        raw.trim_end().to_string()
    }
}

fn parse_markdown_source(
    text: &str,
    meta: &mut InferredNovelMeta,
    strip_indent: bool,
) -> Vec<ParsedChapter> {
    let lines: Vec<&str> = text.lines().collect();
    let mut body_start = 0usize;

    // Parse optional YAML front matter
    if lines.first().map(|l| l.trim()) == Some("---") {
        if let Some(end_rel) = lines[1..].iter().position(|l| l.trim() == "---") {
            let fm = &lines[1..1 + end_rel];
            body_start = end_rel + 2;
            let mut i = 0usize;
            while i < fm.len() {
                let raw = fm[i];
                if !raw.contains(':') || raw.trim_start().starts_with('#') {
                    i += 1;
                    continue;
                }
                let Some((k, v)) = raw.split_once(':') else {
                    i += 1;
                    continue;
                };
                let key = k.trim().to_ascii_lowercase();
                let val = v.trim();
                if matches!(val, "|" | ">" | "|-" | ">-" | "|+" | ">+") {
                    let mut buf = Vec::new();
                    i += 1;
                    while i < fm.len()
                        && (fm[i].starts_with(' ')
                            || fm[i].starts_with('\t')
                            || fm[i].trim().is_empty())
                    {
                        buf.push(fm[i].trim());
                        i += 1;
                    }
                    if matches!(key.as_str(), "description" | "summary" | "intro") {
                        meta.description = buf.join("\n").trim().to_string();
                    }
                    continue;
                }
                if key == "tags" && val.is_empty() {
                    i += 1;
                    while i < fm.len() {
                        let t = fm[i].trim();
                        if let Some(item) = t.strip_prefix("- ") {
                            let clean = unquote_yaml(item);
                            if !clean.is_empty() && !meta.tags.contains(&clean) {
                                meta.tags.push(clean);
                            }
                            i += 1;
                        } else if t.is_empty() {
                            i += 1;
                        } else {
                            break;
                        }
                    }
                    continue;
                }
                let clean_v = unquote_yaml(val);
                match key.as_str() {
                    "title" if !clean_v.is_empty() => meta.title = clean_v,
                    "author" | "creator" if !clean_v.is_empty() => meta.author = clean_v,
                    "description" | "summary" | "intro" if !clean_v.is_empty() => {
                        meta.description = clean_v;
                    }
                    "cover" if !clean_v.is_empty() => meta.cover_path = Some(clean_v),
                    "tags" => {
                        let raw_tags = val.trim().trim_start_matches('[').trim_end_matches(']');
                        for part in raw_tags.split(|c| matches!(c, ',' | '，' | ';' | '；')) {
                            let item = unquote_yaml(part);
                            if !item.is_empty() && !meta.tags.contains(&item) {
                                meta.tags.push(item);
                            }
                        }
                    }
                    _ => {}
                }
                i += 1;
            }
        }
    }

    let body = &lines[body_start..];
    let has_h1 = body
        .iter()
        .any(|l| l.trim().starts_with("# ") && !l.trim().starts_with("## "));
    let split_prefix = if has_h1 { "# " } else { "## " };

    static RE_SUBHEADING: OnceLock<Regex> = OnceLock::new();
    static RE_MD_IMG: OnceLock<Regex> = OnceLock::new();
    let re_sub = RE_SUBHEADING.get_or_init(|| Regex::new(r"^#{2,4}\s+(.+)$").unwrap());
    let re_img = RE_MD_IMG.get_or_init(|| Regex::new(r"^!\[([^\]]*)\]\((.+)\)$").unwrap());

    let mut chapters: Vec<ParsedChapter> = Vec::new();
    let mut cur_title = "正文".to_string();
    let mut cur_blocks: Vec<EpubBlock> = Vec::new();
    let mut cur_chars = 0u32;
    let mut cur_paras = 0u32;
    let mut in_code = false;

    for raw in body {
        let t = raw.trim();
        if t.starts_with("```") {
            in_code = !in_code;
            continue;
        }
        if t.is_empty() {
            continue;
        }
        if !in_code {
            if let Some(rest) = t.strip_prefix(split_prefix) {
                if !rest.starts_with('#') {
                    let next_title = clean_inline_md(rest.trim_end_matches('#').trim());
                    if !cur_blocks.is_empty() {
                        chapters.push(ParsedChapter {
                            title: cur_title,
                            blocks: std::mem::take(&mut cur_blocks),
                            char_count: cur_chars,
                            paragraph_count: cur_paras,
                        });
                        cur_chars = 0;
                        cur_paras = 0;
                    }
                    cur_title = if next_title.is_empty() {
                        format!("{}", chapters.len() + 1)
                    } else {
                        normalize_unified_chapter_title(&next_title)
                    };
                    continue;
                }
            }
            if let Some(c) = re_sub.captures(t) {
                let sub = clean_inline_md(c.get(1).map(|m| m.as_str()).unwrap_or(""));
                if !sub.is_empty() {
                    cur_chars = cur_chars.saturating_add(sub.chars().count() as u32);
                    cur_blocks.push(EpubBlock::Heading(sub));
                }
                continue;
            }
            if matches!(t, "---" | "***" | "___" | "* * *" | "- - -") {
                cur_blocks.push(EpubBlock::Divider);
                continue;
            }
            if let Some(c) = re_img.captures(t) {
                let alt = c.get(1).map(|m| m.as_str().trim()).unwrap_or("").to_string();
                let src = c
                    .get(2)
                    .map(|m| m.as_str().trim().trim_matches(|ch| ch == '<' || ch == '>'))
                    .unwrap_or("")
                    .to_string();
                if !src.is_empty() && !src.starts_with("http://") && !src.starts_with("https://") {
                    cur_blocks.push(EpubBlock::Image { src, alt });
                }
                continue;
            }
            if let Some(q_raw) = t.strip_prefix('>') {
                let q = clean_inline_md(q_raw.trim_start_matches('>').trim());
                if !q.is_empty() {
                    cur_chars = cur_chars.saturating_add(q.chars().count() as u32);
                    cur_paras += 1;
                    cur_blocks.push(EpubBlock::Quote(q));
                }
                continue;
            }
        }
        let cleaned = clean_inline_md(&clean_paragraph_line(raw, strip_indent));
        if !cleaned.is_empty() {
            cur_chars = cur_chars.saturating_add(cleaned.chars().count() as u32);
            cur_paras += 1;
            cur_blocks.push(EpubBlock::Text(cleaned));
        }
    }

    if !cur_blocks.is_empty() || chapters.is_empty() {
        chapters.push(ParsedChapter {
            title: cur_title,
            blocks: cur_blocks,
            char_count: cur_chars,
            paragraph_count: cur_paras,
        });
    }

    chapters
}

fn split_text_by_chunks(text: &str, strip_indent: bool, target_chars: u32) -> Vec<ParsedChapter> {
    let mut chapters = Vec::new();
    let mut cur_blocks = Vec::new();
    let mut cur_chars = 0u32;
    let mut cur_paras = 0u32;

    for raw in text.lines() {
        let p = clean_paragraph_line(raw, strip_indent);
        if p.trim().is_empty() {
            continue;
        }
        let c = p.chars().count() as u32;
        if cur_chars > 0 && cur_chars.saturating_add(c) > target_chars {
            let idx = chapters.len() + 1;
            chapters.push(ParsedChapter {
                title: format!("{}", idx),
                blocks: std::mem::take(&mut cur_blocks),
                char_count: cur_chars,
                paragraph_count: cur_paras,
            });
            cur_chars = 0;
            cur_paras = 0;
        }
        cur_chars = cur_chars.saturating_add(c);
        cur_paras += 1;
        cur_blocks.push(EpubBlock::Text(p));
    }

    if !cur_blocks.is_empty() || chapters.is_empty() {
        let idx = chapters.len() + 1;
        chapters.push(ParsedChapter {
            title: format!("{}", idx),
            blocks: cur_blocks,
            char_count: cur_chars,
            paragraph_count: cur_paras,
        });
    }
    chapters
}

fn parse_txt_with_regex(
    text: &str,
    re: &Regex,
    max_heading_len: usize,
    strip_indent: bool,
) -> Vec<ParsedChapter> {
    let mut chapters: Vec<ParsedChapter> = Vec::new();
    let mut cur_title = "前言".to_string();
    let mut cur_blocks: Vec<EpubBlock> = Vec::new();
    let mut cur_chars = 0u32;
    let mut cur_paras = 0u32;

    for raw in text.lines() {
        let trimmed = raw
            .trim()
            .trim_start_matches(|c: char| c == '\u{3000}' || c == '\u{FEFF}')
            .trim();
        if trimmed.is_empty() {
            continue;
        }
        if trimmed.chars().count() <= max_heading_len && re.is_match(trimmed) {
            if !cur_blocks.is_empty() {
                chapters.push(ParsedChapter {
                    title: cur_title,
                    blocks: std::mem::take(&mut cur_blocks),
                    char_count: cur_chars,
                    paragraph_count: cur_paras,
                });
                cur_chars = 0;
                cur_paras = 0;
            }
            cur_title = normalize_unified_chapter_title(trimmed);
            continue;
        }
        let line = clean_paragraph_line(raw, strip_indent);
        if !line.trim().is_empty() {
            cur_chars = cur_chars.saturating_add(line.chars().count() as u32);
            cur_paras += 1;
            cur_blocks.push(EpubBlock::Text(line));
        }
    }

    if !cur_blocks.is_empty() || chapters.is_empty() {
        if chapters.is_empty() && cur_title == "前言" {
            cur_title = "正文".to_string();
        }
        chapters.push(ParsedChapter {
            title: cur_title,
            blocks: cur_blocks,
            char_count: cur_chars,
            paragraph_count: cur_paras,
        });
    }

    chapters
}

fn load_novel_source_bytes(source_path: &str) -> Result<(Vec<u8>, bool, String)> {
    if vault::is_vault_uri(source_path) {
        let bytes = vault::read_vault_blob_bytes(source_path)?;
        return Ok((bytes, false, "隐私空间原稿".to_string()));
    }
    let path = Path::new(source_path);
    if !path.is_file() {
        return Err(anyhow!("未找到原稿文件: {}", source_path));
    }
    let ext = path
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    let is_md = matches!(ext.as_str(), "md" | "markdown");
    let stem = path
        .file_stem()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_else(|| "未命名图书".to_string());
    let bytes = fs::read(path)?;
    Ok((bytes, is_md, stem))
}

struct ParsedNovelOutput {
    detected_encoding: String,
    is_markdown: bool,
    meta: InferredNovelMeta,
    regex_error: Option<String>,
    chapters: Vec<ParsedChapter>,
}

fn parse_novel_for_epub(
    source_path: &str,
    rule_preset: &str,
    custom_regex: Option<&str>,
    max_heading_len: u32,
    strip_indent: bool,
) -> Result<ParsedNovelOutput> {
    let (bytes, is_md_file, stem) = load_novel_source_bytes(source_path)?;
    let (text, detected_encoding) = decode_text_with_label(&bytes);

    let (title_guess, author_guess) = infer_title_author_from_filename(&stem);
    let mut meta = InferredNovelMeta {
        title: title_guess,
        author: author_guess,
        ..Default::default()
    };

    if !vault::is_vault_uri(source_path) {
        meta.cover_path = find_sibling_cover(Path::new(source_path));
    }

    let effective_preset = if rule_preset.trim().is_empty() {
        if is_md_file {
            "markdown"
        } else {
            "auto"
        }
    } else if rule_preset == "auto" && is_md_file {
        "markdown"
    } else {
        rule_preset
    };

    let mut regex_error: Option<String> = None;
    let max_len = (max_heading_len as usize).clamp(12, 160);

    let chapters = match effective_preset {
        "markdown" => parse_markdown_source(&text, &mut meta, strip_indent),
        "chunk" => {
            sniff_txt_header_meta(&text, &mut meta);
            split_text_by_chunks(&text, strip_indent, 5_000)
        }
        "custom" => {
            sniff_txt_header_meta(&text, &mut meta);
            let pat = custom_regex.unwrap_or("").trim();
            if pat.is_empty() {
                regex_error = Some("请输入自定义正则表达式".to_string());
                let fallback = Regex::new(preset_regex_pattern("auto").unwrap()).unwrap();
                parse_txt_with_regex(&text, &fallback, max_len, strip_indent)
            } else {
                match Regex::new(pat) {
                    Ok(re) => parse_txt_with_regex(&text, &re, max_len, strip_indent),
                    Err(e) => {
                        regex_error = Some(format!("正则语法错误：{}", e));
                        let fallback = Regex::new(preset_regex_pattern("auto").unwrap()).unwrap();
                        parse_txt_with_regex(&text, &fallback, max_len, strip_indent)
                    }
                }
            }
        }
        other => {
            sniff_txt_header_meta(&text, &mut meta);
            let pat = preset_regex_pattern(other)
                .unwrap_or_else(|| preset_regex_pattern("auto").unwrap());
            let re = Regex::new(pat).unwrap();
            parse_txt_with_regex(&text, &re, max_len, strip_indent)
        }
    };

    // Resolve relative cover path from Markdown front-matter against source file's directory
    if let Some(ref raw_cov) = meta.cover_path.clone() {
        if !vault::is_vault_uri(source_path) {
            let cp = Path::new(raw_cov);
            if !cp.is_absolute() {
                if let Some(parent) = Path::new(source_path).parent() {
                    let resolved = parent.join(cp);
                    if resolved.is_file() {
                        meta.cover_path = Some(resolved.to_string_lossy().to_string());
                    } else {
                        meta.cover_path = None;
                    }
                }
            } else if !cp.is_file() {
                meta.cover_path = None;
            }
        }
    }

    Ok(ParsedNovelOutput {
        detected_encoding,
        is_markdown: is_md_file || effective_preset == "markdown",
        meta,
        regex_error,
        chapters,
    })
}

fn chapter_excerpt(blocks: &[EpubBlock]) -> String {
    let mut out = String::new();
    for b in blocks {
        let piece = match b {
            EpubBlock::Text(s) | EpubBlock::Quote(s) | EpubBlock::Heading(s) => s.as_str(),
            _ => continue,
        };
        if !out.is_empty() {
            out.push(' ');
        }
        out.push_str(piece.trim());
        if out.chars().count() >= 150 {
            break;
        }
    }
    let chars: Vec<char> = out.chars().collect();
    if chars.len() > 140 {
        format!("{}…", chars[..140].iter().collect::<String>())
    } else {
        out
    }
}

pub fn preview_epub_organize(
    source_path: &str,
    rule_preset: &str,
    custom_regex: Option<String>,
    max_heading_len: u32,
    strip_indent: bool,
) -> Result<EpubOrganizePreview> {
    let parsed = parse_novel_for_epub(
        source_path,
        rule_preset,
        custom_regex.as_deref(),
        max_heading_len,
        strip_indent,
    )?;

    let total_chars: u64 = parsed.chapters.iter().map(|c| c.char_count as u64).sum();
    let chapters: Vec<EpubPreviewChapter> = parsed
        .chapters
        .iter()
        .enumerate()
        .map(|(i, c)| EpubPreviewChapter {
            index: i as u32,
            title: c.title.clone(),
            char_count: c.char_count,
            paragraph_count: c.paragraph_count,
            excerpt: chapter_excerpt(&c.blocks),
        })
        .collect();

    let cover_preview_bytes = parsed
        .meta
        .cover_path
        .as_deref()
        .and_then(|p| decode_preview_image_file(p).ok());

    Ok(EpubOrganizePreview {
        source_path: source_path.to_string(),
        detected_encoding: parsed.detected_encoding,
        is_markdown: parsed.is_markdown,
        total_chars,
        inferred_title: parsed.meta.title,
        inferred_author: parsed.meta.author,
        inferred_description: parsed.meta.description,
        inferred_tags: parsed.meta.tags,
        inferred_cover_path: parsed.meta.cover_path,
        cover_preview_bytes,
        regex_error: parsed.regex_error,
        chapters,
    })
}

fn load_inline_image_bytes(src: &str, base_dir: Option<&Path>) -> Option<(Vec<u8>, &'static str, &'static str)> {
    let s = src.trim();
    if s.is_empty() {
        return None;
    }
    if let Some((head, b64)) = s.strip_prefix("data:").and_then(|r| r.split_once(";base64,")) {
        let compact: String = b64.chars().filter(|c| !c.is_whitespace()).collect();
        let data = base64::engine::general_purpose::STANDARD
            .decode(compact)
            .ok()?;
        let hint = head.split('/').nth(1);
        let (ext, mime) = detect_image_format(&data, hint);
        return Some((data, ext, mime));
    }
    let p = Path::new(s);
    let resolved = if p.is_absolute() {
        p.to_path_buf()
    } else {
        base_dir?.join(p)
    };
    if !resolved.is_file() {
        return None;
    }
    let data = fs::read(&resolved).ok()?;
    let hint = resolved.extension().and_then(|e| e.to_str());
    let (ext, mime) = detect_image_format(&data, hint);
    Some((data, ext, mime))
}

struct EpubDeliverySpec<'a> {
    title: String,
    author: String,
    description: String,
    tags: Vec<String>,
    language: String,
    cover_path: Option<&'a str>,
    cover_bytes: Option<&'a [u8]>,
    cover_ext: Option<&'a str>,
    base_dir: Option<&'a Path>,
    output_mode: &'a str,
    library_root: &'a str,
    export_dir: Option<&'a str>,
    overwrite_target_path: Option<&'a str>,
    overwrite_vault_novel_id: Option<&'a str>,
}

fn write_standard_epub_and_deliver(
    active_chapters: &[ParsedChapter],
    spec: EpubDeliverySpec<'_>,
) -> Result<EpubBuildResult> {
    if active_chapters.is_empty() {
        return Err(anyhow!("至少需要保留一个正文章节才能生成 EPUB"));
    }

    let title = if spec.title.trim().is_empty() {
        "未命名图书".to_string()
    } else {
        spec.title.trim().to_string()
    };
    let author = if spec.author.trim().is_empty() {
        "未知作者".to_string()
    } else {
        spec.author.trim().to_string()
    };
    let language = if spec.language.trim().is_empty() {
        "zh-CN".to_string()
    } else {
        spec.language.trim().to_string()
    };
    let tags: Vec<String> = spec
        .tags
        .iter()
        .map(|t| t.trim().to_string())
        .filter(|t| !t.is_empty())
        .take(8)
        .collect();

    let mut description = spec.description.trim().to_string();
    if description.is_empty() {
        description = chapter_excerpt(&active_chapters[0].blocks);
    }

    // Collect cover image + inline images
    // (id, href, mime, raw_bytes, is_cover)
    let mut images: Vec<(String, String, &'static str, Vec<u8>, bool)> = Vec::new();
    if let Some(bytes) = spec.cover_bytes.filter(|b| !b.is_empty()) {
        let (ext, mime) = detect_image_format(bytes, spec.cover_ext);
        images.push((
            "cover-img".to_string(),
            format!("images/cover.{}", ext),
            mime,
            bytes.to_vec(),
            true,
        ));
    } else if let Some(cov_path) = spec.cover_path.filter(|s| !s.trim().is_empty()) {
        let p = Path::new(cov_path);
        if p.is_file() {
            if let Ok(bytes) = fs::read(p) {
                if !bytes.is_empty() {
                    let hint = p.extension().and_then(|e| e.to_str());
                    let (ext, mime) = detect_image_format(&bytes, hint);
                    images.push((
                        "cover-img".to_string(),
                        format!("images/cover.{}", ext),
                        mime,
                        bytes,
                        true,
                    ));
                }
            }
        }
    }

    let mut img_counter = 0usize;
    let mut chapters_xhtml: Vec<(String, String, String, String)> =
        Vec::with_capacity(active_chapters.len());
    let mut total_chars = 0u64;

    for (i, ch) in active_chapters.iter().enumerate() {
        let ch_idx = i + 1;
        let ch_id = format!("ch{:04}", ch_idx);
        let ch_href = format!("text/{}.xhtml", ch_id);
        let ch_title = if ch.title.trim().is_empty() {
            format!("{}", ch_idx)
        } else {
            ch.title.trim().to_string()
        };
        total_chars += ch.char_count as u64;

        let mut body_parts = vec![format!(
            "  <h1 class=\"chapter-title\">{}</h1>",
            xml_safe_escape(&ch_title)
        )];
        for b in &ch.blocks {
            match b {
                EpubBlock::Heading(h) => {
                    body_parts.push(format!(
                        "  <h2 class=\"section-title\">{}</h2>",
                        xml_safe_escape(h)
                    ));
                }
                EpubBlock::Quote(q) => {
                    body_parts.push(format!(
                        "  <blockquote><p>{}</p></blockquote>",
                        xml_safe_escape(q)
                    ));
                }
                EpubBlock::Divider => {
                    body_parts.push("  <hr class=\"scene-divider\"/>".to_string());
                }
                EpubBlock::Image { src, alt } => {
                    if let Some((ibytes, iext, imime)) =
                        load_inline_image_bytes(src, spec.base_dir)
                    {
                        img_counter += 1;
                        let iid = format!("img{:04}", img_counter);
                        let ihref = format!("images/{}.{}", iid, iext);
                        let alt_txt = if alt.is_empty() {
                            iid.as_str()
                        } else {
                            alt.as_str()
                        };
                        let cap = if alt.is_empty() {
                            String::new()
                        } else {
                            format!("<figcaption>{}</figcaption>", xml_safe_escape(alt))
                        };
                        body_parts.push(format!(
                            "  <figure class=\"illustration\"><img src=\"../{}\" alt=\"{}\"/>{}</figure>",
                            ihref,
                            xml_safe_escape(alt_txt),
                            cap
                        ));
                        images.push((iid, ihref, imime, ibytes, false));
                    }
                }
                EpubBlock::InlineImageBytes {
                    bytes,
                    ext,
                    mime,
                    alt,
                } => {
                    if !bytes.is_empty() {
                        img_counter += 1;
                        let iid = format!("img{:04}", img_counter);
                        let ihref = format!("images/{}.{}", iid, ext);
                        let alt_txt = if alt.is_empty() {
                            iid.as_str()
                        } else {
                            alt.as_str()
                        };
                        let cap = if alt.is_empty() {
                            String::new()
                        } else {
                            format!("<figcaption>{}</figcaption>", xml_safe_escape(alt))
                        };
                        body_parts.push(format!(
                            "  <figure class=\"illustration\"><img src=\"../{}\" alt=\"{}\"/>{}</figure>",
                            ihref,
                            xml_safe_escape(alt_txt),
                            cap
                        ));
                        images.push((iid, ihref, mime, bytes.clone(), false));
                    }
                }
                EpubBlock::Text(t) => {
                    body_parts.push(format!("  <p>{}</p>", xml_safe_escape(t)));
                }
            }
        }

        let xhtml = format!(
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n\
<!DOCTYPE html>\n\
<html xmlns=\"http://www.w3.org/1999/xhtml\" xml:lang=\"{lang}\">\n\
<head>\n\
  <meta charset=\"UTF-8\"/>\n\
  <title>{title}</title>\n\
  <link rel=\"stylesheet\" type=\"text/css\" href=\"../style.css\"/>\n\
</head>\n\
<body>\n\
{body}\n\
</body>\n\
</html>\n",
            lang = xml_safe_escape(&language),
            title = xml_safe_escape(&ch_title),
            body = body_parts.join("\n"),
        );
        chapters_xhtml.push((ch_id, ch_href, ch_title, xhtml));
    }

    let book_uuid = format!("urn:uuid:{}", generate_uuid_v4());
    let modified_iso = current_utc_iso8601();

    let mut meta_lines = vec![
        format!(
            "    <dc:identifier id=\"uid\">{}</dc:identifier>",
            xml_safe_escape(&book_uuid)
        ),
        format!("    <dc:title>{}</dc:title>", xml_safe_escape(&title)),
        format!("    <dc:creator>{}</dc:creator>", xml_safe_escape(&author)),
        format!(
            "    <dc:language>{}</dc:language>",
            xml_safe_escape(&language)
        ),
        format!(
            "    <meta property=\"dcterms:modified\">{}</meta>",
            modified_iso
        ),
    ];
    if !description.is_empty() {
        meta_lines.push(format!(
            "    <dc:description>{}</dc:description>",
            xml_safe_escape(&description)
        ));
    }
    for tag in &tags {
        meta_lines.push(format!(
            "    <dc:subject>{}</dc:subject>",
            xml_safe_escape(tag)
        ));
    }
    if images.iter().any(|(_, _, _, _, is_cov)| *is_cov) {
        meta_lines.push("    <meta name=\"cover\" content=\"cover-img\"/>".to_string());
    }

    let mut manifest_lines = vec![
        "    <item id=\"nav\" href=\"nav.xhtml\" media-type=\"application/xhtml+xml\" properties=\"nav\"/>".to_string(),
        "    <item id=\"ncx\" href=\"toc.ncx\" media-type=\"application/x-dtbncx+xml\"/>".to_string(),
        "    <item id=\"css\" href=\"style.css\" media-type=\"text/css\"/>".to_string(),
    ];
    for (iid, ihref, imime, _, is_cov) in &images {
        let props = if *is_cov {
            " properties=\"cover-image\""
        } else {
            ""
        };
        manifest_lines.push(format!(
            "    <item id=\"{}\" href=\"{}\" media-type=\"{}\"{}/>",
            iid, ihref, imime, props
        ));
    }
    for (ch_id, ch_href, _, _) in &chapters_xhtml {
        manifest_lines.push(format!(
            "    <item id=\"{}\" href=\"{}\" media-type=\"application/xhtml+xml\"/>",
            ch_id, ch_href
        ));
    }
    let spine_lines: Vec<String> = chapters_xhtml
        .iter()
        .map(|(ch_id, _, _, _)| format!("    <itemref idref=\"{}\"/>", ch_id))
        .collect();

    let opf_xml = format!(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n\
<package xmlns=\"http://www.idpf.org/2007/opf\" version=\"3.0\" unique-identifier=\"uid\">\n\
  <metadata xmlns:dc=\"http://purl.org/dc/elements/1.1/\">\n\
{meta}\n\
  </metadata>\n\
  <manifest>\n\
{manifest}\n\
  </manifest>\n\
  <spine toc=\"ncx\">\n\
{spine}\n\
  </spine>\n\
</package>\n",
        meta = meta_lines.join("\n"),
        manifest = manifest_lines.join("\n"),
        spine = spine_lines.join("\n"),
    );

    let nav_items: Vec<String> = chapters_xhtml
        .iter()
        .map(|(_, href, ch_t, _)| {
            format!(
                "      <li><a href=\"{}\">{}</a></li>",
                href,
                xml_safe_escape(ch_t)
            )
        })
        .collect();
    let nav_xhtml = format!(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n\
<!DOCTYPE html>\n\
<html xmlns=\"http://www.w3.org/1999/xhtml\" xmlns:epub=\"http://www.idpf.org/2007/ops\" xml:lang=\"{lang}\">\n\
<head>\n\
  <meta charset=\"UTF-8\"/>\n\
  <title>{title} - 目录</title>\n\
  <link rel=\"stylesheet\" type=\"text/css\" href=\"style.css\"/>\n\
</head>\n\
<body>\n\
  <nav epub:type=\"toc\" id=\"toc\">\n\
    <h1>目录</h1>\n\
    <ol>\n\
{items}\n\
    </ol>\n\
  </nav>\n\
</body>\n\
</html>\n",
        lang = xml_safe_escape(&language),
        title = xml_safe_escape(&title),
        items = nav_items.join("\n"),
    );

    let nav_points: Vec<String> = chapters_xhtml
        .iter()
        .enumerate()
        .map(|(i, (_, href, ch_t, _))| {
            let n = i + 1;
            format!(
                "    <navPoint id=\"navPoint-{n}\" playOrder=\"{n}\">\n\
      <navLabel><text>{title}</text></navLabel>\n\
      <content src=\"{href}\"/>\n\
    </navPoint>",
                n = n,
                title = xml_safe_escape(ch_t),
                href = href,
            )
        })
        .collect();
    let toc_ncx = format!(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n\
<ncx xmlns=\"http://www.daisy.org/z3986/2005/ncx/\" version=\"2005-1\">\n\
  <head>\n\
    <meta name=\"dtb:uid\" content=\"{uid}\"/>\n\
    <meta name=\"dtb:depth\" content=\"1\"/>\n\
    <meta name=\"dtb:totalPageCount\" content=\"0\"/>\n\
    <meta name=\"dtb:maxPageNumber\" content=\"0\"/>\n\
  </head>\n\
  <docTitle><text>{title}</text></docTitle>\n\
  <navMap>\n\
{points}\n\
  </navMap>\n\
</ncx>\n",
        uid = xml_safe_escape(&book_uuid),
        title = xml_safe_escape(&title),
        points = nav_points.join("\n"),
    );

    let container_xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n\
<container version=\"1.0\" xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\">\n\
  <rootfiles>\n\
    <rootfile full-path=\"OEBPS/content.opf\" media-type=\"application/oebps-package+xml\"/>\n\
  </rootfiles>\n\
</container>\n";

    let work = make_work_temp_dir("aio_epub_build")?;
    let safe_stem = sanitize_fs_name(&title, "未命名图书");
    let staged_epub = work.0.join(format!("{}.epub", safe_stem));
    {
        let out_file = File::create(&staged_epub)?;
        let mut z = ZipWriter::new(out_file);
        let stored = SimpleFileOptions::default().compression_method(CompressionMethod::Stored);
        let deflated = SimpleFileOptions::default().compression_method(CompressionMethod::Deflated);

        // 1. First entry MUST be uncompressed mimetype
        z.start_file("mimetype", stored)?;
        z.write_all(b"application/epub+zip")?;

        // 2. Container & package metadata
        z.start_file("META-INF/container.xml", deflated)?;
        z.write_all(container_xml.as_bytes())?;

        z.start_file("OEBPS/content.opf", deflated)?;
        z.write_all(opf_xml.as_bytes())?;

        z.start_file("OEBPS/nav.xhtml", deflated)?;
        z.write_all(nav_xhtml.as_bytes())?;

        z.start_file("OEBPS/toc.ncx", deflated)?;
        z.write_all(toc_ncx.as_bytes())?;

        z.start_file("OEBPS/style.css", deflated)?;
        z.write_all(DEFAULT_EPUB_CSS.as_bytes())?;

        // 3. Cover & inline images (STORED)
        for (_, ihref, _, ibytes, _) in &images {
            z.start_file(format!("OEBPS/{}", ihref), stored)?;
            z.write_all(ibytes)?;
        }

        // 4. Chapters
        for (_, ch_href, _, xhtml) in &chapters_xhtml {
            z.start_file(format!("OEBPS/{}", ch_href), deflated)?;
            z.write_all(xhtml.as_bytes())?;
        }
        z.finish()?;
    }

    let size_bytes = fs::metadata(&staged_epub)?.len();
    let has_cover = images.iter().any(|(_, _, _, _, is_cov)| *is_cov);
    let mode = spec.output_mode.trim();
    let wants_library = mode == "library" || mode == "library_and_export";
    let wants_vault = mode == "vault" || mode == "vault_and_export";
    let wants_overwrite = mode == "overwrite" || mode == "overwrite_and_export";
    let wants_export = mode == "export"
        || mode == "library_and_export"
        || mode == "vault_and_export"
        || mode == "overwrite_and_export";

    if !wants_library && !wants_vault && !wants_overwrite && !wants_export {
        return Err(anyhow!("无效的输出模式: {}", mode));
    }

    let mut output_paths: Vec<String> = Vec::new();
    let mut imported_to_vault = false;

    if wants_export {
        let exp_dir_raw = spec
            .export_dir
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| anyhow!("请先选择导出目标目录"))?;
        let exp_dir = Path::new(exp_dir_raw);
        fs::create_dir_all(exp_dir)?;
        let dest = unique_file_path(exp_dir, &safe_stem, "epub");
        let tmp = dest.with_file_name(format!(".{}.aio_tmp_{}", safe_stem, now_ms()));
        fs::copy(&staged_epub, &tmp)?;
        atomic_replace_file(&tmp, &dest)?;
        output_paths.push(dest.to_string_lossy().to_string());
    }

    if wants_overwrite {
        if let Some(vid) = spec
            .overwrite_vault_novel_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            if !vault::is_unlocked() {
                return Err(anyhow!("隐私空间未解锁，无法更新原隐私图书"));
            }
            vault::replace_vault_epub_from_file(vid, &staged_epub, &title, &author, has_cover)?;
            imported_to_vault = true;
        } else if let Some(target_raw) = spec
            .overwrite_target_path
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            let dest = Path::new(target_raw);
            let tmp = dest.with_file_name(format!(".{}.aio_tmp_{}", safe_stem, now_ms()));
            fs::copy(&staged_epub, &tmp)?;
            atomic_replace_file(&tmp, dest)?;
            novel::invalidate_epub_cache(target_raw);
            output_paths.push(target_raw.to_string());
        } else {
            return Err(anyhow!("未指定要覆盖保存的原 EPUB 目标"));
        }
    }

    if wants_library {
        let lib_root = spec.library_root.trim();
        if lib_root.is_empty() {
            return Err(anyhow!("尚未设置本地媒体库目录"));
        }
        let novels_dir = Path::new(lib_root).join("Novels");
        fs::create_dir_all(&novels_dir)?;
        let dest = unique_file_path(&novels_dir, &safe_stem, "epub");
        let tmp = dest.with_file_name(format!(".{}.aio_tmp_{}", safe_stem, now_ms()));
        fs::copy(&staged_epub, &tmp)?;
        atomic_replace_file(&tmp, &dest)?;
        output_paths.push(dest.to_string_lossy().to_string());
    }

    if wants_vault {
        if !vault::is_unlocked() {
            return Err(anyhow!("隐私空间未解锁，无法加密导入"));
        }
        let sum = vault::import_paths_to_vault(
            &[staged_epub.to_string_lossy().to_string()],
            false,
        )?;
        if sum.imported_novels == 0 {
            return Err(anyhow!("加密导入隐私空间失败"));
        }
        imported_to_vault = true;
    }

    Ok(EpubBuildResult {
        output_paths,
        chapter_count: chapters_xhtml.len() as u32,
        total_chars,
        size_bytes,
        imported_to_vault,
    })
}

pub fn build_epub_from_source(req: EpubBuildRequest) -> Result<EpubBuildResult> {
    let parsed = parse_novel_for_epub(
        &req.source_path,
        &req.rule_preset,
        req.custom_regex.as_deref(),
        req.max_heading_len,
        req.strip_indent,
    )?;

    let excluded: HashSet<u32> = req.excluded_chapter_indices.iter().copied().collect();
    let title_overrides: HashMap<u32, String> = req
        .chapter_title_overrides
        .iter()
        .map(|o| (o.index, o.title.trim().to_string()))
        .collect();

    let mut active_chapters: Vec<ParsedChapter> = Vec::new();
    for (idx, mut ch) in parsed.chapters.into_iter().enumerate() {
        let idx_u32 = idx as u32;
        if excluded.contains(&idx_u32) {
            continue;
        }
        if let Some(over) = title_overrides.get(&idx_u32) {
            if !over.is_empty() {
                ch.title = over.clone();
            }
        }
        active_chapters.push(ch);
    }

    let title = if req.title.trim().is_empty() {
        parsed.meta.title.clone()
    } else {
        req.title.trim().to_string()
    };
    let base_dir = if vault::is_vault_uri(&req.source_path) {
        None
    } else {
        Path::new(&req.source_path).parent()
    };

    write_standard_epub_and_deliver(
        &active_chapters,
        EpubDeliverySpec {
            title,
            author: req.author,
            description: req.description,
            tags: req.tags,
            language: req.language,
            cover_path: req.cover_path.as_deref(),
            cover_bytes: req.cover_bytes.as_deref(),
            cover_ext: req.cover_ext.as_deref(),
            base_dir,
            output_mode: &req.output_mode,
            library_root: &req.library_root,
            export_dir: req.export_dir.as_deref(),
            overwrite_target_path: None,
            overwrite_vault_novel_id: None,
        },
    )
}

/// Normalizes text copied from web browsers (removes zero-width / soft-hyphen artifacts,
/// unifies CRLF/CR line endings, collapses noisy blank lines).
fn clean_web_copied_text(raw: &str) -> String {
    let unified = raw.replace("\r\n", "\n").replace('\r', "\n");
    let mut out = String::with_capacity(unified.len());
    for ch in unified.chars() {
        if matches!(
            ch,
            '\u{200B}' | '\u{200C}' | '\u{200D}' | '\u{FEFF}' | '\u{00AD}' | '\u{2060}'
        ) {
            continue;
        }
        if ch == '\u{00A0}' {
            out.push(' ');
        } else {
            out.push(ch);
        }
    }
    out
}

fn looks_like_standalone_heading(line: &str) -> bool {
    let t = line.trim();
    let len = t.chars().count();
    if len == 0 || len > 42 {
        return false;
    }
    let auto_re = Regex::new(preset_regex_pattern("auto").unwrap()).unwrap();
    if auto_re.is_match(t) {
        return true;
    }
    // Reject obvious dialogue / full prose sentences ending with terminal punctuation
    let ends_sentence = t.ends_with('。')
        || t.ends_with('！')
        || t.ends_with('？')
        || t.ends_with('”')
        || t.ends_with('」')
        || t.ends_with('…')
        || t.ends_with('，')
        || t.ends_with(',')
        || t.ends_with('.')
        || t.ends_with(';')
        || t.ends_with('；');
    let starts_dialogue = t.starts_with('“') || t.starts_with('「') || t.starts_with('"');
    !ends_sentence && !starts_dialogue && len <= 30
}

fn blocks_to_plain_body(blocks: &[EpubBlock]) -> String {
    let mut lines: Vec<String> = Vec::with_capacity(blocks.len());
    for b in blocks {
        match b {
            EpubBlock::Text(s) | EpubBlock::Quote(s) | EpubBlock::Heading(s) => {
                if !s.trim().is_empty() {
                    lines.push(s.clone());
                }
            }
            EpubBlock::Divider => lines.push("---".to_string()),
            EpubBlock::Image { .. } | EpubBlock::InlineImageBytes { .. } => {}
        }
    }
    lines.join("\n\n")
}

/// Parses clipboard / web-copied raw text into clean editable chapters.
/// - `rule_preset == "single_chapter"`: treats the whole clipboard snippet as 1 chapter,
///   automatically pulling line 1 as chapter title if it looks like a heading.
/// - Any other preset (`"auto"`, `"cn_strict"`, `"numeric"`, `"markdown"`, `"chunk"`, `"custom"`):
///   runs the exact same chapter-splitting engine as file imports.
pub fn parse_pasted_novel_text(
    raw_text: &str,
    rule_preset: &str,
    custom_regex: Option<&str>,
    max_heading_len: u32,
    strip_indent: bool,
) -> Result<PastedNovelParseResult> {
    let cleaned = clean_web_copied_text(raw_text);
    if cleaned.trim().is_empty() {
        return Err(anyhow!("剪贴板或粘贴内容为空"));
    }

    let mut meta = InferredNovelMeta::default();
    let preset = rule_preset.trim();

    if preset == "single_chapter" {
        let mut lines: Vec<String> = cleaned
            .lines()
            .map(|l| clean_paragraph_line(l, strip_indent))
            .filter(|l| !l.trim().is_empty())
            .collect();
        if lines.is_empty() {
            return Err(anyhow!("粘贴内容为空"));
        }
        let mut ch_title = String::new();
        if lines.len() >= 2 && looks_like_standalone_heading(&lines[0]) {
            ch_title = lines.remove(0);
            // Strip accidental duplicate title copied twice on consecutive lines
            if lines
                .first()
                .map(|first| first.trim() == ch_title.trim())
                .unwrap_or(false)
            {
                lines.remove(0);
            }
        }
        let char_count: u32 = lines.iter().map(|l| l.chars().count() as u32).sum();
        let paragraph_count = lines.len() as u32;
        let body = lines.join("\n\n");
        return Ok(PastedNovelParseResult {
            inferred_title: meta.title,
            inferred_author: meta.author,
            inferred_description: meta.description,
            inferred_tags: meta.tags,
            regex_error: None,
            chapters: vec![PastedNovelChapter {
                title: ch_title,
                body,
                char_count,
                paragraph_count,
            }],
        });
    }

    let max_len = (max_heading_len as usize).clamp(12, 160);
    let mut regex_error: Option<String> = None;

    let mut parsed_chapters = match preset {
        "markdown" => parse_markdown_source(&cleaned, &mut meta, strip_indent),
        "chunk" => {
            sniff_txt_header_meta(&cleaned, &mut meta);
            split_text_by_chunks(&cleaned, strip_indent, 5_000)
        }
        "custom" => {
            sniff_txt_header_meta(&cleaned, &mut meta);
            let pat = custom_regex.unwrap_or("").trim();
            if pat.is_empty() {
                regex_error = Some("请输入自定义正则表达式".to_string());
                let fallback = Regex::new(preset_regex_pattern("auto").unwrap()).unwrap();
                parse_txt_with_regex(&cleaned, &fallback, max_len, strip_indent)
            } else {
                match Regex::new(pat) {
                    Ok(re) => parse_txt_with_regex(&cleaned, &re, max_len, strip_indent),
                    Err(e) => {
                        regex_error = Some(format!("正则语法错误：{}", e));
                        let fallback = Regex::new(preset_regex_pattern("auto").unwrap()).unwrap();
                        parse_txt_with_regex(&cleaned, &fallback, max_len, strip_indent)
                    }
                }
            }
        }
        other => {
            sniff_txt_header_meta(&cleaned, &mut meta);
            let pat = preset_regex_pattern(other)
                .unwrap_or_else(|| preset_regex_pattern("auto").unwrap());
            let re = Regex::new(pat).unwrap();
            parse_txt_with_regex(&cleaned, &re, max_len, strip_indent)
        }
    };

    // If a pasted single short story had no explicit "第一章" heading, extract a clean short first-line title
    if parsed_chapters.len() == 1
        && matches!(parsed_chapters[0].title.as_str(), "正文" | "前言")
        && parsed_chapters[0].blocks.len() >= 2
    {
        if let EpubBlock::Text(first_line) = &parsed_chapters[0].blocks[0] {
            if looks_like_standalone_heading(first_line) {
                let heading = normalize_unified_chapter_title(first_line);
                let removed_chars = heading.chars().count() as u32;
                parsed_chapters[0].blocks.remove(0);
                parsed_chapters[0].title = heading.clone();
                parsed_chapters[0].char_count =
                    parsed_chapters[0].char_count.saturating_sub(removed_chars);
                parsed_chapters[0].paragraph_count =
                    parsed_chapters[0].paragraph_count.saturating_sub(1);
                if meta.title.is_empty() {
                    meta.title = heading;
                }
            }
        }
    }

    let chapters: Vec<PastedNovelChapter> = parsed_chapters
        .into_iter()
        .map(|ch| PastedNovelChapter {
            title: ch.title,
            body: blocks_to_plain_body(&ch.blocks),
            char_count: ch.char_count,
            paragraph_count: ch.paragraph_count,
        })
        .collect();

    Ok(PastedNovelParseResult {
        inferred_title: meta.title,
        inferred_author: meta.author,
        inferred_description: meta.description,
        inferred_tags: meta.tags,
        regex_error,
        chapters,
    })
}

/// Opens an existing `.epub` (local disk OR `aiov://` Vault URI) and extracts its metadata,
/// cover preview, and every chapter for bidirectional editing / chapter appending.
pub fn inspect_existing_epub(epub_path: &str) -> Result<ExistingEpubInspectResult> {
    let trimmed = epub_path.trim();
    if trimmed.is_empty() {
        return Err(anyhow!("EPUB 路径为空"));
    }
    if !vault::is_vault_uri(trimmed) && !Path::new(trimmed).is_file() {
        return Err(anyhow!("未找到 EPUB 文件: {}", trimmed));
    }

    let toc = novel::get_toc(trimmed, "epub")?;
    let raw_cover = novel::get_novel_cover_bytes(trimmed, "epub", None).ok().flatten();
    let has_cover = raw_cover.as_ref().map(|b| !b.is_empty()).unwrap_or(false);
    let cover_preview_bytes = raw_cover.and_then(|b| decode_avif_to_bmp_if_needed(b).ok());

    let mut chapters: Vec<ExistingEpubChapter> = Vec::with_capacity(toc.chapters.len());
    let mut total_chars = 0u64;

    for meta in &toc.chapters {
        if let Ok(ch) = novel::get_chapter(trimmed, "epub", meta.index) {
            let mut text_lines: Vec<String> = Vec::new();
            let mut has_images = false;
            let mut ch_chars = 0u32;
            let mut para_count = 0u32;

            for b in &ch.blocks {
                match b.kind.as_str() {
                    "image" => has_images = true,
                    "divider" => text_lines.push("---".to_string()),
                    _ => {
                        let t = b.value.trim();
                        if !t.is_empty() {
                            ch_chars = ch_chars.saturating_add(t.chars().count() as u32);
                            para_count += 1;
                            text_lines.push(t.to_string());
                        }
                    }
                }
            }
            total_chars += ch_chars as u64;
            let ch_title = if !meta.title.trim().is_empty() {
                normalize_unified_chapter_title(meta.title.trim())
            } else if !ch.title.trim().is_empty() {
                normalize_unified_chapter_title(ch.title.trim())
            } else {
                format!("{}", meta.index + 1)
            };
            chapters.push(ExistingEpubChapter {
                source_index: meta.index,
                title: ch_title,
                body: text_lines.join("\n\n"),
                char_count: ch_chars,
                paragraph_count: para_count,
                has_images,
            });
        }
    }

    if chapters.is_empty() {
        return Err(anyhow!("该 EPUB 中未找到可编辑的正文章节"));
    }

    let fallback_title = if !toc.title.trim().is_empty() {
        toc.title.trim().to_string()
    } else if !vault::is_vault_uri(trimmed) {
        Path::new(trimmed)
            .file_stem()
            .map(|s| s.to_string_lossy().to_string())
            .unwrap_or_else(|| "未命名图书".to_string())
    } else {
        "未命名图书".to_string()
    };

    Ok(ExistingEpubInspectResult {
        source_path: trimmed.to_string(),
        title: fallback_title,
        author: toc.author,
        description: toc.description,
        tags: toc.tags,
        has_cover,
        cover_preview_bytes,
        total_chars,
        chapters,
    })
}

/// Decodes a `.txt` / `.md` file and splits it into editable chapters for appending into an open EPUB.
pub fn parse_novel_file_to_chapters(
    source_path: &str,
    rule_preset: &str,
    custom_regex: Option<&str>,
    max_heading_len: u32,
    strip_indent: bool,
) -> Result<PastedNovelParseResult> {
    let parsed = parse_novel_for_epub(
        source_path,
        rule_preset,
        custom_regex,
        max_heading_len,
        strip_indent,
    )?;
    let chapters = parsed
        .chapters
        .into_iter()
        .map(|ch| PastedNovelChapter {
            title: ch.title,
            body: blocks_to_plain_body(&ch.blocks),
            char_count: ch.char_count,
            paragraph_count: ch.paragraph_count,
        })
        .collect();
    Ok(PastedNovelParseResult {
        inferred_title: parsed.meta.title,
        inferred_author: parsed.meta.author,
        inferred_description: parsed.meta.description,
        inferred_tags: parsed.meta.tags,
        regex_error: parsed.regex_error,
        chapters,
    })
}

/// Builds a standard dual-compatible EPUB 3 directly from manually curated / stitched / edited chapters.
/// Preserves untouched chapters' original illustrations & structure when editing an existing `.epub`.
pub fn build_epub_from_chapters(req: EpubChaptersBuildRequest) -> Result<EpubBuildResult> {
    let src_epub_opt = req
        .source_epub_path
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());

    let mut parsed_chapters: Vec<ParsedChapter> = Vec::with_capacity(req.chapters.len());
    for (idx, raw_ch) in req.chapters.iter().enumerate() {
        let ch_title = if raw_ch.title.trim().is_empty() {
            format!("{}", idx + 1)
        } else {
            raw_ch.title.trim().to_string()
        };

        if !raw_ch.body_modified {
            if let (Some(src_epub), Some(src_idx)) = (src_epub_opt, raw_ch.source_epub_chapter_index)
            {
                if let Ok(orig) = novel::get_chapter(src_epub, "epub", src_idx) {
                    let mut blocks: Vec<EpubBlock> = Vec::with_capacity(orig.blocks.len());
                    let mut char_count = 0u32;
                    let mut paragraph_count = 0u32;

                    for b in orig.blocks {
                        match b.kind.as_str() {
                            "heading" => {
                                let v = b.value.trim().to_string();
                                if !v.is_empty() {
                                    char_count = char_count.saturating_add(v.chars().count() as u32);
                                    blocks.push(EpubBlock::Heading(v));
                                }
                            }
                            "quote" => {
                                let v = b.value.trim().to_string();
                                if !v.is_empty() {
                                    char_count = char_count.saturating_add(v.chars().count() as u32);
                                    paragraph_count += 1;
                                    blocks.push(EpubBlock::Quote(v));
                                }
                            }
                            "divider" => blocks.push(EpubBlock::Divider),
                            "image" => {
                                if let Ok(Some(img_bytes)) =
                                    novel::get_novel_image_bytes(src_epub, "epub", &b.value)
                                {
                                    if !img_bytes.is_empty() {
                                        let hint = Path::new(&b.value)
                                            .extension()
                                            .and_then(|e| e.to_str());
                                        let (ext, mime) = detect_image_format(&img_bytes, hint);
                                        blocks.push(EpubBlock::InlineImageBytes {
                                            bytes: img_bytes,
                                            ext,
                                            mime,
                                            alt: b.alt,
                                        });
                                    }
                                }
                            }
                            _ => {
                                let v = clean_paragraph_line(&b.value, req.strip_indent);
                                if !v.trim().is_empty() {
                                    char_count = char_count.saturating_add(v.chars().count() as u32);
                                    paragraph_count += 1;
                                    blocks.push(EpubBlock::Text(v));
                                }
                            }
                        }
                    }

                    if !blocks.is_empty() {
                        parsed_chapters.push(ParsedChapter {
                            title: ch_title,
                            blocks,
                            char_count,
                            paragraph_count,
                        });
                        continue;
                    }
                }
            }
        }

        let cleaned = clean_web_copied_text(&raw_ch.body);
        let mut blocks: Vec<EpubBlock> = Vec::new();
        let mut char_count = 0u32;
        let mut paragraph_count = 0u32;

        for line in cleaned.lines() {
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            if matches!(trimmed, "---" | "***" | "___" | "* * *" | "- - -") {
                blocks.push(EpubBlock::Divider);
                continue;
            }
            let p = clean_paragraph_line(line, req.strip_indent);
            if !p.trim().is_empty() {
                char_count = char_count.saturating_add(p.chars().count() as u32);
                paragraph_count += 1;
                blocks.push(EpubBlock::Text(p));
            }
        }
        if blocks.is_empty() {
            continue;
        }
        parsed_chapters.push(ParsedChapter {
            title: ch_title,
            blocks,
            char_count,
            paragraph_count,
        });
    }

    if parsed_chapters.is_empty() {
        return Err(anyhow!("请至少添加一个有正文的章节"));
    }

    let fallback_source_cover = if req.keep_source_cover
        && req.cover_bytes.as_ref().map(|b| b.is_empty()).unwrap_or(true)
        && req.cover_path.as_deref().map(str::trim).unwrap_or("").is_empty()
    {
        src_epub_opt
            .and_then(|ep| novel::get_novel_cover_bytes(ep, "epub", None).ok().flatten())
            .filter(|b| !b.is_empty())
    } else {
        None
    };

    let effective_cover_bytes = req
        .cover_bytes
        .as_deref()
        .filter(|b| !b.is_empty())
        .or(fallback_source_cover.as_deref());

    write_standard_epub_and_deliver(
        &parsed_chapters,
        EpubDeliverySpec {
            title: req.title,
            author: req.author,
            description: req.description,
            tags: req.tags,
            language: req.language,
            cover_path: req.cover_path.as_deref(),
            cover_bytes: effective_cover_bytes,
            cover_ext: req.cover_ext.as_deref(),
            base_dir: None,
            output_mode: &req.output_mode,
            library_root: &req.library_root,
            export_dir: req.export_dir.as_deref(),
            overwrite_target_path: req.overwrite_target_path.as_deref(),
            overwrite_vault_novel_id: req.overwrite_vault_novel_id.as_deref(),
        },
    )
}

// ---------------------------------------------------------------------------
// PART 2: Comic Organizer (Folders / ZIP / 7Z / CBZ -> Lossless CBZ + ComicInfo.xml)
// ---------------------------------------------------------------------------

#[derive(Default)]
struct ParsedComicInfo {
    series: String,
    author: String,
    summary: String,
    tags: Vec<String>,
    manga_rtl: bool,
    webtoon: bool,
}

fn parse_comic_info_xml(xml: &str) -> ParsedComicInfo {
    let mut info = ParsedComicInfo::default();
    let mut reader = Reader::from_str(xml);
    let mut buf = Vec::new();
    let mut current_tag = String::new();
    let mut writer = String::new();
    let mut penciller = String::new();

    loop {
        match reader.read_event_into(&mut buf) {
            Ok(Event::Start(e)) => {
                current_tag = String::from_utf8_lossy(e.local_name().as_ref())
                    .to_ascii_lowercase();
            }
            Ok(Event::Text(t)) => {
                let val = t.unescape().unwrap_or_default().trim().to_string();
                if val.is_empty() {
                    buf.clear();
                    continue;
                }
                match current_tag.as_str() {
                    "series" if info.series.is_empty() => info.series = val,
                    "writer" | "author" if writer.is_empty() => writer = val,
                    "penciller" | "artist" if penciller.is_empty() => penciller = val,
                    "summary" | "description" => {
                        if !info.summary.is_empty() {
                            info.summary.push('\n');
                        }
                        info.summary.push_str(&val);
                    }
                    "genre" | "tags" => {
                        for part in val.split(|c| matches!(c, ',' | '，' | ';' | '；')) {
                            let clean = part.trim().to_string();
                            if clean.is_empty() {
                                continue;
                            }
                            let low = clean.to_ascii_lowercase();
                            if low.contains("webtoon")
                                || low.contains("long strip")
                                || clean.contains("条漫")
                            {
                                info.webtoon = true;
                            } else if !info.tags.contains(&clean) && info.tags.len() < 8 {
                                info.tags.push(clean);
                            }
                        }
                    }
                    "manga" => {
                        let low = val.to_ascii_lowercase();
                        if low == "yes" || low == "yesandrighttoleft" || low == "rtl" {
                            info.manga_rtl = true;
                        }
                    }
                    "format" => {
                        let low = val.to_ascii_lowercase();
                        if low.contains("webtoon")
                            || low.contains("long strip")
                            || val.contains("条漫")
                        {
                            info.webtoon = true;
                        }
                    }
                    _ => {}
                }
            }
            Ok(Event::End(_)) => current_tag.clear(),
            Ok(Event::Eof) | Err(_) => break,
            _ => {}
        }
        buf.clear();
    }

    info.author = if !writer.is_empty() {
        writer
    } else {
        penciller
    };
    info
}

pub(crate) fn build_comic_info_xml_string(
    series: &str,
    chapter_title: Option<&str>,
    chapter_number: Option<&str>,
    author: &str,
    summary: &str,
    tags: &[String],
    page_count: u32,
    manga_rtl: bool,
    webtoon: bool,
) -> String {
    let mut xml = String::from(
        "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n\
<ComicInfo xmlns:xsi=\"http://www.w3.org/2001/XMLSchema-instance\" xmlns:xsd=\"http://www.w3.org/2001/XMLSchema\">\n",
    );
    if !series.trim().is_empty() {
        xml.push_str(&format!(
            "  <Series>{}</Series>\n",
            xml_safe_escape(series.trim())
        ));
    }
    if let Some(t) = chapter_title.map(str::trim).filter(|s| !s.is_empty()) {
        xml.push_str(&format!("  <Title>{}</Title>\n", xml_safe_escape(t)));
    }
    if let Some(n) = chapter_number.map(str::trim).filter(|s| !s.is_empty()) {
        xml.push_str(&format!("  <Number>{}</Number>\n", xml_safe_escape(n)));
    }
    if !author.trim().is_empty() {
        xml.push_str(&format!(
            "  <Writer>{}</Writer>\n",
            xml_safe_escape(author.trim())
        ));
    }
    if !summary.trim().is_empty() {
        xml.push_str(&format!(
            "  <Summary>{}</Summary>\n",
            xml_safe_escape(summary.trim())
        ));
    }
    let clean_tags: Vec<String> = tags
        .iter()
        .map(|t| t.trim().to_string())
        .filter(|t| !t.is_empty())
        .collect();
    if !clean_tags.is_empty() {
        let joined = xml_safe_escape(&clean_tags.join(", "));
        xml.push_str(&format!("  <Genre>{}</Genre>\n", joined));
        xml.push_str(&format!("  <Tags>{}</Tags>\n", joined));
    }
    if page_count > 0 {
        xml.push_str(&format!("  <PageCount>{}</PageCount>\n", page_count));
    }
    xml.push_str(if manga_rtl {
        "  <Manga>YesAndRightToLeft</Manga>\n"
    } else {
        "  <Manga>No</Manga>\n"
    });
    if webtoon {
        xml.push_str("  <Format>Webtoon</Format>\n");
    }
    xml.push_str("</ComicInfo>\n");
    xml
}

fn extract_chapter_number_hint(title: &str, fallback_seq: usize) -> String {
    let parsed = parse_unified_chapter_title(title);
    if let Some(n) = parsed.number {
        if !n.is_empty() {
            return n;
        }
    }
    static RE_CH: OnceLock<Regex> = OnceLock::new();
    let re_ch = RE_CH.get_or_init(|| {
        Regex::new(r"(?i)(?:ch(?:apter)?|vol(?:ume)?|ep(?:isode)?|issue|#)\s*\.?\s*([0-9]+(?:\.[0-9]+)?)")
            .unwrap()
    });
    if let Some(c) = re_ch.captures(title) {
        if let Some(m) = c.get(1) {
            return normalize_number_str(m.as_str());
        }
    }

    fallback_seq.to_string()
}

fn normalize_number_str(raw: &str) -> String {
    if let Some((int_p, frac_p)) = raw.split_once('.') {
        let int_trim = int_p.trim_start_matches('0');
        let frac_trim = frac_p.trim_end_matches('0');
        let int_s = if int_trim.is_empty() { "0" } else { int_trim };
        if frac_trim.is_empty() {
            int_s.to_string()
        } else {
            format!("{}.{}", int_s, frac_trim)
        }
    } else {
        let trimmed = raw.trim_start_matches('0');
        if trimmed.is_empty() {
            "0".to_string()
        } else {
            trimmed.to_string()
        }
    }
}

fn format_exts_summary(exts: &BTreeSet<String>) -> String {
    if exts.is_empty() {
        return "未知".to_string();
    }
    exts.iter()
        .map(|e| e.to_ascii_uppercase())
        .collect::<Vec<_>>()
        .join(", ")
}

fn scan_dir_images(dir: &Path) -> (Vec<PathBuf>, BTreeSet<String>, u64) {
    let mut non_cover: Vec<(String, PathBuf, String, u64)> = Vec::new();
    let mut all_imgs: Vec<(String, PathBuf, String, u64)> = Vec::new();

    for entry in WalkDir::new(dir)
        .into_iter()
        .filter_entry(|e| e.depth() == 0 || !is_hidden_or_junk(&e.file_name().to_string_lossy()))
        .flatten()
    {
        if !entry.file_type().is_file() {
            continue;
        }
        let p = entry.path();
        if !is_image_ext(p) {
            continue;
        }
        let rel = p
            .strip_prefix(dir)
            .unwrap_or(p)
            .to_string_lossy()
            .replace('\\', "/");
        let ext = p
            .extension()
            .and_then(|e| e.to_str())
            .unwrap_or("jpg")
            .to_ascii_lowercase();
        let sz = entry.metadata().map(|m| m.len()).unwrap_or(0);
        let fname = entry.file_name().to_string_lossy();
        all_imgs.push((rel.clone(), p.to_path_buf(), ext.clone(), sz));
        if !is_series_cover_filename(&fname) {
            non_cover.push((rel, p.to_path_buf(), ext, sz));
        }
    }

    let mut chosen = if !non_cover.is_empty() {
        non_cover
    } else {
        all_imgs
    };
    chosen.sort_by(|a, b| natural_cmp(&a.0, &b.0));

    let mut exts = BTreeSet::new();
    let mut total_bytes = 0u64;
    let paths: Vec<PathBuf> = chosen
        .into_iter()
        .map(|(_, p, ext, sz)| {
            exts.insert(ext);
            total_bytes += sz;
            p
        })
        .collect();
    (paths, exts, total_bytes)
}

fn parse_comic_info_chapter_fields(xml: &str) -> (Option<String>, Option<String>) {
    let mut reader = Reader::from_str(xml);
    reader.config_mut().trim_text(true);
    let mut buf = Vec::new();
    let mut cur_tag = String::new();
    let mut title: Option<String> = None;
    let mut number: Option<String> = None;

    loop {
        match reader.read_event_into(&mut buf) {
            Ok(Event::Start(e)) => {
                cur_tag = String::from_utf8_lossy(e.name().as_ref()).to_ascii_lowercase();
            }
            Ok(Event::Text(e)) => {
                if let Ok(t) = e.unescape() {
                    let v = t.trim().to_string();
                    if !v.is_empty() {
                        match cur_tag.as_str() {
                            "title" if title.is_none() => title = Some(v),
                            "number" if number.is_none() => number = Some(v),
                            _ => {}
                        }
                    }
                }
            }
            Ok(Event::End(_)) => cur_tag.clear(),
            Ok(Event::Eof) | Err(_) => break,
            _ => {}
        }
        buf.clear();
    }
    (title, number)
}

#[allow(clippy::type_complexity)]
fn inspect_single_zip_chapter(
    zip_path: &Path,
) -> Result<(
    u32,
    BTreeSet<String>,
    u64,
    Option<Vec<u8>>,
    Option<String>,
    Option<String>,
)> {
    let f = File::open(zip_path)?;
    let mut archive = ZipArchive::new(f)?;
    let mut img_names: Vec<(String, usize, String, u64)> = Vec::new();
    let mut comic_info_idx: Option<usize> = None;
    for i in 0..archive.len() {
        let entry = archive.by_index(i)?;
        if entry.is_dir() {
            continue;
        }
        let decoded = decode_zip_entry_name(entry.name_raw());
        let Some(segs) = normalize_archive_segments(&decoded) else {
            continue;
        };
        let leaf = segs.last().map(|s| s.as_str()).unwrap_or("");
        if leaf.eq_ignore_ascii_case("ComicInfo.xml") && comic_info_idx.is_none() {
            comic_info_idx = Some(i);
            continue;
        }
        if is_image_ext(Path::new(leaf)) {
            let ext = Path::new(leaf)
                .extension()
                .and_then(|e| e.to_str())
                .unwrap_or("jpg")
                .to_ascii_lowercase();
            img_names.push((segs.join("/"), i, ext, entry.size()));
        }
    }
    img_names.sort_by(|a, b| natural_cmp(&a.0, &b.0));
    let mut exts = BTreeSet::new();
    let mut total_sz = 0u64;
    for (_, _, e, sz) in &img_names {
        exts.insert(e.clone());
        total_sz += *sz;
    }
    let first_bytes = if let Some((_, first_idx, _, _)) = img_names.first() {
        archive.by_index(*first_idx).ok().and_then(|mut ent| {
            let mut buf = Vec::new();
            ent.read_to_end(&mut buf).ok()?;
            Some(buf)
        })
    } else {
        None
    };
    let (xml_title, xml_number) = if let Some(ci_idx) = comic_info_idx {
        archive
            .by_index(ci_idx)
            .ok()
            .and_then(|mut ent| {
                let mut raw = Vec::new();
                ent.read_to_end(&mut raw).ok()?;
                let s = decode_text_bytes(&raw);
                Some(parse_comic_info_chapter_fields(&s))
            })
            .unwrap_or((None, None))
    } else {
        (None, None)
    };
    Ok((
        img_names.len() as u32,
        exts,
        total_sz,
        first_bytes,
        xml_title,
        xml_number,
    ))
}

fn inspect_single_7z_chapter(path: &Path) -> Result<(u32, BTreeSet<String>, u64)> {
    let arch = sevenz_rust2::Archive::open(path)
        .map_err(|e| anyhow!("无法读取 7Z 压缩包目录: {}", e))?;
    let mut exts = BTreeSet::new();
    let mut pages = 0u32;
    let mut total_sz = 0u64;
    for ent in &arch.files {
        if ent.is_directory {
            continue;
        }
        let Some(segs) = normalize_archive_segments(&ent.name) else {
            continue;
        };
        let leaf = segs.last().map(|s| s.as_str()).unwrap_or("");
        if is_image_ext(Path::new(leaf)) {
            pages += 1;
            total_sz += ent.size;
            if let Some(ext) = Path::new(leaf).extension().and_then(|e| e.to_str()) {
                exts.insert(ext.to_ascii_lowercase());
            }
        }
    }
    Ok((pages, exts, total_sz))
}

/// Inspects a single directory, archive, or a multi-selection of folders/archives and returns
/// a live editable preview of series metadata, cover, and chapters.
pub fn inspect_comic_organize(source_paths: Vec<String>) -> Result<ComicOrganizePreview> {
    let valid_paths: Vec<PathBuf> = source_paths
        .iter()
        .map(|s| PathBuf::from(s.trim()))
        .filter(|p| p.exists())
        .collect();
    if valid_paths.is_empty() {
        return Err(anyhow!("未选择有效的漫画文件夹或压缩包"));
    }

    let mut meta = ParsedComicInfo::default();
    let mut inferred_title = String::new();
    let mut detected_cover_path: Option<String> = None;
    let mut detected_cover_label = String::new();
    let mut cover_preview_raw: Option<Vec<u8>> = None;
    let mut chapters: Vec<ComicOrganizeChapter> = Vec::new();

    if valid_paths.len() == 1 {
        let root = &valid_paths[0];
        if root.is_dir() {
            // Peel single wrapper subfolder if it only contains one directory and nothing else
            let effective = peel_single_dir_on_disk(root);
            inferred_title = effective
                .file_name()
                .map(|s| s.to_string_lossy().to_string())
                .unwrap_or_else(|| "未命名漫画".to_string());

            // Series-level ComicInfo.xml
            for xml_name in ["ComicInfo.xml", "comicinfo.xml"] {
                let xp = effective.join(xml_name);
                if xp.is_file() {
                    if let Ok(bytes) = fs::read(&xp) {
                        meta = parse_comic_info_xml(&decode_text_bytes(&bytes));
                    }
                    break;
                }
            }
            // Series-level cover.*
            if let Ok(rd) = fs::read_dir(&effective) {
                let mut files: Vec<PathBuf> = rd.flatten().map(|e| e.path()).collect();
                files.sort_by(|a, b| {
                    natural_cmp(
                        &a.file_name().unwrap_or_default().to_string_lossy(),
                        &b.file_name().unwrap_or_default().to_string_lossy(),
                    )
                });
                for p in files {
                    let name = p
                        .file_name()
                        .map(|n| n.to_string_lossy().to_string())
                        .unwrap_or_default();
                    if p.is_file() && is_series_cover_filename(&name) {
                        detected_cover_path = Some(p.to_string_lossy().to_string());
                        detected_cover_label = format!("已检测到 {}", name);
                        cover_preview_raw = fs::read(&p).ok();
                        break;
                    }
                }
            }

            // Collect children: subdirs & chapter archives
            let mut entries: Vec<PathBuf> = fs::read_dir(&effective)?
                .flatten()
                .map(|e| e.path())
                .filter(|p| {
                    let name = p
                        .file_name()
                        .map(|n| n.to_string_lossy().to_string())
                        .unwrap_or_default();
                    !is_hidden_or_junk(&name)
                })
                .collect();
            entries.sort_by(|a, b| {
                natural_cmp(
                    &a.file_name().unwrap_or_default().to_string_lossy(),
                    &b.file_name().unwrap_or_default().to_string_lossy(),
                )
            });

            for child in entries {
                let name = child
                    .file_name()
                    .map(|n| n.to_string_lossy().to_string())
                    .unwrap_or_default();
                if child.is_dir() {
                    // Check if child contains nested archives or direct images
                    let mut nested_arcs: Vec<PathBuf> = fs::read_dir(&child)
                        .ok()
                        .into_iter()
                        .flatten()
                        .flatten()
                        .map(|e| e.path())
                        .filter(|p| p.is_file() && is_importable_comic_archive_ext(p))
                        .collect();
                    if !nested_arcs.is_empty() {
                        nested_arcs.sort_by(|a, b| {
                            natural_cmp(
                                &a.file_name().unwrap_or_default().to_string_lossy(),
                                &b.file_name().unwrap_or_default().to_string_lossy(),
                            )
                        });
                        for arc in nested_arcs {
                            append_single_archive_chapter(
                                &arc,
                                &mut chapters,
                                &mut cover_preview_raw,
                            );
                        }
                    } else {
                        let (imgs, exts, sz) = scan_dir_images(&child);
                        if !imgs.is_empty() {
                            if cover_preview_raw.is_none() {
                                cover_preview_raw = fs::read(&imgs[0]).ok();
                            }
                            let seq = chapters.len() + 1;
                            let num = extract_chapter_number_hint(&name, seq);
                            let norm_title = normalize_unified_chapter_title(&name);
                            chapters.push(ComicOrganizeChapter {
                                id: format!("ch_{}", seq),
                                source_kind: "dir".to_string(),
                                source_path: child.to_string_lossy().to_string(),
                                inner_path: String::new(),
                                title: norm_title,
                                number_label: num,
                                page_count: imgs.len() as u32,
                                formats_summary: format_exts_summary(&exts),
                                size_bytes: sz,
                            });
                        }
                    }
                } else if child.is_file() && is_importable_comic_archive_ext(&child) {
                    append_single_archive_chapter(&child, &mut chapters, &mut cover_preview_raw);
                }
            }

            // Fallback: single-chapter flat directory with direct images
            if chapters.is_empty() {
                let (imgs, exts, sz) = scan_dir_images(&effective);
                if !imgs.is_empty() {
                    if cover_preview_raw.is_none() {
                        cover_preview_raw = fs::read(&imgs[0]).ok();
                    }
                    let num = extract_chapter_number_hint(&inferred_title, 1);
                    chapters.push(ComicOrganizeChapter {
                        id: "ch_1".to_string(),
                        source_kind: "dir".to_string(),
                        source_path: effective.to_string_lossy().to_string(),
                        inner_path: String::new(),
                        title: inferred_title.clone(),
                        number_label: num,
                        page_count: imgs.len() as u32,
                        formats_summary: format_exts_summary(&exts),
                        size_bytes: sz,
                    });
                }
            }
        } else if is_comic_archive_ext(root) {
            inspect_zip_bundle_source(
                root,
                &mut inferred_title,
                &mut meta,
                &mut detected_cover_path,
                &mut detected_cover_label,
                &mut cover_preview_raw,
                &mut chapters,
            )?;
        } else if is_7z_archive_ext(root) {
            inspect_7z_bundle_source(
                root,
                &mut inferred_title,
                &mut detected_cover_path,
                &mut detected_cover_label,
                &mut chapters,
            )?;
        } else {
            return Err(anyhow!("不支持的文件格式，请选择漫画文件夹或 .zip / .cbz / .7z"));
        }
    } else {
        // Multi-selection of folders and/or archives -> combine into one series in natural order
        let mut sorted = valid_paths;
        sorted.sort_by(|a, b| {
            natural_cmp(
                &a.file_name().unwrap_or_default().to_string_lossy(),
                &b.file_name().unwrap_or_default().to_string_lossy(),
            )
        });
        inferred_title = sorted[0]
            .parent()
            .and_then(|p| p.file_name())
            .map(|s| s.to_string_lossy().to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| "未命名漫画".to_string());

        for p in sorted {
            if p.is_dir() {
                let (imgs, exts, sz) = scan_dir_images(&p);
                if !imgs.is_empty() {
                    if cover_preview_raw.is_none() {
                        cover_preview_raw = fs::read(&imgs[0]).ok();
                    }
                    let name = p
                        .file_name()
                        .map(|s| s.to_string_lossy().to_string())
                        .unwrap_or_else(|| format!("{}", chapters.len() + 1));
                    let seq = chapters.len() + 1;
                    let num = extract_chapter_number_hint(&name, seq);
                    let norm_title = normalize_unified_chapter_title(&name);
                    chapters.push(ComicOrganizeChapter {
                        id: format!("ch_{}", seq),
                        source_kind: "dir".to_string(),
                        source_path: p.to_string_lossy().to_string(),
                        inner_path: String::new(),
                        title: norm_title,
                        number_label: num,
                        page_count: imgs.len() as u32,
                        formats_summary: format_exts_summary(&exts),
                        size_bytes: sz,
                    });
                }
            } else if p.is_file() && is_importable_comic_archive_ext(&p) {
                append_single_archive_chapter(&p, &mut chapters, &mut cover_preview_raw);
            }
        }
    }

    if chapters.is_empty() {
        return Err(anyhow!("未在所选内容中检测到任何漫画图片或章节"));
    }

    if !meta.series.is_empty() {
        inferred_title = meta.series.clone();
    }
    if detected_cover_label.is_empty() {
        detected_cover_label = "未检测到独立封面（打包时将默认取第 1 话首图）".to_string();
    }

    let cover_preview_bytes = cover_preview_raw.and_then(|raw| decode_avif_to_bmp_if_needed(raw).ok());
    let total_pages: u32 = chapters.iter().map(|c| c.page_count).sum();
    let total_size_bytes: u64 = chapters.iter().map(|c| c.size_bytes).sum();

    Ok(ComicOrganizePreview {
        source_paths,
        inferred_title,
        inferred_author: meta.author,
        inferred_description: meta.summary,
        inferred_tags: meta.tags,
        inferred_manga_rtl: meta.manga_rtl,
        inferred_webtoon: meta.webtoon,
        detected_cover_path,
        detected_cover_label,
        cover_preview_bytes,
        total_pages,
        total_size_bytes,
        chapters,
    })
}

fn peel_single_dir_on_disk(dir: &Path) -> PathBuf {
    let entries: Vec<PathBuf> = fs::read_dir(dir)
        .ok()
        .into_iter()
        .flatten()
        .flatten()
        .map(|e| e.path())
        .filter(|p| {
            let name = p
                .file_name()
                .map(|n| n.to_string_lossy().to_string())
                .unwrap_or_default();
            !is_hidden_or_junk(&name)
        })
        .collect();
    if entries.len() == 1 && entries[0].is_dir() {
        // Only peel if the single inner folder itself has subdirs/archives/cover (avoid peeling a 1-chapter series!)
        let inner = &entries[0];
        let inner_has_subdirs_or_archives = fs::read_dir(inner)
            .ok()
            .into_iter()
            .flatten()
            .flatten()
            .any(|e| {
                let p = e.path();
                let n = e.file_name().to_string_lossy().to_string();
                !is_hidden_or_junk(&n)
                    && (p.is_dir() || is_importable_comic_archive_ext(&p))
            });
        if inner_has_subdirs_or_archives {
            return inner.clone();
        }
    }
    dir.to_path_buf()
}

fn append_single_archive_chapter(
    arc: &Path,
    chapters: &mut Vec<ComicOrganizeChapter>,
    cover_preview_raw: &mut Option<Vec<u8>>,
) {
    let stem = arc
        .file_stem()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_else(|| format!("{}", chapters.len() + 1));
    let seq = chapters.len() + 1;
    let num = extract_chapter_number_hint(&stem, seq);
    let norm_stem = normalize_unified_chapter_title(&stem);

    if is_comic_archive_ext(arc) {
        if let Ok((pages, exts, sz, first_img, xml_title, xml_number)) =
            inspect_single_zip_chapter(arc)
        {
            if pages > 0 {
                if cover_preview_raw.is_none() {
                    *cover_preview_raw = first_img;
                }
                // Prefer authoritative `<Title>` and `<Number>` inside `ComicInfo.xml` over disk
                // sort-prefixed filename (e.g. `051 - 411 百鸟朝凤新年会.cbz` -> `411 百鸟朝凤新年会` + `411`).
                let final_title = xml_title
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(normalize_unified_chapter_title)
                    .unwrap_or(norm_stem);
                let final_num = xml_number
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(normalize_number_str)
                    .unwrap_or_else(|| extract_chapter_number_hint(&final_title, seq));
                chapters.push(ComicOrganizeChapter {
                    id: format!("ch_{}", seq),
                    source_kind: "cbz_file".to_string(),
                    source_path: arc.to_string_lossy().to_string(),
                    inner_path: String::new(),
                    title: final_title,
                    number_label: final_num,
                    page_count: pages,
                    formats_summary: format_exts_summary(&exts),
                    size_bytes: sz,
                });
            }
        }
    } else if is_7z_archive_ext(arc) {
        if let Ok((pages, exts, sz)) = inspect_single_7z_chapter(arc) {
            if pages > 0 {
                chapters.push(ComicOrganizeChapter {
                    id: format!("ch_{}", seq),
                    source_kind: "7z_file".to_string(),
                    source_path: arc.to_string_lossy().to_string(),
                    inner_path: String::new(),
                    title: norm_stem,
                    number_label: num,
                    page_count: pages,
                    formats_summary: format_exts_summary(&exts),
                    size_bytes: sz,
                });
            }
        }
    }
}

fn inspect_zip_bundle_source(
    zip_path: &Path,
    inferred_title: &mut String,
    meta: &mut ParsedComicInfo,
    detected_cover_path: &mut Option<String>,
    detected_cover_label: &mut String,
    cover_preview_raw: &mut Option<Vec<u8>>,
    chapters: &mut Vec<ComicOrganizeChapter>,
) -> Result<()> {
    let f = File::open(zip_path)?;
    let mut archive = ZipArchive::new(f)?;
    let archive_stem = zip_path
        .file_stem()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_else(|| "未命名漫画".to_string());

    // (entry_index, normalized_segments, raw_size)
    let mut entries: Vec<(usize, Vec<String>, u64)> = Vec::new();
    for i in 0..archive.len() {
        let entry = archive.by_index(i)?;
        if entry.is_dir() {
            continue;
        }
        let decoded = decode_zip_entry_name(entry.name_raw());
        if let Some(segs) = normalize_archive_segments(&decoded) {
            entries.push((i, segs, entry.size()));
        }
    }

    // Peel single common wrapper folder if present
    let single_root = if !entries.is_empty() && entries.iter().all(|(_, p, _)| p.len() >= 2) {
        let first = &entries[0].1[0];
        if entries.iter().all(|(_, p, _)| &p[0] == first) {
            Some(first.clone())
        } else {
            None
        }
    } else {
        None
    };

    *inferred_title = single_root.clone().unwrap_or_else(|| archive_stem.clone());

    let mut nested_archives: Vec<(String, usize, u64)> = Vec::new();
    // subdir -> (pages, exts, total_bytes, first_img_idx)
    let mut subdir_images: BTreeMap<String, (u32, BTreeSet<String>, u64, Option<(String, usize)>)> =
        BTreeMap::new();
    let mut root_images: Vec<(String, usize, String, u64)> = Vec::new();
    let mut root_xml_idx: Option<usize> = None;
    let mut root_cover_entry: Option<(String, usize, String)> = None; // (raw_zip_name, idx, leaf)

    for (idx, segs, sz) in &entries {
        let rel = if single_root.is_some() {
            &segs[1..]
        } else {
            segs.as_slice()
        };
        if rel.is_empty() {
            continue;
        }
        let leaf = rel.last().map(|s| s.as_str()).unwrap_or("");
        let full_norm = segs.join("/");

        if rel.len() == 1 {
            if leaf.eq_ignore_ascii_case("ComicInfo.xml") && root_xml_idx.is_none() {
                root_xml_idx = Some(*idx);
            } else if is_series_cover_filename(leaf) && root_cover_entry.is_none() {
                root_cover_entry = Some((full_norm, *idx, leaf.to_string()));
            } else if is_importable_comic_archive_ext(Path::new(leaf)) {
                nested_archives.push((full_norm, *idx, *sz));
            } else if is_image_ext(Path::new(leaf)) {
                let ext = Path::new(leaf)
                    .extension()
                    .and_then(|e| e.to_str())
                    .unwrap_or("jpg")
                    .to_ascii_lowercase();
                root_images.push((leaf.to_string(), *idx, ext, *sz));
            }
        } else if is_importable_comic_archive_ext(Path::new(leaf)) {
            nested_archives.push((full_norm, *idx, *sz));
        } else if is_image_ext(Path::new(leaf)) && !is_series_cover_filename(leaf) {
            let group_key = if let Some(ref sr) = single_root {
                format!("{}/{}", sr, rel[0])
            } else {
                rel[0].clone()
            };
            let ext = Path::new(leaf)
                .extension()
                .and_then(|e| e.to_str())
                .unwrap_or("jpg")
                .to_ascii_lowercase();
            let e = subdir_images
                .entry(group_key)
                .or_insert_with(|| (0, BTreeSet::new(), 0, None));
            e.0 += 1;
            e.1.insert(ext);
            e.2 += *sz;
            let rel_page = rel[1..].join("/");
            let should_replace = match &e.3 {
                None => true,
                Some((cur, _)) => natural_cmp(&rel_page, cur) == std::cmp::Ordering::Less,
            };
            if should_replace {
                e.3 = Some((rel_page, *idx));
            }
        }
    }

    if let Some(xidx) = root_xml_idx {
        if let Ok(mut ent) = archive.by_index(xidx) {
            let mut buf = Vec::new();
            if ent.read_to_end(&mut buf).is_ok() {
                *meta = parse_comic_info_xml(&decode_text_bytes(&buf));
            }
        }
    }

    let zip_str = zip_path.to_string_lossy().to_string();
    if let Some((full_norm, cidx, leaf)) = root_cover_entry {
        *detected_cover_path = Some(format!("zip::{}::{}", zip_str, full_norm));
        *detected_cover_label = format!("已检测到压缩包内 {}", leaf);
        if let Ok(mut ent) = archive.by_index(cidx) {
            let mut buf = Vec::new();
            if ent.read_to_end(&mut buf).is_ok() {
                *cover_preview_raw = Some(buf);
            }
        }
    }

    if !nested_archives.is_empty() {
        nested_archives.sort_by(|a, b| natural_cmp(&a.0, &b.0));
        for (inner, idx, sz) in nested_archives {
            let leaf = inner.rsplit('/').next().unwrap_or(&inner);
            let stem = Path::new(leaf)
                .file_stem()
                .map(|s| s.to_string_lossy().to_string())
                .unwrap_or_else(|| leaf.to_string());
            // Inspect nested .cbz/.zip page count in memory when reasonable (< 150 MB)
            let mut pages = 0u32;
            let mut exts = BTreeSet::new();
            if is_comic_archive_ext(Path::new(leaf)) && sz < 150 * 1024 * 1024 {
                if let Ok(mut ent) = archive.by_index(idx) {
                    let mut buf = Vec::with_capacity(sz as usize);
                    if ent.read_to_end(&mut buf).is_ok() {
                        if let Ok(mut sub) = ZipArchive::new(Cursor::new(buf)) {
                            let mut first_img: Option<(String, usize)> = None;
                            for j in 0..sub.len() {
                                if let Ok(se) = sub.by_index(j) {
                                    if se.is_dir() {
                                        continue;
                                    }
                                    let dec = decode_zip_entry_name(se.name_raw());
                                    if let Some(segs) = normalize_archive_segments(&dec) {
                                        let lf = segs.last().map(|s| s.as_str()).unwrap_or("");
                                        if is_image_ext(Path::new(lf)) {
                                            pages += 1;
                                            if let Some(e) =
                                                Path::new(lf).extension().and_then(|x| x.to_str())
                                            {
                                                exts.insert(e.to_ascii_lowercase());
                                            }
                                            let p_key = segs.join("/");
                                            if cover_preview_raw.is_none() {
                                                let rep = match &first_img {
                                                    None => true,
                                                    Some((c, _)) => {
                                                        natural_cmp(&p_key, c)
                                                            == std::cmp::Ordering::Less
                                                    }
                                                };
                                                if rep {
                                                    first_img = Some((p_key, j));
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                            if cover_preview_raw.is_none() {
                                if let Some((_, fidx)) = first_img {
                                    if let Ok(mut fe) = sub.by_index(fidx) {
                                        let mut ib = Vec::new();
                                        if fe.read_to_end(&mut ib).is_ok() {
                                            *cover_preview_raw = Some(ib);
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            let seq = chapters.len() + 1;
            let num = extract_chapter_number_hint(&stem, seq);
            let norm_stem = normalize_unified_chapter_title(&stem);
            chapters.push(ComicOrganizeChapter {
                id: format!("ch_{}", seq),
                source_kind: "zip_nested_archive".to_string(),
                source_path: zip_str.clone(),
                inner_path: inner,
                title: norm_stem,
                number_label: num,
                page_count: pages,
                formats_summary: if exts.is_empty() {
                    "内嵌压缩包".to_string()
                } else {
                    format_exts_summary(&exts)
                },
                size_bytes: sz,
            });
        }
    } else if !subdir_images.is_empty() {
        let mut keys: Vec<String> = subdir_images.keys().cloned().collect();
        keys.sort_by(|a, b| natural_cmp(a, b));
        for key in keys {
            let (pages, exts, sz, first_img) = subdir_images.remove(&key).unwrap();
            if cover_preview_raw.is_none() {
                if let Some((_, fidx)) = first_img {
                    if let Ok(mut fe) = archive.by_index(fidx) {
                        let mut ib = Vec::new();
                        if fe.read_to_end(&mut ib).is_ok() {
                            *cover_preview_raw = Some(ib);
                        }
                    }
                }
            }
            let ch_title = key.rsplit('/').next().unwrap_or(&key).to_string();
            let seq = chapters.len() + 1;
            let num = extract_chapter_number_hint(&ch_title, seq);
            let norm_title = normalize_unified_chapter_title(&ch_title);
            chapters.push(ComicOrganizeChapter {
                id: format!("ch_{}", seq),
                source_kind: "zip_entry_dir".to_string(),
                source_path: zip_str.clone(),
                inner_path: key,
                title: norm_title,
                number_label: num,
                page_count: pages,
                formats_summary: format_exts_summary(&exts),
                size_bytes: sz,
            });
        }
    } else if !root_images.is_empty() {
        root_images.sort_by(|a, b| natural_cmp(&a.0, &b.0));
        let mut exts = BTreeSet::new();
        let mut sz = 0u64;
        for (_, _, e, s) in &root_images {
            exts.insert(e.clone());
            sz += *s;
        }
        if cover_preview_raw.is_none() {
            if let Ok(mut fe) = archive.by_index(root_images[0].1) {
                let mut ib = Vec::new();
                if fe.read_to_end(&mut ib).is_ok() {
                    *cover_preview_raw = Some(ib);
                }
            }
        }
        let num = extract_chapter_number_hint(&archive_stem, 1);
        chapters.push(ComicOrganizeChapter {
            id: "ch_1".to_string(),
            source_kind: "cbz_file".to_string(),
            source_path: zip_str,
            inner_path: String::new(),
            title: archive_stem,
            number_label: num,
            page_count: root_images.len() as u32,
            formats_summary: format_exts_summary(&exts),
            size_bytes: sz,
        });
    }

    Ok(())
}

fn inspect_7z_bundle_source(
    path: &Path,
    inferred_title: &mut String,
    detected_cover_path: &mut Option<String>,
    detected_cover_label: &mut String,
    chapters: &mut Vec<ComicOrganizeChapter>,
) -> Result<()> {
    let arch = sevenz_rust2::Archive::open(path)
        .map_err(|e| anyhow!("无法读取 7Z 压缩包（暂不支持加密密码包）: {}", e))?;
    let archive_stem = path
        .file_stem()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_else(|| "未命名漫画".to_string());

    let mut entries: Vec<(Vec<String>, u64)> = Vec::new();
    for ent in &arch.files {
        if ent.is_directory {
            continue;
        }
        if let Some(segs) = normalize_archive_segments(&ent.name) {
            entries.push((segs, ent.size));
        }
    }

    let single_root = if !entries.is_empty() && entries.iter().all(|(p, _)| p.len() >= 2) {
        let first = &entries[0].0[0];
        if entries.iter().all(|(p, _)| &p[0] == first) {
            Some(first.clone())
        } else {
            None
        }
    } else {
        None
    };

    *inferred_title = single_root.clone().unwrap_or_else(|| archive_stem.clone());

    let mut nested_archives: Vec<(String, u64)> = Vec::new();
    let mut subdir_images: BTreeMap<String, (u32, BTreeSet<String>, u64)> = BTreeMap::new();
    let mut root_pages = 0u32;
    let mut root_exts = BTreeSet::new();
    let mut root_sz = 0u64;

    let path_str = path.to_string_lossy().to_string();
    for (segs, sz) in &entries {
        let rel = if single_root.is_some() {
            &segs[1..]
        } else {
            segs.as_slice()
        };
        if rel.is_empty() {
            continue;
        }
        let leaf = rel.last().map(|s| s.as_str()).unwrap_or("");
        let full_norm = segs.join("/");
        if rel.len() == 1 {
            if is_series_cover_filename(leaf) && detected_cover_path.is_none() {
                *detected_cover_path = Some(format!("7z::{}::{}", path_str, full_norm));
                *detected_cover_label = format!("已检测到 7Z 内封面 {}（打包时自动提取）", leaf);
            } else if is_importable_comic_archive_ext(Path::new(leaf)) {
                nested_archives.push((full_norm, *sz));
            } else if is_image_ext(Path::new(leaf)) {
                root_pages += 1;
                root_sz += *sz;
                if let Some(ext) = Path::new(leaf).extension().and_then(|e| e.to_str()) {
                    root_exts.insert(ext.to_ascii_lowercase());
                }
            }
        } else if is_importable_comic_archive_ext(Path::new(leaf)) {
            nested_archives.push((full_norm, *sz));
        } else if is_image_ext(Path::new(leaf)) && !is_series_cover_filename(leaf) {
            let group_key = if let Some(ref sr) = single_root {
                format!("{}/{}", sr, rel[0])
            } else {
                rel[0].clone()
            };
            let entry = subdir_images
                .entry(group_key)
                .or_insert_with(|| (0, BTreeSet::new(), 0));
            entry.0 += 1;
            entry.2 += *sz;
            if let Some(ext) = Path::new(leaf).extension().and_then(|e| e.to_str()) {
                entry.1.insert(ext.to_ascii_lowercase());
            }
        }
    }

    if !nested_archives.is_empty() {
        nested_archives.sort_by(|a, b| natural_cmp(&a.0, &b.0));
        for (inner, sz) in nested_archives {
            let leaf = inner.rsplit('/').next().unwrap_or(&inner);
            let stem = Path::new(leaf)
                .file_stem()
                .map(|s| s.to_string_lossy().to_string())
                .unwrap_or_else(|| leaf.to_string());
            let seq = chapters.len() + 1;
            let num = extract_chapter_number_hint(&stem, seq);
            let norm_stem = normalize_unified_chapter_title(&stem);
            chapters.push(ComicOrganizeChapter {
                id: format!("ch_{}", seq),
                source_kind: "7z_nested_archive".to_string(),
                source_path: path_str.clone(),
                inner_path: inner,
                title: norm_stem,
                number_label: num,
                page_count: 0,
                formats_summary: "7Z 内嵌章节包".to_string(),
                size_bytes: sz,
            });
        }
    } else if !subdir_images.is_empty() {
        let mut keys: Vec<String> = subdir_images.keys().cloned().collect();
        keys.sort_by(|a, b| natural_cmp(a, b));
        for key in keys {
            let (pages, exts, sz) = subdir_images.remove(&key).unwrap();
            let ch_title = key.rsplit('/').next().unwrap_or(&key).to_string();
            let seq = chapters.len() + 1;
            let num = extract_chapter_number_hint(&ch_title, seq);
            let norm_title = normalize_unified_chapter_title(&ch_title);
            chapters.push(ComicOrganizeChapter {
                id: format!("ch_{}", seq),
                source_kind: "7z_entry_dir".to_string(),
                source_path: path_str.clone(),
                inner_path: key,
                title: norm_title,
                number_label: num,
                page_count: pages,
                formats_summary: format_exts_summary(&exts),
                size_bytes: sz,
            });
        }
    } else if root_pages > 0 {
        let num = extract_chapter_number_hint(&archive_stem, 1);
        chapters.push(ComicOrganizeChapter {
            id: "ch_1".to_string(),
            source_kind: "7z_file".to_string(),
            source_path: path_str,
            inner_path: String::new(),
            title: archive_stem,
            number_label: num,
            page_count: root_pages,
            formats_summary: format_exts_summary(&root_exts),
            size_bytes: root_sz,
        });
    }

    Ok(())
}

fn format_chapter_cbz_filename(
    seq_one_based: usize,
    pad_width: usize,
    raw_title: &str,
    auto_prefix: bool,
) -> String {
    let seq_str = seq_one_based.to_string();
    let safe_title = sanitize_fs_name(raw_title, &seq_str);
    if !auto_prefix {
        return format!("{}.cbz", safe_title);
    }
    let prefix = format!("{:0width$}", seq_one_based, width = pad_width);
    if safe_title == prefix || safe_title == seq_str {
        return format!("{}.cbz", prefix);
    }
    if let Some(rest) = safe_title.strip_prefix(&format!("{} ", seq_str)) {
        let rest_trimmed = rest.trim();
        if !rest_trimmed.is_empty() {
            return format!("{} - {}.cbz", prefix, rest_trimmed);
        }
    }
    // Avoid double-prefixing if title already begins with matching zero-padded number like `001 - ` or `001_`
    let already_prefixed = safe_title.starts_with(&format!("{} - ", prefix))
        || safe_title.starts_with(&format!("{}-", prefix))
        || safe_title.starts_with(&format!("{}_", prefix))
        || safe_title.starts_with(&format!("{} ", prefix));
    if already_prefixed {
        format!("{}.cbz", safe_title)
    } else {
        format!("{} - {}.cbz", prefix, safe_title)
    }
}

fn deterministic_zip_options(method: CompressionMethod) -> SimpleFileOptions {
    SimpleFileOptions::default()
        .compression_method(method)
        .last_modified_time(
            zip::DateTime::from_date_and_time(2020, 1, 1, 0, 0, 0).unwrap_or_default(),
        )
}

/// Writes a single lossless `ZIP_STORED` `.cbz` chapter from a directory of images,
/// embedding a clean Anansi-standard `ComicInfo.xml` and returning `(page_count, first_page_bytes_and_ext)`.
#[allow(clippy::too_many_arguments)]
fn pack_dir_to_standard_cbz(
    src_dir: &Path,
    dest_cbz: &Path,
    series: &str,
    ch_title: &str,
    ch_number: &str,
    author: &str,
    summary: &str,
    tags: &[String],
    manga_rtl: bool,
    webtoon: bool,
    capture_first_page: bool,
) -> Result<(u32, Option<(Vec<u8>, String)>)> {
    let (images, _, _) = scan_dir_images(src_dir);
    if images.is_empty() {
        return Err(anyhow!("章节「{}」未找到图片文件", ch_title));
    }

    let mut first_page: Option<(Vec<u8>, String)> = None;
    let xml = build_comic_info_xml_string(
        series,
        Some(ch_title),
        Some(ch_number),
        author,
        summary,
        tags,
        images.len() as u32,
        manga_rtl,
        webtoon,
    );

    let out_file = File::create(dest_cbz)?;
    let mut writer = ZipWriter::new(out_file);
    let stored = deterministic_zip_options(CompressionMethod::Stored);
    let deflated = deterministic_zip_options(CompressionMethod::Deflated);

    writer.start_file("ComicInfo.xml", deflated)?;
    writer.write_all(xml.as_bytes())?;

    let pad = images.len().to_string().len().max(3);
    for (idx, img_path) in images.iter().enumerate() {
        let ext = img_path
            .extension()
            .and_then(|e| e.to_str())
            .unwrap_or("jpg")
            .to_ascii_lowercase();
        let entry_name = format!("{:0width$}.{}", idx + 1, ext, width = pad);
        writer.start_file(entry_name, stored)?;
        if capture_first_page && idx == 0 {
            let bytes = fs::read(img_path)?;
            writer.write_all(&bytes)?;
            first_page = Some((bytes, ext));
        } else {
            let mut src = File::open(img_path)?;
            io::copy(&mut src, &mut writer)?;
        }
    }
    writer.finish()?;
    Ok((images.len() as u32, first_page))
}

/// Packs images from a `.zip`/`.cbz` archive (either whole archive or a matching normalized `inner_prefix`)
/// losslessly (`ZIP_STORED`) into `dest_cbz` with a clean `ComicInfo.xml`.
#[allow(clippy::too_many_arguments)]
fn pack_zip_subset_to_standard_cbz<R: Read + io::Seek>(
    archive: &mut ZipArchive<R>,
    inner_prefix: Option<&str>,
    dest_cbz: &Path,
    series: &str,
    ch_title: &str,
    ch_number: &str,
    author: &str,
    summary: &str,
    tags: &[String],
    manga_rtl: bool,
    webtoon: bool,
    capture_first_page: bool,
) -> Result<(u32, Option<(Vec<u8>, String)>)> {
    let prefix_slash = inner_prefix
        .map(|p| p.trim_matches('/').to_string())
        .filter(|p| !p.is_empty());

    let mut non_cover: Vec<(String, usize, String)> = Vec::new();
    let mut all_imgs: Vec<(String, usize, String)> = Vec::new();

    for i in 0..archive.len() {
        let entry = archive.by_index(i)?;
        if entry.is_dir() {
            continue;
        }
        let decoded = decode_zip_entry_name(entry.name_raw());
        let Some(segs) = normalize_archive_segments(&decoded) else {
            continue;
        };
        let norm = segs.join("/");
        let sort_key = if let Some(ref pref) = prefix_slash {
            let Some(rest) = norm.strip_prefix(&format!("{}/", pref)) else {
                continue;
            };
            rest.to_string()
        } else {
            norm
        };
        let leaf = segs.last().map(|s| s.as_str()).unwrap_or("");
        if !is_image_ext(Path::new(leaf)) {
            continue;
        }
        let ext = Path::new(leaf)
            .extension()
            .and_then(|e| e.to_str())
            .unwrap_or("jpg")
            .to_ascii_lowercase();
        all_imgs.push((sort_key.clone(), i, ext.clone()));
        if !is_series_cover_filename(leaf) {
            non_cover.push((sort_key, i, ext));
        }
    }

    let mut chosen = if !non_cover.is_empty() {
        non_cover
    } else {
        all_imgs
    };
    if chosen.is_empty() {
        return Err(anyhow!("章节「{}」压缩包中未找到图片文件", ch_title));
    }
    chosen.sort_by(|a, b| natural_cmp(&a.0, &b.0));

    let xml = build_comic_info_xml_string(
        series,
        Some(ch_title),
        Some(ch_number),
        author,
        summary,
        tags,
        chosen.len() as u32,
        manga_rtl,
        webtoon,
    );

    let out_file = File::create(dest_cbz)?;
    let mut writer = ZipWriter::new(out_file);
    let stored = deterministic_zip_options(CompressionMethod::Stored);
    let deflated = deterministic_zip_options(CompressionMethod::Deflated);

    writer.start_file("ComicInfo.xml", deflated)?;
    writer.write_all(xml.as_bytes())?;

    let pad = chosen.len().to_string().len().max(3);
    let mut first_page: Option<(Vec<u8>, String)> = None;
    for (idx, (_, entry_idx, ext)) in chosen.iter().enumerate() {
        let entry_name = format!("{:0width$}.{}", idx + 1, ext, width = pad);
        writer.start_file(entry_name, stored)?;
        let mut src_entry = archive.by_index(*entry_idx)?;
        if capture_first_page && idx == 0 {
            let mut bytes = Vec::with_capacity(src_entry.size() as usize);
            src_entry.read_to_end(&mut bytes)?;
            writer.write_all(&bytes)?;
            first_page = Some((bytes, ext.clone()));
        } else {
            io::copy(&mut src_entry, &mut writer)?;
        }
    }
    writer.finish()?;
    Ok((chosen.len() as u32, first_page))
}

fn find_extracted_subpath(root: &Path, normalized_rel: &str) -> Option<PathBuf> {
    let direct = normalized_rel
        .split('/')
        .fold(root.to_path_buf(), |acc, seg| acc.join(seg));
    if direct.exists() {
        return Some(direct);
    }
    // Fallback case-insensitive walk match
    let target_lower = normalized_rel.to_ascii_lowercase();
    for entry in WalkDir::new(root).into_iter().flatten() {
        let rel = entry
            .path()
            .strip_prefix(root)
            .unwrap_or(entry.path())
            .to_string_lossy()
            .replace('\\', "/");
        if rel.to_ascii_lowercase() == target_lower {
            return Some(entry.path().to_path_buf());
        }
    }
    None
}

fn read_zip_entry_by_normalized_path(zip_path: &Path, target_norm: &str) -> Result<Vec<u8>> {
    let f = File::open(zip_path)?;
    let mut archive = ZipArchive::new(f)?;
    for i in 0..archive.len() {
        let mut entry = archive.by_index(i)?;
        if entry.is_dir() {
            continue;
        }
        let decoded = decode_zip_entry_name(entry.name_raw());
        if let Some(segs) = normalize_archive_segments(&decoded) {
            if segs.join("/") == target_norm {
                let mut buf = Vec::with_capacity(entry.size() as usize);
                entry.read_to_end(&mut buf)?;
                return Ok(buf);
            }
        }
    }
    Err(anyhow!("压缩包中未找到目标条目: {}", target_norm))
}

fn path_is_direct_child_of_dir(file: &Path, dir: &Path) -> bool {
    let Some(parent) = file.parent() else {
        return false;
    };
    if let (Ok(cp), Ok(cd)) = (fs::canonicalize(parent), fs::canonicalize(dir)) {
        return cp == cd;
    }
    let norm = |p: &Path| {
        let s = p.to_string_lossy().replace('\\', "/");
        let t = s.trim_end_matches('/');
        if cfg!(windows) {
            t.to_ascii_lowercase()
        } else {
            t.to_string()
        }
    };
    norm(parent) == norm(dir)
}

/// Fast central-directory + `ComicInfo.xml` inspection for existing CBZ chapters
/// (never reads image payloads), returning `(page_count, xml_title, xml_number)`.
fn inspect_existing_cbz_metadata_fast(
    zip_path: &Path,
) -> Option<(u32, Option<String>, Option<String>)> {
    let f = File::open(zip_path).ok()?;
    let mut archive = ZipArchive::new(f).ok()?;
    let mut pages = 0u32;
    let mut xml_idx: Option<usize> = None;
    for i in 0..archive.len() {
        let entry = archive.by_index(i).ok()?;
        if entry.is_dir() {
            continue;
        }
        let decoded = decode_zip_entry_name(entry.name_raw());
        let Some(segs) = normalize_archive_segments(&decoded) else {
            continue;
        };
        let leaf = segs.last().map(|s| s.as_str()).unwrap_or("");
        if leaf.eq_ignore_ascii_case("ComicInfo.xml") && xml_idx.is_none() {
            xml_idx = Some(i);
            continue;
        }
        if is_image_ext(Path::new(leaf)) {
            pages += 1;
        }
    }
    let (xml_title, xml_number) = xml_idx
        .and_then(|idx| {
            let mut ent = archive.by_index(idx).ok()?;
            let mut buf = Vec::new();
            ent.read_to_end(&mut buf).ok()?;
            let xml_str = decode_text_bytes(&buf);
            Some(parse_comic_info_chapter_fields(&xml_str))
        })
        .unwrap_or((None, None));
    Some((pages, xml_title, xml_number))
}

fn extract_first_image_from_cbz(zip_path: &Path) -> Option<(Vec<u8>, String)> {
    let f = File::open(zip_path).ok()?;
    let mut archive = ZipArchive::new(f).ok()?;
    let mut imgs: Vec<(String, usize, String)> = Vec::new();
    for i in 0..archive.len() {
        let entry = archive.by_index(i).ok()?;
        if entry.is_dir() {
            continue;
        }
        let decoded = decode_zip_entry_name(entry.name_raw());
        let Some(segs) = normalize_archive_segments(&decoded) else {
            continue;
        };
        let leaf = segs.last().map(|s| s.as_str()).unwrap_or("");
        if is_image_ext(Path::new(leaf)) {
            let ext = Path::new(leaf)
                .extension()
                .and_then(|e| e.to_str())
                .unwrap_or("jpg")
                .to_ascii_lowercase();
            imgs.push((segs.join("/"), i, ext));
        }
    }
    imgs.sort_by(|a, b| natural_cmp(&a.0, &b.0));
    let (_, idx, ext) = imgs.into_iter().next()?;
    let mut ent = archive.by_index(idx).ok()?;
    let mut bytes = Vec::with_capacity(ent.size() as usize);
    ent.read_to_end(&mut bytes).ok()?;
    Some((bytes, ext))
}

pub fn build_comic_cbz_series(req: ComicBuildRequest) -> Result<ComicBuildResult> {
    if req.chapters.is_empty() {
        return Err(anyhow!("至少需要保留一个章节才能打包"));
    }
    let series_title = if req.series_title.trim().is_empty() {
        "未命名漫画".to_string()
    } else {
        req.series_title.trim().to_string()
    };
    let safe_series_dir_name = sanitize_fs_name(&series_title, "未命名漫画");
    let author = req.author.trim().to_string();
    let description = req.description.trim().to_string();
    let tags: Vec<String> = req
        .tags
        .iter()
        .map(|t| t.trim().to_string())
        .filter(|t| !t.is_empty())
        .take(8)
        .collect();

    let mode = req.output_mode.trim();
    let wants_library = mode == "library" || mode == "library_and_export";
    let wants_vault = mode == "vault" || mode == "vault_and_export";
    let wants_overwrite = mode == "overwrite" || mode == "overwrite_and_export";
    let wants_export = mode == "export"
        || mode == "library_and_export"
        || mode == "vault_and_export"
        || mode == "overwrite_and_export";

    if !wants_library && !wants_vault && !wants_overwrite && !wants_export {
        return Err(anyhow!("无效的输出模式: {}", mode));
    }

    let overwrite_target_dir: Option<PathBuf> = if wants_overwrite {
        req.overwrite_series_dir
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(PathBuf::from)
            .filter(|p| p.is_dir())
    } else {
        None
    };
    let pure_dir_overwrite =
        overwrite_target_dir.is_some() && !wants_export && !wants_library && !wants_vault;
    let has_explicit_cover = !req.use_first_page_as_cover
        && (req.cover_bytes.as_ref().is_some_and(|b| !b.is_empty())
            || req
                .cover_path
                .as_deref()
                .is_some_and(|s| !s.trim().is_empty()));

    let work = make_work_temp_dir("aio_comic_build")?;
    let staged_series_dir = work.0.join(&safe_series_dir_name);
    fs::create_dir_all(&staged_series_dir)?;

    // Cache decompressed .7z archives so multi-chapter .7z sources unpack only ONCE!
    let mut extracted_7z_cache: HashMap<String, PathBuf> = HashMap::new();
    let ensure_7z_extracted =
        |src: &str, cache: &mut HashMap<String, PathBuf>, work_root: &Path| -> Result<PathBuf> {
            if let Some(existing) = cache.get(src) {
                return Ok(existing.clone());
            }
            let out_dir = work_root.join(format!("un7z_{}", cache.len()));
            fs::create_dir_all(&out_dir)?;
            sevenz_rust2::decompress_file(Path::new(src), &out_dir)
                .map_err(|e| anyhow!("解压 7Z 失败（暂不支持加密密码包）: {}", e))?;
            cache.insert(src.to_string(), out_dir.clone());
            Ok(out_dir)
        };

    let ch_pad = req.chapters.len().to_string().len().max(3);
    let mut total_pages = 0u32;
    let mut total_size_bytes = 0u64;
    let mut first_chapter_first_page: Option<(Vec<u8>, String)> = None;
    let mut used_filenames: HashSet<String> = HashSet::new();
    let mut preserved_in_place: HashSet<String> = HashSet::new();

    // Pass 0: Identify existing untouched `.cbz` chapters already inside `overwrite_target_dir`
    // and reserve their exact on-disk filenames BEFORE newly-packed chapters allocate names.
    // This prevents editing/replacing 1 chapter in a 1000-chapter comic from renaming or
    // re-zipping the other 999 chapters (zero wasted disk writes & zero wasted cloud sync!).
    let mut untouched_in_place: Vec<Option<(String, u32)>> = vec![None; req.chapters.len()];
    if let Some(ref target_dir) = overwrite_target_dir {
        for (idx, ch) in req.chapters.iter().enumerate() {
            if ch.source_kind != "cbz_file" {
                continue;
            }
            let src_path = Path::new(&ch.source_path);
            if !src_path.is_file() || !path_is_direct_child_of_dir(src_path, target_dir) {
                continue;
            }
            let Some(orig_fname) = src_path
                .file_name()
                .map(|n| n.to_string_lossy().to_string())
            else {
                continue;
            };
            let Some((pages, xml_title, xml_number)) = inspect_existing_cbz_metadata_fast(src_path)
            else {
                continue;
            };
            if pages == 0 {
                continue;
            }
            let seq = idx + 1;
            let ch_title = if ch.title.trim().is_empty() {
                format!("{}", seq)
            } else {
                ch.title.trim().to_string()
            };
            let ch_num = if ch.number_label.trim().is_empty() {
                seq.to_string()
            } else {
                ch.number_label.trim().to_string()
            };
            let orig_stem = src_path
                .file_stem()
                .map(|s| s.to_string_lossy().to_string())
                .unwrap_or_else(|| format!("{}", seq));
            let orig_title = xml_title
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(normalize_unified_chapter_title)
                .unwrap_or_else(|| normalize_unified_chapter_title(&orig_stem));
            let orig_num = xml_number
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(normalize_number_str)
                .unwrap_or_else(|| extract_chapter_number_hint(&orig_title, seq));

            let title_unchanged = normalize_unified_chapter_title(&ch_title) == orig_title;
            let num_unchanged = normalize_number_str(&ch_num) == orig_num;
            if title_unchanged
                && num_unchanged
                && used_filenames.insert(orig_fname.to_ascii_lowercase())
            {
                untouched_in_place[idx] = Some((orig_fname, pages));
            }
        }
    }

    for (idx, ch) in req.chapters.iter().enumerate() {
        let seq = idx + 1;
        let ch_title = if ch.title.trim().is_empty() {
            format!("{}", seq)
        } else {
            ch.title.trim().to_string()
        };
        let ch_num = if ch.number_label.trim().is_empty() {
            seq.to_string()
        } else {
            ch.number_label.trim().to_string()
        };

        let need_first_page =
            idx == 0 && !has_explicit_cover && first_chapter_first_page.is_none();

        if let Some((ref orig_fname, pages)) = untouched_in_place[idx] {
            let src_path = Path::new(&ch.source_path);
            if need_first_page {
                first_chapter_first_page = extract_first_image_from_cbz(src_path);
            }
            if pure_dir_overwrite {
                preserved_in_place.insert(orig_fname.to_ascii_lowercase());
            } else {
                fs::copy(src_path, staged_series_dir.join(orig_fname))?;
            }
            total_pages += pages;
            if let Ok(m) = fs::metadata(src_path) {
                total_size_bytes += m.len();
            }
            continue;
        }

        let mut fname = format_chapter_cbz_filename(seq, ch_pad, &ch_title, req.auto_prefix_number);
        if !used_filenames.insert(fname.to_ascii_lowercase()) {
            let stem = fname.trim_end_matches(".cbz").to_string();
            for dup in 2..10000 {
                let candidate = format!("{} ({}).cbz", stem, dup);
                if used_filenames.insert(candidate.to_ascii_lowercase()) {
                    fname = candidate;
                    break;
                }
            }
        }
        let dest_cbz = staged_series_dir.join(&fname);

        let (pages, captured_first) = match ch.source_kind.as_str() {
            "dir" => pack_dir_to_standard_cbz(
                Path::new(&ch.source_path),
                &dest_cbz,
                &series_title,
                &ch_title,
                &ch_num,
                &author,
                &description,
                &tags,
                req.manga_rtl,
                req.webtoon,
                need_first_page,
            )?,
            "cbz_file" => {
                // Fast-path: if the existing CBZ already has byte-identical `ComicInfo.xml`
                // and we don't need to extract its cover page, copy the archive byte-for-byte
                // so overwriting 1 chapter in a 900-chapter series keeps the other 899 hashes
                // and mtimes untouched (zero wasted cloud sync!).
                let mut reused_pages: Option<u32> = None;
                if !need_first_page {
                    if let Ok(f_check) = File::open(&ch.source_path) {
                        if let Ok(mut arch_check) = ZipArchive::new(f_check) {
                            let mut img_count = 0u32;
                            let mut existing_xml: Option<Vec<u8>> = None;
                            let mut all_stored_imgs = true;
                            for ei in 0..arch_check.len() {
                                if let Ok(mut ent) = arch_check.by_index(ei) {
                                    if ent.is_dir() {
                                        continue;
                                    }
                                    let name = decode_zip_entry_name(ent.name_raw());
                                    if name.eq_ignore_ascii_case("ComicInfo.xml") {
                                        let mut buf = Vec::new();
                                        if ent.read_to_end(&mut buf).is_ok() {
                                            existing_xml = Some(buf);
                                        }
                                    } else if is_image_ext(Path::new(&name)) {
                                        img_count += 1;
                                        if ent.compression() != CompressionMethod::Stored {
                                            all_stored_imgs = false;
                                        }
                                    }
                                }
                            }
                            if img_count > 0 && all_stored_imgs {
                                let expected_xml = build_comic_info_xml_string(
                                    &series_title,
                                    Some(&ch_title),
                                    Some(&ch_num),
                                    &author,
                                    &description,
                                    &tags,
                                    img_count,
                                    req.manga_rtl,
                                    req.webtoon,
                                );
                                if existing_xml.as_deref() == Some(expected_xml.as_bytes())
                                    && fs::copy(&ch.source_path, &dest_cbz).is_ok()
                                {
                                    reused_pages = Some(img_count);
                                }
                            }
                        }
                    }
                }
                if let Some(p) = reused_pages {
                    (p, None)
                } else {
                    let f = File::open(&ch.source_path)?;
                    let mut arch = ZipArchive::new(f)?;
                    pack_zip_subset_to_standard_cbz(
                        &mut arch,
                        None,
                        &dest_cbz,
                        &series_title,
                        &ch_title,
                        &ch_num,
                        &author,
                        &description,
                        &tags,
                        req.manga_rtl,
                        req.webtoon,
                        need_first_page,
                    )?
                }
            }
            "zip_entry_dir" => {
                let f = File::open(&ch.source_path)?;
                let mut arch = ZipArchive::new(f)?;
                pack_zip_subset_to_standard_cbz(
                    &mut arch,
                    Some(&ch.inner_path),
                    &dest_cbz,
                    &series_title,
                    &ch_title,
                    &ch_num,
                    &author,
                    &description,
                    &tags,
                    req.manga_rtl,
                    req.webtoon,
                    need_first_page,
                )?
            }
            "zip_nested_archive" => {
                let nested_bytes =
                    read_zip_entry_by_normalized_path(Path::new(&ch.source_path), &ch.inner_path)?;
                if is_7z_archive_ext(Path::new(&ch.inner_path)) {
                    let tmp_7z = work.0.join(format!("nested_{}.7z", seq));
                    let tmp_out = work.0.join(format!("nested_out_{}", seq));
                    fs::write(&tmp_7z, &nested_bytes)?;
                    fs::create_dir_all(&tmp_out)?;
                    sevenz_rust2::decompress_file(&tmp_7z, &tmp_out)
                        .map_err(|e| anyhow!("解压内嵌 7Z 章节失败: {}", e))?;
                    pack_dir_to_standard_cbz(
                        &tmp_out,
                        &dest_cbz,
                        &series_title,
                        &ch_title,
                        &ch_num,
                        &author,
                        &description,
                        &tags,
                        req.manga_rtl,
                        req.webtoon,
                        need_first_page,
                    )?
                } else {
                    let mut nested_arch = ZipArchive::new(Cursor::new(nested_bytes))?;
                    pack_zip_subset_to_standard_cbz(
                        &mut nested_arch,
                        None,
                        &dest_cbz,
                        &series_title,
                        &ch_title,
                        &ch_num,
                        &author,
                        &description,
                        &tags,
                        req.manga_rtl,
                        req.webtoon,
                        need_first_page,
                    )?
                }
            }
            "7z_file" => {
                let unpacked =
                    ensure_7z_extracted(&ch.source_path, &mut extracted_7z_cache, &work.0)?;
                pack_dir_to_standard_cbz(
                    &unpacked,
                    &dest_cbz,
                    &series_title,
                    &ch_title,
                    &ch_num,
                    &author,
                    &description,
                    &tags,
                    req.manga_rtl,
                    req.webtoon,
                    need_first_page,
                )?
            }
            "7z_entry_dir" => {
                let unpacked =
                    ensure_7z_extracted(&ch.source_path, &mut extracted_7z_cache, &work.0)?;
                let sub = find_extracted_subpath(&unpacked, &ch.inner_path)
                    .ok_or_else(|| anyhow!("7Z 中未找到章节目录: {}", ch.inner_path))?;
                pack_dir_to_standard_cbz(
                    &sub,
                    &dest_cbz,
                    &series_title,
                    &ch_title,
                    &ch_num,
                    &author,
                    &description,
                    &tags,
                    req.manga_rtl,
                    req.webtoon,
                    need_first_page,
                )?
            }
            "7z_nested_archive" => {
                let unpacked =
                    ensure_7z_extracted(&ch.source_path, &mut extracted_7z_cache, &work.0)?;
                let arc_file = find_extracted_subpath(&unpacked, &ch.inner_path)
                    .ok_or_else(|| anyhow!("7Z 中未找到内嵌章节包: {}", ch.inner_path))?;
                if is_7z_archive_ext(&arc_file) {
                    let sub_out = work.0.join(format!("sub7z_{}", seq));
                    fs::create_dir_all(&sub_out)?;
                    sevenz_rust2::decompress_file(&arc_file, &sub_out)?;
                    pack_dir_to_standard_cbz(
                        &sub_out,
                        &dest_cbz,
                        &series_title,
                        &ch_title,
                        &ch_num,
                        &author,
                        &description,
                        &tags,
                        req.manga_rtl,
                        req.webtoon,
                        need_first_page,
                    )?
                } else {
                    let f = File::open(&arc_file)?;
                    let mut sub_arch = ZipArchive::new(f)?;
                    pack_zip_subset_to_standard_cbz(
                        &mut sub_arch,
                        None,
                        &dest_cbz,
                        &series_title,
                        &ch_title,
                        &ch_num,
                        &author,
                        &description,
                        &tags,
                        req.manga_rtl,
                        req.webtoon,
                        need_first_page,
                    )?
                }
            }
            "vault_cbz" => {
                let cbz_bytes = vault::read_vault_blob_bytes(&ch.source_path)?;
                let mut sub_arch = ZipArchive::new(Cursor::new(cbz_bytes))?;
                pack_zip_subset_to_standard_cbz(
                    &mut sub_arch,
                    None,
                    &dest_cbz,
                    &series_title,
                    &ch_title,
                    &ch_num,
                    &author,
                    &description,
                    &tags,
                    req.manga_rtl,
                    req.webtoon,
                    need_first_page,
                )?
            }
            other => return Err(anyhow!("未知的章节来源类型: {}", other)),
        };

        total_pages += pages;
        if let Ok(m) = fs::metadata(&dest_cbz) {
            total_size_bytes += m.len();
        }
        if first_chapter_first_page.is_none() {
            first_chapter_first_page = captured_first;
        }
    }

    // Write series-level ComicInfo.xml
    let series_xml = build_comic_info_xml_string(
        &series_title,
        None,
        None,
        &author,
        &description,
        &tags,
        total_pages,
        req.manga_rtl,
        req.webtoon,
    );
    fs::write(staged_series_dir.join("ComicInfo.xml"), series_xml.as_bytes())?;
    total_size_bytes += series_xml.len() as u64;

    // Resolve and write lossless series cover.*
    let resolved_cover: Option<(Vec<u8>, String)> = if req.use_first_page_as_cover {
        first_chapter_first_page
    } else if let Some(bytes) = req.cover_bytes.as_ref().filter(|b| !b.is_empty()) {
        let (ext, _) = detect_image_format(bytes, req.cover_ext.as_deref());
        Some((bytes.clone(), ext.to_string()))
    } else if let Some(raw_cov) = req.cover_path.as_deref().filter(|s| !s.trim().is_empty()) {
        if let Some(rest) = raw_cov.strip_prefix("zip::") {
            if let Some((zp, inner)) = rest.rsplit_once("::") {
                let bytes = read_zip_entry_by_normalized_path(Path::new(zp), inner).ok();
                bytes.map(|b| {
                    let hint = Path::new(inner).extension().and_then(|e| e.to_str());
                    let (ext, _) = detect_image_format(&b, hint);
                    (b, ext.to_string())
                })
            } else {
                None
            }
        } else if let Some(rest) = raw_cov.strip_prefix("7z::") {
            if let Some((sp, inner)) = rest.rsplit_once("::") {
                ensure_7z_extracted(sp, &mut extracted_7z_cache, &work.0)
                    .ok()
                    .and_then(|root| find_extracted_subpath(&root, inner))
                    .and_then(|p| fs::read(&p).ok().map(|b| (b, p)))
                    .map(|(b, p)| {
                        let hint = p.extension().and_then(|e| e.to_str());
                        let (ext, _) = detect_image_format(&b, hint);
                        (b, ext.to_string())
                    })
            } else {
                None
            }
        } else if vault::is_vault_uri(raw_cov) {
            vault::read_vault_blob_bytes(raw_cov).ok().map(|b| {
                let (ext, _) = detect_image_format(&b, None);
                (b, ext.to_string())
            })
        } else {
            let p = Path::new(raw_cov);
            if p.is_file() {
                fs::read(p).ok().map(|b| {
                    let hint = p.extension().and_then(|e| e.to_str());
                    let (ext, _) = detect_image_format(&b, hint);
                    (b, ext.to_string())
                })
            } else {
                None
            }
        }
    } else {
        first_chapter_first_page
    };

    if let Some((cov_bytes, cov_ext)) = resolved_cover {
        if !cov_bytes.is_empty() {
            let cov_dest = staged_series_dir.join(format!("cover.{}", cov_ext));
            fs::write(&cov_dest, &cov_bytes)?;
            total_size_bytes += cov_bytes.len() as u64;
        }
    }

    let mut output_paths: Vec<String> = Vec::new();
    let mut imported_to_vault = false;

    if wants_export {
        let exp_dir_raw = req
            .export_dir
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| anyhow!("请先选择导出目标目录"))?;
        let dest_dir = Path::new(exp_dir_raw).join(&safe_series_dir_name);
        copy_dir_recursive(&staged_series_dir, &dest_dir)?;
        output_paths.push(dest_dir.to_string_lossy().to_string());
    }

    if wants_overwrite {
        if let Some(vsid) = req
            .overwrite_vault_series_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            if !vault::is_unlocked() {
                return Err(anyhow!("隐私空间未解锁，无法更新原隐私漫画"));
            }
            vault::replace_vault_comic_from_dir(vsid, &staged_series_dir)?;
            imported_to_vault = true;
        } else if let Some(target_raw) = req
            .overwrite_series_dir
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            let target_path = Path::new(target_raw);
            if target_path.is_file() && is_comic_archive_ext(target_path) {
                if req.chapters.len() == 1 {
                    let built_cbz = fs::read_dir(&staged_series_dir)?
                        .flatten()
                        .map(|e| e.path())
                        .find(|p| p.is_file() && is_comic_archive_ext(p))
                        .ok_or_else(|| anyhow!("未找到打包后的 CBZ 文件"))?;
                    if !files_byte_identical(target_path, &built_cbz)
                        && !cbz_contents_semantically_identical(target_path, &built_cbz)
                    {
                        let tmp = target_path.with_file_name(format!(".aio_cbz_tmp_{}", now_ms()));
                        fs::copy(&built_cbz, &tmp)?;
                        atomic_replace_file(&tmp, target_path)?;
                    }
                    output_paths.push(target_raw.to_string());
                } else {
                    let _sync_write_guard = crate::core::sync::manager::begin_local_library_write();
                    let parent = target_path
                        .parent()
                        .ok_or_else(|| anyhow!("无法确定漫画目录父路径"))?;
                    let upgraded_dir = parent.join(&safe_series_dir_name);
                    replace_comic_series_dir_contents(
                        &staged_series_dir,
                        &upgraded_dir,
                        req.library_root.trim(),
                        &preserved_in_place,
                    )?;
                    let _ = fs::remove_file(target_path);
                    let lib_root = req.library_root.trim();
                    if !lib_root.is_empty() {
                        let old_rel =
                            crate::core::util::normalize_rel_path(Path::new(lib_root), target_path);
                        if !old_rel.is_empty() && !old_rel.starts_with("..") {
                            let _ = crate::core::sync::manager::emit_delete(vec![old_rel]);
                        }
                    }
                    output_paths.push(upgraded_dir.to_string_lossy().to_string());
                }
            } else {
                let _sync_write_guard = crate::core::sync::manager::begin_local_library_write();
                replace_comic_series_dir_contents(
                    &staged_series_dir,
                    target_path,
                    req.library_root.trim(),
                    &preserved_in_place,
                )?;
                output_paths.push(target_path.to_string_lossy().to_string());
            }
        } else {
            return Err(anyhow!("未指定要覆盖更新的原漫画目录"));
        }
    }

    if wants_library {
        let _sync_write_guard = crate::core::sync::manager::begin_local_library_write();
        let lib_root = req.library_root.trim();
        if lib_root.is_empty() {
            return Err(anyhow!("尚未设置本地媒体库目录"));
        }
        let comics_dir = Path::new(lib_root).join("Comics");
        fs::create_dir_all(&comics_dir)?;
        let dest_dir = comics_dir.join(&safe_series_dir_name);
        merge_comic_series_dir_preserving_identical(&staged_series_dir, &dest_dir)?;
        output_paths.push(dest_dir.to_string_lossy().to_string());
    }

    if wants_vault {
        if !vault::is_unlocked() {
            return Err(anyhow!("隐私空间未解锁，无法加密导入"));
        }
        let sum = vault::import_paths_to_vault(
            &[staged_series_dir.to_string_lossy().to_string()],
            false,
        )?;
        if sum.imported_comics == 0 {
            return Err(anyhow!("加密导入隐私空间失败"));
        }
        imported_to_vault = true;
    }

    Ok(ComicBuildResult {
        output_paths,
        chapter_count: req.chapters.len() as u32,
        total_pages,
        total_size_bytes,
        imported_to_vault,
    })
}

fn files_byte_identical(a: &Path, b: &Path) -> bool {
    let (Ok(ma), Ok(mb)) = (fs::metadata(a), fs::metadata(b)) else {
        return false;
    };
    if ma.len() != mb.len() {
        return false;
    }
    let (Ok(mut fa), Ok(mut fb)) = (File::open(a), File::open(b)) else {
        return false;
    };
    let mut ba = [0u8; 64 * 1024];
    let mut bb = [0u8; 64 * 1024];
    loop {
        let Ok(na) = fa.read(&mut ba) else {
            return false;
        };
        let Ok(nb) = fb.read(&mut bb) else {
            return false;
        };
        if na != nb {
            return false;
        }
        if na == 0 {
            return true;
        }
        if ba[..na] != bb[..nb] {
            return false;
        }
    }
}

/// Compares two `.cbz` archives by their logical entry names and decompressed payloads
/// (ignoring ZIP DOS timestamps and compression header differences) so legacy CBZs
/// with unchanged images & `ComicInfo.xml` are never unnecessarily rewritten or re-synced.
fn cbz_contents_semantically_identical(a: &Path, b: &Path) -> bool {
    let (Ok(fa), Ok(fb)) = (File::open(a), File::open(b)) else {
        return false;
    };
    let (Ok(mut za), Ok(mut zb)) = (ZipArchive::new(fa), ZipArchive::new(fb)) else {
        return false;
    };

    let collect_entries = |z: &mut ZipArchive<File>| -> Option<Vec<(String, usize, u64)>> {
        let mut list = Vec::new();
        for i in 0..z.len() {
            let ent = z.by_index(i).ok()?;
            if ent.is_dir() {
                continue;
            }
            let name = decode_zip_entry_name(ent.name_raw()).replace('\\', "/");
            list.push((name, i, ent.size()));
        }
        list.sort_by(|x, y| x.0.cmp(&y.0));
        Some(list)
    };

    let (Some(ea), Some(eb)) = (collect_entries(&mut za), collect_entries(&mut zb)) else {
        return false;
    };
    if ea.len() != eb.len() {
        return false;
    }
    for ((na, _, sa), (nb, _, sb)) in ea.iter().zip(eb.iter()) {
        if na != nb || sa != sb {
            return false;
        }
    }

    let mut ba = [0u8; 64 * 1024];
    let mut bb = [0u8; 64 * 1024];
    for ((_, ia, _), (_, ib, _)) in ea.iter().zip(eb.iter()) {
        let (Ok(mut ra), Ok(mut rb)) = (za.by_index(*ia), zb.by_index(*ib)) else {
            return false;
        };
        loop {
            let (Ok(na), Ok(nb)) = (ra.read(&mut ba), rb.read(&mut bb)) else {
                return false;
            };
            if na != nb {
                return false;
            }
            if na == 0 {
                break;
            }
            if ba[..na] != bb[..nb] {
                return false;
            }
        }
    }
    true
}

fn merge_comic_series_dir_preserving_identical(staged_dir: &Path, dest_dir: &Path) -> Result<()> {
    fs::create_dir_all(dest_dir)?;
    for entry in fs::read_dir(staged_dir)?.flatten() {
        let src = entry.path();
        if !src.is_file() {
            continue;
        }
        let dst = dest_dir.join(entry.file_name());
        if dst.is_file()
            && (files_byte_identical(&dst, &src)
                || (is_comic_archive_ext(&dst) && cbz_contents_semantically_identical(&dst, &src)))
        {
            continue;
        }
        fs::copy(&src, &dst)?;
    }
    Ok(())
}

fn replace_comic_series_dir_contents(
    staged_dir: &Path,
    dest_dir: &Path,
    library_root: &str,
    preserved_in_place: &HashSet<String>,
) -> Result<()> {
    fs::create_dir_all(dest_dir)?;

    let mut staged_files: HashMap<String, PathBuf> = HashMap::new();
    if let Ok(rd) = fs::read_dir(staged_dir) {
        for ent in rd.flatten() {
            let p = ent.path();
            if p.is_file() {
                let name = ent.file_name().to_string_lossy().to_string();
                staged_files.insert(name.to_ascii_lowercase(), p);
            }
        }
    }

    let lib_root_path = (!library_root.is_empty()).then(|| Path::new(library_root));
    let mut obsolete_sync_rels: Vec<String> = Vec::new();
    let mut skipped_identical: HashSet<String> = HashSet::new();

    if let Ok(rd) = fs::read_dir(dest_dir) {
        for ent in rd.flatten() {
            let p = ent.path();
            let name = ent.file_name().to_string_lossy().to_string();
            let lower = name.to_ascii_lowercase();
            if preserved_in_place.contains(&lower) {
                skipped_identical.insert(lower);
                continue;
            }
            if p.is_file()
                && (is_comic_archive_ext(&p)
                    || name.eq_ignore_ascii_case("ComicInfo.xml")
                    || is_series_cover_filename(&name))
            {
                if let Some(staged_match) = staged_files.get(&lower) {
                    if files_byte_identical(&p, staged_match)
                        || (is_comic_archive_ext(&p)
                            && cbz_contents_semantically_identical(&p, staged_match))
                    {
                        skipped_identical.insert(lower);
                        continue;
                    }
                    let _ = fs::remove_file(&p);
                } else {
                    let _ = fs::remove_file(&p);
                    if let Some(root) = lib_root_path {
                        let rel = crate::core::util::normalize_rel_path(root, &p);
                        if !rel.is_empty() && !rel.starts_with("..") {
                            obsolete_sync_rels.push(rel);
                        }
                    }
                }
            }
        }
    }

    for (lower, src) in staged_files {
        if skipped_identical.contains(&lower) {
            continue;
        }
        if let Some(fname) = src.file_name() {
            fs::copy(&src, dest_dir.join(fname))?;
        }
    }

    if !obsolete_sync_rels.is_empty() {
        let _ = crate::core::sync::manager::emit_delete(obsolete_sync_rels);
    }
    Ok(())
}

/// Inspects an existing Encrypted Vault comic series for editing / reordering / appending chapters.
pub fn inspect_vault_comic_organize(series_id: &str) -> Result<ComicOrganizePreview> {
    let series = vault::inspect_vault_comic_series(series_id)?;
    let mut chapters: Vec<ComicOrganizeChapter> = Vec::with_capacity(series.volumes.len());
    let mut total_pages = 0u32;
    let mut total_size_bytes = 0u64;

    for (i, vol) in series.volumes.iter().enumerate() {
        let seq = i + 1;
        let num = vol
            .number_sort
            .map(|n| {
                if (n - n.round()).abs() < 1e-6 {
                    format!("{}", n.round() as i64)
                } else {
                    format!("{}", n)
                }
            })
            .unwrap_or_else(|| extract_chapter_number_hint(&vol.title, seq));
        total_pages += vol.page_count;
        total_size_bytes += vol.size_bytes;
        chapters.push(ComicOrganizeChapter {
            id: format!("vch_{}", seq),
            source_kind: "vault_cbz".to_string(),
            source_path: vol.abs_path.clone(),
            inner_path: String::new(),
            title: normalize_unified_chapter_title(&vol.title),
            number_label: num,
            page_count: vol.page_count,
            formats_summary: "隐私空间 CBZ".to_string(),
            size_bytes: vol.size_bytes,
        });
    }

    let detected_cover_path = if series.cover_volume_kind == "file"
        && !series.cover_volume_path.is_empty()
    {
        Some(series.cover_volume_path.clone())
    } else {
        None
    };
    let detected_cover_label = if detected_cover_path.is_some() {
        "已加载隐私空间原封面".to_string()
    } else {
        "未设置独立封面（保存时默认取第 1 话首图）".to_string()
    };
    let cover_preview_bytes = crate::core::comic::read_cover_bytes(
        &series.cover_volume_path,
        &series.cover_volume_kind,
    )
    .ok()
    .flatten();

    Ok(ComicOrganizePreview {
        source_paths: vec![format!("vault_comic://{}", series_id)],
        inferred_title: series.title,
        inferred_author: series.author,
        inferred_description: series.description,
        inferred_tags: series.tags,
        inferred_manga_rtl: series.manga_rtl_hint,
        inferred_webtoon: series.webtoon_hint,
        detected_cover_path,
        detected_cover_label,
        cover_preview_bytes,
        total_pages,
        total_size_bytes,
        chapters,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::api::models::{ChapterTitleOverride, ComicChapterBuildSpec};
    use crate::core::{comic, novel};

    const TINY_PNG: &[u8] = &[
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44,
        0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x00, 0x00, 0x00, 0x90,
        0x77, 0x53, 0xDE,
    ];

    #[test]
    fn epub_organizer_splits_gbk_txt_infers_meta_and_roundtrips_via_novel_reader() {
        let base = std::env::temp_dir().join(format!("aio_org_epub_test_{}", now_ms()));
        let lib = base.join("Library");
        let export = base.join("Export");
        fs::create_dir_all(lib.join("Novels")).unwrap();
        fs::create_dir_all(&export).unwrap();

        let txt_src = base.join("《星海漂流》作者：林澜.txt");
        let raw_text = "书名：星海漂流\n作者：林澜\n标签：科幻,冒险\n简介：一场跨越旧轨道星环的孤独航行。\n\n\
序章 启航\n\u{3000}\u{3000}引擎在零下两百度的真空里缓缓点亮。\n\n\
第一章 轨道灯塔\n\u{3000}\u{3000}窗外掠过一排排沉睡的信号浮标。\n\u{3000}\u{3000}无线电里传来熟悉旋律。\n\n\
第二章 废弃章节广告\n求月票求收藏！\n\n\
第三章 彼岸星港\n\u{3000}\u{3000}终于抵达了终点。\n";
        let (encoded_gbk, _, _) = GB18030.encode(raw_text);
        fs::write(&txt_src, encoded_gbk.as_ref()).unwrap();
        fs::write(base.join("cover.png"), TINY_PNG).unwrap();

        let preview = preview_epub_organize(
            &txt_src.to_string_lossy(),
            "auto",
            None,
            50,
            true,
        )
        .unwrap();
        assert_eq!(preview.detected_encoding, "GB18030 / GBK");
        assert_eq!(preview.inferred_title, "星海漂流");
        assert_eq!(preview.inferred_author, "林澜");
        assert!(preview.inferred_description.contains("旧轨道星环"));
        assert_eq!(preview.inferred_tags, vec!["科幻", "冒险"]);
        assert!(preview.inferred_cover_path.is_some());
        assert_eq!(preview.chapters.len(), 5); // header + 序章 + 第一章 + 第二章 + 第三章

        // Exclude header (index 0) and ad chapter (index 3), rename chapter 4
        let res = build_epub_from_source(EpubBuildRequest {
            source_path: txt_src.to_string_lossy().to_string(),
            rule_preset: "auto".to_string(),
            custom_regex: None,
            max_heading_len: 50,
            strip_indent: true,
            title: "星海漂流".to_string(),
            author: "林澜".to_string(),
            description: "跨星环之旅".to_string(),
            tags: vec!["科幻".to_string(), "短篇".to_string()],
            language: "zh-CN".to_string(),
            cover_path: preview.inferred_cover_path.clone(),
            cover_bytes: None,
            cover_ext: None,
            excluded_chapter_indices: vec![0, 3],
            chapter_title_overrides: vec![ChapterTitleOverride {
                index: 4,
                title: "终章 彼岸星港".to_string(),
            }],
            output_mode: "library_and_export".to_string(),
            library_root: lib.to_string_lossy().to_string(),
            export_dir: Some(export.to_string_lossy().to_string()),
        })
        .unwrap();

        assert_eq!(res.chapter_count, 3);
        assert_eq!(res.output_paths.len(), 2);

        // Verify EPUB 3 ZIP structure: first entry uncompressed mimetype
        let epub_path = lib.join("Novels").join("星海漂流.epub");
        assert!(epub_path.is_file());
        {
            let mut z = ZipArchive::new(File::open(&epub_path).unwrap()).unwrap();
            let first = z.by_index(0).unwrap();
            assert_eq!(first.name(), "mimetype");
            assert_eq!(first.compression(), CompressionMethod::Stored);
        }

        // Verify roundtrip read-back via AiO's novel scanner & TOC/chapter reader
        let scanned = novel::scan_novels_dir(&lib, &lib.join("Novels"));
        assert_eq!(scanned.len(), 1);
        assert_eq!(scanned[0].title, "星海漂流");
        assert_eq!(scanned[0].author, "林澜");
        assert!(scanned[0].has_embedded_cover);

        let toc = novel::get_toc(&scanned[0].abs_path, "epub").unwrap();
        assert_eq!(toc.chapters.len(), 3);
        assert_eq!(toc.chapters[0].title, "序章 启航");
        assert_eq!(toc.chapters[2].title, "终章 彼岸星港");
        assert_eq!(toc.tags, vec!["科幻", "短篇"]);

        let ch1 = novel::get_chapter(&scanned[0].abs_path, "epub", 1).unwrap();
        assert!(ch1.paragraphs.iter().any(|p| p.contains("信号浮标")));

        let cov = novel::get_novel_cover_bytes(&scanned[0].abs_path, "epub", None).unwrap();
        assert_eq!(cov.as_deref(), Some(TINY_PNG));

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn comic_organizer_packs_dir_and_zip_and_7z_losslessly_with_comicinfo_and_avif() {
        let base = std::env::temp_dir().join(format!("aio_org_comic_test_{}", now_ms()));
        let lib = base.join("Library");
        fs::create_dir_all(lib.join("Comics")).unwrap();

        let avif_bytes = crate::core::avif::tests::SAMPLE_QUADRANT_AVIF;

        // Build raw comic directory with AVIF cover + 2 image chapter folders
        let raw_dir = base.join("蓝溪测试原稿");
        fs::create_dir_all(raw_dir.join("第2话 远行")).unwrap();
        fs::create_dir_all(raw_dir.join("第1话 初遇")).unwrap();
        fs::write(raw_dir.join("cover.avif"), avif_bytes).unwrap();
        fs::write(raw_dir.join("第1话 初遇").join("1.avif"), avif_bytes).unwrap();
        fs::write(raw_dir.join("第1话 初遇").join("2.png"), TINY_PNG).unwrap();
        fs::write(raw_dir.join("第2话 远行").join("01.png"), TINY_PNG).unwrap();

        let preview = inspect_comic_organize(vec![raw_dir.to_string_lossy().to_string()]).unwrap();
        assert_eq!(preview.inferred_title, "蓝溪测试原稿");
        assert_eq!(preview.chapters.len(), 2);
        assert_eq!(preview.chapters[0].title, "1 初遇");
        assert_eq!(preview.chapters[0].number_label, "1");
        assert_eq!(preview.chapters[0].page_count, 2);
        assert!(preview.detected_cover_path.is_some());
        // AVIF cover preview must be decoded to BMP for Flutter display
        assert!(preview
            .cover_preview_bytes
            .as_ref()
            .map(|b| b.starts_with(b"BM"))
            .unwrap_or(false));

        let specs: Vec<ComicChapterBuildSpec> = preview
            .chapters
            .iter()
            .map(|c| ComicChapterBuildSpec {
                source_kind: c.source_kind.clone(),
                source_path: c.source_path.clone(),
                inner_path: c.inner_path.clone(),
                title: c.title.clone(),
                number_label: c.number_label.clone(),
            })
            .collect();

        let res = build_comic_cbz_series(ComicBuildRequest {
            series_title: "蓝溪测试".to_string(),
            author: "木头".to_string(),
            description: "温暖的治愈番外".to_string(),
            tags: vec!["国漫".to_string(), "治愈".to_string()],
            manga_rtl: false,
            webtoon: true,
            auto_prefix_number: true,
            cover_path: preview.detected_cover_path.clone(),
            cover_bytes: None,
            cover_ext: None,
            use_first_page_as_cover: false,
            chapters: specs,
            output_mode: "library".to_string(),
            library_root: lib.to_string_lossy().to_string(),
            export_dir: None,
            overwrite_series_dir: None,
            overwrite_vault_series_id: None,
        })
        .unwrap();

        assert_eq!(res.chapter_count, 2);
        assert_eq!(res.total_pages, 3);

        // Verify lossless AVIF bytes on disk and ZIP_STORED inside CBZ
        let series_dir = lib.join("Comics").join("蓝溪测试");
        assert_eq!(fs::read(series_dir.join("cover.avif")).unwrap(), avif_bytes);
        let ch1_cbz = series_dir.join("001 - 初遇.cbz");
        assert!(ch1_cbz.is_file());
        {
            let mut z = ZipArchive::new(File::open(&ch1_cbz).unwrap()).unwrap();
            let mut page1 = z.by_name("001.avif").unwrap();
            assert_eq!(page1.compression(), CompressionMethod::Stored);
            let mut raw = Vec::new();
            page1.read_to_end(&mut raw).unwrap();
            assert_eq!(raw, avif_bytes);
        }

        // Verify roundtrip scan in AiO comic scanner
        let scanned = comic::scan_comics_dir(&lib, &lib.join("Comics"));
        assert_eq!(scanned.len(), 1);
        let s = &scanned[0];
        assert_eq!(s.title, "蓝溪测试");
        assert_eq!(s.author, "木头");
        assert!(s.webtoon_hint);
        assert!(!s.manga_rtl_hint);
        assert_eq!(s.volumes.len(), 2);
        assert_eq!(s.volumes[0].title, "1 初遇");
        assert_eq!(s.volumes[1].title, "2 远行");

        // Also verify 7z multi-chapter inspection & Vault build
        let sevenz_path = base.join("bundle.7z");
        sevenz_rust2::compress_to_path(&raw_dir, &sevenz_path).unwrap();
        let prev_7z =
            inspect_comic_organize(vec![sevenz_path.to_string_lossy().to_string()]).unwrap();
        assert_eq!(prev_7z.chapters.len(), 2);
        assert!(prev_7z.detected_cover_path.is_some());

        let _vault_guard = vault::test_vault_lock_for_external();
        let vlib = base.join("VaultLib");
        fs::create_dir_all(&vlib).unwrap();
        let _ = vault::setup_vault(&vlib, "pass123").unwrap();
        let specs_7z: Vec<ComicChapterBuildSpec> = prev_7z
            .chapters
            .iter()
            .map(|c| ComicChapterBuildSpec {
                source_kind: c.source_kind.clone(),
                source_path: c.source_path.clone(),
                inner_path: c.inner_path.clone(),
                title: c.title.clone(),
                number_label: c.number_label.clone(),
            })
            .collect();
        let vres = build_comic_cbz_series(ComicBuildRequest {
            series_title: "七压漫画".to_string(),
            author: "测试".to_string(),
            description: String::new(),
            tags: vec!["冒险".to_string()],
            manga_rtl: true,
            webtoon: false,
            auto_prefix_number: true,
            cover_path: prev_7z.detected_cover_path.clone(),
            cover_bytes: None,
            cover_ext: None,
            use_first_page_as_cover: false,
            chapters: specs_7z,
            output_mode: "vault".to_string(),
            library_root: vlib.to_string_lossy().to_string(),
            export_dir: None,
            overwrite_series_dir: None,
            overwrite_vault_series_id: None,
        })
        .unwrap();
        assert!(vres.imported_to_vault);
        let vscan = vault::scan_vault_library().unwrap();
        assert_eq!(vscan.comics.len(), 1);
        assert_eq!(vscan.comics[0].title, "七压漫画");
        assert!(vscan.comics[0].manga_rtl_hint);
        assert_eq!(vscan.comics[0].volumes.len(), 2);
        vault::lock_vault();

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn pasted_web_novel_cleans_artifacts_stitches_chapters_and_builds_standard_epub3() {
        use crate::api::models::ManualEpubChapterInput;

        let base = std::env::temp_dir().join(format!("aio_org_paste_test_{}", now_ms()));
        let lib = base.join("Library");
        fs::create_dir_all(lib.join("Novels")).unwrap();

        // 1. Multi-chapter web copy with zero-width chars, NBSP, CRLF, and header metadata
        let web_full = "书名：雨夜便利店\r\n作者：青灯\r\n简介：深夜两点的最后一班电车。\r\n\r\n\
第一章\u{00A0}玻璃门\u{200B}\r\n\u{3000}\u{3000}风铃响了一下。\r\n\r\n\
第二章 热关东煮\r\n\u{3000}\u{3000}白雾漫过柜台。";
        let parsed = parse_pasted_novel_text(web_full, "auto", None, 50, true).unwrap();
        assert_eq!(parsed.inferred_title, "雨夜便利店");
        assert_eq!(parsed.inferred_author, "青灯");
        assert!(parsed.inferred_description.contains("最后一班电车"));
        // header block + ch1 + ch2
        assert_eq!(parsed.chapters.len(), 3);
        assert!(!parsed.chapters[1].title.contains('\u{200B}'));

        // 2. Single-chapter clipboard paste with duplicate heading line
        let single_clip = "番外 晴天\u{200B}\n番外 晴天\n\u{3000}\u{3000}清晨阳光洒在街角。\n\n\u{3000}\u{3000}故事未完。";
        let extra = parse_pasted_novel_text(single_clip, "single_chapter", None, 50, true).unwrap();
        assert_eq!(extra.chapters.len(), 1);
        assert_eq!(extra.chapters[0].title, "番外 晴天");
        assert_eq!(extra.chapters[0].paragraph_count, 2);

        // 3. Stitch selected chapters and build standard EPUB 3
        let mut stitched = vec![
            ManualEpubChapterInput {
                title: parsed.chapters[1].title.clone(),
                body: parsed.chapters[1].body.clone(),
                source_epub_chapter_index: None,
                body_modified: true,
            },
            ManualEpubChapterInput {
                title: parsed.chapters[2].title.clone(),
                body: parsed.chapters[2].body.clone(),
                source_epub_chapter_index: None,
                body_modified: true,
            },
            ManualEpubChapterInput {
                title: extra.chapters[0].title.clone(),
                body: extra.chapters[0].body.clone(),
                source_epub_chapter_index: None,
                body_modified: true,
            },
        ];
        // Ensure divider line works too
        stitched[2].body.push_str("\n---\n尾声。");

        let res = build_epub_from_chapters(EpubChaptersBuildRequest {
            title: "雨夜便利店".to_string(),
            author: "青灯".to_string(),
            description: "深夜故事集".to_string(),
            tags: vec!["短篇".to_string(), "治愈".to_string()],
            language: "zh-CN".to_string(),
            strip_indent: true,
            source_epub_path: None,
            keep_source_cover: false,
            cover_path: None,
            cover_bytes: Some(TINY_PNG.to_vec()),
            cover_ext: Some("png".to_string()),
            chapters: stitched,
            output_mode: "library".to_string(),
            library_root: lib.to_string_lossy().to_string(),
            export_dir: None,
            overwrite_target_path: None,
            overwrite_vault_novel_id: None,
        })
        .unwrap();
        assert_eq!(res.chapter_count, 3);
        assert_eq!(res.output_paths.len(), 1);

        let scanned = novel::scan_novels_dir(&lib, &lib.join("Novels"));
        assert_eq!(scanned.len(), 1);
        assert_eq!(scanned[0].title, "雨夜便利店");
        assert!(scanned[0].has_embedded_cover);

        // 4. Re-open the generated EPUB, edit chapter 2, append chapter 4, and overwrite in-place!
        let epub_file = scanned[0].abs_path.clone();
        let opened = inspect_existing_epub(&epub_file).unwrap();
        assert_eq!(opened.title, "雨夜便利店");
        assert!(opened.has_cover);
        assert_eq!(opened.chapters.len(), 3);

        let mut edited_chapters: Vec<ManualEpubChapterInput> = opened
            .chapters
            .iter()
            .map(|c| ManualEpubChapterInput {
                title: c.title.clone(),
                body: c.body.clone(),
                source_epub_chapter_index: Some(c.source_index),
                body_modified: false,
            })
            .collect();
        edited_chapters[1].title = "第二章 热关东煮（修订）".to_string();
        edited_chapters[1].body = "重新校对过的温暖对话。".to_string();
        edited_chapters[1].body_modified = true;
        edited_chapters.push(ManualEpubChapterInput {
            title: "第三章 追更的新章节".to_string(),
            body: "清晨的第一缕阳光照进便利店。".to_string(),
            source_epub_chapter_index: None,
            body_modified: true,
        });

        let ov = build_epub_from_chapters(EpubChaptersBuildRequest {
            title: opened.title.clone(),
            author: opened.author.clone(),
            description: opened.description.clone(),
            tags: opened.tags.clone(),
            language: "zh-CN".to_string(),
            strip_indent: true,
            source_epub_path: Some(epub_file.clone()),
            keep_source_cover: true,
            cover_path: None,
            cover_bytes: None,
            cover_ext: None,
            chapters: edited_chapters,
            output_mode: "overwrite".to_string(),
            library_root: lib.to_string_lossy().to_string(),
            export_dir: None,
            overwrite_target_path: Some(epub_file.clone()),
            overwrite_vault_novel_id: None,
        })
        .unwrap();
        assert_eq!(ov.chapter_count, 4);

        let toc2 = novel::get_toc(&epub_file, "epub").unwrap();
        assert_eq!(toc2.chapters.len(), 4);
        assert_eq!(toc2.chapters[1].title, "第二章 热关东煮（修订）");
        assert_eq!(toc2.chapters[3].title, "第三章 追更的新章节");
        let cov_after = novel::get_novel_cover_bytes(&epub_file, "epub", None).unwrap();
        assert_eq!(cov_after.as_deref(), Some(TINY_PNG));

        // 5. Verify in-place Comic overwrite removes deleted chapters and preserves appended ones!
        let comics_dir = lib.join("Comics").join("追更漫画");
        fs::create_dir_all(comics_dir.join("raw_ch1")).unwrap();
        fs::create_dir_all(comics_dir.join("raw_ch2")).unwrap();
        fs::write(comics_dir.join("raw_ch1").join("01.png"), TINY_PNG).unwrap();
        fs::write(comics_dir.join("raw_ch2").join("01.png"), TINY_PNG).unwrap();
        let cprev = inspect_comic_organize(vec![comics_dir.to_string_lossy().to_string()]).unwrap();
        let cspecs: Vec<ComicChapterBuildSpec> = cprev
            .chapters
            .iter()
            .map(|c| ComicChapterBuildSpec {
                source_kind: c.source_kind.clone(),
                source_path: c.source_path.clone(),
                inner_path: c.inner_path.clone(),
                title: c.title.clone(),
                number_label: c.number_label.clone(),
            })
            .collect();
        let target_series = lib.join("Comics").join("测试连载");
        build_comic_cbz_series(ComicBuildRequest {
            series_title: "测试连载".to_string(),
            author: "画师".to_string(),
            description: String::new(),
            tags: vec![],
            manga_rtl: true,
            webtoon: false,
            auto_prefix_number: true,
            cover_path: None,
            cover_bytes: None,
            cover_ext: None,
            use_first_page_as_cover: true,
            chapters: cspecs,
            output_mode: "overwrite".to_string(),
            library_root: lib.to_string_lossy().to_string(),
            export_dir: None,
            overwrite_series_dir: Some(target_series.to_string_lossy().to_string()),
            overwrite_vault_series_id: None,
        })
        .unwrap();
        let sc1 = comic::scan_comics_dir(&lib, &lib.join("Comics"));
        let ser = sc1.iter().find(|s| s.title == "测试连载").unwrap();
        assert_eq!(ser.volumes.len(), 2);

        // Re-open existing series, drop ch1, append ch3, overwrite in-place -> old 001.cbz cleaned!
        let ch3_dir = base.join("第3话 新章");
        fs::create_dir_all(&ch3_dir).unwrap();
        fs::write(ch3_dir.join("01.png"), TINY_PNG).unwrap();
        let existing_prev =
            inspect_comic_organize(vec![target_series.to_string_lossy().to_string()]).unwrap();
        let extra_prev = inspect_comic_organize(vec![ch3_dir.to_string_lossy().to_string()]).unwrap();
        let updated_specs = vec![
            ComicChapterBuildSpec {
                source_kind: existing_prev.chapters[1].source_kind.clone(),
                source_path: existing_prev.chapters[1].source_path.clone(),
                inner_path: existing_prev.chapters[1].inner_path.clone(),
                title: "第2话".to_string(),
                number_label: "2".to_string(),
            },
            ComicChapterBuildSpec {
                source_kind: extra_prev.chapters[0].source_kind.clone(),
                source_path: extra_prev.chapters[0].source_path.clone(),
                inner_path: extra_prev.chapters[0].inner_path.clone(),
                title: "第3话 新章".to_string(),
                number_label: "3".to_string(),
            },
        ];
        build_comic_cbz_series(ComicBuildRequest {
            series_title: "测试连载".to_string(),
            author: "画师".to_string(),
            description: "已追更".to_string(),
            tags: vec!["连载".to_string()],
            manga_rtl: true,
            webtoon: false,
            auto_prefix_number: true,
            cover_path: existing_prev.detected_cover_path.clone(),
            cover_bytes: None,
            cover_ext: None,
            use_first_page_as_cover: false,
            chapters: updated_specs,
            output_mode: "overwrite".to_string(),
            library_root: lib.to_string_lossy().to_string(),
            export_dir: None,
            overwrite_series_dir: Some(target_series.to_string_lossy().to_string()),
            overwrite_vault_series_id: None,
        })
        .unwrap();
        let sc2 = comic::scan_comics_dir(&lib, &lib.join("Comics"));
        let ser2 = sc2.iter().find(|s| s.title == "测试连载").unwrap();
        assert_eq!(ser2.volumes.len(), 2);
        assert_eq!(ser2.volumes[0].title, "第2话");
        assert_eq!(ser2.volumes[1].title, "第3话 新章");

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn unified_chapter_title_normalizer_is_strict_and_accurate() {
        // Explicit Chinese / English / numeric prefixes
        assert_eq!(normalize_unified_chapter_title("第66章"), "66");
        assert_eq!(normalize_unified_chapter_title("第 71 章"), "71");
        assert_eq!(normalize_unified_chapter_title("第六十六章 逃亡"), "66 逃亡");
        assert_eq!(normalize_unified_chapter_title("第66章：逃亡"), "66 逃亡");
        assert_eq!(normalize_unified_chapter_title("第12.5话 特典"), "12.5 特典");
        assert_eq!(normalize_unified_chapter_title("第01話 迷宫干"), "1 迷宫干");
        assert_eq!(normalize_unified_chapter_title("Chapter 66: Escape"), "66 Escape");
        assert_eq!(normalize_unified_chapter_title("Ch.12.5 Bonus"), "12.5 Bonus");
        assert_eq!(normalize_unified_chapter_title("EP 03"), "3");
        assert_eq!(normalize_unified_chapter_title("001"), "1");
        assert_eq!(normalize_unified_chapter_title("012.5"), "12.5");
        assert_eq!(normalize_unified_chapter_title("001_迷宫干"), "1 迷宫干");
        assert_eq!(normalize_unified_chapter_title("001 - 第1话 初遇"), "1 初遇");
        assert_eq!(normalize_unified_chapter_title("013 - 第12.5话 特典"), "12.5 特典");
        assert_eq!(normalize_unified_chapter_title("001 人间有神兽，来自九重天。"), "1 人间有神兽，来自九重天。");
        assert_eq!(normalize_unified_chapter_title("051 - 411 百鸟朝凤新年会"), "411 百鸟朝凤新年会");
        assert_eq!(normalize_unified_chapter_title("064 - 424 天庭的召唤"), "424 天庭的召唤");
        assert_eq!(normalize_unified_chapter_title("第二卷 第1章 重逢"), "卷2 · 1 重逢");

        // Strict preservation: never misparse unnumbered or prose titles
        assert_eq!(normalize_unified_chapter_title("序章 启航"), "序章 启航");
        assert_eq!(normalize_unified_chapter_title("楔子"), "楔子");
        assert_eq!(normalize_unified_chapter_title("后记"), "后记");
        assert_eq!(normalize_unified_chapter_title("番外：婚礼"), "番外：婚礼");
        assert_eq!(normalize_unified_chapter_title("三体世界"), "三体世界");
        assert_eq!(normalize_unified_chapter_title("2077年的雨"), "2077年的雨");
        assert_eq!(normalize_unified_chapter_title("2077 年的雨"), "2077 年的雨");
        assert_eq!(normalize_unified_chapter_title("3 天的约定"), "3 天的约定");
        assert_eq!(normalize_unified_chapter_title("第一印象"), "第一印象");
        assert_eq!(normalize_unified_chapter_title("第一节课"), "第一节课");
        assert_eq!(normalize_unified_chapter_title("1984"), "1984");
    }

    #[test]
    fn replacing_single_chapter_in_legacy_comic_preserves_untouched_chapters_without_resync() {
        let base = std::env::temp_dir().join(format!("aio_org_no_resync_{}", now_ms()));
        let lib = base.join("Library");
        let series_dir = lib.join("Comics").join("蓝溪测试");
        fs::create_dir_all(&series_dir).unwrap();
        fs::write(lib.join(".sync-root"), "ok\n").unwrap();

        // Create 3 legacy CBZ chapters with pre-v60 filenames (`001 - 第001话.cbz`) and
        // non-deterministic old ZIP timestamps, plus series-level ComicInfo.xml & cover.png.
        let tiny_png_a: &[u8] = &[
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48,
            0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x00, 0x00,
            0x00, 0x90, 0x77, 0x53, 0xDE,
        ];
        let tiny_png_b: &[u8] = &[
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48,
            0x44, 0x52, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x02, 0x08, 0x02, 0x00, 0x00,
            0x00, 0xFD, 0xD4, 0x9A, 0x73,
        ];
        fs::write(series_dir.join("cover.png"), tiny_png_a).unwrap();
        fs::write(
            series_dir.join("ComicInfo.xml"),
            "<ComicInfo><Series>蓝溪测试</Series><Writer>木头</Writer><Format>Webtoon</Format></ComicInfo>",
        )
        .unwrap();

        let legacy_files = [
            ("001 - 第001话 启程.cbz", "第001话 启程", "1"),
            ("002 - 第002话 医者.cbz", "第002话 医者", "2"),
            ("003 - 第003话 再会.cbz", "第003话 再会", "3"),
        ];
        for (fname, title, num) in legacy_files {
            let f = File::create(series_dir.join(fname)).unwrap();
            let mut z = ZipWriter::new(f);
            let old_opt = SimpleFileOptions::default()
                .compression_method(CompressionMethod::Stored)
                .last_modified_time(zip::DateTime::from_date_and_time(2023, 5, 1, 8, 0, 0).unwrap());
            z.start_file("ComicInfo.xml", old_opt).unwrap();
            z.write_all(
                format!(
                    "<ComicInfo><Series>蓝溪测试</Series><Title>{}</Title><Number>{}</Number></ComicInfo>",
                    title, num
                )
                .as_bytes(),
            )
            .unwrap();
            z.start_file("001.png", old_opt).unwrap();
            z.write_all(tiny_png_a).unwrap();
            z.finish().unwrap();
        }

        let ch1_path = series_dir.join("001 - 第001话 启程.cbz");
        let ch3_path = series_dir.join("003 - 第003话 再会.cbz");
        let ch1_bytes_before = fs::read(&ch1_path).unwrap();
        let ch3_bytes_before = fs::read(&ch3_path).unwrap();
        let ch1_mtime_before = fs::metadata(&ch1_path).unwrap().modified().unwrap();
        let ch3_mtime_before = fs::metadata(&ch3_path).unwrap().modified().unwrap();

        // Prepare replacement raw folder for ONLY Chapter 2 with fixed image (`tiny_png_b`)
        let fixed_ch2_dir = base.join("ch2_fixed");
        fs::create_dir_all(&fixed_ch2_dir).unwrap();
        fs::write(fixed_ch2_dir.join("001.png"), tiny_png_b).unwrap();

        let prev =
            inspect_comic_organize(vec![series_dir.to_string_lossy().to_string()]).unwrap();
        assert_eq!(prev.chapters.len(), 3);

        // Replace ONLY Chapter 2 while keeping Chapters 1 and 3 untouched (even with updated series metadata!)
        let specs = vec![
            ComicChapterBuildSpec {
                source_kind: prev.chapters[0].source_kind.clone(),
                source_path: prev.chapters[0].source_path.clone(),
                inner_path: prev.chapters[0].inner_path.clone(),
                title: prev.chapters[0].title.clone(),
                number_label: prev.chapters[0].number_label.clone(),
            },
            ComicChapterBuildSpec {
                source_kind: "dir".to_string(),
                source_path: fixed_ch2_dir.to_string_lossy().to_string(),
                inner_path: String::new(),
                title: prev.chapters[1].title.clone(),
                number_label: prev.chapters[1].number_label.clone(),
            },
            ComicChapterBuildSpec {
                source_kind: prev.chapters[2].source_kind.clone(),
                source_path: prev.chapters[2].source_path.clone(),
                inner_path: prev.chapters[2].inner_path.clone(),
                title: prev.chapters[2].title.clone(),
                number_label: prev.chapters[2].number_label.clone(),
            },
        ];

        build_comic_cbz_series(ComicBuildRequest {
            series_title: "蓝溪测试".to_string(),
            author: "木头 / 孙呱".to_string(), // modified series metadata!
            description: "修改后的简介".to_string(),
            tags: vec!["国漫".to_string()],
            manga_rtl: false,
            webtoon: true,
            auto_prefix_number: true,
            cover_path: prev.detected_cover_path.clone(),
            cover_bytes: None,
            cover_ext: None,
            use_first_page_as_cover: false,
            chapters: specs,
            output_mode: "overwrite".to_string(),
            library_root: lib.to_string_lossy().to_string(),
            export_dir: None,
            overwrite_series_dir: Some(series_dir.to_string_lossy().to_string()),
            overwrite_vault_series_id: None,
        })
        .unwrap();

        // Untouched Chapter 1 AND Chapter 3 MUST keep their exact legacy filenames, bytes, and mtimes!
        assert!(ch1_path.is_file(), "Chapter 1 legacy filename must be preserved untouched");
        assert!(ch3_path.is_file(), "Chapter 3 legacy filename must be preserved untouched");
        assert_eq!(fs::read(&ch1_path).unwrap(), ch1_bytes_before);
        assert_eq!(fs::read(&ch3_path).unwrap(), ch3_bytes_before);
        assert_eq!(fs::metadata(&ch1_path).unwrap().modified().unwrap(), ch1_mtime_before);
        assert_eq!(fs::metadata(&ch3_path).unwrap().modified().unwrap(), ch3_mtime_before);

        // Chapter 2 was replaced cleanly and contains the fixed image (`tiny_png_b`)
        let scanned = comic::scan_comics_dir(&lib, &lib.join("Comics"));
        assert_eq!(scanned.len(), 1);
        assert_eq!(scanned[0].volumes.len(), 3);
        let ch2_bytes = comic::read_page_raw_bytes(
            &scanned[0].volumes[1].abs_path,
            &scanned[0].volumes[1].kind,
            0,
        )
        .unwrap();
        assert_eq!(ch2_bytes, tiny_png_b);

        // Deterministic packing check: re-packing fixed_ch2_dir twice produces 100% byte-identical CBZ!
        let det_a = base.join("det_a.cbz");
        let det_b = base.join("det_b.cbz");
        pack_dir_to_standard_cbz(
            &fixed_ch2_dir, &det_a, "蓝溪测试", "2 医者", "2", "木头", "", &[], false, true, false,
        )
        .unwrap();
        std::thread::sleep(std::time::Duration::from_millis(20));
        pack_dir_to_standard_cbz(
            &fixed_ch2_dir, &det_b, "蓝溪测试", "2 医者", "2", "木头", "", &[], false, true, false,
        )
        .unwrap();
        assert_eq!(fs::read(&det_a).unwrap(), fs::read(&det_b).unwrap());

        let _ = fs::remove_dir_all(&base);
    }
}

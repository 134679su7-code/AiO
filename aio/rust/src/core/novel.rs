use crate::api::models::{
    NovelChapterContent, NovelChapterMeta, NovelContentBlock, NovelItem, NovelSearchMatch,
    NovelTocResult,
};
use crate::core::util::{
    decode_text_bytes, find_sibling_cover, is_hidden_or_junk, is_novel_ext, make_stable_id,
    modified_ms, natural_cmp, normalize_rel_path,
};
use anyhow::{anyhow, Result};
use base64::Engine as _;
use quick_xml::events::Event;
use quick_xml::Reader;
use regex::Regex;
use std::collections::HashMap;
use std::fs::{self, File};
use std::io::{BufRead, BufReader, Read};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};
use walkdir::WalkDir;
use zip::ZipArchive;

pub fn scan_novels_dir(library_root: &Path, novels_root: &Path) -> Vec<NovelItem> {
    let mut novels = Vec::new();
    if !novels_root.is_dir() {
        return novels;
    }

    for entry in WalkDir::new(novels_root)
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
        let Some(fmt) = is_novel_ext(path) else {
            continue;
        };
        if let Ok(item) = parse_novel_item(library_root, novels_root, path, fmt) {
            novels.push(item);
        }
    }

    novels.sort_by(|a, b| natural_cmp(&a.folder, &b.folder).then_with(|| natural_cmp(&a.title, &b.title)));
    novels
}

fn parse_novel_item(library_root: &Path, novels_root: &Path, path: &Path, fmt: &str) -> Result<NovelItem> {
    let meta = fs::metadata(path)?;
    let rel_path = normalize_rel_path(library_root, path);
    let abs_path = path.to_string_lossy().to_string();
    let folder = path
        .parent()
        .map(|p| normalize_rel_path(novels_root, p))
        .unwrap_or_default();

    let fallback_title = path
        .file_stem()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_else(|| "未命名小说".to_string());

    let mut title = fallback_title;
    let mut author = if folder.is_empty() {
        "未知作者".to_string()
    } else {
        folder.split('/').next_back().unwrap_or("未知作者").to_string()
    };
    let mut has_embedded_cover = false;

    if fmt == "epub" {
        if let Ok(epub_meta) = load_epub_structure_cached(path) {
            if !epub_meta.title.trim().is_empty() {
                title = epub_meta.title.clone();
            }
            if !epub_meta.author.trim().is_empty() {
                author = epub_meta.author.clone();
            }
            has_embedded_cover = epub_meta.cover_href.is_some();
        }
    } else if fmt == "md" {
        if let Ok(fm) = read_md_front_matter_quick(path) {
            if !fm.title.trim().is_empty() {
                title = fm.title.clone();
            }
            if !fm.author.trim().is_empty() {
                author = fm.author.clone();
            }
            if let Some(ref cov) = fm.cover {
                if cov.starts_with("data:") || resolve_local_md_image_path(path, cov).is_some() {
                    has_embedded_cover = true;
                }
            }
        }
    }

    // Optional sidecar .meta.json (from future AI ingest tool)
    let sidecar = path.with_extension("meta.json");
    if sidecar.is_file() {
        if let Ok(raw) = fs::read_to_string(&sidecar) {
            if let Ok(v) = serde_json::from_str::<serde_json::Value>(&raw) {
                if let Some(t) = v.get("title").and_then(|x| x.as_str()) {
                    if !t.trim().is_empty() {
                        title = t.trim().to_string();
                    }
                }
                if let Some(a) = v.get("author").and_then(|x| x.as_str()) {
                    if !a.trim().is_empty() {
                        author = a.trim().to_string();
                    }
                }
            }
        }
    }

    let cover_path = find_sibling_cover(path);

    Ok(NovelItem {
        id: make_stable_id("nvl", &rel_path),
        rel_path,
        abs_path,
        folder,
        title,
        author,
        format: fmt.to_string(),
        cover_path,
        has_embedded_cover,
        size_bytes: meta.len(),
        modified_ms: modified_ms(&meta),
    })
}

fn txt_chapter_regex() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(
            r"^\s*(?:(?:正文\s*)?第[零〇一二三四五六七八九十百千万两0-9]{1,8}[章节回卷集部篇节](?:[\s：:·\-—].*)?|(?:序[章言幕]?|引子|楔子|前言|后记|尾声|终章|番外(?:[\s：:·\-—].*)?)|(?:Chapter|CHAPTER)\s+[0-9IVXLC]+(?:[\s：:·\-—].*)?)\s*$"
        )
        .unwrap()
    })
}

#[derive(Clone)]
struct SplitChapter {
    title: String,
    paragraphs: Vec<String>,
    char_count: u32,
}

struct CachedTxtBook {
    path: String,
    size_bytes: u64,
    modified_ms: i64,
    chapters: Arc<Vec<SplitChapter>>,
}

static TXT_BOOK_CACHE: OnceLock<Mutex<Vec<CachedTxtBook>>> = OnceLock::new();

fn load_txt_chapters_cached(path: &Path) -> Result<Arc<Vec<SplitChapter>>> {
    let meta = fs::metadata(path)?;
    let size_bytes = meta.len();
    let mod_ms = modified_ms(&meta);
    let key = path.to_string_lossy().to_string();

    let cache = TXT_BOOK_CACHE.get_or_init(|| Mutex::new(Vec::new()));
    if let Ok(guard) = cache.lock() {
        if let Some(hit) = guard
            .iter()
            .find(|b| b.path == key && b.size_bytes == size_bytes && b.modified_ms == mod_ms)
        {
            return Ok(hit.chapters.clone());
        }
    }

    let bytes = fs::read(path)?;
    let text = decode_text_bytes(&bytes);
    let chapters = Arc::new(split_txt_chapters(&text));

    if let Ok(mut guard) = cache.lock() {
        guard.retain(|b| b.path != key);
        guard.push(CachedTxtBook {
            path: key,
            size_bytes,
            modified_ms: mod_ms,
            chapters: chapters.clone(),
        });
        while guard.len() > 2 {
            guard.remove(0);
        }
    }

    Ok(chapters)
}

fn split_txt_chapters(text: &str) -> Vec<SplitChapter> {
    let re = txt_chapter_regex();
    let mut chapters: Vec<SplitChapter> = Vec::new();
    let mut cur_title = String::from("前言");
    let mut cur_paras: Vec<String> = Vec::new();
    let mut cur_chars: u32 = 0;

    for raw_line in text.lines() {
        let line = raw_line.trim();
        if line.is_empty() {
            continue;
        }
        if line.chars().count() <= 60 && re.is_match(line) {
            if !cur_paras.is_empty() {
                chapters.push(SplitChapter {
                    title: cur_title,
                    paragraphs: std::mem::take(&mut cur_paras),
                    char_count: cur_chars,
                });
                cur_chars = 0;
            }
            cur_title = line.to_string();
        } else {
            cur_chars = cur_chars.saturating_add(line.chars().count() as u32);
            cur_paras.push(line.to_string());
        }
    }

    if !cur_paras.is_empty() || chapters.is_empty() {
        chapters.push(SplitChapter {
            title: cur_title,
            paragraphs: cur_paras,
            char_count: cur_chars,
        });
    }

    // If no headings were found and single chapter is very large, chunk into ~6000-char sections
    if chapters.len() == 1 && chapters[0].char_count > 10_000 {
        let all_paras = std::mem::take(&mut chapters[0].paragraphs);
        chapters.clear();
        let mut buf: Vec<String> = Vec::new();
        let mut count: u32 = 0;
        let mut idx = 1usize;
        for p in all_paras {
            let c = p.chars().count() as u32;
            if count > 0 && count + c > 6_000 {
                chapters.push(SplitChapter {
                    title: format!("第 {} 节", idx),
                    paragraphs: std::mem::take(&mut buf),
                    char_count: count,
                });
                idx += 1;
                count = 0;
            }
            count += c;
            buf.push(p);
        }
        if !buf.is_empty() {
            chapters.push(SplitChapter {
                title: format!("第 {} 节", idx),
                paragraphs: buf,
                char_count: count,
            });
        }
    }

    chapters
}

struct EpubStructure {
    title: String,
    author: String,
    description: String,
    tags: Vec<String>,
    opf_dir: String,
    spine_hrefs: Vec<String>,
    toc_titles: HashMap<String, String>,
    chapter_char_counts: Vec<u32>,
    total_chars: u64,
    cover_href: Option<String>,
}

struct CachedEpubBook {
    path: String,
    size_bytes: u64,
    modified_ms: i64,
    structure: Arc<EpubStructure>,
}

static EPUB_STRUCT_CACHE: OnceLock<Mutex<Vec<CachedEpubBook>>> = OnceLock::new();

fn load_epub_structure_cached(path: &Path) -> Result<Arc<EpubStructure>> {
    let meta = fs::metadata(path)?;
    let size_bytes = meta.len();
    let mod_ms = modified_ms(&meta);
    let key = path.to_string_lossy().to_string();

    let cache = EPUB_STRUCT_CACHE.get_or_init(|| Mutex::new(Vec::new()));
    if let Ok(guard) = cache.lock() {
        if let Some(hit) = guard
            .iter()
            .find(|b| b.path == key && b.size_bytes == size_bytes && b.modified_ms == mod_ms)
        {
            return Ok(hit.structure.clone());
        }
    }

    let structure = Arc::new(read_epub_structure(path)?);
    if let Ok(mut guard) = cache.lock() {
        guard.retain(|b| b.path != key);
        guard.push(CachedEpubBook {
            path: key,
            size_bytes,
            modified_ms: mod_ms,
            structure: structure.clone(),
        });
        while guard.len() > 4 {
            guard.remove(0);
        }
    }
    Ok(structure)
}

fn resolve_zip_path(base_dir: &str, href: &str) -> String {
    let no_frag = href.split('#').next().unwrap_or(href);
    let decoded = urlencoding::decode(no_frag)
        .map(|c| c.into_owned())
        .unwrap_or_else(|_| no_frag.to_string());
    let clean_href = decoded.replace('\\', "/");
    let combined = if base_dir.is_empty() {
        clean_href
    } else {
        format!(
            "{}/{}",
            base_dir.trim_end_matches('/'),
            clean_href.trim_start_matches('/')
        )
    };
    let mut parts: Vec<&str> = Vec::new();
    for seg in combined.split('/') {
        match seg {
            "" | "." => {}
            ".." => {
                parts.pop();
            }
            s => parts.push(s),
        }
    }
    parts.join("/")
}

fn read_zip_bytes(archive: &mut ZipArchive<File>, name: &str) -> Option<Vec<u8>> {
    if let Ok(mut file) = archive.by_name(name) {
        let mut buf = Vec::new();
        if file.read_to_end(&mut buf).is_ok() {
            return Some(buf);
        }
    }
    // Fallback: case-insensitive lookup for non-standard EPUB archives
    let target_lower = name.to_ascii_lowercase();
    for i in 0..archive.len() {
        if let Ok(mut file) = archive.by_index(i) {
            if file.name().to_ascii_lowercase() == target_lower {
                let mut buf = Vec::new();
                if file.read_to_end(&mut buf).is_ok() {
                    return Some(buf);
                }
            }
        }
    }
    None
}

fn read_zip_string(archive: &mut ZipArchive<File>, name: &str) -> Option<String> {
    let buf = read_zip_bytes(archive, name)?;
    Some(decode_text_bytes(&buf))
}

fn strip_simple_html(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    let mut in_tag = false;
    for ch in raw.chars() {
        match ch {
            '<' => in_tag = true,
            '>' => {
                in_tag = false;
                out.push(' ');
            }
            _ if !in_tag => out.push(ch),
            _ => {}
        }
    }
    out.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn read_epub_structure(path: &Path) -> Result<EpubStructure> {
    let file = File::open(path)?;
    let mut archive = ZipArchive::new(file)?;

    // 1. META-INF/container.xml -> rootfile full-path
    let container_xml = read_zip_string(&mut archive, "META-INF/container.xml")
        .ok_or_else(|| anyhow!("Missing META-INF/container.xml"))?;
    let mut opf_path = String::new();
    let mut reader = Reader::from_str(&container_xml);
    let mut buf = Vec::new();
    loop {
        match reader.read_event_into(&mut buf) {
            Ok(Event::Empty(e)) | Ok(Event::Start(e)) => {
                if e.local_name().as_ref() == b"rootfile" {
                    for attr in e.attributes().flatten() {
                        if attr.key.as_ref() == b"full-path" {
                            opf_path = attr.unescape_value().unwrap_or_default().to_string();
                        }
                    }
                }
            }
            Ok(Event::Eof) | Err(_) => break,
            _ => {}
        }
        buf.clear();
    }
    if opf_path.is_empty() {
        return Err(anyhow!("Could not locate OPF path in EPUB"));
    }

    let opf_dir = opf_path
        .rsplit_once('/')
        .map(|(d, _)| d.to_string())
        .unwrap_or_default();
    let opf_xml = read_zip_string(&mut archive, &opf_path)
        .ok_or_else(|| anyhow!("Missing OPF file: {}", opf_path))?;

    let mut title = String::new();
    let mut author = String::new();
    let mut description = String::new();
    let mut tags: Vec<String> = Vec::new();
    let mut manifest: HashMap<String, String> = HashMap::new();
    let mut spine_ids: Vec<String> = Vec::new();
    let mut cover_id: Option<String> = None;
    let mut cover_href: Option<String> = None;
    let mut ncx_href: Option<String> = None;
    let mut nav_href: Option<String> = None;

    let mut in_title = false;
    let mut in_creator = false;
    let mut in_description = false;
    let mut in_subject = false;
    let mut r2 = Reader::from_str(&opf_xml);
    buf.clear();
    loop {
        match r2.read_event_into(&mut buf) {
            Ok(Event::Start(e)) => match e.local_name().as_ref() {
                b"title" => in_title = true,
                b"creator" => in_creator = true,
                b"description" => in_description = true,
                b"subject" => in_subject = true,
                b"item" => {
                    extract_manifest_item(&e, &opf_dir, &mut manifest, &mut cover_href, &mut ncx_href, &mut nav_href);
                }
                b"itemref" => {
                    for attr in e.attributes().flatten() {
                        if attr.key.as_ref() == b"idref" {
                            spine_ids.push(attr.unescape_value().unwrap_or_default().to_string());
                        }
                    }
                }
                b"meta" => {
                    extract_cover_meta(&e, &mut cover_id);
                }
                _ => {}
            },
            Ok(Event::Empty(e)) => match e.local_name().as_ref() {
                b"item" => {
                    extract_manifest_item(&e, &opf_dir, &mut manifest, &mut cover_href, &mut ncx_href, &mut nav_href);
                }
                b"itemref" => {
                    for attr in e.attributes().flatten() {
                        if attr.key.as_ref() == b"idref" {
                            spine_ids.push(attr.unescape_value().unwrap_or_default().to_string());
                        }
                    }
                }
                b"meta" => {
                    extract_cover_meta(&e, &mut cover_id);
                }
                _ => {}
            },
            Ok(Event::Text(t)) => {
                if in_title && title.is_empty() {
                    title = t.unescape().unwrap_or_default().trim().to_string();
                } else if in_creator && author.is_empty() {
                    author = t.unescape().unwrap_or_default().trim().to_string();
                } else if in_description {
                    let s = t.unescape().unwrap_or_default();
                    description.push_str(&s);
                } else if in_subject {
                    let s = t.unescape().unwrap_or_default().trim().to_string();
                    if !s.is_empty() && !tags.contains(&s) && tags.len() < 8 {
                        tags.push(s);
                    }
                }
            }
            Ok(Event::CData(t)) => {
                if in_description {
                    description.push_str(&String::from_utf8_lossy(t.as_ref()));
                }
            }
            Ok(Event::End(e)) => match e.local_name().as_ref() {
                b"title" => in_title = false,
                b"creator" => in_creator = false,
                b"description" => in_description = false,
                b"subject" => in_subject = false,
                _ => {}
            },
            Ok(Event::Eof) | Err(_) => break,
            _ => {}
        }
        buf.clear();
    }
    let description = strip_simple_html(&description);

    if cover_href.is_none() {
        if let Some(cid) = cover_id {
            if let Some(href) = manifest.get(&cid) {
                cover_href = Some(resolve_zip_path(&opf_dir, href));
            }
        }
    }

    let spine_hrefs: Vec<String> = spine_ids
        .iter()
        .filter_map(|id| manifest.get(id))
        .map(|h| resolve_zip_path(&opf_dir, h))
        .collect();

    let mut toc_titles = HashMap::new();
    if let Some(ncx) = ncx_href {
        if let Some(xml) = read_zip_string(&mut archive, &ncx) {
            let ncx_dir = ncx.rsplit_once('/').map(|(d, _)| d).unwrap_or("");
            parse_ncx_titles(&xml, ncx_dir, &mut toc_titles);
        }
    }
    if toc_titles.is_empty() {
        if let Some(nav) = nav_href {
            if let Some(xml) = read_zip_string(&mut archive, &nav) {
                let nav_dir = nav.rsplit_once('/').map(|(d, _)| d).unwrap_or("");
                parse_nav_titles(&xml, nav_dir, &mut toc_titles);
            }
        }
    }

    // Fast char count estimation per chapter (capped at 350 chapters to keep huge EPUB scans snappy)
    let mut chapter_char_counts = vec![0u32; spine_hrefs.len()];
    let mut total_chars = 0u64;
    if spine_hrefs.len() <= 350 {
        for (i, href) in spine_hrefs.iter().enumerate() {
            if let Some(html) = read_zip_string(&mut archive, href) {
                let plain = strip_simple_html(&html);
                let cnt = plain.chars().filter(|c| !c.is_whitespace()).count() as u32;
                chapter_char_counts[i] = cnt;
                total_chars += cnt as u64;
            }
        }
    }

    Ok(EpubStructure {
        title,
        author,
        description,
        tags,
        opf_dir,
        spine_hrefs,
        toc_titles,
        chapter_char_counts,
        total_chars,
        cover_href,
    })
}

fn extract_manifest_item(
    e: &quick_xml::events::BytesStart<'_>,
    opf_dir: &str,
    manifest: &mut HashMap<String, String>,
    cover_href: &mut Option<String>,
    ncx_href: &mut Option<String>,
    nav_href: &mut Option<String>,
) {
    let mut id = String::new();
    let mut href = String::new();
    let mut media_type = String::new();
    let mut props = String::new();
    for attr in e.attributes().flatten() {
        let val = attr.unescape_value().unwrap_or_default().to_string();
        match attr.key.as_ref() {
            b"id" => id = val,
            b"href" => href = val,
            b"media-type" => media_type = val,
            b"properties" => props = val,
            _ => {}
        }
    }
    if !id.is_empty() && !href.is_empty() {
        if props.split_whitespace().any(|p| p == "cover-image") {
            *cover_href = Some(resolve_zip_path(opf_dir, &href));
        }
        if media_type == "application/x-dtbncx+xml" || href.ends_with(".ncx") {
            *ncx_href = Some(resolve_zip_path(opf_dir, &href));
        }
        if props.split_whitespace().any(|p| p == "nav") {
            *nav_href = Some(resolve_zip_path(opf_dir, &href));
        }
        manifest.insert(id, href);
    }
}

fn extract_cover_meta(e: &quick_xml::events::BytesStart<'_>, cover_id: &mut Option<String>) {
    let mut name = String::new();
    let mut content = String::new();
    for attr in e.attributes().flatten() {
        let val = attr.unescape_value().unwrap_or_default().to_string();
        match attr.key.as_ref() {
            b"name" => name = val,
            b"content" => content = val,
            _ => {}
        }
    }
    if name == "cover" && !content.is_empty() {
        *cover_id = Some(content);
    }
}

fn parse_ncx_titles(xml: &str, base_dir: &str, out: &mut HashMap<String, String>) {
    let mut reader = Reader::from_str(xml);
    let mut buf = Vec::new();
    let mut in_text = false;
    let mut last_label = String::new();
    loop {
        match reader.read_event_into(&mut buf) {
            Ok(Event::Start(e)) if e.local_name().as_ref() == b"text" => in_text = true,
            Ok(Event::Text(t)) if in_text => {
                last_label = t.unescape().unwrap_or_default().trim().to_string();
            }
            Ok(Event::End(e)) if e.local_name().as_ref() == b"text" => in_text = false,
            Ok(Event::Empty(e)) | Ok(Event::Start(e)) if e.local_name().as_ref() == b"content" => {
                for attr in e.attributes().flatten() {
                    if attr.key.as_ref() == b"src" {
                        let src = attr.unescape_value().unwrap_or_default().to_string();
                        let resolved = resolve_zip_path(base_dir, &src);
                        if !last_label.is_empty() {
                            out.entry(resolved).or_insert_with(|| last_label.clone());
                        }
                    }
                }
            }
            Ok(Event::Eof) | Err(_) => break,
            _ => {}
        }
        buf.clear();
    }
}

fn parse_nav_titles(xml: &str, base_dir: &str, out: &mut HashMap<String, String>) {
    let mut reader = Reader::from_str(xml);
    let mut buf = Vec::new();
    let mut cur_href: Option<String> = None;
    let mut cur_text = String::new();
    loop {
        match reader.read_event_into(&mut buf) {
            Ok(Event::Start(e)) if e.local_name().as_ref() == b"a" => {
                cur_text.clear();
                for attr in e.attributes().flatten() {
                    if attr.key.as_ref() == b"href" {
                        let h = attr.unescape_value().unwrap_or_default().to_string();
                        cur_href = Some(resolve_zip_path(base_dir, &h));
                    }
                }
            }
            Ok(Event::Text(t)) if cur_href.is_some() => {
                cur_text.push_str(&t.unescape().unwrap_or_default());
            }
            Ok(Event::End(e)) if e.local_name().as_ref() == b"a" => {
                if let Some(h) = cur_href.take() {
                    let clean = cur_text.trim().to_string();
                    if !clean.is_empty() {
                        out.entry(h).or_insert(clean);
                    }
                }
            }
            Ok(Event::Eof) | Err(_) => break,
            _ => {}
        }
        buf.clear();
    }
}

fn extract_img_block(
    e: &quick_xml::events::BytesStart<'_>,
    chapter_dir: &str,
) -> Option<NovelContentBlock> {
    let mut src = String::new();
    let mut alt = String::new();
    for attr in e.attributes().flatten() {
        let local = attr.key.local_name();
        let val = attr.unescape_value().unwrap_or_default().to_string();
        match local.as_ref() {
            b"src" | b"href" => {
                if src.is_empty() {
                    src = val;
                }
            }
            b"alt" => alt = val,
            _ => {}
        }
    }
    let trimmed = src.trim();
    if trimmed.is_empty() || trimmed.starts_with("http://") || trimmed.starts_with("https://") || trimmed.starts_with("data:") {
        return None;
    }
    let resolved = resolve_zip_path(chapter_dir, trimmed);
    if resolved.is_empty() {
        return None;
    }
    Some(NovelContentBlock {
        kind: "image".to_string(),
        value: resolved,
        alt: alt.trim().to_string(),
    })
}

fn html_to_blocks(html: &str, chapter_dir: &str) -> Vec<NovelContentBlock> {
    let mut reader = Reader::from_str(html);
    reader.config_mut().check_end_names = false;
    let mut buf = Vec::new();
    let mut skip_depth = 0usize;
    let mut svg_depth = 0usize;
    let mut in_heading = false;
    let mut blocks: Vec<NovelContentBlock> = Vec::new();
    let mut current = String::new();

    let flush = |cur: &mut String, out: &mut Vec<NovelContentBlock>, heading: bool| {
        let cleaned = cur
            .replace('\u{00A0}', " ")
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ");
        if !cleaned.is_empty() {
            out.push(NovelContentBlock {
                kind: if heading { "heading" } else { "text" }.to_string(),
                value: cleaned,
                alt: String::new(),
            });
        }
        cur.clear();
    };

    loop {
        match reader.read_event_into(&mut buf) {
            Ok(Event::Start(e)) => {
                let name = String::from_utf8_lossy(e.local_name().as_ref()).to_ascii_lowercase();
                if matches!(name.as_str(), "head" | "style" | "script" | "title") {
                    skip_depth += 1;
                } else if name == "svg" {
                    flush(&mut current, &mut blocks, in_heading);
                    svg_depth += 1;
                } else if skip_depth == 0 && (name == "img" || name == "image") {
                    flush(&mut current, &mut blocks, in_heading);
                    if let Some(img) = extract_img_block(&e, chapter_dir) {
                        blocks.push(img);
                    }
                } else if skip_depth == 0 && svg_depth == 0 {
                    if matches!(name.as_str(), "h1" | "h2" | "h3" | "h4") {
                        flush(&mut current, &mut blocks, in_heading);
                        in_heading = true;
                    } else if matches!(name.as_str(), "p" | "div" | "h5" | "h6" | "li" | "blockquote") {
                        flush(&mut current, &mut blocks, in_heading);
                    }
                }
            }
            Ok(Event::Empty(e)) => {
                if skip_depth == 0 {
                    let name = String::from_utf8_lossy(e.local_name().as_ref()).to_ascii_lowercase();
                    if name == "img" || name == "image" {
                        flush(&mut current, &mut blocks, in_heading);
                        if let Some(img) = extract_img_block(&e, chapter_dir) {
                            blocks.push(img);
                        }
                    } else if svg_depth == 0 && (name == "br" || name == "hr") {
                        flush(&mut current, &mut blocks, in_heading);
                    }
                }
            }
            Ok(Event::End(e)) => {
                let name = String::from_utf8_lossy(e.local_name().as_ref()).to_ascii_lowercase();
                if matches!(name.as_str(), "head" | "style" | "script" | "title") {
                    skip_depth = skip_depth.saturating_sub(1);
                } else if name == "svg" {
                    svg_depth = svg_depth.saturating_sub(1);
                } else if skip_depth == 0 && svg_depth == 0 {
                    if matches!(name.as_str(), "h1" | "h2" | "h3" | "h4") {
                        flush(&mut current, &mut blocks, true);
                        in_heading = false;
                    } else if matches!(name.as_str(), "p" | "div" | "h5" | "h6" | "li" | "blockquote") {
                        flush(&mut current, &mut blocks, in_heading);
                    }
                }
            }
            Ok(Event::Text(t)) if skip_depth == 0 && svg_depth == 0 => {
                let text = t
                    .unescape()
                    .map(|c| c.into_owned())
                    .unwrap_or_else(|_| String::from_utf8_lossy(t.as_ref()).into_owned());
                current.push_str(&text);
            }
            Ok(Event::CData(t)) if skip_depth == 0 && svg_depth == 0 => {
                current.push_str(&String::from_utf8_lossy(t.as_ref()));
            }
            Ok(Event::Eof) => break,
            Err(_) => break,
            _ => {}
        }
        buf.clear();
    }
    flush(&mut current, &mut blocks, in_heading);
    blocks
}

fn norm_heading_cmp(s: &str) -> String {
    s.chars()
        .filter(|c| !c.is_whitespace() && !matches!(c, '：' | ':' | '·' | '-' | '—' | '　'))
        .flat_map(|c| c.to_lowercase())
        .collect()
}

fn dedup_leading_heading(blocks: &mut Vec<NovelContentBlock>, chapter_title: &str) {
    if blocks.is_empty() {
        return;
    }
    let norm_title = norm_heading_cmp(chapter_title);
    if norm_title.is_empty() {
        return;
    }
    let first = &blocks[0];
    if first.kind == "heading" || (first.kind == "text" && first.value.chars().count() <= 60) {
        if norm_heading_cmp(&first.value) == norm_title {
            blocks.remove(0);
        }
    }
}

fn make_excerpt_from_paragraphs(paras: &[String], max_chars: usize) -> String {
    let mut out = String::new();
    for p in paras {
        let t = p.trim();
        if t.is_empty() {
            continue;
        }
        if !out.is_empty() {
            out.push(' ');
        }
        out.push_str(t);
        if out.chars().count() >= max_chars {
            break;
        }
    }
    let chars: Vec<char> = out.chars().collect();
    if chars.len() > max_chars {
        let mut s: String = chars[..max_chars].iter().collect();
        s.push('…');
        s
    } else {
        out
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// AiO Novel Markdown (novel-md/1) Parser + Cache
// ─────────────────────────────────────────────────────────────────────────────

#[derive(Clone, Default)]
struct MdFrontMatter {
    title: String,
    author: String,
    description: String,
    cover: Option<String>,
    tags: Vec<String>,
}

#[derive(Clone)]
struct MdChapter {
    title: String,
    blocks: Vec<NovelContentBlock>,
    paragraphs: Vec<String>,
    char_count: u32,
}

struct MdBook {
    meta: MdFrontMatter,
    chapters: Vec<MdChapter>,
    total_chars: u64,
}

struct CachedMdBook {
    path: String,
    size_bytes: u64,
    modified_ms: i64,
    book: Arc<MdBook>,
}

static MD_BOOK_CACHE: OnceLock<Mutex<Vec<CachedMdBook>>> = OnceLock::new();

fn unquote_yaml_scalar(s: &str) -> String {
    let t = s.trim();
    if t.len() >= 2 && ((t.starts_with('"') && t.ends_with('"')) || (t.starts_with('\'') && t.ends_with('\''))) {
        t[1..t.len() - 1].to_string()
    } else {
        t.to_string()
    }
}

fn parse_yaml_tags(raw: &str) -> Vec<String> {
    let trimmed = raw.trim().trim_start_matches('[').trim_end_matches(']');
    trimmed
        .split(|c| c == ',' || c == '，' || c == ';')
        .map(|s| unquote_yaml_scalar(s))
        .filter(|s| !s.is_empty())
        .take(10)
        .collect()
}

fn parse_front_matter_lines(fm_lines: &[String]) -> MdFrontMatter {
    let mut meta = MdFrontMatter::default();
    let mut i = 0usize;
    while i < fm_lines.len() {
        let raw = &fm_lines[i];
        let trimmed = raw.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            i += 1;
            continue;
        }
        let Some((k_raw, v_raw)) = raw.split_once(':') else {
            i += 1;
            continue;
        };
        let key = k_raw.trim().to_ascii_lowercase();
        let val = v_raw.trim();

        if matches!(val, "|" | ">" | "|-" | ">-" | "|+" | ">+") {
            let mut block_lines = Vec::new();
            i += 1;
            while i < fm_lines.len() {
                let nxt = &fm_lines[i];
                if nxt.starts_with(' ') || nxt.starts_with('\t') || nxt.trim().is_empty() {
                    block_lines.push(nxt.trim().to_string());
                    i += 1;
                } else {
                    break;
                }
            }
            let joined = block_lines.join("\n").trim().to_string();
            if key == "description" || key == "summary" || key == "intro" {
                meta.description = joined;
            }
            continue;
        }

        // YAML block sequence for tags:
        if key == "tags" && val.is_empty() {
            i += 1;
            while i < fm_lines.len() {
                let nxt = fm_lines[i].trim();
                if let Some(item) = nxt.strip_prefix("- ") {
                    let clean = unquote_yaml_scalar(item);
                    if !clean.is_empty() && meta.tags.len() < 10 {
                        meta.tags.push(clean);
                    }
                    i += 1;
                } else if nxt.is_empty() {
                    i += 1;
                } else {
                    break;
                }
            }
            continue;
        }

        let clean_val = unquote_yaml_scalar(val);
        match key.as_str() {
            "title" => meta.title = clean_val,
            "author" | "creator" => meta.author = clean_val,
            "description" | "summary" | "intro" => meta.description = clean_val,
            "cover" => {
                if !clean_val.is_empty() {
                    meta.cover = Some(clean_val);
                }
            }
            "tags" => meta.tags = parse_yaml_tags(val),
            _ => {}
        }
        i += 1;
    }
    meta
}

fn read_md_front_matter_quick(path: &Path) -> Result<MdFrontMatter> {
    let file = File::open(path)?;
    let mut reader = BufReader::new(file);
    let mut first = String::new();
    if reader.read_line(&mut first)? == 0 {
        return Ok(MdFrontMatter::default());
    }
    let first_clean = first.trim_start_matches('\u{feff}').trim();
    if first_clean != "---" {
        return Ok(MdFrontMatter::default());
    }
    let mut fm_lines = Vec::new();
    let mut total_bytes = first.len();
    for _ in 0..160 {
        let mut line = String::new();
        let n = reader.read_line(&mut line)?;
        if n == 0 {
            return Ok(MdFrontMatter::default());
        }
        total_bytes += n;
        if line.trim() == "---" {
            return Ok(parse_front_matter_lines(&fm_lines));
        }
        fm_lines.push(line.trim_end_matches(&['\r', '\n'][..]).to_string());
        if total_bytes > 4 * 1024 * 1024 {
            break;
        }
    }
    Ok(MdFrontMatter::default())
}

fn clean_inline_markdown(s: &str) -> String {
    static RE_LINK: OnceLock<Regex> = OnceLock::new();
    static RE_BOLD: OnceLock<Regex> = OnceLock::new();
    static RE_ITALIC: OnceLock<Regex> = OnceLock::new();
    static RE_CODE: OnceLock<Regex> = OnceLock::new();

    let re_link = RE_LINK.get_or_init(|| Regex::new(r"\[([^\]]+)\]\([^)]+\)").unwrap());
    let re_bold = RE_BOLD.get_or_init(|| Regex::new(r"\*\*([^*]+)\*\*|__([^_]+)__").unwrap());
    let re_italic = RE_ITALIC.get_or_init(|| Regex::new(r"\*([^*\s][^*]*?)\*").unwrap());
    let re_code = RE_CODE.get_or_init(|| Regex::new(r"`([^`]+)`").unwrap());

    let t = re_link.replace_all(s, "$1");
    let t = re_bold.replace_all(&t, "$1$2");
    let t = re_italic.replace_all(&t, "$1");
    let t = re_code.replace_all(&t, "$1");
    t.trim().to_string()
}

fn parse_md_image_line(line: &str) -> Option<(String, String)> {
    let s = line.trim();
    if !s.starts_with("![") || !s.ends_with(')') {
        return None;
    }
    let mid = s.find("](")?;
    let alt = s[2..mid].trim().to_string();
    let mut src = s[mid + 2..s.len() - 1].trim().to_string();
    if src.is_empty() {
        return None;
    }
    if src.starts_with('<') && src.ends_with('>') && src.len() > 2 {
        src = src[1..src.len() - 1].trim().to_string();
    } else if !src.starts_with("data:") {
        if let Some((head, _)) = src.split_once(" \"") {
            src = head.trim().to_string();
        }
    }
    if src.starts_with("http://") || src.starts_with("https://") {
        return None;
    }
    Some((alt, src))
}

fn parse_markdown_book(text: &str) -> MdBook {
    let clean_text = text.strip_prefix('\u{feff}').unwrap_or(text);
    let all_lines: Vec<&str> = clean_text.lines().collect();

    let mut body_start = 0usize;
    let mut meta = MdFrontMatter::default();
    if all_lines.first().map(|l| l.trim()) == Some("---") {
        if let Some(end_rel) = all_lines[1..].iter().position(|l| l.trim() == "---") {
            let fm_lines: Vec<String> = all_lines[1..=end_rel].iter().map(|s| s.to_string()).collect();
            meta = parse_front_matter_lines(&fm_lines);
            body_start = end_rel + 2;
        }
    }

    let body_lines = &all_lines[body_start..];
    let has_h1 = body_lines.iter().any(|l| {
        let t = l.trim();
        t.starts_with("# ") && !t.starts_with("## ")
    });
    let split_prefix = if has_h1 { "# " } else { "## " };

    let mut chapters: Vec<MdChapter> = Vec::new();
    let mut cur_title = String::from("前言");
    let mut cur_blocks: Vec<NovelContentBlock> = Vec::new();
    let mut in_code_fence = false;

    let finalize_chapter = |title: String, mut blocks: Vec<NovelContentBlock>| -> MdChapter {
        dedup_leading_heading(&mut blocks, &title);
        let paragraphs: Vec<String> = blocks
            .iter()
            .filter(|b| b.kind != "image" && b.kind != "divider")
            .map(|b| b.value.clone())
            .collect();
        let char_count: u32 = paragraphs
            .iter()
            .map(|p| p.chars().filter(|c| !c.is_whitespace()).count() as u32)
            .sum();
        MdChapter {
            title,
            blocks,
            paragraphs,
            char_count,
        }
    };

    for raw in body_lines {
        let trimmed = raw.trim();
        if trimmed.starts_with("```") {
            in_code_fence = !in_code_fence;
            continue;
        }
        if trimmed.is_empty() {
            continue;
        }
        if !in_code_fence {
            // Chapter heading
            if let Some(rest) = trimmed.strip_prefix(split_prefix) {
                let is_deeper = rest.starts_with('#');
                if !is_deeper {
                    let next_title = clean_inline_markdown(rest.trim_end_matches('#').trim());
                    if !cur_blocks.is_empty() {
                        chapters.push(finalize_chapter(cur_title, std::mem::take(&mut cur_blocks)));
                    }
                    cur_title = if next_title.is_empty() {
                        format!("第 {} 章", chapters.len() + 1)
                    } else {
                        next_title
                    };
                    continue;
                }
            }
            // Subheading inside chapter
            if trimmed.starts_with("## ") || trimmed.starts_with("### ") || trimmed.starts_with("#### ") {
                let sub = clean_inline_markdown(trimmed.trim_start_matches('#').trim());
                if !sub.is_empty() {
                    cur_blocks.push(NovelContentBlock {
                        kind: "heading".to_string(),
                        value: sub,
                        alt: String::new(),
                    });
                }
                continue;
            }
            // Scene divider
            if matches!(trimmed, "---" | "***" | "___" | "* * *" | "- - -") {
                cur_blocks.push(NovelContentBlock {
                    kind: "divider".to_string(),
                    value: "·  ·  ·".to_string(),
                    alt: String::new(),
                });
                continue;
            }
            // Inline illustration
            if let Some((alt, src)) = parse_md_image_line(trimmed) {
                cur_blocks.push(NovelContentBlock {
                    kind: "image".to_string(),
                    value: src,
                    alt,
                });
                continue;
            }
            // Blockquote
            if let Some(q) = trimmed.strip_prefix('>') {
                let cleaned = clean_inline_markdown(q.trim());
                if !cleaned.is_empty() {
                    cur_blocks.push(NovelContentBlock {
                        kind: "quote".to_string(),
                        value: cleaned,
                        alt: String::new(),
                    });
                }
                continue;
            }
        }
        let cleaned = clean_inline_markdown(trimmed);
        if !cleaned.is_empty() {
            cur_blocks.push(NovelContentBlock {
                kind: "text".to_string(),
                value: cleaned,
                alt: String::new(),
            });
        }
    }

    if !cur_blocks.is_empty() || chapters.is_empty() {
        chapters.push(finalize_chapter(cur_title, cur_blocks));
    }

    let total_chars: u64 = chapters.iter().map(|c| c.char_count as u64).sum();
    MdBook {
        meta,
        chapters,
        total_chars,
    }
}

fn load_md_book_cached(path: &Path) -> Result<Arc<MdBook>> {
    let meta = fs::metadata(path)?;
    let size_bytes = meta.len();
    let mod_ms = modified_ms(&meta);
    let key = path.to_string_lossy().to_string();

    let cache = MD_BOOK_CACHE.get_or_init(|| Mutex::new(Vec::new()));
    if let Ok(guard) = cache.lock() {
        if let Some(hit) = guard
            .iter()
            .find(|b| b.path == key && b.size_bytes == size_bytes && b.modified_ms == mod_ms)
        {
            return Ok(hit.book.clone());
        }
    }

    let bytes = fs::read(path)?;
    let text = decode_text_bytes(&bytes);
    let book = Arc::new(parse_markdown_book(&text));

    if let Ok(mut guard) = cache.lock() {
        guard.retain(|b| b.path != key);
        guard.push(CachedMdBook {
            path: key,
            size_bytes,
            modified_ms: mod_ms,
            book: book.clone(),
        });
        while guard.len() > 4 {
            guard.remove(0);
        }
    }
    Ok(book)
}

fn decode_data_uri_bytes(uri: &str) -> Option<Vec<u8>> {
    let rest = uri.strip_prefix("data:")?;
    let (_, b64_raw) = rest.split_once(";base64,")?;
    let compact: String = b64_raw.chars().filter(|c| !c.is_whitespace()).collect();
    base64::engine::general_purpose::STANDARD.decode(compact).ok()
}

fn resolve_local_md_image_path(md_path: &Path, rel_ref: &str) -> Option<PathBuf> {
    let trimmed = rel_ref.trim();
    if trimmed.is_empty() || trimmed.starts_with("data:") || trimmed.starts_with("http://") || trimmed.starts_with("https://") {
        return None;
    }
    let decoded = urlencoding::decode(trimmed)
        .map(|c| c.into_owned())
        .unwrap_or_else(|_| trimmed.to_string());
    let parent = md_path.parent()?;
    let candidate = parent.join(&decoded);
    if !candidate.is_file() {
        return None;
    }
    let c_parent = parent.canonicalize().ok()?;
    let c_target = candidate.canonicalize().ok()?;
    if c_target.starts_with(&c_parent) {
        Some(c_target)
    } else {
        None
    }
}

/// Collects local relative image paths referenced by a `.md` novel (front matter cover + inline images)
/// so the P2P/Relay sync engine can bundle them as sidecars alongside the `.md` file.
pub fn collect_markdown_local_images(md_path: &Path) -> Vec<PathBuf> {
    let mut out = Vec::new();
    let Ok(book) = load_md_book_cached(md_path) else {
        return out;
    };
    if let Some(ref cov) = book.meta.cover {
        if let Some(p) = resolve_local_md_image_path(md_path, cov) {
            out.push(p);
        }
    }
    for ch in &book.chapters {
        for b in &ch.blocks {
            if b.kind == "image" {
                if let Some(p) = resolve_local_md_image_path(md_path, &b.value) {
                    if !out.contains(&p) {
                        out.push(p);
                    }
                }
            }
        }
    }
    out
}

pub fn get_toc(abs_path: &str, format: &str) -> Result<NovelTocResult> {
    let path = Path::new(abs_path);
    let fallback_title = path
        .file_stem()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_else(|| "未命名小说".to_string());

    if format == "md" {
        let book = load_md_book_cached(path)?;
        let description = if !book.meta.description.trim().is_empty() {
            book.meta.description.trim().to_string()
        } else {
            book.chapters
                .iter()
                .find(|c| !c.paragraphs.is_empty())
                .map(|c| make_excerpt_from_paragraphs(&c.paragraphs, 150))
                .unwrap_or_default()
        };
        let chapters = book
            .chapters
            .iter()
            .enumerate()
            .map(|(i, c)| NovelChapterMeta {
                index: i as u32,
                title: c.title.clone(),
                char_count: c.char_count,
            })
            .collect();
        return Ok(NovelTocResult {
            title: if book.meta.title.trim().is_empty() {
                fallback_title
            } else {
                book.meta.title.trim().to_string()
            },
            author: book.meta.author.trim().to_string(),
            description,
            tags: book.meta.tags.clone(),
            total_chars: book.total_chars,
            chapters,
        });
    }

    if format == "txt" {
        let split = load_txt_chapters_cached(path)?;
        let total_chars: u64 = split.iter().map(|c| c.char_count as u64).sum();
        let description = split
            .iter()
            .find(|c| !c.paragraphs.is_empty())
            .map(|c| make_excerpt_from_paragraphs(&c.paragraphs, 150))
            .unwrap_or_default();
        let chapters = split
            .iter()
            .enumerate()
            .map(|(i, c)| NovelChapterMeta {
                index: i as u32,
                title: c.title.clone(),
                char_count: c.char_count,
            })
            .collect();
        return Ok(NovelTocResult {
            title: fallback_title,
            author: String::new(),
            description,
            tags: Vec::new(),
            total_chars,
            chapters,
        });
    }

    let epub = load_epub_structure_cached(path)?;
    let _ = &epub.opf_dir;
    let chapters = epub
        .spine_hrefs
        .iter()
        .enumerate()
        .map(|(i, href)| {
            let ch_title = epub
                .toc_titles
                .get(href)
                .cloned()
                .unwrap_or_else(|| format!("第 {} 章", i + 1));
            NovelChapterMeta {
                index: i as u32,
                title: ch_title,
                char_count: epub.chapter_char_counts.get(i).copied().unwrap_or(0),
            }
        })
        .collect();

    let mut description = epub.description.clone();
    if description.is_empty() && !epub.spine_hrefs.is_empty() {
        if let Ok(file) = File::open(path) {
            if let Ok(mut archive) = ZipArchive::new(file) {
                for href in epub.spine_hrefs.iter().take(3) {
                    if let Some(html) = read_zip_string(&mut archive, href) {
                        let ch_dir = href.rsplit_once('/').map(|(d, _)| d).unwrap_or("");
                        let mut blocks = html_to_blocks(&html, ch_dir);
                        if let Some(t) = epub.toc_titles.get(href) {
                            dedup_leading_heading(&mut blocks, t);
                        }
                        let texts: Vec<String> = blocks
                            .into_iter()
                            .filter(|b| b.kind == "text")
                            .map(|b| b.value)
                            .collect();
                        let ex = make_excerpt_from_paragraphs(&texts, 150);
                        if !ex.is_empty() {
                            description = ex;
                            break;
                        }
                    }
                }
            }
        }
    }

    Ok(NovelTocResult {
        title: if epub.title.is_empty() { fallback_title } else { epub.title.clone() },
        author: epub.author.clone(),
        description,
        tags: epub.tags.clone(),
        total_chars: epub.total_chars,
        chapters,
    })
}

pub fn get_chapter(abs_path: &str, format: &str, chapter_index: u32) -> Result<NovelChapterContent> {
    let path = Path::new(abs_path);
    if format == "md" {
        let book = load_md_book_cached(path)?;
        let ch = book
            .chapters
            .get(chapter_index as usize)
            .ok_or_else(|| anyhow!("Markdown chapter {} out of range", chapter_index))?;
        return Ok(NovelChapterContent {
            index: chapter_index,
            title: ch.title.clone(),
            paragraphs: ch.paragraphs.clone(),
            blocks: ch.blocks.clone(),
        });
    }

    if format == "txt" {
        let split = load_txt_chapters_cached(path)?;
        let idx = chapter_index as usize;
        let ch = split
            .get(idx)
            .ok_or_else(|| anyhow!("Chapter {} out of range", chapter_index))?;
        let blocks = ch
            .paragraphs
            .iter()
            .map(|p| NovelContentBlock {
                kind: "text".to_string(),
                value: p.clone(),
                alt: String::new(),
            })
            .collect();
        return Ok(NovelChapterContent {
            index: chapter_index,
            title: ch.title.clone(),
            paragraphs: ch.paragraphs.clone(),
            blocks,
        });
    }

    let epub = load_epub_structure_cached(path)?;
    let href = epub
        .spine_hrefs
        .get(chapter_index as usize)
        .ok_or_else(|| anyhow!("EPUB spine index {} out of range", chapter_index))?;
    let file = File::open(path)?;
    let mut archive = ZipArchive::new(file)?;
    let html = read_zip_string(&mut archive, href)
        .ok_or_else(|| anyhow!("Failed to read EPUB chapter {}", href))?;
    let title = epub
        .toc_titles
        .get(href)
        .cloned()
        .unwrap_or_else(|| format!("第 {} 章", chapter_index + 1));
    let ch_dir = href.rsplit_once('/').map(|(d, _)| d).unwrap_or("");
    let mut blocks = html_to_blocks(&html, ch_dir);
    dedup_leading_heading(&mut blocks, &title);
    let paragraphs: Vec<String> = blocks
        .iter()
        .filter(|b| b.kind != "image" && b.kind != "divider")
        .map(|b| b.value.clone())
        .collect();

    Ok(NovelChapterContent {
        index: chapter_index,
        title,
        paragraphs,
        blocks,
    })
}

pub fn get_novel_image_bytes(
    abs_path: &str,
    format: &str,
    image_ref: &str,
) -> Result<Option<Vec<u8>>> {
    if image_ref.starts_with("data:") {
        return Ok(decode_data_uri_bytes(image_ref));
    }
    let path = Path::new(abs_path);
    if format == "md" {
        if let Some(img_path) = resolve_local_md_image_path(path, image_ref) {
            return Ok(Some(fs::read(img_path)?));
        }
        return Ok(None);
    }
    let file = File::open(path)?;
    let mut archive = ZipArchive::new(file)?;
    Ok(read_zip_bytes(&mut archive, image_ref))
}

pub fn get_novel_cover_bytes(
    abs_path: &str,
    format: &str,
    cover_path: Option<String>,
) -> Result<Option<Vec<u8>>> {
    let path = Path::new(abs_path);
    // 1. Markdown front matter cover has highest priority (inline data URI or explicit relative path)
    if format == "md" {
        if let Ok(fm) = read_md_front_matter_quick(path) {
            if let Some(ref cov) = fm.cover {
                if cov.starts_with("data:") {
                    if let Some(bytes) = decode_data_uri_bytes(cov) {
                        return Ok(Some(bytes));
                    }
                } else if let Some(img_path) = resolve_local_md_image_path(path, cov) {
                    return Ok(Some(fs::read(img_path)?));
                }
            }
        }
    }
    // 2. Sibling cover file
    if let Some(cp) = cover_path {
        let p = Path::new(&cp);
        if p.is_file() {
            return Ok(Some(fs::read(p)?));
        }
    }
    // 3. EPUB embedded cover
    if format == "epub" {
        if let Ok(epub) = load_epub_structure_cached(path) {
            if let Some(href) = &epub.cover_href {
                let file = File::open(path)?;
                let mut archive = ZipArchive::new(file)?;
                if let Some(bytes) = read_zip_bytes(&mut archive, href) {
                    return Ok(Some(bytes));
                }
            }
        }
    }
    Ok(None)
}

fn build_snippet(para: &str, needle_lower: &str) -> String {
    let lower = para.to_lowercase();
    let Some(byte_pos) = lower.find(needle_lower) else {
        return para.chars().take(60).collect();
    };
    let char_pos = lower[..byte_pos].chars().count();
    let chars: Vec<char> = para.chars().collect();
    let start = char_pos.saturating_sub(18);
    let end = (char_pos + needle_lower.chars().count() + 34).min(chars.len());
    let mut s: String = chars[start..end].iter().collect();
    if start > 0 {
        s.insert(0, '…');
    }
    if end < chars.len() {
        s.push('…');
    }
    s
}

pub fn search_novel_chapter(
    abs_path: &str,
    format: &str,
    chapter_index: u32,
    query: &str,
    max_results: u32,
) -> Result<Vec<NovelSearchMatch>> {
    let q = query.trim();
    if q.is_empty() {
        return Ok(Vec::new());
    }
    let needle = q.to_lowercase();
    let limit = (max_results as usize).clamp(1, 200);
    let ch = get_chapter(abs_path, format, chapter_index)?;
    let mut results = Vec::new();
    for (b_idx, block) in ch.blocks.iter().enumerate() {
        if block.kind != "image" && block.kind != "divider" && block.value.to_lowercase().contains(&needle) {
            results.push(NovelSearchMatch {
                chapter_index,
                chapter_title: ch.title.clone(),
                paragraph_index: b_idx as u32,
                snippet: build_snippet(&block.value, &needle),
            });
            if results.len() >= limit {
                break;
            }
        }
    }
    Ok(results)
}

pub fn search_novel(
    abs_path: &str,
    format: &str,
    query: &str,
    max_results: u32,
) -> Result<Vec<NovelSearchMatch>> {
    let q = query.trim();
    if q.is_empty() {
        return Ok(Vec::new());
    }
    let needle = q.to_lowercase();
    let limit = (max_results as usize).clamp(1, 200);
    let path = Path::new(abs_path);
    let mut results = Vec::new();

    if format == "md" {
        let book = load_md_book_cached(path)?;
        for (idx, ch) in book.chapters.iter().enumerate() {
            let mut per_ch = 0usize;
            for (b_idx, block) in ch.blocks.iter().enumerate() {
                if block.kind != "image" && block.kind != "divider" && block.value.to_lowercase().contains(&needle) {
                    results.push(NovelSearchMatch {
                        chapter_index: idx as u32,
                        chapter_title: ch.title.clone(),
                        paragraph_index: b_idx as u32,
                        snippet: build_snippet(&block.value, &needle),
                    });
                    per_ch += 1;
                    if results.len() >= limit {
                        return Ok(results);
                    }
                    if per_ch >= 2 {
                        break;
                    }
                }
            }
        }
        return Ok(results);
    }

    if format == "txt" {
        let chapters = load_txt_chapters_cached(path)?;
        for (idx, ch) in chapters.iter().enumerate() {
            let mut per_ch = 0usize;
            for (p_idx, para) in ch.paragraphs.iter().enumerate() {
                if para.to_lowercase().contains(&needle) {
                    results.push(NovelSearchMatch {
                        chapter_index: idx as u32,
                        chapter_title: ch.title.clone(),
                        paragraph_index: p_idx as u32,
                        snippet: build_snippet(para, &needle),
                    });
                    per_ch += 1;
                    if results.len() >= limit {
                        return Ok(results);
                    }
                    if per_ch >= 2 {
                        break;
                    }
                }
            }
        }
        return Ok(results);
    }

    let epub = load_epub_structure_cached(path)?;
    let file = File::open(path)?;
    let mut archive = ZipArchive::new(file)?;
    for (idx, href) in epub.spine_hrefs.iter().enumerate() {
        let Some(html) = read_zip_string(&mut archive, href) else {
            continue;
        };
        let title = epub
            .toc_titles
            .get(href)
            .cloned()
            .unwrap_or_else(|| format!("第 {} 章", idx + 1));
        let ch_dir = href.rsplit_once('/').map(|(d, _)| d).unwrap_or("");
        let mut blocks = html_to_blocks(&html, ch_dir);
        dedup_leading_heading(&mut blocks, &title);
        let mut per_ch = 0usize;
        for (b_idx, block) in blocks.iter().enumerate() {
            if block.kind != "image" && block.kind != "divider" && block.value.to_lowercase().contains(&needle) {
                results.push(NovelSearchMatch {
                    chapter_index: idx as u32,
                    chapter_title: title.clone(),
                    paragraph_index: b_idx as u32,
                    snippet: build_snippet(&block.value, &needle),
                });
                per_ch += 1;
                if results.len() >= limit {
                    return Ok(results);
                }
                if per_ch >= 2 {
                    break;
                }
            }
        }
    }
    Ok(results)
}

pub fn convert_chinese_script(text: &str, mode: &str) -> String {
    match mode {
        "simplified" => zhconv::zhconv(text, zhconv::Variant::ZhHans),
        "traditional" => zhconv::zhconv(text, zhconv::Variant::ZhHant),
        _ => text.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn converts_simplified_and_traditional_chinese() {
        let trad = convert_chinese_script("简体中文阅读体验", "traditional");
        assert_eq!(trad, "簡體中文閱讀體驗");
        let simp = convert_chinese_script(&trad, "simplified");
        assert_eq!(simp, "简体中文阅读体验");
        assert_eq!(convert_chinese_script("原樣", "original"), "原樣");
    }

    #[test]
    fn searches_txt_novel_across_chapters() {
        let tmp = std::env::temp_dir().join("aio_test_search_novel.txt");
        let content = "第一章 启程\n清晨的阳光洒在窗台上。\n\n第二章 偶遇\n他在旧书店里找到了一本珍贵的诗集。\n";
        fs::write(&tmp, content).unwrap();
        let hits = search_novel(tmp.to_str().unwrap(), "txt", "诗集", 20).unwrap();
        let _ = fs::remove_file(&tmp);
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].chapter_index, 1);
        assert_eq!(hits[0].paragraph_index, 0);
        assert!(hits[0].snippet.contains("诗集"));
    }

    #[test]
    fn parses_epub_images_and_dedups_leading_heading() {
        let html = r#"<html><body>
            <h1>第一章 启程</h1>
            <p><img src="images/pic%2001.png" alt="插画一"/></p>
            <svg><image xlink:href="../media/cover.jpg"/></svg>
            <p>清晨的薄雾笼罩着山谷。</p>
        </body></html>"#;
        let mut blocks = html_to_blocks(html, "OEBPS/Text");
        dedup_leading_heading(&mut blocks, "第一章 启程");
        assert_eq!(blocks.len(), 3);
        assert_eq!(blocks[0].kind, "image");
        assert_eq!(blocks[0].value, "OEBPS/Text/images/pic 01.png");
        assert_eq!(blocks[0].alt, "插画一");
        assert_eq!(blocks[1].kind, "image");
        assert_eq!(blocks[1].value, "OEBPS/media/cover.jpg");
        assert_eq!(blocks[2].kind, "text");
        assert_eq!(blocks[2].value, "清晨的薄雾笼罩着山谷。");
    }

    #[test]
    fn parses_aio_markdown_novel_front_matter_images_and_chapter_search() {
        let png_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+X2dIAAAAASUVORK5CYII=";
        let md = format!(
            "---\naio_format: novel-md/1\ntitle: 云端灯塔测试\nauthor: 林澈\ncover: data:image/png;base64,{png}\ntags: [科幻, 短篇]\ndescription: |\n  平流层之上的第七号灯塔。\n  磁暴夜里不灭的航标。\n---\n\n# 第一章 雾海信标\n\n![黎明插画](data:image/png;base64,{png})\n\n## 观测台\n\n陈屿端着**黑咖啡**望向云海。\n\n> 灯塔为远行者而亮。\n\n---\n\n第二段里再次提到灯塔与咖啡。\n\n# 第二章 归航\n\n晨光洒在甲板上。\n",
            png = png_b64
        );
        let tmp = std::env::temp_dir().join("aio_test_novel_md.md");
        fs::write(&tmp, md).unwrap();
        let path_str = tmp.to_str().unwrap();

        let toc = get_toc(path_str, "md").unwrap();
        assert_eq!(toc.title, "云端灯塔测试");
        assert_eq!(toc.author, "林澈");
        assert!(toc.description.contains("第七号灯塔"));
        assert_eq!(toc.tags, vec!["科幻", "短篇"]);
        assert_eq!(toc.chapters.len(), 2);
        assert!(toc.total_chars > 20);

        let cover = get_novel_cover_bytes(path_str, "md", None).unwrap().unwrap();
        assert!(cover.starts_with(b"\x89PNG"));

        let ch0 = get_chapter(path_str, "md", 0).unwrap();
        assert_eq!(ch0.blocks[0].kind, "image");
        assert_eq!(ch0.blocks[0].alt, "黎明插画");
        assert_eq!(ch0.blocks[1].kind, "heading");
        assert_eq!(ch0.blocks[1].value, "观测台");
        assert_eq!(ch0.blocks[2].kind, "text");
        assert_eq!(ch0.blocks[2].value, "陈屿端着黑咖啡望向云海。");
        assert_eq!(ch0.blocks[3].kind, "quote");
        assert_eq!(ch0.blocks[4].kind, "divider");

        let img_bytes = get_novel_image_bytes(path_str, "md", &ch0.blocks[0].value).unwrap().unwrap();
        assert!(img_bytes.starts_with(b"\x89PNG"));

        let ch_hits = search_novel_chapter(path_str, "md", 0, "灯塔", 20).unwrap();
        assert_eq!(ch_hits.len(), 2);
        let book_hits = search_novel(path_str, "md", "甲板", 20).unwrap();
        assert_eq!(book_hits.len(), 1);
        assert_eq!(book_hits[0].chapter_index, 1);

        let _ = fs::remove_file(&tmp);
    }
}

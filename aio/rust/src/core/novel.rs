use crate::api::models::{
    NovelChapterContent, NovelChapterMeta, NovelItem, NovelSearchMatch, NovelTocResult,
};
use crate::core::util::{
    decode_text_bytes, find_sibling_cover, is_hidden_or_junk, is_novel_ext, make_stable_id,
    modified_ms, natural_cmp, normalize_rel_path,
};
use anyhow::{anyhow, Result};
use quick_xml::events::Event;
use quick_xml::Reader;
use regex::Regex;
use std::collections::HashMap;
use std::fs::{self, File};
use std::io::Read;
use std::path::Path;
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
        if let Ok(epub_meta) = read_epub_structure(path) {
            if !epub_meta.title.trim().is_empty() {
                title = epub_meta.title;
            }
            if !epub_meta.author.trim().is_empty() {
                author = epub_meta.author;
            }
            has_embedded_cover = epub_meta.cover_href.is_some();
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
    opf_dir: String,
    spine_hrefs: Vec<String>,
    toc_titles: HashMap<String, String>,
    cover_href: Option<String>,
}

fn resolve_zip_path(base_dir: &str, href: &str) -> String {
    let clean_href = href.split('#').next().unwrap_or(href);
    let combined = if base_dir.is_empty() {
        clean_href.to_string()
    } else {
        format!("{}/{}", base_dir.trim_end_matches('/'), clean_href.trim_start_matches('/'))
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

fn read_zip_string(archive: &mut ZipArchive<File>, name: &str) -> Option<String> {
    let mut file = archive.by_name(name).ok()?;
    let mut buf = Vec::new();
    file.read_to_end(&mut buf).ok()?;
    Some(decode_text_bytes(&buf))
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
    let mut manifest: HashMap<String, String> = HashMap::new();
    let mut spine_ids: Vec<String> = Vec::new();
    let mut cover_id: Option<String> = None;
    let mut cover_href: Option<String> = None;
    let mut ncx_href: Option<String> = None;
    let mut nav_href: Option<String> = None;

    let mut in_title = false;
    let mut in_creator = false;
    let mut r2 = Reader::from_str(&opf_xml);
    buf.clear();
    loop {
        match r2.read_event_into(&mut buf) {
            Ok(Event::Start(e)) => match e.local_name().as_ref() {
                b"title" => in_title = true,
                b"creator" => in_creator = true,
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
                }
            }
            Ok(Event::End(e)) => match e.local_name().as_ref() {
                b"title" => in_title = false,
                b"creator" => in_creator = false,
                _ => {}
            },
            Ok(Event::Eof) | Err(_) => break,
            _ => {}
        }
        buf.clear();
    }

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

    Ok(EpubStructure {
        title,
        author,
        opf_dir,
        spine_hrefs,
        toc_titles,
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

fn html_to_paragraphs(html: &str) -> Vec<String> {
    // Strip <head>, <style>, <script> blocks cleanly via quick-xml (lenient mode)
    let mut reader = Reader::from_str(html);
    reader.config_mut().check_end_names = false;
    let mut buf = Vec::new();
    let mut skip_depth = 0usize;
    let mut paragraphs: Vec<String> = Vec::new();
    let mut current = String::new();

    let flush = |cur: &mut String, paras: &mut Vec<String>| {
        let cleaned = cur
            .replace('\u{00A0}', " ")
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ");
        if !cleaned.is_empty() {
            paras.push(cleaned);
        }
        cur.clear();
    };

    loop {
        match reader.read_event_into(&mut buf) {
            Ok(Event::Start(e)) => {
                let name = String::from_utf8_lossy(e.local_name().as_ref()).to_ascii_lowercase();
                if matches!(name.as_str(), "head" | "style" | "script" | "title" | "svg") {
                    skip_depth += 1;
                } else if skip_depth == 0
                    && matches!(name.as_str(), "p" | "div" | "h1" | "h2" | "h3" | "h4" | "h5" | "h6" | "li" | "blockquote")
                {
                    flush(&mut current, &mut paragraphs);
                }
            }
            Ok(Event::Empty(e)) => {
                if skip_depth == 0 {
                    let name = String::from_utf8_lossy(e.local_name().as_ref()).to_ascii_lowercase();
                    if name == "br" || name == "hr" {
                        flush(&mut current, &mut paragraphs);
                    }
                }
            }
            Ok(Event::End(e)) => {
                let name = String::from_utf8_lossy(e.local_name().as_ref()).to_ascii_lowercase();
                if matches!(name.as_str(), "head" | "style" | "script" | "title" | "svg") {
                    skip_depth = skip_depth.saturating_sub(1);
                } else if skip_depth == 0
                    && matches!(name.as_str(), "p" | "div" | "h1" | "h2" | "h3" | "h4" | "h5" | "h6" | "li" | "blockquote")
                {
                    flush(&mut current, &mut paragraphs);
                }
            }
            Ok(Event::Text(t)) if skip_depth == 0 => {
                let text = t
                    .unescape()
                    .map(|c| c.into_owned())
                    .unwrap_or_else(|_| String::from_utf8_lossy(t.as_ref()).into_owned());
                current.push_str(&text);
            }
            Ok(Event::CData(t)) if skip_depth == 0 => {
                current.push_str(&String::from_utf8_lossy(t.as_ref()));
            }
            Ok(Event::Eof) => break,
            Err(_) => break,
            _ => {}
        }
        buf.clear();
    }
    flush(&mut current, &mut paragraphs);
    paragraphs
}

pub fn get_toc(abs_path: &str, format: &str) -> Result<NovelTocResult> {
    let path = Path::new(abs_path);
    let fallback_title = path
        .file_stem()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_else(|| "未命名小说".to_string());

    if format == "txt" {
        let split = load_txt_chapters_cached(path)?;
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
            chapters,
        });
    }

    let epub = read_epub_structure(path)?;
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
                char_count: 0,
            }
        })
        .collect();

    Ok(NovelTocResult {
        title: if epub.title.is_empty() { fallback_title } else { epub.title },
        author: epub.author,
        chapters,
    })
}

pub fn get_chapter(abs_path: &str, format: &str, chapter_index: u32) -> Result<NovelChapterContent> {
    let path = Path::new(abs_path);
    if format == "txt" {
        let split = load_txt_chapters_cached(path)?;
        let idx = chapter_index as usize;
        let ch = split
            .get(idx)
            .ok_or_else(|| anyhow!("Chapter {} out of range", chapter_index))?;
        return Ok(NovelChapterContent {
            index: chapter_index,
            title: ch.title.clone(),
            paragraphs: ch.paragraphs.clone(),
        });
    }

    let epub = read_epub_structure(path)?;
    let href = epub
        .spine_hrefs
        .get(chapter_index as usize)
        .ok_or_else(|| anyhow!("EPUB spine index {} out of range", chapter_index))?;
    let file = File::open(path)?;
    let mut archive = ZipArchive::new(file)?;
    let html = read_zip_string(&mut archive, href)
        .ok_or_else(|| anyhow!("Failed to read EPUB chapter {}", href))?;
    let paragraphs = html_to_paragraphs(&html);
    let title = epub
        .toc_titles
        .get(href)
        .cloned()
        .unwrap_or_else(|| format!("第 {} 章", chapter_index + 1));

    Ok(NovelChapterContent {
        index: chapter_index,
        title,
        paragraphs,
    })
}

pub fn get_novel_cover_bytes(
    abs_path: &str,
    format: &str,
    cover_path: Option<String>,
) -> Result<Option<Vec<u8>>> {
    if let Some(cp) = cover_path {
        let p = Path::new(&cp);
        if p.is_file() {
            return Ok(Some(fs::read(p)?));
        }
    }
    if format == "epub" {
        let path = Path::new(abs_path);
        if let Ok(epub) = read_epub_structure(path) {
            if let Some(href) = epub.cover_href {
                let file = File::open(path)?;
                let mut archive = ZipArchive::new(file)?;
                let mut cover_bytes: Option<Vec<u8>> = None;
                if let Ok(mut entry) = archive.by_name(&href) {
                    let mut buf = Vec::new();
                    entry.read_to_end(&mut buf)?;
                    cover_bytes = Some(buf);
                }
                if cover_bytes.is_some() {
                    return Ok(cover_bytes);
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

    if format == "txt" {
        let chapters = load_txt_chapters_cached(path)?;
        for (idx, ch) in chapters.iter().enumerate() {
            for para in &ch.paragraphs {
                if para.to_lowercase().contains(&needle) {
                    results.push(NovelSearchMatch {
                        chapter_index: idx as u32,
                        chapter_title: ch.title.clone(),
                        snippet: build_snippet(para, &needle),
                    });
                    if results.len() >= limit {
                        return Ok(results);
                    }
                    break; // One best match per chapter keeps results crisp & scannable
                }
            }
        }
        return Ok(results);
    }

    let epub = read_epub_structure(path)?;
    let file = File::open(path)?;
    let mut archive = ZipArchive::new(file)?;
    for (idx, href) in epub.spine_hrefs.iter().enumerate() {
        let Some(html) = read_zip_string(&mut archive, href) else {
            continue;
        };
        let paragraphs = html_to_paragraphs(&html);
        for para in &paragraphs {
            if para.to_lowercase().contains(&needle) {
                let title = epub
                    .toc_titles
                    .get(href)
                    .cloned()
                    .unwrap_or_else(|| format!("第 {} 章", idx + 1));
                results.push(NovelSearchMatch {
                    chapter_index: idx as u32,
                    chapter_title: title,
                    snippet: build_snippet(para, &needle),
                });
                if results.len() >= limit {
                    return Ok(results);
                }
                break;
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
        assert!(hits[0].snippet.contains("诗集"));
    }
}

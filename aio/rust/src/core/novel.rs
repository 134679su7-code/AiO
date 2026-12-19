use crate::api::models::{
    NovelChapterContent, NovelChapterMeta, NovelContentBlock, NovelItem, NovelSearchMatch,
    NovelTocResult,
};
use crate::core::util::{
    atomic_replace_file, decode_text_bytes, detect_image_format, find_sibling_cover,
    is_hidden_or_junk, is_inside_root, is_library_transfer_dir, is_novel_ext, make_stable_id,
    modified_ms, natural_cmp, normalize_rel_path, now_ms, xml_escape,
};
use crate::core::vault;
use anyhow::{anyhow, Result};
use base64::Engine as _;
use quick_xml::events::Event;
use quick_xml::Reader;
use regex::Regex;
use std::collections::HashMap;
use std::fs::{self, File};
use std::io::{Cursor, Read, Seek, Write};
use std::path::Path;
use std::sync::{Arc, Mutex, OnceLock};
use walkdir::WalkDir;
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipArchive, ZipWriter};

pub fn scan_novels_dir(library_root: &Path, novels_root: &Path) -> Vec<NovelItem> {
    let mut novels = Vec::new();
    if !novels_root.is_dir() {
        return novels;
    }

    for entry in WalkDir::new(novels_root)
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

pub fn scan_single_novel_for_vault(parent: &Path, path: &Path, fmt: &str) -> Result<NovelItem> {
    parse_novel_item(parent, parent, path, fmt)
}

pub fn clear_vault_caches() {
    if let Some(cache) = TXT_BOOK_CACHE.get() {
        if let Ok(mut guard) = cache.lock() {
            guard.retain(|b| !vault::is_vault_uri(&b.path));
        }
    }
    if let Some(cache) = EPUB_STRUCT_CACHE.get() {
        if let Ok(mut guard) = cache.lock() {
            guard.retain(|b| !vault::is_vault_uri(&b.path));
        }
    }
}

pub fn invalidate_epub_cache(path: &str) {
    if let Some(cache) = EPUB_STRUCT_CACHE.get() {
        if let Ok(mut guard) = cache.lock() {
            guard.retain(|b| b.path != path);
        }
    }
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
    } else if fmt == "pdf" {
        // PDF books render Page 1 natively on Android (PdfRenderer) / Windows (WinRT PdfDocument)
        has_embedded_cover = true;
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
    let mut mod_ms = modified_ms(&meta);
    if sidecar.is_file() {
        if let Ok(sm) = fs::metadata(&sidecar) {
            mod_ms = mod_ms.max(modified_ms(&sm));
        }
    }
    if let Some(ref cp) = cover_path {
        if let Ok(cm) = fs::metadata(cp) {
            mod_ms = mod_ms.max(modified_ms(&cm));
        }
    }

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
        modified_ms: mod_ms,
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
    let key = path.to_string_lossy().to_string();
    let is_vault = vault::is_vault_uri(&key);

    let (size_bytes, mod_ms) = if is_vault {
        (0u64, 0i64)
    } else {
        let meta = fs::metadata(path)?;
        (meta.len(), modified_ms(&meta))
    };

    let cache = TXT_BOOK_CACHE.get_or_init(|| Mutex::new(Vec::new()));
    if let Ok(guard) = cache.lock() {
        if let Some(hit) = guard.iter().find(|b| {
            b.path == key && (is_vault || (b.size_bytes == size_bytes && b.modified_ms == mod_ms))
        }) {
            return Ok(hit.chapters.clone());
        }
    }

    let bytes = if is_vault {
        vault::read_vault_blob_bytes(&key)?
    } else {
        fs::read(path)?
    };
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
    let key = path.to_string_lossy().to_string();
    let is_vault = vault::is_vault_uri(&key);

    let (size_bytes, mod_ms) = if is_vault {
        (0u64, 0i64)
    } else {
        let meta = fs::metadata(path)?;
        (meta.len(), modified_ms(&meta))
    };

    let cache = EPUB_STRUCT_CACHE.get_or_init(|| Mutex::new(Vec::new()));
    if let Ok(guard) = cache.lock() {
        if let Some(hit) = guard.iter().find(|b| {
            b.path == key && (is_vault || (b.size_bytes == size_bytes && b.modified_ms == mod_ms))
        }) {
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

fn read_zip_bytes<R: Read + Seek>(archive: &mut ZipArchive<R>, name: &str) -> Option<Vec<u8>> {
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

fn read_zip_string<R: Read + Seek>(archive: &mut ZipArchive<R>, name: &str) -> Option<String> {
    let buf = read_zip_bytes(archive, name)?;
    Some(decode_text_bytes(&buf))
}

fn read_epub_entry_bytes(abs_path: &str, name: &str) -> Result<Option<Vec<u8>>> {
    if vault::is_vault_uri(abs_path) {
        let raw = vault::read_vault_blob_bytes(abs_path)?;
        let mut archive = ZipArchive::new(Cursor::new(raw))?;
        Ok(read_zip_bytes(&mut archive, name))
    } else {
        let file = File::open(Path::new(abs_path))?;
        let mut archive = ZipArchive::new(file)?;
        Ok(read_zip_bytes(&mut archive, name))
    }
}

fn read_epub_entry_string(abs_path: &str, name: &str) -> Result<Option<String>> {
    Ok(read_epub_entry_bytes(abs_path, name)?.map(|b| decode_text_bytes(&b)))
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
    let path_str = path.to_string_lossy();
    if vault::is_vault_uri(&path_str) {
        let bytes = vault::read_vault_blob_bytes(&path_str)?;
        let mut archive = ZipArchive::new(Cursor::new(bytes))?;
        return read_epub_structure_from_archive(&mut archive);
    }
    let file = File::open(path)?;
    let mut archive = ZipArchive::new(file)?;
    read_epub_structure_from_archive(&mut archive)
}

fn read_epub_structure_from_archive<R: Read + Seek>(
    archive: &mut ZipArchive<R>,
) -> Result<EpubStructure> {
    // 1. META-INF/container.xml -> rootfile full-path
    let container_xml = read_zip_string(archive, "META-INF/container.xml")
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
    let opf_xml = read_zip_string(archive, &opf_path)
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
        if let Some(xml) = read_zip_string(archive, &ncx) {
            let ncx_dir = ncx.rsplit_once('/').map(|(d, _)| d).unwrap_or("");
            parse_ncx_titles(&xml, ncx_dir, &mut toc_titles);
        }
    }
    if toc_titles.is_empty() {
        if let Some(nav) = nav_href {
            if let Some(xml) = read_zip_string(archive, &nav) {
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
            if let Some(html) = read_zip_string(archive, href) {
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

fn decode_data_uri_bytes(uri: &str) -> Option<Vec<u8>> {
    let rest = uri.strip_prefix("data:")?;
    let (_, b64_raw) = rest.split_once(";base64,")?;
    let compact: String = b64_raw.chars().filter(|c| !c.is_whitespace()).collect();
    base64::engine::general_purpose::STANDARD.decode(compact).ok()
}

pub fn get_toc(abs_path: &str, format: &str) -> Result<NovelTocResult> {
    let path = Path::new(abs_path);
    let fallback_title = path
        .file_stem()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_else(|| "未命名小说".to_string());

    if format == "pdf" {
        return Ok(NovelTocResult {
            title: fallback_title,
            author: String::new(),
            description: String::new(),
            tags: Vec::new(),
            total_chars: 0,
            chapters: Vec::new(),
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
        for href in epub.spine_hrefs.iter().take(3) {
            if let Ok(Some(html)) = read_epub_entry_string(abs_path, href) {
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
    if format == "pdf" {
        return Err(anyhow!("PDF books are rendered via native PDF page renderer"));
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
    let html = read_epub_entry_string(abs_path, href)?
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
    _format: &str,
    image_ref: &str,
) -> Result<Option<Vec<u8>>> {
    let raw = if image_ref.starts_with("data:") {
        decode_data_uri_bytes(image_ref)
    } else {
        read_epub_entry_bytes(abs_path, image_ref)?
    };
    match raw {
        Some(bytes) => Ok(Some(crate::core::avif::decode_avif_to_bmp_if_needed(bytes)?)),
        None => Ok(None),
    }
}

pub fn get_novel_cover_bytes(
    abs_path: &str,
    format: &str,
    cover_path: Option<String>,
) -> Result<Option<Vec<u8>>> {
    let path = Path::new(abs_path);
    // 1. Sibling cover file (or vault encrypted cover blob)
    if let Some(cp) = cover_path {
        if vault::is_vault_uri(&cp) {
            if let Ok(raw) = vault::read_vault_blob_bytes(&cp) {
                return Ok(Some(crate::core::avif::decode_avif_to_bmp_if_needed(raw)?));
            }
        } else {
            let p = Path::new(&cp);
            if p.is_file() {
                let raw = fs::read(p)?;
                return Ok(Some(crate::core::avif::decode_avif_to_bmp_if_needed(raw)?));
            }
        }
    }
    // 2. EPUB embedded cover
    if format == "epub" {
        if let Ok(epub) = load_epub_structure_cached(path) {
            if let Some(href) = &epub.cover_href {
                if let Some(bytes) = read_epub_entry_bytes(abs_path, href)? {
                    return Ok(Some(crate::core::avif::decode_avif_to_bmp_if_needed(bytes)?));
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

    if format == "pdf" {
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
    if vault::is_vault_uri(abs_path) {
        let raw = vault::read_vault_blob_bytes(abs_path)?;
        let mut archive = ZipArchive::new(Cursor::new(raw))?;
        search_epub_archive(&epub, &mut archive, &needle, limit, &mut results);
    } else {
        let file = File::open(path)?;
        let mut archive = ZipArchive::new(file)?;
        search_epub_archive(&epub, &mut archive, &needle, limit, &mut results);
    }
    Ok(results)
}

fn search_epub_archive<R: Read + Seek>(
    epub: &EpubStructure,
    archive: &mut ZipArchive<R>,
    needle: &str,
    limit: usize,
    results: &mut Vec<NovelSearchMatch>,
) {
    for (idx, href) in epub.spine_hrefs.iter().enumerate() {
        let Some(html) = read_zip_string(archive, href) else {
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
            if block.kind != "image" && block.kind != "divider" && block.value.to_lowercase().contains(needle) {
                results.push(NovelSearchMatch {
                    chapter_index: idx as u32,
                    chapter_title: title.clone(),
                    paragraph_index: b_idx as u32,
                    snippet: build_snippet(&block.value, needle),
                });
                per_ch += 1;
                if results.len() >= limit {
                    return;
                }
                if per_ch >= 2 {
                    break;
                }
            }
        }
    }
}

pub fn convert_chinese_script(text: &str, mode: &str) -> String {
    match mode {
        "simplified" => zhconv::zhconv(text, zhconv::Variant::ZhHans),
        "traditional" => zhconv::zhconv(text, zhconv::Variant::ZhHant),
        _ => text.to_string(),
    }
}

fn strip_xml_elements(section: &str, tag_local_names: &[&str]) -> String {
    let mut out = section.to_string();
    for local in tag_local_names {
        let pair_pat = format!(
            r"(?is)<(?:[a-zA-Z0-9_-]+:)?{}\b[^>]*>.*?</(?:[a-zA-Z0-9_-]+:)?{}\s*>\s*",
            regex::escape(local),
            regex::escape(local)
        );
        if let Ok(re) = Regex::new(&pair_pat) {
            out = re.replace_all(&out, "").into_owned();
        }
        let self_pat = format!(
            r"(?is)<(?:[a-zA-Z0-9_-]+:)?{}\b[^>]*/\s*>\s*",
            regex::escape(local)
        );
        if let Ok(re) = Regex::new(&self_pat) {
            out = re.replace_all(&out, "").into_owned();
        }
    }
    out
}

fn rewrite_epub_opf_xml(
    opf_xml: &str,
    title: &str,
    author: &str,
    description: &str,
    tags: &[String],
    new_cover_rel_href: Option<(&str, &str)>, // (relative_href_from_opf, mime)
) -> Result<String> {
    let meta_open_re = Regex::new(r"(?is)<(?:[a-zA-Z0-9_-]+:)?metadata\b[^>]*>")?;
    let meta_close_re = Regex::new(r"(?is)</(?:[a-zA-Z0-9_-]+:)?metadata\s*>")?;
    let open_m = meta_open_re
        .find(opf_xml)
        .ok_or_else(|| anyhow!("OPF 缺少 <metadata> 节点"))?;
    let close_m = meta_close_re
        .find(&opf_xml[open_m.end()..])
        .ok_or_else(|| anyhow!("OPF 缺少 </metadata> 结束标签"))?;
    let meta_end_abs = open_m.end() + close_m.start();

    let mut meta_open_tag = opf_xml[open_m.start()..open_m.end()].to_string();
    if !meta_open_tag.contains("xmlns:dc=") && !opf_xml.contains("xmlns:dc=") {
        meta_open_tag.insert_str(
            meta_open_tag.len() - 1,
            " xmlns:dc=\"http://purl.org/dc/elements/1.1/\"",
        );
    }

    let orig_inner = &opf_xml[open_m.end()..meta_end_abs];
    let mut cleaned_inner =
        strip_xml_elements(orig_inner, &["title", "creator", "description", "subject"]);
    if new_cover_rel_href.is_some() {
        let cover_meta_re =
            Regex::new(r#"(?is)<meta\b[^>]*\bname\s*=\s*["']cover["'][^>]*/?\s*>(?:</meta\s*>)?\s*"#)?;
        cleaned_inner = cover_meta_re.replace_all(&cleaned_inner, "").into_owned();
    }

    let mut injected = String::new();
    if !title.trim().is_empty() {
        injected.push_str(&format!("\n    <dc:title>{}</dc:title>", xml_escape(title.trim())));
    }
    if !author.trim().is_empty() {
        injected.push_str(&format!(
            "\n    <dc:creator>{}</dc:creator>",
            xml_escape(author.trim())
        ));
    }
    if !description.trim().is_empty() {
        injected.push_str(&format!(
            "\n    <dc:description>{}</dc:description>",
            xml_escape(description.trim())
        ));
    }
    for t in tags {
        let clean = t.trim();
        if !clean.is_empty() {
            injected.push_str(&format!(
                "\n    <dc:subject>{}</dc:subject>",
                xml_escape(clean)
            ));
        }
    }
    if new_cover_rel_href.is_some() {
        injected.push_str("\n    <meta name=\"cover\" content=\"aio-cover-image\"/>");
    }

    let mut rebuilt = String::with_capacity(opf_xml.len() + injected.len() + 256);
    rebuilt.push_str(&opf_xml[..open_m.start()]);
    rebuilt.push_str(&meta_open_tag);
    rebuilt.push_str(&cleaned_inner.trim_end());
    rebuilt.push_str(&injected);
    rebuilt.push('\n');
    rebuilt.push_str(&opf_xml[meta_end_abs..]);

    // Update <manifest> cover-image item when replacing cover
    if let Some((rel_href, mime)) = new_cover_rel_href {
        let man_open_re = Regex::new(r"(?is)<(?:[a-zA-Z0-9_-]+:)?manifest\b[^>]*>")?;
        let man_close_re = Regex::new(r"(?is)</(?:[a-zA-Z0-9_-]+:)?manifest\s*>")?;
        if let Some(mo) = man_open_re.find(&rebuilt) {
            if let Some(mc) = man_close_re.find(&rebuilt[mo.end()..]) {
                let man_end = mo.end() + mc.start();
                let mut man_inner = rebuilt[mo.end()..man_end].to_string();

                // Remove any previous `aio-cover-image` item or duplicate item pointing at same href
                let prev_aio_re = Regex::new(
                    r#"(?is)<(?:[a-zA-Z0-9_-]+:)?item\b[^>]*\bid\s*=\s*["']aio-cover-image["'][^>]*/\s*>\s*"#,
                )?;
                man_inner = prev_aio_re.replace_all(&man_inner, "").into_owned();

                let same_href_re = Regex::new(&format!(
                    r#"(?is)<(?:[a-zA-Z0-9_-]+:)?item\b[^>]*\bhref\s*=\s*["']{}["'][^>]*/\s*>\s*"#,
                    regex::escape(rel_href)
                ))?;
                man_inner = same_href_re.replace_all(&man_inner, "").into_owned();

                // Strip `cover-image` from any older manifest item's properties attribute
                let old_cov_prop_re =
                    Regex::new(r#"(?i)\s*properties\s*=\s*["']\s*cover-image\s*["']"#)?;
                man_inner = old_cov_prop_re.replace_all(&man_inner, "").into_owned();

                let item_xml = format!(
                    "\n    <item id=\"aio-cover-image\" href=\"{}\" media-type=\"{}\" properties=\"cover-image\"/>\n  ",
                    xml_escape(rel_href),
                    xml_escape(mime)
                );
                let mut final_opf = String::with_capacity(rebuilt.len() + item_xml.len());
                final_opf.push_str(&rebuilt[..mo.end()]);
                final_opf.push_str(&man_inner);
                final_opf.push_str(&item_xml);
                final_opf.push_str(&rebuilt[man_end..]);
                rebuilt = final_opf;
            }
        }
    }

    Ok(rebuilt)
}

/// Losslessly writes updated Dublin Core metadata & optional embedded cover directly back into
/// a standard EPUB archive (`mimetype` stored uncompressed first, untouched entries raw-copied).
#[allow(clippy::too_many_arguments)]
pub fn update_epub_metadata(
    library_root: &Path,
    abs_path: &str,
    title: String,
    author: String,
    description: String,
    tags: Vec<String>,
    cover_bytes: Option<Vec<u8>>,
    cover_ext: Option<String>,
) -> Result<bool> {
    let path = Path::new(abs_path);
    if !path.is_file() || !is_inside_root(library_root, path) {
        return Err(anyhow!("安全拦截：目标图书不在当前媒体库内"));
    }
    if is_novel_ext(path) != Some("epub") {
        return Err(anyhow!("仅 EPUB 电子书支持直接写回内嵌信息与封面"));
    }

    // 1. Locate OPF inside archive
    let (opf_path, opf_xml) = {
        let f = File::open(path)?;
        let mut archive = ZipArchive::new(f)?;
        let container_xml = read_zip_string(&mut archive, "META-INF/container.xml")
            .ok_or_else(|| anyhow!("EPUB 缺少 META-INF/container.xml"))?;
        let mut opf_p = String::new();
        let mut reader = Reader::from_str(&container_xml);
        let mut buf = Vec::new();
        loop {
            match reader.read_event_into(&mut buf) {
                Ok(Event::Empty(e)) | Ok(Event::Start(e)) => {
                    if e.local_name().as_ref() == b"rootfile" {
                        for attr in e.attributes().flatten() {
                            if attr.key.as_ref() == b"full-path" {
                                opf_p = attr.unescape_value().unwrap_or_default().to_string();
                            }
                        }
                    }
                }
                Ok(Event::Eof) | Err(_) => break,
                _ => {}
            }
            buf.clear();
        }
        if opf_p.is_empty() {
            return Err(anyhow!("无法定位 EPUB OPF 路径"));
        }
        let xml = read_zip_string(&mut archive, &opf_p)
            .ok_or_else(|| anyhow!("EPUB 缺少 OPF 文件: {}", opf_p))?;
        (opf_p, xml)
    };

    let opf_dir = opf_path
        .rsplit_once('/')
        .map(|(d, _)| d.to_string())
        .unwrap_or_default();

    let cover_plan: Option<(String, String, &'static str, Vec<u8>)> = match cover_bytes {
        Some(bytes) if !bytes.is_empty() => {
            let (ext, mime) = detect_image_format(&bytes, cover_ext.as_deref());
            let rel_href = format!("images/aio_cover.{}", ext);
            let full_zip_path = resolve_zip_path(&opf_dir, &rel_href);
            Some((rel_href, full_zip_path, mime, bytes))
        }
        _ => None,
    };

    let new_opf = rewrite_epub_opf_xml(
        &opf_xml,
        &title,
        &author,
        &description,
        &tags,
        cover_plan
            .as_ref()
            .map(|(rel, _, mime, _)| (rel.as_str(), *mime)),
    )?;

    let fname = path
        .file_name()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_else(|| "book.epub".to_string());
    let tmp_path = path.with_file_name(format!(".{}.aio_edit_{}", fname, now_ms()));

    {
        let src_file = File::open(path)?;
        let mut archive = ZipArchive::new(src_file)?;
        let dst_file = File::create(&tmp_path)?;
        let mut writer = ZipWriter::new(dst_file);

        // EPUB spec requires `mimetype` as the very first uncompressed entry
        let stored = SimpleFileOptions::default().compression_method(CompressionMethod::Stored);
        let deflated = SimpleFileOptions::default().compression_method(CompressionMethod::Deflated);
        writer.start_file("mimetype", stored)?;
        writer.write_all(b"application/epub+zip")?;

        let new_cover_zip_lower = cover_plan
            .as_ref()
            .map(|(_, full, _, _)| full.to_ascii_lowercase());
        let opf_lower = opf_path.to_ascii_lowercase();

        for i in 0..archive.len() {
            let entry = archive.by_index(i)?;
            let name_lower = entry.name().to_ascii_lowercase();
            if name_lower == "mimetype" || name_lower == opf_lower {
                continue;
            }
            if let Some(ref cov_low) = new_cover_zip_lower {
                if &name_lower == cov_low {
                    continue;
                }
            }
            writer.raw_copy_file(entry)?;
        }

        writer.start_file(&opf_path, deflated)?;
        writer.write_all(new_opf.as_bytes())?;

        if let Some((_, full_zip_path, _, bytes)) = cover_plan {
            writer.start_file(&full_zip_path, stored)?;
            writer.write_all(&bytes)?;
        }

        writer.finish()?;
    }

    atomic_replace_file(&tmp_path, path)?;

    // Invalidate in-memory EPUB structure cache so immediate rescan picks up new title/author/cover
    if let Some(cache) = EPUB_STRUCT_CACHE.get() {
        if let Ok(mut guard) = cache.lock() {
            let key = path.to_string_lossy().to_string();
            guard.retain(|b| b.path != key);
        }
    }

    Ok(true)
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
    fn parses_standard_epub3_metadata_tags_images_and_chapter_search() {
        use std::io::Write;
        use zip::write::SimpleFileOptions;
        use zip::CompressionMethod;

        let png_bytes = base64::engine::general_purpose::STANDARD
            .decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+X2dIAAAAASUVORK5CYII=")
            .unwrap();
        let tmp = std::env::temp_dir().join("aio_test_standard_epub3.epub");
        {
            let f = File::create(&tmp).unwrap();
            let mut z = zip::ZipWriter::new(f);
            let stored = SimpleFileOptions::default().compression_method(CompressionMethod::Stored);
            let deflated = SimpleFileOptions::default().compression_method(CompressionMethod::Deflated);

            z.start_file("mimetype", stored).unwrap();
            z.write_all(b"application/epub+zip").unwrap();
            z.start_file("META-INF/container.xml", deflated).unwrap();
            z.write_all(br#"<?xml version="1.0" encoding="UTF-8"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>"#).unwrap();
            z.start_file("OEBPS/content.opf", deflated).unwrap();
            z.write_all(r#"<?xml version="1.0" encoding="UTF-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:identifier id="uid">urn:uuid:aio-test-1</dc:identifier>
    <dc:title>云端灯塔测试</dc:title>
    <dc:creator>林澈</dc:creator>
    <dc:language>zh-CN</dc:language>
    <dc:description>平流层之上的第七号灯塔。</dc:description>
    <dc:subject>科幻</dc:subject>
    <dc:subject>短篇</dc:subject>
    <meta name="cover" content="cover-img"/>
  </metadata>
  <manifest>
    <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
    <item id="cover-img" href="images/cover.png" media-type="image/png" properties="cover-image"/>
    <item id="ill-1" href="images/ill1.png" media-type="image/png"/>
    <item id="ch1" href="text/ch01.xhtml" media-type="application/xhtml+xml"/>
    <item id="ch2" href="text/ch02.xhtml" media-type="application/xhtml+xml"/>
  </manifest>
  <spine>
    <itemref idref="ch1"/>
    <itemref idref="ch2"/>
  </spine>
</package>"#.as_bytes()).unwrap();
            z.start_file("OEBPS/nav.xhtml", deflated).unwrap();
            z.write_all(r#"<?xml version="1.0" encoding="UTF-8"?><html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><body><nav epub:type="toc"><ol><li><a href="text/ch01.xhtml">第一章 雾海信标</a></li><li><a href="text/ch02.xhtml">第二章 归航</a></li></ol></nav></body></html>"#.as_bytes()).unwrap();
            z.start_file("OEBPS/images/cover.png", stored).unwrap();
            z.write_all(&png_bytes).unwrap();
            z.start_file("OEBPS/images/ill1.png", stored).unwrap();
            z.write_all(&png_bytes).unwrap();
            z.start_file("OEBPS/text/ch01.xhtml", deflated).unwrap();
            z.write_all(r#"<?xml version="1.0" encoding="UTF-8"?><html xmlns="http://www.w3.org/1999/xhtml"><body><h1>第一章 雾海信标</h1><p><img src="../images/ill1.png" alt="黎明插画"/></p><p>陈屿端着黑咖啡望向云海。</p><p>第二段再次提到灯塔与咖啡。</p></body></html>"#.as_bytes()).unwrap();
            z.start_file("OEBPS/text/ch02.xhtml", deflated).unwrap();
            z.write_all(r#"<?xml version="1.0" encoding="UTF-8"?><html xmlns="http://www.w3.org/1999/xhtml"><body><h1>第二章 归航</h1><p>晨光洒在甲板上。</p></body></html>"#.as_bytes()).unwrap();
            z.finish().unwrap();
        }

        let path_str = tmp.to_str().unwrap();
        let toc = get_toc(path_str, "epub").unwrap();
        assert_eq!(toc.title, "云端灯塔测试");
        assert_eq!(toc.author, "林澈");
        assert!(toc.description.contains("第七号灯塔"));
        assert_eq!(toc.tags, vec!["科幻", "短篇"]);
        assert_eq!(toc.chapters.len(), 2);
        assert!(toc.total_chars > 15);

        let cover = get_novel_cover_bytes(path_str, "epub", None).unwrap().unwrap();
        assert!(cover.starts_with(b"\x89PNG"));

        let ch0 = get_chapter(path_str, "epub", 0).unwrap();
        assert_eq!(ch0.blocks[0].kind, "image");
        assert_eq!(ch0.blocks[0].alt, "黎明插画");
        let img_bytes = get_novel_image_bytes(path_str, "epub", &ch0.blocks[0].value).unwrap().unwrap();
        assert!(img_bytes.starts_with(b"\x89PNG"));

        let ch_hits = search_novel_chapter(path_str, "epub", 0, "咖啡", 20).unwrap();
        assert_eq!(ch_hits.len(), 2);
        let book_hits = search_novel(path_str, "epub", "甲板", 20).unwrap();
        assert_eq!(book_hits.len(), 1);
        assert_eq!(book_hits[0].chapter_index, 1);

        // Verify direct EPUB metadata & cover write-back preserves mimetype first & all chapters
        let tmp_root = std::env::temp_dir().join(format!("aio_epub_edit_test_{}", now_ms()));
        let novels_dir = tmp_root.join("Novels");
        fs::create_dir_all(&novels_dir).unwrap();
        let book_path = novels_dir.join("lighthouse.epub");
        fs::copy(&tmp, &book_path).unwrap();

        let tiny_jpg: &[u8] = &[0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, b'J', b'F', b'I', b'F', 0x00, 0xFF, 0xD9];
        update_epub_metadata(
            &tmp_root,
            book_path.to_str().unwrap(),
            "新云端灯塔".to_string(),
            "林澈修订".to_string(),
            "新的故事简介内容".to_string(),
            vec!["软科幻".to_string(), "中篇".to_string()],
            Some(tiny_jpg.to_vec()),
            Some("jpg".to_string()),
        )
        .unwrap();

        // Confirm entry #0 is still uncompressed mimetype
        {
            let zf = File::open(&book_path).unwrap();
            let mut za = ZipArchive::new(zf).unwrap();
            let e0 = za.by_index(0).unwrap();
            assert_eq!(e0.name(), "mimetype");
            assert_eq!(e0.compression(), CompressionMethod::Stored);
        }

        let toc2 = get_toc(book_path.to_str().unwrap(), "epub").unwrap();
        assert_eq!(toc2.title, "新云端灯塔");
        assert_eq!(toc2.author, "林澈修订");
        assert_eq!(toc2.description, "新的故事简介内容");
        assert_eq!(toc2.tags, vec!["软科幻", "中篇"]);
        assert_eq!(toc2.chapters.len(), 2);

        let cover2 = get_novel_cover_bytes(book_path.to_str().unwrap(), "epub", None)
            .unwrap()
            .unwrap();
        assert_eq!(cover2, tiny_jpg);

        let _ = fs::remove_dir_all(&tmp_root);
        let _ = fs::remove_file(&tmp);
    }
}

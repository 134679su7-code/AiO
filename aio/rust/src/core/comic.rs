use crate::api::models::{ComicPageInfo, ComicSeries, ComicVolume};
use crate::core::util::{
    atomic_replace_file, atomic_write_bytes, decode_text_bytes, detect_image_format,
    is_comic_archive_ext, is_hidden_or_junk, is_image_ext, is_inside_root,
    is_library_transfer_dir, make_stable_id, modified_ms, natural_cmp, normalize_rel_path,
    now_ms, xml_escape,
};
use crate::core::vault;
use anyhow::{anyhow, Result};
use quick_xml::events::Event;
use quick_xml::Reader;
use std::cmp::Ordering;
use std::collections::HashMap;
use std::fs::{self, File};
use std::io::{Cursor, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipArchive, ZipWriter};

#[derive(Debug, Clone, Default)]
struct ComicInfoMeta {
    series: String,
    title: String,
    number: Option<f64>,
    author: String,
    summary: String,
    tags: Vec<String>,
    manga_rtl: bool,
    webtoon: bool,
}

struct CachedCbzPageEntry {
    name: String,
    width: u32,
    height: u32,
}

struct CachedCbzIndex {
    path: String,
    size_bytes: u64,
    modified_ms: i64,
    pages: Arc<Vec<CachedCbzPageEntry>>,
}

#[derive(Clone)]
struct CachedCbzVolMeta {
    size_bytes: u64,
    modified_ms: i64,
    page_count: u32,
    info: Option<ComicInfoMeta>,
}

static CBZ_INDEX_CACHE: OnceLock<Mutex<Vec<CachedCbzIndex>>> = OnceLock::new();
static CBZ_VOL_META_CACHE: OnceLock<Mutex<HashMap<String, CachedCbzVolMeta>>> = OnceLock::new();
static VAULT_CBZ_RAM_CACHE: OnceLock<Mutex<Vec<(String, Arc<Vec<u8>>)>>> = OnceLock::new();

pub fn clear_vault_caches() {
    if let Some(cache) = CBZ_INDEX_CACHE.get() {
        if let Ok(mut guard) = cache.lock() {
            guard.retain(|c| !vault::is_vault_uri(&c.path));
        }
    }
    if let Some(cache) = CBZ_VOL_META_CACHE.get() {
        if let Ok(mut guard) = cache.lock() {
            guard.retain(|k, _| !vault::is_vault_uri(k));
        }
    }
    if let Some(cache) = VAULT_CBZ_RAM_CACHE.get() {
        if let Ok(mut guard) = cache.lock() {
            guard.clear();
        }
    }
}

fn load_vault_cbz_bytes_cached(uri: &str) -> Result<Arc<Vec<u8>>> {
    let cache = VAULT_CBZ_RAM_CACHE.get_or_init(|| Mutex::new(Vec::new()));
    if let Ok(guard) = cache.lock() {
        if let Some((_, bytes)) = guard.iter().find(|(k, _)| k == uri) {
            return Ok(bytes.clone());
        }
    }
    let decrypted = Arc::new(vault::read_vault_blob_bytes(uri)?);
    if let Ok(mut guard) = cache.lock() {
        guard.retain(|(k, _)| k != uri);
        guard.push((uri.to_string(), decrypted.clone()));
        while guard.len() > 2 {
            guard.remove(0);
        }
    }
    Ok(decrypted)
}

pub fn scan_single_cbz_for_vault(parent: &Path, path: &Path) -> Result<ComicSeries> {
    let (vol, info) = make_cbz_volume(parent, path)?;
    let meta = info.unwrap_or_default();
    let title = if !meta.series.is_empty() {
        meta.series.clone()
    } else {
        vol.title.clone()
    };
    let rel_path = vol.rel_path.clone();
    let cover_path = vol.abs_path.clone();
    let total_pages_hint = vol.page_count;
    let mod_ms = vol.modified_ms;
    Ok(ComicSeries {
        id: make_stable_id("cms", &rel_path),
        title,
        author: meta.author,
        description: meta.summary,
        tags: meta.tags,
        manga_rtl_hint: meta.manga_rtl,
        webtoon_hint: meta.webtoon,
        folder: String::new(),
        rel_path,
        cover_volume_path: cover_path,
        cover_volume_kind: "cbz".to_string(),
        volumes: vec![vol],
        total_pages_hint,
        modified_ms: mod_ms,
    })
}

pub fn scan_single_dir_for_vault(parent: &Path, dir: &Path) -> Vec<ComicSeries> {
    let mut out = Vec::new();
    collect_series_from_dir(parent, parent, dir, &mut out);
    out
}

pub fn is_series_cover_filename(name: &str) -> bool {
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
    )
}

pub fn find_series_cover_image(dir: &Path) -> Option<PathBuf> {
    for name in [
        "cover.jpg",
        "cover.jpeg",
        "cover.png",
        "cover.webp",
        "cover.avif",
        "folder.jpg",
        "folder.jpeg",
        "folder.png",
        "folder.webp",
        "folder.avif",
    ] {
        let p = dir.join(name);
        if p.is_file() {
            return Some(p);
        }
    }
    None
}

pub fn find_series_comic_info_xml(dir: &Path) -> Option<PathBuf> {
    for name in ["ComicInfo.xml", "comicinfo.xml"] {
        let p = dir.join(name);
        if p.is_file() {
            return Some(p);
        }
    }
    None
}

fn parse_comic_info_xml_str(xml: &str) -> ComicInfoMeta {
    let mut meta = ComicInfoMeta::default();
    let mut reader = Reader::from_str(xml);
    let mut buf = Vec::new();
    let mut current_tag = String::new();
    let mut writer = String::new();
    let mut penciller = String::new();
    let mut raw_tags = Vec::new();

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
                    "series" if meta.series.is_empty() => meta.series = val,
                    "title" if meta.title.is_empty() => meta.title = val,
                    "number" if meta.number.is_none() => {
                        meta.number = val.parse::<f64>().ok();
                    }
                    "writer" | "author" if writer.is_empty() => writer = val,
                    "penciller" | "artist" if penciller.is_empty() => penciller = val,
                    "summary" | "description" => {
                        if !meta.summary.is_empty() {
                            meta.summary.push('\n');
                        }
                        meta.summary.push_str(&val);
                    }
                    "genre" | "tags" => {
                        for part in val.split(|c| c == ',' || c == '，' || c == ';' || c == '；') {
                            let clean = part.trim().to_string();
                            if !clean.is_empty() {
                                let lower = clean.to_ascii_lowercase();
                                if lower.contains("webtoon")
                                    || lower.contains("strip")
                                    || clean.contains("条漫")
                                    || clean.contains("长条")
                                {
                                    meta.webtoon = true;
                                }
                                if !raw_tags.contains(&clean) && raw_tags.len() < 8 {
                                    raw_tags.push(clean);
                                }
                            }
                        }
                    }
                    "manga" => {
                        let lower = val.to_ascii_lowercase();
                        if lower == "yes" || lower == "yesandrighttoleft" || lower == "rtl" {
                            meta.manga_rtl = true;
                        }
                    }
                    "format" => {
                        let lower = val.to_ascii_lowercase();
                        if lower.contains("webtoon")
                            || lower.contains("long strip")
                            || val.contains("条漫")
                        {
                            meta.webtoon = true;
                        }
                    }
                    _ => {}
                }
            }
            Ok(Event::CData(t)) => {
                if current_tag == "summary" || current_tag == "description" {
                    let s = String::from_utf8_lossy(t.as_ref()).trim().to_string();
                    if !s.is_empty() {
                        if !meta.summary.is_empty() {
                            meta.summary.push('\n');
                        }
                        meta.summary.push_str(&s);
                    }
                }
            }
            Ok(Event::End(_)) => {
                current_tag.clear();
            }
            Ok(Event::Eof) | Err(_) => break,
            _ => {}
        }
        buf.clear();
    }

    meta.author = if !writer.is_empty() {
        writer
    } else {
        penciller
    };
    meta.tags = raw_tags;
    meta
}

fn read_dir_comic_info(dir: &Path) -> Option<ComicInfoMeta> {
    let xml_path = find_series_comic_info_xml(dir)?;
    let bytes = fs::read(xml_path).ok()?;
    let text = decode_text_bytes(&bytes);
    Some(parse_comic_info_xml_str(&text))
}

fn read_cbz_volume_meta_cached(
    cbz_path: &Path,
    size_bytes: u64,
    mod_ms: i64,
) -> Result<(u32, Option<ComicInfoMeta>)> {
    let key = cbz_path.to_string_lossy().to_string();
    let cache = CBZ_VOL_META_CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    if let Ok(guard) = cache.lock() {
        if let Some(hit) = guard.get(&key) {
            if hit.size_bytes == size_bytes && hit.modified_ms == mod_ms {
                return Ok((hit.page_count, hit.info.clone()));
            }
        }
    }

    let file = File::open(cbz_path)?;
    let mut archive = ZipArchive::new(file)?;
    let mut count = 0u32;
    let mut comic_info_entry: Option<String> = None;
    for name in archive.file_names() {
        if name.ends_with('/') {
            continue;
        }
        if comic_info_entry.is_none() {
            let file_name = name.rsplit('/').next().unwrap_or(name);
            if file_name.eq_ignore_ascii_case("ComicInfo.xml") {
                comic_info_entry = Some(name.to_string());
                continue;
            }
        }
        if name.split('/').any(is_hidden_or_junk) {
            continue;
        }
        if is_image_ext(Path::new(name)) {
            count += 1;
        }
    }

    let info = if let Some(xml_name) = comic_info_entry {
        archive.by_name(&xml_name).ok().and_then(|mut entry| {
            let mut buf = Vec::new();
            entry.read_to_end(&mut buf).ok()?;
            let text = decode_text_bytes(&buf);
            Some(parse_comic_info_xml_str(&text))
        })
    } else {
        None
    };

    if let Ok(mut guard) = cache.lock() {
        if guard.len() >= 20_000 {
            guard.clear();
        }
        guard.insert(
            key,
            CachedCbzVolMeta {
                size_bytes,
                modified_ms: mod_ms,
                page_count: count,
                info: info.clone(),
            },
        );
    }

    Ok((count, info))
}

fn merge_series_meta(primary: Option<ComicInfoMeta>, fallback: Option<ComicInfoMeta>) -> ComicInfoMeta {
    match (primary, fallback) {
        (Some(mut a), Some(b)) => {
            if a.series.is_empty() {
                a.series = b.series;
            }
            if a.author.is_empty() {
                a.author = b.author;
            }
            if a.summary.is_empty() {
                a.summary = b.summary;
            }
            if a.tags.is_empty() {
                a.tags = b.tags;
            }
            a.manga_rtl = a.manga_rtl || b.manga_rtl;
            a.webtoon = a.webtoon || b.webtoon;
            a
        }
        (Some(a), None) => a,
        (None, Some(b)) => b,
        (None, None) => ComicInfoMeta::default(),
    }
}

fn cmp_volumes(a: &ComicVolume, b: &ComicVolume) -> Ordering {
    match (a.number_sort, b.number_sort) {
        (Some(na), Some(nb)) => na
            .partial_cmp(&nb)
            .unwrap_or(Ordering::Equal)
            .then_with(|| natural_cmp(&a.title, &b.title)),
        (Some(_), None) => Ordering::Less,
        (None, Some(_)) => Ordering::Greater,
        (None, None) => natural_cmp(&a.title, &b.title),
    }
}

pub fn scan_standalone_cbz_series(library_root: &Path, path: &Path) -> Option<ComicSeries> {
    let (vol, info) = make_cbz_volume(library_root, path).ok()?;
    let meta = info.unwrap_or_default();
    let title = if !meta.series.is_empty() {
        meta.series.clone()
    } else {
        vol.title.clone()
    };
    let rel_path = vol.rel_path.clone();
    let cover_path = vol.abs_path.clone();
    let total_pages_hint = vol.page_count;
    let mod_ms = vol.modified_ms;
    Some(ComicSeries {
        id: make_stable_id("cms", &rel_path),
        title,
        author: meta.author,
        description: meta.summary,
        tags: meta.tags,
        manga_rtl_hint: meta.manga_rtl,
        webtoon_hint: meta.webtoon,
        folder: String::new(),
        rel_path,
        cover_volume_path: cover_path,
        cover_volume_kind: "cbz".to_string(),
        volumes: vec![vol],
        total_pages_hint,
        modified_ms: mod_ms,
    })
}

pub fn scan_comics_dir(library_root: &Path, comics_root: &Path) -> Vec<ComicSeries> {
    let mut series_list = Vec::new();
    if !comics_root.is_dir() {
        return series_list;
    }

    let Ok(entries) = fs::read_dir(comics_root) else {
        return series_list;
    };

    let mut top_entries: Vec<_> = entries.flatten().collect();
    top_entries.sort_by(|a, b| {
        natural_cmp(
            &a.file_name().to_string_lossy(),
            &b.file_name().to_string_lossy(),
        )
    });

    for entry in top_entries {
        let name = entry.file_name().to_string_lossy().to_string();
        let path = entry.path();
        if is_hidden_or_junk(&name) || is_library_transfer_dir(library_root, &path) {
            continue;
        }
        if path.is_file() && is_comic_archive_ext(&path) {
            if let Some(series) = scan_standalone_cbz_series(library_root, &path) {
                series_list.push(series);
            }
        } else if path.is_dir() {
            collect_series_from_dir(library_root, comics_root, &path, &mut series_list);
        }
    }

    series_list.sort_by(|a, b| natural_cmp(&a.title, &b.title));
    series_list
}

fn collect_series_from_dir(
    library_root: &Path,
    comics_root: &Path,
    dir: &Path,
    out: &mut Vec<ComicSeries>,
) {
    let (series_opt, nested_category_dirs) = scan_single_dir_volumes(library_root, comics_root, dir);
    if let Some(series) = series_opt {
        out.push(series);
    }
    for cat in nested_category_dirs {
        collect_series_from_dir(library_root, comics_root, &cat, out);
    }
}

pub fn scan_single_dir_volumes(
    library_root: &Path,
    comics_root: &Path,
    dir: &Path,
) -> (Option<ComicSeries>, Vec<PathBuf>) {
    let Ok(entries) = fs::read_dir(dir) else {
        return (None, Vec::new());
    };
    let mut direct_non_cover_images = 0u32;
    let mut direct_cbzs = Vec::new();
    let mut subdirs = Vec::new();

    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().to_string();
        if is_hidden_or_junk(&name) {
            continue;
        }
        let p = entry.path();
        if p.is_file() {
            if is_image_ext(&p) {
                if !is_series_cover_filename(&name) {
                    direct_non_cover_images += 1;
                }
            } else if is_comic_archive_ext(&p) {
                direct_cbzs.push(p);
            }
        } else if p.is_dir() {
            subdirs.push(p);
        }
    }

    direct_cbzs.sort_by(|a, b| natural_cmp(&a.to_string_lossy(), &b.to_string_lossy()));
    subdirs.sort_by(|a, b| natural_cmp(&a.to_string_lossy(), &b.to_string_lossy()));

    let dir_meta = read_dir_comic_info(dir);
    let explicit_cover = find_series_cover_image(dir);

    // Case 1: Folder directly contains non-cover page images and no child cbz/subdirs -> single-volume image-folder comic
    // (A folder containing ONLY cover.* + ComicInfo.xml has 0 readable chapters and must NOT fabricate a 1-page comic!)
    if direct_non_cover_images > 0 && direct_cbzs.is_empty() && subdirs.is_empty() {
        if let Ok((vol, ch_meta)) = make_dir_volume(library_root, dir) {
            let meta = merge_series_meta(dir_meta, ch_meta);
            let rel_path = vol.rel_path.clone();
            let title = if !meta.series.is_empty() {
                meta.series
            } else {
                vol.title.clone()
            };
            let (cover_path, cover_kind) = match explicit_cover {
                Some(ref cp) => (cp.to_string_lossy().to_string(), "file".to_string()),
                None => (vol.abs_path.clone(), "dir".to_string()),
            };
            let pages = vol.page_count;
            let mut mod_ms = vol.modified_ms;
            if let Some(ref cp) = explicit_cover {
                if let Ok(m) = fs::metadata(cp) {
                    mod_ms = mod_ms.max(modified_ms(&m));
                }
            }
            if let Some(xml_p) = find_series_comic_info_xml(dir) {
                if let Ok(m) = fs::metadata(&xml_p) {
                    mod_ms = mod_ms.max(modified_ms(&m));
                }
            }
            let folder = dir
                .parent()
                .map(|p| normalize_rel_path(comics_root, p))
                .unwrap_or_default();
            return (
                Some(ComicSeries {
                    id: make_stable_id("cms", &rel_path),
                    title,
                    author: meta.author,
                    description: meta.summary,
                    tags: meta.tags,
                    manga_rtl_hint: meta.manga_rtl,
                    webtoon_hint: meta.webtoon,
                    folder,
                    rel_path,
                    cover_volume_path: cover_path,
                    cover_volume_kind: cover_kind,
                    volumes: vec![vol],
                    total_pages_hint: pages,
                    modified_ms: mod_ms,
                }),
                Vec::new(),
            );
        }
        return (None, Vec::new());
    }

    // Case 2: Folder contains CBZs or chapter image-folders -> multi-volume ComicSeries
    let mut volumes = Vec::new();
    let mut first_vol_meta: Option<ComicInfoMeta> = None;

    // Only treat direct images as an extra volume if there are real content images (NOT just cover.jpg!)
    if direct_non_cover_images > 0 {
        if let Ok((vol, m)) = make_dir_volume(library_root, dir) {
            if first_vol_meta.is_none() {
                first_vol_meta = m;
            }
            volumes.push(vol);
        }
    }
    for cbz in &direct_cbzs {
        if let Ok((vol, m)) = make_cbz_volume(library_root, cbz) {
            if first_vol_meta.is_none() {
                first_vol_meta = m;
            }
            volumes.push(vol);
        }
    }

    let mut nested_category_dirs = Vec::new();
    for sd in subdirs {
        if dir_has_direct_images(&sd) {
            if let Ok((vol, m)) = make_dir_volume(library_root, &sd) {
                if first_vol_meta.is_none() {
                    first_vol_meta = m;
                }
                volumes.push(vol);
            }
        } else {
            nested_category_dirs.push(sd);
        }
    }

    let series_opt = if !volumes.is_empty() {
        volumes.sort_by(cmp_volumes);
        let meta = merge_series_meta(dir_meta, first_vol_meta);
        let rel_path = normalize_rel_path(library_root, dir);
        let fallback_title = dir
            .file_name()
            .map(|s| s.to_string_lossy().to_string())
            .unwrap_or_else(|| "未命名漫画".to_string());
        let title = if !meta.series.is_empty() {
            meta.series
        } else {
            fallback_title
        };
        let folder = dir
            .parent()
            .map(|p| normalize_rel_path(comics_root, p))
            .unwrap_or_default();
        let (cover_volume_path, cover_volume_kind) = match explicit_cover {
            Some(ref cp) => (cp.to_string_lossy().to_string(), "file".to_string()),
            None => (volumes[0].abs_path.clone(), volumes[0].kind.clone()),
        };
        let total_pages_hint = volumes.iter().map(|v| v.page_count).sum();
        let mut mod_ms = volumes.iter().map(|v| v.modified_ms).max().unwrap_or(0);
        if let Some(ref cp) = explicit_cover {
            if let Ok(m) = fs::metadata(cp) {
                mod_ms = mod_ms.max(modified_ms(&m));
            }
        }
        if let Some(xml_p) = find_series_comic_info_xml(dir) {
            if let Ok(m) = fs::metadata(&xml_p) {
                mod_ms = mod_ms.max(modified_ms(&m));
            }
        }
        Some(ComicSeries {
            id: make_stable_id("cms", &rel_path),
            title,
            author: meta.author,
            description: meta.summary,
            tags: meta.tags,
            manga_rtl_hint: meta.manga_rtl,
            webtoon_hint: meta.webtoon,
            folder,
            rel_path,
            cover_volume_path,
            cover_volume_kind,
            volumes,
            total_pages_hint,
            modified_ms: mod_ms,
        })
    } else {
        None
    };

    (series_opt, nested_category_dirs)
}

pub fn dir_has_direct_images(dir: &Path) -> bool {
    let Ok(entries) = fs::read_dir(dir) else {
        return false;
    };
    let mut non_cover_imgs = 0usize;
    let mut any_cbz_or_subdir = false;
    for e in entries.flatten() {
        let name = e.file_name().to_string_lossy().to_string();
        if is_hidden_or_junk(&name) {
            continue;
        }
        let p = e.path();
        if p.is_file() {
            if is_comic_archive_ext(&p) {
                any_cbz_or_subdir = true;
            } else if is_image_ext(&p) && !is_series_cover_filename(&name) {
                non_cover_imgs += 1;
            }
        } else if p.is_dir() {
            any_cbz_or_subdir = true;
        }
    }
    // If a subdir only contains cover.jpg + nested CBZs/chapter subdirs, it's a series folder, not a chapter!
    non_cover_imgs > 0 && !any_cbz_or_subdir
}

fn make_cbz_volume(library_root: &Path, path: &Path) -> Result<(ComicVolume, Option<ComicInfoMeta>)> {
    let meta = fs::metadata(path)?;
    let size_bytes = meta.len();
    let mod_ms = modified_ms(&meta);
    let (page_count, info) = read_cbz_volume_meta_cached(path, size_bytes, mod_ms)?;
    let rel_path = normalize_rel_path(library_root, path);
    let fallback_title = path
        .file_stem()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_else(|| "单行本".to_string());
    let title = info
        .as_ref()
        .map(|m| m.title.trim())
        .filter(|s| !s.is_empty())
        .map(|s| s.to_string())
        .unwrap_or(fallback_title);
    let number_sort = info.as_ref().and_then(|m| m.number);
    Ok((
        ComicVolume {
            id: make_stable_id("cmv", &rel_path),
            title,
            rel_path,
            abs_path: path.to_string_lossy().to_string(),
            kind: "cbz".to_string(),
            page_count,
            size_bytes,
            modified_ms: mod_ms,
            number_sort,
        },
        info,
    ))
}

fn make_dir_volume(library_root: &Path, dir: &Path) -> Result<(ComicVolume, Option<ComicInfoMeta>)> {
    let meta = fs::metadata(dir)?;
    let images = list_dir_image_paths(dir)?;
    let info = read_dir_comic_info(dir);
    let size_bytes: u64 = images
        .iter()
        .filter_map(|p| fs::metadata(p).ok().map(|m| m.len()))
        .sum();
    let rel_path = normalize_rel_path(library_root, dir);
    let fallback_title = dir
        .file_name()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_else(|| "话数".to_string());
    let title = info
        .as_ref()
        .map(|m| m.title.trim())
        .filter(|s| !s.is_empty())
        .map(|s| s.to_string())
        .unwrap_or(fallback_title);
    let number_sort = info.as_ref().and_then(|m| m.number);
    Ok((
        ComicVolume {
            id: make_stable_id("cmv", &rel_path),
            title,
            rel_path,
            abs_path: dir.to_string_lossy().to_string(),
            kind: "dir".to_string(),
            page_count: images.len() as u32,
            size_bytes,
            modified_ms: modified_ms(&meta),
            number_sort,
        },
        info,
    ))
}

fn probe_reader_dimensions<R: Read>(reader: &mut R) -> (u32, u32) {
    let mut buf = Vec::with_capacity(8192);
    let _ = reader.take(8192).read_to_end(&mut buf);
    if let Some(dims) = crate::core::avif::probe_image_dimensions(&buf) {
        return dims;
    }
    // JPEGs with large EXIF/ICC profiles may place SOF after the first 8 KB.
    if buf.len() >= 8192 && buf[0] == 0xFF && buf[1] == 0xD8 {
        let _ = reader.take(57344).read_to_end(&mut buf);
        if let Some(dims) = crate::core::avif::probe_image_dimensions(&buf) {
            return dims;
        }
    }
    (0, 0)
}

fn list_cbz_pages_cached(path: &Path) -> Result<Arc<Vec<CachedCbzPageEntry>>> {
    let key = path.to_string_lossy().to_string();
    let is_vault = vault::is_vault_uri(&key);

    let (size_bytes, mod_ms) = if is_vault {
        (0u64, 0i64)
    } else {
        let meta = fs::metadata(path)?;
        (meta.len(), modified_ms(&meta))
    };

    let cache = CBZ_INDEX_CACHE.get_or_init(|| Mutex::new(Vec::new()));
    if let Ok(guard) = cache.lock() {
        if let Some(hit) = guard.iter().find(|c| {
            c.path == key && (is_vault || (c.size_bytes == size_bytes && c.modified_ms == mod_ms))
        }) {
            return Ok(hit.pages.clone());
        }
    }

    let mut entries = Vec::new();
    if is_vault {
        let raw = load_vault_cbz_bytes_cached(&key)?;
        let mut archive = ZipArchive::new(Cursor::new(raw.as_slice()))?;
        for i in 0..archive.len() {
            let mut entry = archive.by_index(i)?;
            if entry.is_dir() {
                continue;
            }
            let name = entry.name().to_string();
            if name.split('/').any(is_hidden_or_junk) {
                continue;
            }
            if is_image_ext(Path::new(&name)) {
                let (width, height) = probe_reader_dimensions(&mut entry);
                entries.push(CachedCbzPageEntry {
                    name,
                    width,
                    height,
                });
            }
        }
    } else {
        let file = File::open(path)?;
        let mut archive = ZipArchive::new(file)?;
        for i in 0..archive.len() {
            let mut entry = archive.by_index(i)?;
            if entry.is_dir() {
                continue;
            }
            let name = entry.name().to_string();
            if name.split('/').any(is_hidden_or_junk) {
                continue;
            }
            if is_image_ext(Path::new(&name)) {
                let (width, height) = probe_reader_dimensions(&mut entry);
                entries.push(CachedCbzPageEntry {
                    name,
                    width,
                    height,
                });
            }
        }
    }
    entries.sort_by(|a, b| natural_cmp(&a.name, &b.name));
    let arc = Arc::new(entries);

    if let Ok(mut guard) = cache.lock() {
        guard.retain(|c| c.path != key);
        guard.push(CachedCbzIndex {
            path: key,
            size_bytes,
            modified_ms: mod_ms,
            pages: arc.clone(),
        });
        while guard.len() > 24 {
            guard.remove(0);
        }
    }
    Ok(arc)
}

fn list_dir_image_paths(dir: &Path) -> Result<Vec<PathBuf>> {
    let mut paths = Vec::new();
    for entry in fs::read_dir(dir)?.flatten() {
        let name = entry.file_name().to_string_lossy().to_string();
        if is_hidden_or_junk(&name) {
            continue;
        }
        let p = entry.path();
        if p.is_file() && is_image_ext(&p) {
            paths.push(p);
        }
    }
    paths.sort_by(|a, b| {
        natural_cmp(
            &a.file_name().unwrap_or_default().to_string_lossy(),
            &b.file_name().unwrap_or_default().to_string_lossy(),
        )
    });
    Ok(paths)
}

pub fn list_pages(abs_path: &str, kind: &str) -> Result<Vec<ComicPageInfo>> {
    let path = Path::new(abs_path);
    if kind == "cbz" {
        let pages = list_cbz_pages_cached(path)?;
        return Ok(pages
            .iter()
            .enumerate()
            .map(|(i, p)| ComicPageInfo {
                index: i as u32,
                name: p.name.clone(),
                width: p.width,
                height: p.height,
            })
            .collect());
    }
    let paths = list_dir_image_paths(path)?;
    Ok(paths
        .into_iter()
        .enumerate()
        .map(|(i, p)| {
            let (width, height) = File::open(&p)
                .map(|mut f| probe_reader_dimensions(&mut f))
                .unwrap_or((0, 0));
            ComicPageInfo {
                index: i as u32,
                name: p.file_name().unwrap_or_default().to_string_lossy().to_string(),
                width,
                height,
            }
        })
        .collect())
}

pub fn read_page_raw_bytes(abs_path: &str, kind: &str, page_index: u32) -> Result<Vec<u8>> {
    let path = Path::new(abs_path);
    if kind == "cbz" {
        let pages = list_cbz_pages_cached(path)?;
        let target = &pages
            .get(page_index as usize)
            .ok_or_else(|| anyhow!("Page {} out of range", page_index))?
            .name;
        if vault::is_vault_uri(abs_path) {
            let cbz_bytes = load_vault_cbz_bytes_cached(abs_path)?;
            let mut archive = ZipArchive::new(Cursor::new(cbz_bytes.as_slice()))?;
            let mut entry = archive.by_name(target)?;
            let mut buf = Vec::with_capacity(entry.size() as usize);
            entry.read_to_end(&mut buf)?;
            Ok(buf)
        } else {
            let file = File::open(path)?;
            let mut archive = ZipArchive::new(file)?;
            let mut entry = archive.by_name(target)?;
            let mut buf = Vec::with_capacity(entry.size() as usize);
            entry.read_to_end(&mut buf)?;
            Ok(buf)
        }
    } else {
        let paths = list_dir_image_paths(path)?;
        let target = paths
            .get(page_index as usize)
            .ok_or_else(|| anyhow!("Page {} out of range", page_index))?;
        Ok(fs::read(target)?)
    }
}

pub fn read_page_bytes(abs_path: &str, kind: &str, page_index: u32) -> Result<Vec<u8>> {
    let raw = read_page_raw_bytes(abs_path, kind, page_index)?;
    crate::core::avif::decode_avif_to_bmp_if_needed(raw)
}

pub fn read_cover_bytes(abs_path: &str, kind: &str) -> Result<Option<Vec<u8>>> {
    if kind == "file" {
        if vault::is_vault_uri(abs_path) {
            let raw = vault::read_vault_blob_bytes(abs_path)?;
            return Ok(Some(crate::core::avif::decode_avif_to_bmp_if_needed(raw)?));
        }
        let p = Path::new(abs_path);
        if p.is_file() {
            let raw = fs::read(p)?;
            return Ok(Some(crate::core::avif::decode_avif_to_bmp_if_needed(raw)?));
        }
        return Ok(None);
    }
    match read_page_bytes(abs_path, kind, 0) {
        Ok(bytes) => Ok(Some(bytes)),
        Err(_) => Ok(None),
    }
}

fn build_comic_info_xml(
    series_title: &str,
    author: &str,
    summary: &str,
    tags: &[String],
    manga_rtl: bool,
    webtoon: bool,
) -> String {
    let mut xml = String::from("<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<ComicInfo>\n");
    if !series_title.trim().is_empty() {
        xml.push_str(&format!("  <Series>{}</Series>\n", xml_escape(series_title.trim())));
    }
    if !author.trim().is_empty() {
        xml.push_str(&format!("  <Writer>{}</Writer>\n", xml_escape(author.trim())));
    }
    if !summary.trim().is_empty() {
        xml.push_str(&format!("  <Summary>{}</Summary>\n", xml_escape(summary.trim())));
    }
    let clean_tags: Vec<String> = tags
        .iter()
        .map(|t| t.trim().to_string())
        .filter(|t| !t.is_empty())
        .collect();
    if !clean_tags.is_empty() {
        let joined = xml_escape(&clean_tags.join(", "));
        xml.push_str(&format!("  <Genre>{}</Genre>\n", joined));
        xml.push_str(&format!("  <Tags>{}</Tags>\n", joined));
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

pub fn remove_existing_series_covers(dir: &Path, keep_filename: Option<&str>) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().to_string();
        if !is_series_cover_filename(&name) {
            continue;
        }
        if let Some(keep) = keep_filename {
            if name.eq_ignore_ascii_case(keep) {
                continue;
            }
        }
        let p = entry.path();
        if p.is_file() {
            let _ = fs::remove_file(p);
        }
    }
}

/// Directly writes edited comic metadata (`ComicInfo.xml`) and optional cover image (`cover.<ext>`)
/// into the standard AiO series folder (or standalone `.cbz` archive) so files remain 100% portable.
#[allow(clippy::too_many_arguments)]
pub fn update_comic_series_metadata(
    library_root: &Path,
    series_rel_path: &str,
    title: String,
    author: String,
    summary: String,
    tags: Vec<String>,
    manga_rtl: bool,
    webtoon: bool,
    cover_bytes: Option<Vec<u8>>,
    cover_ext: Option<String>,
    clear_cover: bool,
) -> Result<bool> {
    let clean_rel = series_rel_path.trim().trim_start_matches(['/', '\\']);
    if clean_rel.is_empty() {
        return Err(anyhow!("无效的漫画路径"));
    }
    let target = library_root.join(clean_rel);
    if !target.exists() || !is_inside_root(library_root, &target) {
        return Err(anyhow!("安全拦截：目标漫画不在当前媒体库内"));
    }

    let xml_str = build_comic_info_xml(&title, &author, &summary, &tags, manga_rtl, webtoon);

    if target.is_dir() {
        // Remove lowercase variant if present on case-sensitive file systems
        if let Some(existing_xml) = find_series_comic_info_xml(&target) {
            if existing_xml
                .file_name()
                .map(|n| n.to_string_lossy() != "ComicInfo.xml")
                .unwrap_or(false)
            {
                let _ = fs::remove_file(&existing_xml);
            }
        }
        atomic_write_bytes(&target.join("ComicInfo.xml"), xml_str.as_bytes())?;

        if clear_cover {
            remove_existing_series_covers(&target, None);
        } else if let Some(bytes) = cover_bytes {
            if !bytes.is_empty() {
                let (ext, _) = detect_image_format(&bytes, cover_ext.as_deref());
                let cover_name = format!("cover.{}", ext);
                remove_existing_series_covers(&target, Some(&cover_name));
                atomic_write_bytes(&target.join(&cover_name), &bytes)?;
            }
        }
        return Ok(true);
    }

    if target.is_file() && is_comic_archive_ext(&target) {
        let fname = target
            .file_name()
            .map(|s| s.to_string_lossy().to_string())
            .unwrap_or_else(|| "comic.cbz".to_string());
        let tmp_path = target.with_file_name(format!(".{}.aio_edit_{}", fname, now_ms()));
        let replacing_cover = cover_bytes.as_ref().map(|b| !b.is_empty()).unwrap_or(false);
        {
            let src_file = File::open(&target)?;
            let mut archive = ZipArchive::new(src_file)?;
            let dst_file = File::create(&tmp_path)?;
            let mut writer = ZipWriter::new(dst_file);

            let deflated = SimpleFileOptions::default().compression_method(CompressionMethod::Deflated);
            writer.start_file("ComicInfo.xml", deflated)?;
            writer.write_all(xml_str.as_bytes())?;

            if let Some(ref bytes) = cover_bytes {
                if !bytes.is_empty() {
                    let (ext, _) = detect_image_format(bytes, cover_ext.as_deref());
                    let stored = SimpleFileOptions::default().compression_method(CompressionMethod::Stored);
                    writer.start_file(format!("000_aio_cover.{}", ext), stored)?;
                    writer.write_all(bytes)?;
                }
            }

            for i in 0..archive.len() {
                let entry = archive.by_index(i)?;
                let name = entry.name().to_string();
                let leaf = name.rsplit('/').next().unwrap_or(&name);
                if leaf.eq_ignore_ascii_case("ComicInfo.xml") {
                    continue;
                }
                if (replacing_cover || clear_cover)
                    && leaf.to_ascii_lowercase().starts_with("000_aio_cover.")
                {
                    continue;
                }
                writer.raw_copy_file(entry)?;
            }
            writer.finish()?;
        }
        atomic_replace_file(&tmp_path, &target)?;
        let key = target.to_string_lossy().to_string();
        if let Some(cache) = CBZ_INDEX_CACHE.get() {
            if let Ok(mut guard) = cache.lock() {
                guard.retain(|e| e.path != key);
            }
        }
        if let Some(cache) = CBZ_VOL_META_CACHE.get() {
            if let Ok(mut guard) = cache.lock() {
                guard.remove(&key);
            }
        }
        return Ok(true);
    }

    Err(anyhow!("不支持的漫画文件类型"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use zip::write::SimpleFileOptions;
    use zip::CompressionMethod;

    #[test]
    fn parses_comic_info_xml_series_cover_and_numeric_chapter_sort() {
        let root = std::env::temp_dir().join(format!("aio_comic_test_{}", crate::core::util::now_ms()));
        let comics_root = root.join("Comics");
        let series_dir = comics_root.join("星海漫游记");
        fs::create_dir_all(&series_dir).unwrap();

        fs::write(
            series_dir.join("ComicInfo.xml"),
            r#"<?xml version="1.0" encoding="utf-8"?>
<ComicInfo>
  <Series>星海漫游记</Series>
  <Writer>青空绘</Writer>
  <Summary>少年乘着旧轨道列车穿越星环的奇幻旅程。</Summary>
  <Genre>科幻, 冒险</Genre>
  <Manga>YesAndRightToLeft</Manga>
</ComicInfo>"#,
        )
        .unwrap();
        let tiny_png: &[u8] = &[
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48,
            0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x00, 0x00,
            0x00, 0x90, 0x77, 0x53, 0xDE,
        ];
        fs::write(series_dir.join("cover.png"), tiny_png).unwrap();

        // Create two CBZs with intentionally reversed filenames, sorted via <Number> in ComicInfo.xml
        for (fname, title, num) in [("z_ch1.cbz", "第1话 启程", "1"), ("a_ch2.cbz", "第2话 星港", "2")] {
            let f = File::create(series_dir.join(fname)).unwrap();
            let mut z = zip::ZipWriter::new(f);
            let stored = SimpleFileOptions::default().compression_method(CompressionMethod::Stored);
            z.start_file("ComicInfo.xml", stored).unwrap();
            z.write_all(
                format!("<ComicInfo><Title>{}</Title><Number>{}</Number></ComicInfo>", title, num)
                    .as_bytes(),
            )
            .unwrap();
            z.start_file("001.png", stored).unwrap();
            z.write_all(tiny_png).unwrap();
            z.finish().unwrap();
        }

        let scanned = scan_comics_dir(&root, &comics_root);
        assert_eq!(scanned.len(), 1);
        let s = &scanned[0];
        assert_eq!(s.title, "星海漫游记");
        assert_eq!(s.author, "青空绘");
        assert!(s.description.contains("轨道列车"));
        assert_eq!(s.tags, vec!["科幻", "冒险"]);
        assert!(s.manga_rtl_hint);
        assert_eq!(s.cover_volume_kind, "file");
        assert_eq!(s.volumes.len(), 2);
        assert_eq!(s.volumes[0].title, "第1话 启程");
        assert_eq!(s.volumes[1].title, "第2话 星港");
        assert!(read_cover_bytes(&s.cover_volume_path, &s.cover_volume_kind).unwrap().is_some());

        // Regression test: a folder containing ONLY cover.png + ComicInfo.xml (0 chapters)
        // must NOT fabricate a bogus 1-page comic out of cover.png.
        let orphan_dir = comics_root.join("仅有封面");
        fs::create_dir_all(&orphan_dir).unwrap();
        fs::write(orphan_dir.join("cover.png"), tiny_png).unwrap();
        fs::write(
            orphan_dir.join("ComicInfo.xml"),
            "<ComicInfo><Series>仅有封面</Series></ComicInfo>",
        )
        .unwrap();
        let after = scan_comics_dir(&root, &comics_root);
        assert_eq!(after.len(), 1);

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn reads_avif_cover_and_avif_cbz_pages_as_lossless_bmp() {
        let root = std::env::temp_dir().join(format!(
            "aio_comic_avif_test_{}",
            crate::core::util::now_ms()
        ));
        let comics_root = root.join("Comics");
        let series_dir = comics_root.join("蓝溪测试");
        fs::create_dir_all(&series_dir).unwrap();

        let avif_bytes = crate::core::avif::tests::SAMPLE_QUADRANT_AVIF;
        fs::write(series_dir.join("cover.avif"), avif_bytes).unwrap();
        let cbz_path = series_dir.join("001 - 第001话.cbz");
        {
            let f = File::create(&cbz_path).unwrap();
            let mut z = zip::ZipWriter::new(f);
            let stored = SimpleFileOptions::default().compression_method(CompressionMethod::Stored);
            z.start_file("001.avif", stored).unwrap();
            z.write_all(avif_bytes).unwrap();
            z.finish().unwrap();
        }

        let scanned = scan_comics_dir(&root, &comics_root);
        assert_eq!(scanned.len(), 1);
        let s = &scanned[0];
        assert_eq!(s.cover_volume_kind, "file");
        assert!(s.cover_volume_path.ends_with("cover.avif"));

        let cover_bmp = read_cover_bytes(&s.cover_volume_path, &s.cover_volume_kind)
            .unwrap()
            .expect("cover.avif should decode");
        assert_eq!(&cover_bmp[0..2], b"BM");

        let pages = list_pages(&s.volumes[0].abs_path, &s.volumes[0].kind).unwrap();
        assert_eq!(pages.len(), 1);
        assert_eq!((pages[0].width, pages[0].height), (16, 16));

        let page_bmp = read_page_bytes(&s.volumes[0].abs_path, &s.volumes[0].kind, 0).unwrap();
        assert_eq!(&page_bmp[0..2], b"BM");
        let w = i32::from_le_bytes(page_bmp[18..22].try_into().unwrap());
        let h = i32::from_le_bytes(page_bmp[22..26].try_into().unwrap());
        assert_eq!((w, h), (16, 16));

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn cbz_volume_meta_cache_hits_and_invalidates_on_file_update() {
        let root = std::env::temp_dir().join(format!(
            "aio_comic_cache_test_{}",
            crate::core::util::now_ms()
        ));
        let comics_root = root.join("Comics");
        let series_dir = comics_root.join("缓存测试");
        fs::create_dir_all(&series_dir).unwrap();

        let tiny_png: &[u8] = &[
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48,
            0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x00, 0x00,
            0x00, 0x90, 0x77, 0x53, 0xDE,
        ];
        let cbz_path = series_dir.join("001.cbz");
        {
            let f = File::create(&cbz_path).unwrap();
            let mut z = zip::ZipWriter::new(f);
            let stored = SimpleFileOptions::default().compression_method(CompressionMethod::Stored);
            z.start_file("001.png", stored).unwrap();
            z.write_all(tiny_png).unwrap();
            z.start_file("002.png", stored).unwrap();
            z.write_all(tiny_png).unwrap();
            z.start_file("ComicInfo.xml", stored).unwrap();
            z.write_all(
                "<ComicInfo><Title>第1话 初版</Title><Number>1</Number></ComicInfo>".as_bytes(),
            )
                .unwrap();
            z.finish().unwrap();
        }

        let scan1 = scan_comics_dir(&root, &comics_root);
        assert_eq!(scan1.len(), 1);
        assert_eq!(scan1[0].volumes[0].page_count, 2);
        assert_eq!(scan1[0].volumes[0].title, "第1话 初版");
        assert_eq!(scan1[0].volumes[0].number_sort, Some(1.0));

        // Second scan hits CBZ_VOL_META_CACHE with identical results
        let scan2 = scan_comics_dir(&root, &comics_root);
        assert_eq!(scan2[0].volumes[0].page_count, 2);
        assert_eq!(scan2[0].volumes[0].title, "第1话 初版");

        // Replace CBZ with 3 pages and revised title -> cache auto-invalidates via size/mtime
        {
            let f = File::create(&cbz_path).unwrap();
            let mut z = zip::ZipWriter::new(f);
            let stored = SimpleFileOptions::default().compression_method(CompressionMethod::Stored);
            for img in ["001.png", "002.png", "003.png"] {
                z.start_file(img, stored).unwrap();
                z.write_all(tiny_png).unwrap();
            }
            z.start_file("ComicInfo.xml", stored).unwrap();
            z.write_all(
                "<ComicInfo><Title>第1话 修订版</Title><Number>1.5</Number></ComicInfo>"
                    .as_bytes(),
            )
            .unwrap();
            z.finish().unwrap();
        }

        let scan3 = scan_comics_dir(&root, &comics_root);
        assert_eq!(scan3[0].volumes[0].page_count, 3);
        assert_eq!(scan3[0].volumes[0].title, "第1话 修订版");
        assert_eq!(scan3[0].volumes[0].number_sort, Some(1.5));

        let _ = fs::remove_dir_all(&root);
    }
}

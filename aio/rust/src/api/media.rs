use crate::api::models::{
    AudioSpectrumData, ComicBuildRequest, ComicBuildResult, ComicOrganizePreview, ComicPageInfo,
    DropImportSummary, DropInspectResult, EpubBuildRequest, EpubBuildResult,
    EpubChaptersBuildRequest, EpubOrganizePreview, ExistingEpubInspectResult, LibraryScanResult,
    LrcLine, NovelChapterContent, NovelSearchMatch, NovelTocResult, PastedNovelParseResult,
    TrashItemInfo,
};
use crate::core::{comic, demo, importer, music, novel, organizer, spectrum, util, vault};
use anyhow::{anyhow, Result};
use std::fs::{self, File};
use std::io::Read;
use std::path::Path;

#[flutter_rust_bridge::frb(init)]
pub fn init_app() {
    flutter_rust_bridge::setup_default_user_utils();
    crate::core::vault::cleanup_stale_temp_pdfs();
}

/// Ensures standard Music/, Novels/, Comics/ folders and `.sync-root` sentinel exist.
pub fn init_library_root(root_path: String) -> Result<bool> {
    let root = Path::new(&root_path);
    fs::create_dir_all(root.join("Music"))?;
    fs::create_dir_all(root.join("Novels"))?;
    fs::create_dir_all(root.join("Comics"))?;
    let sentinel = root.join(".sync-root");
    if !sentinel.exists() {
        fs::write(&sentinel, "AiO Library Root\n")?;
    }
    Ok(true)
}

/// Scans the local directory tree for Music, Novels, and Comics without copying files.
pub fn scan_library(root_path: String) -> Result<LibraryScanResult> {
    let root = Path::new(&root_path);
    if !root.is_dir() {
        return Err(anyhow!("目录不存在: {}", root_path));
    }

    let has_sentinel = root.join(".sync-root").is_file();

    let music_dir = if root.join("Music").is_dir() {
        Some(root.join("Music"))
    } else if root.join("音乐").is_dir() {
        Some(root.join("音乐"))
    } else {
        None
    };
    let novels_dir = if root.join("Novels").is_dir() {
        Some(root.join("Novels"))
    } else if root.join("小说").is_dir() {
        Some(root.join("小说"))
    } else {
        None
    };
    let comics_dir = if root.join("Comics").is_dir() {
        Some(root.join("Comics"))
    } else if root.join("漫画").is_dir() {
        Some(root.join("漫画"))
    } else {
        None
    };

    let tracks = match music_dir {
        Some(ref d) => music::scan_music_dir(root, d),
        None => music::scan_music_dir(root, root),
    };

    let novels = match novels_dir {
        Some(ref d) => novel::scan_novels_dir(root, d),
        None => novel::scan_novels_dir(root, root),
    };

    let comics = match comics_dir {
        Some(ref d) => comic::scan_comics_dir(root, d),
        None => comic::scan_comics_dir(root, root),
    };

    Ok(LibraryScanResult {
        root_path,
        has_sentinel,
        tracks,
        novels,
        comics,
        scanned_at_ms: util::now_ms(),
    })
}

pub fn get_track_cover(
    abs_path: String,
    folder_cover_path: Option<String>,
) -> Result<Option<Vec<u8>>> {
    music::get_track_cover_bytes(&abs_path, folder_cover_path)
}

pub fn load_track_lyrics(abs_path: String, lrc_path: Option<String>) -> Result<Vec<LrcLine>> {
    music::load_lyrics(&abs_path, lrc_path)
}

pub fn read_track_raw_lyrics(abs_path: String, lrc_path: Option<String>) -> Result<String> {
    music::read_raw_lyrics_text(&abs_path, lrc_path)
}

#[allow(clippy::too_many_arguments)]
pub fn update_music_metadata(
    root_path: String,
    abs_path: String,
    title: String,
    artist: String,
    album: String,
    track_number: Option<u32>,
    cover_bytes: Option<Vec<u8>>,
    clear_cover: bool,
    lyrics_text: Option<String>,
) -> Result<bool> {
    music::update_music_metadata(
        Path::new(&root_path),
        &abs_path,
        title,
        artist,
        album,
        track_number,
        cover_bytes,
        clear_cover,
        lyrics_text,
    )
}

#[allow(clippy::too_many_arguments)]
pub fn update_epub_metadata(
    root_path: String,
    abs_path: String,
    title: String,
    author: String,
    description: String,
    tags: Vec<String>,
    cover_bytes: Option<Vec<u8>>,
    cover_ext: Option<String>,
) -> Result<bool> {
    novel::update_epub_metadata(
        Path::new(&root_path),
        &abs_path,
        title,
        author,
        description,
        tags,
        cover_bytes,
        cover_ext,
    )
}

#[allow(clippy::too_many_arguments)]
pub fn update_comic_series_metadata(
    root_path: String,
    series_rel_path: String,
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
    comic::update_comic_series_metadata(
        Path::new(&root_path),
        &series_rel_path,
        title,
        author,
        summary,
        tags,
        manga_rtl,
        webtoon,
        cover_bytes,
        cover_ext,
        clear_cover,
    )
}

pub fn extract_track_spectrum(
    abs_path: String,
    modified_ms: i64,
    cache_dir: String,
) -> Result<AudioSpectrumData> {
    spectrum::extract_or_load_spectrum(&abs_path, modified_ms, &cache_dir)
}

pub fn get_novel_toc(abs_path: String, format: String) -> Result<NovelTocResult> {
    novel::get_toc(&abs_path, &format)
}

pub fn get_novel_chapter(
    abs_path: String,
    format: String,
    chapter_index: u32,
) -> Result<NovelChapterContent> {
    novel::get_chapter(&abs_path, &format, chapter_index)
}

pub fn get_novel_cover(
    abs_path: String,
    format: String,
    cover_path: Option<String>,
) -> Result<Option<Vec<u8>>> {
    novel::get_novel_cover_bytes(&abs_path, &format, cover_path)
}

pub fn get_novel_image(
    abs_path: String,
    format: String,
    image_ref: String,
) -> Result<Option<Vec<u8>>> {
    novel::get_novel_image_bytes(&abs_path, &format, &image_ref)
}

pub fn search_novel_text(
    abs_path: String,
    format: String,
    query: String,
    max_results: u32,
) -> Result<Vec<NovelSearchMatch>> {
    novel::search_novel(&abs_path, &format, &query, max_results)
}

pub fn search_novel_chapter(
    abs_path: String,
    format: String,
    chapter_index: u32,
    query: String,
    max_results: u32,
) -> Result<Vec<NovelSearchMatch>> {
    novel::search_novel_chapter(&abs_path, &format, chapter_index, &query, max_results)
}

#[flutter_rust_bridge::frb(sync)]
pub fn convert_chinese_script(text: String, mode: String) -> String {
    novel::convert_chinese_script(&text, &mode)
}

pub fn list_comic_pages(abs_path: String, kind: String) -> Result<Vec<ComicPageInfo>> {
    comic::list_pages(&abs_path, &kind)
}

pub fn read_comic_page(abs_path: String, kind: String, page_index: u32) -> Result<Vec<u8>> {
    comic::read_page_bytes(&abs_path, &kind, page_index)
}

pub fn read_comic_page_raw(abs_path: String, kind: String, page_index: u32) -> Result<Vec<u8>> {
    comic::read_page_raw_bytes(&abs_path, &kind, page_index)
}

pub fn read_comic_cover(abs_path: String, kind: String) -> Result<Option<Vec<u8>>> {
    comic::read_cover_bytes(&abs_path, &kind)
}

pub fn compute_file_blake3(abs_path: String) -> Result<String> {
    let mut file = File::open(&abs_path)?;
    let mut hasher = blake3::Hasher::new();
    let mut buf = [0u8; 65536];
    loop {
        let n = file.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(hasher.finalize().to_hex().to_string())
}

pub fn delete_library_file(root_path: String, abs_path: String, use_trash: bool) -> Result<bool> {
    let root = Path::new(&root_path);
    let target = Path::new(&abs_path);
    if !util::is_inside_root(root, target) {
        return Err(anyhow!("安全拦截：目标路径不在当前媒体库目录内"));
    }
    if use_trash {
        let trash_dir = root.join(".trash");
        fs::create_dir_all(&trash_dir)?;
        let rel_path = util::normalize_rel_path(root, target);
        let name = target
            .file_name()
            .map(|n| n.to_string_lossy().to_string())
            .unwrap_or_else(|| "deleted".to_string());
        let trash_name = format!("{}_{}", util::now_ms(), name);
        let dest = trash_dir.join(&trash_name);
        fs::rename(target, &dest)?;
        let meta_path = trash_dir.join(format!("{}.aio_meta", trash_name));
        let _ = fs::write(&meta_path, rel_path);
    } else if target.is_dir() {
        fs::remove_dir_all(target)?;
    } else {
        fs::remove_file(target)?;
    }
    Ok(true)
}

fn dir_or_file_size(p: &Path) -> u64 {
    if p.is_file() {
        return fs::metadata(p).map(|m| m.len()).unwrap_or(0);
    }
    walkdir::WalkDir::new(p)
        .into_iter()
        .flatten()
        .filter(|e| e.file_type().is_file())
        .map(|e| e.metadata().map(|m| m.len()).unwrap_or(0))
        .sum()
}

fn infer_fallback_rel_path(display_name: &str, is_dir: bool) -> String {
    let p = Path::new(display_name);
    if is_dir || util::is_comic_archive_ext(p) {
        format!("Comics/{}", display_name)
    } else if util::is_novel_ext(p).is_some() {
        format!("Novels/{}", display_name)
    } else if util::is_audio_ext(p) {
        format!("Music/{}", display_name)
    } else {
        display_name.to_string()
    }
}

pub fn list_trash_items(root_path: String) -> Result<Vec<TrashItemInfo>> {
    let trash_dir = Path::new(&root_path).join(".trash");
    if !trash_dir.is_dir() {
        return Ok(Vec::new());
    }
    let mut items = Vec::new();
    for entry in fs::read_dir(&trash_dir)?.flatten() {
        let trash_name = entry.file_name().to_string_lossy().to_string();
        if trash_name.ends_with(".aio_meta") {
            continue;
        }
        let path = entry.path();
        let is_dir = path.is_dir();
        let (deleted_at_ms, display_name) = match trash_name.split_once('_') {
            Some((ts, rest)) if ts.len() >= 10 && ts.chars().all(|c| c.is_ascii_digit()) => {
                (ts.parse::<i64>().unwrap_or(0), rest.to_string())
            }
            _ => {
                let m = fs::metadata(&path).ok().map(|md| util::modified_ms(&md)).unwrap_or(0);
                (m, trash_name.clone())
            }
        };
        let meta_path = trash_dir.join(format!("{}.aio_meta", trash_name));
        let original_rel_path = fs::read_to_string(&meta_path)
            .ok()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| infer_fallback_rel_path(&display_name, is_dir));
        let size_bytes = dir_or_file_size(&path);
        items.push(TrashItemInfo {
            trash_name,
            display_name,
            original_rel_path,
            size_bytes,
            deleted_at_ms,
            is_dir,
        });
    }
    items.sort_by(|a, b| b.deleted_at_ms.cmp(&a.deleted_at_ms));
    Ok(items)
}

pub fn restore_trash_item(root_path: String, trash_name: String) -> Result<bool> {
    if trash_name.contains('/') || trash_name.contains('\\') || trash_name.contains("..") {
        return Err(anyhow!("非法文件名"));
    }
    let root = Path::new(&root_path);
    let trash_dir = root.join(".trash");
    let src = trash_dir.join(&trash_name);
    if !src.exists() {
        return Ok(false);
    }
    let meta_path = trash_dir.join(format!("{}.aio_meta", trash_name));
    let display_name = trash_name
        .split_once('_')
        .filter(|(ts, _)| ts.len() >= 10 && ts.chars().all(|c| c.is_ascii_digit()))
        .map(|(_, rest)| rest.to_string())
        .unwrap_or_else(|| trash_name.clone());
    let rel_path = fs::read_to_string(&meta_path)
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| infer_fallback_rel_path(&display_name, src.is_dir()));

    let mut dest = root.to_path_buf();
    for seg in rel_path.replace('\\', "/").split('/') {
        if seg.is_empty() || seg == "." || seg == ".." || seg.contains(':') {
            continue;
        }
        dest.push(seg);
    }
    if dest == root {
        dest = root.join(&display_name);
    }
    if let Some(parent) = dest.parent() {
        fs::create_dir_all(parent)?;
    }
    // Avoid clobbering an existing file with the same name
    if dest.exists() {
        let stem = dest
            .file_stem()
            .map(|s| s.to_string_lossy().to_string())
            .unwrap_or_else(|| "restored".to_string());
        let ext = dest
            .extension()
            .map(|e| format!(".{}", e.to_string_lossy()))
            .unwrap_or_default();
        dest = dest
            .parent()
            .unwrap_or(root)
            .join(format!("{}_restored_{}{}", stem, util::now_ms() % 10000, ext));
    }
    fs::rename(&src, &dest)?;
    let _ = fs::remove_file(&meta_path);
    Ok(true)
}

pub fn delete_trash_item(root_path: String, trash_name: String) -> Result<bool> {
    if trash_name.contains('/') || trash_name.contains('\\') || trash_name.contains("..") {
        return Err(anyhow!("非法文件名"));
    }
    let trash_dir = Path::new(&root_path).join(".trash");
    let target = trash_dir.join(&trash_name);
    if target.is_dir() {
        fs::remove_dir_all(&target)?;
    } else if target.is_file() {
        fs::remove_file(&target)?;
    }
    let _ = fs::remove_file(trash_dir.join(format!("{}.aio_meta", trash_name)));
    Ok(true)
}

pub fn empty_trash(root_path: String) -> Result<u32> {
    let trash_dir = Path::new(&root_path).join(".trash");
    if !trash_dir.is_dir() {
        return Ok(0);
    }
    let mut removed = 0u32;
    for entry in fs::read_dir(&trash_dir)?.flatten() {
        let p = entry.path();
        let name = entry.file_name().to_string_lossy().to_string();
        if p.is_dir() {
            if fs::remove_dir_all(&p).is_ok() && !name.ends_with(".aio_meta") {
                removed += 1;
            }
        } else if fs::remove_file(&p).is_ok() && !name.ends_with(".aio_meta") {
            removed += 1;
        }
    }
    Ok(removed)
}

pub fn create_demo_library(root_path: String) -> Result<String> {
    demo::generate_demo_library(Path::new(&root_path))
}

pub fn classify_dropped_paths(paths: Vec<String>) -> Result<DropInspectResult> {
    importer::inspect_dropped(&paths)
}

pub fn import_dropped_paths(
    root_path: String,
    paths: Vec<String>,
    move_files: bool,
) -> Result<DropImportSummary> {
    importer::import_dropped(&root_path, &paths, move_files)
}

pub fn preview_epub_organize(
    source_path: String,
    rule_preset: String,
    custom_regex: Option<String>,
    max_heading_len: u32,
    strip_indent: bool,
) -> Result<EpubOrganizePreview> {
    organizer::preview_epub_organize(
        &source_path,
        &rule_preset,
        custom_regex,
        max_heading_len,
        strip_indent,
    )
}

pub fn build_epub_from_source(request: EpubBuildRequest) -> Result<EpubBuildResult> {
    organizer::build_epub_from_source(request)
}

pub fn parse_pasted_novel_text(
    raw_text: String,
    rule_preset: String,
    custom_regex: Option<String>,
    max_heading_len: u32,
    strip_indent: bool,
) -> Result<PastedNovelParseResult> {
    organizer::parse_pasted_novel_text(
        &raw_text,
        &rule_preset,
        custom_regex.as_deref(),
        max_heading_len,
        strip_indent,
    )
}

pub fn build_epub_from_chapters(request: EpubChaptersBuildRequest) -> Result<EpubBuildResult> {
    organizer::build_epub_from_chapters(request)
}

pub fn inspect_existing_epub(epub_path: String) -> Result<ExistingEpubInspectResult> {
    organizer::inspect_existing_epub(&epub_path)
}

pub fn parse_novel_file_to_chapters(
    source_path: String,
    rule_preset: String,
    custom_regex: Option<String>,
    max_heading_len: u32,
    strip_indent: bool,
) -> Result<PastedNovelParseResult> {
    organizer::parse_novel_file_to_chapters(
        &source_path,
        &rule_preset,
        custom_regex.as_deref(),
        max_heading_len,
        strip_indent,
    )
}

pub fn inspect_comic_organize(source_paths: Vec<String>) -> Result<ComicOrganizePreview> {
    organizer::inspect_comic_organize(source_paths)
}

pub fn inspect_vault_comic_organize(series_id: String) -> Result<ComicOrganizePreview> {
    organizer::inspect_vault_comic_organize(&series_id)
}

pub fn build_comic_cbz_series(request: ComicBuildRequest) -> Result<ComicBuildResult> {
    organizer::build_comic_cbz_series(request)
}

pub fn decode_preview_image_file(abs_path: String) -> Result<Vec<u8>> {
    organizer::decode_preview_image_file(&abs_path)
}

/// Streams a novel, music track (single original file), or comic (lossless `.zip` bundle
/// containing `<title>/...`) to `dest_path`, supporting both Public Library and Encrypted Vault.
/// Never touches Public Library or triggers cross-device sync when exporting from Vault.
pub fn export_media_item(
    category: String,
    item_id: String,
    source_path: String,
    title: String,
    dest_path: String,
    is_vault: bool,
) -> Result<u64> {
    let dest = std::path::Path::new(&dest_path);
    match category.as_str() {
        "novel" | "music" => {
            if is_vault {
                vault::export_vault_single_file_to_path(&category, &item_id, dest)
            } else {
                crate::core::comic_pack::export_public_single_file_to_path(
                    std::path::Path::new(&source_path),
                    dest,
                )
            }
        }
        "comic" => {
            if is_vault {
                vault::export_vault_comic_to_zip(&item_id, dest)
            } else {
                crate::core::comic_pack::export_public_comic_to_zip(
                    std::path::Path::new(&source_path),
                    &title,
                    dest,
                )
            }
        }
        _ => Err(anyhow::anyhow!("不支持的导出分类: {}", category)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::env;

    #[test]
    fn test_demo_scan_and_parsers() {
        let dir = env::temp_dir().join(format!("aio_core_test_{}", util::now_ms()));
        let root_str = dir.to_string_lossy().to_string();

        create_demo_library(root_str.clone()).expect("demo creation failed");
        let scan = scan_library(root_str.clone()).expect("scan failed");
        assert!(scan.has_sentinel);
        assert_eq!(scan.tracks.len(), 1);
        assert_eq!(scan.novels.len(), 1);
        assert_eq!(scan.comics.len(), 1);

        // Music lyrics & cover
        let track = &scan.tracks[0];
        let lyrics = load_track_lyrics(track.abs_path.clone(), track.lrc_path.clone()).unwrap();
        assert_eq!(lyrics.len(), 4);
        let cover = get_track_cover(track.abs_path.clone(), track.folder_cover_path.clone()).unwrap();
        assert!(cover.is_some());

        // Novel TOC & chapter reading
        let novel = &scan.novels[0];
        let toc = get_novel_toc(novel.abs_path.clone(), novel.format.clone()).unwrap();
        assert_eq!(toc.chapters.len(), 4);
        let ch = get_novel_chapter(novel.abs_path.clone(), novel.format.clone(), 1).unwrap();
        assert!(ch.title.contains("第一章"));
        assert!(!ch.paragraphs.is_empty());

        // Comic CBZ pages & zero-extract read
        let vol = &scan.comics[0].volumes[0];
        let pages = list_comic_pages(vol.abs_path.clone(), vol.kind.clone()).unwrap();
        assert_eq!(pages.len(), 4);
        let img = read_comic_page(vol.abs_path.clone(), vol.kind.clone(), 0).unwrap();
        assert!(img.starts_with(&[137, 80, 78, 71]));

        // BLAKE3 hash
        let h = compute_file_blake3(novel.abs_path.clone()).unwrap();
        assert_eq!(h.len(), 64);

        // Drop inspect & copy import test
        let target_dir = env::temp_dir().join(format!("aio_drop_target_{}", util::now_ms()));
        init_library_root(target_dir.to_string_lossy().to_string()).unwrap();
        let drop_paths = vec![
            novel.abs_path.clone(),
            track.abs_path.clone(),
            vol.abs_path.clone(),
        ];
        let preview = classify_dropped_paths(drop_paths.clone()).unwrap();
        assert_eq!(preview.novel_count, 1);
        assert_eq!(preview.music_count, 1);
        assert_eq!(preview.comic_count, 1);
        let summary = import_dropped_paths(
            target_dir.to_string_lossy().to_string(),
            drop_paths,
            false,
        )
        .unwrap();
        assert_eq!(summary.imported_novels, 1);
        assert_eq!(summary.imported_music, 1);
        assert_eq!(summary.imported_comics, 1);
        // Sidecar LRC should have been copied alongside the track
        let copied_scan = scan_library(target_dir.to_string_lossy().to_string()).unwrap();
        assert_eq!(copied_scan.tracks.len(), 1);
        assert!(copied_scan.tracks[0].lrc_path.is_some());

        let _ = fs::remove_dir_all(&target_dir);
        let _ = fs::remove_dir_all(&dir);
    }
}


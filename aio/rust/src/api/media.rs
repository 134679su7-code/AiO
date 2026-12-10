use crate::api::models::{
    ComicPageInfo, DropImportSummary, DropInspectResult, LibraryScanResult, LrcLine,
    NovelChapterContent, NovelSearchMatch, NovelTocResult,
};
use crate::core::{comic, demo, importer, music, novel, util};
use anyhow::{anyhow, Result};
use std::fs::{self, File};
use std::io::Read;
use std::path::Path;

#[flutter_rust_bridge::frb(init)]
pub fn init_app() {
    flutter_rust_bridge::setup_default_user_utils();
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

pub fn search_novel_text(
    abs_path: String,
    format: String,
    query: String,
    max_results: u32,
) -> Result<Vec<NovelSearchMatch>> {
    novel::search_novel(&abs_path, &format, &query, max_results)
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
        let name = target
            .file_name()
            .map(|n| n.to_string_lossy().to_string())
            .unwrap_or_else(|| "deleted".to_string());
        let dest = trash_dir.join(format!("{}_{}", util::now_ms(), name));
        fs::rename(target, dest)?;
    } else if target.is_dir() {
        fs::remove_dir_all(target)?;
    } else {
        fs::remove_file(target)?;
    }
    Ok(true)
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


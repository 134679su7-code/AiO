use crate::api::models::{DropImportSummary, DropInspectResult, DropPreviewItem};
use crate::core::comic_pack::{prepare_imported_comic_archive, PreparedComicArchive};
use crate::core::util::{
    is_audio_ext, is_hidden_or_junk, is_image_ext, is_importable_comic_archive_ext,
    is_inside_root, is_novel_ext,
};
use anyhow::{anyhow, Result};
use std::fs;
use std::path::{Path, PathBuf};
use walkdir::WalkDir;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum MediaCategory {
    Music,
    Novel,
    Comic,
}

impl MediaCategory {
    fn as_str(self) -> &'static str {
        match self {
            MediaCategory::Music => "music",
            MediaCategory::Novel => "novel",
            MediaCategory::Comic => "comic",
        }
    }

    fn subdir_name(self) -> &'static str {
        match self {
            MediaCategory::Music => "Music",
            MediaCategory::Novel => "Novels",
            MediaCategory::Comic => "Comics",
        }
    }
}

fn classify_file(path: &Path) -> Option<MediaCategory> {
    if is_audio_ext(path) {
        Some(MediaCategory::Music)
    } else if is_novel_ext(path).is_some() {
        Some(MediaCategory::Novel)
    } else if is_importable_comic_archive_ext(path) {
        Some(MediaCategory::Comic)
    } else {
        None
    }
}

fn is_root_candidate_dir(dir: &Path) -> bool {
    if !dir.is_dir() {
        return false;
    }
    if dir.join(".sync-root").is_file() {
        return true;
    }
    let mut hits = 0;
    for sub in ["Music", "Novels", "Comics"] {
        if dir.join(sub).is_dir() {
            hits += 1;
        }
    }
    hits >= 2
}

/// Determines if a dropped directory cleanly belongs to one category as a whole unit
/// (e.g., an album folder, a comic series folder, or a scatter-image chapter folder).
fn classify_folder_as_unit(dir: &Path) -> Option<MediaCategory> {
    let mut music = 0u32;
    let mut novel = 0u32;
    let mut comic_arc = 0u32;
    let mut images = 0u32;

    for entry in WalkDir::new(dir)
        .max_depth(3)
        .into_iter()
        .filter_entry(|e| e.depth() == 0 || !is_hidden_or_junk(&e.file_name().to_string_lossy()))
        .flatten()
    {
        if !entry.file_type().is_file() {
            continue;
        }
        let p = entry.path();
        if is_audio_ext(p) {
            music += 1;
        } else if is_novel_ext(p).is_some() {
            novel += 1;
        } else if is_importable_comic_archive_ext(p) {
            comic_arc += 1;
        } else if is_image_ext(p) {
            images += 1;
        }
    }

    let has_music = music > 0;
    let has_novel = novel > 0;
    let has_comic = comic_arc > 0 || (!has_music && !has_novel && images >= 2);

    match (has_music, has_novel, has_comic) {
        (true, false, false) => Some(MediaCategory::Music),
        (false, true, false) => Some(MediaCategory::Novel),
        (false, false, true) => Some(MediaCategory::Comic),
        _ => None,
    }
}

pub fn inspect_dropped(paths: &[String]) -> Result<DropInspectResult> {
    let mut music_count = 0u32;
    let mut novel_count = 0u32;
    let mut comic_count = 0u32;
    let mut ignored_count = 0u32;
    let mut items = Vec::new();

    let is_library_root_candidate =
        paths.len() == 1 && is_root_candidate_dir(Path::new(&paths[0]));

    for raw in paths {
        let p = Path::new(raw);
        if !p.exists() {
            ignored_count += 1;
            continue;
        }
        let display_name = p
            .file_name()
            .map(|s| s.to_string_lossy().to_string())
            .unwrap_or_else(|| raw.clone());

        if p.is_file() {
            match classify_file(p) {
                Some(cat) => {
                    match cat {
                        MediaCategory::Music => music_count += 1,
                        MediaCategory::Novel => novel_count += 1,
                        MediaCategory::Comic => comic_count += 1,
                    }
                    items.push(DropPreviewItem {
                        source_path: raw.clone(),
                        display_name,
                        category: cat.as_str().to_string(),
                        is_dir: false,
                    });
                }
                None => ignored_count += 1,
            }
        } else if p.is_dir() {
            if let Some(cat) = classify_folder_as_unit(p) {
                match cat {
                    MediaCategory::Music => music_count += 1,
                    MediaCategory::Novel => novel_count += 1,
                    MediaCategory::Comic => comic_count += 1,
                }
                items.push(DropPreviewItem {
                    source_path: raw.clone(),
                    display_name,
                    category: cat.as_str().to_string(),
                    is_dir: true,
                });
            } else {
                // Mixed folder: inspect contained media files
                let mut found_any = false;
                for entry in WalkDir::new(p)
                    .into_iter()
                    .filter_entry(|e| {
                        e.depth() == 0 || !is_hidden_or_junk(&e.file_name().to_string_lossy())
                    })
                    .flatten()
                {
                    if !entry.file_type().is_file() {
                        continue;
                    }
                    if let Some(cat) = classify_file(entry.path()) {
                        found_any = true;
                        match cat {
                            MediaCategory::Music => music_count += 1,
                            MediaCategory::Novel => novel_count += 1,
                            MediaCategory::Comic => comic_count += 1,
                        }
                        items.push(DropPreviewItem {
                            source_path: entry.path().to_string_lossy().to_string(),
                            display_name: entry.file_name().to_string_lossy().to_string(),
                            category: cat.as_str().to_string(),
                            is_dir: false,
                        });
                    }
                }
                if !found_any {
                    ignored_count += 1;
                }
            }
        }
    }

    Ok(DropInspectResult {
        music_count,
        novel_count,
        comic_count,
        ignored_count,
        is_library_root_candidate,
        items,
    })
}

fn unique_dest_path(dest_dir: &Path, name: &str) -> PathBuf {
    let candidate = dest_dir.join(name);
    if !candidate.exists() {
        return candidate;
    }
    let p = Path::new(name);
    let stem = p.file_stem().map(|s| s.to_string_lossy().to_string()).unwrap_or_else(|| name.to_string());
    let ext = p.extension().map(|e| e.to_string_lossy().to_string());
    for i in 2..1000 {
        let next_name = match &ext {
            Some(e) => format!("{} ({}).{}", stem, i, e),
            None => format!("{} ({})", stem, i),
        };
        let next = dest_dir.join(next_name);
        if !next.exists() {
            return next;
        }
    }
    dest_dir.join(format!("{}_{}", stem, crate::core::util::now_ms()))
}

fn copy_dir_recursive(src: &Path, dst: &Path) -> Result<()> {
    fs::create_dir_all(dst)?;
    for entry in fs::read_dir(src)?.flatten() {
        let name = entry.file_name();
        let src_child = entry.path();
        let dst_child = dst.join(name);
        if src_child.is_dir() {
            copy_dir_recursive(&src_child, &dst_child)?;
        } else if src_child.is_file() {
            fs::copy(&src_child, &dst_child)?;
        }
    }
    Ok(())
}

fn transfer_file(src: &Path, dst: &Path, move_file: bool) -> Result<()> {
    if let Some(parent) = dst.parent() {
        fs::create_dir_all(parent)?;
    }
    if move_file {
        if fs::rename(src, dst).is_ok() {
            return Ok(());
        }
        // Cross-drive move fallback
        fs::copy(src, dst)?;
        fs::remove_file(src)?;
    } else {
        fs::copy(src, dst)?;
    }
    Ok(())
}

fn transfer_dir(src: &Path, dst: &Path, move_dir: bool) -> Result<()> {
    if let Some(parent) = dst.parent() {
        fs::create_dir_all(parent)?;
    }
    if move_dir {
        if fs::rename(src, dst).is_ok() {
            return Ok(());
        }
        copy_dir_recursive(src, dst)?;
        fs::remove_dir_all(src)?;
    } else {
        copy_dir_recursive(src, dst)?;
    }
    Ok(())
}

fn transfer_sidecars(src_file: &Path, dst_file: &Path, cat: MediaCategory, move_files: bool) {
    let Some(src_parent) = src_file.parent() else { return };
    let Some(dst_parent) = dst_file.parent() else { return };
    let Some(src_stem) = src_file.file_stem().map(|s| s.to_string_lossy().to_string()) else { return };
    let Some(dst_stem) = dst_file.file_stem().map(|s| s.to_string_lossy().to_string()) else { return };

    let exts: &[&str] = match cat {
        MediaCategory::Music => &["lrc"],
        MediaCategory::Novel => &["jpg", "jpeg", "png", "webp", "meta.json"],
        MediaCategory::Comic => &[],
    };

    for ext in exts {
        let candidate = src_parent.join(format!("{}.{}", src_stem, ext));
        if candidate.is_file() {
            let target = dst_parent.join(format!("{}.{}", dst_stem, ext));
            if !target.exists() {
                let _ = transfer_file(&candidate, &target, move_files);
            }
        }
    }
}

pub fn import_dropped(
    root_path: &str,
    paths: &[String],
    move_files: bool,
) -> Result<DropImportSummary> {
    let _sync_write_guard = crate::core::sync::manager::begin_local_library_write();
    let root = Path::new(root_path);
    if !root.is_dir() {
        return Err(anyhow!("目标媒体库目录不存在: {}", root_path));
    }

    let preview = inspect_dropped(paths)?;
    let mut imported_music = 0u32;
    let mut imported_novels = 0u32;
    let mut imported_comics = 0u32;
    let mut skipped = preview.ignored_count;

    for item in preview.items {
        let src = Path::new(&item.source_path);
        if !src.exists() || is_inside_root(root, src) {
            skipped += 1;
            continue;
        }
        let cat = match item.category.as_str() {
            "music" => MediaCategory::Music,
            "novel" => MediaCategory::Novel,
            "comic" => MediaCategory::Comic,
            _ => {
                skipped += 1;
                continue;
            }
        };

        let target_base = root.join(cat.subdir_name());
        fs::create_dir_all(&target_base)?;

        let ok = if item.is_dir {
            let dest = unique_dest_path(&target_base, &item.display_name);
            transfer_dir(src, &dest, move_files).is_ok()
        } else if cat == MediaCategory::Comic && is_importable_comic_archive_ext(src) {
            match prepare_imported_comic_archive(src) {
                Ok(PreparedComicArchive::DirectSingleCbz) => {
                    let dest = unique_dest_path(&target_base, &item.display_name);
                    let res = transfer_file(src, &dest, move_files);
                    if res.is_ok() {
                        transfer_sidecars(src, &dest, cat, move_files);
                    }
                    res.is_ok()
                }
                Ok(PreparedComicArchive::RepackedSingleCbz {
                    cbz_path,
                    suggested_filename,
                    _guard,
                }) => {
                    let dest = unique_dest_path(&target_base, &suggested_filename);
                    let res = transfer_file(&cbz_path, &dest, false);
                    if res.is_ok() && move_files {
                        let _ = fs::remove_file(src);
                    }
                    res.is_ok()
                }
                Ok(PreparedComicArchive::PreparedSeriesDir {
                    series_dir,
                    series_name,
                    _guard,
                }) => {
                    let dest = unique_dest_path(&target_base, &series_name);
                    let res = transfer_dir(&series_dir, &dest, false);
                    if res.is_ok() && move_files {
                        let _ = fs::remove_file(src);
                    }
                    res.is_ok()
                }
                Err(_) => false,
            }
        } else {
            let dest = unique_dest_path(&target_base, &item.display_name);
            let res = transfer_file(src, &dest, move_files);
            if res.is_ok() {
                transfer_sidecars(src, &dest, cat, move_files);
            }
            res.is_ok()
        };

        if ok {
            match cat {
                MediaCategory::Music => imported_music += 1,
                MediaCategory::Novel => imported_novels += 1,
                MediaCategory::Comic => imported_comics += 1,
            }
        } else {
            skipped += 1;
        }
    }

    Ok(DropImportSummary {
        imported_music,
        imported_novels,
        imported_comics,
        skipped,
    })
}

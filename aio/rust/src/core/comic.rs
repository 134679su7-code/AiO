use crate::api::models::{ComicPageInfo, ComicSeries, ComicVolume};
use crate::core::util::{
    is_comic_archive_ext, is_hidden_or_junk, is_image_ext, make_stable_id, modified_ms,
    natural_cmp, normalize_rel_path,
};
use anyhow::{anyhow, Result};
use std::fs::{self, File};
use std::io::Read;
use std::path::Path;
use zip::ZipArchive;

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
        if is_hidden_or_junk(&name) {
            continue;
        }
        let path = entry.path();
        if path.is_file() && is_comic_archive_ext(&path) {
            if let Ok(vol) = make_cbz_volume(library_root, &path) {
                let title = vol.title.clone();
                let rel_path = vol.rel_path.clone();
                let cover_path = vol.abs_path.clone();
                let total_pages_hint = vol.page_count;
                series_list.push(ComicSeries {
                    id: make_stable_id("cms", &rel_path),
                    title,
                    folder: String::new(),
                    rel_path,
                    cover_volume_path: cover_path,
                    cover_volume_kind: "cbz".to_string(),
                    volumes: vec![vol],
                    total_pages_hint,
                });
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
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    let mut direct_images = 0u32;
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
                direct_images += 1;
            } else if is_comic_archive_ext(&p) {
                direct_cbzs.push(p);
            }
        } else if p.is_dir() {
            subdirs.push(p);
        }
    }

    direct_cbzs.sort_by(|a, b| natural_cmp(&a.to_string_lossy(), &b.to_string_lossy()));
    subdirs.sort_by(|a, b| natural_cmp(&a.to_string_lossy(), &b.to_string_lossy()));

    // Case 1: Folder directly contains images and no child cbz/subdirs -> single-volume image-folder comic
    if direct_images > 0 && direct_cbzs.is_empty() && subdirs.is_empty() {
        if let Ok(vol) = make_dir_volume(library_root, dir) {
            let rel_path = vol.rel_path.clone();
            let title = vol.title.clone();
            let cover_path = vol.abs_path.clone();
            let pages = vol.page_count;
            let folder = dir
                .parent()
                .map(|p| normalize_rel_path(comics_root, p))
                .unwrap_or_default();
            out.push(ComicSeries {
                id: make_stable_id("cms", &rel_path),
                title,
                folder,
                rel_path,
                cover_volume_path: cover_path,
                cover_volume_kind: "dir".to_string(),
                volumes: vec![vol],
                total_pages_hint: pages,
            });
        }
        return;
    }

    // Case 2: Folder contains CBZs or chapter image-folders -> multi-volume ComicSeries
    let mut volumes = Vec::new();
    if direct_images > 0 {
        if let Ok(vol) = make_dir_volume(library_root, dir) {
            volumes.push(vol);
        }
    }
    for cbz in &direct_cbzs {
        if let Ok(vol) = make_cbz_volume(library_root, cbz) {
            volumes.push(vol);
        }
    }

    let mut nested_category_dirs = Vec::new();
    for sd in subdirs {
        if dir_has_direct_images(&sd) {
            if let Ok(vol) = make_dir_volume(library_root, &sd) {
                volumes.push(vol);
            }
        } else {
            nested_category_dirs.push(sd);
        }
    }

    if !volumes.is_empty() {
        volumes.sort_by(|a, b| natural_cmp(&a.title, &b.title));
        let rel_path = normalize_rel_path(library_root, dir);
        let title = dir
            .file_name()
            .map(|s| s.to_string_lossy().to_string())
            .unwrap_or_else(|| "未命名漫画".to_string());
        let folder = dir
            .parent()
            .map(|p| normalize_rel_path(comics_root, p))
            .unwrap_or_default();
        let cover_volume_path = volumes[0].abs_path.clone();
        let cover_volume_kind = volumes[0].kind.clone();
        let total_pages_hint = volumes.iter().map(|v| v.page_count).sum();
        out.push(ComicSeries {
            id: make_stable_id("cms", &rel_path),
            title,
            folder,
            rel_path,
            cover_volume_path,
            cover_volume_kind,
            volumes,
            total_pages_hint,
        });
    }

    // Recurse into category folders (e.g. Comics/作者名/作品名/Vol1.cbz)
    for cat in nested_category_dirs {
        collect_series_from_dir(library_root, comics_root, &cat, out);
    }
}

fn dir_has_direct_images(dir: &Path) -> bool {
    let Ok(entries) = fs::read_dir(dir) else {
        return false;
    };
    entries.flatten().any(|e| {
        let p = e.path();
        p.is_file() && !is_hidden_or_junk(&e.file_name().to_string_lossy()) && is_image_ext(&p)
    })
}

fn make_cbz_volume(library_root: &Path, path: &Path) -> Result<ComicVolume> {
    let meta = fs::metadata(path)?;
    let pages = list_cbz_image_names(path)?;
    let rel_path = normalize_rel_path(library_root, path);
    let title = path
        .file_stem()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_else(|| "单行本".to_string());
    Ok(ComicVolume {
        id: make_stable_id("cmv", &rel_path),
        title,
        rel_path,
        abs_path: path.to_string_lossy().to_string(),
        kind: "cbz".to_string(),
        page_count: pages.len() as u32,
        size_bytes: meta.len(),
        modified_ms: modified_ms(&meta),
    })
}

fn make_dir_volume(library_root: &Path, dir: &Path) -> Result<ComicVolume> {
    let meta = fs::metadata(dir)?;
    let images = list_dir_image_paths(dir)?;
    let size_bytes: u64 = images
        .iter()
        .filter_map(|p| fs::metadata(p).ok().map(|m| m.len()))
        .sum();
    let rel_path = normalize_rel_path(library_root, dir);
    let title = dir
        .file_name()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_else(|| "话数".to_string());
    Ok(ComicVolume {
        id: make_stable_id("cmv", &rel_path),
        title,
        rel_path,
        abs_path: dir.to_string_lossy().to_string(),
        kind: "dir".to_string(),
        page_count: images.len() as u32,
        size_bytes,
        modified_ms: modified_ms(&meta),
    })
}

fn list_cbz_image_names(path: &Path) -> Result<Vec<String>> {
    let file = File::open(path)?;
    let mut archive = ZipArchive::new(file)?;
    let mut names = Vec::new();
    for i in 0..archive.len() {
        let entry = archive.by_index(i)?;
        if entry.is_dir() {
            continue;
        }
        let name = entry.name().to_string();
        if name.split('/').any(is_hidden_or_junk) {
            continue;
        }
        if is_image_ext(Path::new(&name)) {
            names.push(name);
        }
    }
    names.sort_by(|a, b| natural_cmp(a, b));
    Ok(names)
}

fn list_dir_image_paths(dir: &Path) -> Result<Vec<std::path::PathBuf>> {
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
        let names = list_cbz_image_names(path)?;
        return Ok(names
            .into_iter()
            .enumerate()
            .map(|(i, name)| ComicPageInfo {
                index: i as u32,
                name,
            })
            .collect());
    }
    let paths = list_dir_image_paths(path)?;
    Ok(paths
        .into_iter()
        .enumerate()
        .map(|(i, p)| ComicPageInfo {
            index: i as u32,
            name: p.file_name().unwrap_or_default().to_string_lossy().to_string(),
        })
        .collect())
}

pub fn read_page_bytes(abs_path: &str, kind: &str, page_index: u32) -> Result<Vec<u8>> {
    let path = Path::new(abs_path);
    if kind == "cbz" {
        let names = list_cbz_image_names(path)?;
        let target = names
            .get(page_index as usize)
            .ok_or_else(|| anyhow!("Page {} out of range", page_index))?;
        let file = File::open(path)?;
        let mut archive = ZipArchive::new(file)?;
        let mut entry = archive.by_name(target)?;
        let mut buf = Vec::with_capacity(entry.size() as usize);
        entry.read_to_end(&mut buf)?;
        return Ok(buf);
    }
    let paths = list_dir_image_paths(path)?;
    let target = paths
        .get(page_index as usize)
        .ok_or_else(|| anyhow!("Page {} out of range", page_index))?;
    Ok(fs::read(target)?)
}

pub fn read_cover_bytes(abs_path: &str, kind: &str) -> Result<Option<Vec<u8>>> {
    match read_page_bytes(abs_path, kind, 0) {
        Ok(bytes) => Ok(Some(bytes)),
        Err(_) => Ok(None),
    }
}

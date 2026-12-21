use crate::core::util::{
    is_7z_archive_ext, is_comic_archive_ext, is_hidden_or_junk, is_image_ext,
    is_importable_comic_archive_ext, natural_cmp, now_ms,
};
use anyhow::{anyhow, Result};
use std::collections::{BTreeMap, HashSet};
use std::fs::{self, File};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use walkdir::WalkDir;
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipArchive, ZipWriter};

pub struct TempDirGuard(pub PathBuf);

impl Drop for TempDirGuard {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

/// Output produced by unpacking/normalizing an imported comic archive (`.zip` / `.cbz` / `.7z` / `.cb7`).
pub enum PreparedComicArchive {
    /// Standard single-chapter `.cbz` / `.zip` that needs no conversion and can be copied/moved directly.
    DirectSingleCbz,
    /// Single-chapter `.7z` / `.cb7` losslessly repacked into a standard `.cbz` inside `_guard`.
    RepackedSingleCbz {
        cbz_path: PathBuf,
        suggested_filename: String,
        _guard: TempDirGuard,
    },
    /// Multi-chapter comic series directory (containing `*.cbz` chapters + optional `cover.*` & `ComicInfo.xml`)
    /// normalized inside `_guard` and ready to be placed into `Library/Comics/<series_name>/` or encrypted into Vault.
    PreparedSeriesDir {
        series_dir: PathBuf,
        series_name: String,
        _guard: TempDirGuard,
    },
}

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

fn decode_zip_entry_name(raw: &[u8]) -> String {
    if let Ok(s) = std::str::from_utf8(raw) {
        return s.to_string();
    }
    let (cow, _, _) = encoding_rs::GB18030.decode(raw);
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
    )
}

fn unique_child_path(dir: &Path, filename: &str) -> PathBuf {
    let candidate = dir.join(filename);
    if !candidate.exists() {
        return candidate;
    }
    let p = Path::new(filename);
    let stem = p
        .file_stem()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_else(|| "chapter".to_string());
    let ext = p.extension().and_then(|e| e.to_str());
    for i in 2..10000 {
        let name = match ext {
            Some(e) => format!("{} ({}).{}", stem, i, e),
            None => format!("{} ({})", stem, i),
        };
        let next = dir.join(name);
        if !next.exists() {
            return next;
        }
    }
    dir.join(format!("{}_{}", now_ms(), filename))
}

fn make_work_temp_dir(prefix: &str) -> Result<TempDirGuard> {
    let mut rnd = [0u8; 4];
    rand::RngCore::fill_bytes(&mut rand::thread_rng(), &mut rnd);
    let hex: String = rnd.iter().map(|b| format!("{:02x}", b)).collect();
    let dir = std::env::temp_dir().join(format!("{}_{}_{}", prefix, now_ms(), hex));
    fs::create_dir_all(&dir)?;
    Ok(TempDirGuard(dir))
}

/// Losslessly packs an image directory (with optional `ComicInfo.xml`) into a standard `ZIP_STORED` `.cbz`.
fn pack_folder_to_cbz(src_dir: &Path, dest_cbz: &Path) -> Result<u32> {
    let mut images: Vec<(String, PathBuf)> = Vec::new();
    let mut xml_path: Option<PathBuf> = None;

    for entry in WalkDir::new(src_dir)
        .into_iter()
        .filter_entry(|e| e.depth() == 0 || !is_hidden_or_junk(&e.file_name().to_string_lossy()))
        .flatten()
    {
        if !entry.file_type().is_file() {
            continue;
        }
        let p = entry.path();
        let fname = entry.file_name().to_string_lossy();
        if fname.eq_ignore_ascii_case("ComicInfo.xml") && xml_path.is_none() {
            xml_path = Some(p.to_path_buf());
            continue;
        }
        if is_image_ext(p) {
            let rel = p
                .strip_prefix(src_dir)
                .unwrap_or(p)
                .to_string_lossy()
                .replace('\\', "/");
            images.push((rel, p.to_path_buf()));
        }
    }

    if images.is_empty() {
        return Err(anyhow!("章节目录中未找到图片文件"));
    }
    images.sort_by(|a, b| natural_cmp(&a.0, &b.0));

    if let Some(parent) = dest_cbz.parent() {
        fs::create_dir_all(parent)?;
    }
    let out_file = File::create(dest_cbz)?;
    let mut writer = ZipWriter::new(out_file);
    let fixed_ts = zip::DateTime::from_date_and_time(2020, 1, 1, 0, 0, 0).unwrap_or_default();
    let stored = SimpleFileOptions::default()
        .compression_method(CompressionMethod::Stored)
        .last_modified_time(fixed_ts);
    let deflated = SimpleFileOptions::default()
        .compression_method(CompressionMethod::Deflated)
        .last_modified_time(fixed_ts);

    let pad_width = if images.len() >= 1000 { 4 } else { 3 };
    for (idx, (_, img_path)) in images.iter().enumerate() {
        let ext = img_path
            .extension()
            .and_then(|e| e.to_str())
            .unwrap_or("jpg")
            .to_ascii_lowercase();
        let entry_name = format!("{:0width$}.{}", idx + 1, ext, width = pad_width);
        writer.start_file(entry_name, stored)?;
        let mut src = File::open(img_path)?;
        io::copy(&mut src, &mut writer)?;
    }

    if let Some(xml) = xml_path {
        if let Ok(bytes) = fs::read(xml) {
            writer.start_file("ComicInfo.xml", deflated)?;
            writer.write_all(&bytes)?;
        }
    }

    writer.finish()?;
    Ok(images.len() as u32)
}

/// Peels off a single wrapper folder inside an extracted root (e.g. `作品名.7z` -> `作品名/...`)
/// and returns `(effective_root, inferred_series_name)`.
fn peel_single_wrapper_dir(extract_root: &Path, archive_stem: &str) -> (PathBuf, String) {
    let entries: Vec<PathBuf> = fs::read_dir(extract_root)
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
        let dir = entries[0].clone();
        let name = dir
            .file_name()
            .map(|n| n.to_string_lossy().to_string())
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| archive_stem.to_string());
        return (dir, sanitize_fs_name(&name, "未命名漫画"));
    }
    (
        extract_root.to_path_buf(),
        sanitize_fs_name(archive_stem, "未命名漫画"),
    )
}

/// Checks if an unpacked directory represents a multi-chapter comic series bundle
/// (nested `.cbz`/`.zip`/`.7z` chapters OR >= 2 image chapter subfolders OR 1 image subfolder + series cover/xml).
fn is_multi_chapter_dir(dir: &Path) -> bool {
    let mut nested_archives = 0u32;
    let mut image_subdirs = 0u32;
    let mut has_series_meta_or_cover = false;

    let Ok(entries) = fs::read_dir(dir) else {
        return false;
    };
    for ent in entries.flatten() {
        let p = ent.path();
        let name = ent.file_name().to_string_lossy().to_string();
        if is_hidden_or_junk(&name) {
            continue;
        }
        if p.is_file() {
            if is_importable_comic_archive_ext(&p) {
                nested_archives += 1;
            } else if is_series_cover_filename(&name) || name.eq_ignore_ascii_case("ComicInfo.xml")
            {
                has_series_meta_or_cover = true;
            }
        } else if p.is_dir() {
            let has_inner_content = WalkDir::new(&p)
                .into_iter()
                .filter_entry(|e| {
                    e.depth() == 0 || !is_hidden_or_junk(&e.file_name().to_string_lossy())
                })
                .flatten()
                .any(|e| {
                    e.file_type().is_file()
                        && (is_image_ext(e.path()) || is_importable_comic_archive_ext(e.path()))
                });
            if has_inner_content {
                image_subdirs += 1;
            }
        }
    }

    nested_archives >= 1
        || image_subdirs >= 2
        || (image_subdirs == 1 && has_series_meta_or_cover)
}

/// Normalizes an already-extracted multi-chapter directory into a clean AiO series folder
/// (`*.cbz` chapters + optional `cover.*` + optional `ComicInfo.xml`).
fn normalize_extracted_series_dir(src_root: &Path, dest_series_dir: &Path) -> Result<u32> {
    fs::create_dir_all(dest_series_dir)?;
    let mut chapter_count = 0u32;

    let mut children: Vec<PathBuf> = fs::read_dir(src_root)?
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
    children.sort_by(|a, b| {
        natural_cmp(
            &a.file_name().unwrap_or_default().to_string_lossy(),
            &b.file_name().unwrap_or_default().to_string_lossy(),
        )
    });

    for child in children {
        let name = child
            .file_name()
            .map(|n| n.to_string_lossy().to_string())
            .unwrap_or_default();
        if child.is_file() {
            if is_series_cover_filename(&name) {
                let ext = child
                    .extension()
                    .and_then(|e| e.to_str())
                    .unwrap_or("jpg")
                    .to_ascii_lowercase();
                let dst = dest_series_dir.join(format!("cover.{}", ext));
                let _ = fs::copy(&child, &dst);
            } else if name.eq_ignore_ascii_case("ComicInfo.xml") {
                let _ = fs::copy(&child, dest_series_dir.join("ComicInfo.xml"));
            } else if is_comic_archive_ext(&child) {
                let stem = child
                    .file_stem()
                    .map(|s| s.to_string_lossy().to_string())
                    .unwrap_or_else(|| format!("{:03}", chapter_count + 1));
                let safe_name = format!("{}.cbz", sanitize_fs_name(&stem, "chapter"));
                let dst = unique_child_path(dest_series_dir, &safe_name);
                fs::copy(&child, &dst)?;
                chapter_count += 1;
            } else if is_7z_archive_ext(&child) {
                let stem = child
                    .file_stem()
                    .map(|s| s.to_string_lossy().to_string())
                    .unwrap_or_else(|| format!("{:03}", chapter_count + 1));
                let tmp_ch = make_work_temp_dir("aio_ch7z")?;
                if sevenz_rust2::decompress_file(&child, &tmp_ch.0).is_ok() {
                    let safe_name = format!("{}.cbz", sanitize_fs_name(&stem, "chapter"));
                    let dst = unique_child_path(dest_series_dir, &safe_name);
                    if pack_folder_to_cbz(&tmp_ch.0, &dst).is_ok() {
                        chapter_count += 1;
                    }
                }
            }
        } else if child.is_dir() {
            // Check if this subfolder contains nested chapter archives or chapter images
            let mut inner_archives: Vec<PathBuf> = fs::read_dir(&child)
                .ok()
                .into_iter()
                .flatten()
                .flatten()
                .map(|e| e.path())
                .filter(|p| p.is_file() && is_importable_comic_archive_ext(p))
                .collect();
            if !inner_archives.is_empty() {
                inner_archives.sort_by(|a, b| {
                    natural_cmp(
                        &a.file_name().unwrap_or_default().to_string_lossy(),
                        &b.file_name().unwrap_or_default().to_string_lossy(),
                    )
                });
                for arc in inner_archives {
                    let stem = arc
                        .file_stem()
                        .map(|s| s.to_string_lossy().to_string())
                        .unwrap_or_else(|| format!("{:03}", chapter_count + 1));
                    let safe_name = format!("{}.cbz", sanitize_fs_name(&stem, "chapter"));
                    let dst = unique_child_path(dest_series_dir, &safe_name);
                    if is_comic_archive_ext(&arc) {
                        fs::copy(&arc, &dst)?;
                        chapter_count += 1;
                    } else if is_7z_archive_ext(&arc) {
                        let tmp_ch = make_work_temp_dir("aio_ch7z")?;
                        if sevenz_rust2::decompress_file(&arc, &tmp_ch.0).is_ok()
                            && pack_folder_to_cbz(&tmp_ch.0, &dst).is_ok()
                        {
                            chapter_count += 1;
                        }
                    }
                }
            } else {
                let safe_name = format!("{}.cbz", sanitize_fs_name(&name, "chapter"));
                let dst = unique_child_path(dest_series_dir, &safe_name);
                if pack_folder_to_cbz(&child, &dst).is_ok() {
                    chapter_count += 1;
                }
            }
        }
    }

    if chapter_count == 0 {
        return Err(anyhow!("漫画压缩包内未找到有效章节"));
    }
    Ok(chapter_count)
}

/// Inspects a `.zip` / `.cbz` archive's central directory without decompressing entries.
/// Returns `Some(series_name)` if it is a multi-chapter comic series bundle, or `None` if single-chapter.
fn detect_zip_multi_chapter_series_name(zip_path: &Path) -> Result<Option<String>> {
    let f = File::open(zip_path)?;
    let mut archive = ZipArchive::new(f)?;
    let mut all_paths: Vec<Vec<String>> = Vec::new();

    for i in 0..archive.len() {
        let entry = archive.by_index(i)?;
        if entry.is_dir() {
            continue;
        }
        let decoded = decode_zip_entry_name(entry.name_raw());
        if let Some(segs) = normalize_archive_segments(&decoded) {
            all_paths.push(segs);
        }
    }
    if all_paths.is_empty() {
        return Ok(None);
    }

    let archive_stem = zip_path
        .file_stem()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_else(|| "未命名漫画".to_string());

    // Peel single common top-level wrapper folder (e.g. `蓝溪镇/001.cbz`, `蓝溪镇/cover.avif`)
    let single_root = if all_paths.iter().all(|p| p.len() >= 2) {
        let first = &all_paths[0][0];
        if all_paths.iter().all(|p| &p[0] == first) {
            Some(first.clone())
        } else {
            None
        }
    } else {
        None
    };

    let stripped: Vec<&[String]> = if single_root.is_some() {
        all_paths.iter().map(|p| &p[1..]).collect()
    } else {
        all_paths.iter().map(|p| p.as_slice()).collect()
    };

    let mut nested_archives = 0u32;
    let mut image_subdirs: HashSet<&str> = HashSet::new();
    let mut has_root_cover_or_xml = false;

    for segs in &stripped {
        if segs.is_empty() {
            continue;
        }
        let leaf = segs.last().map(|s| s.as_str()).unwrap_or("");
        let leaf_path = Path::new(leaf);
        if is_importable_comic_archive_ext(leaf_path) {
            nested_archives += 1;
        } else if segs.len() == 1 {
            if is_series_cover_filename(leaf) || leaf.eq_ignore_ascii_case("ComicInfo.xml") {
                has_root_cover_or_xml = true;
            }
        } else if is_image_ext(leaf_path) {
            image_subdirs.insert(segs[0].as_str());
        }
    }

    let is_multi = nested_archives >= 1
        || image_subdirs.len() >= 2
        || (image_subdirs.len() == 1 && has_root_cover_or_xml);

    if is_multi {
        let raw_name = single_root.unwrap_or(archive_stem);
        Ok(Some(sanitize_fs_name(&raw_name, "未命名漫画")))
    } else {
        Ok(None)
    }
}

/// Extracts a `.zip` / `.cbz` archive cleanly to `dest_dir` with UTF-8 / GB18030 filename support
/// and strict path-traversal filtering.
fn extract_zip_safe(zip_path: &Path, dest_dir: &Path) -> Result<()> {
    let f = File::open(zip_path)?;
    let mut archive = ZipArchive::new(f)?;
    for i in 0..archive.len() {
        let mut entry = archive.by_index(i)?;
        if entry.is_dir() {
            continue;
        }
        let decoded = decode_zip_entry_name(entry.name_raw());
        let Some(segs) = normalize_archive_segments(&decoded) else {
            continue;
        };
        let mut out_path = dest_dir.to_path_buf();
        for seg in &segs {
            out_path.push(sanitize_fs_name(seg, "_"));
        }
        if let Some(parent) = out_path.parent() {
            fs::create_dir_all(parent)?;
        }
        let mut out = File::create(&out_path)?;
        io::copy(&mut entry, &mut out)?;
    }
    Ok(())
}

/// Prepares ANY imported comic archive (`.cbz`, `.zip`, `.7z`, `.cb7`) for Public Library or Vault import:
/// - Standard single-chapter `.cbz`/`.zip` -> `DirectSingleCbz` (zero overhead)
/// - Single-chapter `.7z`/`.cb7` -> losslessly converted to `RepackedSingleCbz`
/// - Multi-chapter `.zip`/`.cbz`/`.7z`/`.cb7` bundle (with or without top-level series folder,
///   containing nested `.cbz`/`.zip`/`.7z` chapters OR chapter image subfolders + optional `cover.*` / `ComicInfo.xml`)
///   -> normalized into `PreparedSeriesDir` with clean `*.cbz` chapters!
pub fn prepare_imported_comic_archive(archive_path: &Path) -> Result<PreparedComicArchive> {
    if !archive_path.is_file() {
        return Err(anyhow!("漫画压缩包不存在"));
    }

    let archive_stem = archive_path
        .file_stem()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_else(|| "未命名漫画".to_string());

    if is_comic_archive_ext(archive_path) {
        let Some(series_name) = detect_zip_multi_chapter_series_name(archive_path)? else {
            return Ok(PreparedComicArchive::DirectSingleCbz);
        };

        let work = make_work_temp_dir("aio_zip_bundle")?;
        let raw_dir = work.0.join("raw");
        fs::create_dir_all(&raw_dir)?;
        extract_zip_safe(archive_path, &raw_dir)?;

        let (effective_root, peeled_name) = peel_single_wrapper_dir(&raw_dir, &archive_stem);
        let final_name = if !series_name.is_empty() {
            series_name
        } else {
            peeled_name
        };
        let out_series_dir = work.0.join("series").join(&final_name);
        normalize_extracted_series_dir(&effective_root, &out_series_dir)?;

        return Ok(PreparedComicArchive::PreparedSeriesDir {
            series_dir: out_series_dir,
            series_name: final_name,
            _guard: work,
        });
    }

    if is_7z_archive_ext(archive_path) {
        let work = make_work_temp_dir("aio_7z_import")?;
        let raw_dir = work.0.join("raw");
        fs::create_dir_all(&raw_dir)?;
        sevenz_rust2::decompress_file(archive_path, &raw_dir)
            .map_err(|e| anyhow!("解压 7Z 漫画包失败（暂不支持加密密码包）: {}", e))?;

        let (effective_root, series_name) = peel_single_wrapper_dir(&raw_dir, &archive_stem);
        if is_multi_chapter_dir(&effective_root) {
            let out_series_dir = work.0.join("series").join(&series_name);
            normalize_extracted_series_dir(&effective_root, &out_series_dir)?;
            return Ok(PreparedComicArchive::PreparedSeriesDir {
                series_dir: out_series_dir,
                series_name,
                _guard: work,
            });
        } else {
            let safe_stem = sanitize_fs_name(&series_name, "comic");
            let suggested_filename = format!("{}.cbz", safe_stem);
            let out_cbz = work.0.join("single").join(&suggested_filename);
            pack_folder_to_cbz(&effective_root, &out_cbz)?;
            return Ok(PreparedComicArchive::RepackedSingleCbz {
                cbz_path: out_cbz,
                suggested_filename,
                _guard: work,
            });
        }
    }

    Err(anyhow!("不支持的漫画压缩包格式"))
}

/// Helper used by tests and diagnostics to inspect what files live inside a prepared dir.
#[allow(dead_code)]
pub fn count_cbz_chapters(dir: &Path) -> BTreeMap<String, u64> {
    let mut out = BTreeMap::new();
    if let Ok(rd) = fs::read_dir(dir) {
        for ent in rd.flatten() {
            let p = ent.path();
            if p.is_file() && is_comic_archive_ext(&p) {
                let name = ent.file_name().to_string_lossy().to_string();
                let sz = ent.metadata().map(|m| m.len()).unwrap_or(0);
                out.insert(name, sz);
            }
        }
    }
    out
}

/// Copies a Public Library single-file novel or music track directly to `dest_path`,
/// using a temporary sibling file + rename for crash safety.
pub fn export_public_single_file_to_path(source_path: &Path, dest_path: &Path) -> Result<u64> {
    if !source_path.is_file() {
        return Err(anyhow!("未找到源文件: {}", source_path.display()));
    }
    if let Some(parent) = dest_path.parent() {
        fs::create_dir_all(parent)?;
    }
    if let (Ok(src_canon), Ok(dst_canon)) =
        (fs::canonicalize(source_path), fs::canonicalize(dest_path))
    {
        if src_canon == dst_canon {
            return Ok(fs::metadata(dest_path).map(|m| m.len()).unwrap_or(0));
        }
    }
    let tmp = dest_path.with_extension(format!("aio_exp_{}.tmp", now_ms()));
    if let Err(e) = fs::copy(source_path, &tmp) {
        let _ = fs::remove_file(&tmp);
        return Err(e.into());
    }
    if dest_path.exists() {
        let _ = fs::remove_file(dest_path);
    }
    if let Err(e) = fs::rename(&tmp, dest_path) {
        let _ = fs::remove_file(&tmp);
        return Err(e.into());
    }
    Ok(fs::metadata(dest_path).map(|m| m.len()).unwrap_or(0))
}

/// Packages a Public Library comic (multi-chapter directory, image folder, or standalone `.cbz`)
/// into a lossless `ZIP_STORED` `.zip` archive wrapped cleanly inside `<safe_title>/`.
pub fn export_public_comic_to_zip(
    source_path: &Path,
    series_title: &str,
    dest_zip: &Path,
) -> Result<u64> {
    if !source_path.exists() {
        return Err(anyhow!("未找到漫画源路径: {}", source_path.display()));
    }
    if let Some(parent) = dest_zip.parent() {
        fs::create_dir_all(parent)?;
    }
    let folder = sanitize_fs_name(series_title, "未命名漫画");
    let tmp = dest_zip.with_extension(format!("aio_zip_{}.tmp", now_ms()));

    let write_res = (|| -> Result<()> {
        let out_file = File::create(&tmp)?;
        let mut writer = ZipWriter::new(out_file);

        let write_disk_entry =
            |writer: &mut ZipWriter<File>, entry_name: &str, file_path: &Path| -> Result<()> {
                let len = fs::metadata(file_path).map(|m| m.len()).unwrap_or(0);
                let is_xml = file_path
                    .extension()
                    .and_then(|e| e.to_str())
                    .map(|e| e.eq_ignore_ascii_case("xml"))
                    .unwrap_or(false);
                let opts = SimpleFileOptions::default()
                    .compression_method(if is_xml {
                        CompressionMethod::Deflated
                    } else {
                        CompressionMethod::Stored
                    })
                    .large_file(len > 3_500_000_000);
                writer.start_file(entry_name, opts)?;
                let mut src = File::open(file_path)?;
                io::copy(&mut src, writer)?;
                Ok(())
            };

        if source_path.is_file() {
            // Standalone single-chapter `.cbz` / `.zip`
            let file_name = source_path
                .file_name()
                .map(|s| s.to_string_lossy().to_string())
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| format!("{}.cbz", folder));
            write_disk_entry(&mut writer, &format!("{}/{}", folder, file_name), source_path)?;
        } else if source_path.is_dir() {
            // Collect all non-junk files in deterministic natural order
            let mut rel_files: Vec<(String, PathBuf)> = Vec::new();
            for entry in WalkDir::new(source_path)
                .into_iter()
                .filter_entry(|e| {
                    e.depth() == 0 || !is_hidden_or_junk(&e.file_name().to_string_lossy())
                })
                .flatten()
            {
                if !entry.file_type().is_file() {
                    continue;
                }
                let p = entry.path();
                if let (Ok(p_c), Ok(t_c)) = (fs::canonicalize(p), fs::canonicalize(&tmp)) {
                    if p_c == t_c {
                        continue;
                    }
                }
                let rel = p
                    .strip_prefix(source_path)
                    .unwrap_or(p)
                    .to_string_lossy()
                    .replace('\\', "/");
                if rel.is_empty() {
                    continue;
                }
                rel_files.push((rel, p.to_path_buf()));
            }
            if rel_files.is_empty() {
                return Err(anyhow!("该漫画目录下没有可导出的文件"));
            }
            rel_files.sort_by(|a, b| natural_cmp(&a.0, &b.0));
            for (rel, abs) in rel_files {
                write_disk_entry(&mut writer, &format!("{}/{}", folder, rel), &abs)?;
            }
        } else {
            return Err(anyhow!("不支持的漫画源类型"));
        }

        writer.finish()?;
        Ok(())
    })();

    if let Err(e) = write_res {
        let _ = fs::remove_file(&tmp);
        return Err(e);
    }

    if dest_zip.exists() {
        let _ = fs::remove_file(dest_zip);
    }
    fs::rename(&tmp, dest_zip)?;
    Ok(fs::metadata(dest_zip).map(|m| m.len()).unwrap_or(0))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::core::{comic, importer, vault};

    const TINY_PNG: &[u8] = &[
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44,
        0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x00, 0x00, 0x00, 0x90,
        0x77, 0x53, 0xDE,
    ];

    fn write_tiny_cbz(path: &Path, page_count: usize) {
        if let Some(p) = path.parent() {
            fs::create_dir_all(p).unwrap();
        }
        let f = File::create(path).unwrap();
        let mut z = ZipWriter::new(f);
        let opt = SimpleFileOptions::default().compression_method(CompressionMethod::Stored);
        for i in 1..=page_count {
            z.start_file(format!("{:03}.png", i), opt).unwrap();
            z.write_all(TINY_PNG).unwrap();
        }
        z.finish().unwrap();
    }

    #[test]
    fn zip_bundle_with_wrapper_folder_and_cover_only_imports_cleanly_to_public_library() {
        let base = std::env::temp_dir().join(format!("aio_zip_bundle_test_{}", now_ms()));
        let lib = base.join("Library");
        fs::create_dir_all(lib.join("Comics")).unwrap();

        // Build `蓝溪测试.zip` containing `蓝溪测试/cover.png` + `蓝溪测试/001/01.png,02.png` + `蓝溪测试/002/01.png` (NO ComicInfo.xml!)
        let zip_path = base.join("蓝溪测试.zip");
        {
            let f = File::create(&zip_path).unwrap();
            let mut z = ZipWriter::new(f);
            let opt = SimpleFileOptions::default().compression_method(CompressionMethod::Stored);
            z.start_file("蓝溪测试/cover.png", opt).unwrap();
            z.write_all(TINY_PNG).unwrap();
            z.start_file("蓝溪测试/001/01.png", opt).unwrap();
            z.write_all(TINY_PNG).unwrap();
            z.start_file("蓝溪测试/001/02.png", opt).unwrap();
            z.write_all(TINY_PNG).unwrap();
            z.start_file("蓝溪测试/002/01.png", opt).unwrap();
            z.write_all(TINY_PNG).unwrap();
            z.finish().unwrap();
        }

        let summary = importer::import_dropped(
            &lib.to_string_lossy(),
            &[zip_path.to_string_lossy().to_string()],
            false,
        )
        .unwrap();
        assert_eq!(summary.imported_comics, 1);

        let scanned = comic::scan_comics_dir(&lib, &lib.join("Comics"));
        assert_eq!(scanned.len(), 1);
        assert_eq!(scanned[0].title, "蓝溪测试");
        assert_eq!(scanned[0].volumes.len(), 2);
        assert_eq!(scanned[0].volumes[0].kind, "cbz");
        assert_eq!(scanned[0].volumes[0].page_count, 2);
        assert_eq!(scanned[0].volumes[1].page_count, 1);
        assert_eq!(scanned[0].cover_volume_kind, "file");
        assert!(scanned[0].cover_volume_path.ends_with("cover.png"));

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn sevenz_multi_chapter_and_single_chapter_import_cleanly_to_public_and_vault() {
        let base = std::env::temp_dir().join(format!("aio_7z_bundle_test_{}", now_ms()));
        let lib = base.join("Library");
        fs::create_dir_all(lib.join("Comics")).unwrap();

        // 1. Multi-chapter .7z with same-name folder containing nested .cbz + image chapter folder + cover.png (NO ComicInfo.xml!)
        let src_multi = base.join("src_multi").join("星海漫游");
        fs::create_dir_all(src_multi.join("002 - 第二话")).unwrap();
        fs::write(src_multi.join("cover.png"), TINY_PNG).unwrap();
        write_tiny_cbz(&src_multi.join("001 - 第一话.cbz"), 2);
        fs::write(src_multi.join("002 - 第二话").join("001.png"), TINY_PNG).unwrap();
        fs::write(src_multi.join("002 - 第二话").join("002.png"), TINY_PNG).unwrap();
        fs::write(src_multi.join("002 - 第二话").join("003.png"), TINY_PNG).unwrap();

        let multi_7z = base.join("星海漫游.7z");
        sevenz_rust2::compress_to_path(&base.join("src_multi"), &multi_7z).unwrap();

        // 2. Single-chapter .7z (flat images at root, no folder)
        let src_single = base.join("src_single");
        fs::create_dir_all(&src_single).unwrap();
        fs::write(src_single.join("001.png"), TINY_PNG).unwrap();
        fs::write(src_single.join("002.png"), TINY_PNG).unwrap();
        let single_7z = base.join("短篇测试.7z");
        sevenz_rust2::compress_to_path(&src_single, &single_7z).unwrap();

        // Import BOTH .7z archives into Public Library
        let summary = importer::import_dropped(
            &lib.to_string_lossy(),
            &[
                multi_7z.to_string_lossy().to_string(),
                single_7z.to_string_lossy().to_string(),
            ],
            false,
        )
        .unwrap();
        assert_eq!(summary.imported_comics, 2);

        let scanned = comic::scan_comics_dir(&lib, &lib.join("Comics"));
        assert_eq!(scanned.len(), 2);
        let multi = scanned.iter().find(|c| c.title == "星海漫游").unwrap();
        assert_eq!(multi.volumes.len(), 2);
        assert_eq!(multi.volumes[0].page_count, 2);
        assert_eq!(multi.volumes[1].page_count, 3);
        assert_eq!(multi.cover_volume_kind, "file");

        let single = scanned.iter().find(|c| c.title == "短篇测试").unwrap();
        assert_eq!(single.volumes.len(), 1);
        assert_eq!(single.volumes[0].kind, "cbz");
        assert_eq!(single.volumes[0].page_count, 2);

        // Also verify importing multi-chapter .7z straight into Encrypted Vault works!
        let _vault_guard = vault::test_vault_lock_for_external();
        let vault_lib = base.join("VaultLib");
        fs::create_dir_all(&vault_lib).unwrap();
        let _ = vault::setup_vault(&vault_lib, "testPass123").unwrap();
        let v_sum = vault::import_paths_to_vault(
            &[
                multi_7z.to_string_lossy().to_string(),
                single_7z.to_string_lossy().to_string(),
            ],
            false,
        )
        .unwrap();
        assert_eq!(v_sum.imported_comics, 2);
        let v_scan = vault::scan_vault_library().unwrap();
        assert_eq!(v_scan.comics.len(), 2);
        let v_multi = v_scan.comics.iter().find(|c| c.title == "星海漫游").unwrap();
        assert_eq!(v_multi.volumes.len(), 2);
        assert_eq!(v_multi.cover_volume_kind, "file");

        // Verify Vault comic exports directly to a lossless `.zip` that re-imports cleanly into Public Library!
        let exported_vault_zip = base.join("exported_vault_星海漫游.zip");
        let zsize = vault::export_vault_comic_to_zip(&v_multi.id, &exported_vault_zip).unwrap();
        assert!(zsize > 0 && exported_vault_zip.is_file());
        // Verify public export of multi-chapter comic `.zip` also roundtrips cleanly!
        let exported_pub_zip = base.join("exported_pub_星海漫游.zip");
        let psize = export_public_comic_to_zip(
            &lib.join("Comics").join("星海漫游"),
            "星海漫游",
            &exported_pub_zip,
        )
        .unwrap();
        assert!(psize > 0 && exported_pub_zip.is_file());

        // Verify single-file novel/music export directly from Vault (zero touch on Public Library)
        let txt_src = base.join("密档笔记.txt");
        fs::write(&txt_src, "第一章 起点\n秘密内容正文。").unwrap();
        let _ = vault::import_paths_to_vault(&[txt_src.to_string_lossy().to_string()], false).unwrap();
        let v_scan2 = vault::scan_vault_library().unwrap();
        let v_novel = &v_scan2.novels[0];
        let exported_novel = base.join("exported_密档笔记.txt");
        let nsize = vault::export_vault_single_file_to_path("novel", &v_novel.id, &exported_novel).unwrap();
        assert!(nsize > 0);
        assert_eq!(fs::read_to_string(&exported_novel).unwrap(), "第一章 起点\n秘密内容正文。");

        // Re-import the Vault-exported comic zip into a fresh clean library to verify 100% lossless roundtrip!
        let lib2 = base.join("Library2");
        fs::create_dir_all(lib2.join("Comics")).unwrap();
        let re_sum = importer::import_dropped(
            &lib2.to_string_lossy(),
            &[exported_vault_zip.to_string_lossy().to_string()],
            false,
        )
        .unwrap();
        assert_eq!(re_sum.imported_comics, 1);
        let re_scan = comic::scan_comics_dir(&lib2, &lib2.join("Comics"));
        assert_eq!(re_scan.len(), 1);
        assert_eq!(re_scan[0].title, "星海漫游");
        assert_eq!(re_scan[0].volumes.len(), 2);
        assert_eq!(re_scan[0].cover_volume_kind, "file");

        vault::lock_vault();

        let _ = fs::remove_dir_all(&base);
    }
}

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LibraryScanResult {
    pub root_path: String,
    pub has_sentinel: bool,
    pub tracks: Vec<MusicTrack>,
    pub novels: Vec<NovelItem>,
    pub comics: Vec<ComicSeries>,
    pub scanned_at_ms: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MusicTrack {
    pub id: String,
    pub rel_path: String,
    pub abs_path: String,
    pub folder: String,
    pub title: String,
    pub artist: String,
    pub album: String,
    pub track_number: Option<u32>,
    pub duration_ms: u64,
    pub size_bytes: u64,
    pub modified_ms: i64,
    pub has_embedded_cover: bool,
    pub folder_cover_path: Option<String>,
    pub lrc_path: Option<String>,
    pub format: String,
    pub sample_rate: Option<u32>,
    pub bit_depth: Option<u8>,
    pub bitrate_kbps: Option<u32>,
    pub channels: Option<u8>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LrcLine {
    pub time_ms: u64,
    pub text: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct NovelItem {
    pub id: String,
    pub rel_path: String,
    pub abs_path: String,
    pub folder: String,
    pub title: String,
    pub author: String,
    pub format: String,
    pub cover_path: Option<String>,
    pub has_embedded_cover: bool,
    pub size_bytes: u64,
    pub modified_ms: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct NovelChapterMeta {
    pub index: u32,
    pub title: String,
    pub char_count: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct NovelTocResult {
    pub title: String,
    pub author: String,
    pub description: String,
    pub tags: Vec<String>,
    pub total_chars: u64,
    pub chapters: Vec<NovelChapterMeta>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct NovelContentBlock {
    /// "text" | "image" | "heading" | "divider" | "quote"
    pub kind: String,
    /// Paragraph text, or resolved image ref (EPUB zip href / MD data URI / MD relative path)
    pub value: String,
    /// Optional image alt caption
    pub alt: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct NovelChapterContent {
    pub index: u32,
    pub title: String,
    pub paragraphs: Vec<String>,
    pub blocks: Vec<NovelContentBlock>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct NovelSearchMatch {
    pub chapter_index: u32,
    pub chapter_title: String,
    pub paragraph_index: u32,
    pub snippet: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ComicSeries {
    pub id: String,
    pub title: String,
    pub author: String,
    pub description: String,
    pub tags: Vec<String>,
    pub manga_rtl_hint: bool,
    pub webtoon_hint: bool,
    pub folder: String,
    pub rel_path: String,
    pub cover_volume_path: String,
    pub cover_volume_kind: String,
    pub volumes: Vec<ComicVolume>,
    pub total_pages_hint: u32,
    pub modified_ms: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ComicVolume {
    pub id: String,
    pub title: String,
    pub rel_path: String,
    pub abs_path: String,
    pub kind: String,
    pub page_count: u32,
    pub size_bytes: u64,
    pub modified_ms: i64,
    pub number_sort: Option<f64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ComicPageInfo {
    pub index: u32,
    pub name: String,
    pub width: u32,
    pub height: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DropPreviewItem {
    pub source_path: String,
    pub display_name: String,
    pub category: String,
    pub is_dir: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DropInspectResult {
    pub music_count: u32,
    pub novel_count: u32,
    pub comic_count: u32,
    pub ignored_count: u32,
    pub is_library_root_candidate: bool,
    pub items: Vec<DropPreviewItem>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DropImportSummary {
    pub imported_music: u32,
    pub imported_novels: u32,
    pub imported_comics: u32,
    pub skipped: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TrashItemInfo {
    pub trash_name: String,
    pub display_name: String,
    pub original_rel_path: String,
    pub size_bytes: u64,
    pub deleted_at_ms: i64,
    pub is_dir: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AudioSpectrumData {
    pub bands: u32,
    pub frame_ms: u32,
    pub frame_count: u32,
    pub frames: Vec<u8>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EpubPreviewChapter {
    pub index: u32,
    pub title: String,
    pub char_count: u32,
    pub paragraph_count: u32,
    pub excerpt: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EpubOrganizePreview {
    pub source_path: String,
    pub detected_encoding: String,
    pub is_markdown: bool,
    pub total_chars: u64,
    pub inferred_title: String,
    pub inferred_author: String,
    pub inferred_description: String,
    pub inferred_tags: Vec<String>,
    pub inferred_cover_path: Option<String>,
    pub cover_preview_bytes: Option<Vec<u8>>,
    pub regex_error: Option<String>,
    pub chapters: Vec<EpubPreviewChapter>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ChapterTitleOverride {
    pub index: u32,
    pub title: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EpubBuildRequest {
    pub source_path: String,
    pub rule_preset: String,
    pub custom_regex: Option<String>,
    pub max_heading_len: u32,
    pub strip_indent: bool,
    pub title: String,
    pub author: String,
    pub description: String,
    pub tags: Vec<String>,
    pub language: String,
    pub cover_path: Option<String>,
    pub cover_bytes: Option<Vec<u8>>,
    pub cover_ext: Option<String>,
    pub excluded_chapter_indices: Vec<u32>,
    pub chapter_title_overrides: Vec<ChapterTitleOverride>,
    /// "library" | "vault" | "export" | "library_and_export" | "vault_and_export"
    pub output_mode: String,
    pub library_root: String,
    pub export_dir: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EpubBuildResult {
    pub output_paths: Vec<String>,
    pub chapter_count: u32,
    pub total_chars: u64,
    pub size_bytes: u64,
    pub imported_to_vault: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PastedNovelChapter {
    pub title: String,
    pub body: String,
    pub char_count: u32,
    pub paragraph_count: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PastedNovelParseResult {
    pub inferred_title: String,
    pub inferred_author: String,
    pub inferred_description: String,
    pub inferred_tags: Vec<String>,
    pub regex_error: Option<String>,
    pub chapters: Vec<PastedNovelChapter>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ExistingEpubChapter {
    pub source_index: u32,
    pub title: String,
    pub body: String,
    pub char_count: u32,
    pub paragraph_count: u32,
    pub has_images: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ExistingEpubInspectResult {
    pub source_path: String,
    pub title: String,
    pub author: String,
    pub description: String,
    pub tags: Vec<String>,
    pub has_cover: bool,
    pub cover_preview_bytes: Option<Vec<u8>>,
    pub total_chars: u64,
    pub chapters: Vec<ExistingEpubChapter>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ManualEpubChapterInput {
    pub title: String,
    pub body: String,
    pub source_epub_chapter_index: Option<u32>,
    pub body_modified: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EpubChaptersBuildRequest {
    pub title: String,
    pub author: String,
    pub description: String,
    pub tags: Vec<String>,
    pub language: String,
    pub strip_indent: bool,
    pub source_epub_path: Option<String>,
    pub keep_source_cover: bool,
    pub cover_path: Option<String>,
    pub cover_bytes: Option<Vec<u8>>,
    pub cover_ext: Option<String>,
    pub chapters: Vec<ManualEpubChapterInput>,
    /// "library" | "vault" | "export" | "library_and_export" | "vault_and_export" | "overwrite" | "overwrite_and_export"
    pub output_mode: String,
    pub library_root: String,
    pub export_dir: Option<String>,
    pub overwrite_target_path: Option<String>,
    pub overwrite_vault_novel_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ComicOrganizeChapter {
    pub id: String,
    /// "dir" | "cbz_file" | "7z_file" | "zip_entry_dir" | "zip_nested_archive" | "7z_entry_dir" | "7z_nested_archive"
    pub source_kind: String,
    pub source_path: String,
    pub inner_path: String,
    pub title: String,
    pub number_label: String,
    pub page_count: u32,
    pub formats_summary: String,
    pub size_bytes: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ComicOrganizePreview {
    pub source_paths: Vec<String>,
    pub inferred_title: String,
    pub inferred_author: String,
    pub inferred_description: String,
    pub inferred_tags: Vec<String>,
    pub inferred_manga_rtl: bool,
    pub inferred_webtoon: bool,
    pub detected_cover_path: Option<String>,
    pub detected_cover_label: String,
    pub cover_preview_bytes: Option<Vec<u8>>,
    pub total_pages: u32,
    pub total_size_bytes: u64,
    pub chapters: Vec<ComicOrganizeChapter>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ComicChapterBuildSpec {
    pub source_kind: String,
    pub source_path: String,
    pub inner_path: String,
    pub title: String,
    pub number_label: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ComicBuildRequest {
    pub series_title: String,
    pub author: String,
    pub description: String,
    pub tags: Vec<String>,
    pub manga_rtl: bool,
    pub webtoon: bool,
    pub auto_prefix_number: bool,
    pub cover_path: Option<String>,
    pub cover_bytes: Option<Vec<u8>>,
    pub cover_ext: Option<String>,
    pub use_first_page_as_cover: bool,
    pub chapters: Vec<ComicChapterBuildSpec>,
    /// "library" | "vault" | "export" | "library_and_export" | "vault_and_export" | "overwrite" | "overwrite_and_export"
    pub output_mode: String,
    pub library_root: String,
    pub export_dir: Option<String>,
    pub overwrite_series_dir: Option<String>,
    pub overwrite_vault_series_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ComicBuildResult {
    pub output_paths: Vec<String>,
    pub chapter_count: u32,
    pub total_pages: u32,
    pub total_size_bytes: u64,
    pub imported_to_vault: bool,
}



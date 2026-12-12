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



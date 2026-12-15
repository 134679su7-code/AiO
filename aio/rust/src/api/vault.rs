use crate::api::models::{DropImportSummary, LibraryScanResult};
use crate::core::vault;
use anyhow::Result;
use std::path::Path;

pub fn vault_is_configured(root_path: String) -> bool {
    vault::is_configured(Path::new(&root_path))
}

pub fn vault_is_unlocked() -> bool {
    vault::is_unlocked()
}

/// Initializes a brand-new encrypted local vault and returns the 32-byte `DataKey`
/// so the OS layer can seal it into Windows DPAPI / Android Keystore while unlocked.
pub fn vault_setup(root_path: String, passphrase: String) -> Result<Vec<u8>> {
    vault::setup_vault(Path::new(&root_path), &passphrase)
}

/// Attempts passphrase unlock; returns `Some(data_key)` on match or `None` on wrong password.
pub fn vault_unlock_with_passphrase(
    root_path: String,
    passphrase: String,
) -> Result<Option<Vec<u8>>> {
    vault::unlock_with_passphrase(Path::new(&root_path), &passphrase)
}

/// Restores an unlocked session after OS process restart using the DPAPI/Keystore-unsealed 32-byte key.
pub fn vault_unlock_with_raw_key(root_path: String, raw_key: Vec<u8>) -> Result<bool> {
    vault::unlock_with_raw_key(Path::new(&root_path), &raw_key)
}

pub fn vault_change_passphrase(
    root_path: String,
    old_passphrase: String,
    new_passphrase: String,
) -> Result<bool> {
    vault::change_passphrase(Path::new(&root_path), &old_passphrase, &new_passphrase)
}

pub fn vault_lock() -> bool {
    vault::lock_vault()
}

pub fn vault_drain_sealed_inbox() -> Result<u32> {
    vault::drain_sealed_inbox()
}

pub fn vault_destroy(root_path: String, passphrase: String) -> Result<bool> {
    vault::destroy_vault(Path::new(&root_path), &passphrase)
}

pub fn vault_scan_library() -> Result<LibraryScanResult> {
    vault::scan_vault_library()
}

pub fn vault_read_state_json() -> Result<String> {
    vault::read_vault_state_json()
}

pub fn vault_write_state_json(json_str: String) -> Result<bool> {
    vault::write_vault_state_json(&json_str)
}

pub fn vault_import_paths(paths: Vec<String>, move_files: bool) -> Result<DropImportSummary> {
    vault::import_paths_to_vault(&paths, move_files)
}

pub fn vault_delete_item(category: String, item_id: String) -> Result<bool> {
    vault::delete_vault_item(&category, &item_id)
}

pub fn vault_export_item_to_public(
    category: String,
    item_id: String,
    remove_from_vault: bool,
) -> Result<String> {
    vault::export_vault_item_to_public(&category, &item_id, remove_from_vault)
}

pub fn vault_get_stream_url(blob_uri: String, ext_hint: String) -> Result<String> {
    vault::get_stream_url(&blob_uri, &ext_hint)
}

pub fn vault_materialize_temp_pdf(blob_uri: String) -> Result<String> {
    vault::materialize_temp_pdf(&blob_uri)
}

#[allow(clippy::too_many_arguments)]
pub fn vault_update_comic_metadata(
    series_id: String,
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
    vault::update_vault_comic_metadata(
        &series_id,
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

#[allow(clippy::too_many_arguments)]
pub fn vault_update_epub_metadata(
    novel_id: String,
    title: String,
    author: String,
    description: String,
    tags: Vec<String>,
    cover_bytes: Option<Vec<u8>>,
    cover_ext: Option<String>,
) -> Result<bool> {
    vault::update_vault_epub_metadata(
        &novel_id,
        title,
        author,
        description,
        tags,
        cover_bytes,
        cover_ext,
    )
}

#[allow(clippy::too_many_arguments)]
pub fn vault_update_music_metadata(
    track_id: String,
    title: String,
    artist: String,
    album: String,
    track_number: Option<u32>,
    cover_bytes: Option<Vec<u8>>,
    clear_cover: bool,
    lyrics_text: Option<String>,
) -> Result<bool> {
    vault::update_vault_music_metadata(
        &track_id,
        title,
        artist,
        album,
        track_number,
        cover_bytes,
        clear_cover,
        lyrics_text,
    )
}

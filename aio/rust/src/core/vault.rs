use crate::api::models::{
    ComicSeries, ComicVolume, DropImportSummary, LibraryScanResult, MusicTrack, NovelItem,
};
use crate::core::comic_pack::{prepare_imported_comic_archive, PreparedComicArchive};
use crate::core::util::{
    atomic_write_bytes, detect_image_format, is_audio_ext, is_hidden_or_junk, is_image_ext,
    is_importable_comic_archive_ext, is_novel_ext, natural_cmp, now_ms,
};
use crate::core::{comic, music, novel};
use anyhow::{anyhow, Result};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine as _};
use chacha20poly1305::{
    aead::{Aead, KeyInit, Payload},
    XChaCha20Poly1305, XNonce,
};
use rand::RngCore;
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::{Cursor, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use tokio::runtime::Runtime;
use tokio::sync::watch;
use walkdir::WalkDir;
use x25519_dalek::{PublicKey, StaticSecret};
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipArchive, ZipWriter};

pub const VAULT_DIR_NAME: &str = ".aio_vault";
pub const VAULT_URI_PREFIX: &str = "aiov://";

const AIOV_MAGIC: &[u8; 4] = b"AIOV";
const AIOV_VERSION: u8 = 1;
const AIOV_HEADER_LEN: usize = 32;
const AIOV_DEFAULT_CHUNK: usize = 64 * 1024;
const AIOV_TAG_LEN: usize = 16;

// Memory-hard Balloon-BLAKE3 KDF parameters (4 MB RAM × 3 full random-access passes in prod;
// lightweight 64 KB under `cargo test` so debug test suites run instantaneously).
#[cfg(not(test))]
const KDF_BLOCKS: usize = 131_072; // 131072 * 32 = 4 MiB
#[cfg(test)]
const KDF_BLOCKS: usize = 2_048;
const KDF_ROUNDS: usize = 3;

pub fn is_vault_uri(path: &str) -> bool {
    path.starts_with(VAULT_URI_PREFIX)
}

pub fn parse_vault_blob_id(uri: &str) -> Option<&str> {
    let rest = uri.strip_prefix(VAULT_URI_PREFIX)?;
    let id = rest.split(['/', '?']).next()?;
    if id.is_empty()
        || !id
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-')
    {
        return None;
    }
    Some(id)
}

fn vault_dir(library_root: &Path) -> PathBuf {
    library_root.join(VAULT_DIR_NAME)
}

fn vault_meta_path(library_root: &Path) -> PathBuf {
    vault_dir(library_root).join("vault_meta.json")
}

fn vault_index_path(library_root: &Path) -> PathBuf {
    vault_dir(library_root).join("index.aiov")
}

fn vault_state_path(library_root: &Path) -> PathBuf {
    vault_dir(library_root).join("state.aiov")
}

fn vault_blobs_dir(library_root: &Path) -> PathBuf {
    vault_dir(library_root).join("blobs")
}

fn vault_inbox_sealed_dir(library_root: &Path) -> PathBuf {
    vault_dir(library_root).join("inbox_sealed")
}

fn vault_blob_path(library_root: &Path, blob_id: &str) -> PathBuf {
    vault_blobs_dir(library_root).join(format!("{}.aiov", blob_id))
}

fn generate_blob_id() -> String {
    let mut b = [0u8; 16];
    rand::thread_rng().fill_bytes(&mut b);
    b.iter().map(|x| format!("{:02x}", x)).collect()
}

// ─────────────────────────────────────────────────────────────────────────────
// Memory-Hard Balloon-BLAKE3 KDF + Key Wrapping + Chunked XChaCha20-Poly1305
// ─────────────────────────────────────────────────────────────────────────────

fn derive_kek(passphrase: &str, salt: &[u8; 32], blocks: usize, rounds: usize) -> [u8; 32] {
    let n = blocks.max(1024);
    let mut buf: Vec<[u8; 32]> = vec![[0u8; 32]; n];

    // Step 1: Expand sequentially into memory buffer
    {
        let mut h = blake3::Hasher::new();
        h.update(b"aio-vault-balloon-v1-init");
        h.update(salt);
        h.update(passphrase.as_bytes());
        buf[0] = *h.finalize().as_bytes();
    }
    for i in 1..n {
        let mut h = blake3::Hasher::new();
        h.update(&(i as u64).to_le_bytes());
        h.update(&buf[i - 1]);
        buf[i] = *h.finalize().as_bytes();
    }

    // Step 2: Pseudo-random mixing across buffer (memory-hard)
    for r in 0..rounds.max(1) {
        for i in 0..n {
            let prev = if i == 0 { buf[n - 1] } else { buf[i - 1] };
            let mut h = blake3::Hasher::new();
            h.update(&(r as u32).to_le_bytes());
            h.update(&(i as u64).to_le_bytes());
            h.update(&prev);
            h.update(&buf[i]);
            for c in 0u32..3 {
                let mut ih = blake3::Hasher::new();
                ih.update(salt);
                ih.update(&(r as u32).to_le_bytes());
                ih.update(&(i as u64).to_le_bytes());
                ih.update(&c.to_le_bytes());
                let digest = ih.finalize();
                let b = digest.as_bytes();
                let idx = u64::from_le_bytes([b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7]])
                    as usize
                    % n;
                h.update(&buf[idx]);
            }
            buf[i] = *h.finalize().as_bytes();
        }
    }

    // Step 3: Domain-separated KEK extraction
    blake3::derive_key("aio-vault-v1-kek", &buf[n - 1])
}

fn compute_verify_tag(kek: &[u8; 32]) -> [u8; 32] {
    blake3::derive_key("aio-vault-v1-verify", kek)
}

fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (&x, &y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

fn wrap_data_key(kek: &[u8; 32], data_key: &[u8; 32]) -> Result<String> {
    let cipher = XChaCha20Poly1305::new(kek.into());
    let mut nonce = [0u8; 24];
    rand::thread_rng().fill_bytes(&mut nonce);
    let ct = cipher
        .encrypt(
            XNonce::from_slice(&nonce),
            Payload {
                msg: data_key,
                aad: b"aio-vault-v1-wrap",
            },
        )
        .map_err(|_| anyhow!("密钥封装失败"))?;
    let mut out = Vec::with_capacity(24 + ct.len());
    out.extend_from_slice(&nonce);
    out.extend_from_slice(&ct);
    Ok(URL_SAFE_NO_PAD.encode(out))
}

fn unwrap_data_key(kek: &[u8; 32], wrapped_b64: &str) -> Result<[u8; 32]> {
    let raw = URL_SAFE_NO_PAD
        .decode(wrapped_b64.trim())
        .map_err(|_| anyhow!("密钥密文无效"))?;
    if raw.len() < 24 + 32 + 16 {
        return Err(anyhow!("密钥密文长度异常"));
    }
    let cipher = XChaCha20Poly1305::new(kek.into());
    let pt = cipher
        .decrypt(
            XNonce::from_slice(&raw[..24]),
            Payload {
                msg: &raw[24..],
                aad: b"aio-vault-v1-wrap",
            },
        )
        .map_err(|_| anyhow!("密码错误或密钥损坏"))?;
    if pt.len() != 32 {
        return Err(anyhow!("解封密钥长度异常"));
    }
    let mut out = [0u8; 32];
    out.copy_from_slice(&pt);
    Ok(out)
}

fn make_chunk_nonce(file_salt: &[u8; 12], chunk_idx: u64) -> [u8; 24] {
    let mut n = [0u8; 24];
    n[0..12].copy_from_slice(file_salt);
    n[12..20].copy_from_slice(&chunk_idx.to_le_bytes());
    n[20..24].copy_from_slice(AIOV_MAGIC);
    n
}

fn make_chunk_aad(file_salt: &[u8; 12], chunk_idx: u64, is_final: bool) -> [u8; 21] {
    let mut aad = [0u8; 21];
    aad[0..12].copy_from_slice(file_salt);
    aad[12..20].copy_from_slice(&chunk_idx.to_le_bytes());
    aad[20] = if is_final { 1 } else { 0 };
    aad
}

fn encrypt_reader_to_blob<R: Read>(
    mut reader: R,
    plaintext_len: u64,
    dest: &Path,
    data_key: &[u8; 32],
) -> Result<u64> {
    if let Some(parent) = dest.parent() {
        fs::create_dir_all(parent)?;
    }
    let cipher = XChaCha20Poly1305::new(data_key.into());
    let mut file_salt = [0u8; 12];
    rand::thread_rng().fill_bytes(&mut file_salt);

    let tmp = dest.with_extension(format!("aiov_tmp_{}", now_ms()));
    let mut out = File::create(&tmp)?;

    // 32-byte header
    let mut header = [0u8; AIOV_HEADER_LEN];
    header[0..4].copy_from_slice(AIOV_MAGIC);
    header[4] = AIOV_VERSION;
    header[8..12].copy_from_slice(&(AIOV_DEFAULT_CHUNK as u32).to_le_bytes());
    header[12..20].copy_from_slice(&plaintext_len.to_le_bytes());
    header[20..32].copy_from_slice(&file_salt);
    out.write_all(&header)?;

    let mut remaining = plaintext_len;
    let mut chunk_idx = 0u64;
    let mut buf = vec![0u8; AIOV_DEFAULT_CHUNK];

    if plaintext_len == 0 {
        let nonce = make_chunk_nonce(&file_salt, 0);
        let aad = make_chunk_aad(&file_salt, 0, true);
        let ct = cipher
            .encrypt(
                XNonce::from_slice(&nonce),
                Payload {
                    msg: &[],
                    aad: &aad,
                },
            )
            .map_err(|_| anyhow!("加密空数据失败"))?;
        out.write_all(&ct)?;
    } else {
        while remaining > 0 {
            let want = (remaining as usize).min(AIOV_DEFAULT_CHUNK);
            let mut got = 0usize;
            while got < want {
                let n = reader.read(&mut buf[got..want])?;
                if n == 0 {
                    return Err(anyhow!("源文件提前结束"));
                }
                got += n;
            }
            remaining -= got as u64;
            let is_final = remaining == 0;
            let nonce = make_chunk_nonce(&file_salt, chunk_idx);
            let aad = make_chunk_aad(&file_salt, chunk_idx, is_final);
            let ct = cipher
                .encrypt(
                    XNonce::from_slice(&nonce),
                    Payload {
                        msg: &buf[..got],
                        aad: &aad,
                    },
                )
                .map_err(|_| anyhow!("分块加密失败"))?;
            out.write_all(&ct)?;
            chunk_idx += 1;
        }
    }

    out.flush()?;
    drop(out);
    crate::core::util::atomic_replace_file(&tmp, dest)?;
    Ok(plaintext_len)
}

fn encrypt_bytes_to_blob(bytes: &[u8], dest: &Path, data_key: &[u8; 32]) -> Result<u64> {
    encrypt_reader_to_blob(Cursor::new(bytes), bytes.len() as u64, dest, data_key)
}

fn encrypt_file_to_blob(src: &Path, dest: &Path, data_key: &[u8; 32]) -> Result<u64> {
    let meta = fs::metadata(src)?;
    let len = meta.len();
    let f = File::open(src)?;
    encrypt_reader_to_blob(f, len, dest, data_key)
}

struct AiovHeader {
    chunk_size: usize,
    plaintext_len: u64,
    file_salt: [u8; 12],
}

fn read_aiov_header(f: &mut File) -> Result<AiovHeader> {
    let mut header = [0u8; AIOV_HEADER_LEN];
    f.read_exact(&mut header)?;
    if &header[0..4] != AIOV_MAGIC || header[4] != AIOV_VERSION {
        return Err(anyhow!("无效的保险柜加密文件头"));
    }
    let chunk_size = u32::from_le_bytes([header[8], header[9], header[10], header[11]]) as usize;
    if chunk_size < 1024 || chunk_size > 16 * 1024 * 1024 {
        return Err(anyhow!("保险柜分块大小异常"));
    }
    let plaintext_len = u64::from_le_bytes([
        header[12], header[13], header[14], header[15], header[16], header[17], header[18],
        header[19],
    ]);
    let mut file_salt = [0u8; 12];
    file_salt.copy_from_slice(&header[20..32]);
    Ok(AiovHeader {
        chunk_size,
        plaintext_len,
        file_salt,
    })
}

fn decrypt_blob_all(blob_path: &Path, data_key: &[u8; 32]) -> Result<Vec<u8>> {
    let mut f = File::open(blob_path)?;
    let hdr = read_aiov_header(&mut f)?;
    let cipher = XChaCha20Poly1305::new(data_key.into());

    if hdr.plaintext_len == 0 {
        let mut ct = [0u8; AIOV_TAG_LEN];
        f.read_exact(&mut ct)?;
        let nonce = make_chunk_nonce(&hdr.file_salt, 0);
        let aad = make_chunk_aad(&hdr.file_salt, 0, true);
        let pt = cipher
            .decrypt(XNonce::from_slice(&nonce), Payload { msg: &ct, aad: &aad })
            .map_err(|_| anyhow!("保险柜解密校验失败"))?;
        return Ok(pt);
    }

    let total_chunks = hdr.plaintext_len.div_ceil(hdr.chunk_size as u64);
    let mut out = Vec::with_capacity(hdr.plaintext_len as usize);
    let mut ct_buf = vec![0u8; hdr.chunk_size + AIOV_TAG_LEN];

    for chunk_idx in 0..total_chunks {
        let is_final = chunk_idx + 1 == total_chunks;
        let pt_len = if is_final {
            let rem = (hdr.plaintext_len % (hdr.chunk_size as u64)) as usize;
            if rem == 0 {
                hdr.chunk_size
            } else {
                rem
            }
        } else {
            hdr.chunk_size
        };
        let ct_len = pt_len + AIOV_TAG_LEN;
        f.read_exact(&mut ct_buf[..ct_len])?;
        let nonce = make_chunk_nonce(&hdr.file_salt, chunk_idx);
        let aad = make_chunk_aad(&hdr.file_salt, chunk_idx, is_final);
        let pt = cipher
            .decrypt(
                XNonce::from_slice(&nonce),
                Payload {
                    msg: &ct_buf[..ct_len],
                    aad: &aad,
                },
            )
            .map_err(|_| anyhow!("保险柜数据块解密失败或文件已损坏"))?;
        out.extend_from_slice(&pt);
    }

    Ok(out)
}

/// O(1) random-access range decryption for instant seeking in encrypted FLAC / MP3 / WAV streams.
fn decrypt_blob_range(
    blob_path: &Path,
    data_key: &[u8; 32],
    start: u64,
    end_inclusive: u64,
) -> Result<(u64, Vec<u8>)> {
    let mut f = File::open(blob_path)?;
    let hdr = read_aiov_header(&mut f)?;
    if hdr.plaintext_len == 0 {
        return Ok((0, Vec::new()));
    }
    if start >= hdr.plaintext_len {
        return Ok((hdr.plaintext_len, Vec::new()));
    }
    let clamped_end = end_inclusive.min(hdr.plaintext_len - 1);
    if clamped_end < start {
        return Ok((hdr.plaintext_len, Vec::new()));
    }

    let cs = hdr.chunk_size as u64;
    let total_chunks = hdr.plaintext_len.div_ceil(cs);
    let first_chunk = start / cs;
    let last_chunk = clamped_end / cs;
    let enc_chunk_stride = cs + AIOV_TAG_LEN as u64;

    f.seek(SeekFrom::Start(
        AIOV_HEADER_LEN as u64 + first_chunk * enc_chunk_stride,
    ))?;

    let cipher = XChaCha20Poly1305::new(data_key.into());
    let mut out = Vec::with_capacity((clamped_end - start + 1) as usize);
    let mut ct_buf = vec![0u8; hdr.chunk_size + AIOV_TAG_LEN];

    for chunk_idx in first_chunk..=last_chunk {
        let is_final = chunk_idx + 1 == total_chunks;
        let pt_len = if is_final {
            let rem = (hdr.plaintext_len % cs) as usize;
            if rem == 0 {
                hdr.chunk_size
            } else {
                rem
            }
        } else {
            hdr.chunk_size
        };
        let ct_len = pt_len + AIOV_TAG_LEN;
        f.read_exact(&mut ct_buf[..ct_len])?;

        let nonce = make_chunk_nonce(&hdr.file_salt, chunk_idx);
        let aad = make_chunk_aad(&hdr.file_salt, chunk_idx, is_final);
        let pt = cipher
            .decrypt(
                XNonce::from_slice(&nonce),
                Payload {
                    msg: &ct_buf[..ct_len],
                    aad: &aad,
                },
            )
            .map_err(|_| anyhow!("流式解密块校验失败"))?;

        let chunk_start_off = chunk_idx * cs;
        let slice_start = if start > chunk_start_off {
            (start - chunk_start_off) as usize
        } else {
            0
        };
        let slice_end_excl = if clamped_end < chunk_start_off + pt_len as u64 {
            (clamped_end - chunk_start_off + 1) as usize
        } else {
            pt_len
        };
        out.extend_from_slice(&pt[slice_start..slice_end_excl]);
    }

    Ok((hdr.plaintext_len, out))
}

fn decrypt_blob_to_writer<W: Write>(
    blob_path: &Path,
    out: &mut W,
    data_key: &[u8; 32],
) -> Result<()> {
    let mut f = File::open(blob_path)?;
    let hdr = read_aiov_header(&mut f)?;
    let cipher = XChaCha20Poly1305::new(data_key.into());

    if hdr.plaintext_len == 0 {
        let mut ct = [0u8; AIOV_TAG_LEN];
        f.read_exact(&mut ct)?;
        let nonce = make_chunk_nonce(&hdr.file_salt, 0);
        let aad = make_chunk_aad(&hdr.file_salt, 0, true);
        let _ = cipher
            .decrypt(XNonce::from_slice(&nonce), Payload { msg: &ct, aad: &aad })
            .map_err(|_| anyhow!("解密校验失败"))?;
        return Ok(());
    }

    let total_chunks = hdr.plaintext_len.div_ceil(hdr.chunk_size as u64);
    let mut ct_buf = vec![0u8; hdr.chunk_size + AIOV_TAG_LEN];
    for chunk_idx in 0..total_chunks {
        let is_final = chunk_idx + 1 == total_chunks;
        let pt_len = if is_final {
            let rem = (hdr.plaintext_len % (hdr.chunk_size as u64)) as usize;
            if rem == 0 {
                hdr.chunk_size
            } else {
                rem
            }
        } else {
            hdr.chunk_size
        };
        let ct_len = pt_len + AIOV_TAG_LEN;
        f.read_exact(&mut ct_buf[..ct_len])?;
        let nonce = make_chunk_nonce(&hdr.file_salt, chunk_idx);
        let aad = make_chunk_aad(&hdr.file_salt, chunk_idx, is_final);
        let pt = cipher
            .decrypt(
                XNonce::from_slice(&nonce),
                Payload {
                    msg: &ct_buf[..ct_len],
                    aad: &aad,
                },
            )
            .map_err(|_| anyhow!("解密导出失败"))?;
        out.write_all(&pt)?;
    }
    Ok(())
}

fn decrypt_blob_to_file(blob_path: &Path, dest: &Path, data_key: &[u8; 32]) -> Result<()> {
    if let Some(parent) = dest.parent() {
        fs::create_dir_all(parent)?;
    }
    let tmp = dest.with_extension(format!("aio_dec_{}", now_ms()));
    let write_res = (|| -> Result<()> {
        let mut out = File::create(&tmp)?;
        decrypt_blob_to_writer(blob_path, &mut out, data_key)?;
        out.flush()?;
        Ok(())
    })();
    if let Err(e) = write_res {
        let _ = fs::remove_file(&tmp);
        return Err(e);
    }
    crate::core::util::atomic_replace_file(&tmp, dest)?;
    Ok(())
}

// ─────────────────────────────────────────────────────────────────────────────
// On-Disk Schemas (vault_meta.json + encrypted index.aiov)
// ─────────────────────────────────────────────────────────────────────────────

#[derive(Debug, Clone, Serialize, Deserialize)]
struct VaultMetaFile {
    version: u32,
    kdf: String,
    blocks: usize,
    rounds: usize,
    salt_b64: String,
    verify_b64: String,
    wrapped_data_key_b64: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    inbox_pub_key_b64: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    wrapped_inbox_priv_key_b64: Option<String>,
}

fn wrap_inbox_priv_key(data_key: &[u8; 32], priv_key: &[u8; 32]) -> Result<String> {
    let cipher = XChaCha20Poly1305::new(data_key.into());
    let mut nonce = [0u8; 24];
    rand::thread_rng().fill_bytes(&mut nonce);
    let ct = cipher
        .encrypt(
            XNonce::from_slice(&nonce),
            Payload {
                msg: priv_key,
                aad: b"aio-vault-v1-inbox-sk",
            },
        )
        .map_err(|_| anyhow!("收件私钥封装失败"))?;
    let mut out = Vec::with_capacity(24 + ct.len());
    out.extend_from_slice(&nonce);
    out.extend_from_slice(&ct);
    Ok(URL_SAFE_NO_PAD.encode(out))
}

fn unwrap_inbox_priv_key(data_key: &[u8; 32], wrapped_b64: &str) -> Result<[u8; 32]> {
    let raw = URL_SAFE_NO_PAD
        .decode(wrapped_b64.trim())
        .map_err(|_| anyhow!("收件私钥密文无效"))?;
    if raw.len() < 24 + 32 + 16 {
        return Err(anyhow!("收件私钥密文长度异常"));
    }
    let cipher = XChaCha20Poly1305::new(data_key.into());
    let pt = cipher
        .decrypt(
            XNonce::from_slice(&raw[..24]),
            Payload {
                msg: &raw[24..],
                aad: b"aio-vault-v1-inbox-sk",
            },
        )
        .map_err(|_| anyhow!("收件私钥解密失败"))?;
    if pt.len() != 32 {
        return Err(anyhow!("收件私钥长度异常"));
    }
    let mut out = [0u8; 32];
    out.copy_from_slice(&pt);
    Ok(out)
}

fn generate_inbox_keypair(data_key: &[u8; 32]) -> Result<(String, String)> {
    let mut sk_bytes = [0u8; 32];
    rand::thread_rng().fill_bytes(&mut sk_bytes);
    let sk = StaticSecret::from(sk_bytes);
    let pk = PublicKey::from(&sk);
    let pub_b64 = URL_SAFE_NO_PAD.encode(pk.as_bytes());
    let wrapped_priv = wrap_inbox_priv_key(data_key, &sk.to_bytes())?;
    for b in &mut sk_bytes {
        unsafe { std::ptr::write_volatile(b, 0) };
    }
    Ok((pub_b64, wrapped_priv))
}

fn ensure_inbox_keypair(library_root: &Path, data_key: &[u8; 32]) -> Result<()> {
    let mp = vault_meta_path(library_root);
    if !mp.is_file() {
        return Ok(());
    }
    let raw = fs::read(&mp)?;
    let mut meta: VaultMetaFile = serde_json::from_slice(&raw)?;
    if meta.inbox_pub_key_b64.is_some() && meta.wrapped_inbox_priv_key_b64.is_some() {
        return Ok(());
    }
    let (pub_b64, wrapped_priv) = generate_inbox_keypair(data_key)?;
    meta.inbox_pub_key_b64 = Some(pub_b64);
    meta.wrapped_inbox_priv_key_b64 = Some(wrapped_priv);
    let meta_json = serde_json::to_vec_pretty(&meta)?;
    atomic_write_bytes(&mp, &meta_json)?;
    Ok(())
}

pub fn has_inbox_public_key(library_root: &Path) -> bool {
    read_inbox_public_key(library_root).is_ok()
}

fn read_inbox_public_key(library_root: &Path) -> Result<[u8; 32]> {
    let mp = vault_meta_path(library_root);
    if !mp.is_file() {
        return Err(anyhow!("本机未初始化隐私空间"));
    }
    let raw = fs::read(&mp)?;
    let meta: VaultMetaFile = serde_json::from_slice(&raw)?;
    let pub_b64 = meta
        .inbox_pub_key_b64
        .ok_or_else(|| anyhow!("隐私空间尚未升级收件公钥"))?;
    let decoded = URL_SAFE_NO_PAD
        .decode(pub_b64.trim())
        .map_err(|_| anyhow!("隐私空间收件公钥格式无效"))?;
    if decoded.len() != 32 {
        return Err(anyhow!("隐私空间收件公钥长度异常"));
    }
    let mut pk = [0u8; 32];
    pk.copy_from_slice(&decoded);
    Ok(pk)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct VaultNovelRecord {
    id: String,
    blob_id: String,
    orig_filename: String,
    title: String,
    author: String,
    format: String,
    cover_blob_id: Option<String>,
    cover_ext: Option<String>,
    has_embedded_cover: bool,
    size_bytes: u64,
    modified_ms: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct VaultComicVolumeRecord {
    id: String,
    blob_id: String,
    orig_filename: String,
    title: String,
    number_sort: Option<f64>,
    page_count: u32,
    size_bytes: u64,
    modified_ms: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct VaultComicSeriesRecord {
    id: String,
    title: String,
    author: String,
    description: String,
    tags: Vec<String>,
    manga_rtl_hint: bool,
    webtoon_hint: bool,
    cover_blob_id: Option<String>,
    cover_ext: Option<String>,
    volumes: Vec<VaultComicVolumeRecord>,
    modified_ms: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct VaultMusicTrackRecord {
    id: String,
    blob_id: String,
    orig_filename: String,
    title: String,
    artist: String,
    album: String,
    track_number: Option<u32>,
    duration_ms: u64,
    size_bytes: u64,
    modified_ms: i64,
    has_embedded_cover: bool,
    cover_blob_id: Option<String>,
    cover_ext: Option<String>,
    lrc_blob_id: Option<String>,
    format: String,
    sample_rate: Option<u32>,
    bit_depth: Option<u8>,
    bitrate_kbps: Option<u32>,
    channels: Option<u8>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
struct VaultIndex {
    version: u32,
    novels: Vec<VaultNovelRecord>,
    comics: Vec<VaultComicSeriesRecord>,
    tracks: Vec<VaultMusicTrackRecord>,
}

// ─────────────────────────────────────────────────────────────────────────────
// Active Unlocked Vault Session + Loopback HTTP Range Stream Server
// ─────────────────────────────────────────────────────────────────────────────

struct VaultSession {
    library_root: PathBuf,
    data_key: [u8; 32],
    stream_port: u16,
    stream_token: String,
    shutdown_tx: watch::Sender<bool>,
    temp_pdf_files: Mutex<HashMap<String, PathBuf>>,
}

impl Drop for VaultSession {
    fn drop(&mut self) {
        let _ = self.shutdown_tx.send(true);
        // Zero sensitive key bytes before deallocation
        for b in &mut self.data_key {
            unsafe { std::ptr::write_volatile(b, 0) };
        }
        if let Ok(mut map) = self.temp_pdf_files.lock() {
            for (_, p) in map.drain() {
                let _ = fs::remove_file(p);
            }
        }
    }
}

static ACTIVE_VAULT: OnceLock<Mutex<Option<Arc<VaultSession>>>> = OnceLock::new();
static VAULT_INDEX_LOCK: OnceLock<Mutex<()>> = OnceLock::new();
static VAULT_RT: OnceLock<Runtime> = OnceLock::new();

fn vault_slot() -> &'static Mutex<Option<Arc<VaultSession>>> {
    ACTIVE_VAULT.get_or_init(|| Mutex::new(None))
}

fn vault_index_lock() -> &'static Mutex<()> {
    VAULT_INDEX_LOCK.get_or_init(|| Mutex::new(()))
}

fn vault_runtime() -> &'static Runtime {
    VAULT_RT.get_or_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(1)
            .enable_all()
            .thread_name("aio-vault-stream")
            .build()
            .expect("Failed to create AiO vault runtime")
    })
}

fn active_session() -> Result<Arc<VaultSession>> {
    vault_slot()
        .lock()
        .map_err(|_| anyhow!("保险柜锁异常"))?
        .clone()
        .ok_or_else(|| anyhow!("隐私空间尚未解锁"))
}

fn temp_pdf_root() -> PathBuf {
    std::env::temp_dir().join("aio_vault_vpdf")
}

pub fn cleanup_stale_temp_pdfs() {
    let dir = temp_pdf_root();
    if dir.is_dir() {
        let _ = fs::remove_dir_all(&dir);
    }
}

fn mime_for_audio_ext(ext: &str) -> &'static str {
    match ext.to_ascii_lowercase().as_str() {
        "flac" => "audio/flac",
        "mp3" => "audio/mpeg",
        "m4a" | "aac" => "audio/mp4",
        "wav" => "audio/wav",
        "ogg" | "opus" => "audio/ogg",
        _ => "application/octet-stream",
    }
}

fn start_stream_server(
    library_root: PathBuf,
    data_key: [u8; 32],
) -> Result<(u16, String, watch::Sender<bool>)> {
    let mut tok_bytes = [0u8; 24];
    rand::thread_rng().fill_bytes(&mut tok_bytes);
    let token = URL_SAFE_NO_PAD.encode(tok_bytes);
    let (shutdown_tx, mut shutdown_rx) = watch::channel(false);

    let rt = vault_runtime();
    let port: u16 = rt.block_on(async {
        let listener = TcpListener::bind("127.0.0.1:0").await?;
        let port = listener.local_addr()?.port();
        let token_srv = token.clone();
        let root_srv = library_root.clone();

        tokio::spawn(async move {
            loop {
                tokio::select! {
                    _ = shutdown_rx.changed() => {
                        if *shutdown_rx.borrow() {
                            break;
                        }
                    }
                    accept_res = listener.accept() => {
                        let Ok((mut stream, _)) = accept_res else { break; };
                        let tok = token_srv.clone();
                        let root = root_srv.clone();
                        let key = data_key;
                        tokio::spawn(async move {
                            let _ = handle_http_stream(&mut stream, &tok, &root, &key).await;
                        });
                    }
                }
            }
        });
        Ok::<u16, anyhow::Error>(port)
    })?;

    Ok((port, token, shutdown_tx))
}

async fn handle_http_stream(
    stream: &mut tokio::net::TcpStream,
    expected_token: &str,
    library_root: &Path,
    data_key: &[u8; 32],
) -> Result<()> {
    let mut req_buf = vec![0u8; 8192];
    let n = tokio::time::timeout(
        std::time::Duration::from_secs(5),
        stream.read(&mut req_buf),
    )
    .await??;
    if n == 0 {
        return Ok(());
    }
    let req_str = String::from_utf8_lossy(&req_buf[..n]);
    let mut lines = req_str.lines();
    let first_line = lines.next().unwrap_or("");
    let mut parts = first_line.split_whitespace();
    let method = parts.next().unwrap_or("");
    let path_raw = parts.next().unwrap_or("");

    if method != "GET" && method != "HEAD" {
        let _ = stream
            .write_all(b"HTTP/1.1 405 Method Not Allowed\r\nConnection: close\r\n\r\n")
            .await;
        return Ok(());
    }

    // Expected path: /<token>/<blob_id>.<ext>
    let segs: Vec<&str> = path_raw.trim_start_matches('/').split('/').collect();
    if segs.len() != 2 || !constant_time_eq(segs[0].as_bytes(), expected_token.as_bytes()) {
        let _ = stream
            .write_all(b"HTTP/1.1 403 Forbidden\r\nConnection: close\r\n\r\n")
            .await;
        return Ok(());
    }

    let (blob_id, ext) = match segs[1].rsplit_once('.') {
        Some((id, e)) => (id, e),
        None => (segs[1], "bin"),
    };
    if blob_id.is_empty()
        || !blob_id
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-')
    {
        let _ = stream
            .write_all(b"HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n")
            .await;
        return Ok(());
    }

    let blob_path = vault_blob_path(library_root, blob_id);
    if !blob_path.is_file() {
        let _ = stream
            .write_all(b"HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n")
            .await;
        return Ok(());
    }

    // Read plaintext total length from header
    let total_len = {
        let mut f = File::open(&blob_path)?;
        read_aiov_header(&mut f)?.plaintext_len
    };

    // Parse Range header if present
    let mut range_req: Option<(u64, u64)> = None;
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            if k.trim().eq_ignore_ascii_case("range") {
                if let Some(spec) = v.trim().strip_prefix("bytes=") {
                    if let Some((s, e)) = spec.split_once('-') {
                        let start = s.trim().parse::<u64>().unwrap_or(0);
                        let end = if e.trim().is_empty() {
                            total_len.saturating_sub(1)
                        } else {
                            e.trim()
                                .parse::<u64>()
                                .unwrap_or(total_len.saturating_sub(1))
                                .min(total_len.saturating_sub(1))
                        };
                        if start <= end && start < total_len {
                            range_req = Some((start, end));
                        }
                    }
                }
            }
        }
    }

    let mime = mime_for_audio_ext(ext);
    let (status_line, start, end) = match range_req {
        Some((s, e)) => ("HTTP/1.1 206 Partial Content", s, e),
        None => ("HTTP/1.1 200 OK", 0, total_len.saturating_sub(1)),
    };
    let content_len = if total_len == 0 { 0 } else { end - start + 1 };

    let mut resp_hdr = format!(
        "{}\r\nContent-Type: {}\r\nAccept-Ranges: bytes\r\nContent-Length: {}\r\nCache-Control: no-store\r\nConnection: close\r\n",
        status_line, mime, content_len
    );
    if range_req.is_some() && total_len > 0 {
        resp_hdr.push_str(&format!(
            "Content-Range: bytes {}-{}/{}\r\n",
            start, end, total_len
        ));
    }
    resp_hdr.push_str("\r\n");
    stream.write_all(resp_hdr.as_bytes()).await?;

    if method == "HEAD" || content_len == 0 {
        return Ok(());
    }

    // Stream decrypted 256 KB slices straight onto the loopback socket (low RAM, instant seek)
    let mut cursor = start;
    let window: u64 = 256 * 1024;
    while cursor <= end {
        let slice_end = (cursor + window - 1).min(end);
        let bp = blob_path.clone();
        let key = *data_key;
        let (_, chunk) = tokio::task::spawn_blocking(move || {
            decrypt_blob_range(&bp, &key, cursor, slice_end)
        })
        .await??;
        if chunk.is_empty() {
            break;
        }
        if stream.write_all(&chunk).await.is_err() {
            break;
        }
        cursor = slice_end + 1;
    }
    Ok(())
}

// ─────────────────────────────────────────────────────────────────────────────
// Public Vault Lifecycle APIs
// ─────────────────────────────────────────────────────────────────────────────

pub fn is_configured(library_root: &Path) -> bool {
    vault_meta_path(library_root).is_file()
}

pub fn is_unlocked() -> bool {
    vault_slot()
        .lock()
        .map(|g| g.is_some())
        .unwrap_or(false)
}

fn activate_session(library_root: &Path, data_key: [u8; 32]) -> Result<()> {
    let _ = ensure_inbox_keypair(library_root, &data_key);
    let (port, token, shutdown_tx) = start_stream_server(library_root.to_path_buf(), data_key)?;
    let sess = Arc::new(VaultSession {
        library_root: library_root.to_path_buf(),
        data_key,
        stream_port: port,
        stream_token: token,
        shutdown_tx,
        temp_pdf_files: Mutex::new(HashMap::new()),
    });
    if let Ok(mut guard) = vault_slot().lock() {
        *guard = Some(sess);
    }
    Ok(())
}

fn load_index(sess: &VaultSession) -> Result<VaultIndex> {
    let p = vault_index_path(&sess.library_root);
    if !p.is_file() {
        return Ok(VaultIndex {
            version: 1,
            ..Default::default()
        });
    }
    let pt = decrypt_blob_all(&p, &sess.data_key)?;
    let idx: VaultIndex = serde_json::from_slice(&pt)?;
    Ok(idx)
}

fn save_index(sess: &VaultSession, idx: &VaultIndex) -> Result<()> {
    let json = serde_json::to_vec(idx)?;
    encrypt_bytes_to_blob(&json, &vault_index_path(&sess.library_root), &sess.data_key)?;
    Ok(())
}

pub fn setup_vault(library_root: &Path, passphrase: &str) -> Result<Vec<u8>> {
    let pass = passphrase.trim();
    if pass.len() < 4 {
        return Err(anyhow!("保险柜密码长度至少需要 4 位"));
    }
    if is_configured(library_root) {
        return Err(anyhow!("保险柜已初始化，请使用修改密码功能"));
    }

    fs::create_dir_all(vault_blobs_dir(library_root))?;

    let mut salt = [0u8; 32];
    let mut data_key = [0u8; 32];
    rand::thread_rng().fill_bytes(&mut salt);
    rand::thread_rng().fill_bytes(&mut data_key);

    let kek = derive_kek(pass, &salt, KDF_BLOCKS, KDF_ROUNDS);
    let verify = compute_verify_tag(&kek);
    let wrapped = wrap_data_key(&kek, &data_key)?;
    let (inbox_pub_b64, wrapped_inbox_priv_b64) = generate_inbox_keypair(&data_key)?;

    let meta = VaultMetaFile {
        version: 1,
        kdf: "balloon-blake3-v1".to_string(),
        blocks: KDF_BLOCKS,
        rounds: KDF_ROUNDS,
        salt_b64: URL_SAFE_NO_PAD.encode(salt),
        verify_b64: URL_SAFE_NO_PAD.encode(verify),
        wrapped_data_key_b64: wrapped,
        inbox_pub_key_b64: Some(inbox_pub_b64),
        wrapped_inbox_priv_key_b64: Some(wrapped_inbox_priv_b64),
    };
    let meta_json = serde_json::to_vec_pretty(&meta)?;
    atomic_write_bytes(&vault_meta_path(library_root), &meta_json)?;

    let empty_idx = VaultIndex {
        version: 1,
        ..Default::default()
    };
    let idx_json = serde_json::to_vec(&empty_idx)?;
    encrypt_bytes_to_blob(&idx_json, &vault_index_path(library_root), &data_key)?;
    encrypt_bytes_to_blob(b"{}", &vault_state_path(library_root), &data_key)?;

    activate_session(library_root, data_key)?;
    Ok(data_key.to_vec())
}

fn parse_meta_and_verify(library_root: &Path, passphrase: &str) -> Result<Option<([u8; 32], VaultMetaFile)>> {
    let mp = vault_meta_path(library_root);
    if !mp.is_file() {
        return Ok(None);
    }
    let raw = fs::read(&mp)?;
    let meta: VaultMetaFile = serde_json::from_slice(&raw)?;
    let salt_vec = URL_SAFE_NO_PAD
        .decode(meta.salt_b64.trim())
        .map_err(|_| anyhow!("保险柜盐值损坏"))?;
    let verify_vec = URL_SAFE_NO_PAD
        .decode(meta.verify_b64.trim())
        .map_err(|_| anyhow!("保险柜校验值损坏"))?;
    if salt_vec.len() != 32 || verify_vec.len() != 32 {
        return Err(anyhow!("保险柜元数据异常"));
    }
    let mut salt = [0u8; 32];
    salt.copy_from_slice(&salt_vec);

    let kek = derive_kek(passphrase.trim(), &salt, meta.blocks, meta.rounds);
    let calc_verify = compute_verify_tag(&kek);
    if !constant_time_eq(&calc_verify, &verify_vec) {
        return Ok(None);
    }
    let data_key = unwrap_data_key(&kek, &meta.wrapped_data_key_b64)?;
    Ok(Some((data_key, meta)))
}

pub fn unlock_with_passphrase(library_root: &Path, passphrase: &str) -> Result<Option<Vec<u8>>> {
    let Some((data_key, _)) = parse_meta_and_verify(library_root, passphrase)? else {
        return Ok(None);
    };
    // Double-check index decrypts cleanly
    let idx_path = vault_index_path(library_root);
    if idx_path.is_file() {
        let _ = decrypt_blob_all(&idx_path, &data_key)?;
    }
    activate_session(library_root, data_key)?;
    Ok(Some(data_key.to_vec()))
}

pub fn unlock_with_raw_key(library_root: &Path, key_bytes: &[u8]) -> Result<bool> {
    if !is_configured(library_root) || key_bytes.len() != 32 {
        return Ok(false);
    }
    let mut data_key = [0u8; 32];
    data_key.copy_from_slice(key_bytes);
    let idx_path = vault_index_path(library_root);
    if idx_path.is_file() && decrypt_blob_all(&idx_path, &data_key).is_err() {
        return Ok(false);
    }
    activate_session(library_root, data_key)?;
    Ok(true)
}

pub fn change_passphrase(
    library_root: &Path,
    old_passphrase: &str,
    new_passphrase: &str,
) -> Result<bool> {
    let new_p = new_passphrase.trim();
    if new_p.len() < 4 {
        return Err(anyhow!("新密码长度至少需要 4 位"));
    }
    let Some((data_key, old_meta)) = parse_meta_and_verify(library_root, old_passphrase)? else {
        return Err(anyhow!("原密码不正确"));
    };

    let mut new_salt = [0u8; 32];
    rand::thread_rng().fill_bytes(&mut new_salt);
    let new_kek = derive_kek(new_p, &new_salt, KDF_BLOCKS, KDF_ROUNDS);
    let new_verify = compute_verify_tag(&new_kek);
    let new_wrapped = wrap_data_key(&new_kek, &data_key)?;

    let (inbox_pub_b64, wrapped_inbox_priv_b64) =
        match (old_meta.inbox_pub_key_b64, old_meta.wrapped_inbox_priv_key_b64) {
            (Some(p), Some(s)) => (Some(p), Some(s)),
            _ => {
                let (p, s) = generate_inbox_keypair(&data_key)?;
                (Some(p), Some(s))
            }
        };

    let meta = VaultMetaFile {
        version: 1,
        kdf: "balloon-blake3-v1".to_string(),
        blocks: KDF_BLOCKS,
        rounds: KDF_ROUNDS,
        salt_b64: URL_SAFE_NO_PAD.encode(new_salt),
        verify_b64: URL_SAFE_NO_PAD.encode(new_verify),
        wrapped_data_key_b64: new_wrapped,
        inbox_pub_key_b64: inbox_pub_b64,
        wrapped_inbox_priv_key_b64: wrapped_inbox_priv_b64,
    };
    let meta_json = serde_json::to_vec_pretty(&meta)?;
    atomic_write_bytes(&vault_meta_path(library_root), &meta_json)?;
    Ok(true)
}

pub fn lock_vault() -> bool {
    if let Ok(mut guard) = vault_slot().lock() {
        *guard = None;
    }
    novel::clear_vault_caches();
    comic::clear_vault_caches();
    cleanup_stale_temp_pdfs();
    true
}

pub fn destroy_vault(library_root: &Path, passphrase: &str) -> Result<bool> {
    if !is_configured(library_root) {
        lock_vault();
        return Ok(true);
    }
    if parse_meta_and_verify(library_root, passphrase)?.is_none() {
        return Err(anyhow!("密码不正确，无法销毁保险柜"));
    }
    lock_vault();
    let dir = vault_dir(library_root);
    if dir.exists() {
        fs::remove_dir_all(&dir)?;
    }
    Ok(true)
}

// ─────────────────────────────────────────────────────────────────────────────
// Virtual aiov:// Decryption Bridge (Zero Plaintext Disk Files!)
// ─────────────────────────────────────────────────────────────────────────────

pub fn read_vault_blob_bytes(uri: &str) -> Result<Vec<u8>> {
    let blob_id = parse_vault_blob_id(uri).ok_or_else(|| anyhow!("无效的保险柜资源标识"))?;
    let sess = active_session()?;
    let path = vault_blob_path(&sess.library_root, blob_id);
    if !path.is_file() {
        return Err(anyhow!("保险柜加密数据块不存在"));
    }
    decrypt_blob_all(&path, &sess.data_key)
}

pub fn get_stream_url(uri: &str, ext_hint: &str) -> Result<String> {
    let blob_id = parse_vault_blob_id(uri).ok_or_else(|| anyhow!("无效的保险柜音频标识"))?;
    let sess = active_session()?;
    let clean_ext = ext_hint
        .trim()
        .trim_start_matches('.')
        .chars()
        .filter(|c| c.is_ascii_alphanumeric())
        .collect::<String>();
    let ext = if clean_ext.is_empty() {
        "bin".to_string()
    } else {
        clean_ext.to_ascii_lowercase()
    };
    Ok(format!(
        "http://127.0.0.1:{}/{}/{}.{}",
        sess.stream_port, sess.stream_token, blob_id, ext
    ))
}

pub fn materialize_temp_pdf(uri: &str) -> Result<String> {
    let blob_id = parse_vault_blob_id(uri).ok_or_else(|| anyhow!("无效的保险柜 PDF 标识"))?;
    let sess = active_session()?;
    if let Ok(map) = sess.temp_pdf_files.lock() {
        if let Some(existing) = map.get(blob_id) {
            if existing.is_file() {
                return Ok(existing.to_string_lossy().to_string());
            }
        }
    }
    let dir = temp_pdf_root();
    fs::create_dir_all(&dir)?;
    let out_path = dir.join(format!("{}.pdf", generate_blob_id()));
    let blob_path = vault_blob_path(&sess.library_root, blob_id);
    decrypt_blob_to_file(&blob_path, &out_path, &sess.data_key)?;
    if let Ok(mut map) = sess.temp_pdf_files.lock() {
        map.insert(blob_id.to_string(), out_path.clone());
    }
    Ok(out_path.to_string_lossy().to_string())
}

// ─────────────────────────────────────────────────────────────────────────────
// Encrypted Vault State (Progress / Bookmarks / Favorites — Never Synced!)
// ─────────────────────────────────────────────────────────────────────────────

pub fn read_vault_state_json() -> Result<String> {
    let sess = active_session()?;
    let p = vault_state_path(&sess.library_root);
    if !p.is_file() {
        return Ok("{}".to_string());
    }
    let pt = decrypt_blob_all(&p, &sess.data_key)?;
    Ok(String::from_utf8(pt).unwrap_or_else(|_| "{}".to_string()))
}

pub fn write_vault_state_json(json_str: &str) -> Result<bool> {
    let sess = active_session()?;
    encrypt_bytes_to_blob(
        json_str.as_bytes(),
        &vault_state_path(&sess.library_root),
        &sess.data_key,
    )?;
    Ok(true)
}

// ─────────────────────────────────────────────────────────────────────────────
// Vault Library Scan (Maps Encrypted Index -> Standard LibraryScanResult)
// ─────────────────────────────────────────────────────────────────────────────

pub fn scan_vault_library() -> Result<LibraryScanResult> {
    let sess = active_session()?;
    let idx = load_index(&sess)?;

    let mut novels: Vec<NovelItem> = idx
        .novels
        .iter()
        .map(|n| NovelItem {
            id: n.id.clone(),
            rel_path: format!("Vault/Novels/{}", n.orig_filename),
            abs_path: format!("{}{}", VAULT_URI_PREFIX, n.blob_id),
            folder: String::new(),
            title: n.title.clone(),
            author: n.author.clone(),
            format: n.format.clone(),
            cover_path: n
                .cover_blob_id
                .as_ref()
                .map(|b| format!("{}{}", VAULT_URI_PREFIX, b)),
            has_embedded_cover: n.has_embedded_cover,
            size_bytes: n.size_bytes,
            modified_ms: n.modified_ms,
        })
        .collect();
    novels.sort_by(|a, b| natural_cmp(&a.title, &b.title));

    let mut comics: Vec<ComicSeries> = idx
        .comics
        .iter()
        .map(|c| {
            let volumes: Vec<ComicVolume> = c
                .volumes
                .iter()
                .map(|v| ComicVolume {
                    id: v.id.clone(),
                    title: v.title.clone(),
                    rel_path: format!("Vault/Comics/{}/{}", c.title, v.orig_filename),
                    abs_path: format!("{}{}", VAULT_URI_PREFIX, v.blob_id),
                    kind: "cbz".to_string(),
                    page_count: v.page_count,
                    number_sort: v.number_sort,
                    size_bytes: v.size_bytes,
                    modified_ms: v.modified_ms,
                })
                .collect();
            let total_pages_hint: u32 = volumes.iter().map(|v| v.page_count).sum();
            let (cover_volume_path, cover_volume_kind) = match &c.cover_blob_id {
                Some(cb) => (format!("{}{}", VAULT_URI_PREFIX, cb), "file".to_string()),
                None => volumes
                    .first()
                    .map(|v| (v.abs_path.clone(), "cbz".to_string()))
                    .unwrap_or_default(),
            };
            ComicSeries {
                id: c.id.clone(),
                title: c.title.clone(),
                author: c.author.clone(),
                description: c.description.clone(),
                tags: c.tags.clone(),
                manga_rtl_hint: c.manga_rtl_hint,
                webtoon_hint: c.webtoon_hint,
                folder: String::new(),
                rel_path: format!("Vault/Comics/{}", c.id),
                cover_volume_path,
                cover_volume_kind,
                volumes,
                total_pages_hint,
                modified_ms: c.modified_ms,
            }
        })
        .collect();
    comics.sort_by(|a, b| natural_cmp(&a.title, &b.title));

    let mut tracks: Vec<MusicTrack> = idx
        .tracks
        .iter()
        .map(|t| MusicTrack {
            id: t.id.clone(),
            rel_path: format!("Vault/Music/{}", t.orig_filename),
            abs_path: format!("{}{}", VAULT_URI_PREFIX, t.blob_id),
            folder: String::new(),
            title: t.title.clone(),
            artist: t.artist.clone(),
            album: t.album.clone(),
            track_number: t.track_number,
            duration_ms: t.duration_ms,
            size_bytes: t.size_bytes,
            modified_ms: t.modified_ms,
            has_embedded_cover: t.has_embedded_cover,
            folder_cover_path: t
                .cover_blob_id
                .as_ref()
                .map(|b| format!("{}{}", VAULT_URI_PREFIX, b)),
            lrc_path: t
                .lrc_blob_id
                .as_ref()
                .map(|b| format!("{}{}", VAULT_URI_PREFIX, b)),
            format: t.format.clone(),
            sample_rate: t.sample_rate,
            bit_depth: t.bit_depth,
            bitrate_kbps: t.bitrate_kbps,
            channels: t.channels,
        })
        .collect();
    tracks.sort_by(|a, b| {
        a.track_number
            .unwrap_or(u32::MAX)
            .cmp(&b.track_number.unwrap_or(u32::MAX))
            .then_with(|| natural_cmp(&a.title, &b.title))
    });

    Ok(LibraryScanResult {
        root_path: sess.library_root.to_string_lossy().to_string(),
        has_sentinel: true,
        tracks,
        novels,
        comics,
        scanned_at_ms: now_ms(),
    })
}

// ─────────────────────────────────────────────────────────────────────────────
// Direct Encrypted Vault Import (Zero Copy Through Public Synced Library!)
// ─────────────────────────────────────────────────────────────────────────────

fn pack_image_dir_to_cbz_bytes(dir: &Path) -> Result<(Vec<u8>, u32)> {
    let mut imgs: Vec<PathBuf> = fs::read_dir(dir)?
        .flatten()
        .map(|e| e.path())
        .filter(|p| {
            p.is_file()
                && is_image_ext(p)
                && !is_hidden_or_junk(&p.file_name().unwrap_or_default().to_string_lossy())
        })
        .collect();
    imgs.sort_by(|a, b| {
        natural_cmp(
            &a.file_name().unwrap_or_default().to_string_lossy(),
            &b.file_name().unwrap_or_default().to_string_lossy(),
        )
    });
    if imgs.is_empty() {
        return Err(anyhow!("目录中没有图片"));
    }

    let mut cursor = Cursor::new(Vec::new());
    {
        let mut writer = ZipWriter::new(&mut cursor);
        let stored = SimpleFileOptions::default().compression_method(CompressionMethod::Stored);
        for (i, img) in imgs.iter().enumerate() {
            let ext = img
                .extension()
                .and_then(|e| e.to_str())
                .unwrap_or("jpg")
                .to_ascii_lowercase();
            let entry_name = format!("{:04}.{}", i + 1, ext);
            let data = fs::read(img)?;
            writer.start_file(entry_name, stored)?;
            writer.write_all(&data)?;
        }
        writer.finish()?;
    }
    Ok((cursor.into_inner(), imgs.len() as u32))
}

fn import_novel_file_into_vault(
    sess: &VaultSession,
    path: &Path,
    fmt: &str,
    idx: &mut VaultIndex,
) -> Result<()> {
    let parent = path.parent().unwrap_or(path);
    let parsed = novel::scan_single_novel_for_vault(parent, path, fmt)?;
    let blob_id = generate_blob_id();
    let sz = encrypt_file_to_blob(path, &vault_blob_path(&sess.library_root, &blob_id), &sess.data_key)?;

    let mut cover_blob_id = None;
    let mut cover_ext = None;
    if let Some(ref cp) = parsed.cover_path {
        let p = Path::new(cp);
        if p.is_file() {
            if let Ok(bytes) = fs::read(p) {
                if !bytes.is_empty() {
                    let (ext, _) = detect_image_format(&bytes, None);
                    let cb = generate_blob_id();
                    if encrypt_bytes_to_blob(
                        &bytes,
                        &vault_blob_path(&sess.library_root, &cb),
                        &sess.data_key,
                    )
                    .is_ok()
                    {
                        cover_blob_id = Some(cb);
                        cover_ext = Some(ext.to_string());
                    }
                }
            }
        }
    }

    let orig_filename = path
        .file_name()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_else(|| format!("book.{}", fmt));

    idx.novels.push(VaultNovelRecord {
        id: format!("vnvl_{}", &blob_id[..16]),
        blob_id,
        orig_filename,
        title: parsed.title,
        author: parsed.author,
        format: fmt.to_string(),
        cover_blob_id,
        cover_ext,
        has_embedded_cover: parsed.has_embedded_cover,
        size_bytes: sz,
        modified_ms: now_ms(),
    });
    Ok(())
}

fn import_music_file_into_vault(
    sess: &VaultSession,
    path: &Path,
    idx: &mut VaultIndex,
) -> Result<()> {
    let parent = path.parent().unwrap_or(path);
    let parsed = music::scan_single_track_for_vault(parent, path)?;
    let blob_id = generate_blob_id();
    let sz = encrypt_file_to_blob(path, &vault_blob_path(&sess.library_root, &blob_id), &sess.data_key)?;

    let mut cover_blob_id = None;
    let mut cover_ext = None;
    if let Some(ref cp) = parsed.folder_cover_path {
        let p = Path::new(cp);
        if p.is_file() {
            if let Ok(bytes) = fs::read(p) {
                if !bytes.is_empty() {
                    let (ext, _) = detect_image_format(&bytes, None);
                    let cb = generate_blob_id();
                    if encrypt_bytes_to_blob(
                        &bytes,
                        &vault_blob_path(&sess.library_root, &cb),
                        &sess.data_key,
                    )
                    .is_ok()
                    {
                        cover_blob_id = Some(cb);
                        cover_ext = Some(ext.to_string());
                    }
                }
            }
        }
    }

    let mut lrc_blob_id = None;
    if let Some(ref lp) = parsed.lrc_path {
        let p = Path::new(lp);
        if p.is_file() {
            let lb = generate_blob_id();
            if encrypt_file_to_blob(p, &vault_blob_path(&sess.library_root, &lb), &sess.data_key)
                .is_ok()
            {
                lrc_blob_id = Some(lb);
            }
        }
    }

    let orig_filename = path
        .file_name()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_else(|| format!("track.{}", parsed.format));

    idx.tracks.push(VaultMusicTrackRecord {
        id: format!("vtrk_{}", &blob_id[..16]),
        blob_id,
        orig_filename,
        title: parsed.title,
        artist: parsed.artist,
        album: parsed.album,
        track_number: parsed.track_number,
        duration_ms: parsed.duration_ms,
        size_bytes: sz,
        modified_ms: now_ms(),
        has_embedded_cover: parsed.has_embedded_cover,
        cover_blob_id,
        cover_ext,
        lrc_blob_id,
        format: parsed.format,
        sample_rate: parsed.sample_rate,
        bit_depth: parsed.bit_depth,
        bitrate_kbps: parsed.bitrate_kbps,
        channels: parsed.channels,
    });
    Ok(())
}

fn import_comic_series_into_vault(
    sess: &VaultSession,
    series: &ComicSeries,
    idx: &mut VaultIndex,
) -> Result<()> {
    let series_id = format!("vcms_{}", &generate_blob_id()[..16]);
    let mut vol_records = Vec::new();
    let ts = now_ms();

    for (vi, vol) in series.volumes.iter().enumerate() {
        let src = Path::new(&vol.abs_path);
        let blob_id = generate_blob_id();
        let (sz, page_count, orig_filename) = if vol.kind == "cbz" && src.is_file() {
            let sz = encrypt_file_to_blob(
                src,
                &vault_blob_path(&sess.library_root, &blob_id),
                &sess.data_key,
            )?;
            let fname = src
                .file_name()
                .map(|s| s.to_string_lossy().to_string())
                .unwrap_or_else(|| format!("{:03}.cbz", vi + 1));
            (sz, vol.page_count, fname)
        } else if src.is_dir() {
            let (cbz_bytes, pcnt) = pack_image_dir_to_cbz_bytes(src)?;
            let sz = encrypt_bytes_to_blob(
                &cbz_bytes,
                &vault_blob_path(&sess.library_root, &blob_id),
                &sess.data_key,
            )?;
            let safe_title: String = vol
                .title
                .chars()
                .map(|c| if "<>:\"/\\|?*".contains(c) { '_' } else { c })
                .collect();
            (sz, pcnt, format!("{:03} - {}.cbz", vi + 1, safe_title.trim()))
        } else {
            continue;
        };

        vol_records.push(VaultComicVolumeRecord {
            id: format!("vvol_{}", &blob_id[..16]),
            blob_id,
            orig_filename,
            title: vol.title.clone(),
            number_sort: vol.number_sort,
            page_count,
            size_bytes: sz,
            modified_ms: ts,
        });
    }

    if vol_records.is_empty() {
        return Err(anyhow!("未找到可加密的漫画章节"));
    }

    let mut cover_blob_id = None;
    let mut cover_ext = None;
    if series.cover_volume_kind == "file" {
        let cp = Path::new(&series.cover_volume_path);
        if cp.is_file() {
            if let Ok(bytes) = fs::read(cp) {
                if !bytes.is_empty() {
                    let (ext, _) = detect_image_format(&bytes, None);
                    let cb = generate_blob_id();
                    if encrypt_bytes_to_blob(
                        &bytes,
                        &vault_blob_path(&sess.library_root, &cb),
                        &sess.data_key,
                    )
                    .is_ok()
                    {
                        cover_blob_id = Some(cb);
                        cover_ext = Some(ext.to_string());
                    }
                }
            }
        }
    }

    idx.comics.push(VaultComicSeriesRecord {
        id: series_id,
        title: series.title.clone(),
        author: series.author.clone(),
        description: series.description.clone(),
        tags: series.tags.clone(),
        manga_rtl_hint: series.manga_rtl_hint,
        webtoon_hint: series.webtoon_hint,
        cover_blob_id,
        cover_ext,
        volumes: vol_records,
        modified_ms: ts,
    });
    Ok(())
}

pub fn import_paths_to_vault(paths: &[String], move_files: bool) -> Result<DropImportSummary> {
    let sess = active_session()?;
    let mut idx = load_index(&sess)?;
    let mut imported_music = 0u32;
    let mut imported_novels = 0u32;
    let mut imported_comics = 0u32;
    let mut skipped = 0u32;
    let mut to_remove_if_move: Vec<PathBuf> = Vec::new();

    for raw in paths {
        let p = Path::new(raw);
        if !p.exists() {
            skipped += 1;
            continue;
        }
        if p.is_file() {
            if let Some(fmt) = is_novel_ext(p) {
                if import_novel_file_into_vault(&sess, p, fmt, &mut idx).is_ok() {
                    imported_novels += 1;
                    if move_files {
                        to_remove_if_move.push(p.to_path_buf());
                    }
                } else {
                    skipped += 1;
                }
            } else if is_audio_ext(p) {
                if import_music_file_into_vault(&sess, p, &mut idx).is_ok() {
                    imported_music += 1;
                    if move_files {
                        to_remove_if_move.push(p.to_path_buf());
                        let lrc = p.with_extension("lrc");
                        if lrc.is_file() {
                            to_remove_if_move.push(lrc);
                        }
                    }
                } else {
                    skipped += 1;
                }
            } else if is_importable_comic_archive_ext(p) {
                let imported_ok = match prepare_imported_comic_archive(p) {
                    Ok(PreparedComicArchive::DirectSingleCbz) => {
                        let parent = p.parent().unwrap_or(p);
                        comic::scan_single_cbz_for_vault(parent, p)
                            .and_then(|series| import_comic_series_into_vault(&sess, &series, &mut idx))
                            .is_ok()
                    }
                    Ok(PreparedComicArchive::RepackedSingleCbz {
                        cbz_path,
                        _guard,
                        ..
                    }) => {
                        let parent = cbz_path.parent().unwrap_or(&cbz_path);
                        comic::scan_single_cbz_for_vault(parent, &cbz_path)
                            .and_then(|series| import_comic_series_into_vault(&sess, &series, &mut idx))
                            .is_ok()
                    }
                    Ok(PreparedComicArchive::PreparedSeriesDir {
                        series_dir,
                        _guard,
                        ..
                    }) => {
                        let parent = series_dir.parent().unwrap_or(&series_dir);
                        let list = comic::scan_single_dir_for_vault(parent, &series_dir);
                        let mut any = false;
                        for s in &list {
                            if import_comic_series_into_vault(&sess, s, &mut idx).is_ok() {
                                any = true;
                            }
                        }
                        any
                    }
                    Err(_) => false,
                };
                if imported_ok {
                    imported_comics += 1;
                    if move_files {
                        to_remove_if_move.push(p.to_path_buf());
                    }
                } else {
                    skipped += 1;
                }
            } else {
                skipped += 1;
            }
        } else if p.is_dir() {
            // 1. Check if directory is a comic series (or contains comic series)
            let parent = p.parent().unwrap_or(p);
            let comic_series = comic::scan_comics_dir(parent, p);
            // Also check `p` itself as a single series folder
            let direct_series = comic::scan_single_dir_for_vault(parent, p);
            let series_to_import = if !direct_series.is_empty() {
                direct_series
            } else {
                comic_series
            };

            let mut dir_imported_any = false;
            if !series_to_import.is_empty() {
                for s in &series_to_import {
                    if import_comic_series_into_vault(&sess, s, &mut idx).is_ok() {
                        imported_comics += 1;
                        dir_imported_any = true;
                    }
                }
            }

            // 2. Also scan any novels or audio files inside the dropped folder
            for entry in WalkDir::new(p)
                .follow_links(false)
                .into_iter()
                .filter_entry(|e| {
                    e.depth() == 0 || !is_hidden_or_junk(&e.file_name().to_string_lossy())
                })
                .flatten()
            {
                if !entry.file_type().is_file() {
                    continue;
                }
                let fp = entry.path();
                if let Some(fmt) = is_novel_ext(fp) {
                    if import_novel_file_into_vault(&sess, fp, fmt, &mut idx).is_ok() {
                        imported_novels += 1;
                        dir_imported_any = true;
                    }
                } else if is_audio_ext(fp) {
                    if import_music_file_into_vault(&sess, fp, &mut idx).is_ok() {
                        imported_music += 1;
                        dir_imported_any = true;
                    }
                }
            }

            if dir_imported_any {
                if move_files {
                    to_remove_if_move.push(p.to_path_buf());
                }
            } else {
                skipped += 1;
            }
        }
    }

    // Persist encrypted index BEFORE touching any source files!
    save_index(&sess, &idx)?;

    if move_files {
        for rm in to_remove_if_move {
            if rm.is_dir() {
                let _ = fs::remove_dir_all(&rm);
            } else if rm.is_file() {
                let _ = fs::remove_file(&rm);
            }
        }
    }

    Ok(DropImportSummary {
        imported_music,
        imported_novels,
        imported_comics,
        skipped,
    })
}

// ─────────────────────────────────────────────────────────────────────────────
// Delete & Export (Unhide back to Public Library) & Metadata Edit Inside Vault
// ─────────────────────────────────────────────────────────────────────────────

fn delete_blob_silent(root: &Path, blob_id: &str) {
    let p = vault_blob_path(root, blob_id);
    if p.is_file() {
        let _ = fs::remove_file(p);
    }
}

pub fn delete_vault_item(category: &str, item_id: &str) -> Result<bool> {
    let sess = active_session()?;
    let mut idx = load_index(&sess)?;
    let mut blobs_to_delete: Vec<String> = Vec::new();

    match category {
        "novel" => {
            if let Some(pos) = idx.novels.iter().position(|n| n.id == item_id) {
                let rec = idx.novels.remove(pos);
                blobs_to_delete.push(rec.blob_id);
                if let Some(cb) = rec.cover_blob_id {
                    blobs_to_delete.push(cb);
                }
            } else {
                return Ok(false);
            }
        }
        "comic" => {
            if let Some(pos) = idx.comics.iter().position(|c| c.id == item_id) {
                let rec = idx.comics.remove(pos);
                if let Some(cb) = rec.cover_blob_id {
                    blobs_to_delete.push(cb);
                }
                for v in rec.volumes {
                    blobs_to_delete.push(v.blob_id);
                }
            } else {
                return Ok(false);
            }
        }
        "music" => {
            if let Some(pos) = idx.tracks.iter().position(|t| t.id == item_id) {
                let rec = idx.tracks.remove(pos);
                blobs_to_delete.push(rec.blob_id);
                if let Some(cb) = rec.cover_blob_id {
                    blobs_to_delete.push(cb);
                }
                if let Some(lb) = rec.lrc_blob_id {
                    blobs_to_delete.push(lb);
                }
            } else {
                return Ok(false);
            }
        }
        _ => return Err(anyhow!("未知分类")),
    }

    save_index(&sess, &idx)?;
    for b in blobs_to_delete {
        delete_blob_silent(&sess.library_root, &b);
    }
    Ok(true)
}

fn unique_dest_path(dir: &Path, filename: &str) -> PathBuf {
    let candidate = dir.join(filename);
    if !candidate.exists() {
        return candidate;
    }
    let p = Path::new(filename);
    let stem = p
        .file_stem()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_else(|| "item".to_string());
    let ext = p.extension().and_then(|e| e.to_str());
    for n in 2..9999 {
        let name = match ext {
            Some(e) => format!("{} ({}).{}", stem, n, e),
            None => format!("{} ({})", stem, n),
        };
        let c = dir.join(name);
        if !c.exists() {
            return c;
        }
    }
    dir.join(format!("{}_{}", now_ms(), filename))
}

/// Decrypts a vault item cleanly back into the public library (`Novels/` / `Comics/` / `Music/`)
/// so it becomes visible in Public Mode and participates in cross-device sync again.
pub fn export_vault_item_to_public(
    category: &str,
    item_id: &str,
    remove_from_vault: bool,
) -> Result<String> {
    let sess = active_session()?;
    let idx = load_index(&sess)?;

    let out_path_str = match category {
        "novel" => {
            let rec = idx
                .novels
                .iter()
                .find(|n| n.id == item_id)
                .ok_or_else(|| anyhow!("未找到该隐私图书"))?;
            let dir = sess.library_root.join("Novels");
            fs::create_dir_all(&dir)?;
            let dest = unique_dest_path(&dir, &rec.orig_filename);
            decrypt_blob_to_file(
                &vault_blob_path(&sess.library_root, &rec.blob_id),
                &dest,
                &sess.data_key,
            )?;
            dest.to_string_lossy().to_string()
        }
        "comic" => {
            let rec = idx
                .comics
                .iter()
                .find(|c| c.id == item_id)
                .ok_or_else(|| anyhow!("未找到该隐私漫画"))?;
            let safe_dir_name: String = rec
                .title
                .chars()
                .map(|c| if "<>:\"/\\|?*".contains(c) { '_' } else { c })
                .collect();
            let base = sess.library_root.join("Comics");
            fs::create_dir_all(&base)?;
            let series_dir = unique_dest_path(&base, safe_dir_name.trim());
            fs::create_dir_all(&series_dir)?;

            for vol in &rec.volumes {
                let dest = unique_dest_path(&series_dir, &vol.orig_filename);
                decrypt_blob_to_file(
                    &vault_blob_path(&sess.library_root, &vol.blob_id),
                    &dest,
                    &sess.data_key,
                )?;
            }
            if let Some(ref cb) = rec.cover_blob_id {
                let ext = rec.cover_ext.as_deref().unwrap_or("jpg");
                let _ = decrypt_blob_to_file(
                    &vault_blob_path(&sess.library_root, cb),
                    &series_dir.join(format!("cover.{}", ext)),
                    &sess.data_key,
                );
            }
            let _ = comic::update_comic_series_metadata(
                &sess.library_root,
                &crate::core::util::normalize_rel_path(&sess.library_root, &series_dir),
                rec.title.clone(),
                rec.author.clone(),
                rec.description.clone(),
                rec.tags.clone(),
                rec.manga_rtl_hint,
                rec.webtoon_hint,
                None,
                None,
                false,
            );
            series_dir.to_string_lossy().to_string()
        }
        "music" => {
            let rec = idx
                .tracks
                .iter()
                .find(|t| t.id == item_id)
                .ok_or_else(|| anyhow!("未找到该隐私曲目"))?;
            let dir = sess.library_root.join("Music");
            fs::create_dir_all(&dir)?;
            let dest = unique_dest_path(&dir, &rec.orig_filename);
            decrypt_blob_to_file(
                &vault_blob_path(&sess.library_root, &rec.blob_id),
                &dest,
                &sess.data_key,
            )?;
            if let Some(ref lb) = rec.lrc_blob_id {
                let _ = decrypt_blob_to_file(
                    &vault_blob_path(&sess.library_root, lb),
                    &dest.with_extension("lrc"),
                    &sess.data_key,
                );
            }
            dest.to_string_lossy().to_string()
        }
        _ => return Err(anyhow!("未知分类")),
    };

    if remove_from_vault {
        let _ = delete_vault_item(category, item_id);
    }

    Ok(out_path_str)
}

/// Streams a single encrypted Vault novel or music track directly to an arbitrary external
/// `dest` path (NEVER touching Public Library, NEVER triggering sync, keeping the Vault original).
pub fn export_vault_single_file_to_path(
    category: &str,
    item_id: &str,
    dest: &Path,
) -> Result<u64> {
    let sess = active_session()?;
    let idx = load_index(&sess)?;
    let blob_id = match category {
        "novel" => idx
            .novels
            .iter()
            .find(|n| n.id == item_id)
            .map(|n| n.blob_id.clone())
            .ok_or_else(|| anyhow!("未找到该隐私图书"))?,
        "music" => idx
            .tracks
            .iter()
            .find(|t| t.id == item_id)
            .map(|t| t.blob_id.clone())
            .ok_or_else(|| anyhow!("未找到该隐私曲目"))?,
        _ => return Err(anyhow!("仅支持单文件导出小说或音乐")),
    };

    decrypt_blob_to_file(
        &vault_blob_path(&sess.library_root, &blob_id),
        dest,
        &sess.data_key,
    )?;
    let size = fs::metadata(dest).map(|m| m.len()).unwrap_or(0);
    Ok(size)
}

/// Streams an encrypted Vault comic series directly into a lossless `ZIP_STORED` `.zip` archive
/// wrapped in `<safe_title>/` (containing `ComicInfo.xml`, `cover.*`, and all chapter `.cbz` files).
/// Zero temp plaintext files on disk, zero touch on Public Library, zero sync triggered.
pub fn export_vault_comic_to_zip(series_id: &str, dest_zip: &Path) -> Result<u64> {
    use zip::write::SimpleFileOptions;
    use zip::{CompressionMethod, ZipWriter};

    let sess = active_session()?;
    let idx = load_index(&sess)?;
    let rec = idx
        .comics
        .iter()
        .find(|c| c.id == series_id)
        .ok_or_else(|| anyhow!("未找到该隐私漫画"))?;

    let safe_root: String = rec
        .title
        .trim()
        .chars()
        .map(|c| {
            if c.is_control() || matches!(c, '<' | '>' | ':' | '"' | '/' | '\\' | '|' | '?' | '*') {
                '_'
            } else {
                c
            }
        })
        .collect::<String>()
        .trim_matches(|c| c == '.' || c == ' ')
        .to_string();
    let folder = if safe_root.is_empty() || safe_root == "." || safe_root == ".." {
        "未命名漫画".to_string()
    } else {
        safe_root
    };

    if let Some(parent) = dest_zip.parent() {
        fs::create_dir_all(parent)?;
    }
    let tmp = dest_zip.with_extension(format!("aio_zip_{}.tmp", now_ms()));

    let write_res = (|| -> Result<()> {
        let out_file = File::create(&tmp)?;
        let mut writer = ZipWriter::new(out_file);
        let deflated = SimpleFileOptions::default().compression_method(CompressionMethod::Deflated);

        // 1. Embed ComicInfo.xml series metadata so re-importing preserves author/tags/reading direction
        let xml = crate::core::organizer::build_comic_info_xml_string(
            &rec.title,
            None,
            None,
            &rec.author,
            &rec.description,
            &rec.tags,
            rec.volumes.iter().map(|v| v.page_count).sum(),
            rec.manga_rtl_hint,
            rec.webtoon_hint,
        );
        writer.start_file(format!("{}/ComicInfo.xml", folder), deflated)?;
        writer.write_all(xml.as_bytes())?;

        // 2. Stream custom cover (if present)
        if let Some(ref cb) = rec.cover_blob_id {
            let cover_blob = vault_blob_path(&sess.library_root, cb);
            if cover_blob.is_file() {
                let ext = rec.cover_ext.as_deref().unwrap_or("jpg");
                let stored =
                    SimpleFileOptions::default().compression_method(CompressionMethod::Stored);
                writer.start_file(format!("{}/cover.{}", folder, ext), stored)?;
                decrypt_blob_to_writer(&cover_blob, &mut writer, &sess.data_key)?;
            }
        }

        // 3. Stream every chapter blob directly into ZIP_STORED entry
        let mut used_names: HashSet<String> = HashSet::new();
        for (i, vol) in rec.volumes.iter().enumerate() {
            let blob_path = vault_blob_path(&sess.library_root, &vol.blob_id);
            if !blob_path.is_file() {
                continue;
            }
            let raw_name = if vol.orig_filename.trim().is_empty() {
                format!("{:03}.cbz", i + 1)
            } else {
                vol.orig_filename.trim().to_string()
            };
            let clean_name: String = raw_name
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
            let mut final_name = if clean_name.is_empty() {
                format!("{:03}.cbz", i + 1)
            } else {
                clean_name
            };
            if !used_names.insert(final_name.to_ascii_lowercase()) {
                let p = Path::new(&final_name);
                let stem = p
                    .file_stem()
                    .map(|s| s.to_string_lossy().to_string())
                    .unwrap_or_else(|| format!("{:03}", i + 1));
                let ext = p.extension().and_then(|e| e.to_str()).unwrap_or("cbz");
                for dup in 2..10000 {
                    let cand = format!("{} ({}).{}", stem, dup, ext);
                    if used_names.insert(cand.to_ascii_lowercase()) {
                        final_name = cand;
                        break;
                    }
                }
            }

            let blob_len = fs::metadata(&blob_path).map(|m| m.len()).unwrap_or(0);
            let opts = SimpleFileOptions::default()
                .compression_method(CompressionMethod::Stored)
                .large_file(blob_len > 3_500_000_000);
            writer.start_file(format!("{}/{}", folder, final_name), opts)?;
            decrypt_blob_to_writer(&blob_path, &mut writer, &sess.data_key)?;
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
    let size = fs::metadata(dest_zip).map(|m| m.len()).unwrap_or(0);
    Ok(size)
}

#[allow(clippy::too_many_arguments)]
pub fn update_vault_comic_metadata(
    series_id: &str,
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
    let sess = active_session()?;
    let mut idx = load_index(&sess)?;
    let rec = idx
        .comics
        .iter_mut()
        .find(|c| c.id == series_id)
        .ok_or_else(|| anyhow!("未找到该隐私漫画"))?;

    rec.title = title.trim().to_string();
    rec.author = author.trim().to_string();
    rec.description = summary.trim().to_string();
    rec.tags = tags;
    rec.manga_rtl_hint = manga_rtl;
    rec.webtoon_hint = webtoon;
    rec.modified_ms = now_ms();

    let mut old_cover = None;
    if clear_cover {
        old_cover = rec.cover_blob_id.take();
        rec.cover_ext = None;
    } else if let Some(bytes) = cover_bytes {
        if !bytes.is_empty() {
            let (ext, _) = detect_image_format(&bytes, cover_ext.as_deref());
            let new_cb = generate_blob_id();
            encrypt_bytes_to_blob(
                &bytes,
                &vault_blob_path(&sess.library_root, &new_cb),
                &sess.data_key,
            )?;
            old_cover = rec.cover_blob_id.replace(new_cb);
            rec.cover_ext = Some(ext.to_string());
        }
    }

    save_index(&sess, &idx)?;
    if let Some(ob) = old_cover {
        delete_blob_silent(&sess.library_root, &ob);
    }
    Ok(true)
}

#[allow(clippy::too_many_arguments)]
pub fn update_vault_epub_metadata(
    novel_id: &str,
    title: String,
    author: String,
    description: String,
    tags: Vec<String>,
    cover_bytes: Option<Vec<u8>>,
    cover_ext: Option<String>,
) -> Result<bool> {
    let sess = active_session()?;
    let mut idx = load_index(&sess)?;
    let pos = idx
        .novels
        .iter()
        .position(|n| n.id == novel_id)
        .ok_or_else(|| anyhow!("未找到该隐私图书"))?;
    let cur_blob_id = idx.novels[pos].blob_id.clone();

    // Decrypt to private temp, apply standard EPUB OPF rewrite, re-encrypt, wipe temp
    let tmp_dir = std::env::temp_dir().join(format!("aio_vepub_{}", now_ms()));
    fs::create_dir_all(&tmp_dir)?;
    let tmp_epub = tmp_dir.join("book.epub");
    let res = (|| -> Result<()> {
        decrypt_blob_to_file(
            &vault_blob_path(&sess.library_root, &cur_blob_id),
            &tmp_epub,
            &sess.data_key,
        )?;
        novel::update_epub_metadata(
            &tmp_dir,
            tmp_epub.to_str().unwrap_or_default(),
            title.clone(),
            author.clone(),
            description,
            tags,
            cover_bytes.clone(),
            cover_ext,
        )?;
        let new_blob = generate_blob_id();
        let sz = encrypt_file_to_blob(
            &tmp_epub,
            &vault_blob_path(&sess.library_root, &new_blob),
            &sess.data_key,
        )?;
        let old_blob = {
            let rec = &mut idx.novels[pos];
            let ob = std::mem::replace(&mut rec.blob_id, new_blob);
            rec.title = title.trim().to_string();
            rec.author = author.trim().to_string();
            if cover_bytes.as_ref().map(|b| !b.is_empty()).unwrap_or(false) {
                rec.has_embedded_cover = true;
            }
            rec.size_bytes = sz;
            rec.modified_ms = now_ms();
            ob
        };
        save_index(&sess, &idx)?;
        delete_blob_silent(&sess.library_root, &old_blob);
        novel::clear_vault_caches();
        Ok(())
    })();
    let _ = fs::remove_dir_all(&tmp_dir);
    res?;
    Ok(true)
}

/// Replaces an existing Vault EPUB blob in-place (preserving `novel_id` and reading progress).
pub fn replace_vault_epub_from_file(
    novel_id: &str,
    staged_epub: &Path,
    title: &str,
    author: &str,
    has_cover: bool,
) -> Result<bool> {
    let sess = active_session()?;
    let mut idx = load_index(&sess)?;
    let pos = idx
        .novels
        .iter()
        .position(|n| n.id == novel_id)
        .ok_or_else(|| anyhow!("未找到该隐私图书"))?;

    let new_blob = generate_blob_id();
    let sz = encrypt_file_to_blob(
        staged_epub,
        &vault_blob_path(&sess.library_root, &new_blob),
        &sess.data_key,
    )?;
    let old_blob = {
        let rec = &mut idx.novels[pos];
        let ob = std::mem::replace(&mut rec.blob_id, new_blob);
        rec.title = title.trim().to_string();
        rec.author = author.trim().to_string();
        rec.has_embedded_cover = has_cover;
        rec.size_bytes = sz;
        rec.modified_ms = now_ms();
        ob
    };
    save_index(&sess, &idx)?;
    delete_blob_silent(&sess.library_root, &old_blob);
    novel::clear_vault_caches();
    Ok(true)
}

/// Returns the scanned `ComicSeries` record for a Vault comic so the organizer can inspect & edit it.
pub fn inspect_vault_comic_series(series_id: &str) -> Result<ComicSeries> {
    let scan = scan_vault_library()?;
    scan.comics
        .into_iter()
        .find(|c| c.id == series_id)
        .ok_or_else(|| anyhow!("未找到该隐私漫画"))
}

/// Replaces an existing Vault comic series in-place from a freshly staged series directory
/// (preserving `series_id` and reading progress while cleaning up old chapter/cover blobs).
pub fn replace_vault_comic_from_dir(series_id: &str, staged_series_dir: &Path) -> Result<bool> {
    let sess = active_session()?;
    let mut idx = load_index(&sess)?;
    let pos = idx
        .comics
        .iter()
        .position(|c| c.id == series_id)
        .ok_or_else(|| anyhow!("未找到该隐私漫画"))?;

    let parent = staged_series_dir.parent().unwrap_or(staged_series_dir);
    let scanned = comic::scan_single_dir_for_vault(parent, staged_series_dir);
    let series = scanned
        .into_iter()
        .next()
        .ok_or_else(|| anyhow!("整理后的漫画目录中没有有效章节"))?;

    let ts = now_ms();
    let mut new_vols = Vec::with_capacity(series.volumes.len());
    let mut newly_written_blobs: Vec<String> = Vec::new();

    for (vi, vol) in series.volumes.iter().enumerate() {
        let src = Path::new(&vol.abs_path);
        if !src.is_file() {
            continue;
        }
        let blob_id = generate_blob_id();
        let sz = match encrypt_file_to_blob(
            src,
            &vault_blob_path(&sess.library_root, &blob_id),
            &sess.data_key,
        ) {
            Ok(s) => s,
            Err(e) => {
                for b in &newly_written_blobs {
                    delete_blob_silent(&sess.library_root, b);
                }
                return Err(e);
            }
        };
        newly_written_blobs.push(blob_id.clone());
        let fname = src
            .file_name()
            .map(|s| s.to_string_lossy().to_string())
            .unwrap_or_else(|| format!("{:03}.cbz", vi + 1));
        new_vols.push(VaultComicVolumeRecord {
            id: format!("vvol_{}", &blob_id[..16]),
            blob_id,
            orig_filename: fname,
            title: vol.title.clone(),
            number_sort: vol.number_sort,
            page_count: vol.page_count,
            size_bytes: sz,
            modified_ms: ts,
        });
    }

    if new_vols.is_empty() {
        return Err(anyhow!("整理后的漫画没有有效章节"));
    }

    let mut new_cover_blob_id = None;
    let mut new_cover_ext = None;
    if series.cover_volume_kind == "file" {
        let cp = Path::new(&series.cover_volume_path);
        if cp.is_file() {
            if let Ok(bytes) = fs::read(cp) {
                if !bytes.is_empty() {
                    let (ext, _) = detect_image_format(&bytes, None);
                    let cb = generate_blob_id();
                    if encrypt_bytes_to_blob(
                        &bytes,
                        &vault_blob_path(&sess.library_root, &cb),
                        &sess.data_key,
                    )
                    .is_ok()
                    {
                        newly_written_blobs.push(cb.clone());
                        new_cover_blob_id = Some(cb);
                        new_cover_ext = Some(ext.to_string());
                    }
                }
            }
        }
    }

    let mut old_blobs: Vec<String> = Vec::new();
    {
        let rec = &mut idx.comics[pos];
        for v in &rec.volumes {
            old_blobs.push(v.blob_id.clone());
        }
        if let Some(oc) = rec.cover_blob_id.take() {
            old_blobs.push(oc);
        }
        rec.title = series.title;
        rec.author = series.author;
        rec.description = series.description;
        rec.tags = series.tags;
        rec.manga_rtl_hint = series.manga_rtl_hint;
        rec.webtoon_hint = series.webtoon_hint;
        rec.cover_blob_id = new_cover_blob_id;
        rec.cover_ext = new_cover_ext;
        rec.volumes = new_vols;
        rec.modified_ms = ts;
    }

    if let Err(e) = save_index(&sess, &idx) {
        for b in &newly_written_blobs {
            delete_blob_silent(&sess.library_root, b);
        }
        return Err(e);
    }

    for ob in old_blobs {
        delete_blob_silent(&sess.library_root, &ob);
    }
    comic::clear_vault_caches();
    Ok(true)
}

#[allow(clippy::too_many_arguments)]
pub fn update_vault_music_metadata(
    track_id: &str,
    title: String,
    artist: String,
    album: String,
    track_number: Option<u32>,
    cover_bytes: Option<Vec<u8>>,
    clear_cover: bool,
    lyrics_text: Option<String>,
) -> Result<bool> {
    let sess = active_session()?;
    let mut idx = load_index(&sess)?;
    let rec = idx
        .tracks
        .iter_mut()
        .find(|t| t.id == track_id)
        .ok_or_else(|| anyhow!("未找到该隐私曲目"))?;

    rec.title = title.trim().to_string();
    rec.artist = if artist.trim().is_empty() {
        "未知歌手".to_string()
    } else {
        artist.trim().to_string()
    };
    rec.album = if album.trim().is_empty() {
        "默认专辑".to_string()
    } else {
        album.trim().to_string()
    };
    rec.track_number = track_number;
    rec.modified_ms = now_ms();

    let mut old_blobs = Vec::new();
    if clear_cover {
        if let Some(ob) = rec.cover_blob_id.take() {
            old_blobs.push(ob);
        }
        rec.cover_ext = None;
        rec.has_embedded_cover = false;
    } else if let Some(bytes) = cover_bytes {
        if !bytes.is_empty() {
            let (ext, _) = detect_image_format(&bytes, None);
            let new_cb = generate_blob_id();
            encrypt_bytes_to_blob(
                &bytes,
                &vault_blob_path(&sess.library_root, &new_cb),
                &sess.data_key,
            )?;
            if let Some(ob) = rec.cover_blob_id.replace(new_cb) {
                old_blobs.push(ob);
            }
            rec.cover_ext = Some(ext.to_string());
        }
    }

    if let Some(lrc) = lyrics_text {
        if lrc.trim().is_empty() {
            if let Some(ol) = rec.lrc_blob_id.take() {
                old_blobs.push(ol);
            }
        } else {
            let new_lb = generate_blob_id();
            encrypt_bytes_to_blob(
                lrc.as_bytes(),
                &vault_blob_path(&sess.library_root, &new_lb),
                &sess.data_key,
            )?;
            if let Some(ol) = rec.lrc_blob_id.replace(new_lb) {
                old_blobs.push(ol);
            }
        }
    }

    save_index(&sess, &idx)?;
    for ob in old_blobs {
        delete_blob_silent(&sess.library_root, &ob);
    }
    Ok(true)
}

// ─────────────────────────────────────────────────────────────────────────────
// X25519 Sealed Vault-to-Vault Private Transfer Packages (.aiovpkg)
// ─────────────────────────────────────────────────────────────────────────────

struct TempDirGuard(PathBuf);

impl Drop for TempDirGuard {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct VaultPkgNovelMeta {
    orig_filename: String,
    title: String,
    author: String,
    format: String,
    main_entry: String,
    #[serde(default)]
    cover_entry: Option<String>,
    #[serde(default)]
    cover_ext: Option<String>,
    #[serde(default)]
    has_embedded_cover: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct VaultPkgComicVolumeMeta {
    orig_filename: String,
    title: String,
    #[serde(default)]
    number_sort: Option<f64>,
    page_count: u32,
    entry: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct VaultPkgComicMeta {
    title: String,
    author: String,
    description: String,
    tags: Vec<String>,
    manga_rtl_hint: bool,
    webtoon_hint: bool,
    #[serde(default)]
    cover_entry: Option<String>,
    #[serde(default)]
    cover_ext: Option<String>,
    volumes: Vec<VaultPkgComicVolumeMeta>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct VaultPkgMusicMeta {
    orig_filename: String,
    title: String,
    artist: String,
    album: String,
    #[serde(default)]
    track_number: Option<u32>,
    duration_ms: u64,
    #[serde(default)]
    has_embedded_cover: bool,
    main_entry: String,
    #[serde(default)]
    cover_entry: Option<String>,
    #[serde(default)]
    cover_ext: Option<String>,
    #[serde(default)]
    lrc_entry: Option<String>,
    format: String,
    #[serde(default)]
    sample_rate: Option<u32>,
    #[serde(default)]
    bit_depth: Option<u8>,
    #[serde(default)]
    bitrate_kbps: Option<u32>,
    #[serde(default)]
    channels: Option<u8>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct VaultPackageManifest {
    version: u32,
    category: String,
    #[serde(default)]
    novel: Option<VaultPkgNovelMeta>,
    #[serde(default)]
    comic: Option<VaultPkgComicMeta>,
    #[serde(default)]
    music: Option<VaultPkgMusicMeta>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct VaultSealedEnvelope {
    version: u32,
    eph_pub_b64: String,
    wrapped_pkg_key_b64: String,
    received_at_ms: i64,
}

fn derive_inbox_seal_key(
    shared: &[u8; 32],
    eph_pub: &[u8; 32],
    recv_pub: &[u8; 32],
) -> [u8; 32] {
    let mut mat = Vec::with_capacity(96);
    mat.extend_from_slice(shared);
    mat.extend_from_slice(eph_pub);
    mat.extend_from_slice(recv_pub);
    blake3::derive_key("aio-vault-inbox-seal-v1", &mat)
}

fn compute_file_blake3_and_len(path: &Path) -> Result<(u64, String)> {
    let mut f = File::open(path)?;
    let mut hasher = blake3::Hasher::new();
    let mut buf = vec![0u8; 64 * 1024];
    let mut total = 0u64;
    loop {
        let n = f.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
        total += n as u64;
    }
    Ok((total, hasher.finalize().to_hex().to_string()))
}

/// Streams a single unlocked Vault item (novel / comic / music + cover + lrc) into an
/// AIOV-encrypted transfer package at `dest_blob` using a fresh per-transfer 32-byte `pkg_key`.
/// Zero plaintext ever persists in the transfer outbox.
pub fn export_vault_item_to_encrypted_package(
    category: &str,
    item_id: &str,
    dest_blob: &Path,
) -> Result<(u64, String, [u8; 32])> {
    let sess = active_session()?;
    let idx = {
        let _g = vault_index_lock().lock().map_err(|_| anyhow!("索引锁异常"))?;
        load_index(&sess)?
    };

    let tmp_dir = std::env::temp_dir().join(format!(
        "aio_vpkg_exp_{}_{}",
        now_ms(),
        &generate_blob_id()[..8]
    ));
    fs::create_dir_all(&tmp_dir)?;
    let _guard = TempDirGuard(tmp_dir.clone());
    let tmp_zip_path = tmp_dir.join("pkg.zip");

    let stored = SimpleFileOptions::default().compression_method(CompressionMethod::Stored);
    let deflated = SimpleFileOptions::default().compression_method(CompressionMethod::Deflated);

    {
        let zip_file = File::create(&tmp_zip_path)?;
        let mut zw = ZipWriter::new(zip_file);

        let manifest = match category {
            "novel" => {
                let rec = idx
                    .novels
                    .iter()
                    .find(|n| n.id == item_id)
                    .ok_or_else(|| anyhow!("未找到该隐私图书"))?;
                let main_entry = format!("media/main.{}", rec.format);
                zw.start_file(&main_entry, stored)?;
                decrypt_blob_to_writer(
                    &vault_blob_path(&sess.library_root, &rec.blob_id),
                    &mut zw,
                    &sess.data_key,
                )?;

                let mut cover_entry = None;
                if let Some(ref cb) = rec.cover_blob_id {
                    let bp = vault_blob_path(&sess.library_root, cb);
                    if bp.is_file() {
                        let ext = rec.cover_ext.as_deref().unwrap_or("jpg");
                        let ce = format!("media/cover.{}", ext);
                        zw.start_file(&ce, stored)?;
                        decrypt_blob_to_writer(&bp, &mut zw, &sess.data_key)?;
                        cover_entry = Some(ce);
                    }
                }

                VaultPackageManifest {
                    version: 1,
                    category: "novel".to_string(),
                    novel: Some(VaultPkgNovelMeta {
                        orig_filename: rec.orig_filename.clone(),
                        title: rec.title.clone(),
                        author: rec.author.clone(),
                        format: rec.format.clone(),
                        main_entry,
                        cover_entry,
                        cover_ext: rec.cover_ext.clone(),
                        has_embedded_cover: rec.has_embedded_cover,
                    }),
                    comic: None,
                    music: None,
                }
            }
            "comic" => {
                let rec = idx
                    .comics
                    .iter()
                    .find(|c| c.id == item_id)
                    .ok_or_else(|| anyhow!("未找到该隐私漫画"))?;

                let mut vol_metas = Vec::with_capacity(rec.volumes.len());
                for (i, vol) in rec.volumes.iter().enumerate() {
                    let entry_name = format!("volumes/{:04}.cbz", i + 1);
                    zw.start_file(&entry_name, stored)?;
                    decrypt_blob_to_writer(
                        &vault_blob_path(&sess.library_root, &vol.blob_id),
                        &mut zw,
                        &sess.data_key,
                    )?;
                    vol_metas.push(VaultPkgComicVolumeMeta {
                        orig_filename: vol.orig_filename.clone(),
                        title: vol.title.clone(),
                        number_sort: vol.number_sort,
                        page_count: vol.page_count,
                        entry: entry_name,
                    });
                }

                let mut cover_entry = None;
                if let Some(ref cb) = rec.cover_blob_id {
                    let bp = vault_blob_path(&sess.library_root, cb);
                    if bp.is_file() {
                        let ext = rec.cover_ext.as_deref().unwrap_or("jpg");
                        let ce = format!("media/cover.{}", ext);
                        zw.start_file(&ce, stored)?;
                        decrypt_blob_to_writer(&bp, &mut zw, &sess.data_key)?;
                        cover_entry = Some(ce);
                    }
                }

                VaultPackageManifest {
                    version: 1,
                    category: "comic".to_string(),
                    novel: None,
                    comic: Some(VaultPkgComicMeta {
                        title: rec.title.clone(),
                        author: rec.author.clone(),
                        description: rec.description.clone(),
                        tags: rec.tags.clone(),
                        manga_rtl_hint: rec.manga_rtl_hint,
                        webtoon_hint: rec.webtoon_hint,
                        cover_entry,
                        cover_ext: rec.cover_ext.clone(),
                        volumes: vol_metas,
                    }),
                    music: None,
                }
            }
            "music" => {
                let rec = idx
                    .tracks
                    .iter()
                    .find(|t| t.id == item_id)
                    .ok_or_else(|| anyhow!("未找到该隐私曲目"))?;

                let main_entry = format!("media/main.{}", rec.format);
                zw.start_file(&main_entry, stored)?;
                decrypt_blob_to_writer(
                    &vault_blob_path(&sess.library_root, &rec.blob_id),
                    &mut zw,
                    &sess.data_key,
                )?;

                let mut cover_entry = None;
                if let Some(ref cb) = rec.cover_blob_id {
                    let bp = vault_blob_path(&sess.library_root, cb);
                    if bp.is_file() {
                        let ext = rec.cover_ext.as_deref().unwrap_or("jpg");
                        let ce = format!("media/cover.{}", ext);
                        zw.start_file(&ce, stored)?;
                        decrypt_blob_to_writer(&bp, &mut zw, &sess.data_key)?;
                        cover_entry = Some(ce);
                    }
                }

                let mut lrc_entry = None;
                if let Some(ref lb) = rec.lrc_blob_id {
                    let bp = vault_blob_path(&sess.library_root, lb);
                    if bp.is_file() {
                        let le = "media/lyrics.lrc".to_string();
                        zw.start_file(&le, deflated)?;
                        decrypt_blob_to_writer(&bp, &mut zw, &sess.data_key)?;
                        lrc_entry = Some(le);
                    }
                }

                VaultPackageManifest {
                    version: 1,
                    category: "music".to_string(),
                    novel: None,
                    comic: None,
                    music: Some(VaultPkgMusicMeta {
                        orig_filename: rec.orig_filename.clone(),
                        title: rec.title.clone(),
                        artist: rec.artist.clone(),
                        album: rec.album.clone(),
                        track_number: rec.track_number,
                        duration_ms: rec.duration_ms,
                        has_embedded_cover: rec.has_embedded_cover,
                        main_entry,
                        cover_entry,
                        cover_ext: rec.cover_ext.clone(),
                        lrc_entry,
                        format: rec.format.clone(),
                        sample_rate: rec.sample_rate,
                        bit_depth: rec.bit_depth,
                        bitrate_kbps: rec.bitrate_kbps,
                        channels: rec.channels,
                    }),
                }
            }
            _ => return Err(anyhow!("未知隐私作品类型")),
        };

        let manifest_bytes = serde_json::to_vec(&manifest)?;
        zw.start_file("manifest.json", deflated)?;
        zw.write_all(&manifest_bytes)?;
        zw.finish()?;
    }

    let mut pkg_key = [0u8; 32];
    rand::thread_rng().fill_bytes(&mut pkg_key);
    encrypt_file_to_blob(&tmp_zip_path, dest_blob, &pkg_key)?;
    let (blob_size, blake3_hex) = compute_file_blake3_and_len(dest_blob)?;
    Ok((blob_size, blake3_hex, pkg_key))
}

/// O(1) zero-plaintext sealing for a LOCKED receiver: wraps only the 32-byte `pkg_key`
/// using ephemeral X25519 ECDH against the receiver's `inbox_pub_key_b64` and moves the
/// already-encrypted `.aiovpkg` blob into `.aio_vault/inbox_sealed/`.
pub fn seal_incoming_vault_package(
    library_root: &Path,
    encrypted_pkg_tmp: &Path,
    pkg_key: &[u8; 32],
) -> Result<()> {
    let recv_pub_bytes = read_inbox_public_key(library_root)?;
    let recv_pub = PublicKey::from(recv_pub_bytes);

    let mut eph_sk_bytes = [0u8; 32];
    rand::thread_rng().fill_bytes(&mut eph_sk_bytes);
    let eph_sk = StaticSecret::from(eph_sk_bytes);
    let eph_pub = PublicKey::from(&eph_sk);
    let shared = eph_sk.diffie_hellman(&recv_pub);
    let seal_key = derive_inbox_seal_key(shared.as_bytes(), eph_pub.as_bytes(), &recv_pub_bytes);

    let cipher = XChaCha20Poly1305::new((&seal_key).into());
    let mut nonce = [0u8; 24];
    rand::thread_rng().fill_bytes(&mut nonce);
    let ct = cipher
        .encrypt(
            XNonce::from_slice(&nonce),
            Payload {
                msg: pkg_key,
                aad: b"aio-vault-inbox-pkgkey-v1",
            },
        )
        .map_err(|_| anyhow!("隐私投递包封箱加密失败"))?;
    let mut wrapped = Vec::with_capacity(24 + ct.len());
    wrapped.extend_from_slice(&nonce);
    wrapped.extend_from_slice(&ct);

    for b in &mut eph_sk_bytes {
        unsafe { std::ptr::write_volatile(b, 0) };
    }

    let sealed_dir = vault_inbox_sealed_dir(library_root);
    fs::create_dir_all(&sealed_dir)?;
    let seal_id = format!("vs_{}_{}", now_ms(), &generate_blob_id()[..10]);
    let pkg_dest = sealed_dir.join(format!("{}.aiovpkg", seal_id));
    let key_dest = sealed_dir.join(format!("{}.key.json", seal_id));

    if fs::rename(encrypted_pkg_tmp, &pkg_dest).is_err() {
        fs::copy(encrypted_pkg_tmp, &pkg_dest)?;
        let _ = fs::remove_file(encrypted_pkg_tmp);
    }

    let envelope = VaultSealedEnvelope {
        version: 1,
        eph_pub_b64: URL_SAFE_NO_PAD.encode(eph_pub.as_bytes()),
        wrapped_pkg_key_b64: URL_SAFE_NO_PAD.encode(wrapped),
        received_at_ms: now_ms(),
    };
    let env_json = serde_json::to_vec(&envelope)?;
    if let Err(e) = atomic_write_bytes(&key_dest, &env_json) {
        let _ = fs::remove_file(&pkg_dest);
        return Err(e);
    }
    Ok(())
}

/// Decrypts an incoming `.aiovpkg` using `pkg_key` and streams every contained asset directly
/// into the active unlocked Vault under the receiver's own `DataKey`.
pub fn import_vault_package_file(encrypted_pkg_path: &Path, pkg_key: &[u8; 32]) -> Result<bool> {
    let sess = active_session()?;
    import_vault_package_file_with_session(&sess, encrypted_pkg_path, pkg_key)
}

fn import_vault_package_file_with_session(
    sess: &VaultSession,
    encrypted_pkg_path: &Path,
    pkg_key: &[u8; 32],
) -> Result<bool> {
    let tmp_dir = std::env::temp_dir().join(format!(
        "aio_vpkg_imp_{}_{}",
        now_ms(),
        &generate_blob_id()[..8]
    ));
    fs::create_dir_all(&tmp_dir)?;
    let _guard = TempDirGuard(tmp_dir.clone());
    let tmp_zip = tmp_dir.join("pkg.zip");
    decrypt_blob_to_file(encrypted_pkg_path, &tmp_zip, pkg_key)?;

    let mut archive = ZipArchive::new(File::open(&tmp_zip)?)?;
    let manifest: VaultPackageManifest = {
        let mut mf = archive.by_name("manifest.json")?;
        let mut buf = Vec::new();
        mf.read_to_end(&mut buf)?;
        serde_json::from_slice(&buf)?
    };

    let mut created_blobs: Vec<String> = Vec::new();
    let import_res = (|| -> Result<()> {
        let ts = now_ms();
        match manifest.category.as_str() {
            "novel" => {
                let m = manifest
                    .novel
                    .ok_or_else(|| anyhow!("隐私图书包缺少元数据"))?;
                let blob_id = generate_blob_id();
                let sz = {
                    let entry = archive.by_name(&m.main_entry)?;
                    let len = entry.size();
                    encrypt_reader_to_blob(
                        entry,
                        len,
                        &vault_blob_path(&sess.library_root, &blob_id),
                        &sess.data_key,
                    )?
                };
                created_blobs.push(blob_id.clone());

                let mut cover_blob_id = None;
                if let Some(ref ce) = m.cover_entry {
                    if let Ok(entry) = archive.by_name(ce) {
                        let len = entry.size();
                        let cb = generate_blob_id();
                        if encrypt_reader_to_blob(
                            entry,
                            len,
                            &vault_blob_path(&sess.library_root, &cb),
                            &sess.data_key,
                        )
                        .is_ok()
                        {
                            created_blobs.push(cb.clone());
                            cover_blob_id = Some(cb);
                        }
                    }
                }

                let rec = VaultNovelRecord {
                    id: format!("vnvl_{}", &blob_id[..16]),
                    blob_id,
                    orig_filename: m.orig_filename,
                    title: m.title,
                    author: m.author,
                    format: m.format,
                    cover_blob_id,
                    cover_ext: m.cover_ext,
                    has_embedded_cover: m.has_embedded_cover,
                    size_bytes: sz,
                    modified_ms: ts,
                };
                let _g = vault_index_lock().lock().map_err(|_| anyhow!("索引锁异常"))?;
                let mut idx = load_index(sess)?;
                idx.novels.push(rec);
                save_index(sess, &idx)?;
            }
            "comic" => {
                let m = manifest
                    .comic
                    .ok_or_else(|| anyhow!("隐私漫画包缺少元数据"))?;
                let series_id = format!("vcms_{}", &generate_blob_id()[..16]);
                let mut vol_records = Vec::with_capacity(m.volumes.len());

                for vm in m.volumes {
                    let blob_id = generate_blob_id();
                    let sz = {
                        let entry = archive.by_name(&vm.entry)?;
                        let len = entry.size();
                        encrypt_reader_to_blob(
                            entry,
                            len,
                            &vault_blob_path(&sess.library_root, &blob_id),
                            &sess.data_key,
                        )?
                    };
                    created_blobs.push(blob_id.clone());
                    vol_records.push(VaultComicVolumeRecord {
                        id: format!("vvol_{}", &blob_id[..16]),
                        blob_id,
                        orig_filename: vm.orig_filename,
                        title: vm.title,
                        number_sort: vm.number_sort,
                        page_count: vm.page_count,
                        size_bytes: sz,
                        modified_ms: ts,
                    });
                }

                if vol_records.is_empty() {
                    return Err(anyhow!("隐私漫画包内没有章节"));
                }

                let mut cover_blob_id = None;
                if let Some(ref ce) = m.cover_entry {
                    if let Ok(entry) = archive.by_name(ce) {
                        let len = entry.size();
                        let cb = generate_blob_id();
                        if encrypt_reader_to_blob(
                            entry,
                            len,
                            &vault_blob_path(&sess.library_root, &cb),
                            &sess.data_key,
                        )
                        .is_ok()
                        {
                            created_blobs.push(cb.clone());
                            cover_blob_id = Some(cb);
                        }
                    }
                }

                let rec = VaultComicSeriesRecord {
                    id: series_id,
                    title: m.title,
                    author: m.author,
                    description: m.description,
                    tags: m.tags,
                    manga_rtl_hint: m.manga_rtl_hint,
                    webtoon_hint: m.webtoon_hint,
                    cover_blob_id,
                    cover_ext: m.cover_ext,
                    volumes: vol_records,
                    modified_ms: ts,
                };
                let _g = vault_index_lock().lock().map_err(|_| anyhow!("索引锁异常"))?;
                let mut idx = load_index(sess)?;
                idx.comics.push(rec);
                save_index(sess, &idx)?;
            }
            "music" => {
                let m = manifest
                    .music
                    .ok_or_else(|| anyhow!("隐私音乐包缺少元数据"))?;
                let blob_id = generate_blob_id();
                let sz = {
                    let entry = archive.by_name(&m.main_entry)?;
                    let len = entry.size();
                    encrypt_reader_to_blob(
                        entry,
                        len,
                        &vault_blob_path(&sess.library_root, &blob_id),
                        &sess.data_key,
                    )?
                };
                created_blobs.push(blob_id.clone());

                let mut cover_blob_id = None;
                if let Some(ref ce) = m.cover_entry {
                    if let Ok(entry) = archive.by_name(ce) {
                        let len = entry.size();
                        let cb = generate_blob_id();
                        if encrypt_reader_to_blob(
                            entry,
                            len,
                            &vault_blob_path(&sess.library_root, &cb),
                            &sess.data_key,
                        )
                        .is_ok()
                        {
                            created_blobs.push(cb.clone());
                            cover_blob_id = Some(cb);
                        }
                    }
                }

                let mut lrc_blob_id = None;
                if let Some(ref le) = m.lrc_entry {
                    if let Ok(entry) = archive.by_name(le) {
                        let len = entry.size();
                        let lb = generate_blob_id();
                        if encrypt_reader_to_blob(
                            entry,
                            len,
                            &vault_blob_path(&sess.library_root, &lb),
                            &sess.data_key,
                        )
                        .is_ok()
                        {
                            created_blobs.push(lb.clone());
                            lrc_blob_id = Some(lb);
                        }
                    }
                }

                let rec = VaultMusicTrackRecord {
                    id: format!("vtrk_{}", &blob_id[..16]),
                    blob_id,
                    orig_filename: m.orig_filename,
                    title: m.title,
                    artist: m.artist,
                    album: m.album,
                    track_number: m.track_number,
                    duration_ms: m.duration_ms,
                    size_bytes: sz,
                    modified_ms: ts,
                    has_embedded_cover: m.has_embedded_cover,
                    cover_blob_id,
                    cover_ext: m.cover_ext,
                    lrc_blob_id,
                    format: m.format,
                    sample_rate: m.sample_rate,
                    bit_depth: m.bit_depth,
                    bitrate_kbps: m.bitrate_kbps,
                    channels: m.channels,
                };
                let _g = vault_index_lock().lock().map_err(|_| anyhow!("索引锁异常"))?;
                let mut idx = load_index(sess)?;
                idx.tracks.push(rec);
                save_index(sess, &idx)?;
            }
            _ => return Err(anyhow!("未知隐私作品包类型")),
        }
        Ok(())
    })();

    if let Err(e) = import_res {
        for b in created_blobs {
            delete_blob_silent(&sess.library_root, &b);
        }
        return Err(e);
    }

    Ok(true)
}

/// Unseals and imports all pending packages in `.aio_vault/inbox_sealed/` using the
/// unlocked Vault's X25519 private key. Called automatically right after unlocking.
pub fn drain_sealed_inbox() -> Result<u32> {
    let sess = active_session()?;
    let sealed_dir = vault_inbox_sealed_dir(&sess.library_root);
    if !sealed_dir.is_dir() {
        return Ok(0);
    }

    let mp = vault_meta_path(&sess.library_root);
    let meta: VaultMetaFile = serde_json::from_slice(&fs::read(&mp)?)?;
    let (Some(pub_b64), Some(wrapped_priv_b64)) =
        (meta.inbox_pub_key_b64, meta.wrapped_inbox_priv_key_b64)
    else {
        return Ok(0);
    };
    let pub_vec = URL_SAFE_NO_PAD
        .decode(pub_b64.trim())
        .map_err(|_| anyhow!("收件公钥损坏"))?;
    if pub_vec.len() != 32 {
        return Err(anyhow!("收件公钥长度异常"));
    }
    let mut recv_pub = [0u8; 32];
    recv_pub.copy_from_slice(&pub_vec);
    let mut recv_priv_bytes = unwrap_inbox_priv_key(&sess.data_key, &wrapped_priv_b64)?;
    let recv_sk = StaticSecret::from(recv_priv_bytes);
    for b in &mut recv_priv_bytes {
        unsafe { std::ptr::write_volatile(b, 0) };
    }

    let mut key_files: Vec<PathBuf> = fs::read_dir(&sealed_dir)?
        .flatten()
        .map(|e| e.path())
        .filter(|p| {
            p.is_file()
                && p.file_name()
                    .and_then(|n| n.to_str())
                    .map(|n| n.ends_with(".key.json"))
                    .unwrap_or(false)
        })
        .collect();
    key_files.sort();

    let mut imported_count = 0u32;
    for key_path in key_files {
        let Some(fname) = key_path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        let Some(stem) = fname.strip_suffix(".key.json") else {
            continue;
        };
        let pkg_path = sealed_dir.join(format!("{}.aiovpkg", stem));
        if !pkg_path.is_file() {
            let _ = fs::remove_file(&key_path);
            continue;
        }

        let env_res = (|| -> Result<[u8; 32]> {
            let env: VaultSealedEnvelope = serde_json::from_slice(&fs::read(&key_path)?)?;
            let eph_vec = URL_SAFE_NO_PAD
                .decode(env.eph_pub_b64.trim())
                .map_err(|_| anyhow!("临时公钥无效"))?;
            if eph_vec.len() != 32 {
                return Err(anyhow!("临时公钥长度异常"));
            }
            let mut eph_pub = [0u8; 32];
            eph_pub.copy_from_slice(&eph_vec);

            let wrapped_raw = URL_SAFE_NO_PAD
                .decode(env.wrapped_pkg_key_b64.trim())
                .map_err(|_| anyhow!("封箱密文无效"))?;
            if wrapped_raw.len() < 24 + 32 + 16 {
                return Err(anyhow!("封箱密文长度异常"));
            }
            let shared = recv_sk.diffie_hellman(&PublicKey::from(eph_pub));
            let seal_key = derive_inbox_seal_key(shared.as_bytes(), &eph_pub, &recv_pub);
            let cipher = XChaCha20Poly1305::new((&seal_key).into());
            let pt = cipher
                .decrypt(
                    XNonce::from_slice(&wrapped_raw[..24]),
                    Payload {
                        msg: &wrapped_raw[24..],
                        aad: b"aio-vault-inbox-pkgkey-v1",
                    },
                )
                .map_err(|_| anyhow!("解封隐私投递包密钥失败"))?;
            if pt.len() != 32 {
                return Err(anyhow!("解封包密钥长度异常"));
            }
            let mut pkg_key = [0u8; 32];
            pkg_key.copy_from_slice(&pt);
            Ok(pkg_key)
        })();

        let Ok(mut pkg_key) = env_res else {
            continue;
        };
        let imp = import_vault_package_file_with_session(&sess, &pkg_path, &pkg_key);
        for b in &mut pkg_key {
            unsafe { std::ptr::write_volatile(b, 0) };
        }
        if imp.is_ok() {
            let _ = fs::remove_file(&key_path);
            let _ = fs::remove_file(&pkg_path);
            imported_count += 1;
        }
    }

    Ok(imported_count)
}

#[cfg(test)]
pub(crate) fn test_vault_lock_for_external() -> std::sync::MutexGuard<'static, ()> {
    tests::test_vault_guard()
}

#[cfg(test)]
mod tests {
    use super::*;

    static TEST_VAULT_MUTEX: OnceLock<Mutex<()>> = OnceLock::new();

    pub(super) fn test_vault_guard() -> std::sync::MutexGuard<'static, ()> {
        TEST_VAULT_MUTEX
            .get_or_init(|| Mutex::new(()))
            .lock()
            .unwrap_or_else(|e| e.into_inner())
    }

    #[test]
    fn chunked_encryption_supports_exact_random_access_ranges_and_tamper_detection() {
        let dir = std::env::temp_dir().join(format!("aio_vault_chunk_test_{}", now_ms()));
        fs::create_dir_all(&dir).unwrap();
        let blob = dir.join("payload.aiov");
        let mut key = [0u8; 32];
        rand::thread_rng().fill_bytes(&mut key);

        // ~150 KB payload spanning 3 encrypted 64 KB chunks
        let payload: Vec<u8> = (0..150_000usize).map(|i| ((i * 31 + 7) % 251) as u8).collect();
        encrypt_bytes_to_blob(&payload, &blob, &key).unwrap();

        let full = decrypt_blob_all(&blob, &key).unwrap();
        assert_eq!(full, payload);

        // Cross-chunk range read spanning chunk 0 -> chunk 1 -> chunk 2
        let (total, slice) = decrypt_blob_range(&blob, &key, 60_000, 140_000).unwrap();
        assert_eq!(total, payload.len() as u64);
        assert_eq!(slice, &payload[60_000..=140_000]);

        // Tamper 1 byte -> MUST fail Poly1305 authentication
        let mut tampered = fs::read(&blob).unwrap();
        let last_idx = tampered.len() - 1;
        tampered[last_idx] ^= 0x55;
        fs::write(&blob, &tampered).unwrap();
        assert!(decrypt_blob_all(&blob, &key).is_err());

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn vault_setup_unlock_change_passphrase_import_read_export_and_lock() {
        let _lock = test_vault_guard();
        let root = std::env::temp_dir().join(format!("aio_vault_e2e_test_{}", now_ms()));
        fs::create_dir_all(root.join("Novels")).unwrap();
        let src_dir = root.join("src_in");
        fs::create_dir_all(&src_dir).unwrap();
        let txt_path = src_dir.join("secret_story.txt");
        fs::write(&txt_path, "第一章 隐秘起点\n这是一段只有解锁保险柜才能读到的密文内容。").unwrap();

        assert!(!is_configured(&root));
        let raw_key = setup_vault(&root, "myPass123").unwrap();
        assert_eq!(raw_key.len(), 32);
        assert!(is_configured(&root));
        assert!(is_unlocked());

        // Import into vault with copy mode
        let summary = import_paths_to_vault(&[txt_path.to_string_lossy().to_string()], false).unwrap();
        assert_eq!(summary.imported_novels, 1);

        let scanned = scan_vault_library().unwrap();
        assert_eq!(scanned.novels.len(), 1);
        assert!(scanned.novels[0].abs_path.starts_with("aiov://"));

        // Verify plaintext filename does NOT exist inside .aio_vault
        for ent in WalkDir::new(vault_dir(&root)).into_iter().flatten() {
            let name = ent.file_name().to_string_lossy();
            assert!(!name.contains("secret_story"));
        }

        // Write & read encrypted vault state
        write_vault_state_json(r#"{"novelProgress":{"vnvl_1":{"chapterIndex":2}}}"#).unwrap();
        assert!(read_vault_state_json().unwrap().contains("chapterIndex"));

        // Lock -> reading blobs MUST fail immediately
        lock_vault();
        assert!(!is_unlocked());
        assert!(read_vault_blob_bytes(&scanned.novels[0].abs_path).is_err());

        // Wrong password rejected; right password & raw key restore cleanly
        assert!(unlock_with_passphrase(&root, "wrongPass").unwrap().is_none());
        assert!(unlock_with_raw_key(&root, &raw_key).unwrap());
        assert!(is_unlocked());

        // Change passphrase without re-encrypting blobs
        assert!(change_passphrase(&root, "myPass123", "newPass456").unwrap());
        lock_vault();
        assert!(unlock_with_passphrase(&root, "myPass123").unwrap().is_none());
        assert!(unlock_with_passphrase(&root, "newPass456").unwrap().is_some());

        // Export back to public library & remove from vault
        let exported = export_vault_item_to_public("novel", &scanned.novels[0].id, true).unwrap();
        assert!(Path::new(&exported).is_file());
        assert!(scan_vault_library().unwrap().novels.is_empty());

        lock_vault();
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn x25519_sealed_vault_package_transfers_between_two_independent_vaults_while_receiver_locked() {
        let _lock = test_vault_guard();
        let base = std::env::temp_dir().join(format!("aio_vault_x25519_test_{}", now_ms()));
        let root_a = base.join("device_a");
        let root_b = base.join("device_b");
        fs::create_dir_all(&root_a).unwrap();
        fs::create_dir_all(&root_b).unwrap();

        let src_txt = base.join("confidential_note.txt");
        let secret_body = "机密章节\n跨设备独立密钥保险柜无痕互传验证内容 1234567890。";
        fs::write(&src_txt, secret_body).unwrap();

        // 1. Setup Device B's Vault with its own independent passphrase & DataKey, then LOCK it
        let _key_b = setup_vault(&root_b, "deviceB_pass").unwrap();
        assert!(has_inbox_public_key(&root_b));
        lock_vault();
        assert!(!is_unlocked());

        // 2. Setup Device A's Vault with a completely different passphrase & DataKey, import item
        let _key_a = setup_vault(&root_a, "deviceA_pass").unwrap();
        let imp = import_paths_to_vault(&[src_txt.to_string_lossy().to_string()], false).unwrap();
        assert_eq!(imp.imported_novels, 1);
        let scan_a = scan_vault_library().unwrap();
        assert_eq!(scan_a.novels.len(), 1);
        let item_id_a = scan_a.novels[0].id.clone();

        // 3. Export from Device A into an encrypted transfer blob (zero plaintext in outbox)
        let outbox_blob = base.join("vdrp_test.blob");
        let (blob_sz, blake3_hex, pkg_key) =
            export_vault_item_to_encrypted_package("novel", &item_id_a, &outbox_blob).unwrap();
        assert!(blob_sz > 64);
        assert_eq!(blake3_hex.len(), 64);
        let raw_blob = fs::read(&outbox_blob).unwrap();
        assert!(!raw_blob.windows("机密章节".len()).any(|w| w == "机密章节".as_bytes()));

        // 4. Lock Device A so NO vault is unlocked at all, then seal incoming package for LOCKED Device B
        lock_vault();
        assert!(!is_unlocked());
        let recv_tmp = base.join("recv_tmp.aiovpkg");
        fs::copy(&outbox_blob, &recv_tmp).unwrap();
        seal_incoming_vault_package(&root_b, &recv_tmp, &pkg_key).unwrap();
        assert!(!recv_tmp.exists());

        // Verify Device B's sealed inbox holds the encrypted file without any plaintext
        let sealed_files: Vec<_> = fs::read_dir(vault_inbox_sealed_dir(&root_b))
            .unwrap()
            .flatten()
            .collect();
        assert_eq!(sealed_files.len(), 2); // .aiovpkg + .key.json

        // Even changing Device B's passphrase before unlocking must NOT break sealed inbox!
        assert!(change_passphrase(&root_b, "deviceB_pass", "deviceB_pass_v2").unwrap());

        // 5. Unlock Device B with its new passphrase and auto-drain sealed inbox
        assert!(unlock_with_passphrase(&root_b, "deviceB_pass_v2")
            .unwrap()
            .is_some());
        let drained = drain_sealed_inbox().unwrap();
        assert_eq!(drained, 1);
        assert_eq!(drain_sealed_inbox().unwrap(), 0);

        // 6. Verify Device B now owns the exact decrypted content under its own DataKey
        let scan_b = scan_vault_library().unwrap();
        assert_eq!(scan_b.novels.len(), 1);
        assert_eq!(scan_b.novels[0].title, scan_a.novels[0].title);
        let bytes_b = read_vault_blob_bytes(&scan_b.novels[0].abs_path).unwrap();
        assert_eq!(String::from_utf8(bytes_b).unwrap(), secret_body);

        lock_vault();
        let _ = fs::remove_dir_all(&base);
    }
}

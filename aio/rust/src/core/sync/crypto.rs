use anyhow::{anyhow, Result};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine as _};
use chacha20poly1305::{
    aead::{Aead, KeyInit},
    XChaCha20Poly1305, XNonce,
};
use rand::RngCore;
use serde::{de::DeserializeOwned, Serialize};

pub fn generate_family_key() -> String {
    let mut key = [0u8; 32];
    rand::thread_rng().fill_bytes(&mut key);
    URL_SAFE_NO_PAD.encode(key)
}

fn decode_family_key(family_key_b64: &str) -> Result<[u8; 32]> {
    let raw = URL_SAFE_NO_PAD
        .decode(family_key_b64.trim())
        .map_err(|_| anyhow!("无效的家庭主密钥格式"))?;
    if raw.len() != 32 {
        return Err(anyhow!("家庭主密钥长度必须为 32 字节"));
    }
    let mut out = [0u8; 32];
    out.copy_from_slice(&raw);
    Ok(out)
}

/// Derives a 64-hex-char Bearer auth token from the family key.
/// The VPS never learns the actual encryption key.
pub fn derive_auth_token(family_key_b64: &str) -> Result<String> {
    let key = decode_family_key(family_key_b64)?;
    let derived = blake3::derive_key("aio-v1-coordinator-auth-token", &key);
    Ok(derived.iter().map(|b| format!("{:02x}", b)).collect())
}

fn derive_aead_cipher(family_key_b64: &str) -> Result<XChaCha20Poly1305> {
    let key = decode_family_key(family_key_b64)?;
    let enc_key = blake3::derive_key("aio-v1-e2ee-xchacha20poly1305", &key);
    Ok(XChaCha20Poly1305::new(&enc_key.into()))
}

pub fn encrypt_str(family_key_b64: &str, plaintext: &str) -> Result<String> {
    let cipher = derive_aead_cipher(family_key_b64)?;
    let mut nonce_bytes = [0u8; 24];
    rand::thread_rng().fill_bytes(&mut nonce_bytes);
    let nonce = XNonce::from_slice(&nonce_bytes);
    let ct = cipher
        .encrypt(nonce, plaintext.as_bytes())
        .map_err(|_| anyhow!("加密失败"))?;
    let mut combined = Vec::with_capacity(24 + ct.len());
    combined.extend_from_slice(&nonce_bytes);
    combined.extend_from_slice(&ct);
    Ok(URL_SAFE_NO_PAD.encode(combined))
}

pub fn decrypt_str(family_key_b64: &str, encoded: &str) -> Result<String> {
    let cipher = derive_aead_cipher(family_key_b64)?;
    let raw = URL_SAFE_NO_PAD
        .decode(encoded.trim())
        .map_err(|_| anyhow!("密文编码无效"))?;
    if raw.len() < 25 {
        return Err(anyhow!("密文长度异常"));
    }
    let nonce = XNonce::from_slice(&raw[..24]);
    let pt = cipher
        .decrypt(nonce, &raw[24..])
        .map_err(|_| anyhow!("解密失败：主密钥不匹配或数据已损坏"))?;
    String::from_utf8(pt).map_err(|_| anyhow!("明文 UTF-8 解析失败"))
}

pub fn encrypt_json<T: Serialize>(family_key_b64: &str, val: &T) -> Result<String> {
    let s = serde_json::to_string(val)?;
    encrypt_str(family_key_b64, &s)
}

pub fn decrypt_json<T: DeserializeOwned>(family_key_b64: &str, encoded: &str) -> Result<T> {
    let s = decrypt_str(family_key_b64, encoded)?;
    Ok(serde_json::from_str(&s)?)
}

pub fn build_pairing_uri(server_url: &str, relay_url: &str, family_key: &str) -> String {
    format!(
        "aio://pair?s={}&r={}&k={}",
        urlencoding::encode(server_url.trim().trim_end_matches('/')),
        urlencoding::encode(relay_url.trim().trim_end_matches('/')),
        urlencoding::encode(family_key.trim()),
    )
}

pub fn parse_pairing_uri(uri: &str) -> Result<(String, String, String)> {
    let trimmed = uri.trim();
    let query = trimmed
        .strip_prefix("aio://pair?")
        .ok_or_else(|| anyhow!("无效的 AiO 配对码（需以 aio://pair? 开头）"))?;
    let mut server = String::new();
    let mut relay = String::new();
    let mut key = String::new();
    for pair in query.split('&') {
        if let Some((k, v)) = pair.split_once('=') {
            let decoded = urlencoding::decode(v)
                .map(|c| c.into_owned())
                .unwrap_or_else(|_| v.to_string());
            match k {
                "s" => server = decoded.trim_end_matches('/').to_string(),
                "r" => relay = decoded.trim_end_matches('/').to_string(),
                "k" => key = decoded,
                _ => {}
            }
        }
    }
    if server.is_empty() || relay.is_empty() || key.is_empty() {
        return Err(anyhow!("配对码缺少服务器地址、中继地址或主密钥"));
    }
    let _ = decode_family_key(&key)?;
    Ok((server, relay, key))
}

use anyhow::{anyhow, Result};
use zenpixels::PixelDescriptor;

/// Returns `true` when `bytes` begins with an ISO BMFF `ftyp` box declaring an
/// AVIF still-image (`avif`) or image-sequence (`avis`) brand.
pub fn is_avif_bytes(bytes: &[u8]) -> bool {
    if bytes.len() < 12 || &bytes[4..8] != b"ftyp" {
        return false;
    }
    let major = &bytes[8..12];
    if major == b"avif" || major == b"avis" {
        return true;
    }
    let raw_size = u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]) as usize;
    let box_end = if raw_size == 0 {
        bytes.len()
    } else {
        raw_size.min(bytes.len())
    }
    .min(128);
    let mut off = 16usize;
    while off + 4 <= box_end {
        let brand = &bytes[off..off + 4];
        if brand == b"avif" || brand == b"avis" {
            return true;
        }
        off += 4;
    }
    false
}

/// Fast zero-decode binary header dimension parser for PNG, GIF, WebP, BMP, JPEG, and AVIF.
/// Reads only container headers (typically first 2–8 KB) without decoding any pixels.
pub fn probe_image_dimensions(bytes: &[u8]) -> Option<(u32, u32)> {
    if bytes.len() < 10 {
        return None;
    }

    // 1. PNG: 8-byte signature + IHDR (width @ 16..20, height @ 20..24 BE)
    if bytes.len() >= 24
        && &bytes[0..8] == b"\x89PNG\r\n\x1a\n"
    {
        let w = u32::from_be_bytes([bytes[16], bytes[17], bytes[18], bytes[19]]);
        let h = u32::from_be_bytes([bytes[20], bytes[21], bytes[22], bytes[23]]);
        if w > 0 && h > 0 {
            return Some((w, h));
        }
        return None;
    }

    // 2. GIF: "GIF8" + width @ 6..8 LE, height @ 8..10 LE
    if &bytes[0..4] == b"GIF8" {
        let w = u16::from_le_bytes([bytes[6], bytes[7]]) as u32;
        let h = u16::from_le_bytes([bytes[8], bytes[9]]) as u32;
        if w > 0 && h > 0 {
            return Some((w, h));
        }
        return None;
    }

    // 3. WebP: "RIFF" .... "WEBP"
    if bytes.len() >= 30 && &bytes[0..4] == b"RIFF" && &bytes[8..12] == b"WEBP" {
        match &bytes[12..16] {
            b"VP8X" => {
                let w = 1 + (bytes[24] as u32
                    | ((bytes[25] as u32) << 8)
                    | ((bytes[26] as u32) << 16));
                let h = 1 + (bytes[27] as u32
                    | ((bytes[28] as u32) << 8)
                    | ((bytes[29] as u32) << 16));
                if w > 0 && h > 0 {
                    return Some((w, h));
                }
                return None;
            }
            b"VP8L" if bytes[20] == 0x2F => {
                let b0 = bytes[21] as u32;
                let b1 = bytes[22] as u32;
                let b2 = bytes[23] as u32;
                let b3 = bytes[24] as u32;
                let w = 1 + (((b1 & 0x3F) << 8) | b0);
                let h = 1 + (((b3 & 0x0F) << 10) | (b2 << 2) | ((b1 & 0xC0) >> 6));
                if w > 0 && h > 0 {
                    return Some((w, h));
                }
                return None;
            }
            b"VP8 " if bytes[23] == 0x9D && bytes[24] == 0x01 && bytes[25] == 0x2A => {
                let w = (u16::from_le_bytes([bytes[26], bytes[27]]) & 0x3FFF) as u32;
                let h = (u16::from_le_bytes([bytes[28], bytes[29]]) & 0x3FFF) as u32;
                if w > 0 && h > 0 {
                    return Some((w, h));
                }
                return None;
            }
            _ => {}
        }
    }

    // 4. BMP: "BM" + DIB header
    if bytes.len() >= 26 && &bytes[0..2] == b"BM" {
        let dib = u32::from_le_bytes([bytes[14], bytes[15], bytes[16], bytes[17]]);
        if dib >= 40 {
            let w = i32::from_le_bytes([bytes[18], bytes[19], bytes[20], bytes[21]]).unsigned_abs();
            let h = i32::from_le_bytes([bytes[22], bytes[23], bytes[24], bytes[25]]).unsigned_abs();
            if w > 0 && h > 0 {
                return Some((w, h));
            }
        } else if dib == 12 {
            let w = u16::from_le_bytes([bytes[18], bytes[19]]) as u32;
            let h = u16::from_le_bytes([bytes[20], bytes[21]]) as u32;
            if w > 0 && h > 0 {
                return Some((w, h));
            }
        }
        return None;
    }

    // 5. JPEG: SOI 0xFF 0xD8 -> scan for SOF0..SOF15
    if bytes[0] == 0xFF && bytes[1] == 0xD8 {
        let mut off = 2usize;
        while off + 4 < bytes.len() {
            if bytes[off] != 0xFF {
                off += 1;
                continue;
            }
            while off < bytes.len() && bytes[off] == 0xFF {
                off += 1;
            }
            if off >= bytes.len() {
                break;
            }
            let marker = bytes[off];
            off += 1;
            if marker == 0x01 || (0xD0..=0xD9).contains(&marker) {
                if marker == 0xD9 {
                    break;
                }
                continue;
            }
            if marker == 0xDA {
                break; // Start of Scan
            }
            if off + 2 > bytes.len() {
                break;
            }
            let seg_len = u16::from_be_bytes([bytes[off], bytes[off + 1]]) as usize;
            if seg_len < 2 || off + seg_len > bytes.len() {
                break;
            }
            let is_sof = (0xC0..=0xCF).contains(&marker)
                && marker != 0xC4
                && marker != 0xC8
                && marker != 0xCC;
            if is_sof && seg_len >= 7 && off + 7 <= bytes.len() {
                let h = u16::from_be_bytes([bytes[off + 3], bytes[off + 4]]) as u32;
                let w = u16::from_be_bytes([bytes[off + 5], bytes[off + 6]]) as u32;
                if w > 0 && h > 0 {
                    return Some((w, h));
                }
                return None;
            }
            off += seg_len;
        }
        return None;
    }

    // 6. AVIF: ISO-BMFF meta -> iprp -> ipco -> ispe (+ optional irot 90/270 swap)
    if is_avif_bytes(bytes) {
        return probe_avif_dimensions(bytes);
    }

    None
}

fn next_isobmff_box(data: &[u8], off: usize) -> Option<([u8; 4], usize, usize)> {
    if off + 8 > data.len() {
        return None;
    }
    let raw_size = u32::from_be_bytes([data[off], data[off + 1], data[off + 2], data[off + 3]]) as usize;
    let fourcc = [data[off + 4], data[off + 5], data[off + 6], data[off + 7]];
    let (hdr_len, total_size) = if raw_size == 1 {
        if off + 16 > data.len() {
            return None;
        }
        let ext = u64::from_be_bytes([
            data[off + 8],
            data[off + 9],
            data[off + 10],
            data[off + 11],
            data[off + 12],
            data[off + 13],
            data[off + 14],
            data[off + 15],
        ]) as usize;
        (16usize, ext)
    } else if raw_size == 0 {
        (8usize, data.len().saturating_sub(off))
    } else {
        (8usize, raw_size)
    };
    if total_size < hdr_len {
        return None;
    }
    let body_start = off + hdr_len;
    let box_end = off.saturating_add(total_size).min(data.len());
    if body_start > box_end {
        return None;
    }
    Some((fourcc, body_start, box_end))
}

fn probe_avif_dimensions(bytes: &[u8]) -> Option<(u32, u32)> {
    let mut off = 0usize;
    while let Some((fourcc, body_start, box_end)) = next_isobmff_box(bytes, off) {
        if &fourcc == b"meta" && body_start + 4 <= box_end {
            // `meta` is a FullBox (4 bytes version + flags)
            let mut m_off = body_start + 4;
            while m_off < box_end {
                let Some((m_cc, m_start, m_end)) = next_isobmff_box(bytes, m_off) else {
                    break;
                };
                if &m_cc == b"iprp" {
                    let mut p_off = m_start;
                    while p_off < m_end {
                        let Some((p_cc, p_start, p_end)) = next_isobmff_box(bytes, p_off) else {
                            break;
                        };
                        if &p_cc == b"ipco" {
                            let mut best: Option<(u32, u32)> = None;
                            let mut swap_wh = false;
                            let mut c_off = p_start;
                            while c_off < p_end {
                                let Some((c_cc, c_start, c_end)) = next_isobmff_box(bytes, c_off) else {
                                    break;
                                };
                                if &c_cc == b"ispe" && c_start + 12 <= c_end {
                                    let w = u32::from_be_bytes([
                                        bytes[c_start + 4],
                                        bytes[c_start + 5],
                                        bytes[c_start + 6],
                                        bytes[c_start + 7],
                                    ]);
                                    let h = u32::from_be_bytes([
                                        bytes[c_start + 8],
                                        bytes[c_start + 9],
                                        bytes[c_start + 10],
                                        bytes[c_start + 11],
                                    ]);
                                    if w > 0 && h > 0 {
                                        let area = (w as u64) * (h as u64);
                                        let prev_area = best
                                            .map(|(bw, bh)| (bw as u64) * (bh as u64))
                                            .unwrap_or(0);
                                        if area > prev_area {
                                            best = Some((w, h));
                                        }
                                    }
                                } else if &c_cc == b"irot" && c_start < c_end {
                                    let angle = bytes[c_start] & 0x03;
                                    if angle == 1 || angle == 3 {
                                        swap_wh = true;
                                    }
                                }
                                if c_end <= c_off {
                                    break;
                                }
                                c_off = c_end;
                            }
                            if let Some((w, h)) = best {
                                return Some(if swap_wh { (h, w) } else { (w, h) });
                            }
                        }
                        if p_end <= p_off {
                            break;
                        }
                        p_off = p_end;
                    }
                }
                if m_end <= m_off {
                    break;
                }
                m_off = m_end;
            }
        }
        if box_end <= off {
            break;
        }
        off = box_end;
    }
    None
}

/// Transparently decodes AVIF bytes into an uncompressed lossless BMP container
/// that Flutter's Skia engine renders natively at full speed on Windows & Android
/// with zero secondary compression loss. Non-AVIF bytes pass through untouched.
pub fn decode_avif_to_bmp_if_needed(bytes: Vec<u8>) -> Result<Vec<u8>> {
    if !is_avif_bytes(&bytes) {
        return Ok(bytes);
    }
    decode_avif_to_bmp(&bytes)
}

pub fn decode_avif_to_bmp(bytes: &[u8]) -> Result<Vec<u8>> {
    let config = zenavif::DecoderConfig::new()
        .threads(1)
        .prefer_8bit(true)
        .apply_grain(true)
        .frame_size_limit(16384 * 16384);

    let image = zenavif::decode_with(bytes, &config, &zenavif::Unstoppable)
        .map_err(|e| anyhow!("AVIF decode failed: {e}"))?;

    let w = image.width() as usize;
    let h = image.height() as usize;
    if w == 0 || h == 0 {
        return Err(anyhow!("Decoded AVIF has zero dimensions"));
    }

    let desc = image.descriptor();

    if desc.layout_compatible(PixelDescriptor::RGB8) {
        if let Some(img) = image.try_as_imgref::<rgb::Rgb<u8>>() {
            return Ok(encode_bgr24_bmp(w, h, img.rows().rev(), |row, dst| {
                for (px, out_px) in row.iter().zip(dst.chunks_exact_mut(3)) {
                    out_px[0] = px.b;
                    out_px[1] = px.g;
                    out_px[2] = px.r;
                }
            }));
        }
    }

    if desc.layout_compatible(PixelDescriptor::RGBA8) {
        if let Some(img) = image.try_as_imgref::<rgb::Rgba<u8>>() {
            let has_alpha = img.rows().any(|row| row.iter().any(|px| px.a < 255));
            if !has_alpha {
                return Ok(encode_bgr24_bmp(w, h, img.rows().rev(), |row, dst| {
                    for (px, out_px) in row.iter().zip(dst.chunks_exact_mut(3)) {
                        out_px[0] = px.b;
                        out_px[1] = px.g;
                        out_px[2] = px.r;
                    }
                }));
            }
            return Ok(encode_bgra32_bmp(w, h, img.rows().rev(), |row, dst| {
                for (px, out_px) in row.iter().zip(dst.chunks_exact_mut(4)) {
                    out_px[0] = px.b;
                    out_px[1] = px.g;
                    out_px[2] = px.r;
                    out_px[3] = px.a;
                }
            }));
        }
    }

    if desc.layout_compatible(PixelDescriptor::RGB16) {
        if let Some(img) = image.try_as_imgref::<rgb::Rgb<u16>>() {
            return Ok(encode_bgr24_bmp(w, h, img.rows().rev(), |row, dst| {
                for (px, out_px) in row.iter().zip(dst.chunks_exact_mut(3)) {
                    out_px[0] = (px.b >> 8) as u8;
                    out_px[1] = (px.g >> 8) as u8;
                    out_px[2] = (px.r >> 8) as u8;
                }
            }));
        }
    }

    if desc.layout_compatible(PixelDescriptor::RGBA16) {
        if let Some(img) = image.try_as_imgref::<rgb::Rgba<u16>>() {
            let has_alpha = img.rows().any(|row| row.iter().any(|px| (px.a >> 8) < 255));
            if !has_alpha {
                return Ok(encode_bgr24_bmp(w, h, img.rows().rev(), |row, dst| {
                    for (px, out_px) in row.iter().zip(dst.chunks_exact_mut(3)) {
                        out_px[0] = (px.b >> 8) as u8;
                        out_px[1] = (px.g >> 8) as u8;
                        out_px[2] = (px.r >> 8) as u8;
                    }
                }));
            }
            return Ok(encode_bgra32_bmp(w, h, img.rows().rev(), |row, dst| {
                for (px, out_px) in row.iter().zip(dst.chunks_exact_mut(4)) {
                    out_px[0] = (px.b >> 8) as u8;
                    out_px[1] = (px.g >> 8) as u8;
                    out_px[2] = (px.r >> 8) as u8;
                    out_px[3] = (px.a >> 8) as u8;
                }
            }));
        }
    }

    if desc.layout_compatible(PixelDescriptor::GRAY8) {
        let raw = image.copy_to_contiguous_bytes();
        if raw.len() >= w * h {
            return Ok(encode_bgr24_bmp(
                w,
                h,
                raw[..w * h].chunks_exact(w).rev(),
                |row, dst| {
                    for (&g, out_px) in row.iter().zip(dst.chunks_exact_mut(3)) {
                        out_px[0] = g;
                        out_px[1] = g;
                        out_px[2] = g;
                    }
                },
            ));
        }
    }

    if desc.layout_compatible(PixelDescriptor::GRAY16) {
        let raw = image.copy_to_contiguous_bytes();
        let expected = w * h * 2;
        if raw.len() >= expected {
            return Ok(encode_bgr24_bmp(
                w,
                h,
                raw[..expected].chunks_exact(w * 2).rev(),
                |row, dst| {
                    for (pair, out_px) in row.chunks_exact(2).zip(dst.chunks_exact_mut(3)) {
                        let v = u16::from_ne_bytes([pair[0], pair[1]]);
                        let g = (v >> 8) as u8;
                        out_px[0] = g;
                        out_px[1] = g;
                        out_px[2] = g;
                    }
                },
            ));
        }
    }

    Err(anyhow!(
        "Unsupported decoded AVIF pixel layout: {:?}",
        desc
    ))
}

/// Encodes opaque 24-bit bottom-up BGR BMP (`BITMAPINFOHEADER`, `BI_RGB`)
/// using pre-allocated direct row slices (zero per-pixel capacity checks).
fn encode_bgr24_bmp<R, I, F>(w: usize, h: usize, rows_bottom_up: I, mut write_row: F) -> Vec<u8>
where
    I: Iterator<Item = R>,
    F: FnMut(R, &mut [u8]),
{
    let row_bytes = w * 3;
    let row_stride = (row_bytes + 3) & !3;
    let pixel_size = row_stride * h;
    let file_size = 54 + pixel_size;

    let mut out = vec![0u8; file_size];
    // BITMAPFILEHEADER (14 bytes)
    out[0..2].copy_from_slice(b"BM");
    out[2..6].copy_from_slice(&(file_size as u32).to_le_bytes());
    out[10..14].copy_from_slice(&54u32.to_le_bytes());

    // BITMAPINFOHEADER (40 bytes)
    out[14..18].copy_from_slice(&40u32.to_le_bytes());
    out[18..22].copy_from_slice(&(w as i32).to_le_bytes());
    out[22..26].copy_from_slice(&(h as i32).to_le_bytes());
    out[26..28].copy_from_slice(&1u16.to_le_bytes());
    out[28..30].copy_from_slice(&24u16.to_le_bytes());
    out[34..38].copy_from_slice(&(pixel_size as u32).to_le_bytes());
    out[38..42].copy_from_slice(&2835u32.to_le_bytes());
    out[42..46].copy_from_slice(&2835u32.to_le_bytes());

    for (row_idx, row) in rows_bottom_up.enumerate() {
        let start = 54 + row_idx * row_stride;
        if start + row_bytes > file_size {
            break;
        }
        write_row(row, &mut out[start..start + row_bytes]);
    }
    out
}

/// Encodes 32-bit bottom-up BGRA BMP (`BITMAPV4HEADER`, `BI_BITFIELDS`) preserving alpha
/// using pre-allocated direct row slices.
fn encode_bgra32_bmp<R, I, F>(w: usize, h: usize, rows_bottom_up: I, mut write_row: F) -> Vec<u8>
where
    I: Iterator<Item = R>,
    F: FnMut(R, &mut [u8]),
{
    let row_bytes = w * 4;
    let pixel_size = row_bytes * h;
    let dib_size: u32 = 108;
    let data_offset: u32 = 14 + dib_size;
    let file_size = data_offset as usize + pixel_size;

    let mut out = vec![0u8; file_size];
    // BITMAPFILEHEADER (14 bytes)
    out[0..2].copy_from_slice(b"BM");
    out[2..6].copy_from_slice(&(file_size as u32).to_le_bytes());
    out[10..14].copy_from_slice(&data_offset.to_le_bytes());

    // BITMAPV4HEADER (108 bytes)
    out[14..18].copy_from_slice(&dib_size.to_le_bytes());
    out[18..22].copy_from_slice(&(w as i32).to_le_bytes());
    out[22..26].copy_from_slice(&(h as i32).to_le_bytes());
    out[26..28].copy_from_slice(&1u16.to_le_bytes());
    out[28..30].copy_from_slice(&32u16.to_le_bytes());
    out[30..34].copy_from_slice(&3u32.to_le_bytes()); // BI_BITFIELDS
    out[34..38].copy_from_slice(&(pixel_size as u32).to_le_bytes());
    out[38..42].copy_from_slice(&2835u32.to_le_bytes());
    out[42..46].copy_from_slice(&2835u32.to_le_bytes());
    // Explicit RGBA channel masks (matching little-endian BGRA byte order)
    out[54..58].copy_from_slice(&0x00FF0000u32.to_le_bytes()); // R
    out[58..62].copy_from_slice(&0x0000FF00u32.to_le_bytes()); // G
    out[62..66].copy_from_slice(&0x000000FFu32.to_le_bytes()); // B
    out[66..70].copy_from_slice(&0xFF000000u32.to_le_bytes()); // A
    out[70..74].copy_from_slice(&0x73524742u32.to_le_bytes()); // LCS_sRGB ("BGRs")

    let base = data_offset as usize;
    for (row_idx, row) in rows_bottom_up.enumerate() {
        let start = base + row_idx * row_bytes;
        if start + row_bytes > file_size {
            break;
        }
        write_row(row, &mut out[start..start + row_bytes]);
    }
    out
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    #[test]
    fn detects_avif_ftyp_brands_accurately() {
        let avif_major = b"\x00\x00\x00\x1cftypavif\x00\x00\x00\x00mif1avifmiaf";
        let avif_compat = b"\x00\x00\x00\x1cftypmif1\x00\x00\x00\x00miafavifMA1B";
        let mp4_video = b"\x00\x00\x00\x18ftypisom\x00\x00\x02\x00isommp41";
        let png_hdr = b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR";
        let webp_hdr = b"RIFF\x24\x00\x00\x00WEBPVP8 ";

        assert!(is_avif_bytes(avif_major));
        assert!(is_avif_bytes(avif_compat));
        assert!(!is_avif_bytes(mp4_video));
        assert!(!is_avif_bytes(png_hdr));
        assert!(!is_avif_bytes(webp_hdr));
        assert!(!is_avif_bytes(b"short"));
    }

    #[test]
    fn non_avif_passes_through_without_modification() {
        let png = b"\x89PNG\r\n\x1a\nhello".to_vec();
        let out = decode_avif_to_bmp_if_needed(png.clone()).unwrap();
        assert_eq!(out, png);
    }

    #[test]
    fn encodes_valid_bgr24_and_bgra32_bmp_headers() {
        let rows24 = vec![[10u8, 20, 30, 40, 50, 60], [70, 80, 90, 100, 110, 120]];
        let bmp24 = encode_bgr24_bmp(2, 2, rows24.into_iter(), |r, dst| dst.copy_from_slice(&r));
        assert_eq!(&bmp24[0..2], b"BM");
        assert_eq!(u32::from_le_bytes(bmp24[14..18].try_into().unwrap()), 40);
        assert_eq!(i32::from_le_bytes(bmp24[18..22].try_into().unwrap()), 2);
        assert_eq!(i32::from_le_bytes(bmp24[22..26].try_into().unwrap()), 2);
        // 2 px * 3 bytes = 6 -> padded to 8 bytes per row * 2 rows = 16 bytes + 54 header = 70
        assert_eq!(bmp24.len(), 70);

        let rows32 = vec![[1u8, 2, 3, 128, 4, 5, 6, 255]];
        let bmp32 = encode_bgra32_bmp(2, 1, rows32.into_iter(), |r, dst| dst.copy_from_slice(&r));
        assert_eq!(&bmp32[0..2], b"BM");
        assert_eq!(u32::from_le_bytes(bmp32[14..18].try_into().unwrap()), 108);
        assert_eq!(bmp32.len(), 122 + 8);
    }

    #[test]
    fn probes_dimensions_for_avif_png_bmp_and_jpeg_headers() {
        assert_eq!(probe_image_dimensions(SAMPLE_QUADRANT_AVIF), Some((16, 16)));
        let bmp = decode_avif_to_bmp_if_needed(SAMPLE_QUADRANT_AVIF.to_vec()).unwrap();
        assert_eq!(probe_image_dimensions(&bmp), Some((16, 16)));
        let png = [
            0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A,
            0, 0, 0, 13, b'I', b'H', b'D', b'R',
            0, 0, 0x03, 0x20, // 800
            0, 0, 0x07, 0xD0, // 2000
        ];
        assert_eq!(probe_image_dimensions(&png), Some((800, 2000)));
        let jpeg = [
            0xFF, 0xD8, 0xFF, 0xC0, 0x00, 0x11, 0x08,
            0x04, 0xB0, // height = 1200
            0x03, 0x00, // width = 768
            0x03, 0x01, 0x11, 0x00, 0x02, 0x11, 0x01, 0x03, 0x11, 0x01,
        ];
        assert_eq!(probe_image_dimensions(&jpeg), Some((768, 1200)));
    }

    pub(crate) const SAMPLE_QUADRANT_AVIF: &[u8] = &[
        0x00, 0x00, 0x00, 0x20, 0x66, 0x74, 0x79, 0x70, 0x61, 0x76, 0x69, 0x66, 0x00, 0x00, 0x00, 0x00,
        0x61, 0x76, 0x69, 0x66, 0x6D, 0x69, 0x66, 0x31, 0x6D, 0x69, 0x61, 0x66, 0x4D, 0x41, 0x31, 0x42,
        0x00, 0x00, 0x00, 0xEB, 0x6D, 0x65, 0x74, 0x61, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x21,
        0x68, 0x64, 0x6C, 0x72, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x70, 0x69, 0x63, 0x74,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x0E, 0x70, 0x69, 0x74, 0x6D, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x1E, 0x69,
        0x6C, 0x6F, 0x63, 0x00, 0x00, 0x00, 0x00, 0x44, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x00, 0x00, 0x01, 0x13, 0x00, 0x00, 0x00, 0x27, 0x00, 0x00, 0x00, 0x28, 0x69, 0x69, 0x6E,
        0x66, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x1A, 0x69, 0x6E, 0x66, 0x65, 0x02,
        0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x61, 0x76, 0x30, 0x31, 0x43, 0x6F, 0x6C, 0x6F, 0x72,
        0x00, 0x00, 0x00, 0x00, 0x6A, 0x69, 0x70, 0x72, 0x70, 0x00, 0x00, 0x00, 0x4B, 0x69, 0x70, 0x63,
        0x6F, 0x00, 0x00, 0x00, 0x14, 0x69, 0x73, 0x70, 0x65, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x10, 0x00, 0x00, 0x00, 0x10, 0x00, 0x00, 0x00, 0x10, 0x70, 0x69, 0x78, 0x69, 0x00, 0x00, 0x00,
        0x00, 0x03, 0x08, 0x08, 0x08, 0x00, 0x00, 0x00, 0x0C, 0x61, 0x76, 0x31, 0x43, 0x81, 0x00, 0x0C,
        0x00, 0x00, 0x00, 0x00, 0x13, 0x63, 0x6F, 0x6C, 0x72, 0x6E, 0x63, 0x6C, 0x78, 0x00, 0x01, 0x00,
        0x0D, 0x00, 0x06, 0x80, 0x00, 0x00, 0x00, 0x17, 0x69, 0x70, 0x6D, 0x61, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x01, 0x04, 0x01, 0x02, 0x83, 0x04, 0x00, 0x00, 0x00, 0x2F, 0x6D,
        0x64, 0x61, 0x74, 0x12, 0x00, 0x0A, 0x06, 0x18, 0x0C, 0xFF, 0xD8, 0x10, 0x80, 0x32, 0x1B, 0x44,
        0x30, 0x00, 0x00, 0x14, 0xA7, 0xC2, 0xA7, 0x8E, 0x71, 0x9A, 0x5E, 0x53, 0x94, 0x0F, 0xE5, 0xA7,
        0x7B, 0x53, 0x92, 0x83, 0xBC, 0x14, 0x50, 0xDD, 0xEE, 0x90,
    ];

    #[test]
    fn decodes_real_avif_with_exact_rgb_and_orientation() {
        let bmp = decode_avif_to_bmp_if_needed(SAMPLE_QUADRANT_AVIF.to_vec()).unwrap();
        assert_eq!(&bmp[0..2], b"BM");
        let w = i32::from_le_bytes(bmp[18..22].try_into().unwrap());
        let h = i32::from_le_bytes(bmp[22..26].try_into().unwrap());
        assert_eq!((w, h), (16, 16));
        let stride = 16 * 3; // already multiple of 4
        let data = &bmp[54..];
        let pixel_rgb = |x: usize, y_top: usize| -> (u8, u8, u8) {
            // Bottom-up BMP: top row y_top=0 sits at bottom index (h - 1 - y_top)
            let row = (15 - y_top) * stride;
            let off = row + x * 3;
            (data[off + 2], data[off + 1], data[off])
        };
        // Top-left (2, 2) = Red
        let tl = pixel_rgb(2, 2);
        assert!(tl.0 > 200 && tl.1 < 50 && tl.2 < 50, "TL expected red, got {:?}", tl);
        // Top-right (13, 2) = Green
        let tr = pixel_rgb(13, 2);
        assert!(tr.1 > 200 && tr.0 < 50 && tr.2 < 50, "TR expected green, got {:?}", tr);
        // Bottom-left (2, 13) = Blue
        let bl = pixel_rgb(2, 13);
        assert!(bl.2 > 200 && bl.0 < 50 && bl.1 < 50, "BL expected blue, got {:?}", bl);
        // Bottom-right (13, 13) = Yellow
        let br = pixel_rgb(13, 13);
        assert!(br.0 > 200 && br.1 > 200 && br.2 < 50, "BR expected yellow, got {:?}", br);
    }

    #[test]
    fn decodes_optional_env_avif_files() {
        let Ok(paths) = std::env::var("AIO_TEST_AVIF_FILES") else {
            return;
        };
        for raw_path in paths.split(';').filter(|s| !s.trim().is_empty()) {
            let data = std::fs::read(raw_path).unwrap_or_else(|e| panic!("read {raw_path}: {e}"));
            assert!(is_avif_bytes(&data), "{raw_path} not detected as AVIF");
            let t0 = std::time::Instant::now();
            let bmp = decode_avif_to_bmp_if_needed(data)
                .unwrap_or_else(|e| panic!("decode {raw_path}: {e}"));
            let w = i32::from_le_bytes(bmp[18..22].try_into().unwrap());
            let h = i32::from_le_bytes(bmp[22..26].try_into().unwrap());
            assert_eq!(&bmp[0..2], b"BM");
            assert!(w > 0 && h > 0, "{raw_path}: bad dims {w}x{h}");
            println!(
                "REAL AVIF OK: {raw_path} -> {w}x{h} BMP ({} KB) in {:?}",
                bmp.len() / 1024,
                t0.elapsed()
            );
        }
    }
}

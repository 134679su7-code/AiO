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
            return Ok(encode_bgr24_bmp(w, h, img.rows().rev(), |row, out| {
                for px in row {
                    out.push(px.b);
                    out.push(px.g);
                    out.push(px.r);
                }
            }));
        }
    }

    if desc.layout_compatible(PixelDescriptor::RGBA8) {
        if let Some(img) = image.try_as_imgref::<rgb::Rgba<u8>>() {
            let has_alpha = img.rows().any(|row| row.iter().any(|px| px.a < 255));
            if !has_alpha {
                return Ok(encode_bgr24_bmp(w, h, img.rows().rev(), |row, out| {
                    for px in row {
                        out.push(px.b);
                        out.push(px.g);
                        out.push(px.r);
                    }
                }));
            }
            return Ok(encode_bgra32_bmp(w, h, img.rows().rev(), |row, out| {
                for px in row {
                    out.push(px.b);
                    out.push(px.g);
                    out.push(px.r);
                    out.push(px.a);
                }
            }));
        }
    }

    if desc.layout_compatible(PixelDescriptor::RGB16) {
        if let Some(img) = image.try_as_imgref::<rgb::Rgb<u16>>() {
            return Ok(encode_bgr24_bmp(w, h, img.rows().rev(), |row, out| {
                for px in row {
                    out.push((px.b >> 8) as u8);
                    out.push((px.g >> 8) as u8);
                    out.push((px.r >> 8) as u8);
                }
            }));
        }
    }

    if desc.layout_compatible(PixelDescriptor::RGBA16) {
        if let Some(img) = image.try_as_imgref::<rgb::Rgba<u16>>() {
            let has_alpha = img.rows().any(|row| row.iter().any(|px| (px.a >> 8) < 255));
            if !has_alpha {
                return Ok(encode_bgr24_bmp(w, h, img.rows().rev(), |row, out| {
                    for px in row {
                        out.push((px.b >> 8) as u8);
                        out.push((px.g >> 8) as u8);
                        out.push((px.r >> 8) as u8);
                    }
                }));
            }
            return Ok(encode_bgra32_bmp(w, h, img.rows().rev(), |row, out| {
                for px in row {
                    out.push((px.b >> 8) as u8);
                    out.push((px.g >> 8) as u8);
                    out.push((px.r >> 8) as u8);
                    out.push((px.a >> 8) as u8);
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
                |row, out| {
                    for &g in row {
                        out.push(g);
                        out.push(g);
                        out.push(g);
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
                |row, out| {
                    for pair in row.chunks_exact(2) {
                        let v = u16::from_ne_bytes([pair[0], pair[1]]);
                        let g = (v >> 8) as u8;
                        out.push(g);
                        out.push(g);
                        out.push(g);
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

/// Encodes opaque 24-bit bottom-up BGR BMP (`BITMAPINFOHEADER`, `BI_RGB`).
fn encode_bgr24_bmp<R, I, F>(w: usize, h: usize, rows_bottom_up: I, mut write_row: F) -> Vec<u8>
where
    I: Iterator<Item = R>,
    F: FnMut(R, &mut Vec<u8>),
{
    let row_bytes = w * 3;
    let row_stride = (row_bytes + 3) & !3;
    let pad = row_stride - row_bytes;
    let pixel_size = row_stride * h;
    let file_size = 54 + pixel_size;

    let mut out = Vec::with_capacity(file_size);
    // BITMAPFILEHEADER (14 bytes)
    out.extend_from_slice(b"BM");
    out.extend_from_slice(&(file_size as u32).to_le_bytes());
    out.extend_from_slice(&0u32.to_le_bytes());
    out.extend_from_slice(&54u32.to_le_bytes());

    // BITMAPINFOHEADER (40 bytes)
    out.extend_from_slice(&40u32.to_le_bytes());
    out.extend_from_slice(&(w as i32).to_le_bytes());
    out.extend_from_slice(&(h as i32).to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes());
    out.extend_from_slice(&24u16.to_le_bytes());
    out.extend_from_slice(&0u32.to_le_bytes()); // BI_RGB
    out.extend_from_slice(&(pixel_size as u32).to_le_bytes());
    out.extend_from_slice(&2835u32.to_le_bytes());
    out.extend_from_slice(&2835u32.to_le_bytes());
    out.extend_from_slice(&0u32.to_le_bytes());
    out.extend_from_slice(&0u32.to_le_bytes());

    for row in rows_bottom_up {
        write_row(row, &mut out);
        for _ in 0..pad {
            out.push(0);
        }
    }
    out
}

/// Encodes 32-bit bottom-up BGRA BMP (`BITMAPV4HEADER`, `BI_BITFIELDS`) preserving alpha.
fn encode_bgra32_bmp<R, I, F>(w: usize, h: usize, rows_bottom_up: I, mut write_row: F) -> Vec<u8>
where
    I: Iterator<Item = R>,
    F: FnMut(R, &mut Vec<u8>),
{
    let pixel_size = w * 4 * h;
    let dib_size: u32 = 108;
    let data_offset: u32 = 14 + dib_size;
    let file_size = data_offset as usize + pixel_size;

    let mut out = Vec::with_capacity(file_size);
    // BITMAPFILEHEADER (14 bytes)
    out.extend_from_slice(b"BM");
    out.extend_from_slice(&(file_size as u32).to_le_bytes());
    out.extend_from_slice(&0u32.to_le_bytes());
    out.extend_from_slice(&data_offset.to_le_bytes());

    // BITMAPV4HEADER (108 bytes)
    out.extend_from_slice(&dib_size.to_le_bytes());
    out.extend_from_slice(&(w as i32).to_le_bytes());
    out.extend_from_slice(&(h as i32).to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes());
    out.extend_from_slice(&32u16.to_le_bytes());
    out.extend_from_slice(&3u32.to_le_bytes()); // BI_BITFIELDS
    out.extend_from_slice(&(pixel_size as u32).to_le_bytes());
    out.extend_from_slice(&2835u32.to_le_bytes());
    out.extend_from_slice(&2835u32.to_le_bytes());
    out.extend_from_slice(&0u32.to_le_bytes());
    out.extend_from_slice(&0u32.to_le_bytes());
    // Explicit RGBA channel masks (matching little-endian BGRA byte order)
    out.extend_from_slice(&0x00FF0000u32.to_le_bytes()); // R
    out.extend_from_slice(&0x0000FF00u32.to_le_bytes()); // G
    out.extend_from_slice(&0x000000FFu32.to_le_bytes()); // B
    out.extend_from_slice(&0xFF000000u32.to_le_bytes()); // A
    out.extend_from_slice(&0x73524742u32.to_le_bytes()); // LCS_sRGB ("BGRs")
    out.resize(data_offset as usize, 0);

    for row in rows_bottom_up {
        write_row(row, &mut out);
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
        let bmp24 = encode_bgr24_bmp(2, 2, rows24.into_iter(), |r, o| o.extend_from_slice(&r));
        assert_eq!(&bmp24[0..2], b"BM");
        assert_eq!(u32::from_le_bytes(bmp24[14..18].try_into().unwrap()), 40);
        assert_eq!(i32::from_le_bytes(bmp24[18..22].try_into().unwrap()), 2);
        assert_eq!(i32::from_le_bytes(bmp24[22..26].try_into().unwrap()), 2);
        // 2 px * 3 bytes = 6 -> padded to 8 bytes per row * 2 rows = 16 bytes + 54 header = 70
        assert_eq!(bmp24.len(), 70);

        let rows32 = vec![[1u8, 2, 3, 128, 4, 5, 6, 255]];
        let bmp32 = encode_bgra32_bmp(2, 1, rows32.into_iter(), |r, o| o.extend_from_slice(&r));
        assert_eq!(&bmp32[0..2], b"BM");
        assert_eq!(u32::from_le_bytes(bmp32[14..18].try_into().unwrap()), 108);
        assert_eq!(bmp32.len(), 122 + 8);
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

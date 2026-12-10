use anyhow::Result;
use std::f32::consts::PI;
use std::fs::{self, File};
use std::io::Write;
use std::path::Path;
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipWriter};

/// Generates a tiny, self-contained demo library inside `root_path` so the user
/// can immediately test Music (WAV + LRC), Novels (TXT), and Comics (CBZ)
/// across Windows and Android.
pub fn generate_demo_library(root_path: &Path) -> Result<String> {
    let music_dir = root_path.join("Music").join("AiO Ambient");
    let novel_dir = root_path.join("Novels").join("轻科幻示例");
    let comic_dir = root_path.join("Comics").join("星轨漫游");

    fs::create_dir_all(&music_dir)?;
    fs::create_dir_all(&novel_dir)?;
    fs::create_dir_all(&comic_dir)?;
    let sentinel = root_path.join(".sync-root");
    if !sentinel.exists() {
        fs::write(&sentinel, "AiO Library Root\n")?;
    }

    // 1. Ambient chord WAV (~12s) + synced .lrc + cover.png
    let wav_path = music_dir.join("01 - 星光白噪音.wav");
    if !wav_path.exists() {
        write_ambient_wav(&wav_path, 12)?;
    }
    let lrc_path = music_dir.join("01 - 星光白噪音.lrc");
    if !lrc_path.exists() {
        fs::write(
            &lrc_path,
            "[00:00.00]星光白噪音 - AiO Ambient\n[00:02.00]欢迎使用 AiO 本地全能媒体库\n[00:05.00]你可以一边听歌，一边翻阅小说与漫画\n[00:08.50]所有文件均直接读取自你的本地目录\n",
        )?;
    }
    let cover_path = music_dir.join("cover.png");
    if !cover_path.exists() {
        fs::write(&cover_path, make_gradient_png(320, 320, (28, 42, 68), (118, 168, 214), 0))?;
    }

    // 2. Multi-chapter Chinese TXT novel
    let novel_path = novel_dir.join("云端图书馆.txt");
    if !novel_path.exists() {
        let novel_text = "\
序章 纸页与电波

在一切都被切碎放进不同云端订阅的时代，林澈决定给自己修一座完全属于本地硬盘的图书馆。

他不需要复杂的算法推荐，只希望在电脑、手机和平板之间，推开同一扇极简的门，就能听见昨晚没听完的旋律，翻回睡前停下的那一行字。

第一章 静默目录

目录树像是一张安静的地图。音乐躺在 Music 文件夹里，小说静静排在 Novels 中，而漫画则以最干净的 CBZ 打包在 Comics 下。

没有任何黑盒数据库绑架他的收藏。换一台设备，或者多年之后，它们依然是干干净净的原始文件。

当晚风吹过窗台，林澈戴上耳机，点开底部微弱呼吸的播放条。熟悉的和弦缓缓流淌开来，而屏幕中央的文字恰到好处地停留在视野最舒适的宽度里。

第二章 跨屏续读

通勤的地铁上，手机自动从电脑接过了昨晚的进度。不是粗糙地记录第几页，而是精准落在章节与字符偏移处。

无论屏幕从二十七寸缩到六寸，翻开的那一瞬，故事恰好从上一句继续。

窗外隧道的灯光一闪而过，他轻点屏幕中央，呼出极简菜单，切到下一首轻音乐，然后继续沉浸在纸感暖白的文字世界里。

第三章 无感同步

回到家，平板一开机便静静完成同步。如果电脑恰好关机，书架上只留下一枚克制的“待同步”角标，不打扰视线，却让你知道那本书一直在等你。

全链路端到端加密，先借云端握手，再尝试点对点直连。技术退到幕后，留给阅读与聆听的，只有安静与流畅。
";
        fs::write(&novel_path, novel_text)?;
    }

    // 3. Multi-page CBZ comic (uncompressed STORE mode, crisp gradient comic panels)
    let cbz_path = comic_dir.join("第01话 启程.cbz");
    if !cbz_path.exists() {
        let file = File::create(&cbz_path)?;
        let mut zip = ZipWriter::new(file);
        let opts = SimpleFileOptions::default().compression_method(CompressionMethod::Stored);
        let palettes = [
            ((34, 40, 58), (94, 129, 172)),
            ((52, 42, 68), (180, 142, 173)),
            ((38, 60, 58), (136, 192, 208)),
            ((68, 48, 42), (208, 135, 112)),
        ];
        for (i, (c1, c2)) in palettes.iter().enumerate() {
            zip.start_file(format!("{:03}.png", i + 1), opts)?;
            let png = make_gradient_png(600, 900, *c1, *c2, i as u32 + 1);
            zip.write_all(&png)?;
        }
        zip.finish()?;
    }

    Ok(root_path.to_string_lossy().to_string())
}

fn write_ambient_wav(path: &Path, seconds: u32) -> Result<()> {
    let sample_rate = 22_050u32;
    let num_samples = sample_rate * seconds;
    let mut pcm: Vec<u8> = Vec::with_capacity((num_samples * 2) as usize);

    // Gentle Cmaj7 -> Am7 progression
    for i in 0..num_samples {
        let t = i as f32 / sample_rate as f32;
        let freqs: &[f32] = if t < (seconds as f32 / 2.0) {
            &[261.63, 329.63, 392.00, 493.88]
        } else {
            &[220.00, 261.63, 329.63, 392.00]
        };
        let fade_in = (t / 1.2).min(1.0);
        let fade_out = ((seconds as f32 - t) / 1.5).clamp(0.0, 1.0);
        let env = fade_in * fade_out * 0.14;
        let mut sample = 0.0f32;
        for (k, &f) in freqs.iter().enumerate() {
            let amp = 1.0 / (k as f32 + 1.4);
            sample += (2.0 * PI * f * t).sin() * amp;
        }
        let s16 = ((sample * env).clamp(-0.95, 0.95) * 32767.0) as i16;
        pcm.extend_from_slice(&s16.to_le_bytes());
    }

    let data_size = pcm.len() as u32;
    let mut wav = Vec::with_capacity(44 + pcm.len());
    wav.extend_from_slice(b"RIFF");
    wav.extend_from_slice(&(36 + data_size).to_le_bytes());
    wav.extend_from_slice(b"WAVE");
    wav.extend_from_slice(b"fmt ");
    wav.extend_from_slice(&16u32.to_le_bytes());
    wav.extend_from_slice(&1u16.to_le_bytes()); // PCM
    wav.extend_from_slice(&1u16.to_le_bytes()); // Mono
    wav.extend_from_slice(&sample_rate.to_le_bytes());
    wav.extend_from_slice(&(sample_rate * 2).to_le_bytes());
    wav.extend_from_slice(&2u16.to_le_bytes());
    wav.extend_from_slice(&16u16.to_le_bytes());
    wav.extend_from_slice(b"data");
    wav.extend_from_slice(&data_size.to_le_bytes());
    wav.extend_from_slice(&pcm);

    fs::write(path, wav)?;
    Ok(())
}

/// Minimal pure-Rust uncompressed PNG writer (clean panels with borders + subtle bands).
fn make_gradient_png(w: u32, h: u32, top: (u8, u8, u8), bot: (u8, u8, u8), page_num: u32) -> Vec<u8> {
    let stride = (w * 3 + 1) as usize;
    let mut raw = Vec::with_capacity(stride * h as usize);
    for y in 0..h {
        raw.push(0); // filter type None
        let ty = y as f32 / (h.max(1) - 1) as f32;
        let base_r = top.0 as f32 + (bot.0 as f32 - top.0 as f32) * ty;
        let base_g = top.1 as f32 + (bot.1 as f32 - top.1 as f32) * ty;
        let base_b = top.2 as f32 + (bot.2 as f32 - top.2 as f32) * ty;
        for x in 0..w {
            let border = x < 24 || x >= w - 24 || y < 24 || y >= h - 24;
            let panel_gap = page_num > 0 && (y >= h / 2 - 10 && y <= h / 2 + 10);
            let inner_frame = !border
                && !panel_gap
                && (x == 28 || x == w - 29 || y == 28 || y == h - 29 || (page_num > 0 && (y == h / 2 - 12 || y == h / 2 + 12)));
            let (r, g, b) = if border || panel_gap {
                (245u8, 243u8, 238u8)
            } else if inner_frame {
                (24u8, 26u8, 32u8)
            } else {
                // Soft circle highlight
                let cx = w as f32 * 0.5;
                let cy = h as f32 * (0.28 + 0.12 * (page_num as f32 % 3.0));
                let dx = x as f32 - cx;
                let dy = y as f32 - cy;
                let dist = (dx * dx + dy * dy).sqrt();
                let glow = if dist < 95.0 { 1.0 - dist / 95.0 } else { 0.0 };
                (
                    (base_r + glow * 55.0).min(255.0) as u8,
                    (base_g + glow * 55.0).min(255.0) as u8,
                    (base_b + glow * 50.0).min(255.0) as u8,
                )
            };
            raw.push(r);
            raw.push(g);
            raw.push(b);
        }
    }

    let mut zlib = Vec::new();
    zlib.push(0x78);
    zlib.push(0x01);
    let mut offset = 0usize;
    while offset < raw.len() {
        let len = (raw.len() - offset).min(65535);
        let is_last = offset + len >= raw.len();
        zlib.push(if is_last { 0x01 } else { 0x00 });
        zlib.extend_from_slice(&(len as u16).to_le_bytes());
        zlib.extend_from_slice(&(!(len as u16)).to_le_bytes());
        zlib.extend_from_slice(&raw[offset..offset + len]);
        offset += len;
    }
    zlib.extend_from_slice(&adler32(&raw).to_be_bytes());

    let mut png = Vec::new();
    png.extend_from_slice(&[137, 80, 78, 71, 13, 10, 26, 10]);
    let mut ihdr = Vec::with_capacity(13);
    ihdr.extend_from_slice(&w.to_be_bytes());
    ihdr.extend_from_slice(&h.to_be_bytes());
    ihdr.extend_from_slice(&[8, 2, 0, 0, 0]); // 8-bit RGB
    write_png_chunk(&mut png, b"IHDR", &ihdr);
    write_png_chunk(&mut png, b"IDAT", &zlib);
    write_png_chunk(&mut png, b"IEND", &[]);
    png
}

fn write_png_chunk(out: &mut Vec<u8>, chunk_type: &[u8; 4], data: &[u8]) {
    out.extend_from_slice(&(data.len() as u32).to_be_bytes());
    out.extend_from_slice(chunk_type);
    out.extend_from_slice(data);
    let mut crc_input = Vec::with_capacity(4 + data.len());
    crc_input.extend_from_slice(chunk_type);
    crc_input.extend_from_slice(data);
    out.extend_from_slice(&crc32(&crc_input).to_be_bytes());
}

fn crc32(data: &[u8]) -> u32 {
    let mut crc = 0xFFFF_FFFFu32;
    for &b in data {
        crc ^= b as u32;
        for _ in 0..8 {
            crc = if crc & 1 != 0 {
                (crc >> 1) ^ 0xEDB8_8320
            } else {
                crc >> 1
            };
        }
    }
    !crc
}

fn adler32(data: &[u8]) -> u32 {
    let mut a = 1u32;
    let mut b = 0u32;
    for &byte in data {
        a = (a + byte as u32) % 65521;
        b = (b + a) % 65521;
    }
    (b << 16) | a
}

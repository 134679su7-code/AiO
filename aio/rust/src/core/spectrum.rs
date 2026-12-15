use crate::api::models::AudioSpectrumData;
use crate::core::vault;
use anyhow::Result;
use std::f32::consts::PI;
use std::fs::{self, File};
use std::io::Cursor;
use std::path::{Path, PathBuf};
use symphonia::core::audio::SampleBuffer;
use symphonia::core::codecs::{DecoderOptions, CODEC_TYPE_NULL};
use symphonia::core::errors::Error as SymphoniaError;
use symphonia::core::formats::FormatOptions;
use symphonia::core::io::MediaSourceStream;
use symphonia::core::meta::MetadataOptions;
use symphonia::core::probe::Hint;

const SPECTRUM_BANDS: usize = 24;
const FFT_SIZE: usize = 1024;
const DEFAULT_FRAME_MS: u32 = 50; // 20 fps real audio envelope
const LONG_TRACK_FRAME_MS: u32 = 100; // 10 fps for >20 min mixes
const MAX_FRAMES: usize = 24_000;
const CACHE_MAGIC: &[u8; 4] = b"ASP1";

/// Extracts a real 24-band logarithmic audio spectrum envelope (20 fps) using symphonia +
/// pure-Rust radix-2 FFT, caching compact binary envelopes on disk for instant <1ms replays.
/// Returns an empty [AudioSpectrumData] (never crashes) if an exotic codec cannot be decoded.
pub fn extract_or_load_spectrum(
    abs_path: &str,
    modified_ms: i64,
    cache_dir: &str,
) -> Result<AudioSpectrumData> {
    // Vault audio is decrypted strictly in RAM and NEVER writes plaintext spectrum caches to disk.
    if vault::is_vault_uri(abs_path) {
        let computed = match decode_and_analyze_vault_blob(abs_path) {
            Ok(data) => data,
            Err(_) => AudioSpectrumData {
                bands: SPECTRUM_BANDS as u32,
                frame_ms: DEFAULT_FRAME_MS,
                frame_count: 0,
                frames: Vec::new(),
            },
        };
        return Ok(computed);
    }

    let cache_path = build_cache_path(abs_path, modified_ms, cache_dir);
    if let Some(ref p) = cache_path {
        if let Some(hit) = load_cache(p) {
            return Ok(hit);
        }
    }

    let computed = match decode_and_analyze_file(Path::new(abs_path)) {
        Ok(data) => data,
        Err(_) => AudioSpectrumData {
            bands: SPECTRUM_BANDS as u32,
            frame_ms: DEFAULT_FRAME_MS,
            frame_count: 0,
            frames: Vec::new(),
        },
    };

    if computed.frame_count > 0 {
        if let Some(ref p) = cache_path {
            let _ = save_cache(p, &computed);
        }
    }

    Ok(computed)
}

fn build_cache_path(abs_path: &str, modified_ms: i64, cache_dir: &str) -> Option<PathBuf> {
    let dir = cache_dir.trim();
    if dir.is_empty() {
        return None;
    }
    let key = format!("ASP1|{}|{}", abs_path, modified_ms);
    let hash = blake3::hash(key.as_bytes()).to_hex();
    Some(Path::new(dir).join(format!("spec_{}.bin", &hash[..16])))
}

fn load_cache(path: &Path) -> Option<AudioSpectrumData> {
    let bytes = fs::read(path).ok()?;
    if bytes.len() < 12 || &bytes[0..4] != CACHE_MAGIC {
        return None;
    }
    let bands = u16::from_le_bytes([bytes[4], bytes[5]]) as u32;
    let frame_ms = u16::from_le_bytes([bytes[6], bytes[7]]) as u32;
    let frame_count = u32::from_le_bytes([bytes[8], bytes[9], bytes[10], bytes[11]]);
    let expected = (frame_count as usize).checked_mul(bands as usize)?;
    if bands == 0 || frame_ms == 0 || bytes.len() != 12 + expected {
        return None;
    }
    Some(AudioSpectrumData {
        bands,
        frame_ms,
        frame_count,
        frames: bytes[12..].to_vec(),
    })
}

fn save_cache(path: &Path, data: &AudioSpectrumData) -> Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    let mut out = Vec::with_capacity(12 + data.frames.len());
    out.extend_from_slice(CACHE_MAGIC);
    out.extend_from_slice(&(data.bands as u16).to_le_bytes());
    out.extend_from_slice(&(data.frame_ms as u16).to_le_bytes());
    out.extend_from_slice(&data.frame_count.to_le_bytes());
    out.extend_from_slice(&data.frames);

    let tmp = path.with_extension("bin.tmp");
    fs::write(&tmp, &out)?;
    if fs::rename(&tmp, path).is_err() {
        let _ = fs::remove_file(path);
        fs::rename(&tmp, path)?;
    }
    Ok(())
}

fn decode_and_analyze_vault_blob(uri: &str) -> Result<AudioSpectrumData> {
    let bytes = vault::read_vault_blob_bytes(uri)?;
    let mss = MediaSourceStream::new(Box::new(Cursor::new(bytes)), Default::default());
    decode_and_analyze_stream(mss, Hint::new())
}

fn decode_and_analyze_file(path: &Path) -> Result<AudioSpectrumData> {
    let file = File::open(path)?;
    let mss = MediaSourceStream::new(Box::new(file), Default::default());

    let mut hint = Hint::new();
    if let Some(ext) = path.extension().and_then(|e| e.to_str()) {
        hint.with_extension(ext);
    }

    decode_and_analyze_stream(mss, hint)
}

fn decode_and_analyze_stream(
    mss: MediaSourceStream,
    hint: Hint,
) -> Result<AudioSpectrumData> {
    let probed = symphonia::default::get_probe().format(
        &hint,
        mss,
        &FormatOptions::default(),
        &MetadataOptions::default(),
    )?;
    let mut format = probed.format;

    let track = format
        .tracks()
        .iter()
        .find(|t| t.codec_params.codec != CODEC_TYPE_NULL)
        .ok_or_else(|| anyhow::anyhow!("no supported audio track"))?;

    let track_id = track.id;
    let src_sr = track.codec_params.sample_rate.unwrap_or(44_100).max(8_000);
    let est_duration_sec = track
        .codec_params
        .n_frames
        .map(|nf| nf as f64 / src_sr as f64)
        .unwrap_or(0.0);
    let frame_ms = if est_duration_sec > 1200.0 {
        LONG_TRACK_FRAME_MS
    } else {
        DEFAULT_FRAME_MS
    };

    let mut decoder =
        symphonia::default::get_codecs().make(&track.codec_params, &DecoderOptions::default())?;

    // Downsample Hi-Res audio (>56kHz, e.g. 96kHz/192kHz FLAC) cleanly into ~44.1-48kHz
    // for 2x-4x faster FFT with ideal ~46Hz/bin spectral resolution.
    let decim: usize = if src_sr > 56_000 {
        ((src_sr as usize) / 44_100).clamp(2, 8)
    } else {
        1
    };
    let eff_sr = (src_sr as f32) / (decim as f32);
    let hop_samples = ((eff_sr * (frame_ms as f32) / 1000.0).round() as usize).max(256);

    let mut analyzer = StreamingSpectrumAnalyzer::new(eff_sr, hop_samples, frame_ms);
    let mut sample_buf: Option<SampleBuffer<f32>> = None;
    let mut decim_acc = 0.0f32;
    let mut decim_cnt = 0usize;

    loop {
        if analyzer.frame_count() >= MAX_FRAMES {
            break;
        }
        let packet = match format.next_packet() {
            Ok(p) => p,
            Err(SymphoniaError::IoError(err))
                if err.kind() == std::io::ErrorKind::UnexpectedEof =>
            {
                break;
            }
            Err(SymphoniaError::ResetRequired) => {
                decoder.reset();
                continue;
            }
            Err(_) => break,
        };

        if packet.track_id() != track_id {
            continue;
        }

        let decoded = match decoder.decode(&packet) {
            Ok(d) => d,
            Err(SymphoniaError::DecodeError(_)) => continue,
            Err(_) => break,
        };

        let spec = *decoded.spec();
        let channels = spec.channels.count().max(1);
        let duration = decoded.capacity() as u64;

        let buf = sample_buf.get_or_insert_with(|| SampleBuffer::<f32>::new(duration, spec));
        if (buf.capacity() as u64) < duration {
            *buf = SampleBuffer::<f32>::new(duration, spec);
        }
        buf.copy_interleaved_ref(decoded);
        let samples = buf.samples();

        let inv_ch = 1.0f32 / (channels as f32);
        let mut i = 0usize;
        while i + channels <= samples.len() {
            let mut mono = 0.0f32;
            for c in 0..channels {
                mono += samples[i + c];
            }
            mono *= inv_ch;
            i += channels;

            if decim == 1 {
                analyzer.push_sample(mono);
            } else {
                decim_acc += mono;
                decim_cnt += 1;
                if decim_cnt >= decim {
                    analyzer.push_sample(decim_acc / (decim as f32));
                    decim_acc = 0.0;
                    decim_cnt = 0;
                }
            }
        }
    }

    Ok(analyzer.finish())
}

struct StreamingSpectrumAnalyzer {
    frame_ms: u32,
    hop_samples: usize,
    hann: [f32; FFT_SIZE],
    band_ranges: [(usize, usize); SPECTRUM_BANDS],
    ring: Vec<f32>,
    samples_since_hop: usize,
    fft_re: [f32; FFT_SIZE],
    fft_im: [f32; FFT_SIZE],
    raw_db_frames: Vec<f32>,
}

impl StreamingSpectrumAnalyzer {
    fn new(sample_rate: f32, hop_samples: usize, frame_ms: u32) -> Self {
        let mut hann = [0.0f32; FFT_SIZE];
        let denom = (FFT_SIZE - 1) as f32;
        for (i, w) in hann.iter_mut().enumerate() {
            *w = 0.5 * (1.0 - (2.0 * PI * (i as f32) / denom).cos());
        }

        let nyquist = sample_rate * 0.5;
        let min_hz = 42.0f32.min(nyquist * 0.25);
        let max_hz = 14_500.0f32.min(nyquist * 0.92).max(min_hz * 2.0);
        let ratio = (max_hz / min_hz).powf(1.0 / (SPECTRUM_BANDS as f32));
        let bin_hz = sample_rate / (FFT_SIZE as f32);
        let max_bin = FFT_SIZE / 2 - 1;

        let mut band_ranges = [(1usize, 1usize); SPECTRUM_BANDS];
        for (b, slot) in band_ranges.iter_mut().enumerate() {
            let f_lo = min_hz * ratio.powi(b as i32);
            let f_hi = min_hz * ratio.powi((b + 1) as i32);
            let lo = ((f_lo / bin_hz).floor() as usize).clamp(1, max_bin);
            let hi = ((f_hi / bin_hz).ceil() as usize).clamp(lo, max_bin);
            *slot = (lo, hi);
        }

        Self {
            frame_ms,
            hop_samples,
            hann,
            band_ranges,
            ring: Vec::with_capacity(FFT_SIZE * 2),
            samples_since_hop: 0,
            fft_re: [0.0; FFT_SIZE],
            fft_im: [0.0; FFT_SIZE],
            raw_db_frames: Vec::with_capacity(4096 * SPECTRUM_BANDS),
        }
    }

    fn frame_count(&self) -> usize {
        self.raw_db_frames.len() / SPECTRUM_BANDS
    }

    #[inline]
    fn push_sample(&mut self, s: f32) {
        self.ring.push(s);
        self.samples_since_hop += 1;

        if self.ring.len() >= FFT_SIZE && self.samples_since_hop >= self.hop_samples {
            if self.frame_count() < MAX_FRAMES {
                self.compute_frame();
            }
            self.samples_since_hop = 0;
            // Compact prefix periodically so memory stays O(FFT_SIZE)
            if self.ring.len() > FFT_SIZE * 4 {
                let keep_from = self.ring.len() - FFT_SIZE;
                self.ring.drain(0..keep_from);
            }
        }
    }

    fn compute_frame(&mut self) {
        let start = self.ring.len() - FFT_SIZE;
        for i in 0..FFT_SIZE {
            self.fft_re[i] = self.ring[start + i] * self.hann[i];
            self.fft_im[i] = 0.0;
        }

        fft_radix2_in_place(&mut self.fft_re, &mut self.fft_im);

        let norm = 2.0f32 / (FFT_SIZE as f32);
        for (b, &(lo, hi)) in self.band_ranges.iter().enumerate() {
            let mut sum_sq = 0.0f32;
            let count = (hi - lo + 1) as f32;
            for k in lo..=hi {
                let r = self.fft_re[k] * norm;
                let im = self.fft_im[k] * norm;
                sum_sq += r * r + im * im;
            }
            let rms = (sum_sq / count).sqrt();
            // Gentle perceptual brightness tilt (+0.32 dB/band) so treble & vocals stay expressive
            let tilt_db = (b as f32) * 0.32;
            let db = if rms > 1e-7 {
                20.0 * rms.log10() + tilt_db
            } else {
                -120.0
            };
            self.raw_db_frames.push(db);
        }
    }

    fn finish(self) -> AudioSpectrumData {
        let frame_count = self.frame_count();
        if frame_count == 0 {
            return AudioSpectrumData {
                bands: SPECTRUM_BANDS as u32,
                frame_ms: self.frame_ms,
                frame_count: 0,
                frames: Vec::new(),
            };
        }

        // Compute adaptive 96th-percentile peak across audible bins so both quiet acoustic
        // tracks and loud mastered tracks look expressive, while true silence stays at 0.
        let mut active_dbs: Vec<f32> = self
            .raw_db_frames
            .iter()
            .copied()
            .filter(|&db| db > -64.0)
            .collect();
        let ceiling_db = if active_dbs.len() >= 16 {
            active_dbs.sort_by(|a, b| a.total_cmp(b));
            let p96 = active_dbs[(active_dbs.len() * 96 / 100).min(active_dbs.len() - 1)];
            (p96 + 2.0).clamp(-34.0, 2.0)
        } else {
            -12.0
        };
        let dynamic_range_db = 44.0f32;
        let floor_db = ceiling_db - dynamic_range_db;

        let mut quantized = Vec::with_capacity(self.raw_db_frames.len());
        for db in self.raw_db_frames {
            if db <= floor_db {
                quantized.push(0u8);
            } else {
                let norm = ((db - floor_db) / dynamic_range_db).clamp(0.0, 1.0);
                let shaped = norm.powf(1.22);
                quantized.push((shaped * 255.0).round().clamp(0.0, 255.0) as u8);
            }
        }

        AudioSpectrumData {
            bands: SPECTRUM_BANDS as u32,
            frame_ms: self.frame_ms,
            frame_count: frame_count as u32,
            frames: quantized,
        }
    }
}

/// Zero-dependency in-place iterative Radix-2 Cooley-Tukey FFT (N must be power of two).
fn fft_radix2_in_place(re: &mut [f32; FFT_SIZE], im: &mut [f32; FFT_SIZE]) {
    // Bit-reversal permutation
    let mut j = 0usize;
    for i in 1..FFT_SIZE {
        let mut bit = FFT_SIZE >> 1;
        while (j & bit) != 0 {
            j ^= bit;
            bit >>= 1;
        }
        j ^= bit;
        if i < j {
            re.swap(i, j);
            im.swap(i, j);
        }
    }

    let mut len = 2usize;
    while len <= FFT_SIZE {
        let half = len >> 1;
        let ang = -2.0 * PI / (len as f32);
        let wlen_re = ang.cos();
        let wlen_im = ang.sin();

        let mut start = 0usize;
        while start < FFT_SIZE {
            let mut w_re = 1.0f32;
            let mut w_im = 0.0f32;
            for k in 0..half {
                let u = start + k;
                let v = u + half;
                let vr = re[v] * w_re - im[v] * w_im;
                let vi = re[v] * w_im + im[v] * w_re;
                re[v] = re[u] - vr;
                im[v] = im[u] - vi;
                re[u] += vr;
                im[u] += vi;

                let next_re = w_re * wlen_re - w_im * wlen_im;
                let next_im = w_re * wlen_im + w_im * wlen_re;
                w_re = next_re;
                w_im = next_im;
            }
            start += len;
        }
        len <<= 1;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fft_analyzer_separates_bass_treble_and_silence_cleanly() {
        let sr = 44_100.0f32;
        let hop = (sr * 0.05) as usize;
        let mut analyzer = StreamingSpectrumAnalyzer::new(sr, hop, 50);

        // 0.0s - 0.5s: 120 Hz bass sine wave
        for i in 0..22_050 {
            let s = 0.7 * (2.0 * PI * 120.0 * (i as f32) / sr).sin();
            analyzer.push_sample(s);
        }
        // 0.5s - 1.0s: complete silence
        for _ in 0..22_050 {
            analyzer.push_sample(0.0);
        }
        // 1.0s - 1.5s: 4000 Hz treble sine wave
        for i in 0..22_050 {
            let s = 0.6 * (2.0 * PI * 4000.0 * (i as f32) / sr).sin();
            analyzer.push_sample(s);
        }

        let spec = analyzer.finish();
        assert_eq!(spec.bands, SPECTRUM_BANDS as u32);
        assert!(spec.frame_count >= 25);

        let band_at = |frame: usize, b: usize| -> u8 { spec.frames[frame * SPECTRUM_BANDS + b] };

        // Frame ~5 (mid-bass segment): low bands (2..6) >> high bands (17..22)
        let bass_low: u32 = (2..6).map(|b| band_at(5, b) as u32).sum();
        let bass_high: u32 = (17..22).map(|b| band_at(5, b) as u32).sum();
        assert!(bass_low > bass_high * 3 + 100, "bass_low={bass_low}, bass_high={bass_high}");

        // Frame ~15 (mid-silence segment): all bands == 0
        let silence_sum: u32 = (0..SPECTRUM_BANDS).map(|b| band_at(15, b) as u32).sum();
        assert_eq!(silence_sum, 0, "silence frame should be zero");

        // Frame ~24 (mid-treble segment): high bands (16..21) >> low bands (0..6)
        let treb_low: u32 = (0..6).map(|b| band_at(24, b) as u32).sum();
        let treb_high: u32 = (16..21).map(|b| band_at(24, b) as u32).sum();
        assert!(treb_high > treb_low * 3 + 100, "treb_high={treb_high}, treb_low={treb_low}");

        // Cache roundtrip verification
        let tmp = std::env::temp_dir().join("aio_spec_test_cache");
        let _ = fs::remove_dir_all(&tmp);
        let cache_file = build_cache_path("/music/demo.flac", 12345, tmp.to_str().unwrap()).unwrap();
        save_cache(&cache_file, &spec).unwrap();
        let loaded = load_cache(&cache_file).expect("cache hit");
        assert_eq!(loaded.bands, spec.bands);
        assert_eq!(loaded.frame_ms, spec.frame_ms);
        assert_eq!(loaded.frame_count, spec.frame_count);
        assert_eq!(loaded.frames, spec.frames);
        let _ = fs::remove_dir_all(&tmp);
    }
}

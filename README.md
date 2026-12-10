# AiO (All in One)

Lightweight, minimalist, local-first **Novel · Comic · Music** library for **Windows, Android Phone, and Android Tablet**, with optional self-hosted E2EE P2P sync.

## Highlights

- **Pure Local Directory Reading**: Keeps your `Library/Music`, `Library/Novels`, and `Library/Comics` completely open and human-readable — zero proprietary lock-in.
- **Portable Windows App**: Stores `config/` and `./Library` right alongside `aio.exe`, with native Win32 drag-and-drop import and Windows 11 DWM title-bar sync.
- **Novels**: Fast Rust-parsed EPUB & UTF-8/GBK/UTF-16 TXT with cached chapter splitting, 4 eye-care palettes, bookmarks, wide-screen dual-column mode, and native Android volume-key page turning.
- **Comics**: Zero-extract CBZ/ZIP and image folders; vertical seamless webtoon scroll by default, switchable per-series to single or double-page spread; whole-series or single-chapter deletion for easy replacement.
- **Music**: Lossless/common formats (`FLAC/MP3/M4A/WAV/OGG/OPUS`), synced bilingual `.lrc` lyrics with pixel-exact centering, favorites & playlists, Android foreground lockscreen playback with album art, and embedded mini-player inside readers.
- **Optional Private Cloud + E2EE P2P Sync**:
  - 100% offline out of the box (no hardcoded servers).
  - Manual connect + 1-tap `aio://pair?...` pairing code.
  - Zero-knowledge client-side `XChaCha20-Poly1305` encryption + `iroh` QUIC TLS 1.3 P2P hole-punching with self-hosted relay fallback.
  - Real-time download-style Sync Queue, offline-holder badges, metered Wi-Fi guard, and in-app self-hosted update acceleration proxy.

## Self-Hosting the Private Coordinator & Relay

See [`server/deploy/docker-compose.yml`](server/deploy/docker-compose.yml) and [`server/deploy/relay.toml`](server/deploy/relay.toml).

```bash
# On your VPS inside /opt/aio:
docker compose pull && docker compose up -d
```

- Coordinator API & Update Proxy: port `18443`
- `iroh-relay` encrypted relay: port `18444`

## Project Layout

- `aio/` — Flutter + Rust (`flutter_rust_bridge`) Windows & Android client
- `server/` — Lightweight Rust (`axum`) zero-knowledge coordinator + GitHub Release caching proxy
- `scripts/` — Local release packaging helper (`publish_release.ps1`)
- `.github/workflows/` — Automated GHCR container build for `aio-coordinator`

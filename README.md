# AiO (All in One)

[中文说明](#-中文说明) · [English](#-english) · [Releases 下载](https://github.com/134679su7-code/AiO/releases/latest)

> 极简、轻量、本地优先的跨端 **小说 · 漫画 · 音乐** 一体化个人媒体库，面向 **Windows、Android 手机与 Android 平板**；内置隐私加密保险柜、书架合集、EPUB 3 / CBZ 整理工具，并支持可选的自托管端到端加密 P2P 同步与跨端互传。
>
> A lightweight, minimalist, local-first **Novel · Comic · Music** personal library for **Windows, Android Phone, and Android Tablet** — featuring a local encrypted Vault, Shelf Bundles, built-in EPUB 3 & CBZ organizers, and optional self-hosted E2EE P2P sync & Quick Drop.

---

## 🇨🇳 中文说明

### 核心特性

- **纯粹的本地目录书库（零锁定）**
  - 直接读取并维护开放可读的 `Library/Novels`、`Library/Comics`、`Library/Music` 目录；Windows 版本采用绿色便携设计，`config/` 与 `./Library` 紧随 `AiO.exe` 同目录，拷走即用，支持原生拖入导入、导出原文件与系统托盘常驻。
- **小说阅读器（EPUB 3 / TXT / Markdown / PDF）**
  - Rust 高速解析与缓存分章，自动识别 UTF-8 / GBK / UTF-16 编码，内置词组级简繁互转；
  - 4 套护眼主题、宽屏双栏、书签、独立「番外」分组与进度隔离、Android 音量键翻页、封面与元数据原地编辑。
- **漫画阅读器（CBZ / ZIP / 7Z / 散图文件夹 / AVIF）**
  - 零解压直读，纯 Rust 高速解码 AVIF / WebP / PNG / JPG 并提前探测尺寸防跳动；
  - 默认无缝条漫滚动（连续实时拖动进度条），支持按作品独立切换单页 / 双页及日漫右翻；支持分话「番外」分组（`130+8 话`）、长按/右键保存与复制单张原图、单话原地替换与增量同步。
- **音乐播放器（FLAC / MP3 / M4A / WAV / OGG / OPUS）**
  - 原生无损与常见音频播放、FFT 音频频谱可视化、封面沉浸取色、按歌手/专辑/歌单/文件夹浏览；
  - 双语 `.lrc` 歌词居中滚动、桌面与手机双行悬浮歌词、内嵌标签与封面/歌词编辑、阅读器内嵌迷你播放条。
- **书架合集（3×3 随机九宫格 + 原位模糊悬浮窗）**
  - 专为画师短漫集、同作者短篇小说与系列套装设计，与顶部「分类」标签彻底解耦；
  - 主书架折叠为 1 张 3×3 随机九宫格封面卡（支持换一批或指定单图），点击后从卡片原位平滑展开高斯模糊悬浮窗，零文件挪动、零重传、支持搜索穿透。
- **本地加密隐私空间（Vault）**
  - 独立加密存储，口令派生主密钥（本地基于系统凭据安全持久化，手动锁定关闭），与公开书库及云同步严格隔离；
  - 支持在已启用保险柜的设备之间走 X25519 端到端密封的静默互传，不留传输记录。
- **内置轻量「工具」工作台**
  - **小说整理 · EPUB 3**：支持 TXT / Markdown / 网页复制粘贴拼章与现有 EPUB 双向编辑，自动分章清洗并打包标准 EPUB 3；
  - **漫画整理 · CBZ + ComicInfo.xml**：支持散图文件夹 / ZIP / 7Z 与现有漫画原地编辑/追加新话，未改动分话零改写不重传；支持导入后直接收入指定合集。
- **可选自托管端到端加密 P2P 同步 & 跨端互传（Quick Drop）**
  - 开箱 100% 纯离线使用，不内置任何第三方服务器；支持扫码/口令 `aio://pair?...` 一键配对；
  - 客户端 `XChaCha20-Poly1305` 零知识加密 + `iroh` QUIC TLS 1.3 P2P 打洞直连（自托管中继自动兜底）；
  - 跨设备秒传文本、图片与文件（支持像微信一样直接从互传列表把文件拖出到桌面），以及局域网/公网快速重连与内置更新加速代理。

### 自托管私人协调服与中继服

部署配置见 [`server/deploy/docker-compose.yml`](server/deploy/docker-compose.yml) 与 [`server/deploy/relay.toml`](server/deploy/relay.toml)：

```bash
# 在你的服务器 /opt/aio 目录下执行：
docker compose pull && docker compose up -d
```

- 协调服务 API & 更新加速代理：端口 `18443`
- `iroh-relay` 加密中继服务：端口 `18444`

---

## 🇬🇧 English

### Highlights

- **Local-First, Open Directory Layout**: Reads and keeps your `Library/Novels`, `Library/Comics`, and `Library/Music` clean and human-readable — zero proprietary lock-in. Portable Windows build keeps `config/` and `./Library` right alongside `AiO.exe` with native Win32 drag-and-drop and system tray support.
- **Novels (`EPUB 3` / `TXT` / `Markdown` / `PDF`)**: Fast Rust-powered parsing & chapter caching, automatic UTF-8/GBK/UTF-16 detection, Simplified/Traditional Chinese conversion, 4 eye-care palettes, wide-screen dual-column layout, bookmarks, isolated **Extras** groups, in-place EPUB metadata/cover editing, and Android volume-key page turning.
- **Comics (`CBZ` / `ZIP` / `7Z` / Image Folders / `AVIF`)**: Zero-extract reading with pure-Rust AVIF decoding and zero-decode dimension probing, smooth continuous Webtoon scroll with real-time continuous scrubbing, per-series single/double-page & RTL manga modes, **Extras** grouping (`130+8`), right-click/long-press original image save/copy, and single-chapter in-place replacement without full-series re-sync.
- **Music (`FLAC` / `MP3` / `M4A` / `WAV` / `OGG` / `OPUS`)**: FFT audio spectrum visualizer, cover ambient theming, synced bilingual `.lrc` lyrics, floating desktop/mobile lyrics, embedded tag/cover/lyric editor, artist/album/folder/playlist views, and reader-embedded mini-player.
- **Shelf Bundles (3×3 Randomized Collage + In-Place Blurred Popover)**: Collapse short comics or short stories into a single stacked 3×3 randomized cover card on the main shelf; tapping expands a blurred floating popover directly from the card's exact position with compact cards and search penetration — zero disk moves, zero re-transfer.
- **Local Encrypted Vault**: Isolated chunked-encrypted private library (`XChaCha20-Poly1305`) completely excluded from public sync, with optional X25519-sealed silent vault-to-vault P2P transfer between paired devices.
- **Built-In Organizers (`Tools` Tab)**:
  - **EPUB 3 Organizer & Editor**: Converts TXT / Markdown / pasted web chapters or edits existing EPUBs into clean EPUB 3 files.
  - **CBZ + ComicInfo.xml Organizer**: Losslessly packs folders / ZIP / 7Z or updates existing series in-place with deterministic ZIP metadata and direct import-to-bundle support.
- **Optional Self-Hosted E2EE P2P Sync & Quick Drop**:
  - 100% offline out of the box (no hardcoded servers); 1-tap `aio://pair?...` pairing.
  - Zero-knowledge client-side `XChaCha20-Poly1305` encryption + `iroh` QUIC TLS 1.3 P2P hole-punching with self-hosted relay fallback, non-blocking instant startup/reconnect, metered Wi-Fi guard, drag-out Quick Drop file sharing, and self-hosted GitHub Release update proxy.

### Self-Hosting Coordinator & Relay

See [`server/deploy/docker-compose.yml`](server/deploy/docker-compose.yml) and [`server/deploy/relay.toml`](server/deploy/relay.toml).

```bash
# On your VPS inside /opt/aio:
docker compose pull && docker compose up -d
```

- Coordinator API & Update Proxy: port `18443`
- `iroh-relay` encrypted relay: port `18444`

---

## Project Layout / 目录结构

- `aio/` — Flutter + Rust (`flutter_rust_bridge`) Windows & Android client
- `server/` — Lightweight Rust (`axum`) zero-knowledge coordinator + GitHub Release caching proxy
- `scripts/` — Local release packaging helper (`publish_release.ps1`)
- `.github/workflows/` — Automated GHCR container build for `aio-coordinator`

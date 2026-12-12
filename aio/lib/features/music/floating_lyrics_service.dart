import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/features/music/full_player_page.dart';
import 'package:aio/features/music/music_controller.dart';
import 'package:aio/src/rust/api/models.dart';

/// Resolved native overlay frame for both Windows GDI+ and Android WindowManager.
class FloatingLyricsPayload {
  final String topText;
  final String bottomText;

  /// `0` = top line is active karaoke line;
  /// `1` = bottom line is active karaoke line (staggered alternating dual-line);
  /// `2` = bilingual pair (both top original & bottom translation sweep together).
  final int activeSlot;

  /// True for classic monolingual dual-line desktop mode (top left-aligned, bottom right-aligned).
  final bool staggeredAlign;

  /// Initial karaoke sweep fraction (`0.0..1.0`) at the moment this payload is emitted.
  final double progress;

  /// Duration of the active lyric line in milliseconds for smooth native 30fps sweep.
  /// `0` disables sweep (e.g. title/artist fallback during instrumental intro).
  final int durationMs;

  const FloatingLyricsPayload({
    required this.topText,
    required this.bottomText,
    required this.activeSlot,
    required this.staggeredAlign,
    required this.progress,
    required this.durationMs,
  });
}

/// Cross-platform native floating/desktop lyrics coordinator.
///
/// - **Windows**: Pure Win32 + GDI+ layered transparent topmost window with
///   pixel-exact karaoke sweep fill, classic staggered dual-line / bilingual layout,
///   unified vector hover toolbar, drag persistence, click-through lock & tray controls.
/// - **Android**: Pure Kotlin WindowManager overlay with the EXACT SAME 5 custom
///   vector icons, pixel-exact karaoke sweep fill, dual-line / bilingual layout,
///   drag persistence, tap controls & click-through lock.
///
/// Sends IPC updates ONLY on lyric line changes, play/pause, seek, or setting changes
/// (~1 tiny call every 3–5 seconds); smooth 30fps karaoke sweep runs natively on-platform.
class FloatingLyricsService with WidgetsBindingObserver {
  FloatingLyricsService._();
  static final FloatingLyricsService instance = FloatingLyricsService._();

  static const _channel = MethodChannel('com.aio.media.aio/floating_lyrics');

  AioAppState? _appState;
  MusicController? _music;
  bool _attached = false;
  bool _appFocused = true;
  bool _pendingEnableAfterPermission = false;
  String? _lastSignature;

  static String get featureLabel => Platform.isWindows ? '桌面歌词' : '悬浮歌词';

  /// Pure visibility rule (unit-testable):
  /// Hide floating lyrics ONLY when the user is actively focused inside AiO's
  /// FullPlayerPage; show whenever enabled + track loaded, including when AiO
  /// loses focus or goes to background while FullPlayerPage remains open.
  static bool shouldShowOverlay({
    required bool enabled,
    required bool hasTrack,
    required bool isFullPlayerOpen,
    required bool appFocused,
  }) {
    if (!enabled || !hasTrack) return false;
    if (isFullPlayerOpen && appFocused) return false;
    return true;
  }

  void attach({
    required AioAppState appState,
    required MusicController music,
  }) {
    if (_attached) return;
    _attached = true;
    _appState = appState;
    _music = music;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle != null) {
      _appFocused = lifecycle == AppLifecycleState.resumed;
    }

    WidgetsBinding.instance.addObserver(this);
    _channel.setMethodCallHandler(_handleNativeCallback);
    appState.addListener(_syncToNative);
    music.lyricRevision.addListener(_syncToNative);
    music.seekRevision.addListener(_syncOnSeek);
    music.metaRevision.addListener(_syncToNative);
    music.isPlayingNotifier.addListener(_syncToNative);
    FullPlayerPage.openCountNotifier.addListener(_syncToNative);

    _syncToNative();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final nextFocused = state == AppLifecycleState.resumed;
    if (nextFocused != _appFocused) {
      _appFocused = nextFocused;
      _syncToNative();
    }
  }

  static List<String> _splitLines(String raw) {
    return raw
        .split('\n')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
  }

  /// Pure deterministic dual-line + karaoke timing resolver (directly unit-testable).
  static FloatingLyricsPayload resolveDisplay({
    required List<LrcLine> lyrics,
    required int activeIndex,
    required int effectivePosMs,
    required int trackDurationMs,
    required String fallbackTitle,
    required String fallbackArtist,
    required bool dualLine,
  }) {
    if (lyrics.isEmpty || activeIndex < 0 || activeIndex >= lyrics.length) {
      return FloatingLyricsPayload(
        topText: fallbackTitle,
        bottomText: dualLine ? fallbackArtist : '',
        activeSlot: 0,
        staggeredAlign: false,
        progress: 0.0,
        durationMs: 0,
      );
    }

    final curParts = _splitLines(lyrics[activeIndex].text);
    final curPrimary = curParts.isNotEmpty ? curParts.first : fallbackTitle;
    final curSecondary = curParts.length > 1 ? curParts[1] : '';

    final startMs = lyrics[activeIndex].timeMs.toInt();
    int rawDurMs;
    if (activeIndex + 1 < lyrics.length) {
      rawDurMs = lyrics[activeIndex + 1].timeMs.toInt() - startMs;
    } else if (trackDurationMs > startMs) {
      rawDurMs = trackDurationMs - startMs;
    } else {
      rawDurMs = 4500;
    }
    // Keep sweep cadence natural: avoid ultra-fast flashes or 60s outro crawls
    final durMs = rawDurMs.clamp(650, 12000);
    final progress =
        ((effectivePosMs - startMs) / durMs).clamp(0.0, 1.0);

    // 1. Single-line compact mode
    if (!dualLine) {
      return FloatingLyricsPayload(
        topText: curPrimary,
        bottomText: '',
        activeSlot: 0,
        staggeredAlign: false,
        progress: progress,
        durationMs: durMs,
      );
    }

    // 2. Dual-line bilingual track (original + translation)
    if (curSecondary.isNotEmpty) {
      return FloatingLyricsPayload(
        topText: curPrimary,
        bottomText: curSecondary,
        activeSlot: 2,
        staggeredAlign: false,
        progress: progress,
        durationMs: durMs,
      );
    }

    // 3. Dual-line monolingual track: classic staggered alternating 2-line karaoke
    //    (even lines on top-left, odd lines on bottom-right; inactive line previews next lyric).
    String nextPrimary = '';
    if (activeIndex + 1 < lyrics.length) {
      final nextParts = _splitLines(lyrics[activeIndex + 1].text);
      if (nextParts.isNotEmpty) {
        nextPrimary = nextParts.first;
      }
    }
    final activeIsTop = (activeIndex % 2 == 0);
    return FloatingLyricsPayload(
      topText: activeIsTop ? curPrimary : nextPrimary,
      bottomText: activeIsTop ? nextPrimary : curPrimary,
      activeSlot: activeIsTop ? 0 : 1,
      staggeredAlign: true,
      progress: progress,
      durationMs: durMs,
    );
  }

  Future<bool> hasPermission() async {
    if (!Platform.isAndroid && !Platform.isWindows) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('hasPermission');
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> toggleEnabled(BuildContext context, bool enable) async {
    final appState = _appState;
    if (appState == null) return false;

    if (!enable) {
      _pendingEnableAfterPermission = false;
      await appState.updateDevice(
        appState.device.copyWith(
          floatingLyricsEnabled: false,
          floatingLyricsLocked: false,
        ),
      );
      return false;
    }

    if (Platform.isAndroid) {
      final granted = await hasPermission();
      if (!granted) {
        if (!context.mounted) return false;
        final go = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('开启悬浮歌词'),
            content: const Text(
              '需要授予 AiO「显示在其他应用上层」权限，切到桌面或使用其他应用时即可悬浮显示实时歌词。',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('前往开启'),
              ),
            ],
          ),
        );
        if (go != true) return false;
        _pendingEnableAfterPermission = true;
        try {
          await _channel.invokeMethod<bool>('requestPermission');
        } catch (_) {}
        return false;
      }
    }

    await appState.updateDevice(
      appState.device.copyWith(floatingLyricsEnabled: true),
    );
    if (context.mounted) {
      final inFullPlayer = FullPlayerPage.isOpen && _appFocused;
      AioToast.show(
        context,
        inFullPlayer
            ? '已开启$featureLabel（切出播放页或切至其他应用时自动显示）'
            : (Platform.isWindows
                ? '已开启桌面歌词（悬停可拖动或控制）'
                : '已开启悬浮歌词（拖动可调位置，轻点可控制）'),
      );
    }
    return true;
  }

  Future<void> setLocked(bool locked) async {
    final appState = _appState;
    if (appState == null) return;
    await appState.updateDevice(
      appState.device.copyWith(floatingLyricsLocked: locked),
    );
  }

  Future<void> setSizeLevel(int sizeLevel) async {
    final appState = _appState;
    if (appState == null) return;
    await appState.updateDevice(
      appState.device.copyWith(floatingLyricsSize: sizeLevel.clamp(0, 2)),
    );
  }

  Future<void> setDualLine(bool dualLine) async {
    final appState = _appState;
    if (appState == null) return;
    await appState.updateDevice(
      appState.device.copyWith(floatingLyricsDualLine: dualLine),
    );
  }

  Future<void> resetPosition() async {
    try {
      await _channel.invokeMethod<bool>('resetPosition');
    } catch (_) {}
  }

  Future<void> _handleNativeCallback(MethodCall call) async {
    final appState = _appState;
    final music = _music;
    if (appState == null || music == null) return;

    if (call.method == 'onWindowFocusChanged') {
      final focused = call.arguments == true;
      if (focused != _appFocused) {
        _appFocused = focused;
        _syncToNative();
      }
      return;
    }

    if (call.method == 'onPermissionChanged') {
      final granted = call.arguments == true;
      if (granted && _pendingEnableAfterPermission) {
        _pendingEnableAfterPermission = false;
        await appState.updateDevice(
          appState.device.copyWith(floatingLyricsEnabled: true),
        );
      } else if (granted && appState.device.floatingLyricsEnabled) {
        _lastSignature = null;
        _syncToNative();
      }
      return;
    }

    if (call.method != 'onAction') return;
    final action = call.arguments as String? ?? '';
    switch (action) {
      case 'prev':
        await music.previous();
      case 'toggle':
        await music.togglePlayPause();
      case 'next':
        await music.next();
      case 'lock':
        await setLocked(true);
      case 'unlock':
        await setLocked(false);
      case 'close':
        await appState.updateDevice(
          appState.device.copyWith(
            floatingLyricsEnabled: false,
            floatingLyricsLocked: false,
          ),
        );
      case 'toggleVisible':
        final next = !appState.device.floatingLyricsEnabled;
        await appState.updateDevice(
          appState.device.copyWith(
            floatingLyricsEnabled: next,
            floatingLyricsLocked:
                next ? appState.device.floatingLyricsLocked : false,
          ),
        );
    }
  }

  void _syncOnSeek() {
    _lastSignature = null;
    _syncToNative();
  }

  void _syncToNative() {
    if (!Platform.isWindows && !Platform.isAndroid) return;
    final appState = _appState;
    final music = _music;
    if (appState == null || music == null) return;

    final d = appState.device;
    final track = music.currentTrack;
    final enabled = d.floatingLyricsEnabled;
    final visible = shouldShowOverlay(
      enabled: enabled,
      hasTrack: track != null,
      isFullPlayerOpen: FullPlayerPage.isOpen,
      appFocused: _appFocused,
    );
    final playing = music.isPlaying;
    final locked = d.floatingLyricsLocked;
    final sizeLevel = d.floatingLyricsSize.clamp(0, 2);
    final dualLine = d.floatingLyricsDualLine;

    final effectivePosMs =
        music.interpolatedPositionMs + music.currentLyricOffsetMs;
    final payload = track != null
        ? resolveDisplay(
            lyrics: music.lyrics,
            activeIndex: music.activeLyricIndex,
            effectivePosMs: effectivePosMs,
            trackDurationMs: music.duration.inMilliseconds,
            fallbackTitle: track.title,
            fallbackArtist: track.artist,
            dualLine: dualLine,
          )
        : const FloatingLyricsPayload(
            topText: '',
            bottomText: '',
            activeSlot: 0,
            staggeredAlign: false,
            progress: 0.0,
            durationMs: 0,
          );

    // Include quantized progress only when paused or seeking so playing ticks don't re-send
    final sig =
        '$enabled|$visible|$playing|$locked|$sizeLevel|$dualLine|'
        '${music.activeLyricIndex}|${track?.id}|${payload.activeSlot}|'
        '${payload.staggeredAlign}|${payload.topText}|${payload.bottomText}|'
        '${payload.durationMs}';
    if (sig == _lastSignature) return;
    _lastSignature = sig;

    _channel.invokeMethod<bool>('update', {
      'enabled': enabled,
      'visible': visible,
      'playing': playing,
      'locked': locked,
      'sizeLevel': sizeLevel,
      'primary': payload.topText,
      'secondary': payload.bottomText,
      'activeSlot': payload.activeSlot,
      'staggeredAlign': payload.staggeredAlign,
      'progress': payload.progress,
      'durationMs': payload.durationMs,
    }).catchError((_) => false);
  }
}

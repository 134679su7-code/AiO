import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/features/music/full_player_page.dart';
import 'package:aio/features/music/music_controller.dart';

/// Cross-platform native floating/desktop lyrics coordinator.
///
/// - **Windows**: Drives a native Win32 + GDI+ layered transparent topmost window
///   with hover transport controls, drag-to-move persistence, click-through lock,
///   and system tray toggle/unlock — staying visible even when AiO is minimized to tray.
/// - **Android**: Drives a native WindowManager `TYPE_APPLICATION_OVERLAY` overlay
///   with on-demand permission flow, tap controls, drag persistence, and click-through
///   lock — staying floating over other apps while AiO plays in the background.
///
/// Automatically hides while [FullPlayerPage] is open (preventing duplicate lyrics)
/// and sends IPC updates ONLY when lyric text, play state, lock, or size changes.
class FloatingLyricsService {
  FloatingLyricsService._();
  static final FloatingLyricsService instance = FloatingLyricsService._();

  static const _channel = MethodChannel('com.aio.media.aio/floating_lyrics');

  AioAppState? _appState;
  MusicController? _music;
  bool _attached = false;
  bool _pendingEnableAfterPermission = false;
  String? _lastSignature;

  static String get featureLabel => Platform.isWindows ? '桌面歌词' : '悬浮歌词';

  void attach({
    required AioAppState appState,
    required MusicController music,
  }) {
    if (_attached) return;
    _attached = true;
    _appState = appState;
    _music = music;

    _channel.setMethodCallHandler(_handleNativeCallback);
    appState.addListener(_syncToNative);
    music.lyricRevision.addListener(_syncToNative);
    music.metaRevision.addListener(_syncToNative);
    music.isPlayingNotifier.addListener(_syncToNative);
    FullPlayerPage.openCountNotifier.addListener(_syncToNative);

    _syncToNative();
  }

  /// Pure helper for resolving primary & secondary floating lyric lines (testable).
  static ({String primary, String secondary}) resolveLines({
    required List<String> lyricLines,
    required String fallbackTitle,
    required String fallbackArtist,
  }) {
    if (lyricLines.isNotEmpty) {
      return (
        primary: lyricLines.first,
        secondary: lyricLines.length > 1 ? lyricLines[1] : '',
      );
    }
    return (
      primary: fallbackTitle,
      secondary: fallbackArtist,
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
      AioToast.show(
        context,
        Platform.isWindows
            ? '已开启桌面歌词（悬停可拖动或控制）'
            : '已开启悬浮歌词（拖动可调位置，轻点可控制）',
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

  Future<void> resetPosition() async {
    try {
      await _channel.invokeMethod<bool>('resetPosition');
    } catch (_) {}
  }

  Future<void> _handleNativeCallback(MethodCall call) async {
    final appState = _appState;
    final music = _music;
    if (appState == null || music == null) return;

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
            floatingLyricsLocked: next ? appState.device.floatingLyricsLocked : false,
          ),
        );
    }
  }

  void _syncToNative() {
    if (!Platform.isWindows && !Platform.isAndroid) return;
    final appState = _appState;
    final music = _music;
    if (appState == null || music == null) return;

    final d = appState.device;
    final track = music.currentTrack;
    final enabled = d.floatingLyricsEnabled;
    final visible = enabled && track != null && !FullPlayerPage.isOpen;
    final playing = music.isPlaying;
    final locked = d.floatingLyricsLocked;
    final sizeLevel = d.floatingLyricsSize.clamp(0, 2);

    final resolved = track != null
        ? resolveLines(
            lyricLines: music.currentLyricLines,
            fallbackTitle: track.title,
            fallbackArtist: track.artist,
          )
        : (primary: '', secondary: '');

    final sig =
        '$enabled|$visible|$playing|$locked|$sizeLevel|${resolved.primary}|${resolved.secondary}';
    if (sig == _lastSignature) return;
    _lastSignature = sig;

    _channel.invokeMethod<bool>('update', {
      'enabled': enabled,
      'visible': visible,
      'playing': playing,
      'locked': locked,
      'sizeLevel': sizeLevel,
      'primary': resolved.primary,
      'secondary': resolved.secondary,
    }).catchError((_) => false);
  }
}

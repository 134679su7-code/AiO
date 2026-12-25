import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';

import 'package:aio/core/services/native_pdf_service.dart';
import 'package:aio/core/state/media_extras.dart';
import 'package:aio/core/theme/window_chrome.dart';
import 'package:aio/features/novel/novel_session_cache.dart';
import 'package:aio/features/music/music_controller.dart';
import 'package:aio/src/rust/api/media.dart' as rust;
import 'package:aio/src/rust/api/models.dart';
import 'package:aio/src/rust/api/vault.dart' as rust_vault;

export 'package:aio/core/state/media_extras.dart';

String _generateDeviceId() {
  final rng = Random.secure();
  final bytes = List<int>.generate(12, (_) => rng.nextInt(256));
  final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  final prefix = Platform.isWindows ? 'win' : 'and';
  return '${prefix}_$hex';
}

/// Global settings (synced across all devices via VPS in Phase 2).
class GlobalSettings {
  final String themeMode; // 'system' | 'light' | 'dark'
  final String novelThemeId; // 'pure' | 'paper' | 'sage' | 'mist' | 'oled' | 'ink' | 'slate'
  final String novelLastLightThemeId;
  final String novelLastDarkThemeId;
  final double novelFontSize;
  final double novelLineHeight;
  final double novelHorizontalPadding;
  final double novelParagraphSpacing; // multiplier of fontSize (0.3 .. 1.4)
  final bool novelFirstLineIndent;
  final String novelPageMode; // 'scroll' | 'slide' | 'cover' | 'none' (legacy 'paged' -> 'slide')
  final bool novelEyeCare;
  final double novelAutoScrollSpeed; // px/sec in scroll mode (15..140)
  final bool novelShowStatusBar;
  final bool novelDualColumnWide;
  final String novelScriptMode; // 'original' | 'simplified' | 'traditional'
  final String pdfViewMode; // 'scroll' | 'single' | 'double'
  final bool pdfNightInvert;
  final String comicDefaultMode; // 'webtoon' | 'single' | 'double'
  final bool comicRtl;
  final bool comicShowStatusBar;
  final double comicPageGap; // px between webtoon pages (0..24)
  final double comicWebtoonMaxWidth; // desktop/tablet max column width (560..1280)
  final double comicAutoScrollSpeed; // px/sec in webtoon auto-scroll (15..180)
  final bool musicSpectrumEnabled;
  final bool syncDeleteEnabled;
  final bool useLocalTrash;

  const GlobalSettings({
    this.themeMode = 'system',
    this.novelThemeId = 'paper',
    this.novelLastLightThemeId = 'paper',
    this.novelLastDarkThemeId = 'ink',
    this.novelFontSize = 18.0,
    this.novelLineHeight = 1.85,
    this.novelHorizontalPadding = 22.0,
    this.novelParagraphSpacing = 0.72,
    this.novelFirstLineIndent = true,
    this.novelPageMode = 'scroll',
    this.novelEyeCare = false,
    this.novelAutoScrollSpeed = 42.0,
    this.novelShowStatusBar = true,
    this.novelDualColumnWide = false,
    this.novelScriptMode = 'original',
    this.pdfViewMode = 'scroll',
    this.pdfNightInvert = false,
    this.comicDefaultMode = 'webtoon',
    this.comicRtl = false,
    this.comicShowStatusBar = true,
    this.comicPageGap = 0.0,
    this.comicWebtoonMaxWidth = 860.0,
    this.comicAutoScrollSpeed = 55.0,
    this.musicSpectrumEnabled = true,
    this.syncDeleteEnabled = true,
    this.useLocalTrash = true,
  });

  GlobalSettings copyWith({
    String? themeMode,
    String? novelThemeId,
    String? novelLastLightThemeId,
    String? novelLastDarkThemeId,
    double? novelFontSize,
    double? novelLineHeight,
    double? novelHorizontalPadding,
    double? novelParagraphSpacing,
    bool? novelFirstLineIndent,
    String? novelPageMode,
    bool? novelEyeCare,
    double? novelAutoScrollSpeed,
    bool? novelShowStatusBar,
    bool? novelDualColumnWide,
    String? novelScriptMode,
    String? pdfViewMode,
    bool? pdfNightInvert,
    String? comicDefaultMode,
    bool? comicRtl,
    bool? comicShowStatusBar,
    double? comicPageGap,
    double? comicWebtoonMaxWidth,
    double? comicAutoScrollSpeed,
    bool? musicSpectrumEnabled,
    bool? syncDeleteEnabled,
    bool? useLocalTrash,
  }) {
    return GlobalSettings(
      themeMode: themeMode ?? this.themeMode,
      novelThemeId: novelThemeId ?? this.novelThemeId,
      novelLastLightThemeId:
          novelLastLightThemeId ?? this.novelLastLightThemeId,
      novelLastDarkThemeId: novelLastDarkThemeId ?? this.novelLastDarkThemeId,
      novelFontSize: novelFontSize ?? this.novelFontSize,
      novelLineHeight: novelLineHeight ?? this.novelLineHeight,
      novelHorizontalPadding: novelHorizontalPadding ?? this.novelHorizontalPadding,
      novelParagraphSpacing: novelParagraphSpacing ?? this.novelParagraphSpacing,
      novelFirstLineIndent: novelFirstLineIndent ?? this.novelFirstLineIndent,
      novelPageMode: novelPageMode ?? this.novelPageMode,
      novelEyeCare: novelEyeCare ?? this.novelEyeCare,
      novelAutoScrollSpeed: novelAutoScrollSpeed ?? this.novelAutoScrollSpeed,
      novelShowStatusBar: novelShowStatusBar ?? this.novelShowStatusBar,
      novelDualColumnWide: novelDualColumnWide ?? this.novelDualColumnWide,
      novelScriptMode: novelScriptMode ?? this.novelScriptMode,
      pdfViewMode: pdfViewMode ?? this.pdfViewMode,
      pdfNightInvert: pdfNightInvert ?? this.pdfNightInvert,
      comicDefaultMode: comicDefaultMode ?? this.comicDefaultMode,
      comicRtl: comicRtl ?? this.comicRtl,
      comicShowStatusBar: comicShowStatusBar ?? this.comicShowStatusBar,
      comicPageGap: comicPageGap ?? this.comicPageGap,
      comicWebtoonMaxWidth: comicWebtoonMaxWidth ?? this.comicWebtoonMaxWidth,
      comicAutoScrollSpeed: comicAutoScrollSpeed ?? this.comicAutoScrollSpeed,
      musicSpectrumEnabled: musicSpectrumEnabled ?? this.musicSpectrumEnabled,
      syncDeleteEnabled: syncDeleteEnabled ?? this.syncDeleteEnabled,
      useLocalTrash: useLocalTrash ?? this.useLocalTrash,
    );
  }

  Map<String, dynamic> toJson() => {
        'themeMode': themeMode,
        'novelThemeId': novelThemeId,
        'novelLastLightThemeId': novelLastLightThemeId,
        'novelLastDarkThemeId': novelLastDarkThemeId,
        'novelFontSize': novelFontSize,
        'novelLineHeight': novelLineHeight,
        'novelHorizontalPadding': novelHorizontalPadding,
        'novelParagraphSpacing': novelParagraphSpacing,
        'novelFirstLineIndent': novelFirstLineIndent,
        'novelPageMode': novelPageMode,
        'novelEyeCare': novelEyeCare,
        'novelAutoScrollSpeed': novelAutoScrollSpeed,
        'novelShowStatusBar': novelShowStatusBar,
        'novelDualColumnWide': novelDualColumnWide,
        'novelScriptMode': novelScriptMode,
        'pdfViewMode': pdfViewMode,
        'pdfNightInvert': pdfNightInvert,
        'comicDefaultMode': comicDefaultMode,
        'comicRtl': comicRtl,
        'comicShowStatusBar': comicShowStatusBar,
        'comicPageGap': comicPageGap,
        'comicWebtoonMaxWidth': comicWebtoonMaxWidth,
        'comicAutoScrollSpeed': comicAutoScrollSpeed,
        'musicSpectrumEnabled': musicSpectrumEnabled,
        'syncDeleteEnabled': syncDeleteEnabled,
        'useLocalTrash': useLocalTrash,
      };

  factory GlobalSettings.fromJson(Map<String, dynamic>? json) {
    if (json == null) return const GlobalSettings();
    final rawMode = (json['novelPageMode'] as String?) ?? 'scroll';
    final normalizedMode = rawMode == 'paged' ? 'slide' : rawMode;
    return GlobalSettings(
      themeMode: (json['themeMode'] as String?) ?? 'system',
      novelThemeId: (json['novelThemeId'] as String?) ?? 'paper',
      novelLastLightThemeId:
          (json['novelLastLightThemeId'] as String?) ?? 'paper',
      novelLastDarkThemeId: (json['novelLastDarkThemeId'] as String?) ?? 'ink',
      novelFontSize: (json['novelFontSize'] as num?)?.toDouble() ?? 18.0,
      novelLineHeight: (json['novelLineHeight'] as num?)?.toDouble() ?? 1.85,
      novelHorizontalPadding:
          (json['novelHorizontalPadding'] as num?)?.toDouble() ?? 22.0,
      novelParagraphSpacing:
          (json['novelParagraphSpacing'] as num?)?.toDouble() ?? 0.72,
      novelFirstLineIndent: (json['novelFirstLineIndent'] as bool?) ?? true,
      novelPageMode: normalizedMode,
      novelEyeCare: (json['novelEyeCare'] as bool?) ?? false,
      novelAutoScrollSpeed:
          ((json['novelAutoScrollSpeed'] as num?)?.toDouble() ?? 42.0)
              .clamp(15.0, 140.0)
              .toDouble(),
      novelShowStatusBar: (json['novelShowStatusBar'] as bool?) ?? true,
      novelDualColumnWide: (json['novelDualColumnWide'] as bool?) ?? false,
      novelScriptMode: (json['novelScriptMode'] as String?) ?? 'original',
      pdfViewMode: (json['pdfViewMode'] as String?) ?? 'scroll',
      pdfNightInvert: (json['pdfNightInvert'] as bool?) ?? false,
      comicDefaultMode: (json['comicDefaultMode'] as String?) ?? 'webtoon',
      comicRtl: (json['comicRtl'] as bool?) ?? false,
      comicShowStatusBar: (json['comicShowStatusBar'] as bool?) ?? true,
      comicPageGap: ((json['comicPageGap'] as num?)?.toDouble() ?? 0.0)
          .clamp(0.0, 24.0)
          .toDouble(),
      comicWebtoonMaxWidth:
          ((json['comicWebtoonMaxWidth'] as num?)?.toDouble() ?? 860.0)
              .clamp(560.0, 1280.0)
              .toDouble(),
      comicAutoScrollSpeed:
          ((json['comicAutoScrollSpeed'] as num?)?.toDouble() ?? 55.0)
              .clamp(15.0, 180.0)
              .toDouble(),
      musicSpectrumEnabled: (json['musicSpectrumEnabled'] as bool?) ?? true,
      syncDeleteEnabled: (json['syncDeleteEnabled'] as bool?) ?? true,
      useLocalTrash: (json['useLocalTrash'] as bool?) ?? true,
    );
  }
}

/// Strictly local per-device settings (NEVER synced to other devices).
/// Includes platform-specific capabilities like Windows drag-drop or Android volume keys,
/// plus manual opt-in private cloud connection settings.
class DeviceSettings {
  final String deviceId;
  final String deviceName;
  /// Detected form factor: 'pc' | 'phone' | 'tablet'
  final String deviceType;
  /// True once the user manually enters a custom device name; false enables auto-numbering (电脑 1 / 手机 1 / 平板 1).
  final bool deviceNameCustomized;
  final String libraryRootPath;
  final bool syncNovels;
  final bool syncComics;
  final bool syncMusic;
  // Android-only local settings (never synced)
  final bool wifiOnlyLargeSync;
  final bool novelVolumeKeyTurn;
  final bool musicYieldsVolumeKeys;
  // Local UX preferences (never synced):
  // startupTab: 'last' | 'novel' | 'comic' | 'music'
  final String startupTab;
  final int lastTabIndex;
  final bool keepScreenAwakeInReader;
  // Local reader brightness override: -1.0 = follow system, 0.05..1.0 = custom
  final double novelBrightness;
  // Windows-only local settings (never synced): 'ask' | 'copy' | 'move'
  final String desktopDropBehavior;
  final bool minimizeToTrayOnClose;
  // Local custom font loaded from config/fonts/ (empty = built-in RobotoMono + system CJK)
  final String customFontFamily;
  // Local floating/desktop lyrics settings (per-device, never synced)
  final bool floatingLyricsEnabled;
  final bool floatingLyricsLocked;
  final int floatingLyricsSize; // 0 = small, 1 = medium, 2 = large
  final bool floatingLyricsDualLine; // true = dual-line (translation or staggered next-line), false = single-line
  // Local playback memory (per-device, never synced to other devices)
  final String musicPlayMode; // 'sequence' | 'loopOne' | 'shuffle'
  final double musicVolume; // 0.0..1.0
  final String lastPlayedTrackId;
  final int lastPlayedPositionMs;
  final List<String> lastPlayedQueueIds;
  // Manual opt-in private cloud sync config (never hardcoded; fresh install stays 100% offline)
  final bool syncEnabled;
  final String syncServerUrl;
  final String syncRelayUrl;
  final String familyKey;
  final String irohSecretKeyHex;
  final int lastAppliedStateRevision;
  // Android-only per-device privacy & background keep-alive preferences (never synced)
  final bool vaultPrivacyGuard;
  final bool androidBackgroundKeepAlive;
  // Per-device normalized free-floating Vault ball position (0..1, never synced)
  final double vaultBallX;
  final double vaultBallY;

  const DeviceSettings({
    this.deviceId = '',
    this.deviceName = '',
    this.deviceType = '',
    this.deviceNameCustomized = false,
    this.libraryRootPath = '',
    this.syncNovels = true,
    this.syncComics = true,
    this.syncMusic = true,
    this.wifiOnlyLargeSync = true,
    this.novelVolumeKeyTurn = true,
    this.musicYieldsVolumeKeys = true,
    this.startupTab = 'last',
    this.lastTabIndex = 0,
    this.keepScreenAwakeInReader = true,
    this.novelBrightness = -1.0,
    this.desktopDropBehavior = 'ask',
    this.minimizeToTrayOnClose = true,
    this.customFontFamily = '',
    this.floatingLyricsEnabled = false,
    this.floatingLyricsLocked = false,
    this.floatingLyricsSize = 1,
    this.floatingLyricsDualLine = true,
    this.musicPlayMode = 'sequence',
    this.musicVolume = 1.0,
    this.lastPlayedTrackId = '',
    this.lastPlayedPositionMs = 0,
    this.lastPlayedQueueIds = const [],
    this.syncEnabled = false,
    this.syncServerUrl = '',
    this.syncRelayUrl = '',
    this.familyKey = '',
    this.irohSecretKeyHex = '',
    this.lastAppliedStateRevision = 0,
    this.vaultPrivacyGuard = true,
    this.androidBackgroundKeepAlive = true,
    this.vaultBallX = 0.92,
    this.vaultBallY = 0.78,
  });

  static final RegExp _autoNamePattern = RegExp(r'^(电脑|手机|平板)\s*\d+$');

  static bool isAutoGeneratedName(String name) {
    final t = name.trim();
    if (t.isEmpty || t == 'Windows PC' || t == 'Android Device') return true;
    return _autoNamePattern.hasMatch(t);
  }

  static String defaultAutoNameForType(String type, {int index = 1}) {
    final safeIdx = index < 1 ? 1 : index;
    switch (type) {
      case 'pc':
        return '电脑 $safeIdx';
      case 'tablet':
        return '平板 $safeIdx';
      default:
        return '手机 $safeIdx';
    }
  }

  String get effectiveDeviceType {
    if (deviceType == 'pc' || deviceType == 'phone' || deviceType == 'tablet') {
      return deviceType;
    }
    return Platform.isWindows ? 'pc' : 'phone';
  }

  bool get hasCloudConfig =>
      syncServerUrl.trim().isNotEmpty &&
      syncRelayUrl.trim().isNotEmpty &&
      familyKey.trim().isNotEmpty;

  List<String> get subscribedCategories => [
        if (syncNovels) 'novel',
        if (syncComics) 'comic',
        if (syncMusic) 'music',
      ];

  DeviceSettings copyWith({
    String? deviceId,
    String? deviceName,
    String? deviceType,
    bool? deviceNameCustomized,
    String? libraryRootPath,
    bool? syncNovels,
    bool? syncComics,
    bool? syncMusic,
    bool? wifiOnlyLargeSync,
    bool? novelVolumeKeyTurn,
    bool? musicYieldsVolumeKeys,
    String? startupTab,
    int? lastTabIndex,
    bool? keepScreenAwakeInReader,
    double? novelBrightness,
    String? desktopDropBehavior,
    bool? minimizeToTrayOnClose,
    String? customFontFamily,
    bool? floatingLyricsEnabled,
    bool? floatingLyricsLocked,
    int? floatingLyricsSize,
    bool? floatingLyricsDualLine,
    String? musicPlayMode,
    double? musicVolume,
    String? lastPlayedTrackId,
    int? lastPlayedPositionMs,
    List<String>? lastPlayedQueueIds,
    bool? syncEnabled,
    String? syncServerUrl,
    String? syncRelayUrl,
    String? familyKey,
    String? irohSecretKeyHex,
    int? lastAppliedStateRevision,
    bool? vaultPrivacyGuard,
    bool? androidBackgroundKeepAlive,
    double? vaultBallX,
    double? vaultBallY,
  }) {
    return DeviceSettings(
      deviceId: deviceId ?? this.deviceId,
      deviceName: deviceName ?? this.deviceName,
      deviceType: deviceType ?? this.deviceType,
      deviceNameCustomized: deviceNameCustomized ?? this.deviceNameCustomized,
      libraryRootPath: libraryRootPath ?? this.libraryRootPath,
      syncNovels: syncNovels ?? this.syncNovels,
      syncComics: syncComics ?? this.syncComics,
      syncMusic: syncMusic ?? this.syncMusic,
      wifiOnlyLargeSync: wifiOnlyLargeSync ?? this.wifiOnlyLargeSync,
      novelVolumeKeyTurn: novelVolumeKeyTurn ?? this.novelVolumeKeyTurn,
      musicYieldsVolumeKeys:
          musicYieldsVolumeKeys ?? this.musicYieldsVolumeKeys,
      startupTab: startupTab ?? this.startupTab,
      lastTabIndex: lastTabIndex ?? this.lastTabIndex,
      keepScreenAwakeInReader:
          keepScreenAwakeInReader ?? this.keepScreenAwakeInReader,
      novelBrightness: novelBrightness ?? this.novelBrightness,
      desktopDropBehavior: desktopDropBehavior ?? this.desktopDropBehavior,
      minimizeToTrayOnClose:
          minimizeToTrayOnClose ?? this.minimizeToTrayOnClose,
      customFontFamily: customFontFamily ?? this.customFontFamily,
      floatingLyricsEnabled:
          floatingLyricsEnabled ?? this.floatingLyricsEnabled,
      floatingLyricsLocked: floatingLyricsLocked ?? this.floatingLyricsLocked,
      floatingLyricsSize: floatingLyricsSize ?? this.floatingLyricsSize,
      floatingLyricsDualLine:
          floatingLyricsDualLine ?? this.floatingLyricsDualLine,
      musicPlayMode: musicPlayMode ?? this.musicPlayMode,
      musicVolume: musicVolume ?? this.musicVolume,
      lastPlayedTrackId: lastPlayedTrackId ?? this.lastPlayedTrackId,
      lastPlayedPositionMs: lastPlayedPositionMs ?? this.lastPlayedPositionMs,
      lastPlayedQueueIds: lastPlayedQueueIds ?? this.lastPlayedQueueIds,
      syncEnabled: syncEnabled ?? this.syncEnabled,
      syncServerUrl: syncServerUrl ?? this.syncServerUrl,
      syncRelayUrl: syncRelayUrl ?? this.syncRelayUrl,
      familyKey: familyKey ?? this.familyKey,
      irohSecretKeyHex: irohSecretKeyHex ?? this.irohSecretKeyHex,
      lastAppliedStateRevision:
          lastAppliedStateRevision ?? this.lastAppliedStateRevision,
      vaultPrivacyGuard: vaultPrivacyGuard ?? this.vaultPrivacyGuard,
      androidBackgroundKeepAlive:
          androidBackgroundKeepAlive ?? this.androidBackgroundKeepAlive,
      vaultBallX: (vaultBallX ?? this.vaultBallX).clamp(0.0, 1.0).toDouble(),
      vaultBallY: (vaultBallY ?? this.vaultBallY).clamp(0.0, 1.0).toDouble(),
    );
  }

  Map<String, dynamic> toJson() => {
        'deviceId': deviceId,
        'deviceName': deviceName,
        'deviceType': deviceType,
        'deviceNameCustomized': deviceNameCustomized,
        'libraryRootPath': libraryRootPath,
        'syncNovels': syncNovels,
        'syncComics': syncComics,
        'syncMusic': syncMusic,
        'wifiOnlyLargeSync': wifiOnlyLargeSync,
        'novelVolumeKeyTurn': novelVolumeKeyTurn,
        'musicYieldsVolumeKeys': musicYieldsVolumeKeys,
        'startupTab': startupTab,
        'lastTabIndex': lastTabIndex,
        'keepScreenAwakeInReader': keepScreenAwakeInReader,
        'novelBrightness': novelBrightness,
        'desktopDropBehavior': desktopDropBehavior,
        'minimizeToTrayOnClose': minimizeToTrayOnClose,
        'customFontFamily': customFontFamily,
        'floatingLyricsEnabled': floatingLyricsEnabled,
        'floatingLyricsLocked': floatingLyricsLocked,
        'floatingLyricsSize': floatingLyricsSize,
        'floatingLyricsDualLine': floatingLyricsDualLine,
        'musicPlayMode': musicPlayMode,
        'musicVolume': musicVolume,
        'lastPlayedTrackId': lastPlayedTrackId,
        'lastPlayedPositionMs': lastPlayedPositionMs,
        'lastPlayedQueueIds': lastPlayedQueueIds,
        'syncEnabled': syncEnabled,
        'syncServerUrl': syncServerUrl,
        'syncRelayUrl': syncRelayUrl,
        'familyKey': familyKey,
        'irohSecretKeyHex': irohSecretKeyHex,
        'lastAppliedStateRevision': lastAppliedStateRevision,
        'vaultPrivacyGuard': vaultPrivacyGuard,
        'androidBackgroundKeepAlive': androidBackgroundKeepAlive,
        'vaultBallX': vaultBallX,
        'vaultBallY': vaultBallY,
      };

  factory DeviceSettings.fromJson(Map<String, dynamic>? json) {
    final fallbackType = Platform.isWindows ? 'pc' : 'phone';
    final defaultName = defaultAutoNameForType(fallbackType);
    if (json == null) {
      return DeviceSettings(
        deviceId: _generateDeviceId(),
        deviceName: defaultName,
        deviceType: fallbackType,
        deviceNameCustomized: false,
      );
    }
    final rawId = (json['deviceId'] as String?)?.trim() ?? '';
    final savedType = (json['deviceType'] as String?)?.trim() ?? '';
    final effectiveType =
        (savedType == 'pc' || savedType == 'phone' || savedType == 'tablet')
            ? savedType
            : fallbackType;
    final rawName = (json['deviceName'] as String?)?.trim() ?? '';
    final hasExplicitFlag = json.containsKey('deviceNameCustomized');
    final customized = hasExplicitFlag
        ? (json['deviceNameCustomized'] as bool? ?? false)
        : (rawName.isNotEmpty && !isAutoGeneratedName(rawName));
    final resolvedName = customized
        ? rawName
        : (rawName.isNotEmpty && !isAutoGeneratedName(rawName)
            ? rawName
            : defaultAutoNameForType(effectiveType));
    return DeviceSettings(
      deviceId: rawId.isNotEmpty ? rawId : _generateDeviceId(),
      deviceName: resolvedName,
      deviceType: effectiveType,
      deviceNameCustomized: customized,
      libraryRootPath: (json['libraryRootPath'] as String?) ?? '',
      syncNovels: (json['syncNovels'] as bool?) ?? true,
      syncComics: (json['syncComics'] as bool?) ?? true,
      syncMusic: (json['syncMusic'] as bool?) ?? true,
      wifiOnlyLargeSync: (json['wifiOnlyLargeSync'] as bool?) ?? true,
      novelVolumeKeyTurn: (json['novelVolumeKeyTurn'] as bool?) ?? true,
      musicYieldsVolumeKeys: (json['musicYieldsVolumeKeys'] as bool?) ?? true,
      startupTab: (json['startupTab'] as String?) ?? 'last',
      lastTabIndex: ((json['lastTabIndex'] as num?)?.toInt() ?? 0).clamp(0, 2),
      keepScreenAwakeInReader:
          (json['keepScreenAwakeInReader'] as bool?) ?? true,
      novelBrightness:
          (json['novelBrightness'] as num?)?.toDouble() ?? -1.0,
      desktopDropBehavior: (json['desktopDropBehavior'] as String?) ?? 'ask',
      minimizeToTrayOnClose: (json['minimizeToTrayOnClose'] as bool?) ?? true,
      customFontFamily: (json['customFontFamily'] as String?) ?? '',
      floatingLyricsEnabled: (json['floatingLyricsEnabled'] as bool?) ?? false,
      floatingLyricsLocked: (json['floatingLyricsLocked'] as bool?) ?? false,
      floatingLyricsSize:
          ((json['floatingLyricsSize'] as num?)?.toInt() ?? 1).clamp(0, 2),
      floatingLyricsDualLine:
          (json['floatingLyricsDualLine'] as bool?) ?? true,
      musicPlayMode: (json['musicPlayMode'] as String?) ?? 'sequence',
      musicVolume: ((json['musicVolume'] as num?)?.toDouble() ?? 1.0)
          .clamp(0.0, 1.0)
          .toDouble(),
      lastPlayedTrackId: (json['lastPlayedTrackId'] as String?) ?? '',
      lastPlayedPositionMs:
          ((json['lastPlayedPositionMs'] as num?)?.toInt() ?? 0).clamp(0, 1 << 30).toInt(),
      lastPlayedQueueIds: (json['lastPlayedQueueIds'] as List<dynamic>?)
              ?.map((e) => e.toString())
              .take(200)
              .toList() ??
          const [],
      syncEnabled: (json['syncEnabled'] as bool?) ?? false,
      syncServerUrl: (json['syncServerUrl'] as String?) ??
          (json['vpsEndpoint'] as String?) ??
          '',
      syncRelayUrl: (json['syncRelayUrl'] as String?) ?? '',
      familyKey: (json['familyKey'] as String?) ?? '',
      irohSecretKeyHex: (json['irohSecretKeyHex'] as String?) ?? '',
      lastAppliedStateRevision:
          (json['lastAppliedStateRevision'] as num?)?.toInt() ?? 0,
      vaultPrivacyGuard: (json['vaultPrivacyGuard'] as bool?) ?? true,
      androidBackgroundKeepAlive:
          (json['androidBackgroundKeepAlive'] as bool?) ?? true,
      vaultBallX: ((json['vaultBallX'] as num?)?.toDouble() ?? 0.92)
          .clamp(0.0, 1.0)
          .toDouble(),
      vaultBallY: ((json['vaultBallY'] as num?)?.toDouble() ?? 0.78)
          .clamp(0.0, 1.0)
          .toDouble(),
    );
  }
}

class NovelProgress {
  final int chapterIndex;
  final double scrollRatio;
  final int charOffset;
  final int totalChapters;
  final int updatedAtMs;
  final int? mainPosition;
  final int? mainTotal;

  const NovelProgress({
    required this.chapterIndex,
    required this.scrollRatio,
    required this.charOffset,
    required this.totalChapters,
    required this.updatedAtMs,
    this.mainPosition,
    this.mainTotal,
  });

  double get overallProgress {
    final effTotal =
        (mainTotal != null && mainTotal! > 0) ? mainTotal! : totalChapters;
    final effIdx = (mainTotal != null &&
            mainTotal! > 0 &&
            mainPosition != null &&
            mainPosition! >= 0)
        ? mainPosition!
        : chapterIndex;
    if (effTotal <= 0) return 0;
    return ((effIdx + scrollRatio.clamp(0.0, 1.0)) / effTotal).clamp(0.0, 1.0);
  }

  Map<String, dynamic> toJson() => {
        'chapterIndex': chapterIndex,
        'scrollRatio': scrollRatio,
        'charOffset': charOffset,
        'totalChapters': totalChapters,
        'updatedAtMs': updatedAtMs,
        if (mainPosition != null) 'mainPosition': mainPosition,
        if (mainTotal != null) 'mainTotal': mainTotal,
      };

  factory NovelProgress.fromJson(Map<String, dynamic> j) => NovelProgress(
        chapterIndex: (j['chapterIndex'] as num?)?.toInt() ?? 0,
        scrollRatio: (j['scrollRatio'] as num?)?.toDouble() ?? 0.0,
        charOffset: (j['charOffset'] as num?)?.toInt() ?? 0,
        totalChapters: (j['totalChapters'] as num?)?.toInt() ?? 1,
        updatedAtMs: (j['updatedAtMs'] as num?)?.toInt() ?? 0,
        mainPosition: (j['mainPosition'] as num?)?.toInt(),
        mainTotal: (j['mainTotal'] as num?)?.toInt(),
      );
}

class NovelBookmark {
  final String id;
  final String name;
  final int chapterIndex;
  final String chapterTitle;
  final String snippet;
  final double scrollRatio;
  final int createdAtMs;

  const NovelBookmark({
    required this.id,
    this.name = '',
    required this.chapterIndex,
    required this.chapterTitle,
    required this.snippet,
    required this.scrollRatio,
    required this.createdAtMs,
  });

  String get displayName =>
      name.trim().isNotEmpty ? name.trim() : chapterTitle;

  NovelBookmark copyWith({String? name}) => NovelBookmark(
        id: id,
        name: name ?? this.name,
        chapterIndex: chapterIndex,
        chapterTitle: chapterTitle,
        snippet: snippet,
        scrollRatio: scrollRatio,
        createdAtMs: createdAtMs,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'chapterIndex': chapterIndex,
        'chapterTitle': chapterTitle,
        'snippet': snippet,
        'scrollRatio': scrollRatio,
        'createdAtMs': createdAtMs,
      };

  factory NovelBookmark.fromJson(Map<String, dynamic> j) => NovelBookmark(
        id: (j['id'] as String?) ?? '',
        name: (j['name'] as String?) ?? '',
        chapterIndex: (j['chapterIndex'] as num?)?.toInt() ?? 0,
        chapterTitle: (j['chapterTitle'] as String?) ?? '',
        snippet: (j['snippet'] as String?) ?? '',
        scrollRatio: (j['scrollRatio'] as num?)?.toDouble() ?? 0.0,
        createdAtMs: (j['createdAtMs'] as num?)?.toInt() ?? 0,
      );
}

class ComicProgress {
  final String volumeId;
  final int pageIndex;
  final int totalPages;
  final int updatedAtMs;

  const ComicProgress({
    required this.volumeId,
    required this.pageIndex,
    required this.totalPages,
    required this.updatedAtMs,
  });

  double get ratio =>
      totalPages <= 0 ? 0 : ((pageIndex + 1) / totalPages).clamp(0.0, 1.0);

  Map<String, dynamic> toJson() => {
        'volumeId': volumeId,
        'pageIndex': pageIndex,
        'totalPages': totalPages,
        'updatedAtMs': updatedAtMs,
      };

  factory ComicProgress.fromJson(Map<String, dynamic> j) => ComicProgress(
        volumeId: (j['volumeId'] as String?) ?? '',
        pageIndex: (j['pageIndex'] as num?)?.toInt() ?? 0,
        totalPages: (j['totalPages'] as num?)?.toInt() ?? 1,
        updatedAtMs: (j['updatedAtMs'] as num?)?.toInt() ?? 0,
      );
}

class MusicPlaylist {
  final String id;
  final String name;
  final List<String> trackIds;
  final int createdAtMs;

  const MusicPlaylist({
    required this.id,
    required this.name,
    required this.trackIds,
    required this.createdAtMs,
  });

  MusicPlaylist copyWith({String? name, List<String>? trackIds}) =>
      MusicPlaylist(
        id: id,
        name: name ?? this.name,
        trackIds: trackIds ?? this.trackIds,
        createdAtMs: createdAtMs,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'trackIds': trackIds,
        'createdAtMs': createdAtMs,
      };

  factory MusicPlaylist.fromJson(Map<String, dynamic> j) => MusicPlaylist(
        id: (j['id'] as String?) ?? '',
        name: (j['name'] as String?) ?? '未命名歌单',
        trackIds:
            (j['trackIds'] as List<dynamic>?)?.map((e) => e.toString()).toList() ??
                [],
        createdAtMs: (j['createdAtMs'] as num?)?.toInt() ?? 0,
      );
}

class NovelCollection {
  final String id;
  final String name;
  final List<String> novelIds;
  final int createdAtMs;

  const NovelCollection({
    required this.id,
    required this.name,
    required this.novelIds,
    required this.createdAtMs,
  });

  NovelCollection copyWith({String? name, List<String>? novelIds}) =>
      NovelCollection(
        id: id,
        name: name ?? this.name,
        novelIds: novelIds ?? this.novelIds,
        createdAtMs: createdAtMs,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'novelIds': novelIds,
        'createdAtMs': createdAtMs,
      };

  factory NovelCollection.fromJson(Map<String, dynamic> j) => NovelCollection(
        id: (j['id'] as String?) ?? '',
        name: (j['name'] as String?) ?? '未命名分类',
        novelIds:
            (j['novelIds'] as List<dynamic>?)?.map((e) => e.toString()).toList() ??
                [],
        createdAtMs: (j['createdAtMs'] as num?)?.toInt() ?? 0,
      );
}

class ComicCollection {
  final String id;
  final String name;
  final List<String> comicIds;
  final int createdAtMs;

  const ComicCollection({
    required this.id,
    required this.name,
    required this.comicIds,
    required this.createdAtMs,
  });

  ComicCollection copyWith({String? name, List<String>? comicIds}) =>
      ComicCollection(
        id: id,
        name: name ?? this.name,
        comicIds: comicIds ?? this.comicIds,
        createdAtMs: createdAtMs,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'comicIds': comicIds,
        'createdAtMs': createdAtMs,
      };

  factory ComicCollection.fromJson(Map<String, dynamic> j) => ComicCollection(
        id: (j['id'] as String?) ?? '',
        name: (j['name'] as String?) ?? '未命名分类',
        comicIds:
            (j['comicIds'] as List<dynamic>?)?.map((e) => e.toString()).toList() ??
                [],
        createdAtMs: (j['createdAtMs'] as num?)?.toInt() ?? 0,
      );
}

/// Exclusive 1-to-many shelf container ("合集") that collapses multiple standalone
/// short comics or novels into a single 3×3 collage card on the main shelf without
/// moving any files on disk (zero P2P file re-transfer).
class ShelfBundle {
  final String id;
  final String name;
  final String description;
  final List<String> itemIds;

  /// Optional member item ID whose cover replaces the default 3×3 randomized collage.
  final String? coverItemId;

  /// Deterministic shuffle seed for the 3×3 mini-cover collage (user can re-roll anytime).
  final int coverSeed;
  final int createdAtMs;
  final int updatedAtMs;

  const ShelfBundle({
    required this.id,
    required this.name,
    this.description = '',
    required this.itemIds,
    this.coverItemId,
    this.coverSeed = 0,
    required this.createdAtMs,
    this.updatedAtMs = 0,
  });

  ShelfBundle copyWith({
    String? name,
    String? description,
    List<String>? itemIds,
    String? coverItemId,
    bool clearCoverItemId = false,
    int? coverSeed,
    int? updatedAtMs,
  }) =>
      ShelfBundle(
        id: id,
        name: name ?? this.name,
        description: description ?? this.description,
        itemIds: itemIds ?? this.itemIds,
        coverItemId:
            clearCoverItemId ? null : (coverItemId ?? this.coverItemId),
        coverSeed: coverSeed ?? this.coverSeed,
        createdAtMs: createdAtMs,
        updatedAtMs: updatedAtMs ?? this.updatedAtMs,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        if (description.isNotEmpty) 'description': description,
        'itemIds': itemIds,
        if (coverItemId != null && coverItemId!.isNotEmpty)
          'coverItemId': coverItemId,
        if (coverSeed != 0) 'coverSeed': coverSeed,
        'createdAtMs': createdAtMs,
        'updatedAtMs': updatedAtMs,
      };

  factory ShelfBundle.fromJson(Map<String, dynamic> j) {
    final created = (j['createdAtMs'] as num?)?.toInt() ?? 0;
    final rawCover = (j['coverItemId'] as String?)?.trim();
    return ShelfBundle(
      id: (j['id'] as String?) ?? '',
      name: (j['name'] as String?) ?? '未命名合集',
      description: (j['description'] as String?) ?? '',
      itemIds: (j['itemIds'] as List<dynamic>?)
              ?.map((e) => e.toString())
              .where((e) => e.isNotEmpty)
              .toList() ??
          const [],
      coverItemId: (rawCover == null || rawCover.isEmpty) ? null : rawCover,
      coverSeed: (j['coverSeed'] as num?)?.toInt() ?? 0,
      createdAtMs: created,
      updatedAtMs: (j['updatedAtMs'] as num?)?.toInt() ?? created,
    );
  }
}

class AioAppState extends ChangeNotifier {
  GlobalSettings global = const GlobalSettings();
  DeviceSettings device = const DeviceSettings();

  LibraryScanResult? library;
  LibraryScanResult? vaultLibrary;
  bool isVaultConfigured = false;
  bool isVaultUnlocked = false;
  bool _vaultSessionRestorePending = false;
  bool get hasPendingVaultSessionRestore => _vaultSessionRestorePending;
  int lastDrainedVaultInboxCount = 0;
  bool isScanning = false;
  String? lastError;

  // Public (synced) library state
  final Map<String, NovelProgress> _pubNovelProgress = {};
  final Map<String, List<NovelBookmark>> _pubNovelBookmarks = {};
  final Map<String, int> _pubNovelBookmarksUpdatedAtMs = {};
  final List<NovelCollection> _pubNovelCollections = [];
  final List<ShelfBundle> _pubNovelBundles = [];
  final Map<String, List<NovelExtraGroup>> _pubNovelExtraGroups = {};
  final Map<String, Map<String, NovelProgress>> _pubNovelExtraProgress = {};
  final Map<String, int> _pubNovelExtrasUpdatedAtMs = {};
  final Map<String, ComicProgress> _pubComicProgress = {};
  final List<ComicCollection> _pubComicCollections = [];
  final List<ShelfBundle> _pubComicBundles = [];
  final Map<String, List<ComicExtraGroup>> _pubComicExtraGroups = {};
  final Map<String, Map<String, ComicProgress>> _pubComicExtraProgress = {};
  final Map<String, int> _pubComicExtrasUpdatedAtMs = {};
  final Map<String, String> _pubComicModeOverrides = {};
  final Map<String, bool> _pubComicRtlOverrides = {};
  final Map<String, bool> _pubComicCoverOffsetOverrides = {};
  final Set<String> _pubFavoriteTrackIds = {};
  final List<MusicPlaylist> _pubPlaylists = [];
  final Map<String, int> _pubLyricOffsetsMs = {};
  final List<String> _pubRecentTrackIds = [];

  // Vault-isolated (strictly local encrypted in state.aiov, NEVER synced) state
  final Map<String, NovelProgress> _vaultNovelProgress = {};
  final Map<String, List<NovelBookmark>> _vaultNovelBookmarks = {};
  final List<NovelCollection> _vaultNovelCollections = [];
  final List<ShelfBundle> _vaultNovelBundles = [];
  final Map<String, List<NovelExtraGroup>> _vaultNovelExtraGroups = {};
  final Map<String, Map<String, NovelProgress>> _vaultNovelExtraProgress = {};
  final Map<String, ComicProgress> _vaultComicProgress = {};
  final List<ComicCollection> _vaultComicCollections = [];
  final List<ShelfBundle> _vaultComicBundles = [];
  final Map<String, List<ComicExtraGroup>> _vaultComicExtraGroups = {};
  final Map<String, Map<String, ComicProgress>> _vaultComicExtraProgress = {};
  final Map<String, String> _vaultComicModeOverrides = {};
  final Map<String, bool> _vaultComicRtlOverrides = {};
  final Map<String, bool> _vaultComicCoverOffsetOverrides = {};
  final Set<String> _vaultFavoriteTrackIds = {};
  final List<MusicPlaylist> _vaultPlaylists = [];
  final Map<String, int> _vaultLyricOffsetsMs = {};
  final List<String> _vaultRecentTrackIds = [];

  Map<String, NovelProgress> get novelProgress =>
      isVaultUnlocked ? _vaultNovelProgress : _pubNovelProgress;
  Map<String, List<NovelBookmark>> get novelBookmarks =>
      isVaultUnlocked ? _vaultNovelBookmarks : _pubNovelBookmarks;
  List<NovelCollection> get novelCollections =>
      isVaultUnlocked ? _vaultNovelCollections : _pubNovelCollections;
  List<ShelfBundle> get novelBundles =>
      isVaultUnlocked ? _vaultNovelBundles : _pubNovelBundles;
  Map<String, List<NovelExtraGroup>> get novelExtraGroups =>
      isVaultUnlocked ? _vaultNovelExtraGroups : _pubNovelExtraGroups;
  Map<String, Map<String, NovelProgress>> get novelExtraProgress =>
      isVaultUnlocked ? _vaultNovelExtraProgress : _pubNovelExtraProgress;
  Map<String, ComicProgress> get comicProgress =>
      isVaultUnlocked ? _vaultComicProgress : _pubComicProgress;
  List<ComicCollection> get comicCollections =>
      isVaultUnlocked ? _vaultComicCollections : _pubComicCollections;
  List<ShelfBundle> get comicBundles =>
      isVaultUnlocked ? _vaultComicBundles : _pubComicBundles;
  Map<String, List<ComicExtraGroup>> get comicExtraGroups =>
      isVaultUnlocked ? _vaultComicExtraGroups : _pubComicExtraGroups;
  Map<String, Map<String, ComicProgress>> get comicExtraProgress =>
      isVaultUnlocked ? _vaultComicExtraProgress : _pubComicExtraProgress;
  Map<String, String> get comicModeOverrides =>
      isVaultUnlocked ? _vaultComicModeOverrides : _pubComicModeOverrides;
  Map<String, bool> get comicRtlOverrides =>
      isVaultUnlocked ? _vaultComicRtlOverrides : _pubComicRtlOverrides;
  Map<String, bool> get comicCoverOffsetOverrides =>
      isVaultUnlocked ? _vaultComicCoverOffsetOverrides : _pubComicCoverOffsetOverrides;
  Set<String> get favoriteTrackIds =>
      isVaultUnlocked ? _vaultFavoriteTrackIds : _pubFavoriteTrackIds;
  List<MusicPlaylist> get playlists =>
      isVaultUnlocked ? _vaultPlaylists : _pubPlaylists;
  Map<String, int> get lyricOffsetsMs =>
      isVaultUnlocked ? _vaultLyricOffsetsMs : _pubLyricOffsetsMs;
  List<String> get recentTrackIds =>
      isVaultUnlocked ? _vaultRecentTrackIds : _pubRecentTrackIds;

  // Bounded byte-budget True LRU in-memory cache + persistent disk cache for covers.
  // Keeps 100% original cover bytes (zero quality loss) while strictly capping RAM
  // (32 MB Android / 64 MB Windows) and throttling concurrent cold cover extractions.
  final LinkedHashMap<String, Uint8List?> _coverCache = LinkedHashMap();
  int _coverCacheBytes = 0;
  static const int _maxCoverCacheEntries = 220;
  int _maxCoverCacheBytes = Platform.isWindows ? (64 << 20) : (32 << 20);
  final Map<String, Future<Uint8List?>> _inflightCovers = {};
  static const int _maxConcurrentCoverLoads = 4;
  int _activeCoverLoads = 0;
  final Queue<Completer<void>> _coverLoadWaiters = Queue<Completer<void>>();

  @visibleForTesting
  int get coverCacheBytesForTest => _coverCacheBytes;

  @visibleForTesting
  int get coverCacheLengthForTest => _coverCache.length;

  @visibleForTesting
  void setCoverCacheByteBudgetForTest(int maxBytes) {
    _maxCoverCacheBytes = maxBytes;
    _evictCoverCacheToBudget();
  }

  File? _stateFile;
  File? _indexCacheFile;
  Directory? _configDir;
  Directory? _thumbsDir;
  Directory? _fontsDir;
  Directory? _portableBaseDir;
  final List<String> availableCustomFonts = [];
  final Set<String> _loadedCustomFonts = {};

  int _globalUpdatedAtMs = 0;
  int _novelCollectionsUpdatedAtMs = 0;
  int _novelBundlesUpdatedAtMs = 0;
  int _comicCollectionsUpdatedAtMs = 0;
  int _comicBundlesUpdatedAtMs = 0;
  int _comicOverridesUpdatedAtMs = 0;
  int _playlistsUpdatedAtMs = 0;
  int _favoritesUpdatedAtMs = 0;
  int _lyricOffsetsUpdatedAtMs = 0;
  int _recentTracksUpdatedAtMs = 0;

  /// Optional sync hooks wired by SyncController after startup.
  VoidCallback? onGlobalStateChanged;
  Future<void> Function(List<String> relPaths)? onItemsDeleted;
  VoidCallback? onLibraryScanned;

  String get customFontsDirPath => _fontsDir?.path ?? '';
  String get configDirPath => _configDir?.path ?? '';
  String get thumbsDirPath => _thumbsDir?.path ?? '';

  ThemeMode get themeMode {
    switch (global.themeMode) {
      case 'light':
        return ThemeMode.light;
      case 'dark':
        return ThemeMode.dark;
      default:
        return ThemeMode.system;
    }
  }

  /// Resolves portable relative paths (like `./Library`) against `aio.exe` folder at runtime,
  /// so moving the whole portable folder to another drive/PC never breaks any paths or progress.
  String get resolvedLibraryRootPath {
    final raw = device.libraryRootPath;
    if (raw.isEmpty) return '';
    if (raw.startsWith('./') || raw.startsWith('.\\')) {
      final base = _portableBaseDir;
      if (base != null) {
        final sub = raw.substring(2).replaceAll('/', Platform.pathSeparator).replaceAll('\\', Platform.pathSeparator);
        return '${base.path}${Platform.pathSeparator}$sub';
      }
    }
    return raw;
  }

  String _toStorableLibraryPath(String absPath) {
    final base = _portableBaseDir;
    if (base != null) {
      final normBase = base.path.toLowerCase().replaceAll('/', '\\').replaceAll(RegExp(r'\\+$'), '');
      final normAbs = absPath.replaceAll('/', '\\').replaceAll(RegExp(r'\\+$'), '');
      if (normAbs.toLowerCase().startsWith('$normBase\\')) {
        final rel = normAbs.substring(normBase.length + 1).replaceAll('\\', '/');
        return './$rel';
      }
    }
    return absPath;
  }

  List<MusicTrack> get publicTracks => library?.tracks ?? const [];
  List<NovelItem> get publicNovels => library?.novels ?? const [];
  List<ComicSeries> get publicComics => library?.comics ?? const [];

  List<MusicTrack> get tracks => isVaultUnlocked
      ? (vaultLibrary?.tracks ?? const [])
      : (library?.tracks ?? const []);
  List<NovelItem> get novels => isVaultUnlocked
      ? (vaultLibrary?.novels ?? const [])
      : (library?.novels ?? const []);
  List<ComicSeries> get comics => isVaultUnlocked
      ? (vaultLibrary?.comics ?? const [])
      : (library?.comics ?? const []);

  /// Returns `<exeDir>` on Windows if writable (true portable/self-contained mode).
  Directory? _tryPortableWindowsBaseDir() {
    if (!Platform.isWindows) return null;
    try {
      final exeDir = File(Platform.resolvedExecutable).parent;
      final probe = File('${exeDir.path}${Platform.pathSeparator}.aio_write_test');
      probe.writeAsStringSync('ok');
      probe.deleteSync();
      return exeDir;
    } catch (_) {
      return null;
    }
  }

  /// Computes the clean default local folder:
  /// - Windows portable: `./Library` (resolves dynamically next to `aio.exe`)
  /// - Android: app-scoped external storage `.../Library`
  Future<String> _resolveDefaultLibraryRoot(Directory? portableBase) async {
    final sep = Platform.pathSeparator;
    if (portableBase != null) {
      return './Library';
    }
    if (Platform.isWindows) {
      final support = await getApplicationSupportDirectory();
      return '${support.path}${sep}Library';
    }
    final ext = await getExternalStorageDirectory();
    final base = ext ?? await getApplicationDocumentsDirectory();
    return '${base.path}${sep}Library';
  }

  /// Ultra-fast cold startup: reads tiny JSON state + cached index snapshot only.
  /// On Windows, keeps both `config/` and default `./Library` inside the app's own folder.
  Future<void> initFast() async {
    final sep = Platform.pathSeparator;
    _portableBaseDir = _tryPortableWindowsBaseDir();
    final configDir = _portableBaseDir != null
        ? Directory('${_portableBaseDir!.path}${sep}config')
        : await getApplicationSupportDirectory();
    if (!configDir.existsSync()) {
      await configDir.create(recursive: true);
    }

    _configDir = configDir;
    _stateFile = File('${configDir.path}${sep}aio_state.json');
    _indexCacheFile = File('${configDir.path}${sep}aio_index_cache.json');
    _thumbsDir = Directory('${configDir.path}${sep}thumbs');
    if (!_thumbsDir!.existsSync()) {
      await _thumbsDir!.create(recursive: true);
    }
    _fontsDir = Directory('${configDir.path}${sep}fonts');
    if (!_fontsDir!.existsSync()) {
      await _fontsDir!.create(recursive: true);
    }

    await _loadStateFromDisk();
    await reloadCustomFonts(notify: false);
    if (device.libraryRootPath.isEmpty) {
      final defaultRoot = await _resolveDefaultLibraryRoot(_portableBaseDir);
      device = device.copyWith(libraryRootPath: defaultRoot);
      try {
        await rust.initLibraryRoot(rootPath: resolvedLibraryRootPath);
      } catch (_) {}
      await _saveToDisk();
    } else if (_portableBaseDir != null &&
        (device.libraryRootPath.startsWith('./') ||
            device.libraryRootPath.startsWith('.\\'))) {
      // Ensure portable `./Library` exists even if freshly moved/extracted
      try {
        await rust.initLibraryRoot(rootPath: resolvedLibraryRootPath);
      } catch (_) {}
    }
    await _loadCachedIndexFromDisk();
    await _initVaultStatusAndRestoreSession();
  }

  File? get _vaultSessionFile => _configDir == null
      ? null
      : File('${_configDir!.path}${Platform.pathSeparator}vault_session.bin');

  void _clearVaultMemoryState() {
    _vaultNovelProgress.clear();
    _vaultNovelBookmarks.clear();
    _vaultNovelCollections.clear();
    _vaultNovelBundles.clear();
    _vaultNovelExtraGroups.clear();
    _vaultNovelExtraProgress.clear();
    _vaultComicProgress.clear();
    _vaultComicCollections.clear();
    _vaultComicBundles.clear();
    _vaultComicExtraGroups.clear();
    _vaultComicExtraProgress.clear();
    _vaultComicModeOverrides.clear();
    _vaultComicRtlOverrides.clear();
    _vaultComicCoverOffsetOverrides.clear();
    _vaultFavoriteTrackIds.clear();
    _vaultPlaylists.clear();
    _vaultLyricOffsetsMs.clear();
    _vaultRecentTrackIds.clear();
  }

  Future<void> _loadVaultStateFromDisk() async {
    _clearVaultMemoryState();
    try {
      final raw = await rust_vault.vaultReadStateJson();
      final map = jsonDecode(raw) as Map<String, dynamic>;
      final np = map['novelProgress'] as Map<String, dynamic>?;
      if (np != null) {
        for (final entry in np.entries) {
          if (entry.value is Map<String, dynamic>) {
            _vaultNovelProgress[entry.key] =
                NovelProgress.fromJson(entry.value as Map<String, dynamic>);
          }
        }
      }
      final nb = map['novelBookmarks'] as Map<String, dynamic>?;
      if (nb != null) {
        for (final entry in nb.entries) {
          if (entry.value is List<dynamic>) {
            _vaultNovelBookmarks[entry.key] = (entry.value as List<dynamic>)
                .whereType<Map<String, dynamic>>()
                .map(NovelBookmark.fromJson)
                .toList();
          }
        }
      }
      final nc = map['novelCollections'] as List<dynamic>?;
      if (nc != null) {
        _vaultNovelCollections.addAll(
          nc.whereType<Map<String, dynamic>>().map(NovelCollection.fromJson),
        );
      }
      final nbundles = map['novelBundles'] as List<dynamic>?;
      if (nbundles != null) {
        _vaultNovelBundles.addAll(
          nbundles.whereType<Map<String, dynamic>>().map(ShelfBundle.fromJson),
        );
      }
      final neg = map['novelExtraGroups'] as Map<String, dynamic>?;
      if (neg != null) {
        for (final entry in neg.entries) {
          if (entry.value is List<dynamic>) {
            _vaultNovelExtraGroups[entry.key] = (entry.value as List<dynamic>)
                .whereType<Map<String, dynamic>>()
                .map(NovelExtraGroup.fromJson)
                .toList();
          }
        }
      }
      final nep = map['novelExtraProgress'] as Map<String, dynamic>?;
      if (nep != null) {
        for (final entry in nep.entries) {
          if (entry.value is Map<String, dynamic>) {
            final inner = <String, NovelProgress>{};
            for (final ge in (entry.value as Map<String, dynamic>).entries) {
              if (ge.value is Map<String, dynamic>) {
                inner[ge.key] =
                    NovelProgress.fromJson(ge.value as Map<String, dynamic>);
              }
            }
            if (inner.isNotEmpty) _vaultNovelExtraProgress[entry.key] = inner;
          }
        }
      }
      final cp = map['comicProgress'] as Map<String, dynamic>?;
      if (cp != null) {
        for (final entry in cp.entries) {
          if (entry.value is Map<String, dynamic>) {
            _vaultComicProgress[entry.key] =
                ComicProgress.fromJson(entry.value as Map<String, dynamic>);
          }
        }
      }
      final cc = map['comicCollections'] as List<dynamic>?;
      if (cc != null) {
        _vaultComicCollections.addAll(
          cc.whereType<Map<String, dynamic>>().map(ComicCollection.fromJson),
        );
      }
      final cbundles = map['comicBundles'] as List<dynamic>?;
      if (cbundles != null) {
        _vaultComicBundles.addAll(
          cbundles.whereType<Map<String, dynamic>>().map(ShelfBundle.fromJson),
        );
      }
      final ceg = map['comicExtraGroups'] as Map<String, dynamic>?;
      if (ceg != null) {
        for (final entry in ceg.entries) {
          if (entry.value is List<dynamic>) {
            _vaultComicExtraGroups[entry.key] = (entry.value as List<dynamic>)
                .whereType<Map<String, dynamic>>()
                .map(ComicExtraGroup.fromJson)
                .toList();
          }
        }
      }
      final cep = map['comicExtraProgress'] as Map<String, dynamic>?;
      if (cep != null) {
        for (final entry in cep.entries) {
          if (entry.value is Map<String, dynamic>) {
            final inner = <String, ComicProgress>{};
            for (final ge in (entry.value as Map<String, dynamic>).entries) {
              if (ge.value is Map<String, dynamic>) {
                inner[ge.key] =
                    ComicProgress.fromJson(ge.value as Map<String, dynamic>);
              }
            }
            if (inner.isNotEmpty) _vaultComicExtraProgress[entry.key] = inner;
          }
        }
      }
      final cm = map['comicModeOverrides'] as Map<String, dynamic>?;
      if (cm != null) {
        for (final entry in cm.entries) {
          _vaultComicModeOverrides[entry.key] = entry.value.toString();
        }
      }
      final crtl = map['comicRtlOverrides'] as Map<String, dynamic>?;
      if (crtl != null) {
        for (final entry in crtl.entries) {
          if (entry.value is bool) {
            _vaultComicRtlOverrides[entry.key] = entry.value as bool;
          }
        }
      }
      final cco = map['comicCoverOffsetOverrides'] as Map<String, dynamic>?;
      if (cco != null) {
        for (final entry in cco.entries) {
          if (entry.value is bool) {
            _vaultComicCoverOffsetOverrides[entry.key] = entry.value as bool;
          }
        }
      }
      final favs = map['favoriteTrackIds'] as List<dynamic>?;
      if (favs != null) {
        _vaultFavoriteTrackIds.addAll(favs.map((e) => e.toString()));
      }
      final pls = map['playlists'] as List<dynamic>?;
      if (pls != null) {
        _vaultPlaylists.addAll(
          pls.whereType<Map<String, dynamic>>().map(MusicPlaylist.fromJson),
        );
      }
      final lo = map['lyricOffsetsMs'] as Map<String, dynamic>?;
      if (lo != null) {
        for (final entry in lo.entries) {
          final v = (entry.value as num?)?.toInt() ?? 0;
          if (v != 0) _vaultLyricOffsetsMs[entry.key] = v;
        }
      }
      final rec = map['recentTrackIds'] as List<dynamic>?;
      if (rec != null) {
        _vaultRecentTrackIds.addAll(rec.map((e) => e.toString()));
      }
    } catch (_) {}
  }

  Future<void> _saveVaultStateToDisk() async {
    if (!isVaultUnlocked) return;
    try {
      final payload = {
        'schemaVersion': 1,
        'novelProgress':
            _vaultNovelProgress.map((k, v) => MapEntry(k, v.toJson())),
        'novelBookmarks': _vaultNovelBookmarks.map(
          (k, v) => MapEntry(k, v.map((b) => b.toJson()).toList()),
        ),
        'novelCollections':
            _vaultNovelCollections.map((c) => c.toJson()).toList(),
        'novelBundles': _vaultNovelBundles.map((b) => b.toJson()).toList(),
        'novelExtraGroups': _vaultNovelExtraGroups.map(
          (k, v) => MapEntry(k, v.map((g) => g.toJson()).toList()),
        ),
        'novelExtraProgress': _vaultNovelExtraProgress.map(
          (k, v) => MapEntry(
            k,
            v.map((gk, gp) => MapEntry(gk, gp.toJson())),
          ),
        ),
        'comicProgress':
            _vaultComicProgress.map((k, v) => MapEntry(k, v.toJson())),
        'comicCollections':
            _vaultComicCollections.map((c) => c.toJson()).toList(),
        'comicBundles': _vaultComicBundles.map((b) => b.toJson()).toList(),
        'comicExtraGroups': _vaultComicExtraGroups.map(
          (k, v) => MapEntry(k, v.map((g) => g.toJson()).toList()),
        ),
        'comicExtraProgress': _vaultComicExtraProgress.map(
          (k, v) => MapEntry(
            k,
            v.map((gk, gp) => MapEntry(gk, gp.toJson())),
          ),
        ),
        'comicModeOverrides': _vaultComicModeOverrides,
        'comicRtlOverrides': _vaultComicRtlOverrides,
        'comicCoverOffsetOverrides': _vaultComicCoverOffsetOverrides,
        'favoriteTrackIds': _vaultFavoriteTrackIds.toList(),
        'playlists': _vaultPlaylists.map((p) => p.toJson()).toList(),
        'lyricOffsetsMs': _vaultLyricOffsetsMs,
        'recentTrackIds': _vaultRecentTrackIds,
      };
      await rust_vault.vaultWriteStateJson(jsonStr: jsonEncode(payload));
    } catch (_) {}
  }

  void _zeroBytes(Uint8List bytes) {
    try {
      bytes.fillRange(0, bytes.length, 0);
    } catch (_) {
      // Unmodifiable typed-data views (e.g. from Flutter's platform channel
      // codec) throw UnsupportedError on write; ignore safely.
    }
  }

  Future<void> _sealAndPersistVaultSession(Uint8List rawKey) async {
    try {
      final file = _vaultSessionFile;
      if (file == null) return;
      final sealed = await WindowChrome.sealVaultSession(rawKey);
      if (sealed != null && sealed.isNotEmpty) {
        final tmp = File('${file.path}.tmp');
        await tmp.writeAsBytes(sealed, flush: true);
        if (await file.exists()) await file.delete();
        await tmp.rename(file.path);
        _vaultSessionRestorePending = false;
      }
    } catch (_) {
    } finally {
      _zeroBytes(rawKey);
    }
  }

  Future<void> _clearPersistedVaultSession() async {
    _vaultSessionRestorePending = false;
    try {
      final file = _vaultSessionFile;
      if (file != null && await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
    await WindowChrome.clearVaultSession();
  }

  Future<void> _completeVaultRestore({required bool notify}) async {
    _vaultSessionRestorePending = false;
    isVaultUnlocked = true;
    try {
      lastDrainedVaultInboxCount = await rust_vault.vaultDrainSealedInbox();
    } catch (_) {
      lastDrainedVaultInboxCount = 0;
    }
    await _loadVaultStateFromDisk();
    try {
      vaultLibrary = await rust_vault.vaultScanLibrary();
    } catch (_) {}
    if (notify) {
      notifyListeners();
    }
  }

  Future<void> _initVaultStatusAndRestoreSession({
    bool notifyOnRestore = false,
  }) async {
    final root = resolvedLibraryRootPath;
    if (root.isEmpty) {
      _vaultSessionRestorePending = false;
      isVaultConfigured = false;
      isVaultUnlocked = false;
      vaultLibrary = null;
      return;
    }
    try {
      isVaultConfigured = await rust_vault.vaultIsConfigured(rootPath: root);
      if (!isVaultConfigured) {
        // Only clear persisted session if the library root itself is accessible
        // and genuinely has no vault metadata (guards against temporary Android
        // storage mount delays).
        if (Directory(root).existsSync()) {
          await _clearPersistedVaultSession();
        }
        isVaultUnlocked = false;
        vaultLibrary = null;
        return;
      }
      // If Rust already holds an unlocked session (e.g. engine reattach), sync
      // Dart state directly without touching the sealed session blob.
      if (await rust_vault.vaultIsUnlocked()) {
        await _completeVaultRestore(notify: notifyOnRestore);
        return;
      }
      final sessFile = _vaultSessionFile;
      if (sessFile != null && await sessFile.exists()) {
        final sealed = await sessFile.readAsBytes();
        if (sealed.isEmpty) {
          await _clearPersistedVaultSession();
          return;
        }
        final unsealRes = await WindowChrome.unsealVaultSessionDetailed(sealed);
        if (unsealRes.status == VaultSessionUnsealStatus.channelUnavailable) {
          // Native channel not yet attached (e.g. Android AudioService headless
          // boot). Preserve vault_session.bin and retry after first frame/resume.
          _vaultSessionRestorePending = true;
          return;
        }
        final unsealed = unsealRes.bytes;
        if (unsealRes.status == VaultSessionUnsealStatus.ok &&
            unsealed != null &&
            unsealed.length == 32) {
          bool ok = false;
          try {
            ok = await rust_vault.vaultUnlockWithRawKey(
              rootPath: root,
              rawKey: unsealed,
            );
          } finally {
            _zeroBytes(unsealed);
          }
          if (ok) {
            await _completeVaultRestore(notify: notifyOnRestore);
            return;
          }
        }
        // Genuine cryptographic mismatch / corrupt session blob -> clear stale file.
        await _clearPersistedVaultSession();
      } else {
        _vaultSessionRestorePending = false;
      }
    } catch (_) {
      final sessFile = _vaultSessionFile;
      if (sessFile != null && sessFile.existsSync() && !isVaultUnlocked) {
        _vaultSessionRestorePending = true;
      }
    }
  }

  /// Retries restoring a persisted unlocked Vault session if startup encountered
  /// a transient native-channel delay. Safe no-op once unlocked or when locked.
  Future<void> retryPendingVaultSessionRestore() async {
    if (!_vaultSessionRestorePending || isVaultUnlocked) return;
    await _initVaultStatusAndRestoreSession(notifyOnRestore: true);
  }

  @visibleForTesting
  Future<void> configurePathsAndRestoreVaultForTest({
    required Directory configDir,
    required String libraryRoot,
  }) async {
    _configDir = configDir;
    device = device.copyWith(libraryRootPath: libraryRoot);
    await _initVaultStatusAndRestoreSession();
  }

  Future<void> setupVault(String passphrase) async {
    final root = resolvedLibraryRootPath;
    if (root.isEmpty) {
      throw Exception('请先设置本地媒体库目录');
    }
    final rawKey = await rust_vault.vaultSetup(
      rootPath: root,
      passphrase: passphrase,
    );
    await _sealAndPersistVaultSession(rawKey);
    isVaultConfigured = true;
    isVaultUnlocked = true;
    _clearVaultMemoryState();
    vaultLibrary = await rust_vault.vaultScanLibrary();
    notifyListeners();
  }

  Future<bool> unlockVaultWithPassphrase(String passphrase) async {
    final root = resolvedLibraryRootPath;
    if (root.isEmpty || !isVaultConfigured) return false;
    final rawKey = await rust_vault.vaultUnlockWithPassphrase(
      rootPath: root,
      passphrase: passphrase,
    );
    if (rawKey == null) return false;
    await _sealAndPersistVaultSession(rawKey);
    isVaultConfigured = true;
    isVaultUnlocked = true;
    try {
      lastDrainedVaultInboxCount = await rust_vault.vaultDrainSealedInbox();
    } catch (_) {
      lastDrainedVaultInboxCount = 0;
    }
    await _loadVaultStateFromDisk();
    vaultLibrary = await rust_vault.vaultScanLibrary();
    notifyListeners();
    return true;
  }

  Future<void> changeVaultPassphrase(
    String oldPassphrase,
    String newPassphrase,
  ) async {
    final root = resolvedLibraryRootPath;
    if (root.isEmpty) throw Exception('媒体库目录未设置');
    await rust_vault.vaultChangePassphrase(
      rootPath: root,
      oldPassphrase: oldPassphrase,
      newPassphrase: newPassphrase,
    );
  }

  Future<void> lockVault({MusicController? music}) async {
    if (music != null) {
      await music.stopIfVaultTrack();
    }
    try {
      await rust_vault.vaultLock();
    } catch (_) {}
    await _clearPersistedVaultSession();
    isVaultUnlocked = false;
    lastDrainedVaultInboxCount = 0;
    vaultLibrary = null;
    _clearVaultMemoryState();
    _removeCoversWhere(
      (k) => k.contains('vnvl_') || k.contains('vcms_') || k.contains('vtrk_'),
    );
    NovelSessionCache.instance.clearVaultEntries();
    NativePdfService.instance.clearVaultCaches();
    PaintingBinding.instance.imageCache.clear();
    notifyListeners();
  }

  Future<void> destroyVault(String passphrase, {MusicController? music}) async {
    final root = resolvedLibraryRootPath;
    if (root.isEmpty) throw Exception('媒体库目录未设置');
    if (music != null) {
      await music.stopIfVaultTrack();
    }
    await rust_vault.vaultDestroy(rootPath: root, passphrase: passphrase);
    await _clearPersistedVaultSession();
    isVaultConfigured = false;
    isVaultUnlocked = false;
    vaultLibrary = null;
    _clearVaultMemoryState();
    _removeCoversWhere(
      (k) => k.contains('vnvl_') || k.contains('vcms_') || k.contains('vtrk_'),
    );
    NovelSessionCache.instance.clearVaultEntries();
    NativePdfService.instance.clearVaultCaches();
    PaintingBinding.instance.imageCache.clear();
    notifyListeners();
  }

  Future<void> refreshVaultLibrary() async {
    if (!isVaultUnlocked) return;
    vaultLibrary = await rust_vault.vaultScanLibrary();
    notifyListeners();
  }

  Future<DropImportSummary> importPathsToVault(
    List<String> paths, {
    bool moveFiles = false,
  }) async {
    final root = resolvedLibraryRootPath;
    final deletedRels = <String>[];
    if (moveFiles && root.isNotEmpty) {
      for (final p in paths) {
        final rel = _computeRelPath(root, p);
        if (rel != null) deletedRels.add(rel);
      }
    }
    final summary = await rust_vault.vaultImportPaths(
      paths: paths,
      moveFiles: moveFiles,
    );
    await refreshVaultLibrary();
    if (moveFiles && deletedRels.isNotEmpty) {
      if (global.syncDeleteEnabled) {
        await onItemsDeleted?.call(deletedRels);
      }
      await scanLibrary(silent: true);
    }
    return summary;
  }

  Future<bool> deleteVaultItem(
    String category,
    String itemId, {
    MusicController? music,
  }) async {
    if (category == 'music' && music?.currentTrack?.id == itemId) {
      await music?.stopAndClear();
    }
    final ok = await rust_vault.vaultDeleteItem(
      category: category,
      itemId: itemId,
    );
    if (ok) {
      _removeCoversWhere((k) => k.contains(itemId));
      if (category == 'novel') {
        _vaultNovelExtraGroups.remove(itemId);
        _vaultNovelExtraProgress.remove(itemId);
        for (var i = 0; i < _vaultNovelBundles.length; i++) {
          if (_vaultNovelBundles[i].itemIds.contains(itemId)) {
            final nextIds =
                _vaultNovelBundles[i].itemIds.where((e) => e != itemId).toList();
            _vaultNovelBundles[i] = _vaultNovelBundles[i].copyWith(
              itemIds: nextIds,
              clearCoverItemId: _vaultNovelBundles[i].coverItemId == itemId,
            );
          }
        }
        await _saveVaultStateToDisk();
      } else if (category == 'comic') {
        _vaultComicExtraGroups.remove(itemId);
        _vaultComicExtraProgress.remove(itemId);
        for (var i = 0; i < _vaultComicBundles.length; i++) {
          if (_vaultComicBundles[i].itemIds.contains(itemId)) {
            final nextIds =
                _vaultComicBundles[i].itemIds.where((e) => e != itemId).toList();
            _vaultComicBundles[i] = _vaultComicBundles[i].copyWith(
              itemIds: nextIds,
              clearCoverItemId: _vaultComicBundles[i].coverItemId == itemId,
            );
          }
        }
        await _saveVaultStateToDisk();
      }
      await refreshVaultLibrary();
    }
    return ok;
  }

  Future<String> exportVaultItemToPublic(
    String category,
    String itemId, {
    bool removeFromVault = true,
    MusicController? music,
  }) async {
    if (removeFromVault &&
        category == 'music' &&
        music?.currentTrack?.id == itemId) {
      await music?.stopAndClear();
    }
    final outPath = await rust_vault.vaultExportItemToPublic(
      category: category,
      itemId: itemId,
      removeFromVault: removeFromVault,
    );
    if (removeFromVault) {
      _removeCoversWhere((k) => k.contains(itemId));
    }
    await refreshVaultLibrary();
    await scanLibrary(silent: true);
    return outPath;
  }

  Future<void> _persistActiveState({bool syncGlobal = true}) async {
    if (isVaultUnlocked) {
      await _saveVaultStateToDisk();
    } else {
      await _saveToDisk();
      if (syncGlobal) _emitGlobalChanged();
    }
  }

  /// Dynamically loads any `.ttf` / `.otf` placed in `config/fonts/` (zero installer bloat).
  Future<void> reloadCustomFonts({bool notify = true}) async {
    final dir = _fontsDir;
    if (dir == null || !dir.existsSync()) return;
    final found = <String>[];
    for (final entity in dir.listSync()) {
      if (entity is! File) continue;
      final lower = entity.path.toLowerCase();
      if (!lower.endsWith('.ttf') && !lower.endsWith('.otf')) continue;
      final baseName = entity.uri.pathSegments.last;
      final family = baseName.replaceAll(RegExp(r'\.(ttf|otf)$', caseSensitive: false), '');
      if (family.isEmpty) continue;
      found.add(family);
      if (!_loadedCustomFonts.contains(family)) {
        try {
          final bytes = await entity.readAsBytes();
          final loader = FontLoader(family);
          loader.addFont(Future.value(ByteData.sublistView(bytes)));
          await loader.load();
          _loadedCustomFonts.add(family);
        } catch (_) {}
      }
    }
    found.sort();
    availableCustomFonts
      ..clear()
      ..addAll(found);
    if (device.customFontFamily.isNotEmpty &&
        !availableCustomFonts.contains(device.customFontFamily)) {
      device = device.copyWith(customFontFamily: '');
    }
    if (notify) notifyListeners();
  }

  /// Called right after frame #1 paints to silently refresh library metadata
  /// and retry any pending Vault session restore if native channels were not yet ready.
  Future<void> refreshInBackground({Duration scanDelay = Duration.zero}) async {
    await retryPendingVaultSessionRestore();
    if (scanDelay > Duration.zero && library != null) {
      await Future<void>.delayed(scanDelay);
    }
    final root = resolvedLibraryRootPath;
    if (root.isNotEmpty && Directory(root).existsSync()) {
      await scanLibrary();
    }
  }

  Future<void> _loadStateFromDisk() async {
    final file = _stateFile;
    if (file == null || !await file.exists()) {
      device = DeviceSettings.fromJson(null);
      return;
    }
    try {
      final raw = await file.readAsString();
      final map = jsonDecode(raw) as Map<String, dynamic>;
      global = GlobalSettings.fromJson(map['global'] as Map<String, dynamic>?);
      device = DeviceSettings.fromJson(map['device'] as Map<String, dynamic>?);
      _globalUpdatedAtMs = (map['globalUpdatedAtMs'] as num?)?.toInt() ?? 0;
      _novelCollectionsUpdatedAtMs =
          (map['novelCollectionsUpdatedAtMs'] as num?)?.toInt() ?? 0;
      _novelBundlesUpdatedAtMs =
          (map['novelBundlesUpdatedAtMs'] as num?)?.toInt() ?? 0;
      _comicCollectionsUpdatedAtMs =
          (map['comicCollectionsUpdatedAtMs'] as num?)?.toInt() ?? 0;
      _comicBundlesUpdatedAtMs =
          (map['comicBundlesUpdatedAtMs'] as num?)?.toInt() ?? 0;
      _comicOverridesUpdatedAtMs =
          (map['comicOverridesUpdatedAtMs'] as num?)?.toInt() ?? 0;
      _playlistsUpdatedAtMs = (map['playlistsUpdatedAtMs'] as num?)?.toInt() ?? 0;
      _favoritesUpdatedAtMs = (map['favoritesUpdatedAtMs'] as num?)?.toInt() ?? 0;
      _lyricOffsetsUpdatedAtMs =
          (map['lyricOffsetsUpdatedAtMs'] as num?)?.toInt() ?? 0;
      _recentTracksUpdatedAtMs =
          (map['recentTracksUpdatedAtMs'] as num?)?.toInt() ?? 0;

      final np = map['novelProgress'] as Map<String, dynamic>?;
      if (np != null) {
        for (final entry in np.entries) {
          _pubNovelProgress[entry.key] =
              NovelProgress.fromJson(entry.value as Map<String, dynamic>);
        }
      }
      final nb = map['novelBookmarks'] as Map<String, dynamic>?;
      if (nb != null) {
        for (final entry in nb.entries) {
          _pubNovelBookmarks[entry.key] = (entry.value as List<dynamic>)
              .map((e) => NovelBookmark.fromJson(e as Map<String, dynamic>))
              .toList();
        }
      }
      final nbTs = map['novelBookmarksUpdatedAtMs'] as Map<String, dynamic>?;
      if (nbTs != null) {
        for (final entry in nbTs.entries) {
          _pubNovelBookmarksUpdatedAtMs[entry.key] =
              (entry.value as num?)?.toInt() ?? 0;
        }
      }
      final nc = map['novelCollections'] as List<dynamic>?;
      if (nc != null) {
        _pubNovelCollections.addAll(
          nc
              .whereType<Map<String, dynamic>>()
              .map(NovelCollection.fromJson),
        );
      }
      final nBundles = map['novelBundles'] as List<dynamic>?;
      if (nBundles != null) {
        _pubNovelBundles.addAll(
          nBundles.whereType<Map<String, dynamic>>().map(ShelfBundle.fromJson),
        );
      }
      final neg = map['novelExtraGroups'] as Map<String, dynamic>?;
      if (neg != null) {
        for (final entry in neg.entries) {
          if (entry.value is List<dynamic>) {
            _pubNovelExtraGroups[entry.key] = (entry.value as List<dynamic>)
                .whereType<Map<String, dynamic>>()
                .map(NovelExtraGroup.fromJson)
                .toList();
          }
        }
      }
      final negTs = map['novelExtrasUpdatedAtMs'] as Map<String, dynamic>?;
      if (negTs != null) {
        for (final entry in negTs.entries) {
          _pubNovelExtrasUpdatedAtMs[entry.key] =
              (entry.value as num?)?.toInt() ?? 0;
        }
      }
      final nep = map['novelExtraProgress'] as Map<String, dynamic>?;
      if (nep != null) {
        for (final entry in nep.entries) {
          if (entry.value is Map<String, dynamic>) {
            final inner = <String, NovelProgress>{};
            for (final ge in (entry.value as Map<String, dynamic>).entries) {
              if (ge.value is Map<String, dynamic>) {
                inner[ge.key] =
                    NovelProgress.fromJson(ge.value as Map<String, dynamic>);
              }
            }
            if (inner.isNotEmpty) _pubNovelExtraProgress[entry.key] = inner;
          }
        }
      }

      final cp = map['comicProgress'] as Map<String, dynamic>?;
      if (cp != null) {
        for (final entry in cp.entries) {
          _pubComicProgress[entry.key] =
              ComicProgress.fromJson(entry.value as Map<String, dynamic>);
        }
      }
      final cc = map['comicCollections'] as List<dynamic>?;
      if (cc != null) {
        _pubComicCollections.addAll(
          cc
              .whereType<Map<String, dynamic>>()
              .map(ComicCollection.fromJson),
        );
      }
      final cBundles = map['comicBundles'] as List<dynamic>?;
      if (cBundles != null) {
        _pubComicBundles.addAll(
          cBundles.whereType<Map<String, dynamic>>().map(ShelfBundle.fromJson),
        );
      }
      final ceg = map['comicExtraGroups'] as Map<String, dynamic>?;
      if (ceg != null) {
        for (final entry in ceg.entries) {
          if (entry.value is List<dynamic>) {
            _pubComicExtraGroups[entry.key] = (entry.value as List<dynamic>)
                .whereType<Map<String, dynamic>>()
                .map(ComicExtraGroup.fromJson)
                .toList();
          }
        }
      }
      final cegTs = map['comicExtrasUpdatedAtMs'] as Map<String, dynamic>?;
      if (cegTs != null) {
        for (final entry in cegTs.entries) {
          _pubComicExtrasUpdatedAtMs[entry.key] =
              (entry.value as num?)?.toInt() ?? 0;
        }
      }
      final cep = map['comicExtraProgress'] as Map<String, dynamic>?;
      if (cep != null) {
        for (final entry in cep.entries) {
          if (entry.value is Map<String, dynamic>) {
            final inner = <String, ComicProgress>{};
            for (final ge in (entry.value as Map<String, dynamic>).entries) {
              if (ge.value is Map<String, dynamic>) {
                inner[ge.key] =
                    ComicProgress.fromJson(ge.value as Map<String, dynamic>);
              }
            }
            if (inner.isNotEmpty) _pubComicExtraProgress[entry.key] = inner;
          }
        }
      }
      final cm = map['comicModeOverrides'] as Map<String, dynamic>?;
      if (cm != null) {
        for (final entry in cm.entries) {
          _pubComicModeOverrides[entry.key] = entry.value.toString();
        }
      }
      final crtl = map['comicRtlOverrides'] as Map<String, dynamic>?;
      if (crtl != null) {
        for (final entry in crtl.entries) {
          if (entry.value is bool) {
            _pubComicRtlOverrides[entry.key] = entry.value as bool;
          }
        }
      }
      final cco = map['comicCoverOffsetOverrides'] as Map<String, dynamic>?;
      if (cco != null) {
        for (final entry in cco.entries) {
          if (entry.value is bool) {
            _pubComicCoverOffsetOverrides[entry.key] = entry.value as bool;
          }
        }
      }
      final favs = map['favoriteTrackIds'] as List<dynamic>?;
      if (favs != null) {
        _pubFavoriteTrackIds.addAll(favs.map((e) => e.toString()));
      }
      final pls = map['playlists'] as List<dynamic>?;
      if (pls != null) {
        _pubPlaylists.addAll(
          pls.map((e) => MusicPlaylist.fromJson(e as Map<String, dynamic>)),
        );
      }
      final lo = map['lyricOffsetsMs'] as Map<String, dynamic>?;
      if (lo != null) {
        for (final entry in lo.entries) {
          final v = (entry.value as num?)?.toInt() ?? 0;
          if (v != 0) _pubLyricOffsetsMs[entry.key] = v;
        }
      }
      final rec = map['recentTrackIds'] as List<dynamic>?;
      if (rec != null) {
        _pubRecentTrackIds.addAll(rec.map((e) => e.toString()));
      }
    } catch (_) {
      device = DeviceSettings.fromJson(null);
    }
  }

  Future<void> _loadCachedIndexFromDisk() async {
    final file = _indexCacheFile;
    if (file == null || !await file.exists()) return;
    try {
      final raw = await file.readAsString();
      final map = jsonDecode(raw) as Map<String, dynamic>;
      // Only reuse cached index if exact resolved root matches (if portable folder moved, background scan rebuilds cleanly)
      if (map['rootPath'] != resolvedLibraryRootPath) return;
      library = _decodeLibraryResult(map);
    } catch (_) {
      // Ignore corrupt cache; background scan will rebuild cleanly.
    }
  }

  Future<void> _saveIndexCacheToDisk(LibraryScanResult res) async {
    final file = _indexCacheFile;
    if (file == null) return;
    try {
      final tmp = File('${file.path}.tmp');
      await tmp.writeAsString(jsonEncode(_encodeLibraryResult(res)));
      if (await file.exists()) await file.delete();
      await tmp.rename(file.path);
    } catch (_) {}
  }

  Map<String, dynamic> _encodeLibraryResult(LibraryScanResult r) => {
        'rootPath': r.rootPath,
        'hasSentinel': r.hasSentinel,
        'scannedAtMs': r.scannedAtMs,
        'tracks': r.tracks
            .map((t) => {
                  'id': t.id,
                  'relPath': t.relPath,
                  'absPath': t.absPath,
                  'folder': t.folder,
                  'title': t.title,
                  'artist': t.artist,
                  'album': t.album,
                  'trackNumber': t.trackNumber,
                  'durationMs': t.durationMs.toString(),
                  'sizeBytes': t.sizeBytes.toString(),
                  'modifiedMs': t.modifiedMs,
                  'hasEmbeddedCover': t.hasEmbeddedCover,
                  'folderCoverPath': t.folderCoverPath,
                  'lrcPath': t.lrcPath,
                  'format': t.format,
                  'sampleRate': t.sampleRate,
                  'bitDepth': t.bitDepth,
                  'bitrateKbps': t.bitrateKbps,
                  'channels': t.channels,
                })
            .toList(),
        'novels': r.novels
            .map((n) => {
                  'id': n.id,
                  'relPath': n.relPath,
                  'absPath': n.absPath,
                  'folder': n.folder,
                  'title': n.title,
                  'author': n.author,
                  'format': n.format,
                  'coverPath': n.coverPath,
                  'hasEmbeddedCover': n.hasEmbeddedCover,
                  'sizeBytes': n.sizeBytes.toString(),
                  'modifiedMs': n.modifiedMs,
                })
            .toList(),
        'comics': r.comics
            .map((c) => {
                  'id': c.id,
                  'title': c.title,
                  'author': c.author,
                  'description': c.description,
                  'tags': c.tags,
                  'mangaRtlHint': c.mangaRtlHint,
                  'webtoonHint': c.webtoonHint,
                  'folder': c.folder,
                  'relPath': c.relPath,
                  'coverVolumePath': c.coverVolumePath,
                  'coverVolumeKind': c.coverVolumeKind,
                  'totalPagesHint': c.totalPagesHint,
                  'modifiedMs': c.modifiedMs,
                  'volumes': c.volumes
                      .map((v) => {
                            'id': v.id,
                            'title': v.title,
                            'relPath': v.relPath,
                            'absPath': v.absPath,
                            'kind': v.kind,
                            'pageCount': v.pageCount,
                            'sizeBytes': v.sizeBytes.toString(),
                            'modifiedMs': v.modifiedMs,
                            'numberSort': v.numberSort,
                          })
                      .toList(),
                })
            .toList(),
      };

  LibraryScanResult _decodeLibraryResult(Map<String, dynamic> m) {
    return LibraryScanResult(
      rootPath: m['rootPath'] as String,
      hasSentinel: m['hasSentinel'] as bool? ?? false,
      scannedAtMs: (m['scannedAtMs'] as num?)?.toInt() ?? 0,
      tracks: (m['tracks'] as List<dynamic>? ?? const [])
          .map((e) => e as Map<String, dynamic>)
          .map((t) => MusicTrack(
                id: t['id'] as String,
                relPath: t['relPath'] as String,
                absPath: t['absPath'] as String,
                folder: t['folder'] as String? ?? '',
                title: t['title'] as String,
                artist: t['artist'] as String? ?? '',
                album: t['album'] as String? ?? '',
                trackNumber: (t['trackNumber'] as num?)?.toInt(),
                durationMs: BigInt.tryParse('${t['durationMs']}') ?? BigInt.zero,
                sizeBytes: BigInt.tryParse('${t['sizeBytes']}') ?? BigInt.zero,
                modifiedMs: (t['modifiedMs'] as num?)?.toInt() ?? 0,
                hasEmbeddedCover: t['hasEmbeddedCover'] as bool? ?? false,
                folderCoverPath: t['folderCoverPath'] as String?,
                lrcPath: t['lrcPath'] as String?,
                format: (t['format'] as String?) ??
                    (() {
                      final rel = (t['relPath'] as String?) ?? '';
                      final dot = rel.lastIndexOf('.');
                      return dot >= 0 ? rel.substring(dot + 1).toLowerCase() : '';
                    })(),
                sampleRate: (t['sampleRate'] as num?)?.toInt(),
                bitDepth: (t['bitDepth'] as num?)?.toInt(),
                bitrateKbps: (t['bitrateKbps'] as num?)?.toInt(),
                channels: (t['channels'] as num?)?.toInt(),
              ))
          .toList(),
      novels: (m['novels'] as List<dynamic>? ?? const [])
          .map((e) => e as Map<String, dynamic>)
          .map((n) => NovelItem(
                id: n['id'] as String,
                relPath: n['relPath'] as String,
                absPath: n['absPath'] as String,
                folder: n['folder'] as String? ?? '',
                title: n['title'] as String,
                author: n['author'] as String? ?? '',
                format: n['format'] as String? ?? 'txt',
                coverPath: n['coverPath'] as String?,
                hasEmbeddedCover: n['hasEmbeddedCover'] as bool? ?? false,
                sizeBytes: BigInt.tryParse('${n['sizeBytes']}') ?? BigInt.zero,
                modifiedMs: (n['modifiedMs'] as num?)?.toInt() ?? 0,
              ))
          .toList(),
      comics: (m['comics'] as List<dynamic>? ?? const [])
          .map((e) => e as Map<String, dynamic>)
          .map((c) {
            final vols = (c['volumes'] as List<dynamic>? ?? const [])
                .map((v) => v as Map<String, dynamic>)
                .map((v) => ComicVolume(
                      id: v['id'] as String,
                      title: v['title'] as String,
                      relPath: v['relPath'] as String,
                      absPath: v['absPath'] as String,
                      kind: v['kind'] as String? ?? 'cbz',
                      pageCount: (v['pageCount'] as num?)?.toInt() ?? 0,
                      sizeBytes:
                          BigInt.tryParse('${v['sizeBytes']}') ?? BigInt.zero,
                      modifiedMs: (v['modifiedMs'] as num?)?.toInt() ?? 0,
                      numberSort: (v['numberSort'] as num?)?.toDouble(),
                    ))
                .toList();
            final fallbackMod = vols.fold<int>(
              0,
              (prev, v) => v.modifiedMs > prev ? v.modifiedMs : prev,
            );
            return ComicSeries(
              id: c['id'] as String,
              title: c['title'] as String,
              author: c['author'] as String? ?? '',
              description: c['description'] as String? ?? '',
              tags: (c['tags'] as List<dynamic>? ?? const [])
                  .map((e) => e.toString())
                  .toList(),
              mangaRtlHint: c['mangaRtlHint'] as bool? ?? false,
              webtoonHint: c['webtoonHint'] as bool? ?? false,
              folder: c['folder'] as String? ?? '',
              relPath: c['relPath'] as String,
              coverVolumePath: c['coverVolumePath'] as String,
              coverVolumeKind: c['coverVolumeKind'] as String? ?? 'cbz',
              totalPagesHint: (c['totalPagesHint'] as num?)?.toInt() ?? 0,
              modifiedMs: (c['modifiedMs'] as num?)?.toInt() ?? fallbackMod,
              volumes: vols,
            );
          })
          .toList(),
    );
  }

  Future<void> _saveToDisk() async {
    final file = _stateFile;
    if (file == null) return;
    final payload = {
      'schemaVersion': 2,
      'global': global.toJson(),
      'globalUpdatedAtMs': _globalUpdatedAtMs,
      'novelCollectionsUpdatedAtMs': _novelCollectionsUpdatedAtMs,
      'novelBundlesUpdatedAtMs': _novelBundlesUpdatedAtMs,
      'comicCollectionsUpdatedAtMs': _comicCollectionsUpdatedAtMs,
      'comicBundlesUpdatedAtMs': _comicBundlesUpdatedAtMs,
      'comicOverridesUpdatedAtMs': _comicOverridesUpdatedAtMs,
      'playlistsUpdatedAtMs': _playlistsUpdatedAtMs,
      'favoritesUpdatedAtMs': _favoritesUpdatedAtMs,
      'lyricOffsetsUpdatedAtMs': _lyricOffsetsUpdatedAtMs,
      'recentTracksUpdatedAtMs': _recentTracksUpdatedAtMs,
      'device': device.toJson(),
      'novelProgress': _pubNovelProgress.map((k, v) => MapEntry(k, v.toJson())),
      'novelBookmarks': _pubNovelBookmarks.map(
        (k, v) => MapEntry(k, v.map((b) => b.toJson()).toList()),
      ),
      'novelBookmarksUpdatedAtMs': _pubNovelBookmarksUpdatedAtMs,
      'novelCollections': _pubNovelCollections.map((c) => c.toJson()).toList(),
      'novelBundles': _pubNovelBundles.map((b) => b.toJson()).toList(),
      'novelExtraGroups': _pubNovelExtraGroups.map(
        (k, v) => MapEntry(k, v.map((g) => g.toJson()).toList()),
      ),
      'novelExtrasUpdatedAtMs': _pubNovelExtrasUpdatedAtMs,
      'novelExtraProgress': _pubNovelExtraProgress.map(
        (k, v) => MapEntry(
          k,
          v.map((gk, gp) => MapEntry(gk, gp.toJson())),
        ),
      ),
      'comicProgress': _pubComicProgress.map((k, v) => MapEntry(k, v.toJson())),
      'comicCollections': _pubComicCollections.map((c) => c.toJson()).toList(),
      'comicBundles': _pubComicBundles.map((b) => b.toJson()).toList(),
      'comicExtraGroups': _pubComicExtraGroups.map(
        (k, v) => MapEntry(k, v.map((g) => g.toJson()).toList()),
      ),
      'comicExtrasUpdatedAtMs': _pubComicExtrasUpdatedAtMs,
      'comicExtraProgress': _pubComicExtraProgress.map(
        (k, v) => MapEntry(
          k,
          v.map((gk, gp) => MapEntry(gk, gp.toJson())),
        ),
      ),
      'comicModeOverrides': _pubComicModeOverrides,
      'comicRtlOverrides': _pubComicRtlOverrides,
      'comicCoverOffsetOverrides': _pubComicCoverOffsetOverrides,
      'favoriteTrackIds': _pubFavoriteTrackIds.toList(),
      'playlists': _pubPlaylists.map((p) => p.toJson()).toList(),
      'lyricOffsetsMs': _pubLyricOffsetsMs,
      'recentTrackIds': _pubRecentTrackIds,
    };
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(const JsonEncoder.withIndent('  ').convert(payload));
    if (await file.exists()) {
      await file.delete();
    }
    await tmp.rename(file.path);
  }

  void _emitGlobalChanged() {
    onGlobalStateChanged?.call();
  }

  /// Exports ONLY synced cross-device state (never includes DeviceSettings).
  String exportGlobalSyncBundleJson() {
    return jsonEncode({
      'schemaVersion': 1,
      'global': global.toJson(),
      'globalUpdatedAtMs': _globalUpdatedAtMs,
      'novelCollectionsUpdatedAtMs': _novelCollectionsUpdatedAtMs,
      'novelBundlesUpdatedAtMs': _novelBundlesUpdatedAtMs,
      'comicCollectionsUpdatedAtMs': _comicCollectionsUpdatedAtMs,
      'comicBundlesUpdatedAtMs': _comicBundlesUpdatedAtMs,
      'comicOverridesUpdatedAtMs': _comicOverridesUpdatedAtMs,
      'playlistsUpdatedAtMs': _playlistsUpdatedAtMs,
      'favoritesUpdatedAtMs': _favoritesUpdatedAtMs,
      'lyricOffsetsUpdatedAtMs': _lyricOffsetsUpdatedAtMs,
      'recentTracksUpdatedAtMs': _recentTracksUpdatedAtMs,
      'novelProgress': _pubNovelProgress.map((k, v) => MapEntry(k, v.toJson())),
      'novelBookmarks': _pubNovelBookmarks.map(
        (k, v) => MapEntry(k, v.map((b) => b.toJson()).toList()),
      ),
      'novelBookmarksUpdatedAtMs': _pubNovelBookmarksUpdatedAtMs,
      'novelCollections': _pubNovelCollections.map((c) => c.toJson()).toList(),
      'novelBundles': _pubNovelBundles.map((b) => b.toJson()).toList(),
      'novelExtraGroups': _pubNovelExtraGroups.map(
        (k, v) => MapEntry(k, v.map((g) => g.toJson()).toList()),
      ),
      'novelExtrasUpdatedAtMs': _pubNovelExtrasUpdatedAtMs,
      'novelExtraProgress': _pubNovelExtraProgress.map(
        (k, v) => MapEntry(
          k,
          v.map((gk, gp) => MapEntry(gk, gp.toJson())),
        ),
      ),
      'comicProgress': _pubComicProgress.map((k, v) => MapEntry(k, v.toJson())),
      'comicCollections': _pubComicCollections.map((c) => c.toJson()).toList(),
      'comicBundles': _pubComicBundles.map((b) => b.toJson()).toList(),
      'comicExtraGroups': _pubComicExtraGroups.map(
        (k, v) => MapEntry(k, v.map((g) => g.toJson()).toList()),
      ),
      'comicExtrasUpdatedAtMs': _pubComicExtrasUpdatedAtMs,
      'comicExtraProgress': _pubComicExtraProgress.map(
        (k, v) => MapEntry(
          k,
          v.map((gk, gp) => MapEntry(gk, gp.toJson())),
        ),
      ),
      'comicModeOverrides': _pubComicModeOverrides,
      'comicRtlOverrides': _pubComicRtlOverrides,
      'comicCoverOffsetOverrides': _pubComicCoverOffsetOverrides,
      'favoriteTrackIds': _pubFavoriteTrackIds.toList(),
      'playlists': _pubPlaylists.map((p) => p.toJson()).toList(),
      'lyricOffsetsMs': _pubLyricOffsetsMs,
      'recentTrackIds': _pubRecentTrackIds,
    });
  }

  /// Merges a decrypted remote GlobalState bundle cleanly without touching DeviceSettings.
  Future<void> mergeRemoteGlobalSyncBundleJson(
    String rawJson,
    int remoteRevision,
  ) async {
    try {
      final map = jsonDecode(rawJson) as Map<String, dynamic>;

      final rGlobalTs = (map['globalUpdatedAtMs'] as num?)?.toInt() ?? 0;
      if (rGlobalTs >= _globalUpdatedAtMs && map['global'] is Map<String, dynamic>) {
        global = GlobalSettings.fromJson(map['global'] as Map<String, dynamic>);
        _globalUpdatedAtMs = rGlobalTs;
      }

      final np = map['novelProgress'] as Map<String, dynamic>?;
      if (np != null) {
        for (final entry in np.entries) {
          if (entry.value is! Map<String, dynamic>) continue;
          final incoming =
              NovelProgress.fromJson(entry.value as Map<String, dynamic>);
          final cur = _pubNovelProgress[entry.key];
          if (cur == null || incoming.updatedAtMs > cur.updatedAtMs) {
            _pubNovelProgress[entry.key] = incoming;
          }
        }
      }

      final nb = map['novelBookmarks'] as Map<String, dynamic>?;
      final nbTs = map['novelBookmarksUpdatedAtMs'] as Map<String, dynamic>?;
      if (nb != null) {
        for (final entry in nb.entries) {
          if (entry.value is! List<dynamic>) continue;
          final incoming = (entry.value as List<dynamic>)
              .whereType<Map<String, dynamic>>()
              .map(NovelBookmark.fromJson)
              .toList();
          final incomingTs = (nbTs?[entry.key] as num?)?.toInt() ?? 0;
          final localTs = _pubNovelBookmarksUpdatedAtMs[entry.key] ?? 0;
          if (incomingTs > 0) {
            if (incomingTs >= localTs) {
              _pubNovelBookmarks[entry.key] = incoming
                ..sort((a, b) => b.createdAtMs.compareTo(a.createdAtMs));
              _pubNovelBookmarksUpdatedAtMs[entry.key] = incomingTs;
            }
          } else if (localTs == 0) {
            // Backward-compatible union merge when syncing with an older client without timestamps
            final existing = _pubNovelBookmarks.putIfAbsent(entry.key, () => []);
            final byId = {for (final b in existing) b.id: b};
            for (final b in incoming) {
              byId.putIfAbsent(b.id, () => b);
            }
            final merged = byId.values.toList()
              ..sort((a, b) => b.createdAtMs.compareTo(a.createdAtMs));
            _pubNovelBookmarks[entry.key] = merged;
          }
        }
      }

      final rNcTs = (map['novelCollectionsUpdatedAtMs'] as num?)?.toInt() ?? 0;
      final rNc = map['novelCollections'] as List<dynamic>?;
      if (rNc != null && rNcTs >= _novelCollectionsUpdatedAtMs) {
        _pubNovelCollections
          ..clear()
          ..addAll(
            rNc
                .whereType<Map<String, dynamic>>()
                .map(NovelCollection.fromJson),
          );
        _novelCollectionsUpdatedAtMs = rNcTs;
      }

      final rNbTs = (map['novelBundlesUpdatedAtMs'] as num?)?.toInt() ?? 0;
      final rNb = map['novelBundles'] as List<dynamic>?;
      if (rNb != null && rNbTs >= _novelBundlesUpdatedAtMs) {
        _pubNovelBundles
          ..clear()
          ..addAll(
            rNb.whereType<Map<String, dynamic>>().map(ShelfBundle.fromJson),
          );
        _novelBundlesUpdatedAtMs = rNbTs;
      }

      final rNeg = map['novelExtraGroups'] as Map<String, dynamic>?;
      final rNegTs = map['novelExtrasUpdatedAtMs'] as Map<String, dynamic>?;
      if (rNeg != null) {
        for (final entry in rNeg.entries) {
          if (entry.value is! List<dynamic>) continue;
          final incomingTs = (rNegTs?[entry.key] as num?)?.toInt() ?? 0;
          final localTs = _pubNovelExtrasUpdatedAtMs[entry.key] ?? 0;
          if (incomingTs >= localTs) {
            final parsed = (entry.value as List<dynamic>)
                .whereType<Map<String, dynamic>>()
                .map(NovelExtraGroup.fromJson)
                .toList();
            if (parsed.isEmpty) {
              _pubNovelExtraGroups[entry.key] = [];
            } else {
              _pubNovelExtraGroups[entry.key] = parsed;
            }
            _pubNovelExtrasUpdatedAtMs[entry.key] = incomingTs;
          }
        }
      }

      final rNep = map['novelExtraProgress'] as Map<String, dynamic>?;
      if (rNep != null) {
        for (final entry in rNep.entries) {
          if (entry.value is! Map<String, dynamic>) continue;
          final target =
              _pubNovelExtraProgress.putIfAbsent(entry.key, () => {});
          for (final ge in (entry.value as Map<String, dynamic>).entries) {
            if (ge.value is! Map<String, dynamic>) continue;
            final incoming =
                NovelProgress.fromJson(ge.value as Map<String, dynamic>);
            final cur = target[ge.key];
            if (cur == null || incoming.updatedAtMs > cur.updatedAtMs) {
              target[ge.key] = incoming;
            }
          }
        }
      }

      final cp = map['comicProgress'] as Map<String, dynamic>?;
      if (cp != null) {
        for (final entry in cp.entries) {
          if (entry.value is! Map<String, dynamic>) continue;
          final incoming =
              ComicProgress.fromJson(entry.value as Map<String, dynamic>);
          final cur = _pubComicProgress[entry.key];
          if (cur == null || incoming.updatedAtMs > cur.updatedAtMs) {
            _pubComicProgress[entry.key] = incoming;
          }
        }
      }

      final rCcTs = (map['comicCollectionsUpdatedAtMs'] as num?)?.toInt() ?? 0;
      final rCc = map['comicCollections'] as List<dynamic>?;
      if (rCc != null && rCcTs >= _comicCollectionsUpdatedAtMs) {
        _pubComicCollections
          ..clear()
          ..addAll(
            rCc
                .whereType<Map<String, dynamic>>()
                .map(ComicCollection.fromJson),
          );
        _comicCollectionsUpdatedAtMs = rCcTs;
      }

      final rCbTs = (map['comicBundlesUpdatedAtMs'] as num?)?.toInt() ?? 0;
      final rCb = map['comicBundles'] as List<dynamic>?;
      if (rCb != null && rCbTs >= _comicBundlesUpdatedAtMs) {
        _pubComicBundles
          ..clear()
          ..addAll(
            rCb.whereType<Map<String, dynamic>>().map(ShelfBundle.fromJson),
          );
        _comicBundlesUpdatedAtMs = rCbTs;
      }

      final rCeg = map['comicExtraGroups'] as Map<String, dynamic>?;
      final rCegTs = map['comicExtrasUpdatedAtMs'] as Map<String, dynamic>?;
      if (rCeg != null) {
        for (final entry in rCeg.entries) {
          if (entry.value is! List<dynamic>) continue;
          final incomingTs = (rCegTs?[entry.key] as num?)?.toInt() ?? 0;
          final localTs = _pubComicExtrasUpdatedAtMs[entry.key] ?? 0;
          if (incomingTs >= localTs) {
            final parsed = (entry.value as List<dynamic>)
                .whereType<Map<String, dynamic>>()
                .map(ComicExtraGroup.fromJson)
                .toList();
            if (parsed.isEmpty) {
              _pubComicExtraGroups[entry.key] = [];
            } else {
              _pubComicExtraGroups[entry.key] = parsed;
            }
            _pubComicExtrasUpdatedAtMs[entry.key] = incomingTs;
          }
        }
      }

      final rCep = map['comicExtraProgress'] as Map<String, dynamic>?;
      if (rCep != null) {
        for (final entry in rCep.entries) {
          if (entry.value is! Map<String, dynamic>) continue;
          final target =
              _pubComicExtraProgress.putIfAbsent(entry.key, () => {});
          for (final ge in (entry.value as Map<String, dynamic>).entries) {
            if (ge.value is! Map<String, dynamic>) continue;
            final incoming =
                ComicProgress.fromJson(ge.value as Map<String, dynamic>);
            final cur = target[ge.key];
            if (cur == null || incoming.updatedAtMs > cur.updatedAtMs) {
              target[ge.key] = incoming;
            }
          }
        }
      }

      final rCoTs = (map['comicOverridesUpdatedAtMs'] as num?)?.toInt() ?? 0;
      final cm = map['comicModeOverrides'] as Map<String, dynamic>?;
      final crtl = map['comicRtlOverrides'] as Map<String, dynamic>?;
      final cco = map['comicCoverOffsetOverrides'] as Map<String, dynamic>?;
      if (rCoTs >= _comicOverridesUpdatedAtMs) {
        if (cm != null) {
          for (final entry in cm.entries) {
            _pubComicModeOverrides[entry.key] = entry.value.toString();
          }
        }
        if (crtl != null) {
          for (final entry in crtl.entries) {
            if (entry.value is bool) {
              _pubComicRtlOverrides[entry.key] = entry.value as bool;
            }
          }
        }
        if (cco != null) {
          for (final entry in cco.entries) {
            if (entry.value is bool) {
              _pubComicCoverOffsetOverrides[entry.key] = entry.value as bool;
            }
          }
        }
        if (rCoTs > 0) _comicOverridesUpdatedAtMs = rCoTs;
      } else if (cm != null && _comicOverridesUpdatedAtMs == 0) {
        for (final entry in cm.entries) {
          _pubComicModeOverrides[entry.key] = entry.value.toString();
        }
      }

      final rFavTs = (map['favoritesUpdatedAtMs'] as num?)?.toInt() ?? 0;
      final favs = map['favoriteTrackIds'] as List<dynamic>?;
      if (favs != null && rFavTs >= _favoritesUpdatedAtMs) {
        _pubFavoriteTrackIds
          ..clear()
          ..addAll(favs.map((e) => e.toString()));
        _favoritesUpdatedAtMs = rFavTs;
      }

      final rPlTs = (map['playlistsUpdatedAtMs'] as num?)?.toInt() ?? 0;
      final pls = map['playlists'] as List<dynamic>?;
      if (pls != null && rPlTs >= _playlistsUpdatedAtMs) {
        _pubPlaylists
          ..clear()
          ..addAll(
            pls
                .whereType<Map<String, dynamic>>()
                .map(MusicPlaylist.fromJson),
          );
        _playlistsUpdatedAtMs = rPlTs;
      }

      final rLoTs = (map['lyricOffsetsUpdatedAtMs'] as num?)?.toInt() ?? 0;
      final lo = map['lyricOffsetsMs'] as Map<String, dynamic>?;
      if (lo != null && rLoTs >= _lyricOffsetsUpdatedAtMs) {
        _pubLyricOffsetsMs.clear();
        for (final entry in lo.entries) {
          final v = (entry.value as num?)?.toInt() ?? 0;
          if (v != 0) _pubLyricOffsetsMs[entry.key] = v;
        }
        _lyricOffsetsUpdatedAtMs = rLoTs;
      }

      final rRecTs = (map['recentTracksUpdatedAtMs'] as num?)?.toInt() ?? 0;
      final rec = map['recentTrackIds'] as List<dynamic>?;
      if (rec != null && rRecTs >= _recentTracksUpdatedAtMs) {
        _pubRecentTrackIds
          ..clear()
          ..addAll(rec.map((e) => e.toString()));
        _recentTracksUpdatedAtMs = rRecTs;
      }

      if (remoteRevision > device.lastAppliedStateRevision) {
        device = device.copyWith(lastAppliedStateRevision: remoteRevision);
      }

      notifyListeners();
      await _saveToDisk();
    } catch (_) {
      // Ignore malformed remote JSON cleanly
    }
  }

  Future<void> updateGlobal(GlobalSettings next) async {
    global = next;
    _globalUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    notifyListeners();
    await _saveToDisk();
    _emitGlobalChanged();
  }

  Future<void> updateDevice(DeviceSettings next) async {
    device = next;
    notifyListeners();
    await _saveToDisk();
  }

  Future<void> setLibraryRoot(String path, {bool initializeDirs = false}) async {
    final storable = _toStorableLibraryPath(path);
    if (storable == device.libraryRootPath && !initializeDirs) {
      return;
    }
    if (isVaultUnlocked) {
      await lockVault();
    }
    device = device.copyWith(libraryRootPath: storable);
    clearCoverMemoryCache();
    library = null;
    notifyListeners();
    await _saveToDisk();
    final absRoot = resolvedLibraryRootPath;
    if (initializeDirs) {
      await rust.initLibraryRoot(rootPath: absRoot);
    }
    await _initVaultStatusAndRestoreSession();
    await scanLibrary();
  }

  Future<void> scanLibrary({bool silent = false}) async {
    final root = resolvedLibraryRootPath;
    if (root.isEmpty) return;
    if (isScanning) return;
    if (!silent) {
      isScanning = true;
      lastError = null;
      notifyListeners();
    }
    try {
      final result = await rust.scanLibrary(rootPath: root);
      library = result;
      await _saveIndexCacheToDisk(result);
      onLibraryScanned?.call();
    } catch (e) {
      if (!silent) lastError = e.toString();
    } finally {
      if (!silent) isScanning = false;
      notifyListeners();
    }
  }

  String? _computeRelPath(String root, String absPath) {
    final normRoot =
        root.replaceAll('\\', '/').replaceAll(RegExp(r'/+$'), '');
    final normAbs = absPath.replaceAll('\\', '/').replaceAll(RegExp(r'/+$'), '');
    if (Platform.isWindows) {
      if (normAbs.toLowerCase().startsWith('${normRoot.toLowerCase()}/')) {
        return normAbs.substring(normRoot.length + 1);
      }
    } else if (normAbs.startsWith('$normRoot/')) {
      return normAbs.substring(normRoot.length + 1);
    }
    return null;
  }

  Future<bool> deleteItem(String absPath) async {
    final root = resolvedLibraryRootPath;
    if (root.isEmpty) return false;
    try {
      final rel = _computeRelPath(root, absPath);
      await rust.deleteLibraryFile(
        rootPath: root,
        absPath: absPath,
        useTrash: global.useLocalTrash,
      );
      if (rel != null && global.syncDeleteEnabled) {
        await onItemsDeleted?.call([rel]);
      }
      _coverCache.clear();
      await scanLibrary();
      return true;
    } catch (e) {
      lastError = e.toString();
      notifyListeners();
      return false;
    }
  }

  Future<void> revealInExplorer(String absPath) async {
    if (!Platform.isWindows) return;
    try {
      await Process.run('explorer.exe', ['/select,', absPath]);
    } catch (_) {}
  }

  Future<void> openFolderInExplorer(String dirPath) async {
    if (!Platform.isWindows || dirPath.isEmpty) return;
    try {
      final dir = Directory(dirPath);
      if (!dir.existsSync()) {
        await dir.create(recursive: true);
      }
      await Process.run('explorer.exe', [dirPath]);
    } catch (_) {}
  }

  // --- Cover Memory + Disk Cache Helpers ---

  Uint8List? peekCover(String key) {
    if (!_coverCache.containsKey(key)) return null;
    final val = _coverCache.remove(key);
    _coverCache[key] = val;
    return val;
  }

  void clearCoverMemoryCache() {
    _coverCache.clear();
    _coverCacheBytes = 0;
  }

  void _removeCoversWhere(bool Function(String key) test) {
    final toRemove = <String>[
      for (final k in _coverCache.keys)
        if (test(k)) k,
    ];
    for (final k in toRemove) {
      final old = _coverCache.remove(k);
      if (old != null) {
        _coverCacheBytes = (_coverCacheBytes - old.lengthInBytes).clamp(0, 1 << 30);
      }
    }
  }

  void _evictCoverCacheToBudget() {
    while (_coverCache.isNotEmpty &&
        (_coverCache.length > _maxCoverCacheEntries ||
            _coverCacheBytes > _maxCoverCacheBytes)) {
      final oldestKey = _coverCache.keys.first;
      final removed = _coverCache.remove(oldestKey);
      if (removed != null) {
        _coverCacheBytes =
            (_coverCacheBytes - removed.lengthInBytes).clamp(0, 1 << 30);
      }
    }
  }

  /// Evicts both in-memory and disk thumbnail cache entries matching [prefix]
  /// (e.g. `cms_<id>_`, `nvl_<id>_`, `trk_<id>_`, `art_<id>_`) after a cover/metadata edit.
  Future<void> invalidateCoverCachePrefix(String prefix) async {
    final safePrefix = prefix.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
    _removeCoversWhere((k) => k.startsWith(prefix));
    final dir = _thumbsDir;
    if (dir != null && await dir.exists()) {
      try {
        await for (final ent in dir.list()) {
          if (ent is File) {
            final name = ent.uri.pathSegments.isNotEmpty
                ? ent.uri.pathSegments.last
                : ent.path.split(Platform.pathSeparator).last;
            if (name.startsWith(safePrefix) || name.startsWith(prefix)) {
              await ent.delete().catchError((_) => ent);
            }
          }
        }
      } catch (_) {}
    }
  }

  Future<bool> updateComicMetadata({
    required ComicSeries series,
    required String title,
    required String author,
    required String summary,
    required List<String> tags,
    required bool mangaRtl,
    required bool webtoon,
    Uint8List? coverBytes,
    String? coverExt,
    bool clearCover = false,
  }) async {
    if (isVaultUnlocked &&
        (series.id.startsWith('vcms_') || series.relPath.startsWith('Vault/'))) {
      final ok = await rust_vault.vaultUpdateComicMetadata(
        seriesId: series.id,
        title: title,
        author: author,
        summary: summary,
        tags: tags,
        mangaRtl: mangaRtl,
        webtoon: webtoon,
        coverBytes: coverBytes,
        coverExt: coverExt,
        clearCover: clearCover,
      );
      if (ok) {
        await invalidateCoverCachePrefix('cms_${series.id}_');
        await refreshVaultLibrary();
      }
      return ok;
    }
    final root = resolvedLibraryRootPath;
    if (root.isEmpty) return false;
    final ok = await rust.updateComicSeriesMetadata(
      rootPath: root,
      seriesRelPath: series.relPath,
      title: title,
      author: author,
      summary: summary,
      tags: tags,
      mangaRtl: mangaRtl,
      webtoon: webtoon,
      coverBytes: coverBytes,
      coverExt: coverExt,
      clearCover: clearCover,
    );
    if (ok) {
      await invalidateCoverCachePrefix('cms_${series.id}_');
      await scanLibrary(silent: true);
    }
    return ok;
  }

  Future<bool> updateEpubMetadata({
    required NovelItem novel,
    required String title,
    required String author,
    required String description,
    required List<String> tags,
    Uint8List? coverBytes,
    String? coverExt,
  }) async {
    if (isVaultUnlocked && novel.absPath.startsWith('aiov://')) {
      final ok = await rust_vault.vaultUpdateEpubMetadata(
        novelId: novel.id,
        title: title,
        author: author,
        description: description,
        tags: tags,
        coverBytes: coverBytes,
        coverExt: coverExt,
      );
      if (ok) {
        NovelSessionCache.instance.invalidate(novel.absPath);
        await invalidateCoverCachePrefix('nvl_${novel.id}_');
        await refreshVaultLibrary();
      }
      return ok;
    }
    final root = resolvedLibraryRootPath;
    if (root.isEmpty) return false;
    final ok = await rust.updateEpubMetadata(
      rootPath: root,
      absPath: novel.absPath,
      title: title,
      author: author,
      description: description,
      tags: tags,
      coverBytes: coverBytes,
      coverExt: coverExt,
    );
    if (ok) {
      NovelSessionCache.instance.invalidate(novel.absPath);
      await invalidateCoverCachePrefix('nvl_${novel.id}_');
      await scanLibrary(silent: true);
    }
    return ok;
  }

  Future<bool> updateMusicMetadata({
    required MusicTrack track,
    required String title,
    required String artist,
    required String album,
    int? trackNumber,
    Uint8List? coverBytes,
    bool clearCover = false,
    String? lyricsText,
    MusicController? music,
  }) async {
    if (isVaultUnlocked && track.absPath.startsWith('aiov://')) {
      final ok = await rust_vault.vaultUpdateMusicMetadata(
        trackId: track.id,
        title: title,
        artist: artist,
        album: album,
        trackNumber: trackNumber,
        coverBytes: coverBytes,
        clearCover: clearCover,
        lyricsText: lyricsText,
      );
      if (ok) {
        await invalidateCoverCachePrefix('trk_${track.id}_');
        await invalidateCoverCachePrefix('art_${track.id}_');
        await refreshVaultLibrary();
        music?.syncLibraryMetadata(tracks);
      }
      return ok;
    }
    final root = resolvedLibraryRootPath;
    if (root.isEmpty) return false;
    Future<bool> writeOp() => rust.updateMusicMetadata(
          rootPath: root,
          absPath: track.absPath,
          title: title,
          artist: artist,
          album: album,
          trackNumber: trackNumber,
          coverBytes: coverBytes,
          clearCover: clearCover,
          lyricsText: lyricsText,
        );
    Future<void> afterOp() async {
      await invalidateCoverCachePrefix('trk_${track.id}_');
      await invalidateCoverCachePrefix('art_${track.id}_');
      await scanLibrary(silent: true);
      music?.syncLibraryMetadata(tracks);
    }

    if (music != null) {
      return music.runWithReleasedFileHandle(
        track.id,
        writeOp,
        afterAction: afterOp,
      );
    }
    final ok = await writeOp();
    if (ok) {
      await afterOp();
    }
    return ok;
  }

  File? _diskThumbFile(String key) {
    final dir = _thumbsDir;
    if (dir == null) return null;
    final safe = key.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
    return File('${dir.path}${Platform.pathSeparator}$safe.bin');
  }

  void _putCover(String key, Uint8List? bytes) {
    final existing = _coverCache.remove(key);
    if (existing != null) {
      _coverCacheBytes =
          (_coverCacheBytes - existing.lengthInBytes).clamp(0, 1 << 30);
    }
    // Guard against a single huge raw cover (e.g. >1/3 of budget, such as an
    // uncompressed 15MB AVIF BMP) evicting dozens of normal cached covers.
    if (bytes != null && bytes.lengthInBytes > (_maxCoverCacheBytes ~/ 3)) {
      return;
    }
    _coverCache[key] = bytes;
    if (bytes != null) {
      _coverCacheBytes += bytes.lengthInBytes;
    }
    _evictCoverCacheToBudget();
  }

  Future<void> _acquireCoverLoadSlot() {
    if (_activeCoverLoads < _maxConcurrentCoverLoads) {
      _activeCoverLoads++;
      return Future<void>.value();
    }
    final c = Completer<void>();
    _coverLoadWaiters.addLast(c);
    return c.future;
  }

  void _releaseCoverLoadSlot() {
    if (_coverLoadWaiters.isNotEmpty) {
      final next = _coverLoadWaiters.removeFirst();
      if (!next.isCompleted) {
        next.complete();
      }
      return;
    }
    if (_activeCoverLoads > 0) {
      _activeCoverLoads--;
    }
  }

  @visibleForTesting
  Future<Uint8List?> loadCoverCachedForTest(
    String key,
    Future<Uint8List?> Function() extractor,
  ) =>
      _loadCoverCached(key, extractor);

  Future<Uint8List?> _loadCoverCached(
    String key,
    Future<Uint8List?> Function() extractor,
  ) {
    if (_coverCache.containsKey(key)) {
      // Promote to most-recently-used without touching the concurrency queue.
      final hit = _coverCache.remove(key);
      _coverCache[key] = hit;
      return Future<Uint8List?>.value(hit);
    }
    final existing = _inflightCovers[key];
    if (existing != null) return existing;

    final future = () async {
      await _acquireCoverLoadSlot();
      try {
        if (_coverCache.containsKey(key)) {
          final hit = _coverCache.remove(key);
          _coverCache[key] = hit;
          return hit;
        }

        // NEVER write decrypted Vault thumbnails to plaintext disk cache!
        final ramOnly = isVaultUnlocked ||
            key.contains('vnvl_') ||
            key.contains('vcms_') ||
            key.contains('vtrk_');

        final diskFile = ramOnly ? null : _diskThumbFile(key);
        if (diskFile != null && await diskFile.exists()) {
          try {
            final bytes = await diskFile.readAsBytes();
            if (bytes.isNotEmpty) {
              _putCover(key, bytes);
              return bytes;
            }
          } catch (_) {}
        }

        try {
          final bytes = await extractor();
          _putCover(key, bytes);
          if (bytes != null && bytes.isNotEmpty && diskFile != null) {
            diskFile
                .writeAsBytes(bytes, flush: false)
                .catchError((_) => diskFile);
          }
          return bytes;
        } catch (_) {
          _putCover(key, null);
          return null;
        }
      } finally {
        _releaseCoverLoadSlot();
        _inflightCovers.remove(key);
      }
    }();

    _inflightCovers[key] = future;
    return future;
  }

  Future<Uint8List?> loadTrackCover(MusicTrack track) {
    if (track.absPath.startsWith('aiov://') &&
        !track.hasEmbeddedCover &&
        (track.folderCoverPath == null || track.folderCoverPath!.isEmpty)) {
      return Future.value(null);
    }
    return _loadCoverCached(
      'trk_${track.id}_${track.modifiedMs}',
      () => rust.getTrackCover(
        absPath: track.absPath,
        folderCoverPath: track.folderCoverPath,
      ),
    );
  }

  /// Ensures the track's cover image exists as a real image file for Android lockscreen/notification ArtUri.
  Future<Uri?> resolveTrackArtUri(MusicTrack track) async {
    // Vault covers never touch plaintext disk storage
    if (track.absPath.startsWith('aiov://') || track.id.startsWith('vtrk_')) {
      return null;
    }
    final bytes = await loadTrackCover(track);
    if (bytes == null || bytes.isEmpty || _thumbsDir == null) return null;
    final isPng = bytes.length >= 4 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47;
    final ext = isPng ? 'png' : 'jpg';
    final file = File(
      '${_thumbsDir!.path}${Platform.pathSeparator}art_${track.id}_${track.modifiedMs}.$ext',
    );
    if (!await file.exists()) {
      await file.writeAsBytes(bytes, flush: false);
    }
    return Uri.file(file.path);
  }

  Future<Uint8List?> loadNovelCover(NovelItem novel) {
    return _loadCoverCached(
      'nvl_${novel.id}_${novel.modifiedMs}',
      () async {
        final rustCover = await rust.getNovelCover(
          absPath: novel.absPath,
          format: novel.format,
          coverPath: novel.coverPath,
        );
        if (rustCover != null && rustCover.isNotEmpty) return rustCover;
        if (novel.format == 'pdf') {
          return NativePdfService.instance.renderCover(novel.absPath);
        }
        return null;
      },
    );
  }

  Future<Uint8List?> loadComicCover(ComicSeries series) {
    final stamp = series.modifiedMs != 0
        ? series.modifiedMs
        : (series.volumes.isNotEmpty ? series.volumes.first.modifiedMs : 0);
    return _loadCoverCached(
      'cms_${series.id}_${stamp}_${series.coverVolumeKind}_${series.coverVolumePath.hashCode}',
      () => rust.readComicCover(
        absPath: series.coverVolumePath,
        kind: series.coverVolumeKind,
      ),
    );
  }

  // --- Novel Progress & Bookmarks ---

  Future<void> saveNovelProgress(
    String novelId, {
    required int chapterIndex,
    required double scrollRatio,
    required int charOffset,
    required int totalChapters,
    int? mainPosition,
    int? mainTotal,
  }) async {
    novelProgress[novelId] = NovelProgress(
      chapterIndex: chapterIndex,
      scrollRatio: scrollRatio,
      charOffset: charOffset,
      totalChapters: totalChapters,
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
      mainPosition: mainPosition,
      mainTotal: mainTotal,
    );
    notifyListeners();
    await _persistActiveState();
  }

  // --- Novel Logical Extra Groups & Isolated Extra Progress ---

  List<NovelExtraGroup> novelExtraGroupsFor(String novelId) =>
      novelExtraGroups[novelId] ?? const [];

  NovelProgress? novelExtraProgressFor(String novelId, String groupId) =>
      novelExtraProgress[novelId]?[groupId];

  int latestNovelActivityMs(String novelId) {
    var latest = novelProgress[novelId]?.updatedAtMs ?? 0;
    final extras = novelExtraProgress[novelId];
    if (extras != null) {
      for (final p in extras.values) {
        if (p.updatedAtMs > latest) latest = p.updatedAtMs;
      }
    }
    return latest;
  }

  Future<void> saveNovelExtraProgress(
    String novelId,
    String groupId, {
    required int chapterIndex,
    required double scrollRatio,
    required int charOffset,
    required int totalChapters,
    int? scopePosition,
  }) async {
    final map = novelExtraProgress.putIfAbsent(novelId, () => {});
    map[groupId] = NovelProgress(
      chapterIndex: chapterIndex,
      scrollRatio: scrollRatio,
      charOffset: charOffset,
      totalChapters: totalChapters,
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
      mainPosition: scopePosition,
      mainTotal: totalChapters,
    );
    notifyListeners();
    await _persistActiveState();
  }

  void _reconcileNovelMainProgress(
    String novelId,
    List<NovelChapterMeta>? tocChapters,
  ) {
    final prog = novelProgress[novelId];
    if (prog == null || tocChapters == null || tocChapters.isEmpty) return;
    final groups = novelExtraGroupsFor(novelId);
    final resolved = resolveNovelExtras(tocChapters, groups);
    final mainList = resolved.mainChapters;
    final now = DateTime.now().millisecondsSinceEpoch;
    final nextTs = now > prog.updatedAtMs ? now : prog.updatedAtMs + 1;

    if (mainList.isEmpty) {
      novelProgress[novelId] = NovelProgress(
        chapterIndex: prog.chapterIndex,
        scrollRatio: prog.scrollRatio,
        charOffset: prog.charOffset,
        totalChapters: tocChapters.length,
        updatedAtMs: nextTs,
        mainPosition: 0,
        mainTotal: 0,
      );
      return;
    }

    final existingPos =
        mainList.indexWhere((c) => c.index == prog.chapterIndex);
    if (existingPos >= 0) {
      novelProgress[novelId] = NovelProgress(
        chapterIndex: prog.chapterIndex,
        scrollRatio: prog.scrollRatio,
        charOffset: prog.charOffset,
        totalChapters: tocChapters.length,
        updatedAtMs: nextTs,
        mainPosition: existingPos,
        mainTotal: mainList.length,
      );
      return;
    }

    // Current main reading pointer was moved into an Extra group:
    // snap cleanly to the nearest preceding remaining main chapter (or first main chapter).
    var snapPos = -1;
    for (var i = mainList.length - 1; i >= 0; i--) {
      if (mainList[i].index < prog.chapterIndex) {
        snapPos = i;
        break;
      }
    }
    if (snapPos >= 0) {
      novelProgress[novelId] = NovelProgress(
        chapterIndex: mainList[snapPos].index,
        scrollRatio: 1.0,
        charOffset: 1000,
        totalChapters: tocChapters.length,
        updatedAtMs: nextTs,
        mainPosition: snapPos,
        mainTotal: mainList.length,
      );
    } else {
      novelProgress[novelId] = NovelProgress(
        chapterIndex: mainList.first.index,
        scrollRatio: 0.0,
        charOffset: 0,
        totalChapters: tocChapters.length,
        updatedAtMs: nextTs,
        mainPosition: 0,
        mainTotal: mainList.length,
      );
    }
  }

  Future<NovelExtraGroup> createNovelExtraGroup(
    String novelId,
    String name, {
    List<NovelChapterRef> chapters = const [],
    List<NovelChapterMeta>? tocChapters,
  }) async {
    final clean = name.trim();
    final now = DateTime.now().millisecondsSinceEpoch;
    final rng = Random().nextInt(9999);
    final group = NovelExtraGroup(
      id: 'neg_${now}_$rng',
      name: clean.isEmpty ? '番外' : clean,
      chapters: const [],
      createdAtMs: now,
      updatedAtMs: now,
    );
    final list = novelExtraGroups.putIfAbsent(novelId, () => []);
    list.add(group);
    if (chapters.isNotEmpty) {
      await setNovelExtraGroupChapters(
        novelId,
        group.id,
        chapters,
        tocChapters: tocChapters,
      );
      return novelExtraGroupsFor(novelId)
          .firstWhere((g) => g.id == group.id, orElse: () => group);
    }
    if (!isVaultUnlocked) _pubNovelExtrasUpdatedAtMs[novelId] = now;
    notifyListeners();
    await _persistActiveState();
    return group;
  }

  Future<void> renameNovelExtraGroup(
    String novelId,
    String groupId,
    String newName,
  ) async {
    final clean = newName.trim();
    if (clean.isEmpty) return;
    final list = novelExtraGroups[novelId];
    if (list == null) return;
    final idx = list.indexWhere((g) => g.id == groupId);
    if (idx < 0) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    list[idx] = list[idx].copyWith(name: clean, updatedAtMs: now);
    if (!isVaultUnlocked) _pubNovelExtrasUpdatedAtMs[novelId] = now;
    notifyListeners();
    await _persistActiveState();
  }

  Future<void> setNovelExtraGroupChapters(
    String novelId,
    String groupId,
    List<NovelChapterRef> chapters, {
    List<NovelChapterMeta>? tocChapters,
  }) async {
    final list = novelExtraGroups[novelId];
    if (list == null) return;
    final idx = list.indexWhere((g) => g.id == groupId);
    if (idx < 0) return;

    // Deduplicate & preserve natural book index order
    final byIdx = <int, NovelChapterRef>{};
    for (final ref in chapters) {
      byIdx[ref.index] = ref;
    }
    final deduped = byIdx.values.toList()
      ..sort((a, b) => a.index.compareTo(b.index));
    final claimedIndices = byIdx.keys.toSet();
    final now = DateTime.now().millisecondsSinceEpoch;

    // Enforce exclusivity across all extra groups of this novel
    for (var i = 0; i < list.length; i++) {
      if (i == idx) {
        list[i] = list[i].copyWith(chapters: deduped, updatedAtMs: now);
      } else {
        final filtered = list[i]
            .chapters
            .where((r) => !claimedIndices.contains(r.index))
            .toList();
        if (filtered.length != list[i].chapters.length) {
          list[i] = list[i].copyWith(chapters: filtered, updatedAtMs: now);
          final otherProg = novelExtraProgress[novelId]?[list[i].id];
          if (otherProg != null &&
              claimedIndices.contains(otherProg.chapterIndex)) {
            novelExtraProgress[novelId]?.remove(list[i].id);
          }
        }
      }
    }

    // If current group's saved extra progress chapter was unchecked, drop stale pointer
    final curExtraProg = novelExtraProgress[novelId]?[groupId];
    if (curExtraProg != null &&
        !claimedIndices.contains(curExtraProg.chapterIndex)) {
      novelExtraProgress[novelId]?.remove(groupId);
    }

    _reconcileNovelMainProgress(novelId, tocChapters);
    if (!isVaultUnlocked) _pubNovelExtrasUpdatedAtMs[novelId] = now;
    notifyListeners();
    await _persistActiveState();
  }

  Future<void> deleteNovelExtraGroup(
    String novelId,
    String groupId, {
    List<NovelChapterMeta>? tocChapters,
  }) async {
    final list = novelExtraGroups[novelId];
    if (list == null) return;
    final before = list.length;
    list.removeWhere((g) => g.id == groupId);
    if (list.length == before) return;
    novelExtraProgress[novelId]?.remove(groupId);
    if (novelExtraProgress[novelId]?.isEmpty ?? false) {
      novelExtraProgress.remove(novelId);
    }
    _reconcileNovelMainProgress(novelId, tocChapters);
    final now = DateTime.now().millisecondsSinceEpoch;
    if (!isVaultUnlocked) _pubNovelExtrasUpdatedAtMs[novelId] = now;
    notifyListeners();
    await _persistActiveState();
  }

  Future<void> addNovelBookmark(String novelId, NovelBookmark bm) async {
    final list = novelBookmarks.putIfAbsent(novelId, () => []);
    list.insert(0, bm);
    if (!isVaultUnlocked) {
      _pubNovelBookmarksUpdatedAtMs[novelId] =
          DateTime.now().millisecondsSinceEpoch;
    }
    notifyListeners();
    await _persistActiveState();
  }

  Future<void> removeNovelBookmark(String novelId, String bookmarkId) async {
    final list = novelBookmarks[novelId];
    if (list == null) return;
    final before = list.length;
    list.removeWhere((b) => b.id == bookmarkId);
    if (list.length == before) return;
    if (!isVaultUnlocked) {
      _pubNovelBookmarksUpdatedAtMs[novelId] =
          DateTime.now().millisecondsSinceEpoch;
    }
    notifyListeners();
    await _persistActiveState();
  }

  Future<void> renameNovelBookmark(
    String novelId,
    String bookmarkId,
    String newName,
  ) async {
    final list = novelBookmarks[novelId];
    if (list == null) return;
    final idx = list.indexWhere((b) => b.id == bookmarkId);
    if (idx < 0) return;
    list[idx] = list[idx].copyWith(name: newName.trim());
    if (!isVaultUnlocked) {
      _pubNovelBookmarksUpdatedAtMs[novelId] =
          DateTime.now().millisecondsSinceEpoch;
    }
    notifyListeners();
    await _persistActiveState();
  }

  // --- Novel Custom Categories / Collections (Cloud-Synced) ---

  Set<String> collectionIdsForNovel(String novelId) {
    return {
      for (final c in novelCollections)
        if (c.novelIds.contains(novelId)) c.id,
    };
  }

  Future<NovelCollection> createNovelCollection(String name) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final col = NovelCollection(
      id: 'nc_$now',
      name: name.trim(),
      novelIds: [],
      createdAtMs: now,
    );
    novelCollections.add(col);
    if (!isVaultUnlocked) _novelCollectionsUpdatedAtMs = now;
    notifyListeners();
    await _persistActiveState();
    return col;
  }

  Future<void> renameNovelCollection(String collectionId, String newName) async {
    final clean = newName.trim();
    if (clean.isEmpty) return;
    final idx = novelCollections.indexWhere((c) => c.id == collectionId);
    if (idx < 0) return;
    novelCollections[idx] = novelCollections[idx].copyWith(name: clean);
    if (!isVaultUnlocked) {
      _novelCollectionsUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    }
    notifyListeners();
    await _persistActiveState();
  }

  Future<void> deleteNovelCollection(String collectionId) async {
    final before = novelCollections.length;
    novelCollections.removeWhere((c) => c.id == collectionId);
    if (novelCollections.length == before) return;
    if (!isVaultUnlocked) {
      _novelCollectionsUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    }
    notifyListeners();
    await _persistActiveState();
  }

  Future<void> setNovelCollectionsForBook(
    String novelId,
    Set<String> selectedCollectionIds,
  ) async {
    var changed = false;
    for (var i = 0; i < novelCollections.length; i++) {
      final c = novelCollections[i];
      final wants = selectedCollectionIds.contains(c.id);
      final has = c.novelIds.contains(novelId);
      if (wants != has) {
        final next = List<String>.from(c.novelIds);
        if (wants) {
          next.add(novelId);
        } else {
          next.remove(novelId);
        }
        novelCollections[i] = c.copyWith(novelIds: next);
        changed = true;
      }
    }
    if (!changed) return;
    if (!isVaultUnlocked) {
      _novelCollectionsUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    }
    notifyListeners();
    await _persistActiveState();
  }

  Future<void> setBooksForNovelCollection(
    String collectionId,
    Set<String> selectedNovelIds,
  ) async {
    final idx = novelCollections.indexWhere((c) => c.id == collectionId);
    if (idx < 0) return;
    novelCollections[idx] = novelCollections[idx].copyWith(
      novelIds: selectedNovelIds.toList(),
    );
    if (!isVaultUnlocked) {
      _novelCollectionsUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    }
    notifyListeners();
    await _persistActiveState();
  }

  // --- Comic Custom Categories / Collections (Cloud-Synced) ---

  Set<String> collectionIdsForComic(String seriesId) {
    return {
      for (final c in comicCollections)
        if (c.comicIds.contains(seriesId)) c.id,
    };
  }

  Future<ComicCollection> createComicCollection(String name) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final col = ComicCollection(
      id: 'cc_$now',
      name: name.trim(),
      comicIds: [],
      createdAtMs: now,
    );
    comicCollections.add(col);
    if (!isVaultUnlocked) _comicCollectionsUpdatedAtMs = now;
    notifyListeners();
    await _persistActiveState();
    return col;
  }

  Future<void> renameComicCollection(
    String collectionId,
    String newName,
  ) async {
    final clean = newName.trim();
    if (clean.isEmpty) return;
    final idx = comicCollections.indexWhere((c) => c.id == collectionId);
    if (idx < 0) return;
    comicCollections[idx] = comicCollections[idx].copyWith(name: clean);
    if (!isVaultUnlocked) {
      _comicCollectionsUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    }
    notifyListeners();
    await _persistActiveState();
  }

  Future<void> deleteComicCollection(String collectionId) async {
    final before = comicCollections.length;
    comicCollections.removeWhere((c) => c.id == collectionId);
    if (comicCollections.length == before) return;
    if (!isVaultUnlocked) {
      _comicCollectionsUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    }
    notifyListeners();
    await _persistActiveState();
  }

  Future<void> setComicCollectionsForSeries(
    String seriesId,
    Set<String> selectedCollectionIds,
  ) async {
    var changed = false;
    for (var i = 0; i < comicCollections.length; i++) {
      final c = comicCollections[i];
      final wants = selectedCollectionIds.contains(c.id);
      final has = c.comicIds.contains(seriesId);
      if (wants != has) {
        final next = List<String>.from(c.comicIds);
        if (wants) {
          next.add(seriesId);
        } else {
          next.remove(seriesId);
        }
        comicCollections[i] = c.copyWith(comicIds: next);
        changed = true;
      }
    }
    if (!changed) return;
    if (!isVaultUnlocked) {
      _comicCollectionsUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    }
    notifyListeners();
    await _persistActiveState();
  }

  Future<void> setSeriesForComicCollection(
    String collectionId,
    Set<String> selectedSeriesIds,
  ) async {
    final idx = comicCollections.indexWhere((c) => c.id == collectionId);
    if (idx < 0) return;
    comicCollections[idx] = comicCollections[idx].copyWith(
      comicIds: selectedSeriesIds.toList(),
    );
    if (!isVaultUnlocked) {
      _comicCollectionsUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    }
    notifyListeners();
    await _persistActiveState();
  }

  // --- Shelf Bundles / 合集 (Exclusive 1-to-many stacks, Cloud-Synced & Vault-Isolated) ---

  List<ShelfBundle> shelfBundles({required bool isComic}) =>
      isComic ? comicBundles : novelBundles;

  ShelfBundle? bundleForItem(String itemId, {required bool isComic}) {
    for (final b in shelfBundles(isComic: isComic)) {
      if (b.itemIds.contains(itemId)) return b;
    }
    return null;
  }

  ShelfBundle? bundleForNovel(String novelId) =>
      bundleForItem(novelId, isComic: false);

  ShelfBundle? bundleForComic(String seriesId) =>
      bundleForItem(seriesId, isComic: true);

  ShelfBundle? shelfBundleById(String bundleId, {required bool isComic}) {
    for (final b in shelfBundles(isComic: isComic)) {
      if (b.id == bundleId) return b;
    }
    return null;
  }

  void _touchBundlesTimestamp({required bool isComic, required int now}) {
    if (isVaultUnlocked) return;
    if (isComic) {
      _comicBundlesUpdatedAtMs = now;
    } else {
      _novelBundlesUpdatedAtMs = now;
    }
  }

  Future<ShelfBundle> createShelfBundle({
    required bool isComic,
    required String name,
    String description = '',
    Iterable<String> itemIds = const [],
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final cleanName = name.trim().isEmpty ? '未命名合集' : name.trim();
    final uniqueIds = <String>[];
    final seen = <String>{};
    for (final raw in itemIds) {
      if (raw.isNotEmpty && seen.add(raw)) {
        uniqueIds.add(raw);
      }
    }
    final list = shelfBundles(isComic: isComic);
    // Enforce 1-to-many exclusivity: detach claimed items from any previous bundle
    if (seen.isNotEmpty) {
      for (var i = 0; i < list.length; i++) {
        final b = list[i];
        if (b.itemIds.any(seen.contains)) {
          final remaining = b.itemIds.where((id) => !seen.contains(id)).toList();
          list[i] = b.copyWith(
            itemIds: remaining,
            clearCoverItemId: b.coverItemId != null && seen.contains(b.coverItemId),
            updatedAtMs: now,
          );
        }
      }
    }
    final prefix = isComic ? 'cb' : 'nb';
    final bundle = ShelfBundle(
      id: '${prefix}_${now}_${list.length}',
      name: cleanName,
      description: description.trim(),
      itemIds: uniqueIds,
      coverSeed: now & 0x7fffffff,
      createdAtMs: now,
      updatedAtMs: now,
    );
    list.add(bundle);
    _touchBundlesTimestamp(isComic: isComic, now: now);
    notifyListeners();
    await _persistActiveState();
    return bundle;
  }

  Future<void> updateShelfBundle({
    required bool isComic,
    required String bundleId,
    String? name,
    String? description,
    String? coverItemId,
    bool clearCoverItemId = false,
    int? coverSeed,
  }) async {
    final list = shelfBundles(isComic: isComic);
    final idx = list.indexWhere((b) => b.id == bundleId);
    if (idx < 0) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final cur = list[idx];
    final nextName =
        name != null && name.trim().isNotEmpty ? name.trim() : cur.name;
    final nextDesc = description != null ? description.trim() : cur.description;
    list[idx] = cur.copyWith(
      name: nextName,
      description: nextDesc,
      coverItemId: coverItemId,
      clearCoverItemId: clearCoverItemId,
      coverSeed: coverSeed,
      updatedAtMs: now,
    );
    _touchBundlesTimestamp(isComic: isComic, now: now);
    notifyListeners();
    await _persistActiveState();
  }

  Future<void> shuffleShelfBundleCover({
    required bool isComic,
    required String bundleId,
  }) async {
    final cur = shelfBundleById(bundleId, isComic: isComic);
    if (cur == null) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final nextSeed = (cur.coverSeed * 1664525 + 1013904223 + (now & 0xffff)) &
        0x7fffffff;
    await updateShelfBundle(
      isComic: isComic,
      bundleId: bundleId,
      clearCoverItemId: true,
      coverSeed: nextSeed == cur.coverSeed ? nextSeed + 1 : nextSeed,
    );
  }

  Future<void> setShelfBundleItems({
    required bool isComic,
    required String bundleId,
    required Iterable<String> itemIds,
  }) async {
    final list = shelfBundles(isComic: isComic);
    final idx = list.indexWhere((b) => b.id == bundleId);
    if (idx < 0) return;
    final uniqueIds = <String>[];
    final claimed = <String>{};
    for (final raw in itemIds) {
      if (raw.isNotEmpty && claimed.add(raw)) {
        uniqueIds.add(raw);
      }
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    for (var i = 0; i < list.length; i++) {
      final b = list[i];
      if (i == idx) {
        final keepCover =
            b.coverItemId != null && claimed.contains(b.coverItemId);
        list[i] = b.copyWith(
          itemIds: uniqueIds,
          clearCoverItemId: !keepCover,
          updatedAtMs: now,
        );
      } else if (b.itemIds.any(claimed.contains)) {
        final remaining =
            b.itemIds.where((id) => !claimed.contains(id)).toList();
        list[i] = b.copyWith(
          itemIds: remaining,
          clearCoverItemId:
              b.coverItemId != null && claimed.contains(b.coverItemId),
          updatedAtMs: now,
        );
      }
    }
    _touchBundlesTimestamp(isComic: isComic, now: now);
    notifyListeners();
    await _persistActiveState();
  }

  Future<void> addItemToShelfBundle({
    required bool isComic,
    required String bundleId,
    required String itemId,
  }) async {
    final target = shelfBundleById(bundleId, isComic: isComic);
    if (target == null || itemId.isEmpty) return;
    if (target.itemIds.contains(itemId)) return;
    await setShelfBundleItems(
      isComic: isComic,
      bundleId: bundleId,
      itemIds: [...target.itemIds, itemId],
    );
  }

  Future<void> removeItemFromShelfBundle({
    required bool isComic,
    required String itemId,
  }) async {
    final list = shelfBundles(isComic: isComic);
    var changed = false;
    final now = DateTime.now().millisecondsSinceEpoch;
    for (var i = 0; i < list.length; i++) {
      final b = list[i];
      if (b.itemIds.contains(itemId)) {
        final remaining = b.itemIds.where((id) => id != itemId).toList();
        list[i] = b.copyWith(
          itemIds: remaining,
          clearCoverItemId: b.coverItemId == itemId,
          updatedAtMs: now,
        );
        changed = true;
      }
    }
    if (!changed) return;
    _touchBundlesTimestamp(isComic: isComic, now: now);
    notifyListeners();
    await _persistActiveState();
  }

  Future<void> dissolveShelfBundle({
    required bool isComic,
    required String bundleId,
  }) async {
    final list = shelfBundles(isComic: isComic);
    final before = list.length;
    list.removeWhere((b) => b.id == bundleId);
    if (list.length == before) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    _touchBundlesTimestamp(isComic: isComic, now: now);
    notifyListeners();
    await _persistActiveState();
  }

  int latestComicBundleActivityMs(ShelfBundle bundle, List<ComicSeries> members) {
    int latest = 0;
    for (final s in members) {
      final t = latestComicActivityMs(s.id);
      if (t > latest) latest = t;
    }
    return latest;
  }

  int latestComicBundleModifiedMs(ShelfBundle bundle, List<ComicSeries> members) {
    int latest = bundle.updatedAtMs > 0 ? bundle.updatedAtMs : bundle.createdAtMs;
    for (final s in members) {
      if (s.modifiedMs > latest) latest = s.modifiedMs;
    }
    return latest;
  }

  int latestNovelBundleActivityMs(ShelfBundle bundle, List<NovelItem> members) {
    int latest = 0;
    for (final n in members) {
      final t = latestNovelActivityMs(n.id);
      if (t > latest) latest = t;
    }
    return latest;
  }

  int latestNovelBundleModifiedMs(ShelfBundle bundle, List<NovelItem> members) {
    int latest = bundle.updatedAtMs > 0 ? bundle.updatedAtMs : bundle.createdAtMs;
    for (final n in members) {
      if (n.modifiedMs > latest) latest = n.modifiedMs;
    }
    return latest;
  }

  // --- Comic Progress & Per-Series Reading Overrides ---

  String effectiveComicMode(String seriesId) {
    return comicModeOverrides[seriesId] ?? global.comicDefaultMode;
  }

  String effectiveComicModeForSeries(ComicSeries series) {
    final override = comicModeOverrides[series.id];
    if (override != null) return override;
    if (series.webtoonHint) return 'webtoon';
    return global.comicDefaultMode;
  }

  bool effectiveComicRtl(ComicSeries series) {
    final override = comicRtlOverrides[series.id];
    if (override != null) return override;
    if (series.mangaRtlHint) return true;
    return global.comicRtl;
  }

  bool effectiveComicCoverOffset(String seriesId) {
    return comicCoverOffsetOverrides[seriesId] ?? true;
  }

  Future<void> setComicModeOverride(String seriesId, String mode) async {
    comicModeOverrides[seriesId] = mode;
    if (!isVaultUnlocked) {
      _comicOverridesUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    }
    notifyListeners();
    await _persistActiveState();
  }

  Future<void> setComicRtlOverride(String seriesId, bool rtl) async {
    comicRtlOverrides[seriesId] = rtl;
    if (!isVaultUnlocked) {
      _comicOverridesUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    }
    notifyListeners();
    await _persistActiveState();
  }

  Future<void> setComicCoverOffsetOverride(
    String seriesId,
    bool coverOffset,
  ) async {
    comicCoverOffsetOverrides[seriesId] = coverOffset;
    if (!isVaultUnlocked) {
      _comicOverridesUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    }
    notifyListeners();
    await _persistActiveState();
  }

  Future<void> saveComicProgress(
    String seriesId, {
    required String volumeId,
    required int pageIndex,
    required int totalPages,
  }) async {
    comicProgress[seriesId] = ComicProgress(
      volumeId: volumeId,
      pageIndex: pageIndex,
      totalPages: totalPages,
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    notifyListeners();
    await _persistActiveState();
  }

  // --- Comic Logical Extra Groups & Isolated Extra Progress ---

  List<ComicExtraGroup> comicExtraGroupsFor(String seriesId) =>
      comicExtraGroups[seriesId] ?? const [];

  ComicProgress? comicExtraProgressFor(String seriesId, String groupId) =>
      comicExtraProgress[seriesId]?[groupId];

  int latestComicActivityMs(String seriesId) {
    var latest = comicProgress[seriesId]?.updatedAtMs ?? 0;
    final extras = comicExtraProgress[seriesId];
    if (extras != null) {
      for (final p in extras.values) {
        if (p.updatedAtMs > latest) latest = p.updatedAtMs;
      }
    }
    return latest;
  }

  Future<void> saveComicExtraProgress(
    String seriesId,
    String groupId, {
    required String volumeId,
    required int pageIndex,
    required int totalPages,
  }) async {
    final map = comicExtraProgress.putIfAbsent(seriesId, () => {});
    map[groupId] = ComicProgress(
      volumeId: volumeId,
      pageIndex: pageIndex,
      totalPages: totalPages,
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    notifyListeners();
    await _persistActiveState();
  }

  void _reconcileComicMainProgress(String seriesId, ComicSeries? series) {
    final prog = comicProgress[seriesId];
    if (prog == null || series == null || series.volumes.isEmpty) return;
    final resolved = resolveComicExtras(series, comicExtraGroupsFor(seriesId));
    final mainVols = resolved.mainVolumes;
    if (mainVols.isEmpty) return;
    if (mainVols.any((v) => v.id == prog.volumeId)) return;

    // The active main volume was moved into an Extra group:
    // snap cleanly to the nearest preceding remaining main volume (or first main volume).
    final origIdx = series.volumes.indexWhere((v) => v.id == prog.volumeId);
    final mainIds = {for (final v in mainVols) v.id};
    ComicVolume? snapVol;
    bool snapToEnd = false;
    if (origIdx >= 0) {
      for (var i = origIdx - 1; i >= 0; i--) {
        if (mainIds.contains(series.volumes[i].id)) {
          snapVol = series.volumes[i];
          snapToEnd = true;
          break;
        }
      }
    }
    snapVol ??= mainVols.first;
    final totalPages = snapVol.pageCount > 0 ? snapVol.pageCount : 1;
    final now = DateTime.now().millisecondsSinceEpoch;
    final nextTs = now > prog.updatedAtMs ? now : prog.updatedAtMs + 1;
    comicProgress[seriesId] = ComicProgress(
      volumeId: snapVol.id,
      pageIndex: snapToEnd ? (totalPages - 1).clamp(0, totalPages - 1) : 0,
      totalPages: totalPages,
      updatedAtMs: nextTs,
    );
  }

  Future<ComicExtraGroup> createComicExtraGroup(
    String seriesId,
    String name, {
    List<String> volumeIds = const [],
    ComicSeries? series,
  }) async {
    final clean = name.trim();
    final now = DateTime.now().millisecondsSinceEpoch;
    final rng = Random().nextInt(9999);
    final group = ComicExtraGroup(
      id: 'ceg_${now}_$rng',
      name: clean.isEmpty ? '番外' : clean,
      volumeIds: const [],
      createdAtMs: now,
      updatedAtMs: now,
    );
    final list = comicExtraGroups.putIfAbsent(seriesId, () => []);
    list.add(group);
    if (volumeIds.isNotEmpty) {
      await setComicExtraGroupVolumes(
        seriesId,
        group.id,
        volumeIds,
        series: series,
      );
      return comicExtraGroupsFor(seriesId)
          .firstWhere((g) => g.id == group.id, orElse: () => group);
    }
    if (!isVaultUnlocked) _pubComicExtrasUpdatedAtMs[seriesId] = now;
    notifyListeners();
    await _persistActiveState();
    return group;
  }

  Future<void> renameComicExtraGroup(
    String seriesId,
    String groupId,
    String newName,
  ) async {
    final clean = newName.trim();
    if (clean.isEmpty) return;
    final list = comicExtraGroups[seriesId];
    if (list == null) return;
    final idx = list.indexWhere((g) => g.id == groupId);
    if (idx < 0) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    list[idx] = list[idx].copyWith(name: clean, updatedAtMs: now);
    if (!isVaultUnlocked) _pubComicExtrasUpdatedAtMs[seriesId] = now;
    notifyListeners();
    await _persistActiveState();
  }

  Future<void> setComicExtraGroupVolumes(
    String seriesId,
    String groupId,
    List<String> volumeIds, {
    ComicSeries? series,
  }) async {
    final list = comicExtraGroups[seriesId];
    if (list == null) return;
    final idx = list.indexWhere((g) => g.id == groupId);
    if (idx < 0) return;

    final claimedSet = volumeIds.toSet();
    final orderedIds = series != null
        ? [
            for (final v in series.volumes)
              if (claimedSet.contains(v.id)) v.id,
          ]
        : claimedSet.toList();
    final now = DateTime.now().millisecondsSinceEpoch;

    // Enforce exclusivity across all extra groups of this comic series
    for (var i = 0; i < list.length; i++) {
      if (i == idx) {
        list[i] = list[i].copyWith(volumeIds: orderedIds, updatedAtMs: now);
      } else {
        final filtered = list[i]
            .volumeIds
            .where((vid) => !claimedSet.contains(vid))
            .toList();
        if (filtered.length != list[i].volumeIds.length) {
          list[i] = list[i].copyWith(volumeIds: filtered, updatedAtMs: now);
          final otherProg = comicExtraProgress[seriesId]?[list[i].id];
          if (otherProg != null && claimedSet.contains(otherProg.volumeId)) {
            comicExtraProgress[seriesId]?.remove(list[i].id);
          }
        }
      }
    }

    final curExtraProg = comicExtraProgress[seriesId]?[groupId];
    if (curExtraProg != null && !claimedSet.contains(curExtraProg.volumeId)) {
      comicExtraProgress[seriesId]?.remove(groupId);
    }

    _reconcileComicMainProgress(seriesId, series);
    if (!isVaultUnlocked) _pubComicExtrasUpdatedAtMs[seriesId] = now;
    notifyListeners();
    await _persistActiveState();
  }

  Future<void> deleteComicExtraGroup(
    String seriesId,
    String groupId, {
    ComicSeries? series,
  }) async {
    final list = comicExtraGroups[seriesId];
    if (list == null) return;
    final before = list.length;
    list.removeWhere((g) => g.id == groupId);
    if (list.length == before) return;
    comicExtraProgress[seriesId]?.remove(groupId);
    if (comicExtraProgress[seriesId]?.isEmpty ?? false) {
      comicExtraProgress.remove(seriesId);
    }
    _reconcileComicMainProgress(seriesId, series);
    final now = DateTime.now().millisecondsSinceEpoch;
    if (!isVaultUnlocked) _pubComicExtrasUpdatedAtMs[seriesId] = now;
    notifyListeners();
    await _persistActiveState();
  }

  // --- Music Favorites & Playlists ---

  bool isFavoriteTrack(String trackId) => favoriteTrackIds.contains(trackId);

  Future<void> toggleFavoriteTrack(String trackId) async {
    if (!favoriteTrackIds.remove(trackId)) {
      favoriteTrackIds.add(trackId);
    }
    if (!isVaultUnlocked) {
      _favoritesUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    }
    notifyListeners();
    await _persistActiveState();
  }

  Future<MusicPlaylist> createPlaylist(String name) async {
    final pl = MusicPlaylist(
      id: 'pl_${DateTime.now().millisecondsSinceEpoch}',
      name: name.trim(),
      trackIds: [],
      createdAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    playlists.add(pl);
    if (!isVaultUnlocked) {
      _playlistsUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    }
    notifyListeners();
    await _persistActiveState();
    return pl;
  }

  Future<void> renamePlaylist(String playlistId, String newName) async {
    final idx = playlists.indexWhere((p) => p.id == playlistId);
    if (idx < 0) return;
    playlists[idx] = playlists[idx].copyWith(name: newName.trim());
    if (!isVaultUnlocked) {
      _playlistsUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    }
    notifyListeners();
    await _persistActiveState();
  }

  Future<void> deletePlaylist(String playlistId) async {
    playlists.removeWhere((p) => p.id == playlistId);
    if (!isVaultUnlocked) {
      _playlistsUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    }
    notifyListeners();
    await _persistActiveState();
  }

  Future<void> addTrackToPlaylist(String playlistId, String trackId) async {
    final idx = playlists.indexWhere((p) => p.id == playlistId);
    if (idx < 0) return;
    final list = List<String>.from(playlists[idx].trackIds);
    if (!list.contains(trackId)) {
      list.add(trackId);
      playlists[idx] = playlists[idx].copyWith(trackIds: list);
      if (!isVaultUnlocked) {
        _playlistsUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
      }
      notifyListeners();
      await _persistActiveState();
    }
  }

  Future<void> removeTrackFromPlaylist(String playlistId, String trackId) async {
    final idx = playlists.indexWhere((p) => p.id == playlistId);
    if (idx < 0) return;
    final list = List<String>.from(playlists[idx].trackIds)..remove(trackId);
    playlists[idx] = playlists[idx].copyWith(trackIds: list);
    if (!isVaultUnlocked) {
      _playlistsUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    }
    notifyListeners();
    await _persistActiveState();
  }

  Set<String> playlistIdsForTrack(String trackId) {
    return {
      for (final p in playlists)
        if (p.trackIds.contains(trackId)) p.id,
    };
  }

  Future<void> setPlaylistsForTrack(
    String trackId,
    Set<String> selectedPlaylistIds,
  ) async {
    var changed = false;
    for (var i = 0; i < playlists.length; i++) {
      final p = playlists[i];
      final wants = selectedPlaylistIds.contains(p.id);
      final has = p.trackIds.contains(trackId);
      if (wants != has) {
        final next = List<String>.from(p.trackIds);
        if (wants) {
          next.add(trackId);
        } else {
          next.remove(trackId);
        }
        playlists[i] = p.copyWith(trackIds: next);
        changed = true;
      }
    }
    if (!changed) return;
    if (!isVaultUnlocked) {
      _playlistsUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    }
    notifyListeners();
    await _persistActiveState();
  }

  Future<void> setTracksForPlaylist(
    String playlistId,
    List<String> trackIds,
  ) async {
    final idx = playlists.indexWhere((p) => p.id == playlistId);
    if (idx < 0) return;
    final seen = <String>{};
    final deduped = <String>[];
    for (final id in trackIds) {
      if (seen.add(id)) deduped.add(id);
    }
    playlists[idx] = playlists[idx].copyWith(trackIds: deduped);
    if (!isVaultUnlocked) {
      _playlistsUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    }
    notifyListeners();
    await _persistActiveState();
  }

  /// Moves track from [oldIndex] to final destination [newIndex] (matches Flutter's `onReorderItem`).
  Future<void> reorderPlaylistTrack(
    String playlistId,
    int oldIndex,
    int newIndex,
  ) async {
    final idx = playlists.indexWhere((p) => p.id == playlistId);
    if (idx < 0) return;
    final list = List<String>.from(playlists[idx].trackIds);
    if (oldIndex < 0 || oldIndex >= list.length) return;
    final target = newIndex.clamp(0, list.length - 1);
    if (target == oldIndex) return;
    final moved = list.removeAt(oldIndex);
    list.insert(target, moved);
    playlists[idx] = playlists[idx].copyWith(trackIds: list);
    if (!isVaultUnlocked) {
      _playlistsUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    }
    notifyListeners();
    await _persistActiveState();
  }

  Future<void> saveLocalMusicSession({
    required String playMode,
    required double volume,
    required String lastTrackId,
    required int positionMs,
    required List<String> queueIds,
  }) async {
    if (isVaultUnlocked || lastTrackId.startsWith('vtrk_')) return;
    final cappedQueue = queueIds.take(200).toList();
    device = device.copyWith(
      musicPlayMode: playMode,
      musicVolume: volume.clamp(0.0, 1.0).toDouble(),
      lastPlayedTrackId: lastTrackId,
      lastPlayedPositionMs: positionMs < 0 ? 0 : positionMs,
      lastPlayedQueueIds: cappedQueue,
    );
    await _saveToDisk();
  }

  List<MusicTrack> resolvePlaylistTracks(List<String> ids) {
    final byId = {for (final t in tracks) t.id: t};
    return ids.map((id) => byId[id]).whereType<MusicTrack>().toList();
  }

  // --- Per-Track Lyric Offset & Recent Playback History ---

  int lyricOffsetMs(String trackId) => lyricOffsetsMs[trackId] ?? 0;

  Future<void> setLyricOffsetMs(String trackId, int offsetMs) async {
    final clamped = offsetMs.clamp(-15000, 15000);
    if (clamped == 0) {
      lyricOffsetsMs.remove(trackId);
    } else {
      lyricOffsetsMs[trackId] = clamped;
    }
    if (!isVaultUnlocked) {
      _lyricOffsetsUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    }
    notifyListeners();
    await _persistActiveState();
  }

  Future<void> recordRecentTrack(String trackId) async {
    final isVaultTrack = trackId.startsWith('vtrk_');
    if (isVaultTrack && !isVaultUnlocked) return;
    if (!isVaultTrack && isVaultUnlocked) {
      _pubRecentTrackIds.remove(trackId);
      _pubRecentTrackIds.insert(0, trackId);
      if (_pubRecentTrackIds.length > 80) {
        _pubRecentTrackIds.removeRange(80, _pubRecentTrackIds.length);
      }
      _recentTracksUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
      notifyListeners();
      await _saveToDisk();
      _emitGlobalChanged();
      return;
    }
    recentTrackIds.remove(trackId);
    recentTrackIds.insert(0, trackId);
    if (recentTrackIds.length > 80) {
      recentTrackIds.removeRange(80, recentTrackIds.length);
    }
    if (!isVaultUnlocked) {
      _recentTracksUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    }
    notifyListeners();
    await _persistActiveState();
  }
}

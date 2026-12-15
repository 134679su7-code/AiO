import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';

import 'package:aio/core/services/native_pdf_service.dart';
import 'package:aio/features/novel/novel_session_cache.dart';
import 'package:aio/features/music/music_controller.dart';
import 'package:aio/src/rust/api/media.dart' as rust;
import 'package:aio/src/rust/api/models.dart';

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
    );
  }
}

class NovelProgress {
  final int chapterIndex;
  final double scrollRatio;
  final int charOffset;
  final int totalChapters;
  final int updatedAtMs;

  const NovelProgress({
    required this.chapterIndex,
    required this.scrollRatio,
    required this.charOffset,
    required this.totalChapters,
    required this.updatedAtMs,
  });

  double get overallProgress {
    if (totalChapters <= 0) return 0;
    return ((chapterIndex + scrollRatio.clamp(0.0, 1.0)) / totalChapters)
        .clamp(0.0, 1.0);
  }

  Map<String, dynamic> toJson() => {
        'chapterIndex': chapterIndex,
        'scrollRatio': scrollRatio,
        'charOffset': charOffset,
        'totalChapters': totalChapters,
        'updatedAtMs': updatedAtMs,
      };

  factory NovelProgress.fromJson(Map<String, dynamic> j) => NovelProgress(
        chapterIndex: (j['chapterIndex'] as num?)?.toInt() ?? 0,
        scrollRatio: (j['scrollRatio'] as num?)?.toDouble() ?? 0.0,
        charOffset: (j['charOffset'] as num?)?.toInt() ?? 0,
        totalChapters: (j['totalChapters'] as num?)?.toInt() ?? 1,
        updatedAtMs: (j['updatedAtMs'] as num?)?.toInt() ?? 0,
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

class AioAppState extends ChangeNotifier {
  GlobalSettings global = const GlobalSettings();
  DeviceSettings device = const DeviceSettings();

  LibraryScanResult? library;
  bool isScanning = false;
  String? lastError;

  final Map<String, NovelProgress> novelProgress = {};
  final Map<String, List<NovelBookmark>> novelBookmarks = {};
  final List<NovelCollection> novelCollections = [];
  final Map<String, ComicProgress> comicProgress = {};
  final List<ComicCollection> comicCollections = [];
  final Map<String, String> comicModeOverrides = {};
  final Map<String, bool> comicRtlOverrides = {};
  final Map<String, bool> comicCoverOffsetOverrides = {};
  final Set<String> favoriteTrackIds = {};
  final List<MusicPlaylist> playlists = [];
  final Map<String, int> lyricOffsetsMs = {};
  final List<String> recentTrackIds = [];

  // Bounded LRU in-memory cache + persistent disk cache for thumbnails
  final LinkedHashMap<String, Uint8List?> _coverCache = LinkedHashMap();
  static const int _maxCoverCache = 180;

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
  int _comicCollectionsUpdatedAtMs = 0;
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

  List<MusicTrack> get tracks => library?.tracks ?? const [];
  List<NovelItem> get novels => library?.novels ?? const [];
  List<ComicSeries> get comics => library?.comics ?? const [];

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

  /// Called right after frame #1 paints to silently refresh library metadata.
  Future<void> refreshInBackground() async {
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
      _comicCollectionsUpdatedAtMs =
          (map['comicCollectionsUpdatedAtMs'] as num?)?.toInt() ?? 0;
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
          novelProgress[entry.key] =
              NovelProgress.fromJson(entry.value as Map<String, dynamic>);
        }
      }
      final nb = map['novelBookmarks'] as Map<String, dynamic>?;
      if (nb != null) {
        for (final entry in nb.entries) {
          novelBookmarks[entry.key] = (entry.value as List<dynamic>)
              .map((e) => NovelBookmark.fromJson(e as Map<String, dynamic>))
              .toList();
        }
      }
      final nc = map['novelCollections'] as List<dynamic>?;
      if (nc != null) {
        novelCollections.addAll(
          nc
              .whereType<Map<String, dynamic>>()
              .map(NovelCollection.fromJson),
        );
      }

      final cp = map['comicProgress'] as Map<String, dynamic>?;
      if (cp != null) {
        for (final entry in cp.entries) {
          comicProgress[entry.key] =
              ComicProgress.fromJson(entry.value as Map<String, dynamic>);
        }
      }
      final cc = map['comicCollections'] as List<dynamic>?;
      if (cc != null) {
        comicCollections.addAll(
          cc
              .whereType<Map<String, dynamic>>()
              .map(ComicCollection.fromJson),
        );
      }
      final cm = map['comicModeOverrides'] as Map<String, dynamic>?;
      if (cm != null) {
        for (final entry in cm.entries) {
          comicModeOverrides[entry.key] = entry.value.toString();
        }
      }
      final crtl = map['comicRtlOverrides'] as Map<String, dynamic>?;
      if (crtl != null) {
        for (final entry in crtl.entries) {
          if (entry.value is bool) {
            comicRtlOverrides[entry.key] = entry.value as bool;
          }
        }
      }
      final cco = map['comicCoverOffsetOverrides'] as Map<String, dynamic>?;
      if (cco != null) {
        for (final entry in cco.entries) {
          if (entry.value is bool) {
            comicCoverOffsetOverrides[entry.key] = entry.value as bool;
          }
        }
      }
      final favs = map['favoriteTrackIds'] as List<dynamic>?;
      if (favs != null) {
        favoriteTrackIds.addAll(favs.map((e) => e.toString()));
      }
      final pls = map['playlists'] as List<dynamic>?;
      if (pls != null) {
        playlists.addAll(
          pls.map((e) => MusicPlaylist.fromJson(e as Map<String, dynamic>)),
        );
      }
      final lo = map['lyricOffsetsMs'] as Map<String, dynamic>?;
      if (lo != null) {
        for (final entry in lo.entries) {
          final v = (entry.value as num?)?.toInt() ?? 0;
          if (v != 0) lyricOffsetsMs[entry.key] = v;
        }
      }
      final rec = map['recentTrackIds'] as List<dynamic>?;
      if (rec != null) {
        recentTrackIds.addAll(rec.map((e) => e.toString()));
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
      'comicCollectionsUpdatedAtMs': _comicCollectionsUpdatedAtMs,
      'comicOverridesUpdatedAtMs': _comicOverridesUpdatedAtMs,
      'playlistsUpdatedAtMs': _playlistsUpdatedAtMs,
      'favoritesUpdatedAtMs': _favoritesUpdatedAtMs,
      'lyricOffsetsUpdatedAtMs': _lyricOffsetsUpdatedAtMs,
      'recentTracksUpdatedAtMs': _recentTracksUpdatedAtMs,
      'device': device.toJson(),
      'novelProgress': novelProgress.map((k, v) => MapEntry(k, v.toJson())),
      'novelBookmarks': novelBookmarks.map(
        (k, v) => MapEntry(k, v.map((b) => b.toJson()).toList()),
      ),
      'novelCollections': novelCollections.map((c) => c.toJson()).toList(),
      'comicProgress': comicProgress.map((k, v) => MapEntry(k, v.toJson())),
      'comicCollections': comicCollections.map((c) => c.toJson()).toList(),
      'comicModeOverrides': comicModeOverrides,
      'comicRtlOverrides': comicRtlOverrides,
      'comicCoverOffsetOverrides': comicCoverOffsetOverrides,
      'favoriteTrackIds': favoriteTrackIds.toList(),
      'playlists': playlists.map((p) => p.toJson()).toList(),
      'lyricOffsetsMs': lyricOffsetsMs,
      'recentTrackIds': recentTrackIds,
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
      'comicCollectionsUpdatedAtMs': _comicCollectionsUpdatedAtMs,
      'comicOverridesUpdatedAtMs': _comicOverridesUpdatedAtMs,
      'playlistsUpdatedAtMs': _playlistsUpdatedAtMs,
      'favoritesUpdatedAtMs': _favoritesUpdatedAtMs,
      'lyricOffsetsUpdatedAtMs': _lyricOffsetsUpdatedAtMs,
      'recentTracksUpdatedAtMs': _recentTracksUpdatedAtMs,
      'novelProgress': novelProgress.map((k, v) => MapEntry(k, v.toJson())),
      'novelBookmarks': novelBookmarks.map(
        (k, v) => MapEntry(k, v.map((b) => b.toJson()).toList()),
      ),
      'novelCollections': novelCollections.map((c) => c.toJson()).toList(),
      'comicProgress': comicProgress.map((k, v) => MapEntry(k, v.toJson())),
      'comicCollections': comicCollections.map((c) => c.toJson()).toList(),
      'comicModeOverrides': comicModeOverrides,
      'comicRtlOverrides': comicRtlOverrides,
      'comicCoverOffsetOverrides': comicCoverOffsetOverrides,
      'favoriteTrackIds': favoriteTrackIds.toList(),
      'playlists': playlists.map((p) => p.toJson()).toList(),
      'lyricOffsetsMs': lyricOffsetsMs,
      'recentTrackIds': recentTrackIds,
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
          final cur = novelProgress[entry.key];
          if (cur == null || incoming.updatedAtMs > cur.updatedAtMs) {
            novelProgress[entry.key] = incoming;
          }
        }
      }

      final nb = map['novelBookmarks'] as Map<String, dynamic>?;
      if (nb != null) {
        for (final entry in nb.entries) {
          if (entry.value is! List<dynamic>) continue;
          final incoming = (entry.value as List<dynamic>)
              .whereType<Map<String, dynamic>>()
              .map(NovelBookmark.fromJson)
              .toList();
          final existing = novelBookmarks.putIfAbsent(entry.key, () => []);
          final byId = {for (final b in existing) b.id: b};
          for (final b in incoming) {
            byId.putIfAbsent(b.id, () => b);
          }
          final merged = byId.values.toList()
            ..sort((a, b) => b.createdAtMs.compareTo(a.createdAtMs));
          novelBookmarks[entry.key] = merged;
        }
      }

      final rNcTs = (map['novelCollectionsUpdatedAtMs'] as num?)?.toInt() ?? 0;
      final rNc = map['novelCollections'] as List<dynamic>?;
      if (rNc != null && rNcTs >= _novelCollectionsUpdatedAtMs) {
        novelCollections
          ..clear()
          ..addAll(
            rNc
                .whereType<Map<String, dynamic>>()
                .map(NovelCollection.fromJson),
          );
        _novelCollectionsUpdatedAtMs = rNcTs;
      }

      final cp = map['comicProgress'] as Map<String, dynamic>?;
      if (cp != null) {
        for (final entry in cp.entries) {
          if (entry.value is! Map<String, dynamic>) continue;
          final incoming =
              ComicProgress.fromJson(entry.value as Map<String, dynamic>);
          final cur = comicProgress[entry.key];
          if (cur == null || incoming.updatedAtMs > cur.updatedAtMs) {
            comicProgress[entry.key] = incoming;
          }
        }
      }

      final rCcTs = (map['comicCollectionsUpdatedAtMs'] as num?)?.toInt() ?? 0;
      final rCc = map['comicCollections'] as List<dynamic>?;
      if (rCc != null && rCcTs >= _comicCollectionsUpdatedAtMs) {
        comicCollections
          ..clear()
          ..addAll(
            rCc
                .whereType<Map<String, dynamic>>()
                .map(ComicCollection.fromJson),
          );
        _comicCollectionsUpdatedAtMs = rCcTs;
      }

      final rCoTs = (map['comicOverridesUpdatedAtMs'] as num?)?.toInt() ?? 0;
      final cm = map['comicModeOverrides'] as Map<String, dynamic>?;
      final crtl = map['comicRtlOverrides'] as Map<String, dynamic>?;
      final cco = map['comicCoverOffsetOverrides'] as Map<String, dynamic>?;
      if (rCoTs >= _comicOverridesUpdatedAtMs) {
        if (cm != null) {
          for (final entry in cm.entries) {
            comicModeOverrides[entry.key] = entry.value.toString();
          }
        }
        if (crtl != null) {
          for (final entry in crtl.entries) {
            if (entry.value is bool) {
              comicRtlOverrides[entry.key] = entry.value as bool;
            }
          }
        }
        if (cco != null) {
          for (final entry in cco.entries) {
            if (entry.value is bool) {
              comicCoverOffsetOverrides[entry.key] = entry.value as bool;
            }
          }
        }
        if (rCoTs > 0) _comicOverridesUpdatedAtMs = rCoTs;
      } else if (cm != null && _comicOverridesUpdatedAtMs == 0) {
        for (final entry in cm.entries) {
          comicModeOverrides[entry.key] = entry.value.toString();
        }
      }

      final rFavTs = (map['favoritesUpdatedAtMs'] as num?)?.toInt() ?? 0;
      final favs = map['favoriteTrackIds'] as List<dynamic>?;
      if (favs != null && rFavTs >= _favoritesUpdatedAtMs) {
        favoriteTrackIds
          ..clear()
          ..addAll(favs.map((e) => e.toString()));
        _favoritesUpdatedAtMs = rFavTs;
      }

      final rPlTs = (map['playlistsUpdatedAtMs'] as num?)?.toInt() ?? 0;
      final pls = map['playlists'] as List<dynamic>?;
      if (pls != null && rPlTs >= _playlistsUpdatedAtMs) {
        playlists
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
        lyricOffsetsMs.clear();
        for (final entry in lo.entries) {
          final v = (entry.value as num?)?.toInt() ?? 0;
          if (v != 0) lyricOffsetsMs[entry.key] = v;
        }
        _lyricOffsetsUpdatedAtMs = rLoTs;
      }

      final rRecTs = (map['recentTracksUpdatedAtMs'] as num?)?.toInt() ?? 0;
      final rec = map['recentTrackIds'] as List<dynamic>?;
      if (rec != null && rRecTs >= _recentTracksUpdatedAtMs) {
        recentTrackIds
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
    device = device.copyWith(libraryRootPath: storable);
    _coverCache.clear();
    library = null;
    notifyListeners();
    await _saveToDisk();
    final absRoot = resolvedLibraryRootPath;
    if (initializeDirs) {
      await rust.initLibraryRoot(rootPath: absRoot);
    }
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

  Uint8List? peekCover(String key) => _coverCache[key];

  void clearCoverMemoryCache() {
    _coverCache.clear();
  }

  /// Evicts both in-memory and disk thumbnail cache entries matching [prefix]
  /// (e.g. `cms_<id>_`, `nvl_<id>_`, `trk_<id>_`, `art_<id>_`) after a cover/metadata edit.
  Future<void> invalidateCoverCachePrefix(String prefix) async {
    final safePrefix = prefix.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
    _coverCache.removeWhere((k, _) => k.startsWith(prefix));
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
    _coverCache.remove(key);
    _coverCache[key] = bytes;
    while (_coverCache.length > _maxCoverCache) {
      _coverCache.remove(_coverCache.keys.first);
    }
  }

  Future<Uint8List?> _loadCoverCached(
    String key,
    Future<Uint8List?> Function() extractor,
  ) async {
    if (_coverCache.containsKey(key)) return _coverCache[key];

    final diskFile = _diskThumbFile(key);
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
        diskFile.writeAsBytes(bytes, flush: false).catchError((_) => diskFile);
      }
      return bytes;
    } catch (_) {
      _putCover(key, null);
      return null;
    }
  }

  Future<Uint8List?> loadTrackCover(MusicTrack track) {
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
  }) async {
    novelProgress[novelId] = NovelProgress(
      chapterIndex: chapterIndex,
      scrollRatio: scrollRatio,
      charOffset: charOffset,
      totalChapters: totalChapters,
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    notifyListeners();
    await _saveToDisk();
    _emitGlobalChanged();
  }

  Future<void> addNovelBookmark(String novelId, NovelBookmark bm) async {
    final list = novelBookmarks.putIfAbsent(novelId, () => []);
    list.insert(0, bm);
    notifyListeners();
    await _saveToDisk();
    _emitGlobalChanged();
  }

  Future<void> removeNovelBookmark(String novelId, String bookmarkId) async {
    novelBookmarks[novelId]?.removeWhere((b) => b.id == bookmarkId);
    notifyListeners();
    await _saveToDisk();
    _emitGlobalChanged();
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
    notifyListeners();
    await _saveToDisk();
    _emitGlobalChanged();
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
    _novelCollectionsUpdatedAtMs = now;
    notifyListeners();
    await _saveToDisk();
    _emitGlobalChanged();
    return col;
  }

  Future<void> renameNovelCollection(String collectionId, String newName) async {
    final clean = newName.trim();
    if (clean.isEmpty) return;
    final idx = novelCollections.indexWhere((c) => c.id == collectionId);
    if (idx < 0) return;
    novelCollections[idx] = novelCollections[idx].copyWith(name: clean);
    _novelCollectionsUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    notifyListeners();
    await _saveToDisk();
    _emitGlobalChanged();
  }

  Future<void> deleteNovelCollection(String collectionId) async {
    final before = novelCollections.length;
    novelCollections.removeWhere((c) => c.id == collectionId);
    if (novelCollections.length == before) return;
    _novelCollectionsUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    notifyListeners();
    await _saveToDisk();
    _emitGlobalChanged();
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
    _novelCollectionsUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    notifyListeners();
    await _saveToDisk();
    _emitGlobalChanged();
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
    _novelCollectionsUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    notifyListeners();
    await _saveToDisk();
    _emitGlobalChanged();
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
    _comicCollectionsUpdatedAtMs = now;
    notifyListeners();
    await _saveToDisk();
    _emitGlobalChanged();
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
    _comicCollectionsUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    notifyListeners();
    await _saveToDisk();
    _emitGlobalChanged();
  }

  Future<void> deleteComicCollection(String collectionId) async {
    final before = comicCollections.length;
    comicCollections.removeWhere((c) => c.id == collectionId);
    if (comicCollections.length == before) return;
    _comicCollectionsUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    notifyListeners();
    await _saveToDisk();
    _emitGlobalChanged();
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
    _comicCollectionsUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    notifyListeners();
    await _saveToDisk();
    _emitGlobalChanged();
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
    _comicCollectionsUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    notifyListeners();
    await _saveToDisk();
    _emitGlobalChanged();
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
    _comicOverridesUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    notifyListeners();
    await _saveToDisk();
    _emitGlobalChanged();
  }

  Future<void> setComicRtlOverride(String seriesId, bool rtl) async {
    comicRtlOverrides[seriesId] = rtl;
    _comicOverridesUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    notifyListeners();
    await _saveToDisk();
    _emitGlobalChanged();
  }

  Future<void> setComicCoverOffsetOverride(
    String seriesId,
    bool coverOffset,
  ) async {
    comicCoverOffsetOverrides[seriesId] = coverOffset;
    _comicOverridesUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    notifyListeners();
    await _saveToDisk();
    _emitGlobalChanged();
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
    await _saveToDisk();
    _emitGlobalChanged();
  }

  // --- Music Favorites & Playlists ---

  bool isFavoriteTrack(String trackId) => favoriteTrackIds.contains(trackId);

  Future<void> toggleFavoriteTrack(String trackId) async {
    if (!favoriteTrackIds.remove(trackId)) {
      favoriteTrackIds.add(trackId);
    }
    _favoritesUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    notifyListeners();
    await _saveToDisk();
    _emitGlobalChanged();
  }

  Future<MusicPlaylist> createPlaylist(String name) async {
    final pl = MusicPlaylist(
      id: 'pl_${DateTime.now().millisecondsSinceEpoch}',
      name: name.trim(),
      trackIds: [],
      createdAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    playlists.add(pl);
    _playlistsUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    notifyListeners();
    await _saveToDisk();
    _emitGlobalChanged();
    return pl;
  }

  Future<void> renamePlaylist(String playlistId, String newName) async {
    final idx = playlists.indexWhere((p) => p.id == playlistId);
    if (idx < 0) return;
    playlists[idx] = playlists[idx].copyWith(name: newName.trim());
    _playlistsUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    notifyListeners();
    await _saveToDisk();
    _emitGlobalChanged();
  }

  Future<void> deletePlaylist(String playlistId) async {
    playlists.removeWhere((p) => p.id == playlistId);
    _playlistsUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    notifyListeners();
    await _saveToDisk();
    _emitGlobalChanged();
  }

  Future<void> addTrackToPlaylist(String playlistId, String trackId) async {
    final idx = playlists.indexWhere((p) => p.id == playlistId);
    if (idx < 0) return;
    final list = List<String>.from(playlists[idx].trackIds);
    if (!list.contains(trackId)) {
      list.add(trackId);
      playlists[idx] = playlists[idx].copyWith(trackIds: list);
      _playlistsUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
      notifyListeners();
      await _saveToDisk();
      _emitGlobalChanged();
    }
  }

  Future<void> removeTrackFromPlaylist(String playlistId, String trackId) async {
    final idx = playlists.indexWhere((p) => p.id == playlistId);
    if (idx < 0) return;
    final list = List<String>.from(playlists[idx].trackIds)..remove(trackId);
    playlists[idx] = playlists[idx].copyWith(trackIds: list);
    _playlistsUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    notifyListeners();
    await _saveToDisk();
    _emitGlobalChanged();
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
    _playlistsUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    notifyListeners();
    await _saveToDisk();
    _emitGlobalChanged();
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
    _playlistsUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    notifyListeners();
    await _saveToDisk();
    _emitGlobalChanged();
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
    _playlistsUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    notifyListeners();
    await _saveToDisk();
    _emitGlobalChanged();
  }

  Future<void> saveLocalMusicSession({
    required String playMode,
    required double volume,
    required String lastTrackId,
    required int positionMs,
    required List<String> queueIds,
  }) async {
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
    _lyricOffsetsUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    notifyListeners();
    await _saveToDisk();
    _emitGlobalChanged();
  }

  Future<void> recordRecentTrack(String trackId) async {
    recentTrackIds.remove(trackId);
    recentTrackIds.insert(0, trackId);
    if (recentTrackIds.length > 80) {
      recentTrackIds.removeRange(80, recentTrackIds.length);
    }
    _recentTracksUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
    notifyListeners();
    await _saveToDisk();
    _emitGlobalChanged();
  }
}

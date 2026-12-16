import 'dart:io';
import 'dart:typed_data';
import 'dart:ui';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/theme/aio_theme.dart';
import 'package:aio/core/theme/frame_pacer.dart';
import 'package:aio/core/theme/window_chrome.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/core/widgets/desktop_edge_turn_arrows.dart';
import 'package:aio/core/widgets/stable_safe_area.dart';
import 'package:aio/core/widgets/windows_title_bar.dart';
import 'package:aio/features/comic/comic_detail_page.dart';
import 'package:aio/features/comic/comic_image_header.dart';
import 'package:aio/features/comic/comic_reader_page.dart';
import 'package:aio/features/comic/comic_tab.dart';
import 'package:aio/features/music/audio_spectrum_visualizer.dart';
import 'package:aio/features/music/cover_ambient_color.dart';
import 'package:aio/features/music/floating_lyrics_service.dart';
import 'package:aio/features/music/mini_player_bar.dart';
import 'package:aio/features/music/music_controller.dart';
import 'package:aio/features/music/music_playlist_dialogs.dart';
import 'package:aio/features/music/reader_music_strip.dart';
import 'package:aio/features/novel/novel_detail_page.dart';
import 'package:aio/features/novel/novel_reader_page.dart';
import 'package:aio/features/novel/novel_tab.dart';
import 'package:aio/features/sync/drop_thumb_cache.dart';
import 'package:aio/features/sync/sync_controller.dart';
import 'package:aio/features/sync/sync_queue_sheet.dart';
import 'package:aio/features/sync/sync_ring_button.dart';
import 'package:aio/features/update/update_banner.dart';
import 'package:aio/features/update/update_controller.dart';
import 'package:aio/features/vault/vault_ui.dart';
import 'package:aio/src/rust/api/models.dart';
import 'package:aio/src/rust/api/sync.dart';

void main() {
  test('GlobalSettings defaults match AiO design spec and exclude device-only keys', () {
    const settings = GlobalSettings();
    final json = settings.toJson();
    expect(settings.comicDefaultMode, 'webtoon');
    expect(settings.novelPageMode, 'scroll');
    expect(settings.novelFirstLineIndent, true);
    expect(settings.novelShowStatusBar, true);
    expect(settings.novelParagraphSpacing, 0.72);
    expect(settings.syncDeleteEnabled, true);
    expect(settings.useLocalTrash, true);
    expect(json.containsKey('desktopDropBehavior'), false);
    expect(json.containsKey('novelVolumeKeyTurn'), false);
  });

  test('DeviceSettings holds local-only platform options and defaults to 100% offline', () {
    const dev = DeviceSettings();
    expect(dev.syncNovels, true);
    expect(dev.syncComics, true);
    expect(dev.syncMusic, true);
    expect(dev.desktopDropBehavior, 'ask');
    expect(dev.novelVolumeKeyTurn, true);
    expect(dev.startupTab, 'last');
    expect(dev.lastTabIndex, 0);
    expect(dev.keepScreenAwakeInReader, true);
    expect(dev.syncEnabled, false);
    expect(dev.syncServerUrl, '');
    expect(dev.syncRelayUrl, '');
    expect(dev.familyKey, '');
    expect(dev.hasCloudConfig, false);
  });

  test('Global sync bundle merges progress without touching local DeviceSettings', () async {
    final pc = AioAppState();
    pc.device = const DeviceSettings(
      deviceId: 'win_aaa',
      deviceName: 'Windows PC',
      desktopDropBehavior: 'move',
      syncComics: false,
    );
    await pc.updateGlobal(pc.global.copyWith(novelFontSize: 20.5));
    await pc.saveNovelProgress(
      'nvl_1',
      chapterIndex: 5,
      scrollRatio: 0.4,
      charOffset: 1200,
      totalChapters: 20,
    );

    final bundle = pc.exportGlobalSyncBundleJson();
    expect(bundle.contains('desktopDropBehavior'), false);
    expect(bundle.contains('win_aaa'), false);

    final phone = AioAppState();
    phone.device = const DeviceSettings(
      deviceId: 'and_bbb',
      deviceName: 'Android Phone',
      desktopDropBehavior: 'ask',
      syncComics: true,
    );
    await phone.mergeRemoteGlobalSyncBundleJson(bundle, 3);

    expect(phone.global.novelFontSize, 20.5);
    expect(phone.novelProgress['nvl_1']?.chapterIndex, 5);
    expect(phone.device.deviceId, 'and_bbb');
    expect(phone.device.desktopDropBehavior, 'ask');
    expect(phone.device.syncComics, true);
    expect(phone.device.lastAppliedStateRevision, 3);
  });

  testWidgets('SyncRingButton renders all cloud and bidirectional transfer states cleanly',
      (tester) async {
    final appState = AioAppState();
    final sync = SyncController(appState);

    Future<void> pumpDial() async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: SyncRingButton(
                appState: appState,
                sync: sync,
                onTap: () {},
                size: 42,
              ),
            ),
          ),
        ),
      );
    }

    // 1. No cloud (gray dot)
    await pumpDial();
    expect(find.byType(SyncRingButton), findsOneWidget);

    // 2. Cloud enabled, disconnected (red dot + reconnecting arc)
    appState.device = appState.device.copyWith(
      syncEnabled: true,
      syncServerUrl: 'http://127.0.0.1:18443',
      syncRelayUrl: 'http://127.0.0.1:18444',
      familyKey: 'testkey',
    );
    sync.status = SyncStatusSnapshot(
      running: true,
      phase: 'connecting',
      wsConnected: false,
      nodeId: '',
      irohSecretKeyHex: '',
      lastSyncMs: 0,
      devices: const [],
      pendingOfflineItems: const [],
      transferTasks: const [],
      dropItems: const [],
      latestIncomingDropSeq: BigInt.zero,
      libraryChangedSeq: BigInt.zero,
      remoteStateRevision: BigInt.zero,
      activeDownloadCount: 0,
      activeUploadCount: 0,
      downloadDoneBytes: BigInt.zero,
      downloadTotalBytes: BigInt.zero,
      downloadRouteKind: '',
      uploadDoneBytes: BigInt.zero,
      uploadTotalBytes: BigInt.zero,
      uploadRouteKind: '',
      vaultIncomingSeq: BigInt.zero,
      vaultActiveDownloadCount: 0,
      vaultActiveUploadCount: 0,
      vaultDownloadDoneBytes: BigInt.zero,
      vaultDownloadTotalBytes: BigInt.zero,
      vaultUploadDoneBytes: BigInt.zero,
      vaultUploadTotalBytes: BigInt.zero,
    );
    await pumpDial();
    await tester.pump(const Duration(milliseconds: 200));

    // 3. Connected + bidirectional upload (P2P) & download (Relay) with 6 registered devices (5-dot cap)
    sync.status = SyncStatusSnapshot(
      running: true,
      phase: 'syncing',
      wsConnected: true,
      nodeId: 'node_pc',
      irohSecretKeyHex: '',
      lastSyncMs: 1000,
      devices: [
        for (var i = 0; i < 6; i++)
          SyncDeviceInfo(
            deviceId: 'dev_$i',
            name: 'Device $i',
            deviceType: i == 0 ? 'pc' : (i == 1 ? 'tablet' : 'phone'),
            online: i.isEven,
            lastSeenMs: 1000 + i,
            registeredAtMs: 500 + i * 10,
            subscribedCategories: const ['novel', 'comic', 'music'],
            isSelf: i == 0,
          ),
      ],
      pendingOfflineItems: const [],
      transferTasks: const [],
      dropItems: const [],
      latestIncomingDropSeq: BigInt.zero,
      libraryChangedSeq: BigInt.zero,
      remoteStateRevision: BigInt.zero,
      activeDownloadCount: 2,
      activeUploadCount: 1,
      downloadDoneBytes: BigInt.from(400),
      downloadTotalBytes: BigInt.from(1000),
      downloadRouteKind: 'relay',
      uploadDoneBytes: BigInt.from(250),
      uploadTotalBytes: BigInt.from(500),
      uploadRouteKind: 'direct',
      vaultIncomingSeq: BigInt.zero,
      vaultActiveDownloadCount: 0,
      vaultActiveUploadCount: 0,
      vaultDownloadDoneBytes: BigInt.zero,
      vaultDownloadTotalBytes: BigInt.zero,
      vaultUploadDoneBytes: BigInt.zero,
      vaultUploadTotalBytes: BigInt.zero,
    );
    await pumpDial();
    await tester.pump(const Duration(milliseconds: 350));

    // Cleanly transition back to idle green dot (animation stops cleanly)
    sync.status = SyncStatusSnapshot(
      running: true,
      phase: 'idle',
      wsConnected: true,
      nodeId: 'node_pc',
      irohSecretKeyHex: '',
      lastSyncMs: 2000,
      devices: sync.status.devices,
      pendingOfflineItems: const [],
      transferTasks: const [],
      dropItems: const [],
      latestIncomingDropSeq: BigInt.zero,
      libraryChangedSeq: BigInt.zero,
      remoteStateRevision: BigInt.zero,
      activeDownloadCount: 0,
      activeUploadCount: 0,
      downloadDoneBytes: BigInt.zero,
      downloadTotalBytes: BigInt.zero,
      downloadRouteKind: '',
      uploadDoneBytes: BigInt.zero,
      uploadTotalBytes: BigInt.zero,
      uploadRouteKind: '',
      vaultIncomingSeq: BigInt.zero,
      vaultActiveDownloadCount: 0,
      vaultActiveUploadCount: 0,
      vaultDownloadDoneBytes: BigInt.zero,
      vaultDownloadTotalBytes: BigInt.zero,
      vaultUploadDoneBytes: BigInt.zero,
      vaultUploadTotalBytes: BigInt.zero,
    );
    await pumpDial();
    await tester.pumpAndSettle();

    sync.dispose();
  });

  test('Auto device naming detects defaults and preserves custom names', () {
    expect(DeviceSettings.isAutoGeneratedName('Windows PC'), true);
    expect(DeviceSettings.isAutoGeneratedName('Android Device'), true);
    expect(DeviceSettings.isAutoGeneratedName('平板 2'), true);
    expect(DeviceSettings.isAutoGeneratedName('书房主机'), false);
    expect(DeviceSettings.defaultAutoNameForType('pc', index: 1), '电脑 1');
    expect(DeviceSettings.defaultAutoNameForType('phone', index: 1), '手机 1');
    expect(DeviceSettings.defaultAutoNameForType('tablet', index: 2), '平板 2');

    final custom = DeviceSettings.fromJson({
      'deviceId': 'and_123',
      'deviceName': '我的主力机',
      'deviceType': 'phone',
    });
    expect(custom.deviceName, '我的主力机');
    expect(custom.deviceNameCustomized, true);

    final legacy = DeviceSettings.fromJson({
      'deviceId': 'and_456',
      'deviceName': 'Android Device',
      'deviceType': 'tablet',
    });
    expect(legacy.deviceName, '平板 1');
    expect(legacy.deviceNameCustomized, false);
  });

  test('NovelBookmark custom name & GlobalSettings v16 novel defaults work cleanly', () {
    final bm = NovelBookmark.fromJson({
      'id': 'bm_1',
      'name': '灯塔名句',
      'chapterIndex': 2,
      'chapterTitle': '第三章 琥珀色的磁暴',
      'snippet': '只要光还在，就永远有人能找到回家的路。',
      'scrollRatio': 0.45,
      'createdAtMs': 1000,
    });
    expect(bm.displayName, '灯塔名句');
    expect(bm.copyWith(name: '').displayName, '第三章 琥珀色的磁暴');

    final migrated = GlobalSettings.fromJson({'novelPageMode': 'paged'});
    expect(migrated.novelPageMode, 'slide');
    expect(migrated.novelEyeCare, false);
    expect(migrated.novelAutoScrollSpeed, 42.0);
  });

  testWidgets('AioToast shows floating bottom-center card, replaces cleanly, and auto-dismisses',
      (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: ElevatedButton(
                onPressed: () => AioToast.show(
                  context,
                  '已复制配对码',
                  tone: AioToastTone.success,
                  duration: const Duration(milliseconds: 500),
                ),
                child: const Text('Trigger'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Trigger'));
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('已复制配对码'), findsOneWidget);

    // Wait for auto-dismiss + reverse animation
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pumpAndSettle();
    expect(find.text('已复制配对码'), findsNothing);
  });

  test('SyncRingDialGeometry keeps edge-to-edge clear gap identical for dots and arc ends', () {
    for (final dialSize in [36.0, 42.0]) {
      final stroke = dialSize >= 40 ? 2.4 : 2.15;
      final radius = (dialSize / 2) - stroke - 0.8;
      for (var count = 1; count <= 5; count++) {
        final g = SyncRingDialGeometry.compute(
          dotCount: count,
          radius: radius,
          dialSize: dialSize,
          strokeWidth: stroke,
        );
        final dotToDotClear = g.dotStepDeg - 2 * g.dotHalfDeg;
        final leftDotToArcCenter = (g.firstDotDeg + 360.0) - g.arcStartDeg;
        final leftDotToArcClear = leftDotToArcCenter - g.dotHalfDeg - g.capHalfDeg;
        final lastDotDeg = g.firstDotDeg + (count - 1) * g.dotStepDeg;
        final arcEndDeg = g.arcStartDeg - g.arcSweepMagnitudeDeg;
        final rightDotToArcCenter = arcEndDeg - lastDotDeg;
        final rightDotToArcClear = rightDotToArcCenter - g.dotHalfDeg - g.capHalfDeg;
        final splitArcClear = g.arcSplitGapDeg - 2 * g.capHalfDeg;

        expect(dotToDotClear, closeTo(g.clearGapDeg, 1e-6));
        expect(leftDotToArcClear, closeTo(g.clearGapDeg, 1e-6));
        expect(rightDotToArcClear, closeTo(g.clearGapDeg, 1e-6));
        expect(splitArcClear, closeTo(g.clearGapDeg, 1e-6));
      }
    }
  });

  testWidgets('AioFadeThroughPageTransitionsBuilder never overlaps outgoing and incoming routes',
      (tester) async {
    final navKey = GlobalKey<NavigatorState>();
    const builder = AioFadeThroughPageTransitionsBuilder();

    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navKey,
        theme: ThemeData(
          pageTransitionsTheme: const PageTransitionsTheme(
            builders: {
              TargetPlatform.windows: builder,
              TargetPlatform.android: builder,
              TargetPlatform.linux: builder,
              TargetPlatform.macOS: builder,
            },
          ),
        ),
        home: const Scaffold(body: Center(child: Text('PAGE_A'))),
      ),
    );

    double effectiveOpacity(String label) {
      final finder = find.text(label);
      if (finder.evaluate().isEmpty) return 0.0;
      var op = 1.0;
      for (final ancestor in tester.widgetList<FadeTransition>(
        find.ancestor(of: finder, matching: find.byType(FadeTransition)),
      )) {
        op *= ancestor.opacity.value;
      }
      return op;
    }

    // Push PAGE_B and sample every 15ms: at NO point may both pages be visible simultaneously
    navKey.currentState!.push(
      MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Center(child: Text('PAGE_B'))),
      ),
    );
    await tester.pump();
    for (var ms = 0; ms <= 240; ms += 15) {
      final opA = effectiveOpacity('PAGE_A');
      final opB = effectiveOpacity('PAGE_B');
      expect(opA > 0.001 && opB > 0.001, isFalse,
          reason: 'Push overlap at ${ms}ms: opA=$opA opB=$opB');
      await tester.pump(const Duration(milliseconds: 15));
    }
    await tester.pumpAndSettle();
    expect(effectiveOpacity('PAGE_B'), closeTo(1.0, 1e-6));

    // Pop back to PAGE_A and sample every 15ms: strictly zero overlap on reverse too
    navKey.currentState!.pop();
    await tester.pump();
    for (var ms = 0; ms <= 240; ms += 15) {
      final opA = effectiveOpacity('PAGE_A');
      final opB = effectiveOpacity('PAGE_B');
      expect(opA > 0.001 && opB > 0.001, isFalse,
          reason: 'Pop overlap at ${ms}ms: opA=$opA opB=$opB');
      await tester.pump(const Duration(milliseconds: 15));
    }
    await tester.pumpAndSettle();
    expect(effectiveOpacity('PAGE_A'), closeTo(1.0, 1e-6));
  });

  testWidgets('StableSystemInsetsScope preserves top/bottom bar reservation during immersive mode',
      (tester) async {
    StableSystemInsetsCache.instance.resetForTest();
    EdgeInsets? observedPadding;
    EdgeInsets? observedViewPadding;

    Widget buildHarness({
      required EdgeInsets padding,
      required EdgeInsets viewPadding,
      EdgeInsets viewInsets = EdgeInsets.zero,
      required bool immersive,
    }) {
      return MediaQuery(
        data: MediaQueryData(
          size: const Size(400, 860),
          padding: padding,
          viewPadding: viewPadding,
          viewInsets: viewInsets,
        ),
        child: StableSystemInsetsScope(
          forceEnableForTest: true,
          isImmersiveOverrideForTest: immersive,
          child: Builder(
            builder: (ctx) {
              final mq = MediaQuery.of(ctx);
              observedPadding = mq.padding;
              observedViewPadding = mq.viewPadding;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
    }

    // 1. Normal non-immersive state records real status & nav bar heights
    await tester.pumpWidget(
      buildHarness(
        padding: const EdgeInsets.only(top: 36, bottom: 24),
        viewPadding: const EdgeInsets.only(top: 36, bottom: 24),
        immersive: false,
      ),
    );
    expect(observedPadding, const EdgeInsets.only(top: 36, bottom: 24));

    // 2. Reader enters immersive mode -> OS drops live padding to zero, but Home keeps exact 36/24!
    await tester.pumpWidget(
      buildHarness(
        padding: EdgeInsets.zero,
        viewPadding: EdgeInsets.zero,
        immersive: true,
      ),
    );
    expect(observedPadding, const EdgeInsets.only(top: 36, bottom: 24));
    expect(observedViewPadding, const EdgeInsets.only(top: 36, bottom: 24));

    // 3. When software keyboard is open, bottom padding is NOT double-padded, while top stays 36
    await tester.pumpWidget(
      buildHarness(
        padding: const EdgeInsets.only(top: 36, bottom: 0),
        viewPadding: const EdgeInsets.only(top: 36, bottom: 24),
        viewInsets: const EdgeInsets.only(bottom: 300),
        immersive: false,
      ),
    );
    expect(observedPadding, const EdgeInsets.only(top: 36, bottom: 0));
    expect(observedViewPadding, const EdgeInsets.only(top: 36, bottom: 24));

    StableSystemInsetsCache.instance.resetForTest();
  });

  test('NovelCollection CRUD and cross-device sync bundle preserve custom categories', () async {
    final pc = AioAppState();
    final col = await pc.createNovelCollection('科幻精选');
    await pc.setBooksForNovelCollection(col.id, {'nvl_1', 'nvl_2'});
    expect(pc.collectionIdsForNovel('nvl_1'), {col.id});
    await pc.renameNovelCollection(col.id, '硬核科幻');
    expect(pc.novelCollections.first.name, '硬核科幻');

    final bundle = pc.exportGlobalSyncBundleJson();
    final phone = AioAppState();
    await phone.mergeRemoteGlobalSyncBundleJson(bundle, 5);
    expect(phone.novelCollections.length, 1);
    expect(phone.novelCollections.first.name, '硬核科幻');
    expect(phone.collectionIdsForNovel('nvl_2'), {col.id});

    await phone.setNovelCollectionsForBook('nvl_2', {});
    expect(phone.collectionIdsForNovel('nvl_2'), isEmpty);
    await phone.deleteNovelCollection(col.id);
    expect(phone.novelCollections, isEmpty);
  });

  test('ComicCollection, per-series hints/overrides, and multi-chapter progress sync cleanly', () async {
    final series = ComicSeries(
      id: 'cms_1',
      title: '星环快车',
      author: '林澈',
      description: '测试漫画',
      tags: const ['科幻', '日漫'],
      mangaRtlHint: true,
      webtoonHint: false,
      folder: '',
      relPath: 'Comics/星环快车',
      coverVolumePath: '/tmp/cover.png',
      coverVolumeKind: 'file',
      totalPagesHint: 14,
      modifiedMs: 1000,
      volumes: [
        ComicVolume(
          id: 'v1',
          title: '第1话',
          relPath: 'Comics/星环快车/001.cbz',
          absPath: '/tmp/001.cbz',
          kind: 'cbz',
          pageCount: 5,
          sizeBytes: BigInt.from(100),
          modifiedMs: 1000,
          numberSort: 1.0,
        ),
        ComicVolume(
          id: 'v2',
          title: '第2话',
          relPath: 'Comics/星环快车/002.cbz',
          absPath: '/tmp/002.cbz',
          kind: 'cbz',
          pageCount: 5,
          sizeBytes: BigInt.from(100),
          modifiedMs: 1000,
          numberSort: 2.0,
        ),
      ],
    );

    final pc = AioAppState();
    // ComicInfo.xml <Manga>YesAndRightToLeft</Manga> auto-hints RTL when no manual override exists
    expect(pc.effectiveComicRtl(series), true);
    expect(pc.effectiveComicModeForSeries(series), 'webtoon');
    expect(pc.effectiveComicCoverOffset(series.id), true);

    await pc.setComicModeOverride(series.id, 'double');
    await pc.setComicRtlOverride(series.id, false);
    await pc.setComicCoverOffsetOverride(series.id, false);
    final col = await pc.createComicCollection('连载追更');
    await pc.setSeriesForComicCollection(col.id, {series.id});

    final bundle = pc.exportGlobalSyncBundleJson();
    final tablet = AioAppState();
    await tablet.mergeRemoteGlobalSyncBundleJson(bundle, 7);

    expect(tablet.effectiveComicModeForSeries(series), 'double');
    expect(tablet.effectiveComicRtl(series), false);
    expect(tablet.effectiveComicCoverOffset(series.id), false);
    expect(tablet.comicCollections.length, 1);
    expect(tablet.collectionIdsForComic(series.id), {col.id});

    // Multi-chapter progress: chapter 2 page index 2 (3rd page of 5) => (5 + 3) / 10 = 0.8
    const prog = ComicProgress(
      volumeId: 'v2',
      pageIndex: 2,
      totalPages: 5,
      updatedAtMs: 2000,
    );
    expect(computeComicSeriesProgress(series, prog), closeTo(0.8, 1e-6));
  });

  test('decodeComicImageHeaderSize parses PNG, JPEG, WebP VP8X/VP8L, and GIF dimensions', () {
    // PNG 1800x1280
    final png = Uint8List(24)
      ..setAll(0, [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
      ..[18] = (1800 >> 8) & 0xFF
      ..[19] = 1800 & 0xFF
      ..[22] = (1280 >> 8) & 0xFF
      ..[23] = 1280 & 0xFF;
    expect(decodeComicImageHeaderSize(png), const Size(1800, 1280));

    // GIF89a 900x1200
    final gif = Uint8List.fromList([
      0x47, 0x49, 0x46, 0x38, 0x39, 0x61,
      900 & 0xFF, (900 >> 8) & 0xFF,
      1200 & 0xFF, (1200 >> 8) & 0xFF,
    ]);
    expect(decodeComicImageHeaderSize(gif), const Size(900, 1200));

    // WebP VP8X 1600x900 (width-1=1599, height-1=899)
    final webpX = Uint8List(30);
    webpX.setAll(0, 'RIFF'.codeUnits);
    webpX.setAll(8, 'WEBPVP8X'.codeUnits);
    webpX[24] = 1599 & 0xFF;
    webpX[25] = (1599 >> 8) & 0xFF;
    webpX[26] = (1599 >> 16) & 0xFF;
    webpX[27] = 899 & 0xFF;
    webpX[28] = (899 >> 8) & 0xFF;
    webpX[29] = (899 >> 16) & 0xFF;
    expect(decodeComicImageHeaderSize(webpX), const Size(1600, 900));

    // JPEG SOF0 800x1150
    final jpeg = Uint8List.fromList([
      0xFF, 0xD8,
      0xFF, 0xC0, 0x00, 0x0B, 0x08,
      (1150 >> 8) & 0xFF, 1150 & 0xFF,
      (800 >> 8) & 0xFF, 800 & 0xFF,
      0x03, 0x01, 0x11, 0x00,
    ]);
    expect(decodeComicImageHeaderSize(jpeg), const Size(800, 1150));

    // BMP BITMAPINFOHEADER 765x2185 (bottom-up positive height)
    final bmp24 = Uint8List(54);
    bmp24[0] = 0x42; // 'B'
    bmp24[1] = 0x4D; // 'M'
    final bmpBd = ByteData.sublistView(bmp24);
    bmpBd.setUint32(14, 40, Endian.little);
    bmpBd.setInt32(18, 765, Endian.little);
    bmpBd.setInt32(22, 2185, Endian.little);
    expect(decodeComicImageHeaderSize(bmp24), const Size(765, 2185));

    // BMP BITMAPV4HEADER 1100x1540 (top-down negative height)
    final bmp32 = Uint8List(122);
    bmp32[0] = 0x42;
    bmp32[1] = 0x4D;
    final bmp32Bd = ByteData.sublistView(bmp32);
    bmp32Bd.setUint32(14, 108, Endian.little);
    bmp32Bd.setInt32(18, 1100, Endian.little);
    bmp32Bd.setInt32(22, -1540, Endian.little);
    expect(decodeComicImageHeaderSize(bmp32), const Size(1100, 1540));

    expect(decodeComicImageHeaderSize(Uint8List.fromList([1, 2, 3])), isNull);
  });

  test('MusicDisplayMeta, CoverAmbientColor, and playlist reorder/sync work cleanly', () async {
    final hiResFlac = MusicTrack(
      id: 'trk_1',
      relPath: 'Music/Viva La Vida - Coldplay.flac',
      absPath: '/tmp/Viva La Vida - Coldplay.flac',
      folder: '',
      title: 'Viva La Vida',
      artist: 'Coldplay',
      album: '默认专辑',
      trackNumber: null,
      durationMs: BigInt.from(242000),
      sizeBytes: BigInt.from(140 * 1024 * 1024),
      modifiedMs: 1000,
      hasEmbeddedCover: true,
      folderCoverPath: null,
      lrcPath: null,
      format: 'flac',
      sampleRate: 96000,
      bitDepth: 24,
      bitrateKbps: 2840,
      channels: 2,
    );
    expect(MusicDisplayMeta.trackSubtitle(hiResFlac), 'Coldplay');
    expect(MusicDisplayMeta.isHiRes(hiResFlac), true);
    expect(MusicDisplayMeta.compactFormatTag(hiResFlac), 'Hi-Res');
    expect(MusicDisplayMeta.detailedQualityPill(hiResFlac), 'FLAC · 24bit/96kHz');

    // Ambient color extraction from RGBA buffer (predominantly deep cobalt blue)
    final rgba = Uint8List(4 * 16);
    for (int i = 0; i < 16; i++) {
      rgba[i * 4 + 0] = 30;
      rgba[i * 4 + 1] = 110;
      rgba[i * 4 + 2] = 220;
      rgba[i * 4 + 3] = 255;
    }
    final seed = CoverAmbientColor.extractFromRgba(rgba);
    expect(seed, isNotNull);
    expect(seed!.b > seed.r, true);

    // Playlist batch assignment, reordering, and cloud sync
    final pc = AioAppState();
    final pl = await pc.createPlaylist('深夜循环');
    await pc.setTracksForPlaylist(pl.id, ['trk_1', 'trk_2', 'trk_3']);
    await pc.reorderPlaylistTrack(pl.id, 0, 2);
    expect(pc.playlists.first.trackIds, ['trk_2', 'trk_3', 'trk_1']);

    final bundle = pc.exportGlobalSyncBundleJson();
    final phone = AioAppState();
    await phone.mergeRemoteGlobalSyncBundleJson(bundle, 9);
    expect(phone.playlists.first.trackIds, ['trk_2', 'trk_3', 'trk_1']);

    // Queue restore & reorder on MusicController
    final ctrl = MusicController();
    final t2 = MusicTrack(
      id: 'trk_2',
      relPath: 'Music/B.mp3',
      absPath: '/tmp/B.mp3',
      folder: '',
      title: 'B',
      artist: 'Artist B',
      album: 'Album B',
      durationMs: BigInt.from(180000),
      sizeBytes: BigInt.from(5000000),
      modifiedMs: 1000,
      hasEmbeddedCover: false,
      format: 'mp3',
      bitrateKbps: 320,
    );
    ctrl.restoreSession(
      libraryTracks: [hiResFlac, t2],
      playModeKey: 'shuffle',
      volume: 0.75,
      lastTrackId: 'trk_2',
      queueIds: ['trk_1', 'trk_2'],
      positionMs: 42000,
    );
    expect(ctrl.playMode, AioPlayMode.shuffle);
    expect(ctrl.volume, closeTo(0.75, 1e-6));
    expect(ctrl.currentTrack?.id, 'trk_2');
    expect(ctrl.position.inMilliseconds, 42000);
    ctrl.reorderQueue(1, 0);
    expect(ctrl.queue.first.id, 'trk_2');
    expect(ctrl.currentIndex, 0);
    ctrl.setStopAfterCurrentTrack(true);
    expect(ctrl.sleepRemainingLabel, '本曲后停');
    ctrl.dispose();
  });

  testWidgets('v29 Reading × Music linkage: DeviceSettings yield flag, metaRevision & ReaderMusicStrip',
      (tester) async {
    // 1. Android volume-key yield flag defaults to true and serializes cleanly
    final defDev = DeviceSettings.fromJson(const {});
    expect(defDev.musicYieldsVolumeKeys, true);
    final toggled = defDev.copyWith(musicYieldsVolumeKeys: false);
    expect(DeviceSettings.fromJson(toggled.toJson()).musicYieldsVolumeKeys, false);

    // 2. MusicController metaRevision & lyricRevision bump on restore/mode/sleep without position churn
    final appState = AioAppState();
    final ctrl = MusicController();
    final initialMeta = ctrl.metaRevision.value;
    final sampleTrack = MusicTrack(
      id: 'trk_bgm_1',
      relPath: 'Music/NightRain.flac',
      absPath: '/tmp/NightRain.flac',
      folder: '',
      title: 'Night Rain',
      artist: 'Lo-Fi Studio',
      album: '默认专辑',
      durationMs: BigInt.from(210000),
      sizeBytes: BigInt.from(32 * 1024 * 1024),
      modifiedMs: 1000,
      hasEmbeddedCover: false,
      format: 'flac',
      sampleRate: 48000,
      bitDepth: 24,
    );
    ctrl.restoreSession(
      libraryTracks: [sampleTrack],
      playModeKey: 'sequence',
      volume: 0.8,
      lastTrackId: 'trk_bgm_1',
      queueIds: ['trk_bgm_1'],
      positionMs: 0,
    );
    expect(ctrl.metaRevision.value, greaterThan(initialMeta));
    expect(ctrl.isPlayingNotifier.value, false);

    // 3. ReaderMusicStrip renders track title + compact controls cleanly inside a reader Stack
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: Scaffold(
          body: Stack(
            children: [
              ReaderMusicStrip(
                appState: appState,
                music: ctrl,
                visible: true,
                topOffset: 60,
                surfaceColor: const Color(0xFF1A1D24),
                textColor: Colors.white,
                mutedColor: Colors.white60,
                borderColor: Colors.white24,
                accentColor: Colors.blueAccent,
                isDark: true,
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Night Rain'), findsOneWidget);
    expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget);
    expect(find.byIcon(Icons.skip_previous_rounded), findsOneWidget);
    expect(find.byIcon(Icons.skip_next_rounded), findsOneWidget);
    expect(find.byIcon(Icons.queue_music_rounded), findsOneWidget);

    ctrl.dispose();
  });

  test('WindowChrome scoped ownership prevents background shell from reverting FullPlayer title bar', () {
    WindowChrome.resetScopesForTest();

    final darkBase = AioTheme.dark();
    const paperBg = Color(0xFFF6F2E9);
    const greenAmbient = Color(0xFF16382E);
    final novelToken = Object();
    final playerToken = Object();

    // 1. Base shell sets dark theme
    WindowChrome.setBaseFromTheme(darkBase);
    expect(WindowChrome.activeBgColorForTest, darkBase.scaffoldBackgroundColor);

    // 2. FullPlayer opens -> ambient green owns title bar
    WindowChrome.syncScoped(
      playerToken,
      isDark: true,
      bg: greenAmbient,
      text: Colors.white,
      border: greenAmbient,
    );
    expect(WindowChrome.activeBgColorForTest, greenAmbient);

    // 3. Background AioShell rebuild calls setBaseFromTheme -> MUST NOT clobber green!
    WindowChrome.setBaseFromTheme(darkBase);
    expect(WindowChrome.activeBgColorForTest, greenAmbient);

    // 4. Popping FullPlayer restores base dark chrome cleanly
    WindowChrome.popScope(playerToken);
    expect(WindowChrome.activeBgColorForTest, darkBase.scaffoldBackgroundColor);

    // 5. Nested Reader(paper) -> FullPlayer(green) -> pop FullPlayer restores Reader(paper)
    WindowChrome.syncScoped(
      novelToken,
      isDark: false,
      bg: paperBg,
      text: Colors.black,
    );
    expect(WindowChrome.activeBgColorForTest, paperBg);

    WindowChrome.syncScoped(
      playerToken,
      isDark: true,
      bg: greenAmbient,
      text: Colors.white,
    );
    expect(WindowChrome.activeBgColorForTest, greenAmbient);

    // Pop player (e.g. PopScope) -> immediately restores paper; duplicate pop (dispose) is a no-op
    WindowChrome.popScope(playerToken);
    expect(WindowChrome.activeBgColorForTest, paperBg);
    WindowChrome.popScope(playerToken);
    expect(WindowChrome.activeBgColorForTest, paperBg);

    // Pop novel -> back to base dark chrome
    WindowChrome.popScope(novelToken);
    expect(WindowChrome.activeBgColorForTest, darkBase.scaffoldBackgroundColor);

    WindowChrome.resetScopesForTest();
  });

  testWidgets('MiniPlayerBar lyric switcher never overlaps outgoing and incoming lines',
      (tester) async {
    final appState = AioAppState();
    final ctrl = MusicController();
    final t1 = MusicTrack(
      id: 'trk_mini_1',
      relPath: 'Music/A.flac',
      absPath: '/tmp/A.flac',
      folder: '',
      title: 'Track One',
      artist: 'LINE_ALPHA',
      album: '默认专辑',
      durationMs: BigInt.from(180000),
      sizeBytes: BigInt.from(1000000),
      modifiedMs: 1000,
      hasEmbeddedCover: false,
      format: 'flac',
    );
    final t2 = MusicTrack(
      id: 'trk_mini_2',
      relPath: 'Music/B.flac',
      absPath: '/tmp/B.flac',
      folder: '',
      title: 'Track Two',
      artist: 'LINE_BETA',
      album: '默认专辑',
      durationMs: BigInt.from(180000),
      sizeBytes: BigInt.from(1000000),
      modifiedMs: 1000,
      hasEmbeddedCover: false,
      format: 'flac',
    );
    ctrl.restoreSession(
      libraryTracks: [t1, t2],
      playModeKey: 'sequence',
      volume: 1.0,
      lastTrackId: 'trk_mini_1',
      queueIds: ['trk_mini_1', 'trk_mini_2'],
      positionMs: 0,
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: AioTheme.dark(),
        home: Scaffold(
          body: Align(
            alignment: Alignment.bottomCenter,
            child: MiniPlayerBar(appState: appState, music: ctrl),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('LINE_ALPHA'), findsOneWidget);

    double textOpacity(String label) {
      final f = find.text(label);
      if (f.evaluate().isEmpty) return 0.0;
      var op = 1.0;
      for (final ft in tester.widgetList<FadeTransition>(
        find.ancestor(of: f, matching: find.byType(FadeTransition)),
      )) {
        op *= ft.opacity.value;
      }
      return op;
    }

    // Remove first track while paused so subtitle switches from LINE_ALPHA -> LINE_BETA
    await ctrl.removeFromQueueAt(0);
    await tester.pump();
    for (var ms = 0; ms <= 260; ms += 15) {
      final opA = textOpacity('LINE_ALPHA');
      final opB = textOpacity('LINE_BETA');
      expect(opA > 0.001 && opB > 0.001, isFalse,
          reason: 'MiniPlayerBar lyric overlap at ${ms}ms: opA=$opA opB=$opB');
      await tester.pump(const Duration(milliseconds: 15));
    }
    await tester.pumpAndSettle();
    expect(textOpacity('LINE_BETA'), closeTo(1.0, 1e-6));

    ctrl.dispose();
  });

  testWidgets('Real FFT spectrum sampling, GlobalSettings toggle & AudioSpectrumVisualizer render cleanly',
      (tester) async {
    // 1. GlobalSettings.musicSpectrumEnabled defaults to true and syncs across devices
    final gDef = GlobalSettings.fromJson(const {});
    expect(gDef.musicSpectrumEnabled, true);
    final gOff = gDef.copyWith(musicSpectrumEnabled: false);
    expect(GlobalSettings.fromJson(gOff.toJson()).musicSpectrumEnabled, false);

    // 2. Deterministic real-frame resampling across bass / silence / treble frames
    const bands = 24;
    final frames = Uint8List(3 * bands);
    // Frame 0 (0ms): strong bass (bands 0..3 = 255)
    for (var b = 0; b < 4; b++) {
      frames[b] = 255;
    }
    // Frame 1 (50ms): silence (all 0)
    // Frame 2 (100ms): strong treble (bands 20..23 = 255)
    for (var b = 20; b < 24; b++) {
      frames[2 * bands + b] = 255;
    }
    final spec = AudioSpectrumData(
      bands: bands,
      frameMs: 50,
      frameCount: 3,
      frames: frames,
    );

    final at0 = AudioSpectrumVisualizer.sampleRealFrame(spec, 0, 32);
    expect(at0.first, closeTo(1.0, 1e-6));
    expect(at0.last, closeTo(0.0, 1e-6));

    // Midpoint (25ms) smoothly interpolates halfway between Frame 0 and silent Frame 1
    final at25 = AudioSpectrumVisualizer.sampleRealFrame(spec, 25, 32);
    expect(at25.first, closeTo(0.5, 1e-6));

    final at50 = AudioSpectrumVisualizer.sampleRealFrame(spec, 50, 32);
    expect(at50.every((v) => v == 0.0), true);

    final at100 = AudioSpectrumVisualizer.sampleRealFrame(spec, 100, 32);
    expect(at100.first, closeTo(0.0, 1e-6));
    expect(at100.last, closeTo(1.0, 1e-6));

    // 3. AudioSpectrumVisualizer mounts cleanly and stays idle when paused
    final ctrl = MusicController();
    ctrl.setSpectrumForTest(spec);
    await tester.pumpWidget(
      MaterialApp(
        theme: AioTheme.dark(),
        home: Scaffold(
          body: Align(
            alignment: Alignment.bottomCenter,
            child: AudioSpectrumVisualizer(
              music: ctrl,
              barColor: Colors.blueAccent,
              height: 76,
              barPitch: 8.5,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(AudioSpectrumVisualizer), findsOneWidget);
    ctrl.dispose();
  });

  test('Floating lyrics local settings, dual-line alternating mode & karaoke timing work cleanly', () {
    // 1. DeviceSettings floating lyrics defaults & serialization (strictly per-device)
    final def = DeviceSettings.fromJson(const {});
    expect(def.floatingLyricsEnabled, false);
    expect(def.floatingLyricsLocked, false);
    expect(def.floatingLyricsSize, 1);
    expect(def.floatingLyricsDualLine, true);

    final updated = def.copyWith(
      floatingLyricsEnabled: true,
      floatingLyricsLocked: true,
      floatingLyricsSize: 2,
      floatingLyricsDualLine: false,
    );
    final roundtrip = DeviceSettings.fromJson(updated.toJson());
    expect(roundtrip.floatingLyricsEnabled, true);
    expect(roundtrip.floatingLyricsLocked, true);
    expect(roundtrip.floatingLyricsSize, 2);
    expect(roundtrip.floatingLyricsDualLine, false);

    // 2. Bilingual dual-line mode sweeps both original + translation together
    final biLyrics = [
      LrcLine(timeMs: BigInt.from(1000), text: 'First English line\n第一句中文译文'),
      LrcLine(timeMs: BigInt.from(5000), text: 'Second English line\n第二句中文译文'),
    ];
    final bi = FloatingLyricsService.resolveDisplay(
      lyrics: biLyrics,
      activeIndex: 0,
      effectivePosMs: 3000,
      trackDurationMs: 180000,
      fallbackTitle: 'Track',
      fallbackArtist: 'Artist',
      dualLine: true,
    );
    expect(bi.topText, 'First English line');
    expect(bi.bottomText, '第一句中文译文');
    expect(bi.activeSlot, 2);
    expect(bi.staggeredAlign, false);
    expect(bi.durationMs, 4000);
    expect(bi.progress, closeTo(0.5, 1e-6));

    // 3. Monolingual dual-line mode alternates top-left (even) and bottom-right (odd)
    final monoLyrics = [
      LrcLine(timeMs: BigInt.from(1000), text: '第一句歌词'),
      LrcLine(timeMs: BigInt.from(4000), text: '第二句歌词'),
      LrcLine(timeMs: BigInt.from(7000), text: '第三句歌词'),
    ];
    final evenLine = FloatingLyricsService.resolveDisplay(
      lyrics: monoLyrics,
      activeIndex: 0,
      effectivePosMs: 2500,
      trackDurationMs: 180000,
      fallbackTitle: 'Track',
      fallbackArtist: 'Artist',
      dualLine: true,
    );
    expect(evenLine.topText, '第一句歌词');
    expect(evenLine.bottomText, '第二句歌词');
    expect(evenLine.activeSlot, 0);
    expect(evenLine.staggeredAlign, true);
    expect(evenLine.progress, closeTo(0.5, 1e-6));

    final oddLine = FloatingLyricsService.resolveDisplay(
      lyrics: monoLyrics,
      activeIndex: 1,
      effectivePosMs: 4900,
      trackDurationMs: 180000,
      fallbackTitle: 'Track',
      fallbackArtist: 'Artist',
      dualLine: true,
    );
    expect(oddLine.topText, '第三句歌词');
    expect(oddLine.bottomText, '第二句歌词');
    expect(oddLine.activeSlot, 1);
    expect(oddLine.staggeredAlign, true);
    expect(oddLine.progress, closeTo(0.3, 1e-6));

    // 4. Single-line mode hides bottom slot cleanly
    final single = FloatingLyricsService.resolveDisplay(
      lyrics: monoLyrics,
      activeIndex: 1,
      effectivePosMs: 5500,
      trackDurationMs: 180000,
      fallbackTitle: 'Track',
      fallbackArtist: 'Artist',
      dualLine: false,
    );
    expect(single.topText, '第二句歌词');
    expect(single.bottomText, '');
    expect(single.staggeredAlign, false);
    expect(single.progress, closeTo(0.5, 1e-6));

    // 5. Overlay visibility hides ONLY when focused inside FullPlayerPage;
    //    unfocused/backgrounded FullPlayerPage MUST show desktop/floating lyrics!
    expect(
      FloatingLyricsService.shouldShowOverlay(
        enabled: true,
        hasTrack: true,
        isFullPlayerOpen: true,
        appFocused: true,
      ),
      false,
    );
    expect(
      FloatingLyricsService.shouldShowOverlay(
        enabled: true,
        hasTrack: true,
        isFullPlayerOpen: true,
        appFocused: false,
      ),
      true,
    );
    expect(
      FloatingLyricsService.shouldShowOverlay(
        enabled: true,
        hasTrack: true,
        isFullPlayerOpen: false,
        appFocused: true,
      ),
      true,
    );
      expect(
      FloatingLyricsService.shouldShowOverlay(
        enabled: true,
        hasTrack: true,
        isFullPlayerOpen: false,
        appFocused: false,
      ),
      true,
    );
  });

  testWidgets(
      'v40 Interconnect Center (SyncQueueSheet) switches tabs, renders Quick Drop cards, and interactive AioToast triggers action',
      (tester) async {
    final appState = AioAppState();
    appState.device = appState.device.copyWith(
      syncEnabled: true,
      syncServerUrl: 'http://127.0.0.1:18443',
      syncRelayUrl: 'http://127.0.0.1:18444',
      familyKey: 'testkey',
    );
    final sync = SyncController(appState);
    sync.status = SyncStatusSnapshot(
      running: true,
      phase: 'idle',
      wsConnected: true,
      nodeId: 'node_pc',
      irohSecretKeyHex: '',
      lastSyncMs: 1000,
      devices: [
        SyncDeviceInfo(
          deviceId: 'win_1',
          name: '电脑 1',
          deviceType: 'pc',
          online: true,
          lastSeenMs: 1000,
          registeredAtMs: 100,
          subscribedCategories: const ['novel', 'comic', 'music'],
          isSelf: true,
        ),
        SyncDeviceInfo(
          deviceId: 'and_1',
          name: '手机 1',
          deviceType: 'phone',
          online: true,
          lastSeenMs: 1000,
          registeredAtMs: 200,
          subscribedCategories: const ['novel', 'comic', 'music'],
          isSelf: false,
        ),
        SyncDeviceInfo(
          deviceId: 'tab_1',
          name: '平板 1',
          deviceType: 'tablet',
          online: false,
          lastSeenMs: 500,
          registeredAtMs: 300,
          subscribedCategories: const ['novel', 'comic', 'music'],
          isSelf: false,
        ),
      ],
      pendingOfflineItems: const [],
      transferTasks: const [],
      dropItems: [
        DropTransferItem(
          dropId: 'drp_out_1',
          direction: 'outgoing',
          kind: 'file',
          title: '项目方案.docx',
          textContent: null,
          localPath: null,
          fromDeviceId: 'win_1',
          fromDeviceName: '电脑 1',
          targetDeviceIds: const ['tab_1'],
          targetDeviceNames: const ['平板 1'],
          ackedDeviceIds: const [],
          state: 'waiting',
          transferredBytes: BigInt.zero,
          totalBytes: BigInt.from(204800),
          speedBps: BigInt.zero,
          routeKind: '',
          error: null,
          createdAtMs: 2000,
          updatedAtMs: 2000,
        ),
        DropTransferItem(
          dropId: 'drp_in_1',
          direction: 'incoming',
          kind: 'text',
          title: 'https://example.com/aio',
          textContent: 'https://example.com/aio',
          localPath: null,
          fromDeviceId: 'and_1',
          fromDeviceName: '手机 1',
          targetDeviceIds: const ['win_1'],
          targetDeviceNames: const ['电脑 1'],
          ackedDeviceIds: const ['win_1'],
          state: 'completed',
          transferredBytes: BigInt.from(23),
          totalBytes: BigInt.from(23),
          speedBps: BigInt.zero,
          routeKind: 'direct',
          error: null,
          createdAtMs: 1500,
          updatedAtMs: 1500,
        ),
      ],
      latestIncomingDropSeq: BigInt.one,
      libraryChangedSeq: BigInt.zero,
      remoteStateRevision: BigInt.zero,
      activeDownloadCount: 0,
      activeUploadCount: 0,
      downloadDoneBytes: BigInt.zero,
      downloadTotalBytes: BigInt.zero,
      downloadRouteKind: '',
      uploadDoneBytes: BigInt.zero,
      uploadTotalBytes: BigInt.zero,
      uploadRouteKind: '',
      vaultIncomingSeq: BigInt.zero,
      vaultActiveDownloadCount: 0,
      vaultActiveUploadCount: 0,
      vaultDownloadDoneBytes: BigInt.zero,
      vaultDownloadTotalBytes: BigInt.zero,
      vaultUploadDoneBytes: BigInt.zero,
      vaultUploadTotalBytes: BigInt.zero,
    );

    var toastActionTapped = false;

    await tester.pumpWidget(
      MaterialApp(
        theme: AioTheme.dark(),
        home: Scaffold(
          body: Builder(
            builder: (context) => Column(
              children: [
                TextButton(
                  onPressed: () => AioToast.show(
                    context,
                    '收到来自 手机 1 的图片',
                    actionLabel: '查看',
                    onTap: () => toastActionTapped = true,
                    duration: const Duration(seconds: 3),
                  ),
                  child: const Text('FireDropToast'),
                ),
                Expanded(
                  child: SyncQueueSheet(
                    appState: appState,
                    sync: sync,
                    onOpenSettings: () {},
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 1. Default tab is 互传 with target device chips & both drop cards rendered cleanly
    expect(find.text('互联中心'), findsOneWidget);
    expect(find.text('互传'), findsOneWidget);
    expect(find.text('同步'), findsOneWidget);
    expect(find.text('全部设备'), findsOneWidget);
    expect(find.text('手机 1'), findsOneWidget);
    expect(find.text('平板 1'), findsOneWidget);
    expect(find.text('项目方案.docx'), findsOneWidget);
    expect(find.text('https://example.com/aio'), findsOneWidget);
    expect(find.text('P2P'), findsOneWidget);
    expect(find.text('复制'), findsOneWidget);

    // 2. Switch to 同步 tab cleanly
    await tester.tap(find.text('同步'));
    await tester.pumpAndSettle();
    expect(find.text('所有内容均已同步完成'), findsOneWidget);

    // 3. Interactive incoming drop toast invokes callback on tap and dismisses cleanly
    await tester.tap(find.text('FireDropToast'));
    await tester.pump(const Duration(milliseconds: 260));
    expect(find.text('收到来自 手机 1 的图片'), findsOneWidget);
    await tester.tap(find.text('查看'));
    await tester.pumpAndSettle();
    expect(toastActionTapped, isTrue);
    expect(find.text('收到来自 手机 1 的图片'), findsNothing);

    sync.dispose();
  });

  testWidgets('v41 Quick Drop lazy file check marks missing file as 已删除 and DropDeletedStore persists', (tester) async {
    final tmpDir = Directory.systemTemp.createTempSync('aio_drop_del_test_');
    try {
      DropDeletedStore.save(tmpDir.path, {'drp_old'});
      expect(DropDeletedStore.load(tmpDir.path), contains('drp_old'));

      final appState = AioAppState();
      final sync = SyncController(appState);
      final missingPath = '${tmpDir.path}${Platform.pathSeparator}gone_report.pdf';
      sync.status = SyncStatusSnapshot(
        running: true,
        phase: 'idle',
        wsConnected: true,
        nodeId: 'node_pc',
        irohSecretKeyHex: '',
        activeTransfer: null,
        lastError: null,
        warning: null,
        lastSyncMs: 0,
        devices: const [],
        pendingOfflineItems: const [],
        transferTasks: const [],
        dropItems: [
          DropTransferItem(
            dropId: 'drp_missing_1',
            direction: 'incoming',
            kind: 'file',
            title: 'gone_report.pdf',
            textContent: null,
            localPath: missingPath,
            fromDeviceId: 'dev_phone',
            fromDeviceName: '手机 1',
            targetDeviceIds: const ['dev_pc'],
            targetDeviceNames: const ['电脑 1'],
            ackedDeviceIds: const ['dev_pc'],
            state: 'completed',
            transferredBytes: BigInt.from(4096),
            totalBytes: BigInt.from(4096),
            speedBps: BigInt.zero,
            routeKind: 'direct',
            error: null,
            createdAtMs: 1700000000000,
            updatedAtMs: 1700000001000,
          ),
        ],
        latestIncomingDropSeq: BigInt.one,
        libraryChangedSeq: BigInt.zero,
        remoteStateRevision: BigInt.zero,
        remoteStateJson: null,
        activeDownloadCount: 0,
        activeUploadCount: 0,
        downloadDoneBytes: BigInt.zero,
        downloadTotalBytes: BigInt.zero,
        downloadRouteKind: '',
        uploadDoneBytes: BigInt.zero,
        uploadTotalBytes: BigInt.zero,
        uploadRouteKind: '',
        vaultIncomingSeq: BigInt.zero,
        vaultActiveDownloadCount: 0,
        vaultActiveUploadCount: 0,
        vaultDownloadDoneBytes: BigInt.zero,
        vaultDownloadTotalBytes: BigInt.zero,
        vaultUploadDoneBytes: BigInt.zero,
        vaultUploadTotalBytes: BigInt.zero,
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: AioTheme.dark(),
          home: Scaffold(
            body: SyncQueueSheet(
              appState: appState,
              sync: sync,
              onOpenSettings: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Initially renders as normal completed item with 打开 button (no eager stat blocking build)
      expect(find.text('gone_report.pdf'), findsOneWidget);
      expect(find.text('已接收'), findsOneWidget);
      expect(find.text('打开'), findsOneWidget);

      // Tapping 打开 lazily checks disk -> missing -> refreshes badge to 已删除
      await tester.tap(find.text('打开'));
      await tester.pumpAndSettle();
      expect(sync.isDropFileDeleted('drp_missing_1'), isTrue);
      expect(find.text('已删除'), findsOneWidget);
      expect(find.text('原文件已删除（保留记录）'), findsOneWidget);

      // Drain toast auto-dismiss timer cleanly before ending widget test
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      sync.dispose();
    } finally {
      if (tmpDir.existsSync()) {
        tmpDir.deleteSync(recursive: true);
      }
    }
  });

  testWidgets('v42 SyncQueueSheet never falsely displays 等待上线 when peer is online or errored', (tester) async {
    final appState = AioAppState();
    final sync = SyncController(appState);
    sync.status = SyncStatusSnapshot(
      running: true,
      phase: 'idle',
      wsConnected: true,
      nodeId: 'node_phone',
      irohSecretKeyHex: '',
      activeTransfer: null,
      lastError: null,
      warning: null,
      lastSyncMs: 0,
      devices: [
        SyncDeviceInfo(
          deviceId: 'dev_phone',
          name: '手机 1',
          deviceType: 'phone',
          online: true,
          lastSeenMs: 1700000000000,
          registeredAtMs: 1,
          subscribedCategories: const [],
          isSelf: true,
        ),
        SyncDeviceInfo(
          deviceId: 'dev_tablet',
          name: '平板 1',
          deviceType: 'tablet',
          online: true,
          lastSeenMs: 1700000000000,
          registeredAtMs: 2,
          subscribedCategories: const [],
          isSelf: false,
        ),
      ],
      pendingOfflineItems: const [],
      transferTasks: const [],
      dropItems: [
        DropTransferItem(
          dropId: 'drp_retry_1',
          direction: 'incoming',
          kind: 'image',
          title: 'retry_photo.jpg',
          textContent: null,
          localPath: null,
          fromDeviceId: 'dev_tablet',
          fromDeviceName: '平板 1',
          targetDeviceIds: const ['dev_phone'],
          targetDeviceNames: const ['手机 1'],
          ackedDeviceIds: const [],
          state: 'waiting',
          transferredBytes: BigInt.zero,
          totalBytes: BigInt.from(2200000),
          speedBps: BigInt.zero,
          routeKind: '',
          error: '连接对端超时',
          createdAtMs: 1700000000000,
          updatedAtMs: 1700000001000,
        ),
        DropTransferItem(
          dropId: 'drp_online_wait',
          direction: 'incoming',
          kind: 'image',
          title: 'ready_photo.jpg',
          textContent: null,
          localPath: null,
          fromDeviceId: 'dev_tablet',
          fromDeviceName: '平板 1',
          targetDeviceIds: const ['dev_phone'],
          targetDeviceNames: const ['手机 1'],
          ackedDeviceIds: const [],
          state: 'waiting',
          transferredBytes: BigInt.zero,
          totalBytes: BigInt.from(1200000),
          speedBps: BigInt.zero,
          routeKind: '',
          error: null,
          createdAtMs: 1700000000000,
          updatedAtMs: 1700000000500,
        ),
      ],
      latestIncomingDropSeq: BigInt.zero,
      libraryChangedSeq: BigInt.zero,
      remoteStateRevision: BigInt.zero,
      remoteStateJson: null,
      activeDownloadCount: 0,
      activeUploadCount: 0,
      downloadDoneBytes: BigInt.zero,
      downloadTotalBytes: BigInt.zero,
      downloadRouteKind: '',
      uploadDoneBytes: BigInt.zero,
      uploadTotalBytes: BigInt.zero,
      uploadRouteKind: '',
      vaultIncomingSeq: BigInt.zero,
      vaultActiveDownloadCount: 0,
      vaultActiveUploadCount: 0,
      vaultDownloadDoneBytes: BigInt.zero,
      vaultDownloadTotalBytes: BigInt.zero,
      vaultUploadDoneBytes: BigInt.zero,
      vaultUploadTotalBytes: BigInt.zero,
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: AioTheme.dark(),
        home: Scaffold(
          body: SyncQueueSheet(
            appState: appState,
            sync: sync,
            onOpenSettings: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('等待上线'), findsNothing);
    expect(find.text('重试中'), findsOneWidget);
    expect(find.text('连接对端超时 · 将自动重试'), findsOneWidget);
    expect(find.text('准备接收'), findsOneWidget);

    sync.dispose();
  });

  testWidgets('AppUpdateCard renders background auto-download and ready-to-install states cleanly',
      (tester) async {
    final appState = AioAppState();
    final updater = UpdateController(appState);
    updater.currentVersionCode = 42;
    updater.availableUpdate = const AvailableUpdateInfo(
      tagName: 'v1.0.0+43',
      versionName: '1.0.0',
      versionCode: 43,
      notes: '同步安全加固与自动下载更新',
      assetName: 'AiO-Windows-portable.zip',
      sizeBytes: 24 * 1024 * 1024,
      sha256: 'abc',
    );
    updater.phase = UpdatePhase.downloading;
    updater.downloadedBytes = 12 * 1024 * 1024;
    updater.totalBytes = 24 * 1024 * 1024;
    updater.speedBps = 2 * 1024 * 1024;
    updater.statusMessage = '检测到新版本，正在后台自动下载…';

    await tester.pumpWidget(
      MaterialApp(
        theme: AioTheme.dark(),
        home: Scaffold(
          body: AppUpdateCard(updater: updater),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('发现新版本 v1.0.0+43'), findsOneWidget);
    expect(find.text('下载完安装'), findsOneWidget);

    // Transition to readyToInstall -> shows ready label & instant install button
    updater.downloadedFilePath = '/tmp/AiO-Windows-43.zip';
    updater.downloadedVersionCode = 43;
    updater.phase = UpdatePhase.readyToInstall;
    updater.statusMessage = '已自动下载并校验完成，点击立即重启更新';
    updater.notifyListeners();
    await tester.pump();

    expect(find.text('新版本 v1.0.0+43 已就绪'), findsOneWidget);
    expect(
      find.text(Platform.isWindows ? '重启更新' : '立即安装'),
      findsOneWidget,
    );

    updater.dispose();
  });

  testWidgets('WindowsTitleBar hovers cleanly without Overlay ancestor and never gets stuck',
      (tester) async {
    WindowChrome.isFocusedNotifier.value = true;
    WindowChrome.isDarkNotifier.value = true;

    // Mount directly inside Directionality (no Navigator/Overlay ancestor, matching MaterialApp.builder)
    await tester.pumpWidget(
      const Directionality(
        textDirection: TextDirection.ltr,
        child: Align(
          alignment: Alignment.topCenter,
          child: SizedBox(
            width: 800,
            height: 32,
            child: WindowsTitleBar(forceVisibleForTest: true),
          ),
        ),
      ),
    );
    await tester.pump();

    int highlightedCount() {
      return tester
          .widgetList<AnimatedContainer>(find.byType(AnimatedContainer))
          .where((c) {
        final dec = c.decoration;
        return dec is BoxDecoration && dec.color != Colors.transparent;
      }).length;
    }

    expect(highlightedCount(), 0);

    final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await gesture.addPointer(location: Offset.zero);
    addTearDown(gesture.removePointer);

    // Hover Minimize, wait >700ms (previously triggered Tooltip Overlay crash -> grey bar!)
    final minCenter = tester.getCenter(find.bySemanticsLabel('最小化'));
    await gesture.moveTo(minCenter);
    await tester.pump(const Duration(milliseconds: 800));
    expect(tester.takeException(), isNull);
    expect(highlightedCount(), 1);

    // Sweep across Maximize -> Close: strictly mutually exclusive (only 1 lit at a time)
    final maxCenter = tester.getCenter(find.bySemanticsLabel('最大化'));
    await gesture.moveTo(maxCenter);
    await tester.pump(const Duration(milliseconds: 200));
    expect(highlightedCount(), 1);

    final closeCenter = tester.getCenter(find.bySemanticsLabel('关闭'));
    await gesture.moveTo(closeCenter);
    await tester.pump(const Duration(milliseconds: 800));
    expect(tester.takeException(), isNull);
    expect(highlightedCount(), 1);

    // Leave title bar downward -> hover clears completely
    await gesture.moveTo(const Offset(400, 120));
    await tester.pumpAndSettle();
    expect(highlightedCount(), 0);

    // Hover again, then simulate Win32 WM_ACTIVATE WA_INACTIVE -> hover clears immediately
    await gesture.moveTo(closeCenter);
    await tester.pump(const Duration(milliseconds: 120));
    expect(highlightedCount(), 1);
    WindowChrome.isFocusedNotifier.value = false;
    await tester.pumpAndSettle();
    expect(highlightedCount(), 0);

    WindowChrome.isFocusedNotifier.value = true;
  });

  testWidgets('AioFramePacer ref-counts listeners, supports self-removal, and pauses when render-inactive',
      (tester) async {
    AioFramePacer.instance.resetForTest();
    WindowChrome.isRenderActiveNotifier.value = true;

    final ticksA = <int>[];
    final ticksB = <int>[];
    late final AioFrameTickCallback cbA;
    cbA = (ts) {
      ticksA.add(ts);
      // Verify re-entrant self-removal during tick dispatch never throws
      if (ticksA.length == 2) {
        AioFramePacer.instance.removeListener(cbA);
      }
    };
    void cbB(int ts) => ticksB.add(ts);

    expect(AioFramePacer.instance.listenerCountForTest, 0);
    AioFramePacer.instance.addListener(cbA);
    AioFramePacer.instance.addListener(cbB);
    expect(AioFramePacer.instance.listenerCountForTest, 2);

    // Flush async fallback check cleanly
    await tester.pump();

    AioFramePacer.instance.dispatchTickForTest(16667);
    expect(ticksA, [16667]);
    expect(ticksB, [16667]);

    AioFramePacer.instance.dispatchTickForTest(33334);
    expect(ticksA, [16667, 33334]);
    expect(ticksB, [16667, 33334]);
    expect(AioFramePacer.instance.listenerCountForTest, 1);

    // Pausing window render (minimized / hidden in tray) must suppress all ticks
    WindowChrome.isRenderActiveNotifier.value = false;
    AioFramePacer.instance.dispatchTickForTest(50001);
    expect(ticksB, [16667, 33334]);
    expect(AioFramePacer.instance.isFallbackTickerActiveForTest, false);

    // Resuming restores ticking cleanly
    WindowChrome.isRenderActiveNotifier.value = true;
    await tester.pump();
    AioFramePacer.instance.dispatchTickForTest(66668);
    expect(ticksB, [16667, 33334, 66668]);

    AioFramePacer.instance.removeListener(cbB);
    expect(AioFramePacer.instance.listenerCountForTest, 0);
    expect(AioFramePacer.instance.isFallbackTickerActiveForTest, false);

    AioFramePacer.instance.resetForTest();
  });

  testWidgets('AioFramePacer watchdog falls back to Ticker if native runner never delivers ticks',
      (tester) async {
    const channel = MethodChannel('com.aio.media.aio/window_chrome');
    AioFramePacer.instance.resetForTest();
    WindowChrome.isRenderActiveNotifier.value = true;

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'setFramePacerActive') return true;
      return null;
    });
    addTearDown(() {
      AioFramePacer.instance.resetForTest();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    void noop(int _) {}
    AioFramePacer.instance.addListener(noop);
    await tester.pump();

    expect(AioFramePacer.instance.isNativeActiveForTest, isTrue);
    expect(AioFramePacer.instance.isFallbackTickerActiveForTest, isFalse);

    // Advance past the 1200ms watchdog without delivering any native ticks
    await tester.pump(const Duration(milliseconds: 1300));
    expect(AioFramePacer.instance.isNativeActiveForTest, isFalse);
    expect(AioFramePacer.instance.isFallbackTickerActiveForTest, isTrue);

    AioFramePacer.instance.removeListener(noop);
    expect(AioFramePacer.instance.isFallbackTickerActiveForTest, isFalse);
  });

  testWidgets('DesktopEdgeTurnArrows stay hidden until hovered and fire left/right turn callbacks',
      (tester) async {
    var leftTaps = 0;
    var rightTaps = 0;

    await tester.pumpWidget(
      MaterialApp(
        theme: AioTheme.dark(),
        home: Scaffold(
          body: SizedBox(
            width: 800,
            height: 600,
            child: Stack(
              children: [
                const Positioned.fill(child: ColoredBox(color: Colors.black)),
                DesktopEdgeTurnArrows(
                  enabled: true,
                  isDark: true,
                  onLeftTap: () => leftTaps++,
                  onRightTap: () => rightTaps++,
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    List<double> opacities() => tester
        .widgetList<AnimatedOpacity>(find.byType(AnimatedOpacity))
        .map((w) => w.opacity)
        .toList();

    // Initially both edge arrows are invisible (opacity 0.0)
    expect(opacities(), [0.0, 0.0]);

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(400, 300));
    addTearDown(mouse.removePointer);

    // Move to left edge -> left arrow fades in and handles click
    await mouse.moveTo(const Offset(24, 300));
    await tester.pumpAndSettle();
    expect(opacities(), [1.0, 0.0]);
    await tester.tap(find.byIcon(Icons.chevron_left_rounded));
    await tester.pump();
    expect(leftTaps, 1);

    // Move to right edge -> right arrow fades in and handles click
    await mouse.moveTo(const Offset(776, 300));
    await tester.pumpAndSettle();
    expect(opacities(), [0.0, 1.0]);
    await tester.tap(find.byIcon(Icons.chevron_right_rounded));
    await tester.pump();
    expect(rightTaps, 1);
  });

  test('VaultPassphraseParser intercepts only single-line :: commands and never Markdown # or multi-line text', () {
    expect(VaultPassphraseParser.extractUnlockPassphrase('::mySecret123'), 'mySecret123');
    expect(VaultPassphraseParser.extractUnlockPassphrase('  ::pass 42  '), 'pass 42');
    expect(VaultPassphraseParser.extractUnlockPassphrase('::'), isNull);
    expect(VaultPassphraseParser.extractUnlockPassphrase('::   '), isNull);
    expect(VaultPassphraseParser.extractUnlockPassphrase('# Markdown Heading'), isNull);
    expect(VaultPassphraseParser.extractUnlockPassphrase('## Subheading'), isNull);
    expect(VaultPassphraseParser.extractUnlockPassphrase('::line1\nline2'), isNull);
    expect(VaultPassphraseParser.extractUnlockPassphrase('::line1\r\nline2'), isNull);
    expect(VaultPassphraseParser.extractUnlockPassphrase('https://example.com'), isNull);
    expect(VaultPassphraseParser.extractUnlockPassphrase('hello ::world'), isNull);
  });

  test('AioAppState strictly isolates Vault items and progress from Public Library & Global Sync Bundle', () async {
    final state = AioAppState();
    final pubNovel = NovelItem(
      id: 'nvl_public_1',
      relPath: 'Novels/Public.epub',
      absPath: '/lib/Novels/Public.epub',
      folder: '',
      title: 'Public Book',
      author: 'Author A',
      format: 'epub',
      coverPath: null,
      hasEmbeddedCover: false,
      sizeBytes: BigInt.from(1024),
      modifiedMs: 1000,
    );
    final vaultNovel = NovelItem(
      id: 'vnvl_secret_1',
      relPath: 'Vault/Novels/Secret.epub',
      absPath: 'aiov://deadbeef1234',
      folder: '',
      title: 'Secret Book',
      author: 'Author B',
      format: 'epub',
      coverPath: null,
      hasEmbeddedCover: false,
      sizeBytes: BigInt.from(2048),
      modifiedMs: 2000,
    );
    state.library = LibraryScanResult(
      rootPath: '/lib',
      hasSentinel: true,
      tracks: const [],
      novels: [pubNovel],
      comics: const [],
      scannedAtMs: 1000,
    );
    state.vaultLibrary = LibraryScanResult(
      rootPath: '/lib',
      hasSentinel: true,
      tracks: const [],
      novels: [vaultNovel],
      comics: const [],
      scannedAtMs: 2000,
    );

    // Locked -> ONLY Public items visible
    state.isVaultUnlocked = false;
    expect(state.novels.map((n) => n.id).toList(), ['nvl_public_1']);
    await state.saveNovelProgress(
      'nvl_public_1',
      chapterIndex: 2,
      scrollRatio: 0.5,
      charOffset: 100,
      totalChapters: 10,
    );

    // Unlocked -> ONLY Vault items visible; saving progress/favorites must NEVER leak to Global Sync Bundle
    state.isVaultUnlocked = true;
    expect(state.novels.map((n) => n.id).toList(), ['vnvl_secret_1']);
    expect(state.publicNovels.map((n) => n.id).toList(), ['nvl_public_1']);
    expect(state.novelProgress.containsKey('nvl_public_1'), isFalse);

    var globalSyncTriggered = false;
    state.onGlobalStateChanged = () => globalSyncTriggered = true;

    await state.saveNovelProgress(
      'vnvl_secret_1',
      chapterIndex: 5,
      scrollRatio: 0.8,
      charOffset: 400,
      totalChapters: 12,
    );
    await state.toggleFavoriteTrack('vtrk_secret_track');
    expect(globalSyncTriggered, isFalse);
    expect(state.novelProgress['vnvl_secret_1']?.chapterIndex, 5);
    expect(state.isFavoriteTrack('vtrk_secret_track'), isTrue);

    final syncBundle = state.exportGlobalSyncBundleJson();
    expect(syncBundle.contains('nvl_public_1'), isTrue);
    expect(syncBundle.contains('vnvl_secret_1'), isFalse);
    expect(syncBundle.contains('vtrk_secret_track'), isFalse);

    // Switching back to Locked restores public state untouched
    state.isVaultUnlocked = false;
    expect(state.novels.map((n) => n.id).toList(), ['nvl_public_1']);
    expect(state.novelProgress['nvl_public_1']?.chapterIndex, 2);
    expect(state.isFavoriteTrack('vtrk_secret_track'), isFalse);
  });

  testWidgets(
      'v51 SyncRingButton animates silent vault amber transfers, handles all simultaneous normal+vault combos, and hides vault tooltip when locked',
      (tester) async {
    final appState = AioAppState();
    appState.device = appState.device.copyWith(
      syncEnabled: true,
      syncServerUrl: 'http://127.0.0.1:18443',
      syncRelayUrl: 'http://127.0.0.1:18444',
      familyKey: 'testkey',
    );
    final sync = SyncController(appState);

    final devices = [
      SyncDeviceInfo(
        deviceId: 'win_1',
        name: '电脑 1',
        deviceType: 'pc',
        online: true,
        lastSeenMs: 1000,
        registeredAtMs: 100,
        subscribedCategories: const ['novel', 'comic', 'music'],
        isSelf: true,
      ),
      SyncDeviceInfo(
        deviceId: 'tab_1',
        name: '平板 1',
        deviceType: 'tablet',
        online: true,
        lastSeenMs: 1000,
        registeredAtMs: 200,
        subscribedCategories: const ['novel', 'comic', 'music'],
        isSelf: false,
      ),
    ];

    SyncStatusSnapshot makeSnap({
      int normUp = 0,
      int normDn = 0,
      int vaultUp = 0,
      int vaultDn = 0,
    }) {
      return SyncStatusSnapshot(
        running: true,
        phase: 'idle',
        wsConnected: true,
        nodeId: 'node_pc',
        irohSecretKeyHex: '',
        lastSyncMs: 1000,
        devices: devices,
        pendingOfflineItems: const [],
        transferTasks: const [],
        dropItems: const [],
        latestIncomingDropSeq: BigInt.zero,
        libraryChangedSeq: BigInt.zero,
        remoteStateRevision: BigInt.zero,
        activeDownloadCount: normDn,
        activeUploadCount: normUp,
        downloadDoneBytes: BigInt.from(normDn > 0 ? 300 : 0),
        downloadTotalBytes: BigInt.from(normDn > 0 ? 1000 : 0),
        downloadRouteKind: normDn > 0 ? 'direct' : '',
        uploadDoneBytes: BigInt.from(normUp > 0 ? 400 : 0),
        uploadTotalBytes: BigInt.from(normUp > 0 ? 1000 : 0),
        uploadRouteKind: normUp > 0 ? 'relay' : '',
        vaultIncomingSeq: BigInt.zero,
        vaultActiveDownloadCount: vaultDn,
        vaultActiveUploadCount: vaultUp,
        vaultDownloadDoneBytes: BigInt.from(vaultDn > 0 ? 600 : 0),
        vaultDownloadTotalBytes: BigInt.from(vaultDn > 0 ? 1000 : 0),
        vaultUploadDoneBytes: BigInt.from(vaultUp > 0 ? 750 : 0),
        vaultUploadTotalBytes: BigInt.from(vaultUp > 0 ? 1000 : 0),
      );
    }

    Future<void> pumpDial() async {
      await tester.pumpWidget(
        MaterialApp(
          theme: AioTheme.dark(),
          home: Scaffold(
            body: Center(
              child: SyncRingButton(
                appState: appState,
                sync: sync,
                onTap: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 120));
    }

    // 1. Pure silent vault download while LOCKED: animates amber ring, tooltip reveals ZERO vault words
    appState.isVaultUnlocked = false;
    sync.status = makeSnap(vaultDn: 1);
    await pumpDial();
    expect(sync.isVaultDownloading, isTrue);
    expect(sync.isDownloading, isFalse);
    final lockedTooltip =
        tester.widget<Tooltip>(find.byType(Tooltip)).message ?? '';
    expect(lockedTooltip.contains('静默'), isFalse);
    expect(lockedTooltip.contains('隐私'), isFalse);

    // 2. Unlock Vault -> tooltip now shows neutral percentage without leaking any filename
    appState.isVaultUnlocked = true;
    await pumpDial();
    final unlockedTooltip =
        tester.widget<Tooltip>(find.byType(Tooltip)).message ?? '';
    expect(unlockedTooltip.contains('静默下载 60%'), isTrue);

    // 3. Opposite-direction concurrent (normal upload + silent vault download)
    sync.status = makeSnap(normUp: 1, vaultDn: 1);
    await pumpDial();
    final oppTooltip =
        tester.widget<Tooltip>(find.byType(Tooltip)).message ?? '';
    expect(oppTooltip.contains('上传'), isTrue);
    expect(oppTooltip.contains('静默下载 60%'), isTrue);

    // 4. All-4 simultaneous (normal upload + normal download + silent vault upload + silent vault download)
    sync.status = makeSnap(normUp: 1, normDn: 1, vaultUp: 1, vaultDn: 1);
    await pumpDial();
    await tester.pump(const Duration(milliseconds: 220));
    final all4Tooltip =
        tester.widget<Tooltip>(find.byType(Tooltip)).message ?? '';
    expect(all4Tooltip.contains('上传'), isTrue);
    expect(all4Tooltip.contains('下载'), isTrue);
    expect(all4Tooltip.contains('静默上传 75%'), isTrue);
    expect(all4Tooltip.contains('静默下载 60%'), isTrue);

    // 5. Return cleanly to idle -> animations & frame pacer unsubscribe cleanly
    sync.status = makeSnap();
    await pumpDial();
    await tester.pumpAndSettle();
    sync.dispose();
  });

  testWidgets(
      'v52 NovelTab and ComicTab split cover tap (read->reader, unread->detail) vs bottom info tap (always detail)',
      (tester) async {
    final appState = AioAppState();
    final music = MusicController();
    final sync = SyncController(appState);

    final readNovel = NovelItem(
      id: 'nvl_read',
      relPath: 'Novels/read.epub',
      absPath: '/lib/Novels/read.epub',
      folder: '',
      title: '已读图书',
      author: '作者A',
      format: 'epub',
      coverPath: null,
      hasEmbeddedCover: false,
      sizeBytes: BigInt.from(1024),
      modifiedMs: 2000,
    );
    final unreadNovel = NovelItem(
      id: 'nvl_unread',
      relPath: 'Novels/unread.epub',
      absPath: '/lib/Novels/unread.epub',
      folder: '',
      title: '未读图书',
      author: '作者B',
      format: 'epub',
      coverPath: null,
      hasEmbeddedCover: false,
      sizeBytes: BigInt.from(1024),
      modifiedMs: 1000,
    );
    final readComic = ComicSeries(
      id: 'cms_read',
      title: '已读漫画',
      author: '作者C',
      description: '',
      tags: const [],
      mangaRtlHint: false,
      webtoonHint: true,
      folder: '',
      relPath: 'Comics/已读漫画',
      coverVolumePath: '/lib/Comics/已读漫画/001.cbz',
      coverVolumeKind: 'cbz',
      volumes: [
        ComicVolume(
          id: 'vol_1',
          title: '第1话',
          relPath: 'Comics/已读漫画/001.cbz',
          absPath: '/lib/Comics/已读漫画/001.cbz',
          kind: 'cbz',
          pageCount: 20,
          numberSort: 1,
          sizeBytes: BigInt.from(2048),
          modifiedMs: 2000,
        ),
      ],
      totalPagesHint: 20,
      modifiedMs: 2000,
    );
    final unreadComic = ComicSeries(
      id: 'cms_unread',
      title: '未读漫画',
      author: '作者D',
      description: '',
      tags: const [],
      mangaRtlHint: false,
      webtoonHint: true,
      folder: '',
      relPath: 'Comics/未读漫画',
      coverVolumePath: '/lib/Comics/未读漫画/001.cbz',
      coverVolumeKind: 'cbz',
      volumes: [
        ComicVolume(
          id: 'vol_2',
          title: '第1话',
          relPath: 'Comics/未读漫画/001.cbz',
          absPath: '/lib/Comics/未读漫画/001.cbz',
          kind: 'cbz',
          pageCount: 20,
          numberSort: 1,
          sizeBytes: BigInt.from(2048),
          modifiedMs: 1000,
        ),
      ],
      totalPagesHint: 20,
      modifiedMs: 1000,
    );

    appState.library = LibraryScanResult(
      rootPath: '/lib',
      hasSentinel: true,
      tracks: const [],
      novels: [readNovel, unreadNovel],
      comics: [readComic, unreadComic],
      scannedAtMs: 3000,
    );
    await appState.saveNovelProgress(
      'nvl_read',
      chapterIndex: 1,
      scrollRatio: 0.5,
      charOffset: 100,
      totalChapters: 5,
    );
    await appState.saveComicProgress(
      'cms_read',
      volumeId: 'vol_1',
      pageIndex: 3,
      totalPages: 20,
    );

    // 1. NovelTab: bottom info tap on ALREADY-READ book -> NovelDetailPage
    await tester.pumpWidget(
      MaterialApp(
        theme: AioTheme.dark(),
        home: Scaffold(
          body: NovelTab(
            appState: appState,
            music: music,
            sync: sync,
            onOpenSettings: () {},
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 120));

    await tester.tap(find.byKey(const ValueKey('novel_info_nvl_read')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 260));
    expect(find.byType(NovelDetailPage), findsOneWidget);
    Navigator.of(tester.element(find.byType(NovelDetailPage))).pop();
    await tester.pumpAndSettle();

    // Cover tap on ALREADY-READ book -> NovelReaderPage
    await tester.tap(find.byKey(const ValueKey('novel_cover_nvl_read')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 260));
    expect(find.byType(NovelReaderPage), findsOneWidget);
    Navigator.of(tester.element(find.byType(NovelReaderPage))).pop();
    await tester.pumpAndSettle();

    // Cover tap on UNREAD book -> NovelDetailPage
    await tester.tap(find.byKey(const ValueKey('novel_cover_nvl_unread')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 260));
    expect(find.byType(NovelDetailPage), findsOneWidget);
    Navigator.of(tester.element(find.byType(NovelDetailPage))).pop();
    await tester.pumpAndSettle();

    // 2. ComicTab: bottom info tap on ALREADY-READ comic -> ComicDetailPage
    await tester.pumpWidget(
      MaterialApp(
        theme: AioTheme.dark(),
        home: Scaffold(
          body: ComicTab(
            appState: appState,
            music: music,
            sync: sync,
            onOpenSettings: () {},
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 120));

    await tester.tap(find.byKey(const ValueKey('comic_info_cms_read')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 260));
    expect(find.byType(ComicDetailPage), findsOneWidget);
    Navigator.of(tester.element(find.byType(ComicDetailPage))).pop();
    await tester.pumpAndSettle();

    // Cover tap on ALREADY-READ comic -> ComicReaderPage
    await tester.tap(find.byKey(const ValueKey('comic_cover_cms_read')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 260));
    expect(find.byType(ComicReaderPage), findsOneWidget);
    Navigator.of(tester.element(find.byType(ComicReaderPage))).pop();
    await tester.pumpAndSettle();

    // Cover tap on UNREAD comic -> ComicDetailPage
    await tester.tap(find.byKey(const ValueKey('comic_cover_cms_unread')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 260));
    expect(find.byType(ComicDetailPage), findsOneWidget);

    sync.dispose();
    music.dispose();
  });
}

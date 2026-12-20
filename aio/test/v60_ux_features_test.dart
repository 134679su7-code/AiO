import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/utils/chapter_title_formatter.dart';
import 'package:aio/core/widgets/desktop_drop_overlay.dart';

void main() {
  group('Unified strict chapter title formatter', () {
    test('normalizes explicit Chinese, English, and numeric chapter prefixes', () {
      expect(formatUnifiedChapterTitle('第66章'), '66');
      expect(formatUnifiedChapterTitle('第 71 章'), '71');
      expect(formatUnifiedChapterTitle('第六十六章 逃亡'), '66 逃亡');
      expect(formatUnifiedChapterTitle('第66章：逃亡'), '66 逃亡');
      expect(formatUnifiedChapterTitle('第12.5话 特典'), '12.5 特典');
      expect(formatUnifiedChapterTitle('第01話 迷宫干'), '1 迷宫干');
      expect(formatUnifiedChapterTitle('正文 第105章 黎明'), '105 黎明');
      expect(formatUnifiedChapterTitle('Chapter 66: Escape'), '66 Escape');
      expect(formatUnifiedChapterTitle('Ch.12.5 Bonus'), '12.5 Bonus');
      expect(formatUnifiedChapterTitle('EP 03'), '3');
      expect(formatUnifiedChapterTitle('001'), '1');
      expect(formatUnifiedChapterTitle('012.5'), '12.5');
      expect(formatUnifiedChapterTitle('001_迷宫干'), '1 迷宫干');
      expect(formatUnifiedChapterTitle('001 - 第1话 初遇'), '1 初遇');
      expect(formatUnifiedChapterTitle('013 - 第12.5话 特典'), '12.5 特典');
      expect(formatUnifiedChapterTitle('001 人间有神兽，来自九重天。'), '1 人间有神兽，来自九重天。');
      expect(formatUnifiedChapterTitle('051 - 411 百鸟朝凤新年会'), '411 百鸟朝凤新年会');
      expect(formatUnifiedChapterTitle('064 - 424 天庭的召唤'), '424 天庭的召唤');
      expect(formatUnifiedChapterTitle('第二卷 第1章 重逢'), '卷2 · 1 重逢');
    });

    test('preserves unnumbered, special, and normal prose titles verbatim', () {
      expect(formatUnifiedChapterTitle('序章 启航'), '序章 启航');
      expect(formatUnifiedChapterTitle('楔子'), '楔子');
      expect(formatUnifiedChapterTitle('后记'), '后记');
      expect(formatUnifiedChapterTitle('终章 彼岸星港'), '终章 彼岸星港');
      expect(formatUnifiedChapterTitle('番外：婚礼'), '番外：婚礼');
      expect(formatUnifiedChapterTitle('三体世界'), '三体世界');
      expect(formatUnifiedChapterTitle('2077年的雨'), '2077年的雨');
      expect(formatUnifiedChapterTitle('2077 年的雨'), '2077 年的雨');
      expect(formatUnifiedChapterTitle('3 天的约定'), '3 天的约定');
      expect(formatUnifiedChapterTitle('第一印象'), '第一印象');
      expect(formatUnifiedChapterTitle('第一节课'), '第一节课');
      expect(formatUnifiedChapterTitle('1984'), '1984');
    });

    test('supports manual sequential renumbering and next-number continuation', () {
      expect(formatSequentiallyRenumberedTitle(1, '第66章 逃亡'), '1 逃亡');
      expect(formatSequentiallyRenumberedTitle(2, '第 71 章'), '2');
      expect(formatSequentiallyRenumberedTitle(3, '某人的回忆'), '3 某人的回忆');
      expect(formatSequentiallyRenumberedTitle(4, '001 - 第1话 初遇'), '4 初遇');

      expect(nextSequentialChapterNumber(['第66章', '第70章']), '71');
      expect(nextSequentialChapterNumber(['12.5 特典']), '13');
      expect(nextSequentialChapterNumber(['序章', '楔子']), '3');
      expect(nextSequentialChapterNumber(const []), '1');
    });
  });

  group('DesktopDropHost modal drop interceptor stack', () {
    testWidgets('routes native desktop drop to active modal instead of background host',
        (tester) async {
      if (!Platform.isWindows) return;

      final appState = AioAppState();
      var backgroundInterceptCount = 0;
      final modalDrops = <List<String>>[];
      final hoverStates = <bool>[];

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DesktopDropHost(
              appState: appState,
              onInterceptDrop: (_) {
                backgroundInterceptCount++;
                return true;
              },
              child: const Center(child: Text('Shell')),
            ),
          ),
        ),
      );

      final interceptor = DesktopDropModalInterceptor(
        onDrop: (paths) {
          modalDrops.add(paths);
          return true;
        },
        onDraggingChanged: hoverStates.add,
        overlayTitle: '松手添加到 AiO 互传',
      );
      DesktopDropHost.pushModalInterceptor(interceptor);

      const channel = MethodChannel('com.aio.media.aio/desktop_drop');
      const codec = StandardMethodCodec();

      Future<void> dispatchNative(String method, [dynamic args]) async {
        final msg = codec.encodeMethodCall(MethodCall(method, args));
        await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
          channel.name,
          msg,
          (_) {},
        );
        await tester.pump();
      }

      await dispatchNative('dragEnter');
      expect(hoverStates, [true]);
      expect(find.text('松手添加到 AiO 互传'), findsOneWidget);

      await dispatchNative('drop', ['C:\\Temp\\demo.png']);
      expect(hoverStates, [true, false]);
      expect(modalDrops, [
        ['C:\\Temp\\demo.png'],
      ]);
      expect(backgroundInterceptCount, 0);

      // Once modal closes, drops fall back cleanly to background host
      DesktopDropHost.popModalInterceptor(interceptor);
      await dispatchNative('drop', ['C:\\Temp\\novel.txt']);
      expect(backgroundInterceptCount, 1);
      expect(modalDrops.length, 1);
    });
  });

  group('Global Sync bookmark deletion and rename propagation', () {
    test('propagates bookmark rename and deletion across devices without resurrection', () async {
      final devA = AioAppState();
      final devB = AioAppState();

      final bm = NovelBookmark(
        id: 'bm_1',
        name: '初遇',
        chapterIndex: 0,
        chapterTitle: '1 起点',
        snippet: '风铃响了一下',
        scrollRatio: 0.25,
        createdAtMs: 1700000001000,
      );
      await devA.addNovelBookmark('nvl_1', bm);
      await devB.mergeRemoteGlobalSyncBundleJson(devA.exportGlobalSyncBundleJson(), 1);
      expect(devB.novelBookmarks['nvl_1']?.length, 1);
      expect(devB.novelBookmarks['nvl_1']!.first.name, '初遇');

      // Rename on Device A -> propagates to Device B
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await devA.renameNovelBookmark('nvl_1', 'bm_1', '重逢');
      await devB.mergeRemoteGlobalSyncBundleJson(devA.exportGlobalSyncBundleJson(), 2);
      expect(devB.novelBookmarks['nvl_1']!.first.name, '重逢');

      // Delete on Device A -> propagates to Device B and never resurrects when B syncs back
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await devA.removeNovelBookmark('nvl_1', 'bm_1');
      await devB.mergeRemoteGlobalSyncBundleJson(devA.exportGlobalSyncBundleJson(), 3);
      expect(devB.novelBookmarks['nvl_1'] ?? const [], isEmpty);

      await devA.mergeRemoteGlobalSyncBundleJson(devB.exportGlobalSyncBundleJson(), 3);
      expect(devA.novelBookmarks['nvl_1'] ?? const [], isEmpty);
    });
  });
}

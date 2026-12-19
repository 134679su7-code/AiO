import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/features/tools/tools_tab.dart';

void main() {
  group('ToolsTabController drag-drop routing', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('aio_tools_route_test_');
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('routes single .txt and .md files to EPUB organizer', () {
      final ctrl = ToolsTabController();
      addTearDown(ctrl.dispose);

      final txtFile = File('${tempDir.path}${Platform.pathSeparator}novel.txt')
        ..writeAsStringSync('第一章 开端\n内容');
      expect(ctrl.routeDroppedPaths([txtFile.path]), isTrue);
      expect(ctrl.activeTool, ActiveDesktopTool.epub);
      expect(ctrl.pendingEpubPath, txtFile.path);

      final mdFile = File('${tempDir.path}${Platform.pathSeparator}draft.md')
        ..writeAsStringSync('# 第一章\n正文');
      expect(ctrl.routeDroppedPaths([mdFile.path]), isTrue);
      expect(ctrl.activeTool, ActiveDesktopTool.epub);
      expect(ctrl.pendingEpubPath, mdFile.path);
    });

    test('routes comic folders and .7z/.zip/.cbz archives to CBZ organizer', () {
      final ctrl = ToolsTabController();
      addTearDown(ctrl.dispose);

      final comicDir =
          Directory('${tempDir.path}${Platform.pathSeparator}蓝溪测试')
            ..createSync();
      expect(ctrl.routeDroppedPaths([comicDir.path]), isTrue);
      expect(ctrl.activeTool, ActiveDesktopTool.comic);
      expect(ctrl.pendingComicPaths, [comicDir.path]);

      final sevenz = File('${tempDir.path}${Platform.pathSeparator}bundle.7z')
        ..writeAsBytesSync([0x37, 0x7A]);
      expect(ctrl.routeDroppedPaths([sevenz.path]), isTrue);
      expect(ctrl.activeTool, ActiveDesktopTool.comic);
      expect(ctrl.pendingComicPaths, [sevenz.path]);
    });

    test('rejects unsupported file types cleanly', () {
      final ctrl = ToolsTabController();
      addTearDown(ctrl.dispose);

      final mp3 = File('${tempDir.path}${Platform.pathSeparator}song.mp3')
        ..writeAsBytesSync([0x00]);
      expect(ctrl.routeDroppedPaths([mp3.path]), isFalse);
      expect(ctrl.activeTool, ActiveDesktopTool.none);
    });
  });

  testWidgets('ToolsTab renders extensible hub and switches workspaces cleanly', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 820);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final appState = AioAppState();
    final ctrl = ToolsTabController();
    addTearDown(() {
      ctrl.dispose();
      appState.dispose();
    });

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ToolsTab(
            appState: appState,
            controller: ctrl,
          ),
        ),
      ),
    );

    expect(find.text('工具'), findsOneWidget);
    expect(find.text('小说整理 · 转标准 EPUB 3'), findsOneWidget);
    expect(find.text('漫画整理 · 分话 CBZ + ComicInfo'), findsOneWidget);

    // Open EPUB organizer workspace
    await tester.tap(find.text('小说整理 · 转标准 EPUB 3'));
    await tester.pumpAndSettle();
    expect(find.text('小说整理 · EPUB 3'), findsOneWidget);
    expect(find.text('选择 .txt / .md 文件'), findsOneWidget);
    expect(find.text('从剪贴板粘贴文本'), findsOneWidget);
    expect(find.text('新建逐章拼接'), findsOneWidget);

    // Enter chapter-by-chapter paste stitching mode and add a manual chapter
    await tester.tap(find.text('新建逐章拼接'));
    await tester.pumpAndSettle();
    expect(find.text('网页粘贴 / 拼章'), findsOneWidget);
    await tester.tap(find.text('手动输入 / 粘贴'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      ).last,
      '夜风吹过长街。\n路灯亮了起来。',
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加此章'));
    await tester.pumpAndSettle();
    expect(find.text('第 1 章'), findsOneWidget);
    expect(find.text('1 / 1 章'), findsOneWidget);

    // Return to hub
    await tester.tap(find.byTooltip('返回工具箱'));
    await tester.pumpAndSettle();
    expect(find.text('工具'), findsOneWidget);

    // Open Comic CBZ organizer workspace
    await tester.tap(find.text('漫画整理 · 分话 CBZ + ComicInfo'));
    await tester.pumpAndSettle();
    expect(find.text('漫画整理 · CBZ + ComicInfo'), findsOneWidget);
    expect(find.text('选择漫画文件夹'), findsOneWidget);
  });
}

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/theme/aio_theme.dart';
import 'package:aio/core/widgets/media_extra_dialogs.dart';
import 'package:aio/features/comic/comic_detail_page.dart';
import 'package:aio/features/comic/comic_tab.dart';
import 'package:aio/features/music/music_controller.dart';
import 'package:aio/features/novel/novel_toc_sheet.dart';
import 'package:aio/features/sync/sync_controller.dart';
import 'package:aio/src/rust/api/models.dart';

ComicSeries _makeComicSeries({
  String id = 'cms_test_1',
  int volumeCount = 5,
  int pagesPerVolume = 10,
}) {
  return ComicSeries(
    id: id,
    title: '测试漫画',
    author: '测试作者',
    description: '简介内容',
    tags: const ['奇幻'],
    mangaRtlHint: false,
    webtoonHint: true,
    folder: '',
    relPath: 'Comics/TestComic',
    coverVolumePath: 'C:/fake/001.cbz',
    coverVolumeKind: 'cbz',
    totalPagesHint: volumeCount * pagesPerVolume,
    modifiedMs: 1700000000000,
    volumes: List.generate(
      volumeCount,
      (i) => ComicVolume(
        id: 'cmv_${id}_${i + 1}',
        title: '第 ${i + 1} 话',
        relPath: 'Comics/TestComic/${(i + 1).toString().padLeft(3, '0')}.cbz',
        absPath: 'C:/fake/${(i + 1).toString().padLeft(3, '0')}.cbz',
        kind: 'cbz',
        pageCount: pagesPerVolume,
        sizeBytes: BigInt.from(1024 * 100),
        modifiedMs: 1700000000000,
        numberSort: (i + 1).toDouble(),
      ),
    ),
  );
}

List<NovelChapterMeta> _makeChapters(List<String> titles) {
  return List.generate(
    titles.length,
    (i) => NovelChapterMeta(
      index: i,
      title: titles[i],
      charCount: 2000,
    ),
  );
}

void main() {
  group('Media Extras resolution & self-healing', () {
    test('resolveComicExtras preserves natural order & formats 130+8 话', () {
      final series = _makeComicSeries(volumeCount: 138);
      final g1 = ComicExtraGroup(
        id: 'ceg_1',
        name: '婚后番外',
        volumeIds: [
          series.volumes[134].id,
          series.volumes[130].id, // intentionally out-of-order input
          series.volumes[132].id,
          'cmv_deleted_ghost',
        ],
        createdAtMs: 1,
      );
      final g2 = ComicExtraGroup(
        id: 'ceg_2',
        name: '特典',
        volumeIds: [
          series.volumes[131].id,
          series.volumes[133].id,
          series.volumes[135].id,
          series.volumes[136].id,
          series.volumes[137].id,
          series.volumes[130].id, // duplicate across groups -> earliest wins
        ],
        createdAtMs: 2,
      );

      final resolved = resolveComicExtras(series, [g1, g2]);
      expect(resolved.mainCount, 130);
      expect(resolved.extraCount, 8);
      expect(resolved.formatCountLabel(), '130+8 话');
      // Preserves original natural volume order inside extra group
      expect(
        resolved.groupById('ceg_1')!.volumes.map((v) => v.title).toList(),
        ['第 131 话', '第 133 话', '第 135 话'],
      );
      expect(resolved.groupById('ceg_2')!.volumes.length, 5);
    });

    test('resolveNovelExtras self-heals shifted chapter indices via title fingerprint', () {
      final originalChapters = _makeChapters([
        '第一章 开端',
        '第二章 旅途',
        '第三章 终局',
        '番外一 婚后日常',
        '番外二 十年后',
      ]);
      final group = NovelExtraGroup(
        id: 'neg_1',
        name: '婚后番外',
        chapters: [
          NovelChapterRef.fromMeta(originalChapters[3]),
          NovelChapterRef.fromMeta(originalChapters[4]),
        ],
        createdAtMs: 1,
      );

      // Simulate user inserting 2 new main chapters in the middle of the EPUB
      final editedChapters = _makeChapters([
        '序章 楔子',
        '第一章 开端',
        '第二章 旅途',
        '第二章半 支线',
        '第三章 终局',
        '番外一 婚后日常',
        '番外二 十年后',
      ]);

      final resolved = resolveNovelExtras(editedChapters, [group]);
      expect(resolved.mainCount, 5);
      expect(resolved.extraCount, 2);
      expect(resolved.formatCountLabel(), '5+2 章');
      expect(
        resolved.groupById('neg_1')!.chapters.map((c) => c.index).toList(),
        [5, 6],
      );
      expect(
        resolved.groupById('neg_1')!.chapters.map((c) => c.title).toList(),
        ['番外一 婚后日常', '番外二 十年后'],
      );
    });
  });

  group('Progress isolation, snapping, and cross-device sync', () {
    test('computeComicSeriesProgress counts Main volumes only', () {
      final series = _makeComicSeries(volumeCount: 5, pagesPerVolume: 10);
      final extras = [
        ComicExtraGroup(
          id: 'ceg_a',
          name: '番外',
          volumeIds: [series.volumes[3].id, series.volumes[4].id],
          createdAtMs: 1,
        ),
      ];
      // Finished the 3rd volume (last Main volume)
      final prog = ComicProgress(
        volumeId: series.volumes[2].id,
        pageIndex: 9,
        totalPages: 10,
        updatedAtMs: 100,
      );

      // Without extras: 30/50 = 60%
      expect(computeComicSeriesProgress(series, prog), closeTo(0.6, 1e-6));
      // With 2 extras moved out: 30/30 = 100%!
      expect(
        computeComicSeriesProgress(series, prog, extraGroups: extras),
        closeTo(1.0, 1e-6),
      );
    });

    test('Comic extras isolate progress, enforce exclusivity, and snap moved Main pointer', () async {
      final state = AioAppState();
      final series = _makeComicSeries(volumeCount: 5, pagesPerVolume: 10);

      // User is reading volume 4 (index 3) in Main
      await state.saveComicProgress(
        series.id,
        volumeId: series.volumes[3].id,
        pageIndex: 4,
        totalPages: 10,
      );

      // Create extra group and move volumes 4 & 5 into it -> Main pointer snaps to volume 3 end
      final g1 = await state.createComicExtraGroup(
        series.id,
        '番外篇',
        volumeIds: [series.volumes[3].id, series.volumes[4].id],
        series: series,
      );
      expect(state.comicProgress[series.id]?.volumeId, series.volumes[2].id);
      expect(state.comicProgress[series.id]?.pageIndex, 9);

      // Reading inside Extra group does NOT overwrite Main progress
      await state.saveComicExtraProgress(
        series.id,
        g1.id,
        volumeId: series.volumes[4].id,
        pageIndex: 6,
        totalPages: 10,
      );
      expect(state.comicProgress[series.id]?.volumeId, series.volumes[2].id);
      expect(
        state.comicExtraProgressFor(series.id, g1.id)?.volumeId,
        series.volumes[4].id,
      );
      expect(state.comicExtraProgressFor(series.id, g1.id)?.pageIndex, 6);

      // Moving volume 5 to a second Extra group transfers it exclusively from g1 -> g2
      final g2 = await state.createComicExtraGroup(
        series.id,
        '特典',
        volumeIds: [series.volumes[4].id],
        series: series,
      );
      expect(
        state.comicExtraGroupsFor(series.id).firstWhere((g) => g.id == g1.id).volumeIds,
        [series.volumes[3].id],
      );
      expect(
        state.comicExtraGroupsFor(series.id).firstWhere((g) => g.id == g2.id).volumeIds,
        [series.volumes[4].id],
      );
      // Stale extra progress on g1 (which pointed to volume 5) was cleared cleanly
      expect(state.comicExtraProgressFor(series.id, g1.id), isNull);
    });

    test('Novel extras isolate progress, recalculate Main overallProgress, and sync across devices', () async {
      final pc = AioAppState();
      final phone = AioAppState();
      final chapters = _makeChapters([
        '第一章',
        '第二章',
        '第三章',
        '番外一',
        '番外二',
      ]);

      // PC reads Chapter 3 (index 2) to 100% -> before extras it's 3/5 = 60%
      await pc.saveNovelProgress(
        'nvl_1',
        chapterIndex: 2,
        scrollRatio: 1.0,
        charOffset: 1000,
        totalChapters: 5,
      );
      expect(pc.novelProgress['nvl_1']!.overallProgress, closeTo(0.6, 1e-6));

      // PC moves Chapters 4 & 5 into Extra group -> Main progress immediately recalculates to 100%!
      final g = await pc.createNovelExtraGroup(
        'nvl_1',
        '婚后番外',
        chapters: [
          NovelChapterRef.fromMeta(chapters[3]),
          NovelChapterRef.fromMeta(chapters[4]),
        ],
        tocChapters: chapters,
      );
      expect(pc.novelProgress['nvl_1']!.overallProgress, closeTo(1.0, 1e-6));
      expect(pc.novelProgress['nvl_1']!.mainPosition, 2);
      expect(pc.novelProgress['nvl_1']!.mainTotal, 3);

      // Reading Extra group does NOT touch Main progress
      await pc.saveNovelExtraProgress(
        'nvl_1',
        g.id,
        chapterIndex: 4,
        scrollRatio: 0.5,
        charOffset: 500,
        totalChapters: 2,
        scopePosition: 1,
      );
      expect(pc.novelProgress['nvl_1']!.chapterIndex, 2);
      expect(pc.novelExtraProgressFor('nvl_1', g.id)?.chapterIndex, 4);

      // Phone edits a DIFFERENT book offline (`nvl_2`) before syncing
      await phone.createNovelExtraGroup(
        'nvl_2',
        'IF 线',
        chapters: const [NovelChapterRef(index: 10, titleNorm: 'if线')],
      );

      // Sync PC -> Phone: BOTH nvl_1 and nvl_2 extra groups survive cleanly!
      final pcBundle = pc.exportGlobalSyncBundleJson();
      await phone.mergeRemoteGlobalSyncBundleJson(pcBundle, 1);

      expect(phone.novelExtraGroupsFor('nvl_1').length, 1);
      expect(phone.novelExtraGroupsFor('nvl_1').first.name, '婚后番外');
      expect(phone.novelExtraGroupsFor('nvl_2').length, 1);
      expect(phone.novelExtraGroupsFor('nvl_2').first.name, 'IF 线');
      expect(phone.novelExtraProgressFor('nvl_1', g.id)?.chapterIndex, 4);
      expect(phone.novelProgress['nvl_1']!.overallProgress, closeTo(1.0, 1e-6));

      // PC deletes the extra group on nvl_1 -> sync propagates deletion to Phone!
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await pc.deleteNovelExtraGroup('nvl_1', g.id, tocChapters: chapters);
      final pcBundleAfterDelete = pc.exportGlobalSyncBundleJson();
      await phone.mergeRemoteGlobalSyncBundleJson(pcBundleAfterDelete, 2);
      expect(phone.novelExtraGroupsFor('nvl_1'), isEmpty);
    });
  });

  group('UI widget verification (Desktop + Phone Portrait)', () {
    testWidgets('ComicTab shows 3+2 话 badge and Main-only 100% progress', (tester) async {
      final series = _makeComicSeries(volumeCount: 5, pagesPerVolume: 10);
      final appState = AioAppState()
        ..library = LibraryScanResult(
          rootPath: 'C:/fake',
          hasSentinel: true,
          scannedAtMs: 0,
          tracks: const [],
          novels: const [],
          comics: [series],
        );
      await appState.saveComicProgress(
        series.id,
        volumeId: series.volumes[2].id,
        pageIndex: 9,
        totalPages: 10,
      );
      await appState.createComicExtraGroup(
        series.id,
        '番外',
        volumeIds: [series.volumes[3].id, series.volumes[4].id],
        series: series,
      );

      final music = MusicController();
      final sync = SyncController(appState);
      addTearDown(() {
        music.dispose();
        sync.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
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
      await tester.pump();

      expect(find.text('3+2 话'), findsOneWidget);
      expect(find.text('第 3/3 话 · 100%'), findsOneWidget);
    });

    testWidgets('ComicDetailPage renders Main/Extra pills and switches chapters cleanly', (tester) async {
      tester.view.physicalSize = const Size(900, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final series = _makeComicSeries(volumeCount: 5, pagesPerVolume: 10);
      final appState = AioAppState()
        ..library = LibraryScanResult(
          rootPath: 'C:/fake',
          hasSentinel: true,
          scannedAtMs: 0,
          tracks: const [],
          novels: const [],
          comics: [series],
        );
      await appState.createComicExtraGroup(
        series.id,
        '婚后番外',
        volumeIds: [series.volumes[3].id, series.volumes[4].id],
        series: series,
      );

      final music = MusicController();
      addTearDown(music.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: ComicDetailPage(
            series: series,
            appState: appState,
            music: music,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Main tab shows 3 chapters (unified display format: `1`, `2`, `3`); chapters 4 & 5 are moved out of Main
      expect(find.text('3+2 话'), findsOneWidget);
      expect(find.text('正文'), findsOneWidget);
      expect(find.text('婚后番外'), findsOneWidget);
      expect(find.text('1'), findsOneWidget);
      expect(find.text('4'), findsNothing);
      expect(find.text('阅读'), findsOneWidget);

      // Switch to Extra group pill
      await tester.tap(find.text('婚后番外'));
      await tester.pumpAndSettle();

      expect(find.text('4'), findsOneWidget);
      expect(find.text('5'), findsOneWidget);
      expect(find.text('1'), findsNothing);
      expect(find.text('阅读番外'), findsOneWidget);
    });

    testWidgets('Extra picker renders cleanly on narrow phone portrait (390x844) with range selection', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      Set<String>? result;
      final entries = List.generate(
        20,
        (i) => ExtraPickEntry(
          id: 'ch_$i',
          orderNumber: i + 1,
          title: i >= 15 ? '番外 ${i - 14}' : '第 ${i + 1} 章',
          subtitle: '2000 字',
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (ctx) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () async {
                    result = await MediaExtraDialogs.pickExtraEntries(
                      ctx,
                      groupName: '番外集',
                      entries: entries,
                      initialSelectedIds: const {},
                      unitLabel: '章',
                    );
                  },
                  child: const Text('打开'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开'));
      await tester.pumpAndSettle();

      // Open range bar and select chapters 16..20
      await tester.tap(find.text('按范围选'));
      await tester.pumpAndSettle();

      final textFields = find.byType(TextField);
      // 0 = search, 1 = from, 2 = to
      await tester.enterText(textFields.at(1), '16');
      await tester.enterText(textFields.at(2), '20');
      await tester.tap(find.text('勾选'));
      await tester.pumpAndSettle();

      expect(find.text('已选 5 章'), findsOneWidget);

      await tester.tap(find.text('保存分组'));
      await tester.pumpAndSettle();

      expect(result, {'ch_15', 'ch_16', 'ch_17', 'ch_18', 'ch_19'});
    });

    testWidgets('NovelTocSheet switches between Main and Extra scopes cleanly', (tester) async {
      final appState = AioAppState();
      final chapters = _makeChapters([
        '第一章',
        '第二章',
        '第三章',
        'IF 线一',
        'IF 线二',
      ]);
      final g = await appState.createNovelExtraGroup(
        'nvl_toc_1',
        'IF 线',
        chapters: [
          NovelChapterRef.fromMeta(chapters[3]),
          NovelChapterRef.fromMeta(chapters[4]),
        ],
        tocChapters: chapters,
      );

      final novel = NovelItem(
        id: 'nvl_toc_1',
        relPath: 'Novels/book.epub',
        absPath: 'C:/fake/book.epub',
        folder: '',
        title: '测试小说',
        author: '作者',
        format: 'epub',
        hasEmbeddedCover: false,
        sizeBytes: BigInt.from(4096),
        modifiedMs: 1700000000000,
      );
      final toc = NovelTocResult(
        title: '测试小说',
        author: '作者',
        description: '',
        tags: const [],
        totalChars: BigInt.from(10000),
        chapters: chapters,
      );

      int? pickedChapter;
      String? pickedGroupId;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: NovelTocSheet(
              novel: novel,
              toc: toc,
              appState: appState,
              palette: NovelReaderPalette.byId('paper'),
              currentChapterIndex: 0,
              currentChapterProgress: 0.25,
              activeExtraGroupId: null,
              convertText: (s) => s,
              onPickChapter: (_) {},
              onPickScopedChapter: (idx, gid) {
                pickedChapter = idx;
                pickedGroupId = gid;
              },
              onPickBookmark: (_) {},
              onRenameBookmark: (_) async {},
              onPickSearchMatch: ({
                required hits,
                required tappedIndex,
                required query,
                required scope,
              }) {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('目录（3+2）'), findsOneWidget);
      expect(find.text('正文'), findsOneWidget);
      expect(find.text('IF 线'), findsOneWidget);
      expect(find.text('1'), findsOneWidget);
      expect(find.text('IF 线一'), findsNothing);

      // Switch to IF 线 pill and tap IF 线二
      await tester.tap(find.text('IF 线'));
      await tester.pumpAndSettle();
      expect(find.text('IF 线二'), findsOneWidget);

      await tester.tap(find.text('IF 线二'));
      await tester.pumpAndSettle();

      expect(pickedChapter, 4);
      expect(pickedGroupId, g.id);
    });
  });
}

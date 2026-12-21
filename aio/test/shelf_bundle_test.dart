import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/widgets/shelf_bundle_ui.dart';
import 'package:aio/features/comic/comic_tab.dart';
import 'package:aio/features/music/music_controller.dart';
import 'package:aio/features/novel/novel_tab.dart';
import 'package:aio/features/sync/sync_controller.dart';
import 'package:aio/src/rust/api/models.dart';

ComicSeries _makeComic(String id, String title, {String author = '某画师'}) {
  return ComicSeries(
    id: id,
    title: title,
    author: author,
    description: '',
    tags: const [],
    mangaRtlHint: false,
    webtoonHint: true,
    folder: '',
    relPath: 'Comics/$title',
    coverVolumePath: '',
    coverVolumeKind: 'cbz',
    volumes: [
      ComicVolume(
        id: '${id}_v1',
        title: '第 1 话',
        relPath: 'Comics/$title/001.cbz',
        absPath: 'C:/fake/Comics/$title/001.cbz',
        kind: 'cbz',
        pageCount: 6,
        sizeBytes: BigInt.from(10240),
        modifiedMs: 1700000000000,
      ),
    ],
    totalPagesHint: 6,
    modifiedMs: 1700000000000,
  );
}

NovelItem _makeNovel(String id, String title, {String author = '某作者'}) {
  return NovelItem(
    id: id,
    relPath: 'Novels/$title.epub',
    absPath: 'C:/fake/Novels/$title.epub',
    folder: '',
    title: title,
    author: author,
    format: 'epub',
    coverPath: null,
    hasEmbeddedCover: false,
    sizeBytes: BigInt.from(20480),
    modifiedMs: 1700000000000,
  );
}

void main() {
  group('ShelfBundle state model, exclusivity, and cross-device sync', () {
    test('enforces 1-to-many exclusivity, syncs cleanly, and isolates Vault', () async {
      final stateA = AioAppState();
      final b1 = await stateA.createShelfBundle(
        isComic: true,
        name: '某画师短篇集',
        description: '社交平台短漫整理',
        itemIds: ['c1', 'c2', 'c3'],
      );
      expect(stateA.comicBundles.length, 1);
      expect(stateA.bundleForComic('c2')?.id, b1.id);

      // Moving c2 into a second bundle detaches it cleanly from b1
      final b2 = await stateA.createShelfBundle(
        isComic: true,
        name: '精选短篇',
        itemIds: ['c2', 'c4'],
      );
      expect(stateA.bundleForComic('c2')?.id, b2.id);
      expect(
        stateA.shelfBundleById(b1.id, isComic: true)!.itemIds,
        equals(['c1', 'c3']),
      );

      // Cross-device GlobalState sync roundtrip
      final nb1 = await stateA.createShelfBundle(
        isComic: false,
        name: '科幻短篇集',
        itemIds: ['n1', 'n2'],
      );
      final syncJson = stateA.exportGlobalSyncBundleJson();

      final stateB = AioAppState();
      await stateB.mergeRemoteGlobalSyncBundleJson(syncJson, 5);
      expect(stateB.comicBundles.length, 2);
      expect(stateB.bundleForComic('c1')?.name, '某画师短篇集');
      expect(stateB.bundleForComic('c2')?.name, '精选短篇');
      expect(stateB.bundleForNovel('n1')?.id, nb1.id);

      // Dissolving releases items without touching anything else
      await stateB.dissolveShelfBundle(isComic: true, bundleId: b1.id);
      expect(stateB.bundleForComic('c1'), isNull);
      expect(stateB.comicBundles.length, 1);
    });

    test('pickBundleGridSlots produces 9 deterministic randomized slots and responds to seed shuffle', () {
      final members = List.generate(14, (i) => 'item_$i');
      const bundleA = ShelfBundle(
        id: 'cb_test',
        name: '短篇集',
        itemIds: [],
        coverSeed: 42,
        createdAtMs: 1000,
      );
      const bundleB = ShelfBundle(
        id: 'cb_test',
        name: '短篇集',
        itemIds: [],
        coverSeed: 999,
        createdAtMs: 1000,
      );

      final s1 = pickBundleGridSlots(bundleA, members, sessionSalt: 7);
      final s2 = pickBundleGridSlots(bundleA, members, sessionSalt: 7);
      final s3 = pickBundleGridSlots(bundleB, members, sessionSalt: 7);

      expect(s1.length, 9);
      final items1 = s1.map((e) => e.item).whereType<String>().toList();
      final items2 = s2.map((e) => e.item).whereType<String>().toList();
      final items3 = s3.map((e) => e.item).whereType<String>().toList();

      expect(items1.toSet().length, 9);
      expect(items1, equals(items2)); // deterministic within same session & seed
      expect(items1, isNot(equals(items3))); // shuffling coverSeed changes layout

      // Fewer than 9 items still yields 9 slots with exact occupied count
      final smallSlots = pickBundleGridSlots(
        bundleA,
        ['a', 'b', 'c', 'd'],
        sessionSalt: 7,
      );
      expect(smallSlots.length, 9);
      expect(smallSlots.where((e) => e.item != null).length, 4);
      for (final slot in smallSlots) {
        expect(slot.angleRad.abs(), lessThanOrEqualTo(0.035));
      }
    });
  });

  group('ShelfBundle UI (3×3 card, search penetration, and anchored blur popover)', () {
    testWidgets('ComicTab collapses bundled comics into 1 card, penetrates search, and opens smaller-card blurred popover from card position', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final appState = AioAppState();
      final comics = [
        _makeComic('c_solo', '独立长篇漫画'),
        _makeComic('c_1', '猫妖篇'),
        _makeComic('c_2', '下雨天'),
        _makeComic('c_3', '便利店奇遇'),
      ];
      appState.library = LibraryScanResult(
        rootPath: 'C:/fake',
        hasSentinel: true,
        tracks: const [],
        novels: const [],
        comics: comics,
        scannedAtMs: 1700000000000,
      );
      final bundle = await appState.createShelfBundle(
        isComic: true,
        name: '推特画师短篇集',
        description: '各种零散短篇与后续',
        itemIds: ['c_1', 'c_2', 'c_3'],
      );
      final music = MusicController();
      final sync = SyncController(appState);
      addTearDown(() {
        music.dispose();
        sync.dispose();
        appState.dispose();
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
      await tester.pumpAndSettle();

      // Main shelf shows solo comic + 1 bundle card; bundled members are collapsed
      expect(find.byKey(const ValueKey('comic_cover_c_solo')), findsOneWidget);
      expect(find.byKey(ValueKey('bundle_card_${bundle.id}')), findsOneWidget);
      expect(find.byKey(const ValueKey('comic_cover_c_1')), findsNothing);
      expect(find.text('推特画师短篇集'), findsOneWidget);
      expect(find.text('3 部'), findsOneWidget);

      final soloCardWidth =
          tester.getSize(find.byKey(const ValueKey('comic_cover_c_solo'))).width;

      // Tap bundle card -> blurred floating popover opens from the card's location
      await tester.tap(find.byKey(ValueKey('bundle_card_${bundle.id}')));
      await tester.pumpAndSettle();

      expect(find.byType(BackdropFilter), findsOneWidget);
      expect(find.byKey(ValueKey('bundle_popover_${bundle.id}')), findsOneWidget);
      expect(find.byKey(const ValueKey('bundle_comic_cover_c_1')), findsOneWidget);
      expect(find.byKey(const ValueKey('bundle_comic_cover_c_2')), findsOneWidget);
      expect(find.byKey(const ValueKey('bundle_comic_cover_c_3')), findsOneWidget);

      // Cards inside the floating popover are noticeably smaller than main shelf cards
      final compactCardWidth = tester
          .getSize(find.byKey(const ValueKey('bundle_comic_cover_c_1')))
          .width;
      expect(compactCardWidth, lessThan(soloCardWidth));

      // Dismiss popover by tapping blurred backdrop edge
      await tester.tapAt(const Offset(8, 8));
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey('bundle_popover_${bundle.id}')), findsNothing);

      // Search penetrates into bundles and surfaces matching short comic directly
      await tester.enterText(find.byType(TextField), '猫妖');
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('comic_cover_c_1')), findsOneWidget);
    });

    testWidgets('NovelTab supports bundles and blurred floating popover symmetrically', (tester) async {
      tester.view.physicalSize = const Size(420, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final appState = AioAppState();
      final novels = [
        _makeNovel('n_solo', '长篇正传'),
        _makeNovel('n_1', '星海短篇一'),
        _makeNovel('n_2', '星海短篇二'),
      ];
      appState.library = LibraryScanResult(
        rootPath: 'C:/fake',
        hasSentinel: true,
        tracks: const [],
        novels: novels,
        comics: const [],
        scannedAtMs: 1700000000000,
      );
      final bundle = await appState.createShelfBundle(
        isComic: false,
        name: '短篇小说集',
        itemIds: ['n_1', 'n_2'],
      );
      final music = MusicController();
      final sync = SyncController(appState);
      addTearDown(() {
        music.dispose();
        sync.dispose();
        appState.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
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
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('novel_cover_n_solo')), findsOneWidget);
      expect(find.byKey(ValueKey('bundle_card_${bundle.id}')), findsOneWidget);
      expect(find.byKey(const ValueKey('novel_cover_n_1')), findsNothing);

      final mainNovelWidth =
          tester.getSize(find.byKey(const ValueKey('novel_cover_n_solo'))).width;

      await tester.tap(find.byKey(ValueKey('bundle_card_${bundle.id}')));
      await tester.pumpAndSettle();

      expect(find.byKey(ValueKey('bundle_popover_${bundle.id}')), findsOneWidget);
      expect(find.byKey(const ValueKey('bundle_novel_cover_n_1')), findsOneWidget);
      expect(find.byKey(const ValueKey('bundle_novel_cover_n_2')), findsOneWidget);

      final compactNovelWidth = tester
          .getSize(find.byKey(const ValueKey('bundle_novel_cover_n_1')))
          .width;
      expect(compactNovelWidth, lessThan(mainNovelWidth));
    });
  });
}

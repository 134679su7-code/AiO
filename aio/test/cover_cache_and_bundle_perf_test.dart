import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/widgets/async_cover.dart';
import 'package:aio/core/widgets/shelf_bundle_ui.dart';

void main() {
  group('Cover cache byte-budget True LRU, coalescing, and concurrency limit', () {
    test('enforces byte budget, promotes LRU hits, and shields cache from oversized entries', () async {
      final state = AioAppState();
      // 10 KB budget -> max single cached entry = 3333 B
      state.setCoverCacheByteBudgetForTest(10 * 1024);

      Uint8List blob(int size, int tag) =>
          Uint8List.fromList(List<int>.filled(size, tag));

      await state.loadCoverCachedForTest('c1', () async => blob(3000, 1));
      await state.loadCoverCachedForTest('c2', () async => blob(3000, 2));
      await state.loadCoverCachedForTest('c3', () async => blob(3000, 3));
      expect(state.coverCacheBytesForTest, 9000);

      // Touch c1 so c2 becomes the least-recently-used key
      expect(state.peekCover('c1')?.length, 3000);

      // Adding c4 (3000 B -> total 12000 > 10240) must evict c2 (oldest), NOT c1!
      await state.loadCoverCachedForTest('c4', () async => blob(3000, 4));
      expect(state.peekCover('c2'), isNull);
      expect(state.peekCover('c1'), isNotNull);
      expect(state.peekCover('c3'), isNotNull);
      expect(state.peekCover('c4'), isNotNull);
      expect(state.coverCacheBytesForTest, 9000);

      // Oversized 6000 B cover (> 1/3 budget) still returns intact bytes,
      // but must NOT wipe existing normal covers out of RAM.
      final huge = await state.loadCoverCachedForTest(
        'huge_bmp',
        () async => blob(6000, 9),
      );
      expect(huge?.length, 6000);
      expect(state.peekCover('huge_bmp'), isNull);
      expect(state.peekCover('c1'), isNotNull);
      expect(state.peekCover('c3'), isNotNull);
      expect(state.peekCover('c4'), isNotNull);
      expect(state.coverCacheBytesForTest, 9000);
    });

    test('coalesces identical concurrent keys and caps cold loads at 4 concurrent slots', () async {
      final state = AioAppState();
      int extractorCallsSameKey = 0;
      final sameGate = Completer<Uint8List?>();

      final f1 = state.loadCoverCachedForTest('same_key', () {
        extractorCallsSameKey++;
        return sameGate.future;
      });
      final f2 = state.loadCoverCachedForTest('same_key', () {
        extractorCallsSameKey++;
        return sameGate.future;
      });
      sameGate.complete(Uint8List.fromList([1, 2, 3, 4]));
      final both = await Future.wait([f1, f2]);
      expect(extractorCallsSameKey, 1);
      expect(both[0]?.length, 4);
      expect(both[1]?.length, 4);

      // Verify concurrency ceiling <= 4 across 16 simultaneous cold cover loads
      int active = 0;
      int maxActive = 0;
      final gates = List.generate(16, (_) => Completer<void>());
      final futures = <Future<Uint8List?>>[];
      for (var i = 0; i < 16; i++) {
        final idx = i;
        futures.add(
          state.loadCoverCachedForTest('cold_$idx', () async {
            active++;
            if (active > maxActive) maxActive = active;
            await gates[idx].future;
            active--;
            return Uint8List.fromList([idx]);
          }),
        );
      }

      // Let microtasks run so the first batch acquires slots
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(maxActive, lessThanOrEqualTo(4));
      expect(active, 4);

      for (final g in gates) {
        g.complete();
      }
      await Future.wait(futures);
      expect(maxActive, 4);
      expect(active, 0);
    });
  });

  group('computeCoverDecodeDimensions aspect-aware clarity', () {
    test('uses cacheHeight for wide landscape covers in portrait BoxFit.cover slots', () {
      // 2400x1350 (16:9) inside 120x190dp @ 3x phone card (phys 360x570)
      final dims = computeCoverDecodeDimensions(
        logicalWidth: 120,
        logicalHeight: 190,
        dpr: 3.0,
        fit: BoxFit.cover,
        imageSize: const Size(2400, 1350),
      );
      expect(dims.cacheWidth, isNull);
      expect(dims.cacheHeight, 512);
    });

    test('aligns bundle compact cards and main shelf cards onto unified 512 bucket for portrait covers', () {
      final compactDims = computeCoverDecodeDimensions(
        logicalWidth: 112,
        logicalHeight: 170,
        dpr: 3.0,
        fit: BoxFit.cover,
        imageSize: const Size(1200, 1800),
      );
      final shelfDims = computeCoverDecodeDimensions(
        logicalWidth: 175,
        logicalHeight: 260,
        dpr: 3.0,
        fit: BoxFit.cover,
        imageSize: const Size(1200, 1800),
      );
      expect(compactDims.cacheWidth, 512);
      expect(shelfDims.cacheWidth, 512);
      expect(compactDims.cacheHeight, isNull);
      expect(shelfDims.cacheHeight, isNull);
    });

    test('never upscales small native covers beyond their original dimensions', () {
      final smallDims = computeCoverDecodeDimensions(
        logicalWidth: 160,
        logicalHeight: 240,
        dpr: 3.0,
        fit: BoxFit.cover,
        imageSize: const Size(400, 560),
      );
      expect(smallDims.cacheWidth, isNull);
      expect(smallDims.cacheHeight, isNull);
    });
  });

  group('AsyncCoverDeferScope & lazy 30-item ShelfBundle popover', () {
    testWidgets('defers cold cover fetch while deferColdLoads=true and fetches immediately once false', (tester) async {
      int loaderCalls = 0;
      bool defer = true;
      late StateSetter setHostState;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                setHostState = setState;
                return AsyncCoverDeferScope(
                  deferColdLoads: defer,
                  child: SizedBox(
                    width: 120,
                    height: 180,
                    child: AsyncCover(
                      cacheKey: 'defer_test_1',
                      initialBytes: null,
                      loader: () async {
                        loaderCalls++;
                        return null;
                      },
                      fallbackLabel: 'Test',
                      fallbackIcon: Icons.book,
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      );
      await tester.pump();
      expect(loaderCalls, 0);

      setHostState(() => defer = false);
      await tester.pumpAndSettle();
      expect(loaderCalls, 1);
    });

    testWidgets('30-item ShelfBundle popover uses lazy GridView and defers cold fetches during open animation', (tester) async {
      tester.view.physicalSize = const Size(420, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final appState = AioAppState();
      final itemIds = List<String>.generate(30, (i) => 'comic_$i');
      await appState.createShelfBundle(
        isComic: true,
        name: '30篇合集',
        itemIds: itemIds,
      );
      final bundle = appState.comicBundles.first;

      final builtIndices = <int>{};
      final loadedIds = <String>{};

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => Center(
                child: ElevatedButton(
                  onPressed: () {
                    showShelfBundlePopover<String>(
                      context: ctx,
                      appState: appState,
                      isComic: true,
                      bundleId: bundle.id,
                      unitLabel: '部',
                      resolveAllItems: () => itemIds,
                      sortMembers: (m) => m,
                      itemIdOf: (s) => s,
                      itemTitleOf: (s) => s,
                      itemSubtitleOf: (_) => '1 话',
                      sourceRect: const Rect.fromLTWH(20, 120, 120, 180),
                      compactItemBuilder: (_, id) {
                        final idx = int.parse(id.split('_').last);
                        builtIndices.add(idx);
                        return AsyncCover(
                          cacheKey: 'pop_$id',
                          initialBytes: null,
                          loader: () async {
                            loadedIds.add(id);
                            return null;
                          },
                          fallbackLabel: id,
                          fallbackIcon: Icons.auto_stories_rounded,
                        );
                      },
                    );
                  },
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      // Mid-animation (~80ms into 220ms morph): cold covers MUST stay deferred & offscreen items MUST NOT build
      await tester.pump(const Duration(milliseconds: 80));
      expect(loadedIds, isEmpty);
      expect(builtIndices.length, lessThan(30));

      // Animation completes -> visible viewport cold covers begin loading, offscreen items still lazy!
      await tester.pumpAndSettle();
      expect(loadedIds, isNotEmpty);
      expect(builtIndices.length, lessThan(30));
    });
  });
}

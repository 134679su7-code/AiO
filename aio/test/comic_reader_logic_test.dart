import 'package:flutter_test/flutter_test.dart';

import 'package:aio/features/comic/comic_reader_logic.dart';

void main() {
  group('Comic cross-chapter sequential distance & cache eviction', () {
    // Mirrors《蓝溪镇》Ch 10 (6 pages), Ch 11 (8 pages), Ch 12 (7 pages), Ch 13 (8 pages)
    const counts = [6, 8, 7, 8];

    test('adjacent pages across chapter seam have distance 1, not 1000+', () {
      // Ch 11 last page (vol=1, page=7) -> Ch 12 page 1 (vol=2, page=0)
      expect(
        computeSequentialComicPageDistance(
          volumePageCounts: counts,
          anchorVol: 1,
          anchorPage: 7,
          targetVol: 2,
          targetPage: 0,
        ),
        1,
      );
      // Symmetric: Ch 12 page 1 -> Ch 11 last page
      expect(
        computeSequentialComicPageDistance(
          volumePageCounts: counts,
          anchorVol: 2,
          anchorPage: 0,
          targetVol: 1,
          targetPage: 7,
        ),
        1,
      );
      // Ch 11 page 1 is FARTHER from Ch 11 last page (dist=7) than Ch 12 page 1 (dist=1)!
      final distSameVolStart = computeSequentialComicPageDistance(
        volumePageCounts: counts,
        anchorVol: 1,
        anchorPage: 7,
        targetVol: 1,
        targetPage: 0,
      );
      final distNextVolStart = computeSequentialComicPageDistance(
        volumePageCounts: counts,
        anchorVol: 1,
        anchorPage: 7,
        targetVol: 2,
        targetPage: 0,
      );
      expect(distNextVolStart, lessThan(distSameVolStart));
      expect(distSameVolStart, 7);

      // Spanning an intermediate chapter: Ch 10 last page (0,5) -> Ch 12 page 0 (2,0) = 8 + 1 = 9
      expect(
        computeSequentialComicPageDistance(
          volumePageCounts: counts,
          anchorVol: 0,
          anchorPage: 5,
          targetVol: 2,
          targetPage: 0,
        ),
        9,
      );
    });

    test('regression: crossing Ch 11/12 seam never evicts visible Ch 12 page 1', () {
      // Populate 21 pages across Ch 10, 11, 12 (~4.5 MB BMP each = 94.5 MB > 72 MB soft budget)
      const bmpBytes = 4600 * 1024;
      final sizes = <String, int>{};
      final distances = <String, int>{};
      for (int v = 0; v < 3; v++) {
        for (int p = 0; p < counts[v]; p++) {
          final k = 'v$v:$p';
          sizes[k] = bmpBytes;
          // Anchor just flipped back to Ch 11 page 8 (vol=1, page=7), while Ch 12 page 1 (v2:0) is on screen
          distances[k] = computeSequentialComicPageDistance(
            volumePageCounts: counts,
            anchorVol: 1,
            anchorPage: 7,
            targetVol: v,
            targetPage: p,
          );
        }
      }

      final evicted = selectComicCacheEvictionKeys(
        entryByteSizes: sizes,
        entryDistances: distances,
        protectedVisibleKeys: const {'v1:7', 'v2:0'},
        maxPages: 64,
        maxBytes: 60 * 1024 * 1024, // force eviction pressure
        hardMaxBytes: 180 * 1024 * 1024,
        protectedDistance: 6,
        minProtectedPages: 10,
      );

      // Ch 12 page 1 (v2:0, dist=1) and all nearby pages (dist<=6) MUST NOT be evicted!
      expect(evicted, isNot(contains('v2:0')));
      expect(evicted, isNot(contains('v2:1')));
      expect(evicted, isNot(contains('v1:7')));
      expect(evicted, isNot(contains('v1:6')));
      // Farthest Ch 10 pages (dist 8..13) are evicted FIRST
      expect(evicted.first, 'v0:0');
      expect(evicted, containsAll(['v0:0', 'v0:1', 'v0:2']));
    });

    test('forward-biased spiral prefetch prioritizes next chapter over old pages', () {
      // Standing on Ch 11 last page (vol=1, page=7)
      final plan = buildPrioritizedPrefetchPlan(
        volumePageCounts: counts,
        anchorVol: 1,
        anchorPage: 7,
        forwardPages: 5,
        backwardPages: 3,
      );
      expect(plan[0], (volIdx: 1, pageIdx: 7, distance: 0));
      // Immediately next pages are Ch 12 page 0 & 1 BEFORE going back to Ch 11 page 6!
      expect(plan[1], (volIdx: 2, pageIdx: 0, distance: 1));
      expect(plan[2], (volIdx: 2, pageIdx: 1, distance: 2));
      expect(plan[3], (volIdx: 1, pageIdx: 6, distance: 1));
      expect(plan[4], (volIdx: 2, pageIdx: 2, distance: 3));
      expect(plan[5], (volIdx: 2, pageIdx: 3, distance: 4));
      expect(plan[6], (volIdx: 1, pageIdx: 5, distance: 2));
    });
  });

  group('Webtoon continuous real-time progress bar math', () {
    test('maps continuous 0..1 ratio smoothly within tall webtoon pages (no page-block snapping)', () {
      // 7 pages of ~2000px each (like《蓝溪镇》Ch 12), banner 34px, gap 0, viewport 1200px
      final pageHeights = List<double>.filled(7, 2000.0);
      const bannerH = 34.0;
      const chapterH = bannerH + 7 * 2000.0; // 14034.0
      const vpH = 1200.0;
      const startOff = 15000.0; // non-anchor chapter offset!

      // 0% -> exact chapter start, page 0
      final r0 = resolveWebtoonScrollAtRatio(
        ratio: 0.0,
        chapterStartOffset: startOff,
        bannerHeight: bannerH,
        pageHeights: pageHeights,
        pageGap: 0.0,
        chapterHeight: chapterH,
        viewportHeight: vpH,
      );
      expect(r0.scrollOffset, closeTo(15000.0, 0.01));
      expect(r0.pageIndex, 0);

      // 5% and 10% are BOTH inside Page 1, yet produce distinct continuous scroll offsets!
      final r5 = resolveWebtoonScrollAtRatio(
        ratio: 0.05,
        chapterStartOffset: startOff,
        bannerHeight: bannerH,
        pageHeights: pageHeights,
        pageGap: 0.0,
        chapterHeight: chapterH,
        viewportHeight: vpH,
      );
      final r10 = resolveWebtoonScrollAtRatio(
        ratio: 0.10,
        chapterStartOffset: startOff,
        bannerHeight: bannerH,
        pageHeights: pageHeights,
        pageGap: 0.0,
        chapterHeight: chapterH,
        viewportHeight: vpH,
      );
      expect(r5.pageIndex, 0);
      expect(r10.pageIndex, 0);
      expect(r10.scrollOffset - r5.scrollOffset, closeTo(0.05 * (chapterH - vpH), 0.1));

      // 50% -> exact midpoint, page 3 (4th page)
      final r50 = resolveWebtoonScrollAtRatio(
        ratio: 0.50,
        chapterStartOffset: startOff,
        bannerHeight: bannerH,
        pageHeights: pageHeights,
        pageGap: 0.0,
        chapterHeight: chapterH,
        viewportHeight: vpH,
      );
      expect(r50.scrollOffset, closeTo(startOff + 0.50 * (chapterH - vpH), 0.01));
      expect(r50.pageIndex, 3);

      // 100% -> bottom of last page flush with bottom of viewport (stays inside chapter!)
      final r100 = resolveWebtoonScrollAtRatio(
        ratio: 1.0,
        chapterStartOffset: startOff,
        bannerHeight: bannerH,
        pageHeights: pageHeights,
        pageGap: 0.0,
        chapterHeight: chapterH,
        viewportHeight: vpH,
      );
      expect(r100.scrollOffset, closeTo(startOff + chapterH - vpH, 0.01));
      expect(r100.pageIndex, 6);

      // Exact round-trip ratio recovery
      for (final expected in [0.0, 0.123, 0.42, 0.789, 1.0]) {
        final target = resolveWebtoonScrollAtRatio(
          ratio: expected,
          chapterStartOffset: startOff,
          bannerHeight: bannerH,
          pageHeights: pageHeights,
          pageGap: 0.0,
          chapterHeight: chapterH,
          viewportHeight: vpH,
        );
        final recovered = computeWebtoonChapterRatio(
          chapterStartOffset: startOff,
          chapterHeight: chapterH,
          viewportHeight: vpH,
          currentScrollOffset: target.scrollOffset,
        );
        expect(recovered, closeTo(expected, 1e-6));
      }
    });

    test('supports continuous scrubbing even on 1-page ultra-tall webtoon strip', () {
      final res = resolveWebtoonScrollAtRatio(
        ratio: 0.6,
        chapterStartOffset: 0.0,
        bannerHeight: 34.0,
        pageHeights: const [16000.0],
        pageGap: 0.0,
        chapterHeight: 16034.0,
        viewportHeight: 1000.0,
      );
      expect(res.scrollOffset, closeTo(0.6 * 15034.0, 0.01));
      expect(res.pageIndex, 0);
    });
  });
}

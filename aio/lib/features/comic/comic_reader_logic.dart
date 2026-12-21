import 'dart:math' as math;

/// Computes true contiguous reading-order page distance across chapter boundaries.
///
/// Adjacent pages across a chapter seam (e.g. Ch 11 last page -> Ch 12 page 0)
/// return distance `1` instead of jumping by `1000+`, preventing cache eviction
/// thrashing and blank flashes at chapter transitions.
int computeSequentialComicPageDistance({
  required List<int> volumePageCounts,
  required int anchorVol,
  required int anchorPage,
  required int targetVol,
  required int targetPage,
}) {
  final volLen = volumePageCounts.length;
  if (anchorVol < 0 ||
      anchorVol >= volLen ||
      targetVol < 0 ||
      targetVol >= volLen) {
    return 999999;
  }
  if (anchorVol == targetVol) {
    return (targetPage - anchorPage).abs();
  }

  final bool forward = targetVol > anchorVol;
  final int loVol = forward ? anchorVol : targetVol;
  final int loPage = forward ? anchorPage : targetPage;
  final int hiVol = forward ? targetVol : anchorVol;
  final int hiPage = forward ? targetPage : anchorPage;

  final loCount = math.max(1, volumePageCounts[loVol]);
  final clampedLo = loPage.clamp(0, loCount - 1);
  final clampedHi = math.max(0, hiPage);

  int dist = (loCount - 1 - clampedLo) + (clampedHi + 1);
  for (int v = loVol + 1; v < hiVol; v++) {
    dist += math.max(1, volumePageCounts[v]);
  }
  return dist;
}

/// Steps [delta] pages forward (`delta > 0`) or backward (`delta < 0`) from
/// `(startVol, startPage)` across chapter boundaries using [volumePageCounts].
/// Returns `null` when stepping past the start of volume 0 or end of the last volume.
({int volIdx, int pageIdx})? stepComicPageAcrossVolumes({
  required List<int> volumePageCounts,
  required int startVol,
  required int startPage,
  required int delta,
}) {
  final volLen = volumePageCounts.length;
  if (startVol < 0 || startVol >= volLen) return null;
  final startCount = volumePageCounts[startVol];
  if (startCount <= 0) return null;

  int v = startVol;
  int p = startPage.clamp(0, startCount - 1);

  if (delta == 0) {
    return (volIdx: v, pageIdx: p);
  }

  if (delta > 0) {
    int rem = delta;
    while (rem > 0) {
      final count = volumePageCounts[v];
      final room = count - 1 - p;
      if (rem <= room) {
        p += rem;
        return (volIdx: v, pageIdx: p);
      }
      rem -= (room + 1);
      v++;
      while (v < volLen && volumePageCounts[v] <= 0) {
        v++;
      }
      if (v >= volLen) return null;
      p = 0;
    }
    return (volIdx: v, pageIdx: p);
  } else {
    int rem = -delta;
    while (rem > 0) {
      if (rem <= p) {
        p -= rem;
        return (volIdx: v, pageIdx: p);
      }
      rem -= (p + 1);
      v--;
      while (v >= 0 && volumePageCounts[v] <= 0) {
        v--;
      }
      if (v < 0) return null;
      p = volumePageCounts[v] - 1;
    }
    return (volIdx: v, pageIdx: p);
  }
}

/// Generates a forward-biased spiral prefetch plan across chapter boundaries:
/// `0, +1, +2, -1, +3, +4, -2, +5, +6, -3, ...`
/// so visible and immediately upcoming pages ALWAYS decode before already-read pages.
List<({int volIdx, int pageIdx, int distance})> buildPrioritizedPrefetchPlan({
  required List<int> volumePageCounts,
  required int anchorVol,
  required int anchorPage,
  int forwardPages = 6,
  int backwardPages = 3,
}) {
  final offsets = <int>[0];
  int f = 1;
  int b = 1;
  while (f <= forwardPages || b <= backwardPages) {
    if (f <= forwardPages) offsets.add(f++);
    if (f <= forwardPages) offsets.add(f++);
    if (b <= backwardPages) offsets.add(-(b++));
  }

  final result = <({int volIdx, int pageIdx, int distance})>[];
  final seen = <int>{};
  for (final delta in offsets) {
    final stepped = stepComicPageAcrossVolumes(
      volumePageCounts: volumePageCounts,
      startVol: anchorVol,
      startPage: anchorPage,
      delta: delta,
    );
    if (stepped == null) continue;
    final tag = (stepped.volIdx << 20) ^ stepped.pageIdx;
    if (seen.add(tag)) {
      result.add((
        volIdx: stepped.volIdx,
        pageIdx: stepped.pageIdx,
        distance: delta.abs(),
      ));
    }
  }
  return result;
}

/// Selects cached page keys to evict in descending sequential-distance order while
/// strictly protecting currently visible pages and nearby cross-chapter pages.
List<String> selectComicCacheEvictionKeys({
  required Map<String, int> entryByteSizes,
  required Map<String, int> entryDistances,
  required Set<String> protectedVisibleKeys,
  required int maxPages,
  required int maxBytes,
  required int hardMaxBytes,
  int protectedDistance = 6,
  int minProtectedPages = 14,
}) {
  int count = entryByteSizes.length;
  int totalBytes = 0;
  for (final sz in entryByteSizes.values) {
    totalBytes += sz;
  }

  bool needsSoftEvict() =>
      count > maxPages || (totalBytes > maxBytes && count > minProtectedPages);
  bool needsHardEvict() => totalBytes > hardMaxBytes && count > 4;

  if (!needsSoftEvict() && !needsHardEvict()) {
    return const [];
  }

  final candidates = entryByteSizes.keys.toList()
    ..sort((a, b) {
      final da = entryDistances[a] ?? 999999;
      final db = entryDistances[b] ?? 999999;
      return db.compareTo(da); // Farthest first
    });

  final evicted = <String>[];
  final evictedSet = <String>{};

  // Pass 1: Soft eviction — NEVER evict visible keys or pages within `protectedDistance`.
  for (final k in candidates) {
    if (!needsSoftEvict()) break;
    if (protectedVisibleKeys.contains(k)) continue;
    final dist = entryDistances[k] ?? 999999;
    if (dist <= protectedDistance) continue;
    evicted.add(k);
    evictedSet.add(k);
    count--;
    totalBytes = math.max(0, totalBytes - (entryByteSizes[k] ?? 0));
  }

  // Pass 2: Hard OOM safety ceiling — still NEVER evict visible keys or immediate ±2 pages.
  if (needsHardEvict()) {
    for (final k in candidates) {
      if (!needsHardEvict()) break;
      if (evictedSet.contains(k) || protectedVisibleKeys.contains(k)) continue;
      final dist = entryDistances[k] ?? 999999;
      if (dist <= 2) continue;
      evicted.add(k);
      evictedSet.add(k);
      count--;
      totalBytes = math.max(0, totalBytes - (entryByteSizes[k] ?? 0));
    }
  }

  return evicted;
}

/// Computes continuous `0.0 .. 1.0` vertical scroll progress within a single chapter
/// in webtoon mode.
double computeWebtoonChapterRatio({
  required double chapterStartOffset,
  required double chapterHeight,
  required double viewportHeight,
  required double currentScrollOffset,
}) {
  final span = chapterHeight - viewportHeight;
  if (span <= 1.0) {
    return currentScrollOffset >= chapterStartOffset ? 1.0 : 0.0;
  }
  return ((currentScrollOffset - chapterStartOffset) / span).clamp(0.0, 1.0);
}

/// Maps a continuous `0.0 .. 1.0` progress ratio inside a webtoon chapter to the exact
/// target scroll offset and corresponding 0-based page index.
({double scrollOffset, int pageIndex}) resolveWebtoonScrollAtRatio({
  required double ratio,
  required double chapterStartOffset,
  required double bannerHeight,
  required List<double> pageHeights,
  required double pageGap,
  required double chapterHeight,
  required double viewportHeight,
  double probeY = 96.0,
}) {
  final clamped = ratio.clamp(0.0, 1.0);
  final span = math.max(0.0, chapterHeight - viewportHeight);
  final scrollOffset = chapterStartOffset + clamped * span;

  if (pageHeights.isEmpty) {
    return (scrollOffset: scrollOffset, pageIndex: 0);
  }
  if (clamped <= 0.0) {
    return (scrollOffset: scrollOffset, pageIndex: 0);
  }
  if (clamped >= 1.0) {
    return (scrollOffset: scrollOffset, pageIndex: pageHeights.length - 1);
  }

  final effectiveProbe = math.min(probeY, math.max(16.0, viewportHeight * 0.25));
  final yInChapter = (clamped * span) + effectiveProbe;
  double cursor = bannerHeight;
  for (int i = 0; i < pageHeights.length; i++) {
    final next = cursor + pageHeights[i] + pageGap;
    if (yInChapter < next) {
      return (scrollOffset: scrollOffset, pageIndex: i);
    }
    cursor = next;
  }
  return (scrollOffset: scrollOffset, pageIndex: pageHeights.length - 1);
}

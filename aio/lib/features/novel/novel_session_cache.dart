import 'dart:typed_data';

import 'package:aio/src/rust/api/media.dart' as rust;
import 'package:aio/src/rust/api/models.dart';

class _BookCacheEntry {
  final String key;
  NovelTocResult? toc;
  final Map<int, NovelChapterContent> chapters = {};
  final Map<String, Uint8List?> images = {};

  _BookCacheEntry(this.key);
}

/// Persistent in-memory LRU cache for opened novels (TOC, parsed chapters, inline images).
/// Survives exiting and re-entering the reader so reopening or opening from Detail/Shelf is 0ms instant.
class NovelSessionCache {
  NovelSessionCache._();
  static final NovelSessionCache instance = NovelSessionCache._();

  static const int _maxBooks = 4;
  static const int _maxChaptersPerBook = 32;

  final List<_BookCacheEntry> _entries = [];
  final Set<String> _inFlightPrewarm = {};

  String _keyFor(NovelItem novel) => '${novel.absPath}|${novel.modifiedMs}';

  _BookCacheEntry? _find(String key) {
    final idx = _entries.indexWhere((e) => e.key == key);
    if (idx < 0) return null;
    final entry = _entries.removeAt(idx);
    _entries.add(entry);
    return entry;
  }

  _BookCacheEntry _getOrCreate(String key) {
    final existing = _find(key);
    if (existing != null) return existing;
    final created = _BookCacheEntry(key);
    _entries.add(created);
    while (_entries.length > _maxBooks) {
      _entries.removeAt(0);
    }
    return created;
  }

  NovelTocResult? peekToc(NovelItem novel) => _find(_keyFor(novel))?.toc;

  NovelChapterContent? peekChapter(NovelItem novel, int chapterIndex) =>
      _find(_keyFor(novel))?.chapters[chapterIndex];

  bool hasImage(NovelItem novel, String imageRef) =>
      _find(_keyFor(novel))?.images.containsKey(imageRef) ?? false;

  Uint8List? peekImage(NovelItem novel, String imageRef) =>
      _find(_keyFor(novel))?.images[imageRef];

  void putToc(NovelItem novel, NovelTocResult toc) {
    _getOrCreate(_keyFor(novel)).toc = toc;
  }

  void putChapter(
    NovelItem novel,
    int chapterIndex,
    NovelChapterContent chapter,
  ) {
    final entry = _getOrCreate(_keyFor(novel));
    entry.chapters[chapterIndex] = chapter;
    if (entry.chapters.length > _maxChaptersPerBook) {
      final farKey = entry.chapters.keys.reduce(
        (a, b) => (a - chapterIndex).abs() >= (b - chapterIndex).abs() ? a : b,
      );
      if (farKey != chapterIndex) entry.chapters.remove(farKey);
    }
  }

  void putImage(NovelItem novel, String imageRef, Uint8List? bytes) {
    _getOrCreate(_keyFor(novel)).images[imageRef] = bytes;
  }

  Future<NovelTocResult> getOrLoadToc(NovelItem novel) async {
    final hit = peekToc(novel);
    if (hit != null) return hit;
    final toc = await rust.getNovelToc(
      absPath: novel.absPath,
      format: novel.format,
    );
    putToc(novel, toc);
    return toc;
  }

  Future<NovelChapterContent> getOrLoadChapter(
    NovelItem novel,
    int chapterIndex,
  ) async {
    final hit = peekChapter(novel, chapterIndex);
    if (hit != null) return hit;
    final ch = await rust.getNovelChapter(
      absPath: novel.absPath,
      format: novel.format,
      chapterIndex: chapterIndex,
    );
    putChapter(novel, chapterIndex, ch);
    return ch;
  }

  /// Silently pre-warms TOC + target chapter (+ adjacent chapter) in the background
  /// so tapping a book on the shelf or Detail Page opens instantaneously with zero spinner.
  Future<void> prewarm(NovelItem novel, {int chapterIndex = 0}) async {
    final token = '${_keyFor(novel)}#$chapterIndex';
    if (_inFlightPrewarm.contains(token)) return;
    _inFlightPrewarm.add(token);
    try {
      final toc = await getOrLoadToc(novel);
      if (toc.chapters.isEmpty) return;
      final safeIdx = chapterIndex.clamp(0, toc.chapters.length - 1);
      await getOrLoadChapter(novel, safeIdx);
      if (safeIdx + 1 < toc.chapters.length) {
        await getOrLoadChapter(novel, safeIdx + 1);
      }
      if (safeIdx > 0) {
        await getOrLoadChapter(novel, safeIdx - 1);
      }
    } catch (_) {
    } finally {
      _inFlightPrewarm.remove(token);
    }
  }

  void invalidate(String absPath) {
    final prefix = '$absPath|';
    _entries.removeWhere((e) => e.key.startsWith(prefix));
    _inFlightPrewarm.removeWhere((k) => k.startsWith(prefix));
  }

  void clearVaultEntries() {
    _entries.removeWhere((e) => e.key.startsWith('aiov://'));
    _inFlightPrewarm.removeWhere((k) => k.startsWith('aiov://'));
  }
}

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/theme/aio_theme.dart';
import 'package:aio/core/theme/window_chrome.dart';
import 'package:aio/features/music/mini_player_bar.dart';
import 'package:aio/features/music/music_controller.dart';
import 'package:aio/src/rust/api/media.dart' as rust;
import 'package:aio/src/rust/api/models.dart';

class _DisplayBlock {
  final int origIndex;
  final String kind; // 'text' | 'heading' | 'image'
  final String value;
  final String alt;

  const _DisplayBlock({
    required this.origIndex,
    required this.kind,
    required this.value,
    this.alt = '',
  });
}

class _PageItem {
  final int origBlockIndex;
  final String kind; // 'chapter_title' | 'heading' | 'text' | 'image'
  final String text;
  final String alt;
  final bool indent;

  const _PageItem({
    required this.origBlockIndex,
    required this.kind,
    required this.text,
    this.alt = '',
    this.indent = false,
  });
}

class NovelReaderPage extends StatefulWidget {
  final NovelItem novel;
  final AioAppState appState;
  final MusicController music;
  final int? initialChapterIndex;
  final double? initialScrollRatio;

  const NovelReaderPage({
    super.key,
    required this.novel,
    required this.appState,
    required this.music,
    this.initialChapterIndex,
    this.initialScrollRatio,
  });

  @override
  State<NovelReaderPage> createState() => _NovelReaderPageState();
}

class _NovelReaderPageState extends State<NovelReaderPage> {
  NovelTocResult? _toc;
  NovelChapterContent? _chapter;
  NovelChapterContent? _prefetchedChapter;
  int _chapterIndex = 0;
  bool _loading = true;
  String? _error;

  bool _showHud = false;
  ThemeData? _parentTheme;
  final ScrollController _scroll = ScrollController();
  PageController? _pageCtrl;
  int _currentSpreadIdx = 0;
  final FocusNode _focus = FocusNode();
  Timer? _saveDebounce;
  Timer? _clockTimer;
  String _clockText = '';

  // Cached T2S/S2T converted blocks so scrolling/paging stays 0-overhead
  String _cachedScriptKey = '';
  String _displayTitle = '';
  List<_DisplayBlock> _displayBlocks = const [];

  // Paginated layout cache (recomputed only when chapter, viewport, or typography changes)
  String _layoutCacheKey = '';
  List<List<_PageItem>> _pages = const [];
  bool _pendingScrollToLastSpread = false;

  // Search highlight & paragraph jump target
  String? _highlightQuery;
  int? _highlightBlockIdx;
  final Map<int, GlobalKey> _blockKeys = {};

  // In-memory cache of inline EPUB image bytes
  final Map<String, Uint8List?> _epubImageCache = {};
  final Set<String> _epubImagesLoading = {};

  // Seamless end-of-chapter overscroll -> next chapter
  double _bottomOverscrollAccum = 0.0;
  DateTime? _lastAutoNextAt;

  // Remote progress conflict protection & non-intrusive jump prompt
  int _lastLocalSavedMs = 0;
  int _dismissedRemoteMs = 0;
  bool _localDirty = false;
  NovelProgress? _remoteAhead;

  static const _volumeChannel = MethodChannel('com.aio.media.aio/volume_keys');

  @override
  void initState() {
    super.initState();
    _updateClockText();
    _clockTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted) {
        final next = _formatNow();
        if (next != _clockText) setState(() => _clockText = next);
      }
    });
    _syncSystemUi(immersive: true);
    if (widget.appState.device.keepScreenAwakeInReader) {
      WindowChrome.setKeepScreenOn(true);
    }
    _setupAndroidVolumeKeys();
    _scroll.addListener(_onScroll);
    widget.appState.addListener(_onAppStateChanged);
    _initLoad();
  }

  String _formatNow() {
    final now = DateTime.now();
    final hh = now.hour.toString().padLeft(2, '0');
    final mm = now.minute.toString().padLeft(2, '0');
    return '$hh:$mm';
  }

  void _updateClockText() {
    _clockText = _formatNow();
  }

  void _setupAndroidVolumeKeys() {
    if (!Platform.isAndroid) return;
    _volumeChannel.setMethodCallHandler((call) async {
      if (!mounted) return;
      if (call.method == 'volumeKey' &&
          widget.appState.device.novelVolumeKeyTurn) {
        if (call.arguments == 'up') {
          _turnPage(-1);
        } else if (call.arguments == 'down') {
          _turnPage(1);
        }
      }
    });
    _volumeChannel
        .invokeMethod<void>(
          'setIntercept',
          widget.appState.device.novelVolumeKeyTurn,
        )
        .catchError((_) {});
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _parentTheme = Theme.of(context);
  }

  @override
  void dispose() {
    widget.appState.removeListener(_onAppStateChanged);
    _clockTimer?.cancel();
    if (Platform.isAndroid) {
      _volumeChannel.setMethodCallHandler(null);
      _volumeChannel.invokeMethod<void>('setIntercept', false).catchError((_) {});
    }
    if (_parentTheme != null) {
      WindowChrome.syncFromTheme(_parentTheme!);
    }
    WindowChrome.setKeepScreenOn(false);
    _syncSystemUi(immersive: false);
    _saveDebounce?.cancel();
    if (_localDirty) {
      _persistProgressNow();
    }
    _scroll.dispose();
    _pageCtrl?.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _syncSystemUi({required bool immersive}) {
    if (!Platform.isAndroid) return;
    if (immersive) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    } else {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
  }

  void _toggleHud([bool? show]) {
    final next = show ?? !_showHud;
    setState(() => _showHud = next);
    _syncSystemUi(immersive: !next);
  }

  bool _isPagedMode(GlobalSettings g, double screenW) {
    return g.novelPageMode == 'paged' || (g.novelDualColumnWide && screenW >= 840);
  }

  bool _isDualSpread(GlobalSettings g, double screenW) {
    return g.novelDualColumnWide && screenW >= 840;
  }

  int _totalSpreads(bool dualSpread) {
    if (_pages.isEmpty) return 1;
    return dualSpread ? (_pages.length + 1) ~/ 2 : _pages.length;
  }

  double _currentProgressRatio() {
    final g = widget.appState.global;
    final screenW = mounted ? MediaQuery.sizeOf(context).width : 0.0;
    if (_isPagedMode(g, screenW)) {
      final total = _totalSpreads(_isDualSpread(g, screenW));
      if (total <= 1) return 0.0;
      return (_currentSpreadIdx / (total - 1)).clamp(0.0, 1.0);
    }
    if (_scroll.hasClients && _scroll.position.maxScrollExtent > 0) {
      return (_scroll.offset / _scroll.position.maxScrollExtent).clamp(0.0, 1.0);
    }
    return 0.0;
  }

  void _onAppStateChanged() {
    if (!mounted || _toc == null) return;
    final latest = widget.appState.novelProgress[widget.novel.id];
    if (latest == null) return;
    if (latest.updatedAtMs > _lastLocalSavedMs &&
        latest.updatedAtMs != _dismissedRemoteMs) {
      final diffChapter = latest.chapterIndex != _chapterIndex;
      final diffScroll =
          (latest.scrollRatio - _currentProgressRatio()).abs() > 0.08;
      if ((diffChapter || diffScroll) &&
          _remoteAhead?.updatedAtMs != latest.updatedAtMs) {
        setState(() => _remoteAhead = latest);
      }
    }
  }

  void _ensureDisplayBlocks(NovelChapterContent ch, String mode) {
    final key = '${ch.index}:$mode:${ch.title.hashCode}:${ch.blocks.length}';
    if (_cachedScriptKey == key) return;
    _cachedScriptKey = key;
    final rawBlocks = ch.blocks.isNotEmpty
        ? ch.blocks
        : ch.paragraphs
            .map((p) => NovelContentBlock(kind: 'text', value: p, alt: ''))
            .toList(growable: false);

    if (mode == 'original') {
      _displayTitle = ch.title;
      _displayBlocks = [
        for (var i = 0; i < rawBlocks.length; i++)
          _DisplayBlock(
            origIndex: i,
            kind: rawBlocks[i].kind,
            value: rawBlocks[i].value,
            alt: rawBlocks[i].alt,
          ),
      ];
    } else {
      _displayTitle = rust.convertChineseScript(text: ch.title, mode: mode);
      _displayBlocks = [
        for (var i = 0; i < rawBlocks.length; i++)
          _DisplayBlock(
            origIndex: i,
            kind: rawBlocks[i].kind,
            value: rawBlocks[i].kind == 'image'
                ? rawBlocks[i].value
                : rust.convertChineseScript(
                    text: rawBlocks[i].value,
                    mode: mode,
                  ),
            alt: rawBlocks[i].alt.isEmpty
                ? ''
                : rust.convertChineseScript(text: rawBlocks[i].alt, mode: mode),
          ),
      ];
    }
    _layoutCacheKey = '';
  }

  String _convertLabel(String text, String mode) {
    if (mode == 'original' || text.isEmpty) return text;
    return rust.convertChineseScript(text: text, mode: mode);
  }

  Future<void> _initLoad() async {
    try {
      final toc = await rust.getNovelToc(
        absPath: widget.novel.absPath,
        format: widget.novel.format,
      );
      final saved = widget.appState.novelProgress[widget.novel.id];
      _lastLocalSavedMs = saved?.updatedAtMs ?? 0;
      final desiredIdx = widget.initialChapterIndex ?? saved?.chapterIndex ?? 0;
      final targetIdx = desiredIdx.clamp(
        0,
        toc.chapters.isEmpty ? 0 : toc.chapters.length - 1,
      );
      final restoreRatio = widget.initialChapterIndex != null
          ? (widget.initialScrollRatio ?? 0.0)
          : saved?.scrollRatio;

      if (!mounted) return;
      setState(() {
        _toc = toc;
        _chapterIndex = targetIdx;
      });
      await _loadChapter(
        targetIdx,
        restoreRatio: restoreRatio,
        markDirty: widget.initialChapterIndex != null,
      );
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = e.toString();
          _loading = false;
        });
      }
    }
  }

  Future<void> _loadChapter(
    int index, {
    double? restoreRatio,
    bool markDirty = true,
    int? targetBlockIndex,
    String? highlightQuery,
    bool jumpToEndInPaged = false,
  }) async {
    final toc = _toc;
    if (toc == null || toc.chapters.isEmpty) {
      setState(() => _loading = false);
      return;
    }
    final clamped = index.clamp(0, toc.chapters.length - 1);
    setState(() {
      _loading = true;
      _error = null;
      _chapterIndex = clamped;
      _bottomOverscrollAccum = 0.0;
      _highlightQuery = highlightQuery;
      _highlightBlockIdx = targetBlockIndex;
      _blockKeys.clear();
      _pendingScrollToLastSpread = jumpToEndInPaged;
    });
    try {
      final NovelChapterContent content;
      if (_prefetchedChapter != null && _prefetchedChapter!.index == clamped) {
        content = _prefetchedChapter!;
        _prefetchedChapter = null;
      } else {
        content = await rust.getNovelChapter(
          absPath: widget.novel.absPath,
          format: widget.novel.format,
          chapterIndex: clamped,
        );
      }
      if (!mounted) return;
      _cachedScriptKey = '';
      _layoutCacheKey = '';
      _currentSpreadIdx = 0;
      setState(() {
        _chapter = content;
        _loading = false;
      });

      // Silently prefetch next chapter for instant chapter turns
      _prefetchNextChapter(clamped + 1, toc.chapters.length);

      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final g = widget.appState.global;
        final screenW = MediaQuery.sizeOf(context).width;
        if (_isPagedMode(g, screenW)) {
          final dual = _isDualSpread(g, screenW);
          final total = _totalSpreads(dual);
          int spread = 0;
          if (targetBlockIndex != null) {
            final pageIdx = _findPageForBlock(targetBlockIndex);
            spread = dual ? pageIdx ~/ 2 : pageIdx;
          } else if (jumpToEndInPaged || (restoreRatio ?? 0.0) >= 0.99) {
            spread = math.max(0, total - 1);
          } else if (restoreRatio != null && total > 1) {
            spread = (restoreRatio.clamp(0.0, 1.0) * (total - 1)).round();
          }
          _pendingScrollToLastSpread = false;
          _jumpToSpread(spread);
        } else if (targetBlockIndex != null) {
          _scrollToBlock(targetBlockIndex);
        } else if (_scroll.hasClients) {
          final maxExt = _scroll.position.maxScrollExtent;
          final target = ((restoreRatio ?? 0.0).clamp(0.0, 1.0)) * maxExt;
          _scroll.jumpTo(target);
        }
        if (markDirty) {
          _localDirty = true;
          _persistProgressNow();
        }
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = e.toString();
          _loading = false;
        });
      }
    }
  }

  Future<void> _prefetchNextChapter(int nextIdx, int total) async {
    if (nextIdx >= total) return;
    if (_prefetchedChapter?.index == nextIdx) return;
    try {
      final next = await rust.getNovelChapter(
        absPath: widget.novel.absPath,
        format: widget.novel.format,
        chapterIndex: nextIdx,
      );
      if (mounted) {
        _prefetchedChapter = next;
      }
    } catch (_) {}
  }

  void _scrollToBlock(int blockIdx) {
    final key = _blockKeys[blockIdx];
    final ctx = key?.currentContext;
    if (ctx != null) {
      Scrollable.ensureVisible(
        ctx,
        alignment: 0.25,
        duration: AioMotion.medium,
        curve: AioMotion.smooth,
      );
      return;
    }
    if (_scroll.hasClients && _displayBlocks.isNotEmpty) {
      final ratio = (blockIdx / _displayBlocks.length).clamp(0.0, 1.0);
      _scroll.jumpTo(ratio * _scroll.position.maxScrollExtent);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final c2 = _blockKeys[blockIdx]?.currentContext;
        if (c2 != null) {
          Scrollable.ensureVisible(
            c2,
            alignment: 0.25,
            duration: AioMotion.fast,
            curve: AioMotion.smooth,
          );
        }
      });
    }
  }

  int _findPageForBlock(int blockIdx) {
    for (var i = 0; i < _pages.length; i++) {
      for (final item in _pages[i]) {
        if (item.origBlockIndex == blockIdx) return i;
      }
    }
    return 0;
  }

  void _jumpToSpread(int spread) {
    final g = widget.appState.global;
    final total = _totalSpreads(_isDualSpread(g, MediaQuery.sizeOf(context).width));
    final clamped = spread.clamp(0, math.max(0, total - 1)).toInt();
    _currentSpreadIdx = clamped;
    if (_pageCtrl == null) {
      _pageCtrl = PageController(initialPage: clamped);
    } else if (_pageCtrl!.hasClients) {
      _pageCtrl!.jumpToPage(clamped);
    } else {
      _pageCtrl!.dispose();
      _pageCtrl = PageController(initialPage: clamped);
    }
    if (mounted) setState(() {});
  }

  void _onScroll() {
    _localDirty = true;
    _saveDebounce?.cancel();
    _saveDebounce = Timer(const Duration(milliseconds: 500), _persistProgressNow);
    if (mounted) setState(() {});
  }

  void _scheduleSaveProgress() {
    _localDirty = true;
    _saveDebounce?.cancel();
    _saveDebounce = Timer(const Duration(milliseconds: 500), _persistProgressNow);
  }

  void _persistProgressNow() {
    final toc = _toc;
    final ch = _chapter;
    if (toc == null || ch == null) return;
    final ratio = _currentProgressRatio();
    final totalChars = ch.paragraphs.fold<int>(0, (acc, p) => acc + p.length);
    final charOffset = (totalChars * ratio).round();
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    _lastLocalSavedMs = nowMs + 50;
    _remoteAhead = null;
    widget.appState.saveNovelProgress(
      widget.novel.id,
      chapterIndex: _chapterIndex,
      scrollRatio: ratio,
      charOffset: charOffset,
      totalChapters: toc.chapters.length,
    );
    final persisted = widget.appState.novelProgress[widget.novel.id];
    if (persisted != null) {
      _lastLocalSavedMs = persisted.updatedAtMs;
    }
  }

  /// Unified page-turn helper supporting BOTH smooth ~2/3-screen scroll animation
  /// AND horizontal paginated single/dual-column mode.
  void _turnPage(int direction) {
    final g = widget.appState.global;
    final screenW = MediaQuery.sizeOf(context).width;
    final totalChapters = _toc?.chapters.length ?? 0;

    if (_isPagedMode(g, screenW)) {
      final totalSpreads = _totalSpreads(_isDualSpread(g, screenW));
      if (direction > 0) {
        if (_currentSpreadIdx + 1 < totalSpreads) {
          _pageCtrl?.nextPage(
            duration: AioMotion.medium,
            curve: AioMotion.smooth,
          );
        } else if (_chapterIndex + 1 < totalChapters) {
          _loadChapter(_chapterIndex + 1);
        }
      } else {
        if (_currentSpreadIdx > 0) {
          _pageCtrl?.previousPage(
            duration: AioMotion.medium,
            curve: AioMotion.smooth,
          );
        } else if (_chapterIndex > 0) {
          _loadChapter(_chapterIndex - 1, jumpToEndInPaged: true);
        }
      }
      return;
    }

    if (!_scroll.hasClients) return;
    final pos = _scroll.position;
    if (direction > 0 &&
        pos.pixels >= pos.maxScrollExtent - 8 &&
        _chapterIndex + 1 < totalChapters) {
      _loadChapter(_chapterIndex + 1);
      return;
    }
    if (direction < 0 && pos.pixels <= 8 && _chapterIndex > 0) {
      _loadChapter(_chapterIndex - 1, restoreRatio: 1.0);
      return;
    }
    // Smooth ~2/3 viewport scroll so 1/3 visual context remains in view
    final step = pos.viewportDimension * 0.67;
    final nextOffset = (_scroll.offset + direction * step).clamp(
      0.0,
      pos.maxScrollExtent,
    );
    _scroll.animateTo(
      nextOffset,
      duration: const Duration(milliseconds: 280),
      curve: Curves.easeOutCubic,
    );
  }

  void _trySeamlessNextChapter() {
    if (_loading) return;
    final totalChapters = _toc?.chapters.length ?? 0;
    if (_chapterIndex + 1 >= totalChapters) return;
    final now = DateTime.now();
    if (_lastAutoNextAt != null &&
        now.difference(_lastAutoNextAt!) < const Duration(milliseconds: 1100)) {
      return;
    }
    _lastAutoNextAt = now;
    _bottomOverscrollAccum = 0.0;
    _loadChapter(_chapterIndex + 1);
  }

  void _handleKey(KeyEvent event) {
    if (event is! KeyDownEvent) return;
    final key = event.logicalKey;
    final volEnabled = widget.appState.device.novelVolumeKeyTurn;
    if (key == LogicalKeyboardKey.arrowDown ||
        key == LogicalKeyboardKey.space ||
        key == LogicalKeyboardKey.pageDown ||
        (volEnabled && key == LogicalKeyboardKey.audioVolumeDown)) {
      _turnPage(1);
    } else if (key == LogicalKeyboardKey.arrowUp ||
        key == LogicalKeyboardKey.pageUp ||
        (volEnabled && key == LogicalKeyboardKey.audioVolumeUp)) {
      _turnPage(-1);
    } else if (key == LogicalKeyboardKey.arrowRight) {
      final g = widget.appState.global;
      if (_isPagedMode(g, MediaQuery.sizeOf(context).width)) {
        _turnPage(1);
      } else if (_toc != null && _chapterIndex + 1 < _toc!.chapters.length) {
        _loadChapter(_chapterIndex + 1);
      }
    } else if (key == LogicalKeyboardKey.arrowLeft) {
      final g = widget.appState.global;
      if (_isPagedMode(g, MediaQuery.sizeOf(context).width)) {
        _turnPage(-1);
      } else if (_chapterIndex > 0) {
        _loadChapter(_chapterIndex - 1);
      }
    } else if (key == LogicalKeyboardKey.escape) {
      if (_showHud) {
        _toggleHud(false);
      } else {
        Navigator.pop(context);
      }
    }
  }

  Future<void> _addBookmark({String? customSnippet}) async {
    final ch = _chapter;
    if (ch == null) return;
    final ratio = _currentProgressRatio();
    final String snippet;
    if (customSnippet != null && customSnippet.trim().isNotEmpty) {
      final s = customSnippet.trim();
      snippet = s.substring(0, s.length.clamp(0, 48));
    } else {
      final snippetIdx = ch.paragraphs.isEmpty
          ? 0
          : (ratio * (ch.paragraphs.length - 1)).round();
      snippet = ch.paragraphs.isEmpty
          ? ch.title
          : ch.paragraphs[snippetIdx].substring(
              0,
              ch.paragraphs[snippetIdx].length.clamp(0, 42),
            );
    }
    await widget.appState.addNovelBookmark(
      widget.novel.id,
      NovelBookmark(
        id: 'bm_${DateTime.now().millisecondsSinceEpoch}',
        chapterIndex: _chapterIndex,
        chapterTitle: ch.title,
        snippet: snippet,
        scrollRatio: ratio,
        createdAtMs: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已添加书签：${ch.title}')),
      );
    }
  }

  void _showParagraphActions(String text) {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
              child: Text(
                text,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  height: 1.5,
                  color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                ),
              ),
            ),
            const Divider(height: 1),
            ListTile(
              leading: const Icon(Icons.copy_rounded),
              title: const Text('复制本段'),
              onTap: () {
                Clipboard.setData(ClipboardData(text: text));
                Navigator.pop(ctx);
                if (mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('已复制段落')),
                  );
                }
              },
            ),
            ListTile(
              leading: const Icon(Icons.bookmark_add_outlined),
              title: const Text('在此处添加书签'),
              onTap: () {
                Navigator.pop(ctx);
                _addBookmark(customSnippet: text);
              },
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  void _ensureEpubImageLoaded(String href) {
    if (_epubImageCache.containsKey(href) || _epubImagesLoading.contains(href)) {
      return;
    }
    _epubImagesLoading.add(href);
    rust
        .getNovelEpubImage(absPath: widget.novel.absPath, imageHref: href)
        .then((bytes) {
      _epubImagesLoading.remove(href);
      if (mounted) {
        setState(() {
          _epubImageCache[href] = bytes;
        });
      }
    }).catchError((_) {
      _epubImagesLoading.remove(href);
      if (mounted) {
        setState(() {
          _epubImageCache[href] = null;
        });
      }
    });
  }

  void _openImageLightbox(Uint8List bytes, String alt) {
    showDialog<void>(
      context: context,
      barrierColor: Colors.black87,
      builder: (ctx) => GestureDetector(
        onTap: () => Navigator.pop(ctx),
        child: Scaffold(
          backgroundColor: Colors.transparent,
          body: Stack(
            children: [
              Center(
                child: InteractiveViewer(
                  minScale: 0.8,
                  maxScale: 4.5,
                  child: Image.memory(bytes, fit: BoxFit.contain),
                ),
              ),
              if (alt.isNotEmpty)
                Positioned(
                  left: 20,
                  right: 20,
                  bottom: 28,
                  child: Center(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.black54,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Text(
                        alt,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 12.5,
                        ),
                      ),
                    ),
                  ),
                ),
              Positioned(
                top: 16,
                right: 16,
                child: SafeArea(
                  child: IconButton(
                    icon: const Icon(Icons.close_rounded, color: Colors.white),
                    onPressed: () => Navigator.pop(ctx),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _openSearchSheet() async {
    final queryCtrl = TextEditingController(text: _highlightQuery ?? '');
    List<NovelSearchMatch> hits = [];
    bool searching = false;
    bool searched = false;
    final scriptMode = widget.appState.global.novelScriptMode;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          final scheme = Theme.of(ctx).colorScheme;
          Future<void> runSearch() async {
            final q = queryCtrl.text.trim();
            if (q.isEmpty) return;
            setModalState(() {
              searching = true;
              searched = true;
            });
            try {
              final res = await rust.searchNovelText(
                absPath: widget.novel.absPath,
                format: widget.novel.format,
                query: q,
                maxResults: 80,
              );
              if (ctx.mounted) {
                setModalState(() {
                  hits = res;
                  searching = false;
                });
              }
            } catch (_) {
              if (ctx.mounted) {
                setModalState(() => searching = false);
              }
            }
          }

          return DraggableScrollableSheet(
            expand: false,
            initialChildSize: 0.72,
            maxChildSize: 0.92,
            builder: (_, scrollCtrl) => Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                  child: Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: queryCtrl,
                          autofocus: true,
                          textInputAction: TextInputAction.search,
                          onSubmitted: (_) => runSearch(),
                          decoration: InputDecoration(
                            hintText: '搜索书内全文',
                            prefixIcon:
                                const Icon(Icons.search_rounded, size: 19),
                            isDense: true,
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(14),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton(
                        onPressed: searching ? null : runSearch,
                        child: const Text('搜索'),
                      ),
                    ],
                  ),
                ),
                const Divider(height: 1),
                Expanded(
                  child: searching
                      ? const Center(
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : !searched
                          ? Center(
                              child: Text(
                                '输入关键词检索全书章节',
                                style:
                                    TextStyle(color: scheme.onSurfaceVariant),
                              ),
                            )
                          : hits.isEmpty
                              ? Center(
                                  child: Text(
                                    '未找到匹配内容',
                                    style: TextStyle(
                                      color: scheme.onSurfaceVariant,
                                    ),
                                  ),
                                )
                              : ListView.separated(
                                  controller: scrollCtrl,
                                  itemCount: hits.length,
                                  separatorBuilder: (_, _) =>
                                      const Divider(height: 1, indent: 16),
                                  itemBuilder: (_, i) {
                                    final m = hits[i];
                                    final q = queryCtrl.text.trim();
                                    return ListTile(
                                      title: Text(
                                        _convertLabel(
                                          m.chapterTitle,
                                          scriptMode,
                                        ),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          fontSize: 13.5,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                      subtitle: Padding(
                                        padding: const EdgeInsets.only(top: 3),
                                        child: _buildHighlightedText(
                                          _convertLabel(m.snippet, scriptMode),
                                          _convertLabel(q, scriptMode),
                                          TextStyle(
                                            fontSize: 12.5,
                                            color: scheme.onSurfaceVariant,
                                          ),
                                          scheme.primary.withValues(alpha: 0.22),
                                          maxLines: 2,
                                        ),
                                      ),
                                      onTap: () {
                                        Navigator.pop(ctx);
                                        _toggleHud(false);
                                        _loadChapter(
                                          m.chapterIndex,
                                          targetBlockIndex: m.paragraphIndex,
                                          highlightQuery:
                                              _convertLabel(q, scriptMode),
                                        );
                                      },
                                    );
                                  },
                                ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  Future<void> _openTocSheet() async {
    final toc = _toc;
    if (toc == null) return;
    final scriptMode = widget.appState.global.novelScriptMode;
    bool reverse = false;
    String filterQuery = '';
    const double itemHeight = 46.0;
    final tocListCtrl = ScrollController(
      initialScrollOffset: math.max(0.0, (_chapterIndex - 3) * itemHeight),
    );

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          final scheme = Theme.of(ctx).colorScheme;
          final all = toc.chapters;
          final List<NovelChapterMeta> filtered;
          if (filterQuery.isEmpty) {
            filtered = reverse ? all.reversed.toList() : all;
          } else {
            final q = filterQuery.toLowerCase();
            final hits = all
                .where((c) =>
                    c.title.toLowerCase().contains(q) ||
                    _convertLabel(c.title, scriptMode).toLowerCase().contains(q))
                .toList();
            filtered = reverse ? hits.reversed.toList() : hits;
          }

          return DefaultTabController(
            length: 2,
            child: DraggableScrollableSheet(
              expand: false,
              initialChildSize: 0.72,
              maxChildSize: 0.92,
              builder: (_, _) => Column(
                children: [
                  const TabBar(
                    tabs: [
                      Tab(text: '目录'),
                      Tab(text: '书签'),
                    ],
                  ),
                  Expanded(
                    child: TabBarView(
                      children: [
                        Column(
                          children: [
                            Padding(
                              padding:
                                  const EdgeInsets.fromLTRB(16, 10, 12, 8),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: SizedBox(
                                      height: 36,
                                      child: TextField(
                                        onChanged: (v) => setModalState(
                                            () => filterQuery = v.trim()),
                                        decoration: InputDecoration(
                                          hintText: '筛选 ${all.length} 章目录',
                                          prefixIcon: const Icon(
                                            Icons.search_rounded,
                                            size: 17,
                                          ),
                                          isDense: true,
                                          contentPadding:
                                              const EdgeInsets.symmetric(
                                            vertical: 6,
                                          ),
                                          border: OutlineInputBorder(
                                            borderRadius:
                                                BorderRadius.circular(18),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  IconButton(
                                    tooltip: reverse ? '切换正序' : '切换倒序',
                                    icon: Icon(
                                      reverse
                                          ? Icons.arrow_upward_rounded
                                          : Icons.arrow_downward_rounded,
                                      size: 20,
                                    ),
                                    onPressed: () {
                                      setModalState(() => reverse = !reverse);
                                      if (tocListCtrl.hasClients) {
                                        tocListCtrl.jumpTo(0);
                                      }
                                    },
                                  ),
                                  IconButton(
                                    tooltip: '定位当前章',
                                    icon: const Icon(
                                      Icons.my_location_rounded,
                                      size: 19,
                                    ),
                                    onPressed: () {
                                      final pos = filtered.indexWhere(
                                        (c) => c.index == _chapterIndex,
                                      );
                                      if (pos >= 0 && tocListCtrl.hasClients) {
                                        tocListCtrl.animateTo(
                                          math.max(0.0, (pos - 2) * itemHeight),
                                          duration: AioMotion.medium,
                                          curve: AioMotion.smooth,
                                        );
                                      }
                                    },
                                  ),
                                ],
                              ),
                            ),
                            const Divider(height: 1),
                            Expanded(
                              child: ListView.builder(
                                controller: tocListCtrl,
                                itemExtent: itemHeight,
                                itemCount: filtered.length,
                                itemBuilder: (_, i) {
                                  final ch = filtered[i];
                                  final active = ch.index == _chapterIndex;
                                  return ListTile(
                                    dense: true,
                                    title: Text(
                                      _convertLabel(ch.title, scriptMode),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontWeight: active
                                            ? FontWeight.w600
                                            : FontWeight.w400,
                                        color: active ? scheme.primary : null,
                                      ),
                                    ),
                                    trailing: active
                                        ? Icon(
                                            Icons.bookmark_rounded,
                                            size: 16,
                                            color: scheme.primary,
                                          )
                                        : null,
                                    onTap: () {
                                      Navigator.pop(ctx);
                                      _toggleHud(false);
                                      _loadChapter(ch.index);
                                    },
                                  );
                                },
                              ),
                            ),
                          ],
                        ),
                        ListenableBuilder(
                          listenable: widget.appState,
                          builder: (_, _) {
                            final bms = widget
                                    .appState.novelBookmarks[widget.novel.id] ??
                                [];
                            if (bms.isEmpty) {
                              return const Center(child: Text('暂无书签'));
                            }
                            return ListView.builder(
                              itemCount: bms.length,
                              itemBuilder: (_, i) {
                                final bm = bms[i];
                                return ListTile(
                                  title: Text(
                                    _convertLabel(bm.chapterTitle, scriptMode),
                                    maxLines: 1,
                                  ),
                                  subtitle: Text(
                                    _convertLabel(bm.snippet, scriptMode),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  trailing: IconButton(
                                    icon: const Icon(
                                      Icons.delete_outline,
                                      size: 18,
                                    ),
                                    onPressed: () =>
                                        widget.appState.removeNovelBookmark(
                                      widget.novel.id,
                                      bm.id,
                                    ),
                                  ),
                                  onTap: () {
                                    Navigator.pop(ctx);
                                    _toggleHud(false);
                                    _loadChapter(
                                      bm.chapterIndex,
                                      restoreRatio: bm.scrollRatio,
                                    );
                                  },
                                );
                              },
                            );
                          },
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
    tocListCtrl.dispose();
  }

  Future<void> _openAppearanceSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => ListenableBuilder(
        listenable: widget.appState,
        builder: (_, _) {
          final g = widget.appState.global;
          final isWide = MediaQuery.sizeOf(context).width >= 840;
          return SafeArea(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 22),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    '排版与主题',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      for (final p in NovelReaderPalette.all)
                        Expanded(
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 4),
                            child: InkWell(
                              borderRadius: BorderRadius.circular(12),
                              onTap: () => widget.appState.updateGlobal(
                                g.copyWith(novelThemeId: p.id),
                              ),
                              child: Container(
                                height: 44,
                                decoration: BoxDecoration(
                                  color: p.bg,
                                  borderRadius: BorderRadius.circular(12),
                                  border: Border.all(
                                    color: g.novelThemeId == p.id
                                        ? Theme.of(context).colorScheme.primary
                                        : Colors.grey.withValues(alpha: 0.35),
                                    width: g.novelThemeId == p.id ? 2 : 1,
                                  ),
                                ),
                                alignment: Alignment.center,
                                child: Text(
                                  p.label,
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: p.text,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      const SizedBox(width: 56, child: Text('翻页')),
                      Expanded(
                        child: SegmentedButton<String>(
                          segments: const [
                            ButtonSegment(value: 'scroll', label: Text('上下滚动')),
                            ButtonSegment(value: 'paged', label: Text('左右分页')),
                          ],
                          selected: {g.novelPageMode},
                          onSelectionChanged: (s) {
                            final ratio = _currentProgressRatio();
                            widget.appState.updateGlobal(
                              g.copyWith(novelPageMode: s.first),
                            );
                            WidgetsBinding.instance.addPostFrameCallback((_) {
                              if (!mounted) return;
                              if (s.first == 'paged') {
                                final total = _totalSpreads(
                                  _isDualSpread(
                                    widget.appState.global,
                                    MediaQuery.sizeOf(context).width,
                                  ),
                                );
                                _jumpToSpread(
                                  (ratio * math.max(0, total - 1)).round(),
                                );
                              } else if (_scroll.hasClients) {
                                _scroll.jumpTo(
                                  ratio * _scroll.position.maxScrollExtent,
                                );
                              }
                            });
                          },
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      const SizedBox(width: 56, child: Text('繁简')),
                      Expanded(
                        child: SegmentedButton<String>(
                          segments: const [
                            ButtonSegment(value: 'original', label: Text('原文')),
                            ButtonSegment(
                                value: 'simplified', label: Text('简体')),
                            ButtonSegment(
                                value: 'traditional', label: Text('繁体')),
                          ],
                          selected: {g.novelScriptMode},
                          onSelectionChanged: (s) => widget.appState.updateGlobal(
                            g.copyWith(novelScriptMode: s.first),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  _sliderRow(
                    label: '字号',
                    value: g.novelFontSize,
                    min: 14,
                    max: 28,
                    divisions: 14,
                    display: '${g.novelFontSize.round()}',
                    onChanged: (v) => widget.appState.updateGlobal(
                      g.copyWith(novelFontSize: v),
                    ),
                  ),
                  _sliderRow(
                    label: '行距',
                    value: g.novelLineHeight,
                    min: 1.4,
                    max: 2.4,
                    divisions: 10,
                    display: g.novelLineHeight.toStringAsFixed(1),
                    onChanged: (v) => widget.appState.updateGlobal(
                      g.copyWith(novelLineHeight: v),
                    ),
                  ),
                  _sliderRow(
                    label: '段距',
                    value: g.novelParagraphSpacing.clamp(0.3, 1.4),
                    min: 0.3,
                    max: 1.4,
                    divisions: 11,
                    display: g.novelParagraphSpacing.toStringAsFixed(1),
                    onChanged: (v) => widget.appState.updateGlobal(
                      g.copyWith(novelParagraphSpacing: v),
                    ),
                  ),
                  _sliderRow(
                    label: '边距',
                    value: g.novelHorizontalPadding,
                    min: 12,
                    max: 48,
                    divisions: 9,
                    display: '${g.novelHorizontalPadding.round()}',
                    onChanged: (v) => widget.appState.updateGlobal(
                      g.copyWith(novelHorizontalPadding: v),
                    ),
                  ),
                  const SizedBox(height: 4),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    title: const Text('首行缩进'),
                    value: g.novelFirstLineIndent,
                    onChanged: (v) => widget.appState.updateGlobal(
                      g.copyWith(novelFirstLineIndent: v),
                    ),
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    title: const Text('底部极简状态栏'),
                    value: g.novelShowStatusBar,
                    onChanged: (v) => widget.appState.updateGlobal(
                      g.copyWith(novelShowStatusBar: v),
                    ),
                  ),
                  if (isWide)
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      title: const Text('宽屏双栏对开分页'),
                      value: g.novelDualColumnWide,
                      onChanged: (v) => widget.appState.updateGlobal(
                        g.copyWith(novelDualColumnWide: v),
                      ),
                    ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _sliderRow({
    required String label,
    required double value,
    required double min,
    required double max,
    required int divisions,
    required String display,
    required ValueChanged<double> onChanged,
  }) {
    return Row(
      children: [
        SizedBox(width: 56, child: Text(label)),
        Expanded(
          child: Slider(
            value: value.clamp(min, max),
            min: min,
            max: max,
            divisions: divisions,
            label: display,
            onChanged: onChanged,
          ),
        ),
        SizedBox(width: 34, child: Text(display)),
      ],
    );
  }

  Widget _buildHighlightedText(
    String text,
    String? query,
    TextStyle style,
    Color highlightBg, {
    int? maxLines,
  }) {
    if (query == null || query.isEmpty) {
      return Text(
        text,
        style: style,
        maxLines: maxLines,
        overflow: maxLines != null ? TextOverflow.ellipsis : null,
      );
    }
    final lowerText = text.toLowerCase();
    final lowerQ = query.toLowerCase();
    if (!lowerText.contains(lowerQ)) {
      return Text(
        text,
        style: style,
        maxLines: maxLines,
        overflow: maxLines != null ? TextOverflow.ellipsis : null,
      );
    }
    final spans = <TextSpan>[];
    var start = 0;
    while (true) {
      final idx = lowerText.indexOf(lowerQ, start);
      if (idx < 0) {
        if (start < text.length) {
          spans.add(TextSpan(text: text.substring(start)));
        }
        break;
      }
      if (idx > start) {
        spans.add(TextSpan(text: text.substring(start, idx)));
      }
      spans.add(
        TextSpan(
          text: text.substring(idx, idx + query.length),
          style: TextStyle(
            backgroundColor: highlightBg,
            fontWeight: FontWeight.w600,
          ),
        ),
      );
      start = idx + query.length;
    }
    return Text.rich(
      TextSpan(style: style, children: spans),
      maxLines: maxLines,
      overflow: maxLines != null ? TextOverflow.ellipsis : TextOverflow.clip,
    );
  }

  /// Paginates current chapter into pixel-accurate single pages for horizontal paged & dual-spread modes.
  void _ensurePaginatedLayout({
    required double colWidth,
    required double colHeight,
    required GlobalSettings g,
    required NovelReaderPalette palette,
    required TextScaler textScaler,
  }) {
    final key =
        '$_cachedScriptKey:${colWidth.round()}x${colHeight.round()}:${g.novelFontSize}:${g.novelLineHeight}:${g.novelParagraphSpacing}:${g.novelFirstLineIndent}';
    if (_layoutCacheKey == key) return;
    _layoutCacheKey = key;

    final bodyStyle = TextStyle(
      color: palette.text,
      fontSize: g.novelFontSize,
      height: g.novelLineHeight,
      letterSpacing: 0.25,
    );
    final headingStyle = TextStyle(
      color: palette.text,
      fontSize: g.novelFontSize + 2,
      fontWeight: FontWeight.w600,
      height: 1.45,
    );
    final titleStyle = TextStyle(
      color: palette.text,
      fontSize: g.novelFontSize + 5,
      fontWeight: FontWeight.w600,
      height: 1.4,
    );
    final paraGap = g.novelFontSize * g.novelParagraphSpacing;
    final usableH = math.max(120.0, colHeight);
    final usableW = math.max(120.0, colWidth);

    final pages = <List<_PageItem>>[];
    var curPage = <_PageItem>[];
    var curH = 0.0;

    void flushPage() {
      if (curPage.isNotEmpty) {
        pages.add(curPage);
        curPage = <_PageItem>[];
        curH = 0.0;
      }
    }

    double measureTextHeight(String text, TextStyle style) {
      final tp = TextPainter(
        text: TextSpan(text: text, style: style),
        textDirection: TextDirection.ltr,
        textScaler: textScaler,
      )..layout(maxWidth: usableW);
      final h = tp.height;
      tp.dispose();
      return h;
    }

    // Chapter title at top of page 1
    if (_displayTitle.isNotEmpty) {
      final th = measureTextHeight(_displayTitle, titleStyle) + 20.0;
      curPage.add(_PageItem(
        origBlockIndex: -1,
        kind: 'chapter_title',
        text: _displayTitle,
      ));
      curH += th;
    }

    for (final blk in _displayBlocks) {
      if (blk.kind == 'image') {
        final imgH = math.min(usableH * 0.62, usableW * 0.72) + 24.0;
        if (curH + imgH > usableH && curPage.isNotEmpty) {
          flushPage();
        }
        curPage.add(_PageItem(
          origBlockIndex: blk.origIndex,
          kind: 'image',
          text: blk.value,
          alt: blk.alt,
        ));
        curH += imgH;
        continue;
      }

      final isHeading = blk.kind == 'heading';
      final style = isHeading ? headingStyle : bodyStyle;
      final prefix = (!isHeading && g.novelFirstLineIndent) ? '　　' : '';
      var remaining = '$prefix${blk.value}';
      var isFirstChunk = true;

      while (remaining.isNotEmpty) {
        final tp = TextPainter(
          text: TextSpan(text: remaining, style: style),
          textDirection: TextDirection.ltr,
          textScaler: textScaler,
        )..layout(maxWidth: usableW);

        final avail = usableH - curH;
        if (tp.height + paraGap <= avail) {
          curPage.add(_PageItem(
            origBlockIndex: blk.origIndex,
            kind: isHeading ? 'heading' : 'text',
            text: remaining,
            indent: isFirstChunk && !isHeading && g.novelFirstLineIndent,
          ));
          curH += tp.height + paraGap;
          tp.dispose();
          break;
        }

        final lines = tp.computeLineMetrics();
        if (lines.isEmpty) {
          tp.dispose();
          break;
        }
        final singleLineH = lines.first.height;
        if (avail < singleLineH * 1.15 && curPage.isNotEmpty) {
          tp.dispose();
          flushPage();
          continue;
        }

        // Find the last character offset that fits cleanly within `avail` height
        final pos = tp.getPositionForOffset(
          Offset(usableW, math.max(0.0, avail - singleLineH * 0.35)),
        );
        var cut = pos.offset;
        if (cut <= 0) {
          // Force at least one line on an empty page so loop always terminates
          final firstLineEnd = tp
              .getPositionForOffset(Offset(usableW, singleLineH * 0.5))
              .offset;
          cut = math.max(1, firstLineEnd);
        }
        if (cut >= remaining.length) {
          curPage.add(_PageItem(
            origBlockIndex: blk.origIndex,
            kind: isHeading ? 'heading' : 'text',
            text: remaining,
            indent: isFirstChunk && !isHeading && g.novelFirstLineIndent,
          ));
          curH += tp.height + paraGap;
          tp.dispose();
          break;
        }

        final chunk = remaining.substring(0, cut);
        remaining = remaining.substring(cut).trimLeft();
        tp.dispose();

        curPage.add(_PageItem(
          origBlockIndex: blk.origIndex,
          kind: isHeading ? 'heading' : 'text',
          text: chunk,
          indent: isFirstChunk && !isHeading && g.novelFirstLineIndent,
        ));
        isFirstChunk = false;
        flushPage();
      }
    }

    flushPage();
    if (pages.isEmpty) {
      pages.add(const []);
    }
    _pages = pages;

    final dual = _isDualSpread(g, MediaQuery.sizeOf(context).width);
    final totalSpreads = _totalSpreads(dual);
    if (_pendingScrollToLastSpread) {
      _pendingScrollToLastSpread = false;
      _currentSpreadIdx = math.max(0, totalSpreads - 1);
    } else if (_currentSpreadIdx >= totalSpreads) {
      _currentSpreadIdx = math.max(0, totalSpreads - 1);
    }
  }

  /// Classic 3x3 (9-grid) reader tap zones:
  /// - Previous page (4 cells): Top-Left, Top-Center, Top-Right, Middle-Left
  /// - Next page (4 cells): Bottom-Left, Bottom-Center, Bottom-Right, Middle-Right
  /// - Toggle settings/HUD (center 1 cell): Middle-Center
  void _handleCanvasTap(TapUpDetails details, Size viewportSize) {
    if (_showHud) {
      _toggleHud(false);
      return;
    }
    final x = details.localPosition.dx;
    final y = details.localPosition.dy;
    final w = viewportSize.width;
    final h = viewportSize.height;

    final inTopRow = y < h / 3;
    final inBottomRow = y > h * 2 / 3;
    final inLeftCol = x < w / 3;
    final inRightCol = x > w * 2 / 3;

    if (inTopRow || (!inBottomRow && inLeftCol)) {
      _turnPage(-1);
    } else if (inBottomRow || inRightCol) {
      _turnPage(1);
    } else {
      _toggleHud(true);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([widget.appState, widget.music]),
      builder: (context, _) {
        final g = widget.appState.global;
        final palette = NovelReaderPalette.byId(g.novelThemeId);
        final isDarkCanvas = palette.id == 'ink';
        WindowChrome.sync(
          isDark: isDarkCanvas,
          bg: palette.bg,
          text: palette.text,
          border: palette.surface,
        );
        final totalChapters = _toc?.chapters.length ?? 0;
        if (_chapter != null) {
          _ensureDisplayBlocks(_chapter!, g.novelScriptMode);
        }

        final size = MediaQuery.sizeOf(context);
        final isPaged = _isPagedMode(g, size.width);
        final dualSpread = _isDualSpread(g, size.width);

        final contentWidget = KeyboardListener(
          focusNode: _focus,
          autofocus: true,
          onKeyEvent: _handleKey,
          child: Scaffold(
            backgroundColor: palette.bg,
            body: Stack(
              children: [
                // Reading canvas with vertical Top / Middle / Bottom thirds tap zones
                GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  onTapUp: (details) => _handleCanvasTap(details, size),
                  child: SafeArea(
                    child: Column(
                      children: [
                        Expanded(
                          child: _loading
                              ? Center(
                                  child: CircularProgressIndicator(
                                    color: palette.muted,
                                    strokeWidth: 2,
                                  ),
                                )
                              : _error != null
                                  ? Center(
                                      child: Padding(
                                        padding: const EdgeInsets.all(24),
                                        child: Text(
                                          '读取失败：$_error',
                                          style: TextStyle(color: palette.text),
                                        ),
                                      ),
                                    )
                                  : isPaged
                                      ? _buildPagedBody(
                                          palette,
                                          g,
                                          totalChapters,
                                          dualSpread,
                                        )
                                      : _buildScrollBody(
                                          palette,
                                          g,
                                          totalChapters,
                                        ),
                        ),
                        if (g.novelShowStatusBar && !_loading && _chapter != null)
                          _buildBottomStatusBar(
                            palette,
                            totalChapters,
                            isPaged,
                            dualSpread,
                          ),
                      ],
                    ),
                  ),
                ),

                // Remote progress sync jump pill
                if (_remoteAhead != null && !_showHud)
                  Positioned(
                    left: 16,
                    right: 16,
                    bottom: 34,
                    child: Center(
                      child: Material(
                        color: palette.surface.withValues(alpha: 0.96),
                        elevation: 4,
                        borderRadius: BorderRadius.circular(24),
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(14, 6, 6, 6),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(
                                Icons.sync_rounded,
                                size: 16,
                                color: Color(0xFF0A84FF),
                              ),
                              const SizedBox(width: 8),
                              Text(
                                '其他设备已读至 第 ${_remoteAhead!.chapterIndex + 1} 章',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: palette.text,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                              const SizedBox(width: 6),
                              TextButton(
                                style: TextButton.styleFrom(
                                  visualDensity: VisualDensity.compact,
                                ),
                                onPressed: () {
                                  final target = _remoteAhead!;
                                  _lastLocalSavedMs = target.updatedAtMs;
                                  setState(() => _remoteAhead = null);
                                  _loadChapter(
                                    target.chapterIndex,
                                    restoreRatio: target.scrollRatio,
                                    markDirty: false,
                                  );
                                },
                                child: const Text('跳转'),
                              ),
                              IconButton(
                                visualDensity: VisualDensity.compact,
                                icon: Icon(
                                  Icons.close_rounded,
                                  size: 16,
                                  color: palette.muted,
                                ),
                                onPressed: () {
                                  setState(() {
                                    _dismissedRemoteMs =
                                        _remoteAhead!.updatedAtMs;
                                    _remoteAhead = null;
                                  });
                                },
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),

                // Top HUD
                AnimatedPositioned(
                  duration: AioMotion.fast,
                  curve: AioMotion.smooth,
                  top: _showHud ? 0 : -110,
                  left: 0,
                  right: 0,
                  child: Container(
                    color: palette.surface.withValues(alpha: 0.96),
                    child: SafeArea(
                      bottom: false,
                      child: SizedBox(
                        height: 54,
                        child: Row(
                          children: [
                            IconButton(
                              icon: Icon(
                                Icons.arrow_back_rounded,
                                color: palette.text,
                              ),
                              onPressed: () => Navigator.pop(context),
                            ),
                            Expanded(
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    _convertLabel(
                                      widget.novel.title,
                                      g.novelScriptMode,
                                    ),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: palette.text,
                                      fontSize: 15,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  if (_chapter != null)
                                    Text(
                                      _displayTitle,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: palette.muted,
                                        fontSize: 11.5,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                            IconButton(
                              tooltip: '全文搜索',
                              icon: Icon(
                                Icons.search_rounded,
                                color: palette.text,
                              ),
                              onPressed: _openSearchSheet,
                            ),
                            IconButton(
                              tooltip: '添加书签',
                              icon: Icon(
                                Icons.bookmark_add_outlined,
                                color: palette.text,
                              ),
                              onPressed: _addBookmark,
                            ),
                            IconButton(
                              tooltip: '目录与书签',
                              icon: Icon(
                                Icons.list_rounded,
                                color: palette.text,
                              ),
                              onPressed: _openTocSheet,
                            ),
                            IconButton(
                              tooltip: '排版与主题',
                              icon: Icon(
                                Icons.text_fields_rounded,
                                color: palette.text,
                              ),
                              onPressed: _openAppearanceSheet,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),

                // Bottom HUD (with embedded MiniPlayerBar for seamless read + music!)
                AnimatedPositioned(
                  duration: AioMotion.fast,
                  curve: AioMotion.smooth,
                  bottom: _showHud ? 0 : -220,
                  left: 0,
                  right: 0,
                  child: Container(
                    color: palette.surface.withValues(alpha: 0.96),
                    child: SafeArea(
                      top: false,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (widget.music.currentTrack != null) ...[
                              MiniPlayerBar(
                                appState: widget.appState,
                                music: widget.music,
                                compact: true,
                              ),
                              const SizedBox(height: 8),
                            ],
                            Row(
                              children: [
                                TextButton(
                                  onPressed: _chapterIndex > 0
                                      ? () => _loadChapter(_chapterIndex - 1)
                                      : null,
                                  child: Text(
                                    '上一章',
                                    style: TextStyle(color: palette.text),
                                  ),
                                ),
                                Expanded(
                                  child: Slider(
                                    value: _chapterIndex.toDouble().clamp(
                                          0,
                                          (totalChapters - 1)
                                              .clamp(0, 999999)
                                              .toDouble(),
                                        ),
                                    min: 0,
                                    max: (totalChapters - 1)
                                        .clamp(1, 999999)
                                        .toDouble(),
                                    onChanged: totalChapters > 1
                                        ? (v) => _loadChapter(v.round())
                                        : null,
                                  ),
                                ),
                                TextButton(
                                  onPressed: _chapterIndex + 1 < totalChapters
                                      ? () => _loadChapter(_chapterIndex + 1)
                                      : null,
                                  child: Text(
                                    '下一章',
                                    style: TextStyle(color: palette.text),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );

        if (Platform.isAndroid) {
          return AnnotatedRegion<SystemUiOverlayStyle>(
            value: WindowChrome.androidOverlayStyle(isDark: isDarkCanvas),
            child: contentWidget,
          );
        }
        return contentWidget;
      },
    );
  }

  Widget _buildBottomStatusBar(
    NovelReaderPalette palette,
    int totalChapters,
    bool isPaged,
    bool dualSpread,
  ) {
    final ratio = _currentProgressRatio();
    final overallPct = totalChapters > 0
        ? (((_chapterIndex + ratio) / totalChapters).clamp(0.0, 1.0) * 100)
            .toStringAsFixed(1)
        : '0.0';
    final rightLabel = isPaged
        ? '${_currentSpreadIdx + 1}/${_totalSpreads(dualSpread)} · $overallPct% · $_clockText'
        : '$overallPct% · $_clockText';
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 4, 18, 8),
      child: Row(
        children: [
          Expanded(
            child: Text(
              _displayTitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                color: palette.muted.withValues(alpha: 0.78),
              ),
            ),
          ),
          const SizedBox(width: 12),
          Text(
            rightLabel,
            style: TextStyle(
              fontSize: 11,
              color: palette.muted.withValues(alpha: 0.78),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildInlineImage(
    String href,
    String alt,
    NovelReaderPalette palette, {
    double? maxHeight,
  }) {
    _ensureEpubImageLoaded(href);
    final bytes = _epubImageCache[href];
    if (bytes == null) {
      if (_epubImageCache.containsKey(href)) {
        return const SizedBox.shrink();
      }
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: Center(
          child: SizedBox(
            width: 20,
            height: 20,
            child: CircularProgressIndicator(
              strokeWidth: 1.8,
              color: palette.muted,
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          GestureDetector(
            onTap: () => _openImageLightbox(bytes, alt),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: ConstrainedBox(
                constraints: BoxConstraints(maxHeight: maxHeight ?? 420),
                child: Image.memory(bytes, fit: BoxFit.contain),
              ),
            ),
          ),
          if (alt.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              alt,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 11.5, color: palette.muted),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildScrollBody(
    NovelReaderPalette palette,
    GlobalSettings g,
    int totalChapters,
  ) {
    final ch = _chapter;
    if (ch == null) return const SizedBox.shrink();

    final hasNext = _chapterIndex + 1 < totalChapters;
    final paraGap = g.novelFontSize * g.novelParagraphSpacing;
    final bodyStyle = TextStyle(
      color: palette.text,
      fontSize: g.novelFontSize,
      height: g.novelLineHeight,
      letterSpacing: 0.25,
    );
    final headingStyle = TextStyle(
      color: palette.text,
      fontSize: g.novelFontSize + 2,
      fontWeight: FontWeight.w600,
      height: 1.45,
    );
    final highlightBg = const Color(0xFFFFB300).withValues(alpha: 0.34);

    return NotificationListener<ScrollNotification>(
      onNotification: (n) {
        if (!hasNext) return false;
        if (n is OverscrollNotification &&
            n.overscroll > 0 &&
            n.metrics.pixels >= n.metrics.maxScrollExtent - 2) {
          _bottomOverscrollAccum += n.overscroll;
          if (_bottomOverscrollAccum >= 84) {
            _trySeamlessNextChapter();
          }
        } else if (n is ScrollUpdateNotification) {
          if (n.metrics.pixels > n.metrics.maxScrollExtent + 64 &&
              n.dragDetails != null) {
            _trySeamlessNextChapter();
          } else if (n.metrics.pixels < n.metrics.maxScrollExtent - 24) {
            _bottomOverscrollAccum = 0.0;
          }
        } else if (n is ScrollEndNotification) {
          _bottomOverscrollAccum = 0.0;
        }
        return false;
      },
      child: ListView(
        controller: _scroll,
        physics: const BouncingScrollPhysics(
          parent: AlwaysScrollableScrollPhysics(),
        ),
        padding: EdgeInsets.symmetric(
          horizontal: g.novelHorizontalPadding,
          vertical: 24,
        ),
        children: [
          Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 740),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _displayTitle,
                    style: TextStyle(
                      color: palette.text,
                      fontSize: g.novelFontSize + 5,
                      fontWeight: FontWeight.w600,
                      height: 1.4,
                    ),
                  ),
                  const SizedBox(height: 22),
                  for (final blk in _displayBlocks)
                    if (blk.kind == 'image')
                      _buildInlineImage(blk.value, blk.alt, palette)
                    else
                      GestureDetector(
                        key: _highlightBlockIdx == blk.origIndex
                            ? (_blockKeys[blk.origIndex] ??= GlobalKey())
                            : null,
                        onLongPress: () => _showParagraphActions(blk.value),
                        child: Padding(
                          padding: EdgeInsets.only(bottom: paraGap),
                          child: _buildHighlightedText(
                            (blk.kind == 'text' && g.novelFirstLineIndent)
                                ? '　　${blk.value}'
                                : blk.value,
                            _highlightQuery,
                            blk.kind == 'heading' ? headingStyle : bodyStyle,
                            highlightBg,
                          ),
                        ),
                      ),
                  const SizedBox(height: 26),
                  Divider(color: palette.muted.withValues(alpha: 0.25)),
                  const SizedBox(height: 16),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      OutlinedButton.icon(
                        onPressed: _chapterIndex > 0
                            ? () => _loadChapter(_chapterIndex - 1)
                            : null,
                        icon: const Icon(Icons.chevron_left_rounded),
                        label: const Text('上一章'),
                      ),
                      Text(
                        '${_chapterIndex + 1} / $totalChapters',
                        style: TextStyle(fontSize: 12.5, color: palette.muted),
                      ),
                      FilledButton.tonalIcon(
                        onPressed: hasNext
                            ? () => _loadChapter(_chapterIndex + 1)
                            : null,
                        icon: const Icon(Icons.chevron_right_rounded),
                        label: const Text('下一章'),
                      ),
                    ],
                  ),
                  if (hasNext) ...[
                    const SizedBox(height: 14),
                    Center(
                      child: Text(
                        '继续上滑进入下一章',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: palette.muted.withValues(alpha: 0.7),
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(height: 44),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPagedBody(
    NovelReaderPalette palette,
    GlobalSettings g,
    int totalChapters,
    bool dualSpread,
  ) {
    final ch = _chapter;
    if (ch == null) return const SizedBox.shrink();

    return LayoutBuilder(
      builder: (context, constraints) {
        final padH = g.novelHorizontalPadding;
        const padV = 18.0;
        const gutter = 46.0;
        final maxSpreadW = dualSpread ? 1160.0 : 740.0;
        final contentW = math.min(
          maxSpreadW,
          math.max(200.0, constraints.maxWidth - padH * 2),
        );
        final colW = dualSpread ? (contentW - gutter) / 2 : contentW;
        final colH = math.max(180.0, constraints.maxHeight - padV * 2);

        _ensurePaginatedLayout(
          colWidth: colW,
          colHeight: colH,
          g: g,
          palette: palette,
          textScaler: MediaQuery.textScalerOf(context),
        );

        final spreadCount = _totalSpreads(dualSpread);
        _pageCtrl ??= PageController(initialPage: _currentSpreadIdx);

        final paraGap = g.novelFontSize * g.novelParagraphSpacing;
        final bodyStyle = TextStyle(
          color: palette.text,
          fontSize: g.novelFontSize,
          height: g.novelLineHeight,
          letterSpacing: 0.25,
        );
        final headingStyle = TextStyle(
          color: palette.text,
          fontSize: g.novelFontSize + 2,
          fontWeight: FontWeight.w600,
          height: 1.45,
        );
        final titleStyle = TextStyle(
          color: palette.text,
          fontSize: g.novelFontSize + 5,
          fontWeight: FontWeight.w600,
          height: 1.4,
        );
        final highlightBg = const Color(0xFFFFB300).withValues(alpha: 0.34);

        Widget buildSinglePage(List<_PageItem> items) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final item in items)
                if (item.kind == 'chapter_title')
                  Padding(
                    padding: const EdgeInsets.only(bottom: 20),
                    child: Text(item.text, style: titleStyle),
                  )
                else if (item.kind == 'image')
                  _buildInlineImage(
                    item.text,
                    item.alt,
                    palette,
                    maxHeight: colH * 0.60,
                  )
                else
                  GestureDetector(
                    onLongPress: () => _showParagraphActions(item.text.trim()),
                    child: Padding(
                      padding: EdgeInsets.only(bottom: paraGap),
                      child: _buildHighlightedText(
                        item.text,
                        _highlightQuery,
                        item.kind == 'heading' ? headingStyle : bodyStyle,
                        highlightBg,
                      ),
                    ),
                  ),
            ],
          );
        }

        return NotificationListener<OverscrollNotification>(
          onNotification: (n) {
            if (n.overscroll > 28 && _chapterIndex + 1 < totalChapters) {
              _trySeamlessNextChapter();
            } else if (n.overscroll < -28 && _chapterIndex > 0) {
              _loadChapter(_chapterIndex - 1, jumpToEndInPaged: true);
            }
            return false;
          },
          child: PageView.builder(
            controller: _pageCtrl,
            itemCount: spreadCount,
            onPageChanged: (idx) {
              setState(() => _currentSpreadIdx = idx);
              _scheduleSaveProgress();
            },
            itemBuilder: (_, spreadIdx) {
              if (!dualSpread) {
                return Center(
                  child: SizedBox(
                    width: colW,
                    height: colH,
                    child: buildSinglePage(_pages[spreadIdx]),
                  ),
                );
              }
              final leftIdx = spreadIdx * 2;
              final rightIdx = leftIdx + 1;
              final leftItems =
                  leftIdx < _pages.length ? _pages[leftIdx] : const <_PageItem>[];
              final rightItems = rightIdx < _pages.length
                  ? _pages[rightIdx]
                  : const <_PageItem>[];
              return Center(
                child: SizedBox(
                  width: contentW,
                  height: colH,
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(width: colW, child: buildSinglePage(leftItems)),
                      SizedBox(
                        width: gutter,
                        child: Center(
                          child: Container(
                            width: 1,
                            height: colH * 0.88,
                            color: palette.muted.withValues(alpha: 0.14),
                          ),
                        ),
                      ),
                      SizedBox(width: colW, child: buildSinglePage(rightItems)),
                    ],
                  ),
                ),
              );
            },
          ),
        );
      },
    );
  }
}

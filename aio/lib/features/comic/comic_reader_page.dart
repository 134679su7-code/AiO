import 'dart:collection';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/theme/aio_theme.dart';
import 'package:aio/core/theme/window_chrome.dart';
import 'package:aio/features/music/mini_player_bar.dart';
import 'package:aio/features/music/music_controller.dart';
import 'package:aio/src/rust/api/media.dart' as rust;
import 'package:aio/src/rust/api/models.dart';

class ComicReaderPage extends StatefulWidget {
  final ComicSeries series;
  final int initialVolumeIndex;
  final AioAppState appState;
  final MusicController music;

  const ComicReaderPage({
    super.key,
    required this.series,
    required this.initialVolumeIndex,
    required this.appState,
    required this.music,
  });

  @override
  State<ComicReaderPage> createState() => _ComicReaderPageState();
}

class _ComicReaderPageState extends State<ComicReaderPage> {
  late int _volumeIndex;
  List<ComicPageInfo> _pages = [];
  bool _loading = true;
  String? _error;

  int _currentPage = 0;
  bool _showHud = false;
  bool _coverOffset = true;
  ThemeData? _parentTheme;

  // Bounded LRU page byte cache (keeps RAM crisp while scrolling large CBZs)
  final LinkedHashMap<int, Uint8List> _pageCache = LinkedHashMap();
  final Set<int> _inFlight = {};
  static const int _maxCachedPages = 24;

  final ScrollController _webtoonScroll = ScrollController();
  final TransformationController _webtoonTransform = TransformationController();
  double _webtoonScale = 1.0;
  int? _pendingWebtoonRestorePage;
  PageController? _pageCtrl;
  final FocusNode _focus = FocusNode();

  ComicVolume get _volume => widget.series.volumes[_volumeIndex];
  String get _mode => widget.appState.effectiveComicMode(widget.series.id);

  @override
  void initState() {
    super.initState();
    _syncSystemUi(immersive: true);
    _volumeIndex = widget.initialVolumeIndex.clamp(
      0,
      widget.series.volumes.length - 1,
    );
    _loadVolume(_volumeIndex, restoreSaved: true);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _parentTheme = Theme.of(context);
  }

  @override
  void dispose() {
    if (_parentTheme != null) {
      WindowChrome.syncFromTheme(_parentTheme!);
    }
    _syncSystemUi(immersive: false);
    _saveProgress();
    _webtoonScroll.dispose();
    _webtoonTransform.dispose();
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

  Future<void> _loadVolume(int volIdx, {bool restoreSaved = false}) async {
    setState(() {
      _volumeIndex = volIdx;
      _loading = true;
      _error = null;
      _pages = [];
      _pageCache.clear();
      _inFlight.clear();
      _currentPage = 0;
    });

    try {
      final list = await rust.listComicPages(
        absPath: _volume.absPath,
        kind: _volume.kind,
      );
      int startPage = 0;
      if (restoreSaved) {
        final saved = widget.appState.comicProgress[widget.series.id];
        if (saved != null && saved.volumeId == _volume.id) {
          startPage = saved.pageIndex.clamp(0, list.isEmpty ? 0 : list.length - 1);
        }
      }
      if (!mounted) return;
      _pageCtrl?.dispose();
      _pageCtrl = PageController(initialPage: _spreadIndexForPage(startPage));
      _webtoonTransform.value = Matrix4.identity();
      _webtoonScale = 1.0;
      _pendingWebtoonRestorePage =
          (_mode == 'webtoon' && startPage > 0) ? startPage : null;
      setState(() {
        _pages = list;
        _currentPage = startPage;
        _loading = false;
      });
      _prefetchAround(startPage);
      _saveProgress();
      if (_pendingWebtoonRestorePage != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _applyPendingWebtoonRestore();
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = e.toString();
          _loading = false;
        });
      }
    }
  }

  int _spreadIndexForPage(int page) {
    if (_mode != 'double') return page;
    if (_coverOffset) {
      return page == 0 ? 0 : ((page - 1) ~/ 2) + 1;
    }
    return page ~/ 2;
  }

  int _spreadCount() {
    if (_pages.isEmpty) return 0;
    if (_mode != 'double') return _pages.length;
    if (_coverOffset) {
      return 1 + ((_pages.length - 1 + 1) ~/ 2);
    }
    return (_pages.length + 1) ~/ 2;
  }

  List<int> _pagesInSpread(int spreadIdx) {
    if (_mode != 'double') return [spreadIdx];
    if (_coverOffset) {
      if (spreadIdx == 0) return [0];
      final first = 1 + (spreadIdx - 1) * 2;
      final res = [first];
      if (first + 1 < _pages.length) res.add(first + 1);
      return res;
    } else {
      final first = spreadIdx * 2;
      final res = [first];
      if (first + 1 < _pages.length) res.add(first + 1);
      return res;
    }
  }

  void _prefetchAround(int center) {
    for (int p = center - 1; p <= center + 4; p++) {
      if (p >= 0 && p < _pages.length) {
        _ensurePageLoaded(p);
      }
    }
  }

  Future<void> _ensurePageLoaded(int pageIdx) async {
    if (_pageCache.containsKey(pageIdx) || _inFlight.contains(pageIdx)) return;
    _inFlight.add(pageIdx);
    final volPath = _volume.absPath;
    final volKind = _volume.kind;
    try {
      final bytes = await rust.readComicPage(
        absPath: volPath,
        kind: volKind,
        pageIndex: pageIdx,
      );
      if (!mounted || _volume.absPath != volPath) return;
      _pageCache.remove(pageIdx);
      _pageCache[pageIdx] = bytes;
      while (_pageCache.length > _maxCachedPages) {
        _pageCache.remove(_pageCache.keys.first);
      }
      setState(() {});
    } catch (_) {
      // Ignore individual decode failure cleanly
    } finally {
      _inFlight.remove(pageIdx);
    }
  }

  void _saveProgress() {
    if (_pages.isEmpty) return;
    widget.appState.saveComicProgress(
      widget.series.id,
      volumeId: _volume.id,
      pageIndex: _currentPage,
      totalPages: _pages.length,
    );
  }

  void _jumpToPage(int page) {
    if (_pages.isEmpty) return;
    final clamped = page.clamp(0, _pages.length - 1);
    setState(() => _currentPage = clamped);
    _prefetchAround(clamped);
    _saveProgress();

    if (_mode == 'webtoon') {
      if (_webtoonScroll.hasClients && _pages.length > 1) {
        final ratio = clamped / (_pages.length - 1);
        _webtoonScroll.jumpTo(ratio * _webtoonScroll.position.maxScrollExtent);
      }
    } else {
      final spread = _spreadIndexForPage(clamped);
      if (_pageCtrl?.hasClients == true) {
        _pageCtrl!.jumpToPage(spread);
      }
    }
  }

  void _applyPendingWebtoonRestore() {
    final page = _pendingWebtoonRestorePage;
    if (page == null || !_webtoonScroll.hasClients || _pages.length <= 1) return;
    final maxExt = _webtoonScroll.position.maxScrollExtent;
    if (maxExt > 0) {
      final ratio = (page / (_pages.length - 1)).clamp(0.0, 1.0);
      _webtoonScroll.jumpTo(ratio * maxExt);
      _pendingWebtoonRestorePage = null;
    }
  }

  void _switchMode(String newMode) {
    widget.appState.setComicModeOverride(widget.series.id, newMode);
    _pageCtrl?.dispose();
    _pageCtrl = PageController(initialPage: _spreadIndexForPage(_currentPage));
    if (newMode == 'webtoon' && _currentPage > 0) {
      _pendingWebtoonRestorePage = _currentPage;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _applyPendingWebtoonRestore();
      });
    }
    setState(() {});
  }

  void _toggleCoverOffset() {
    setState(() {
      _coverOffset = !_coverOffset;
      _pageCtrl?.dispose();
      _pageCtrl = PageController(initialPage: _spreadIndexForPage(_currentPage));
    });
  }

  Future<void> _confirmDeleteCurrentChapter() async {
    final vol = _volume;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除当前章节？'),
        content: Text(
          widget.appState.global.useLocalTrash
              ? '将把当前章节「${vol.title}」移入本地 .trash 缓冲（便于替换为正常文件），不影响其他章节。'
              : '将永久删除当前章节「${vol.relPath}」，不影响其他章节。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除此章'),
          ),
        ],
      ),
    );
    if (ok == true) {
      final deleted = await widget.appState.deleteItem(vol.absPath);
      if (deleted && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已删除章节「${vol.title}」')),
        );
        Navigator.pop(context);
      }
    }
  }

  Future<void> _openChapterPicker() async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.55,
        maxChildSize: 0.85,
        builder: (_, scrollCtrl) => Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
              child: Row(
                children: [
                  Text(
                    '章节目录（共 ${widget.series.volumes.length} 话）',
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
            const Divider(),
            Expanded(
              child: ListView.builder(
                controller: scrollCtrl,
                itemCount: widget.series.volumes.length,
                itemBuilder: (_, i) {
                  final v = widget.series.volumes[i];
                  final active = i == _volumeIndex;
                  return ListTile(
                    dense: true,
                    title: Text(
                      v.title,
                      style: TextStyle(
                        fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                        color: active
                            ? Theme.of(context).colorScheme.primary
                            : null,
                      ),
                    ),
                    subtitle: Text('${v.pageCount} 页'),
                    onTap: () {
                      Navigator.pop(ctx);
                      if (i != _volumeIndex) {
                        _loadVolume(i);
                      }
                    },
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _handleKey(KeyEvent event) {
    if (event is! KeyDownEvent) return;
    final key = event.logicalKey;
    if (_mode == 'webtoon') {
      if (key == LogicalKeyboardKey.arrowDown || key == LogicalKeyboardKey.space) {
        if (_webtoonScroll.hasClients) {
          final target = (_webtoonScroll.offset + 520).clamp(
            0.0,
            _webtoonScroll.position.maxScrollExtent,
          );
          _webtoonScroll.animateTo(
            target,
            duration: AioMotion.fast,
            curve: AioMotion.smooth,
          );
        }
      } else if (key == LogicalKeyboardKey.arrowUp) {
        if (_webtoonScroll.hasClients) {
          final target = (_webtoonScroll.offset - 520).clamp(
            0.0,
            _webtoonScroll.position.maxScrollExtent,
          );
          _webtoonScroll.animateTo(
            target,
            duration: AioMotion.fast,
            curve: AioMotion.smooth,
          );
        }
      }
    } else {
      if (key == LogicalKeyboardKey.arrowRight || key == LogicalKeyboardKey.space) {
        _pageCtrl?.nextPage(duration: AioMotion.fast, curve: AioMotion.smooth);
      } else if (key == LogicalKeyboardKey.arrowLeft) {
        _pageCtrl?.previousPage(duration: AioMotion.fast, curve: AioMotion.smooth);
      }
    }

    if (key == LogicalKeyboardKey.escape) {
      if (_showHud) {
        _toggleHud(false);
      } else {
        Navigator.pop(context);
      }
    }
  }

  Widget _buildPageImage(int pageIdx, {BoxFit fit = BoxFit.fitWidth}) {
    _ensurePageLoaded(pageIdx);
    final bytes = _pageCache[pageIdx];
    if (bytes == null) {
      return const SizedBox(
        height: 420,
        child: Center(
          child: SizedBox(
            width: 24,
            height: 24,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: Colors.white54,
            ),
          ),
        ),
      );
    }
    return Image.memory(
      bytes,
      fit: fit,
      gaplessPlayback: true,
      filterQuality: FilterQuality.medium,
    );
  }

  Widget _buildWebtoonView() {
    final screenW = MediaQuery.sizeOf(context).width;
    final maxColWidth = screenW >= 900 ? 920.0 : screenW;

    return GestureDetector(
      onDoubleTap: () {
        if (_webtoonScale > 1.05) {
          _webtoonTransform.value = Matrix4.identity();
          setState(() => _webtoonScale = 1.0);
        } else {
          _webtoonTransform.value = Matrix4.diagonal3Values(2.0, 2.0, 1.0);
          setState(() => _webtoonScale = 2.0);
        }
      },
      child: InteractiveViewer(
        transformationController: _webtoonTransform,
        panEnabled: _webtoonScale > 1.02,
        scaleEnabled: true,
        minScale: 1.0,
        maxScale: 3.0,
        onInteractionEnd: (_) {
          final nextScale = _webtoonTransform.value.getMaxScaleOnAxis();
          if ((nextScale - _webtoonScale).abs() > 0.01) {
            setState(() => _webtoonScale = nextScale);
          }
        },
        child: NotificationListener<ScrollNotification>(
        onNotification: (n) {
          if (n is ScrollUpdateNotification &&
              _webtoonScroll.hasClients &&
              _pages.length > 1) {
            final maxExt = _webtoonScroll.position.maxScrollExtent;
            if (maxExt > 0) {
              final approx =
                  ((_webtoonScroll.offset / maxExt) * (_pages.length - 1))
                      .round()
                      .clamp(0, _pages.length - 1);
              if (approx != _currentPage) {
                setState(() => _currentPage = approx);
                _prefetchAround(approx);
                _saveProgress();
              }
            }
          }
          return false;
        },
        child: ListView.builder(
          controller: _webtoonScroll,
          padding: EdgeInsets.zero,
          itemCount: _pages.length + 1,
          itemBuilder: (_, i) {
            if (i == _pages.length) {
              // Seamless next volume footer
              final hasNext = _volumeIndex + 1 < widget.series.volumes.length;
              return Padding(
                padding: const EdgeInsets.symmetric(vertical: 48, horizontal: 24),
                child: Column(
                  children: [
                    Text(
                      '— 本话完（共 ${_pages.length} 页）—',
                      style: const TextStyle(color: Colors.white54, fontSize: 13),
                    ),
                    const SizedBox(height: 16),
                    if (hasNext)
                      FilledButton.icon(
                        onPressed: () => _loadVolume(_volumeIndex + 1),
                        icon: const Icon(Icons.skip_next_rounded),
                        label: Text(
                          '下一话：${widget.series.volumes[_volumeIndex + 1].title}',
                        ),
                      ),
                  ],
                ),
              );
            }
            return Center(
              child: SizedBox(
                width: maxColWidth,
                child: _buildPageImage(i, fit: BoxFit.fitWidth),
              ),
            );
          },
        ),
        ),
      ),
    );
  }

  Widget _buildPagedView() {
    final isDouble = _mode == 'double';
    final rtl = widget.appState.global.comicRtl;
    final count = _spreadCount();

    return PageView.builder(
      controller: _pageCtrl,
      reverse: rtl,
      itemCount: count,
      onPageChanged: (spreadIdx) {
        final pages = _pagesInSpread(spreadIdx);
        if (pages.isNotEmpty) {
          setState(() => _currentPage = pages.first);
          _prefetchAround(pages.first);
          _saveProgress();
        }
      },
      itemBuilder: (_, spreadIdx) {
        final indices = _pagesInSpread(spreadIdx);
        final ordered = rtl ? indices.reversed.toList() : indices;
        return InteractiveViewer(
          minScale: 1.0,
          maxScale: 3.5,
          child: Center(
            child: isDouble && ordered.length == 2
                ? Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Expanded(
                        child: _buildPageImage(ordered[0], fit: BoxFit.contain),
                      ),
                      Expanded(
                        child: _buildPageImage(ordered[1], fit: BoxFit.contain),
                      ),
                    ],
                  )
                : _buildPageImage(ordered.first, fit: BoxFit.contain),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([widget.appState, widget.music]),
      builder: (context, _) {
        WindowChrome.sync(
          isDark: true,
          bg: const Color(0xFF0A0B0E),
          text: Colors.white,
          border: const Color(0xFF1E2028),
        );
        final mode = _mode;
        return KeyboardListener(
          focusNode: _focus,
          autofocus: true,
          onKeyEvent: _handleKey,
          child: Scaffold(
            backgroundColor: const Color(0xFF0A0B0E),
            body: Stack(
              children: [
                GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  onTapUp: (details) {
                    if (mode == 'webtoon') {
                      _toggleHud();
                      return;
                    }
                    final w = MediaQuery.sizeOf(context).width;
                    final x = details.localPosition.dx;
                    final rtl = widget.appState.global.comicRtl;
                    if (x < w * 0.26) {
                      if (rtl) {
                        _pageCtrl?.nextPage(
                          duration: AioMotion.fast,
                          curve: AioMotion.smooth,
                        );
                      } else {
                        _pageCtrl?.previousPage(
                          duration: AioMotion.fast,
                          curve: AioMotion.smooth,
                        );
                      }
                    } else if (x > w * 0.74) {
                      if (rtl) {
                        _pageCtrl?.previousPage(
                          duration: AioMotion.fast,
                          curve: AioMotion.smooth,
                        );
                      } else {
                        _pageCtrl?.nextPage(
                          duration: AioMotion.fast,
                          curve: AioMotion.smooth,
                        );
                      }
                    } else {
                      _toggleHud();
                    }
                  },
                  child: _loading
                      ? const Center(
                          child: CircularProgressIndicator(
                            color: Colors.white60,
                            strokeWidth: 2,
                          ),
                        )
                      : _error != null
                          ? Center(
                              child: Text(
                                '读取漫画失败：$_error',
                                style: const TextStyle(color: Colors.white70),
                              ),
                            )
                          : (mode == 'webtoon'
                              ? _buildWebtoonView()
                              : _buildPagedView()),
                ),

                // Subtle page pill (always clean & tiny at bottom-right when HUD hidden)
                if (!_showHud && _pages.isNotEmpty)
                  Positioned(
                    right: 12,
                    bottom: 12,
                    child: IgnorePointer(
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 9,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.55),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Text(
                          '${_currentPage + 1} / ${_pages.length}',
                          style: const TextStyle(
                            color: Colors.white70,
                            fontSize: 11,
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
                    color: const Color(0xEE14161B),
                    child: SafeArea(
                      bottom: false,
                      child: SizedBox(
                        height: 54,
                        child: Row(
                          children: [
                            IconButton(
                              icon: const Icon(Icons.arrow_back_rounded, color: Colors.white),
                              onPressed: () => Navigator.pop(context),
                            ),
                            Expanded(
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    widget.series.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 15,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  Text(
                                    _volume.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: Colors.white60,
                                      fontSize: 11.5,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            if (mode == 'double')
                              IconButton(
                                tooltip: _coverOffset ? '封面单页：开' : '封面单页：关',
                                icon: Icon(
                                  _coverOffset
                                      ? Icons.chrome_reader_mode_rounded
                                      : Icons.auto_stories_outlined,
                                  color: Colors.white,
                                ),
                                onPressed: _toggleCoverOffset,
                              ),
                            if (mode != 'webtoon')
                              TextButton(
                                onPressed: () => widget.appState.updateGlobal(
                                  widget.appState.global.copyWith(
                                    comicRtl: !widget.appState.global.comicRtl,
                                  ),
                                ),
                                child: Text(
                                  widget.appState.global.comicRtl ? '日漫 R→L' : '普通 L→R',
                                  style: const TextStyle(color: Colors.white70, fontSize: 12),
                                ),
                              ),
                            if (widget.series.volumes.length > 1)
                              IconButton(
                                tooltip: '章节目录',
                                icon: const Icon(Icons.list_rounded, color: Colors.white),
                                onPressed: _openChapterPicker,
                              ),
                            IconButton(
                              tooltip: '删除当前章节',
                              icon: const Icon(
                                Icons.delete_outline_rounded,
                                color: Colors.white70,
                                size: 21,
                              ),
                              onPressed: _confirmDeleteCurrentChapter,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),

                // Bottom HUD (with embedded MiniPlayerBar + mode switcher + page scrubber)
                AnimatedPositioned(
                  duration: AioMotion.fast,
                  curve: AioMotion.smooth,
                  bottom: _showHud ? 0 : -260,
                  left: 0,
                  right: 0,
                  child: Container(
                    color: const Color(0xEE14161B),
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
                              const SizedBox(height: 10),
                            ],
                            Row(
                              children: [
                                Text(
                                  '${_currentPage + 1}',
                                  style: const TextStyle(color: Colors.white70, fontSize: 12),
                                ),
                                Expanded(
                                  child: Slider(
                                    value: _currentPage.toDouble().clamp(
                                          0,
                                          (_pages.length - 1).clamp(0, 99999).toDouble(),
                                        ),
                                    min: 0,
                                    max: (_pages.length - 1)
                                        .clamp(1, 99999)
                                        .toDouble(),
                                    onChanged: _pages.length > 1
                                        ? (v) => _jumpToPage(v.round())
                                        : null,
                                  ),
                                ),
                                Text(
                                  '${_pages.length}',
                                  style: const TextStyle(color: Colors.white70, fontSize: 12),
                                ),
                              ],
                            ),
                            const SizedBox(height: 6),
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                IconButton(
                                  tooltip: '上一话',
                                  icon: const Icon(Icons.skip_previous_rounded, color: Colors.white),
                                  onPressed: _volumeIndex > 0
                                      ? () => _loadVolume(_volumeIndex - 1)
                                      : null,
                                ),
                                Flexible(
                                  child: FittedBox(
                                    fit: BoxFit.scaleDown,
                                    child: SegmentedButton<String>(
                                      style: SegmentedButton.styleFrom(
                                        foregroundColor: Colors.white70,
                                        selectedForegroundColor: Colors.white,
                                      ),
                                      segments: const [
                                        ButtonSegment(value: 'webtoon', label: Text('条漫')),
                                        ButtonSegment(value: 'single', label: Text('单页')),
                                        ButtonSegment(value: 'double', label: Text('双页')),
                                      ],
                                      selected: {mode},
                                      onSelectionChanged: (s) => _switchMode(s.first),
                                    ),
                                  ),
                                ),
                                IconButton(
                                  tooltip: '下一话',
                                  icon: const Icon(Icons.skip_next_rounded, color: Colors.white),
                                  onPressed:
                                      _volumeIndex + 1 < widget.series.volumes.length
                                          ? () => _loadVolume(_volumeIndex + 1)
                                          : null,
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
      },
    );
  }
}

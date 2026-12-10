import 'dart:async';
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

class NovelReaderPage extends StatefulWidget {
  final NovelItem novel;
  final AioAppState appState;
  final MusicController music;

  const NovelReaderPage({
    super.key,
    required this.novel,
    required this.appState,
    required this.music,
  });

  @override
  State<NovelReaderPage> createState() => _NovelReaderPageState();
}

class _NovelReaderPageState extends State<NovelReaderPage> {
  NovelTocResult? _toc;
  NovelChapterContent? _chapter;
  int _chapterIndex = 0;
  bool _loading = true;
  String? _error;

  bool _showHud = false;
  ThemeData? _parentTheme;
  final ScrollController _scroll = ScrollController();
  final FocusNode _focus = FocusNode();
  Timer? _saveDebounce;

  static const _volumeChannel = MethodChannel('com.aio.media.aio/volume_keys');

  @override
  void initState() {
    super.initState();
    _syncSystemUi(immersive: true);
    _setupAndroidVolumeKeys();
    _scroll.addListener(_onScroll);
    _initLoad();
  }

  void _setupAndroidVolumeKeys() {
    if (!Platform.isAndroid) return;
    _volumeChannel.setMethodCallHandler((call) async {
      if (!mounted) return;
      if (call.method == 'volumeKey' &&
          widget.appState.device.novelVolumeKeyTurn) {
        if (call.arguments == 'up') {
          _scrollPage(-1);
        } else if (call.arguments == 'down') {
          _scrollPage(1);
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
    if (Platform.isAndroid) {
      _volumeChannel.setMethodCallHandler(null);
      _volumeChannel.invokeMethod<void>('setIntercept', false).catchError((_) {});
    }
    if (_parentTheme != null) {
      WindowChrome.syncFromTheme(_parentTheme!);
    }
    _syncSystemUi(immersive: false);
    _saveDebounce?.cancel();
    _persistProgressNow();
    _scroll.dispose();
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

  Future<void> _initLoad() async {
    try {
      final toc = await rust.getNovelToc(
        absPath: widget.novel.absPath,
        format: widget.novel.format,
      );
      final saved = widget.appState.novelProgress[widget.novel.id];
      final targetIdx = (saved?.chapterIndex ?? 0)
          .clamp(0, toc.chapters.isEmpty ? 0 : toc.chapters.length - 1);
      if (!mounted) return;
      setState(() {
        _toc = toc;
        _chapterIndex = targetIdx;
      });
      await _loadChapter(targetIdx, restoreRatio: saved?.scrollRatio);
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = e.toString();
          _loading = false;
        });
      }
    }
  }

  Future<void> _loadChapter(int index, {double? restoreRatio}) async {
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
    });
    try {
      final content = await rust.getNovelChapter(
        absPath: widget.novel.absPath,
        format: widget.novel.format,
        chapterIndex: clamped,
      );
      if (!mounted) return;
      setState(() {
        _chapter = content;
        _loading = false;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!_scroll.hasClients) return;
        final maxExt = _scroll.position.maxScrollExtent;
        final target = ((restoreRatio ?? 0.0).clamp(0.0, 1.0)) * maxExt;
        _scroll.jumpTo(target);
        _persistProgressNow();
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

  void _onScroll() {
    _saveDebounce?.cancel();
    _saveDebounce = Timer(const Duration(milliseconds: 500), _persistProgressNow);
  }

  void _persistProgressNow() {
    final toc = _toc;
    final ch = _chapter;
    if (toc == null || ch == null) return;
    double ratio = 0.0;
    if (_scroll.hasClients && _scroll.position.maxScrollExtent > 0) {
      ratio = (_scroll.offset / _scroll.position.maxScrollExtent).clamp(0.0, 1.0);
    }
    final totalChars = ch.paragraphs.fold<int>(0, (acc, p) => acc + p.length);
    final charOffset = (totalChars * ratio).round();
    widget.appState.saveNovelProgress(
      widget.novel.id,
      chapterIndex: _chapterIndex,
      scrollRatio: ratio,
      charOffset: charOffset,
      totalChapters: toc.chapters.length,
    );
  }

  void _scrollPage(int direction) {
    if (!_scroll.hasClients) return;
    final viewH = _scroll.position.viewportDimension * 0.82;
    final nextOffset = (_scroll.offset + direction * viewH).clamp(
      0.0,
      _scroll.position.maxScrollExtent,
    );
    _scroll.animateTo(
      nextOffset,
      duration: AioMotion.medium,
      curve: AioMotion.smooth,
    );
  }

  void _handleKey(KeyEvent event) {
    if (event is! KeyDownEvent) return;
    final key = event.logicalKey;
    final volEnabled = widget.appState.device.novelVolumeKeyTurn;
    if (key == LogicalKeyboardKey.arrowDown ||
        key == LogicalKeyboardKey.space ||
        (volEnabled && key == LogicalKeyboardKey.audioVolumeDown)) {
      _scrollPage(1);
    } else if (key == LogicalKeyboardKey.arrowUp ||
        (volEnabled && key == LogicalKeyboardKey.audioVolumeUp)) {
      _scrollPage(-1);
    } else if (key == LogicalKeyboardKey.arrowRight) {
      if (_toc != null && _chapterIndex + 1 < _toc!.chapters.length) {
        _loadChapter(_chapterIndex + 1);
      }
    } else if (key == LogicalKeyboardKey.arrowLeft) {
      if (_chapterIndex > 0) {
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

  Future<void> _addBookmark() async {
    final ch = _chapter;
    if (ch == null) return;
    double ratio = 0.0;
    if (_scroll.hasClients && _scroll.position.maxScrollExtent > 0) {
      ratio = (_scroll.offset / _scroll.position.maxScrollExtent).clamp(0.0, 1.0);
    }
    final snippetIdx = ch.paragraphs.isEmpty
        ? 0
        : (ratio * (ch.paragraphs.length - 1)).round();
    final snippet = ch.paragraphs.isEmpty
        ? ch.title
        : ch.paragraphs[snippetIdx].substring(
            0,
            ch.paragraphs[snippetIdx].length.clamp(0, 42),
          );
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

  Future<void> _openTocSheet() async {
    final toc = _toc;
    if (toc == null) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => DefaultTabController(
        length: 2,
        child: DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.65,
          maxChildSize: 0.9,
          builder: (_, scrollCtrl) => Column(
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
                    ListView.builder(
                      controller: scrollCtrl,
                      itemCount: toc.chapters.length,
                      itemBuilder: (_, i) {
                        final ch = toc.chapters[i];
                        final active = i == _chapterIndex;
                        return ListTile(
                          dense: true,
                          title: Text(
                            ch.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                              color: active
                                  ? Theme.of(context).colorScheme.primary
                                  : null,
                            ),
                          ),
                          onTap: () {
                            Navigator.pop(ctx);
                            _loadChapter(i);
                          },
                        );
                      },
                    ),
                    ListenableBuilder(
                      listenable: widget.appState,
                      builder: (_, _) {
                        final bms =
                            widget.appState.novelBookmarks[widget.novel.id] ?? [];
                        if (bms.isEmpty) {
                          return const Center(child: Text('暂无书签'));
                        }
                        return ListView.builder(
                          itemCount: bms.length,
                          itemBuilder: (_, i) {
                            final bm = bms[i];
                            return ListTile(
                              title: Text(bm.chapterTitle, maxLines: 1),
                              subtitle: Text(
                                bm.snippet,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              trailing: IconButton(
                                icon: const Icon(Icons.delete_outline, size: 18),
                                onPressed: () => widget.appState.removeNovelBookmark(
                                  widget.novel.id,
                                  bm.id,
                                ),
                              ),
                              onTap: () {
                                Navigator.pop(ctx);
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
      ),
    );
  }

  Future<void> _openAppearanceSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => ListenableBuilder(
        listenable: widget.appState,
        builder: (_, _) {
          final g = widget.appState.global;
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    '排版与主题（全端同步）',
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
                                height: 46,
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
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      const SizedBox(width: 56, child: Text('字号')),
                      Expanded(
                        child: Slider(
                          value: g.novelFontSize,
                          min: 14,
                          max: 28,
                          divisions: 14,
                          label: g.novelFontSize.round().toString(),
                          onChanged: (v) => widget.appState.updateGlobal(
                            g.copyWith(novelFontSize: v),
                          ),
                        ),
                      ),
                      SizedBox(
                        width: 34,
                        child: Text('${g.novelFontSize.round()}'),
                      ),
                    ],
                  ),
                  Row(
                    children: [
                      const SizedBox(width: 56, child: Text('行距')),
                      Expanded(
                        child: Slider(
                          value: g.novelLineHeight,
                          min: 1.4,
                          max: 2.4,
                          divisions: 10,
                          label: g.novelLineHeight.toStringAsFixed(1),
                          onChanged: (v) => widget.appState.updateGlobal(
                            g.copyWith(novelLineHeight: v),
                          ),
                        ),
                      ),
                      SizedBox(
                        width: 34,
                        child: Text(g.novelLineHeight.toStringAsFixed(1)),
                      ),
                    ],
                  ),
                  Row(
                    children: [
                      const SizedBox(width: 56, child: Text('边距')),
                      Expanded(
                        child: Slider(
                          value: g.novelHorizontalPadding,
                          min: 12,
                          max: 48,
                          divisions: 9,
                          onChanged: (v) => widget.appState.updateGlobal(
                            g.copyWith(novelHorizontalPadding: v),
                          ),
                        ),
                      ),
                      SizedBox(
                        width: 34,
                        child: Text('${g.novelHorizontalPadding.round()}'),
                      ),
                    ],
                  ),
                  if (MediaQuery.sizeOf(context).width >= 760) ...[
                    const SizedBox(height: 6),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      title: const Text('宽屏双栏阅读'),
                      subtitle: const Text('桌面与平板横屏下启用左右双栏排布'),
                      value: g.novelDualColumnWide,
                      onChanged: (v) => widget.appState.updateGlobal(
                        g.copyWith(novelDualColumnWide: v),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([widget.appState, widget.music]),
      builder: (context, _) {
        final g = widget.appState.global;
        final palette = NovelReaderPalette.byId(g.novelThemeId);
        WindowChrome.sync(
          isDark: palette.id == 'ink',
          bg: palette.bg,
          text: palette.text,
          border: palette.surface,
        );
        final totalChapters = _toc?.chapters.length ?? 0;

        return KeyboardListener(
          focusNode: _focus,
          autofocus: true,
          onKeyEvent: _handleKey,
          child: Scaffold(
            backgroundColor: palette.bg,
            body: Stack(
              children: [
                // Reading canvas
                GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  onTapUp: (details) {
                    final w = MediaQuery.sizeOf(context).width;
                    final x = details.localPosition.dx;
                    if (x < w * 0.25) {
                      _scrollPage(-1);
                    } else if (x > w * 0.75) {
                      _scrollPage(1);
                    } else {
                      _toggleHud();
                    }
                  },
                  child: SafeArea(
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
                            : _buildContentBody(palette, g, totalChapters),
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
                              icon: Icon(Icons.arrow_back_rounded, color: palette.text),
                              onPressed: () => Navigator.pop(context),
                            ),
                            Expanded(
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    widget.novel.title,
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
                                      _chapter!.title,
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
                              tooltip: '添加书签',
                              icon: Icon(Icons.bookmark_add_outlined, color: palette.text),
                              onPressed: _addBookmark,
                            ),
                            IconButton(
                              tooltip: '目录与书签',
                              icon: Icon(Icons.list_rounded, color: palette.text),
                              onPressed: _openTocSheet,
                            ),
                            IconButton(
                              tooltip: '排版与主题',
                              icon: Icon(Icons.text_fields_rounded, color: palette.text),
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
                                  child: Text('上一章', style: TextStyle(color: palette.text)),
                                ),
                                Expanded(
                                  child: Slider(
                                    value: _chapterIndex.toDouble().clamp(
                                          0,
                                          (totalChapters - 1).clamp(0, 999999).toDouble(),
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
                                  child: Text('下一章', style: TextStyle(color: palette.text)),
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

  Widget _buildContentBody(
    NovelReaderPalette palette,
    GlobalSettings g,
    int totalChapters,
  ) {
    final ch = _chapter;
    if (ch == null) return const SizedBox.shrink();

    final screenW = MediaQuery.sizeOf(context).width;
    final useDualColumn =
        g.novelDualColumnWide && screenW >= 840 && ch.paragraphs.length >= 4;

    Widget buildParagraph(String para) => Padding(
          padding: EdgeInsets.only(bottom: g.novelFontSize * 0.72),
          child: SelectableText(
            '　　$para',
            style: TextStyle(
              color: palette.text,
              fontSize: g.novelFontSize,
              height: g.novelLineHeight,
              letterSpacing: 0.25,
            ),
          ),
        );

    final int mid = (ch.paragraphs.length + 1) ~/ 2;

    return ListView(
      controller: _scroll,
      padding: EdgeInsets.symmetric(
        horizontal: g.novelHorizontalPadding,
        vertical: 28,
      ),
      children: [
        Center(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: useDualColumn ? 1140 : 740),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  ch.title,
                  style: TextStyle(
                    color: palette.text,
                    fontSize: g.novelFontSize + 5,
                    fontWeight: FontWeight.w600,
                    height: 1.4,
                  ),
                ),
                const SizedBox(height: 22),
                if (useDualColumn)
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            for (var i = 0; i < mid; i++)
                              buildParagraph(ch.paragraphs[i]),
                          ],
                        ),
                      ),
                      const SizedBox(width: 44),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            for (var i = mid; i < ch.paragraphs.length; i++)
                              buildParagraph(ch.paragraphs[i]),
                          ],
                        ),
                      ),
                    ],
                  )
                else
                  for (final para in ch.paragraphs) buildParagraph(para),
                const SizedBox(height: 28),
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
                      onPressed: _chapterIndex + 1 < totalChapters
                          ? () => _loadChapter(_chapterIndex + 1)
                          : null,
                      icon: const Icon(Icons.chevron_right_rounded),
                      label: const Text('下一章'),
                    ),
                  ],
                ),
                const SizedBox(height: 48),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

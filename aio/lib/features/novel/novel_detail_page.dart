import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/widgets/async_cover.dart';
import 'package:aio/features/music/music_controller.dart';
import 'package:aio/features/novel/novel_reader_page.dart';
import 'package:aio/src/rust/api/media.dart' as rust;
import 'package:aio/src/rust/api/models.dart';

class NovelDetailPage extends StatefulWidget {
  final NovelItem novel;
  final AioAppState appState;
  final MusicController music;

  const NovelDetailPage({
    super.key,
    required this.novel,
    required this.appState,
    required this.music,
  });

  @override
  State<NovelDetailPage> createState() => _NovelDetailPageState();
}

class _NovelDetailPageState extends State<NovelDetailPage> {
  NovelTocResult? _toc;
  bool _loading = true;
  String? _error;
  bool _reverseToc = false;
  String _tocQuery = '';
  bool _expandDesc = false;

  @override
  void initState() {
    super.initState();
    _loadToc();
  }

  Future<void> _loadToc() async {
    try {
      final toc = await rust.getNovelToc(
        absPath: widget.novel.absPath,
        format: widget.novel.format,
      );
      if (mounted) {
        setState(() {
          _toc = toc;
          _loading = false;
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

  String _fmtSize(BigInt raw) {
    final b = raw.toInt();
    if (b < 1024) return '$b B';
    if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)} KB';
    return '${(b / (1024 * 1024)).toStringAsFixed(2)} MB';
  }

  String _fmtChars(BigInt raw) {
    final c = raw.toInt();
    if (c <= 0) return '';
    if (c >= 10000) return '${(c / 10000).toStringAsFixed(1)} 万字';
    return '$c 字';
  }

  String _convert(String text) {
    final mode = widget.appState.global.novelScriptMode;
    if (mode == 'original' || text.isEmpty) return text;
    return rust.convertChineseScript(text: text, mode: mode);
  }

  void _openReader({int? chapterIndex, double? scrollRatio}) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => NovelReaderPage(
          novel: widget.novel,
          appState: widget.appState,
          music: widget.music,
          initialChapterIndex: chapterIndex,
          initialScrollRatio: scrollRatio,
        ),
      ),
    );
  }

  Future<void> _confirmDelete() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除小说？'),
        content: Text(
          widget.appState.global.useLocalTrash
              ? '将把「${widget.novel.title}」移入本地回收站。'
              : '将永久删除本地文件「${widget.novel.relPath}」。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok == true) {
      await widget.appState.deleteItem(widget.novel.absPath);
      if (mounted) Navigator.pop(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.appState,
      builder: (context, _) {
        final scheme = Theme.of(context).colorScheme;
        final novel = widget.novel;
        final progress = widget.appState.novelProgress[novel.id];
        final bookmarks = widget.appState.novelBookmarks[novel.id] ?? const [];
        final toc = _toc;
        final chapters = toc?.chapters ?? const <NovelChapterMeta>[];
        final coverKey = 'nvl_${novel.id}_${novel.modifiedMs}';
        final pct = ((progress?.overallProgress ?? 0) * 100).round();

        final List<NovelChapterMeta> visibleChapters;
        if (_tocQuery.isEmpty) {
          visibleChapters =
              _reverseToc ? chapters.reversed.toList() : chapters;
        } else {
          final q = _tocQuery.toLowerCase();
          final matched = chapters
              .where((c) =>
                  c.title.toLowerCase().contains(q) ||
                  _convert(c.title).toLowerCase().contains(q))
              .toList();
          visibleChapters = _reverseToc ? matched.reversed.toList() : matched;
        }

        final width = MediaQuery.sizeOf(context).width;
        final isWide = width >= 640;
        final coverW = isWide ? 148.0 : 112.0;
        final coverH = coverW / 0.68;

        final displayTitle = _convert(
          (toc != null && toc.title.isNotEmpty) ? toc.title : novel.title,
        );
        final displayAuthor = _convert(
          (toc != null && toc.author.isNotEmpty) ? toc.author : novel.author,
        );
        final displayDesc = _convert(toc?.description ?? '');
        final charsLabel = toc != null ? _fmtChars(toc.totalChars) : '';

        return Scaffold(
          appBar: AppBar(
            backgroundColor: Colors.transparent,
            elevation: 0,
            scrolledUnderElevation: 0,
            title: Text(
              displayTitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
            ),
            actions: [
              if (Platform.isWindows)
                IconButton(
                  tooltip: '在资源管理器中显示',
                  icon: const Icon(Icons.folder_open_rounded, size: 20),
                  onPressed: () =>
                      widget.appState.revealInExplorer(novel.absPath),
                ),
              IconButton(
                tooltip: '删除',
                icon: Icon(Icons.delete_outline_rounded,
                    size: 20, color: scheme.onSurfaceVariant),
                onPressed: _confirmDelete,
              ),
              const SizedBox(width: 4),
            ],
          ),
          body: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 820),
              child: CustomScrollView(
                slivers: [
                  // 1. Hero Book Header
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Container(
                            width: coverW,
                            height: coverH,
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(14),
                              boxShadow: [
                                BoxShadow(
                                  color: Colors.black.withValues(alpha: 0.16),
                                  blurRadius: 16,
                                  offset: const Offset(0, 8),
                                ),
                              ],
                            ),
                            child: AsyncCover(
                              cacheKey: coverKey,
                              initialBytes: widget.appState.peekCover(coverKey),
                              loader: () =>
                                  widget.appState.loadNovelCover(novel),
                              fallbackLabel: novel.title,
                              fallbackIcon: Icons.menu_book_rounded,
                              borderRadius: BorderRadius.circular(14),
                            ),
                          ),
                          const SizedBox(width: 18),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  displayTitle,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: Theme.of(context)
                                      .textTheme
                                      .titleLarge
                                      ?.copyWith(
                                        fontWeight: FontWeight.w700,
                                        height: 1.25,
                                      ),
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  displayAuthor,
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    color: scheme.onSurfaceVariant,
                                  ),
                                ),
                                const SizedBox(height: 10),
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 6,
                                  children: [
                                    _MetaPill(
                                      label: novel.format.toUpperCase(),
                                      color: scheme.primary,
                                    ),
                                    _MetaPill(
                                      label: _fmtSize(novel.sizeBytes),
                                      color: scheme.onSurfaceVariant,
                                    ),
                                    if (chapters.isNotEmpty)
                                      _MetaPill(
                                        label: '${chapters.length} 章',
                                        color: scheme.onSurfaceVariant,
                                      ),
                                    if (charsLabel.isNotEmpty)
                                      _MetaPill(
                                        label: charsLabel,
                                        color: scheme.onSurfaceVariant,
                                      ),
                                  ],
                                ),
                                const SizedBox(height: 14),
                                if (progress != null) ...[
                                  ClipRRect(
                                    borderRadius: BorderRadius.circular(4),
                                    child: LinearProgressIndicator(
                                      value: progress.overallProgress,
                                      minHeight: 4,
                                      backgroundColor:
                                          scheme.surfaceContainerHighest,
                                    ),
                                  ),
                                  const SizedBox(height: 6),
                                  Text(
                                    '已读 $pct% · 第 ${progress.chapterIndex + 1} 章',
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: scheme.onSurfaceVariant,
                                    ),
                                  ),
                                  const SizedBox(height: 12),
                                ],
                                Wrap(
                                  spacing: 10,
                                  runSpacing: 8,
                                  children: [
                                    FilledButton.icon(
                                      onPressed: () => _openReader(),
                                      icon: const Icon(
                                        Icons.auto_stories_rounded,
                                        size: 18,
                                      ),
                                      label: Text(
                                        progress != null ? '继续阅读' : '开始阅读',
                                      ),
                                    ),
                                    if (progress != null)
                                      OutlinedButton(
                                        onPressed: () => _openReader(
                                          chapterIndex: 0,
                                          scrollRatio: 0.0,
                                        ),
                                        child: const Text('从头阅读'),
                                      ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),

                  // 2. Synopsis / Excerpt Card
                  if (displayDesc.isNotEmpty)
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
                        child: Card(
                          child: InkWell(
                            borderRadius: BorderRadius.circular(16),
                            onTap: () =>
                                setState(() => _expandDesc = !_expandDesc),
                            child: Padding(
                              padding: const EdgeInsets.all(14),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    '简介',
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w600,
                                      color: scheme.onSurfaceVariant,
                                    ),
                                  ),
                                  const SizedBox(height: 6),
                                  Text(
                                    displayDesc,
                                    maxLines: _expandDesc ? 20 : 3,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 13.5,
                                      height: 1.6,
                                      color: scheme.onSurface,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),

                  // 3. Bookmarks Strip (if any)
                  if (bookmarks.isNotEmpty)
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
                        child: Card(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Padding(
                                padding:
                                    const EdgeInsets.fromLTRB(14, 12, 14, 4),
                                child: Text(
                                  '书签 (${bookmarks.length})',
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w600,
                                    color: scheme.onSurfaceVariant,
                                  ),
                                ),
                              ),
                              for (final bm in bookmarks.take(4))
                                ListTile(
                                  dense: true,
                                  leading: Icon(
                                    Icons.bookmark_rounded,
                                    size: 18,
                                    color: scheme.primary,
                                  ),
                                  title: Text(
                                    _convert(bm.chapterTitle),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 13.5),
                                  ),
                                  subtitle: Text(
                                    _convert(bm.snippet),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 12),
                                  ),
                                  onTap: () => _openReader(
                                    chapterIndex: bm.chapterIndex,
                                    scrollRatio: bm.scrollRatio,
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),

                  // 4. TOC Header + Reverse + Quick Filter
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(20, 4, 20, 10),
                      child: Row(
                        children: [
                          Text(
                            '目录',
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                              color: scheme.onSurface,
                            ),
                          ),
                          if (chapters.isNotEmpty) ...[
                            const SizedBox(width: 8),
                            Text(
                              '${chapters.length} 章',
                              style: TextStyle(
                                fontSize: 12.5,
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                          const SizedBox(width: 12),
                          Expanded(
                            child: SizedBox(
                              height: 34,
                              child: TextField(
                                onChanged: (v) =>
                                    setState(() => _tocQuery = v.trim()),
                                decoration: InputDecoration(
                                  hintText: '筛选章节',
                                  prefixIcon: const Icon(Icons.search_rounded,
                                      size: 16),
                                  isDense: true,
                                  contentPadding:
                                      const EdgeInsets.symmetric(vertical: 6),
                                  border: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(18),
                                    borderSide: BorderSide(
                                        color: scheme.outlineVariant),
                                  ),
                                  enabledBorder: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(18),
                                    borderSide: BorderSide(
                                        color: scheme.outlineVariant),
                                  ),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          IconButton(
                            tooltip: _reverseToc ? '切换为正序' : '切换为倒序',
                            icon: Icon(
                              _reverseToc
                                  ? Icons.arrow_upward_rounded
                                  : Icons.arrow_downward_rounded,
                              size: 19,
                            ),
                            onPressed: () =>
                                setState(() => _reverseToc = !_reverseToc),
                          ),
                        ],
                      ),
                    ),
                  ),

                  if (_loading)
                    const SliverToBoxAdapter(
                      child: Padding(
                        padding: EdgeInsets.all(36),
                        child: Center(
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      ),
                    )
                  else if (_error != null)
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Center(child: Text('读取目录失败：$_error')),
                      ),
                    )
                  else if (visibleChapters.isEmpty)
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.all(32),
                        child: Center(
                          child: Text(
                            '没有匹配的章节',
                            style: TextStyle(color: scheme.onSurfaceVariant),
                          ),
                        ),
                      ),
                    )
                  else
                    SliverPadding(
                      padding: const EdgeInsets.fromLTRB(12, 0, 12, 60),
                      sliver: SliverList.separated(
                        itemCount: visibleChapters.length,
                        separatorBuilder: (_, _) =>
                            const Divider(height: 1, indent: 16, endIndent: 16),
                        itemBuilder: (_, i) {
                          final ch = visibleChapters[i];
                          final isCurrent =
                              progress != null && progress.chapterIndex == ch.index;
                          return ListTile(
                            dense: true,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(10),
                            ),
                            title: Text(
                              _convert(ch.title),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: isCurrent
                                    ? FontWeight.w600
                                    : FontWeight.w400,
                                color: isCurrent ? scheme.primary : null,
                              ),
                            ),
                            trailing: isCurrent
                                ? _MetaPill(
                                    label: '读到这里',
                                    color: scheme.primary,
                                  )
                                : (ch.charCount > 0
                                    ? Text(
                                        '${ch.charCount} 字',
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          color: scheme.onSurfaceVariant,
                                        ),
                                      )
                                    : null),
                            onTap: () => _openReader(
                              chapterIndex: ch.index,
                              scrollRatio:
                                  isCurrent ? progress.scrollRatio : 0.0,
                            ),
                          );
                        },
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _MetaPill extends StatelessWidget {
  final String label;
  final Color color;

  const _MetaPill({required this.label, required this.color});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(7),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: color,
        ),
      ),
    );
  }
}

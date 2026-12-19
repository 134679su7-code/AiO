import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/theme/aio_theme.dart';
import 'package:aio/core/utils/chapter_title_formatter.dart';
import 'package:aio/src/rust/api/media.dart' as rust;
import 'package:aio/src/rust/api/models.dart';

enum NovelSearchScope { chapter, book }

typedef NovelSearchPickCallback = void Function({
  required List<NovelSearchMatch> hits,
  required int tappedIndex,
  required String query,
  required NovelSearchScope scope,
});

/// Unified bottom sheet for TOC (with per-chapter word count + current-chapter badge),
/// named Bookmarks, and scoped Search (`搜本章` / `搜整本`).
class NovelTocSheet extends StatefulWidget {
  final NovelItem novel;
  final NovelTocResult toc;
  final AioAppState appState;
  final NovelReaderPalette palette;
  final int currentChapterIndex;
  final double currentChapterProgress;
  final String? activeExtraGroupId;
  final String? initialScopeGroupId;
  final String Function(String) convertText;
  final void Function(int chapterIndex) onPickChapter;
  final void Function(int chapterIndex, String? extraGroupId)?
      onPickScopedChapter;
  final void Function(NovelBookmark bookmark) onPickBookmark;
  final Future<void> Function(NovelBookmark bookmark) onRenameBookmark;
  final NovelSearchPickCallback onPickSearchMatch;

  const NovelTocSheet({
    super.key,
    required this.novel,
    required this.toc,
    required this.appState,
    required this.palette,
    required this.currentChapterIndex,
    required this.currentChapterProgress,
    this.activeExtraGroupId,
    this.initialScopeGroupId,
    required this.convertText,
    required this.onPickChapter,
    this.onPickScopedChapter,
    required this.onPickBookmark,
    required this.onRenameBookmark,
    required this.onPickSearchMatch,
  });

  @override
  State<NovelTocSheet> createState() => _NovelTocSheetState();
}

class _NovelTocSheetState extends State<NovelTocSheet> {
  final TextEditingController _searchCtrl = TextEditingController();
  late final ScrollController _tocScrollCtrl;
  int _tab = 0; // 0 = 目录, 1 = 书签
  bool _reverseToc = false;
  String? _selectedGroupId;
  NovelSearchScope _searchScope = NovelSearchScope.chapter;
  String _query = '';
  bool _searching = false;
  List<NovelSearchMatch> _hits = const [];
  Timer? _searchDebounce;

  @override
  void initState() {
    super.initState();
    _selectedGroupId = widget.initialScopeGroupId ?? widget.activeExtraGroupId;
    final resolved = resolveNovelExtras(
      widget.toc.chapters,
      widget.appState.novelExtraGroupsFor(widget.novel.id),
    );
    final activeExtra = resolved.groupById(_selectedGroupId);
    final scopeChapters =
        activeExtra == null ? resolved.mainChapters : activeExtra.chapters;
    final pos = scopeChapters.indexWhere(
      (c) => c.index == widget.currentChapterIndex,
    );
    const itemHeight = 56.0;
    final initialOffset = pos >= 0
        ? (pos * itemHeight - 140).clamp(0.0, double.infinity)
        : 0.0;
    _tocScrollCtrl = ScrollController(initialScrollOffset: initialOffset);
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _searchCtrl.dispose();
    _tocScrollCtrl.dispose();
    super.dispose();
  }

  void _scheduleSearch() {
    _searchDebounce?.cancel();
    final q = _searchCtrl.text.trim();
    setState(() => _query = q);
    if (q.isEmpty) {
      setState(() {
        _searching = false;
        _hits = const [];
      });
      return;
    }
    _searchDebounce = Timer(const Duration(milliseconds: 220), () {
      _runSearch(q, _searchScope);
    });
  }

  Future<void> _runSearch(String query, NovelSearchScope scope) async {
    if (query.isEmpty) return;
    setState(() => _searching = true);
    try {
      final List<NovelSearchMatch> hits;
      if (scope == NovelSearchScope.chapter) {
        hits = await rust.searchNovelChapter(
          absPath: widget.novel.absPath,
          format: widget.novel.format,
          chapterIndex: widget.currentChapterIndex,
          query: query,
          maxResults: 120,
        );
      } else {
        hits = await rust.searchNovelText(
          absPath: widget.novel.absPath,
          format: widget.novel.format,
          query: query,
          maxResults: 120,
        );
      }
      if (!mounted || _query != query || _searchScope != scope) return;
      setState(() {
        _hits = hits;
        _searching = false;
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _hits = const [];
          _searching = false;
        });
      }
    }
  }

  String _fmtChars(int c) {
    if (c <= 0) return '';
    if (c >= 10000) return '${(c / 10000).toStringAsFixed(1)} 万字';
    return '$c 字';
  }

  Widget _buildHighlightedSnippet(String raw, String query, Color textColor) {
    final display = widget.convertText(raw);
    final qDisplay = widget.convertText(query);
    final lower = display.toLowerCase();
    final qLower = qDisplay.toLowerCase();
    final idx = qLower.isEmpty ? -1 : lower.indexOf(qLower);
    if (idx < 0) {
      return Text(
        display,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 12.5, height: 1.5, color: textColor),
      );
    }
    final end = (idx + qDisplay.length).clamp(idx, display.length);
    return Text.rich(
      TextSpan(
        style: TextStyle(fontSize: 12.5, height: 1.5, color: textColor),
        children: [
          if (idx > 0) TextSpan(text: display.substring(0, idx)),
          TextSpan(
            text: display.substring(idx, end),
            style: TextStyle(
              color: const Color(0xFFFF9F0A),
              fontWeight: FontWeight.w700,
              backgroundColor: const Color(0xFFFF9F0A).withValues(alpha: 0.16),
            ),
          ),
          if (end < display.length) TextSpan(text: display.substring(end)),
        ],
      ),
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
    );
  }

  @override
  Widget build(BuildContext context) {
    final pal = widget.palette;
    final accent = Theme.of(context).colorScheme.primary;
    final inSearch = _query.isNotEmpty;

    return ListenableBuilder(
      listenable: widget.appState,
      builder: (context, _) {
        final bookmarks =
            widget.appState.novelBookmarks[widget.novel.id] ?? const [];
        final resolved = resolveNovelExtras(
          widget.toc.chapters,
          widget.appState.novelExtraGroupsFor(widget.novel.id),
        );
        final activeExtra = resolved.groupById(_selectedGroupId);
        final effGroupId = activeExtra?.group.id;
        final scopeChapters =
            activeExtra == null ? resolved.mainChapters : activeExtra.chapters;
        final visibleChapters =
            _reverseToc ? scopeChapters.reversed.toList() : scopeChapters;
        final scopeSaved = effGroupId == null
            ? widget.appState.novelProgress[widget.novel.id]
            : widget.appState
                .novelExtraProgressFor(widget.novel.id, effGroupId);

        return Material(
          color: pal.surface,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
          clipBehavior: Clip.antiAlias,
          child: SizedBox(
            height: MediaQuery.sizeOf(context).height * 0.78,
            child: SafeArea(
            top: false,
            child: Column(
              children: [
                // Drag handle
                Container(
                  width: 38,
                  height: 4,
                  margin: const EdgeInsets.only(top: 10, bottom: 12),
                  decoration: BoxDecoration(
                    color: pal.muted.withValues(alpha: 0.35),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),

                // Top Search Bar + Scope Toggle (`搜本章` / `搜整本`)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                  child: Row(
                    children: [
                      Expanded(
                        child: Container(
                          height: 38,
                          decoration: BoxDecoration(
                            color: pal.bg.withValues(alpha: 0.72),
                            borderRadius: BorderRadius.circular(19),
                            border: Border.all(
                              color: pal.muted.withValues(alpha: 0.2),
                            ),
                          ),
                          child: TextField(
                            controller: _searchCtrl,
                            style: TextStyle(fontSize: 13.5, color: pal.text),
                            cursorColor: accent,
                            textInputAction: TextInputAction.search,
                            onChanged: (_) => _scheduleSearch(),
                            onSubmitted: (v) =>
                                _runSearch(v.trim(), _searchScope),
                            decoration: InputDecoration(
                              hintText: _searchScope == NovelSearchScope.chapter
                                  ? '搜索本章内容...'
                                  : '搜索全书内容...',
                              hintStyle: TextStyle(
                                fontSize: 13,
                                color: pal.muted.withValues(alpha: 0.75),
                              ),
                              prefixIcon: Icon(
                                Icons.search_rounded,
                                size: 18,
                                color: pal.muted,
                              ),
                              suffixIcon: _query.isNotEmpty
                                  ? IconButton(
                                      icon: Icon(
                                        Icons.close_rounded,
                                        size: 16,
                                        color: pal.muted,
                                      ),
                                      onPressed: () {
                                        _searchCtrl.clear();
                                        _scheduleSearch();
                                      },
                                    )
                                  : null,
                              border: InputBorder.none,
                              contentPadding: const EdgeInsets.symmetric(
                                vertical: 9,
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      _ScopePill(
                        scope: _searchScope,
                        palette: pal,
                        accent: accent,
                        onChanged: (next) {
                          if (next == _searchScope) return;
                          setState(() => _searchScope = next);
                          if (_query.isNotEmpty) {
                            _runSearch(_query, next);
                          }
                        },
                      ),
                    ],
                  ),
                ),

                // Mode: Search Results vs. TOC / Bookmarks
                if (inSearch) ...[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(18, 0, 18, 8),
                    child: Row(
                      children: [
                        Text(
                          _searching
                              ? '正在搜索…'
                              : '${_searchScope == NovelSearchScope.chapter ? "本章" : "全书"}共找到 ${_hits.length} 处',
                          style: TextStyle(fontSize: 12, color: pal.muted),
                        ),
                        const Spacer(),
                        Text(
                          '点结果预览，不覆盖当前进度',
                          style: TextStyle(
                            fontSize: 11,
                            color: pal.muted.withValues(alpha: 0.75),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Divider(height: 1, color: pal.muted.withValues(alpha: 0.16)),
                  Expanded(
                    child: _searching
                        ? Center(
                            child: SizedBox(
                              width: 24,
                              height: 24,
                              child: CircularProgressIndicator(
                                strokeWidth: 2.2,
                                color: accent,
                              ),
                            ),
                          )
                        : _hits.isEmpty
                            ? Center(
                                child: Text(
                                  '没有找到「$_query」',
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    color: pal.muted,
                                  ),
                                ),
                              )
                            : ListView.separated(
                                padding: const EdgeInsets.only(bottom: 16),
                                itemCount: _hits.length,
                                separatorBuilder: (_, _) => Divider(
                                  height: 1,
                                  indent: 18,
                                  color: pal.muted.withValues(alpha: 0.14),
                                ),
                                itemBuilder: (_, i) {
                                  final hit = _hits[i];
                                  return ListTile(
                                    contentPadding: const EdgeInsets.symmetric(
                                      horizontal: 18,
                                      vertical: 4,
                                    ),
                                    title: Text(
                                      widget.convertText(hit.chapterTitle),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 12.5,
                                        fontWeight: FontWeight.w600,
                                        color: accent,
                                      ),
                                    ),
                                    subtitle: Padding(
                                      padding: const EdgeInsets.only(top: 3),
                                      child: _buildHighlightedSnippet(
                                        hit.snippet,
                                        _query,
                                        pal.text.withValues(alpha: 0.88),
                                      ),
                                    ),
                                    onTap: () {
                                      Navigator.pop(context);
                                      widget.onPickSearchMatch(
                                        hits: _hits,
                                        tappedIndex: i,
                                        query: _query,
                                        scope: _searchScope,
                                      );
                                    },
                                  );
                                },
                              ),
                  ),
                ] else ...[
                  // Sub-tabs (`目录` / `书签`) + Reverse toggle
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 2, 12, 8),
                    child: Row(
                      children: [
                        _TabButton(
                          label: resolved.extraCount > 0
                              ? '目录（${resolved.mainCount}+${resolved.extraCount}）'
                              : '目录（${widget.toc.chapters.length}）',
                          selected: _tab == 0,
                          palette: pal,
                          accent: accent,
                          onTap: () => setState(() => _tab = 0),
                        ),
                        const SizedBox(width: 14),
                        _TabButton(
                          label: '书签（${bookmarks.length}）',
                          selected: _tab == 1,
                          palette: pal,
                          accent: accent,
                          onTap: () => setState(() => _tab = 1),
                        ),
                        const Spacer(),
                        if (_tab == 0)
                          TextButton.icon(
                            onPressed: () =>
                                setState(() => _reverseToc = !_reverseToc),
                            style: TextButton.styleFrom(
                              foregroundColor: pal.muted,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 4,
                              ),
                            ),
                            icon: Icon(
                              _reverseToc
                                  ? Icons.arrow_upward_rounded
                                  : Icons.arrow_downward_rounded,
                              size: 15,
                            ),
                            label: Text(
                              _reverseToc ? '倒序' : '正序',
                              style: const TextStyle(fontSize: 12),
                            ),
                          ),
                      ],
                    ),
                  ),
                  if (_tab == 0 && resolved.hasGroups)
                    SizedBox(
                      height: 36,
                      child: ListView(
                        scrollDirection: Axis.horizontal,
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                        children: [
                          _TocScopePill(
                            label: '正文',
                            count: resolved.mainCount,
                            selected: effGroupId == null,
                            palette: pal,
                            accent: accent,
                            onTap: () => setState(() => _selectedGroupId = null),
                          ),
                          for (final g in resolved.groups) ...[
                            const SizedBox(width: 8),
                            _TocScopePill(
                              label: g.group.name,
                              count: g.chapters.length,
                              selected: effGroupId == g.group.id,
                              palette: pal,
                              accent: accent,
                              onTap: () =>
                                  setState(() => _selectedGroupId = g.group.id),
                            ),
                          ],
                        ],
                      ),
                    ),
                  Divider(height: 1, color: pal.muted.withValues(alpha: 0.16)),
                  Expanded(
                    child: _tab == 0
                        ? (visibleChapters.isEmpty
                            ? Center(
                                child: Text(
                                  '该分组暂无章节',
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    color: pal.muted,
                                  ),
                                ),
                              )
                            : ListView.separated(
                                controller: _tocScrollCtrl,
                                itemCount: visibleChapters.length,
                                separatorBuilder: (_, _) => Divider(
                                  height: 1,
                                  indent: 18,
                                  color: pal.muted.withValues(alpha: 0.12),
                                ),
                                itemBuilder: (_, i) {
                                  final ch = visibleChapters[i];
                                  final isCurrent =
                                      effGroupId == widget.activeExtraGroupId &&
                                          ch.index == widget.currentChapterIndex;
                                  final isSavedOther = !isCurrent &&
                                      scopeSaved != null &&
                                      scopeSaved.chapterIndex == ch.index;
                                  final charsStr = _fmtChars(ch.charCount);
                                  final curPct =
                                      '${(widget.currentChapterProgress * 100).round()}%';
                                  final savedPct = isSavedOther
                                      ? '${(scopeSaved.scrollRatio * 100).round()}%'
                                      : '';
                                  return SizedBox(
                                    height: 56,
                                    child: ListTile(
                                      dense: true,
                                      contentPadding:
                                          const EdgeInsets.symmetric(
                                        horizontal: 18,
                                      ),
                                      leading: (isCurrent || isSavedOther)
                                          ? Icon(
                                              Icons.my_location_rounded,
                                              size: 15,
                                              color: accent,
                                            )
                                          : null,
                                      minLeadingWidth: 18,
                                      title: Text(
                                        widget.convertText(
                                          formatUnifiedChapterTitle(ch.title),
                                        ),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 14,
                                          fontFeatures: kTabularFigures,
                                          fontWeight: isCurrent
                                              ? FontWeight.w600
                                              : FontWeight.w400,
                                          color:
                                              isCurrent ? accent : pal.text,
                                        ),
                                      ),
                                      subtitle: charsStr.isNotEmpty
                                          ? Text(
                                              charsStr,
                                              style: TextStyle(
                                                fontSize: 11,
                                                color: pal.muted
                                                    .withValues(alpha: 0.8),
                                              ),
                                            )
                                          : null,
                                      trailing: isCurrent
                                          ? Text(
                                              '读到 $curPct',
                                              style: TextStyle(
                                                fontSize: 11.5,
                                                fontWeight: FontWeight.w600,
                                                color: accent,
                                              ),
                                            )
                                          : (isSavedOther
                                              ? Text(
                                                  '上次 $savedPct',
                                                  style: TextStyle(
                                                    fontSize: 11,
                                                    color: pal.muted,
                                                  ),
                                                )
                                              : null),
                                      onTap: () {
                                        Navigator.pop(context);
                                        if (widget.onPickScopedChapter !=
                                            null) {
                                          widget.onPickScopedChapter!(
                                            ch.index,
                                            effGroupId,
                                          );
                                        } else {
                                          widget.onPickChapter(ch.index);
                                        }
                                      },
                                    ),
                                  );
                                },
                              ))
                        : bookmarks.isEmpty
                            ? Center(
                                child: Text(
                                  '长按选中正文中任意词句即可添加命名书签',
                                  style: TextStyle(
                                    fontSize: 13,
                                    color: pal.muted,
                                  ),
                                ),
                              )
                            : ListView.separated(
                                itemCount: bookmarks.length,
                                separatorBuilder: (_, _) => Divider(
                                  height: 1,
                                  indent: 18,
                                  color: pal.muted.withValues(alpha: 0.14),
                                ),
                                itemBuilder: (_, i) {
                                  final bm = bookmarks[i];
                                  return ListTile(
                                    contentPadding: const EdgeInsets.symmetric(
                                      horizontal: 18,
                                      vertical: 4,
                                    ),
                                    title: Text(
                                      widget.convertText(bm.displayName),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 14,
                                        fontWeight: FontWeight.w600,
                                        color: pal.text,
                                      ),
                                    ),
                                    subtitle: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        if (bm.snippet.isNotEmpty)
                                          Padding(
                                            padding:
                                                const EdgeInsets.only(top: 3),
                                            child: Text(
                                              widget.convertText(bm.snippet),
                                              maxLines: 2,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: 12.5,
                                                color: pal.muted,
                                              ),
                                            ),
                                          ),
                                        Padding(
                                          padding:
                                              const EdgeInsets.only(top: 3),
                                          child: Text(
                                            '${widget.convertText(bm.chapterTitle)} · ${(bm.scrollRatio * 100).round()}%',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 11,
                                              color: pal.muted
                                                  .withValues(alpha: 0.72),
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                    trailing: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        IconButton(
                                          tooltip: '重命名',
                                          icon: Icon(
                                            Icons.edit_outlined,
                                            size: 18,
                                            color: pal.muted,
                                          ),
                                          onPressed: () =>
                                              widget.onRenameBookmark(bm),
                                        ),
                                        IconButton(
                                          tooltip: '删除书签',
                                          icon: Icon(
                                            Icons.delete_outline_rounded,
                                            size: 18,
                                            color: pal.muted,
                                          ),
                                          onPressed: () => widget.appState
                                              .removeNovelBookmark(
                                            widget.novel.id,
                                            bm.id,
                                          ),
                                        ),
                                      ],
                                    ),
                                    onTap: () {
                                      Navigator.pop(context);
                                      widget.onPickBookmark(bm);
                                    },
                                  );
                                },
                              ),
                  ),
                ],
              ],
            ),
          ),
          ),
        );
      },
    );
  }
}

class _ScopePill extends StatelessWidget {
  final NovelSearchScope scope;
  final NovelReaderPalette palette;
  final Color accent;
  final ValueChanged<NovelSearchScope> onChanged;

  const _ScopePill({
    required this.scope,
    required this.palette,
    required this.accent,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    Widget btn(NovelSearchScope s, String label) {
      final active = scope == s;
      return GestureDetector(
        onTap: () => onChanged(s),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          decoration: BoxDecoration(
            color: active ? accent : Colors.transparent,
            borderRadius: BorderRadius.circular(16),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12,
              fontWeight: active ? FontWeight.w600 : FontWeight.w400,
              color: active ? Colors.white : palette.muted,
            ),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: palette.bg.withValues(alpha: 0.72),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: palette.muted.withValues(alpha: 0.2)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          btn(NovelSearchScope.chapter, '本章'),
          btn(NovelSearchScope.book, '整本'),
        ],
      ),
    );
  }
}

class _TabButton extends StatelessWidget {
  final String label;
  final bool selected;
  final NovelReaderPalette palette;
  final Color accent;
  final VoidCallback onTap;

  const _TabButton({
    required this.label,
    required this.selected,
    required this.palette,
    required this.accent,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Text(
              label,
              style: TextStyle(
                fontSize: 14.5,
                fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                color: selected ? palette.text : palette.muted,
              ),
            ),
          ),
          AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            width: selected ? 20 : 0,
            height: 2.5,
            decoration: BoxDecoration(
              color: accent,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
        ],
      ),
    );
  }
}

class _TocScopePill extends StatelessWidget {
  final String label;
  final int count;
  final bool selected;
  final NovelReaderPalette palette;
  final Color accent;
  final VoidCallback onTap;

  const _TocScopePill({
    required this.label,
    required this.count,
    required this.selected,
    required this.palette,
    required this.accent,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(14),
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 150),
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 4),
        decoration: BoxDecoration(
          color: selected
              ? accent.withValues(alpha: 0.16)
              : palette.bg.withValues(alpha: 0.72),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: selected
                ? accent.withValues(alpha: 0.55)
                : palette.muted.withValues(alpha: 0.22),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                color: selected ? accent : palette.text,
              ),
            ),
            const SizedBox(width: 4),
            Text(
              '$count',
              style: TextStyle(
                fontSize: 11,
                color: selected
                    ? accent.withValues(alpha: 0.85)
                    : palette.muted,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

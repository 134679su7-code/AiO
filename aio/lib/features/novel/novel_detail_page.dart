import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'package:aio/core/services/media_export_service.dart';
import 'package:aio/core/services/native_pdf_service.dart';
import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/utils/chapter_title_formatter.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/core/widgets/async_cover.dart';
import 'package:aio/core/widgets/media_extra_dialogs.dart';
import 'package:aio/core/widgets/media_metadata_editor.dart';
import 'package:aio/core/widgets/stable_safe_area.dart';
import 'package:aio/features/music/music_controller.dart';
import 'package:aio/features/novel/novel_category_dialogs.dart';
import 'package:aio/features/novel/novel_reader_page.dart';
import 'package:aio/features/novel/novel_session_cache.dart';
import 'package:aio/features/novel/pdf_reader_page.dart';
import 'package:aio/features/sync/sync_controller.dart';
import 'package:aio/features/vault/vault_ui.dart';
import 'package:aio/src/rust/api/media.dart' as rust;
import 'package:aio/src/rust/api/models.dart';

typedef NovelJumpResult = ({
  int chapterIndex,
  double scrollRatio,
  String? highlightText,
  String? extraGroupId,
});

class NovelDetailPage extends StatefulWidget {
  final NovelItem novel;
  final AioAppState appState;
  final MusicController music;
  final SyncController? sync;
  final bool fromReader;
  final String? initialExtraGroupId;

  const NovelDetailPage({
    super.key,
    required this.novel,
    required this.appState,
    required this.music,
    this.sync,
    this.fromReader = false,
    this.initialExtraGroupId,
  });

  @override
  State<NovelDetailPage> createState() => _NovelDetailPageState();
}

class _NovelDetailPageState extends State<NovelDetailPage> {
  NovelTocResult? _toc;
  PdfDocInfo? _pdfInfo;
  bool _loading = true;
  String? _error;
  bool _reverseToc = false;
  String _tocQuery = '';
  bool _expandDesc = false;
  String? _selectedExtraGroupId;

  bool get _isPdf => widget.novel.format == 'pdf';

  NovelItem _resolveLatest() {
    for (final n in widget.appState.novels) {
      if (n.id == widget.novel.id) return n;
    }
    return widget.novel;
  }

  Future<void> _reloadTocFor(NovelItem novel) async {
    try {
      final toc = await NovelSessionCache.instance.getOrLoadToc(novel);
      if (mounted) {
        setState(() {
          _toc = toc;
          _loading = false;
        });
      }
    } catch (_) {}
  }

  @override
  void initState() {
    super.initState();
    _selectedExtraGroupId = widget.initialExtraGroupId;
    if (_isPdf) {
      final cachedPdf = NativePdfService.instance.peekInfo(widget.novel.absPath);
      if (cachedPdf != null) {
        _pdfInfo = cachedPdf;
        _loading = false;
      } else {
        _loadPdfInfo();
      }
      return;
    }
    final cached = NovelSessionCache.instance.peekToc(widget.novel);
    if (cached != null) {
      _toc = cached;
      _loading = false;
      final savedCh =
          widget.appState.novelProgress[widget.novel.id]?.chapterIndex ?? 0;
      NovelSessionCache.instance.prewarm(widget.novel, chapterIndex: savedCh);
    } else {
      _loadToc();
    }
  }

  Future<void> _loadPdfInfo() async {
    try {
      final info = await NativePdfService.instance.getInfo(widget.novel.absPath);
      if (mounted) {
        setState(() {
          _pdfInfo = info;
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

  Future<void> _loadToc() async {
    try {
      final toc = await NovelSessionCache.instance.getOrLoadToc(widget.novel);
      final savedCh =
          widget.appState.novelProgress[widget.novel.id]?.chapterIndex ?? 0;
      NovelSessionCache.instance.prewarm(widget.novel, chapterIndex: savedCh);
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

  String _fmtChars(int c) {
    if (c <= 0) return '';
    if (c >= 10000) return '${(c / 10000).toStringAsFixed(1)} 万字';
    return '$c 字';
  }

  String _convert(String text) {
    final mode = widget.appState.global.novelScriptMode;
    if (mode == 'original' || text.isEmpty) return text;
    return rust.convertChineseScript(text: text, mode: mode);
  }

  void _enterReader({
    int? chapterIndex,
    double? scrollRatio,
    String? highlightText,
    String? extraGroupId,
  }) {
    if (widget.fromReader) {
      if (chapterIndex != null || extraGroupId != widget.initialExtraGroupId) {
        final chapters = _toc?.chapters ?? const <NovelChapterMeta>[];
        final resolved = resolveNovelExtras(
          chapters,
          widget.appState.novelExtraGroupsFor(widget.novel.id),
        );
        final scopeChapters = extraGroupId == null
            ? resolved.mainChapters
            : (resolved.groupById(extraGroupId)?.chapters ??
                const <NovelChapterMeta>[]);
        final saved = extraGroupId == null
            ? widget.appState.novelProgress[widget.novel.id]
            : widget.appState
                .novelExtraProgressFor(widget.novel.id, extraGroupId);
        int? targetCh = chapterIndex;
        double targetRatio = scrollRatio ?? 0.0;
        if (targetCh == null && scopeChapters.isNotEmpty) {
          if (saved != null &&
              scopeChapters.any((c) => c.index == saved.chapterIndex)) {
            targetCh = saved.chapterIndex;
            targetRatio = saved.scrollRatio;
          } else {
            targetCh = scopeChapters.first.index;
          }
        }
        if (targetCh != null) {
          Navigator.of(context).pop<NovelJumpResult>((
            chapterIndex: targetCh,
            scrollRatio: targetRatio,
            highlightText: highlightText,
            extraGroupId: extraGroupId,
          ));
        } else {
          Navigator.of(context).pop();
        }
      } else {
        Navigator.of(context).pop();
      }
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => _isPdf
            ? PdfReaderPage(
                novel: widget.novel,
                appState: widget.appState,
                music: widget.music,
                initialPageIndex: chapterIndex,
              )
            : NovelReaderPage(
                novel: widget.novel,
                appState: widget.appState,
                music: widget.music,
                initialChapterIndex: chapterIndex,
                initialScrollRatio: scrollRatio,
                initialHighlightText: highlightText,
                initialExtraGroupId: extraGroupId,
              ),
      ),
    );
  }

  List<ExtraPickEntry> _buildPickEntries(
    List<NovelChapterMeta> chapters,
    ResolvedNovelExtras resolved, {
    String? editingGroupId,
  }) {
    final groupNameById = {
      for (final g in resolved.groups) g.group.id: g.group.name,
    };
    return List.generate(chapters.length, (i) {
      final ch = chapters[i];
      final ownerId = resolved.chapterToGroupId[ch.index];
      final otherName = (ownerId != null && ownerId != editingGroupId)
          ? groupNameById[ownerId]
          : null;
      return ExtraPickEntry(
        id: ch.index.toString(),
        orderNumber: i + 1,
        title: _convert(formatUnifiedChapterTitle(ch.title)),
        subtitle: _fmtChars(ch.charCount),
        otherGroupName: otherName,
      );
    });
  }

  List<NovelChapterRef> _refsFromPickedIds(
    List<NovelChapterMeta> chapters,
    Set<String> pickedIds,
  ) {
    final byId = {for (final ch in chapters) ch.index.toString(): ch};
    final refs = <NovelChapterRef>[];
    for (final id in pickedIds) {
      final ch = byId[id];
      if (ch != null) refs.add(NovelChapterRef.fromMeta(ch));
    }
    refs.sort((a, b) => a.index.compareTo(b.index));
    return refs;
  }

  Future<void> _createExtraGroup(
    NovelItem novel,
    List<NovelChapterMeta> chapters,
  ) async {
    final name = await MediaExtraDialogs.promptGroupName(
      context,
      title: '新建番外',
      confirmLabel: '下一步：选择章节',
      hintText: '例如：婚后番外、IF 线、特典',
    );
    if (name == null || !mounted) return;
    final resolved = resolveNovelExtras(
      chapters,
      widget.appState.novelExtraGroupsFor(novel.id),
    );
    final picked = await MediaExtraDialogs.pickExtraEntries(
      context,
      groupName: name,
      entries: _buildPickEntries(chapters, resolved),
      initialSelectedIds: const {},
      unitLabel: '章',
    );
    if (picked == null || !mounted) return;
    final refs = _refsFromPickedIds(chapters, picked);
    final created = await widget.appState.createNovelExtraGroup(
      novel.id,
      name,
      chapters: refs,
      tocChapters: chapters,
    );
    if (!mounted) return;
    setState(() => _selectedExtraGroupId = created.id);
    AioToast.show(
      context,
      '已创建番外「${created.name}」（${refs.length} 章）',
      tone: AioToastTone.success,
    );
  }

  Future<void> _manageExtraGroupChapters(
    NovelItem novel,
    List<NovelChapterMeta> chapters,
    NovelExtraGroup group,
  ) async {
    final resolved = resolveNovelExtras(
      chapters,
      widget.appState.novelExtraGroupsFor(novel.id),
    );
    final currentIds = {
      for (final ch
          in (resolved.groupById(group.id)?.chapters ?? const <NovelChapterMeta>[]))
        ch.index.toString(),
    };
    final picked = await MediaExtraDialogs.pickExtraEntries(
      context,
      groupName: group.name,
      entries: _buildPickEntries(chapters, resolved, editingGroupId: group.id),
      initialSelectedIds: currentIds,
      unitLabel: '章',
    );
    if (picked == null || !mounted) return;
    final refs = _refsFromPickedIds(chapters, picked);
    await widget.appState.setNovelExtraGroupChapters(
      novel.id,
      group.id,
      refs,
      tocChapters: chapters,
    );
    if (!mounted) return;
    AioToast.show(
      context,
      '已更新「${group.name}」（${refs.length} 章）',
      tone: AioToastTone.success,
    );
  }

  Future<void> _handleExtraGroupMenu(
    NovelItem novel,
    List<NovelChapterMeta> chapters,
    NovelExtraGroup group, {
    Offset? globalPos,
  }) async {
    final resolved = resolveNovelExtras(
      chapters,
      widget.appState.novelExtraGroupsFor(novel.id),
    );
    final count = resolved.groupById(group.id)?.chapters.length ?? 0;
    final action = await MediaExtraDialogs.showGroupActionMenu(
      context,
      groupName: group.name,
      itemCount: count,
      unitLabel: '章',
      globalPos: globalPos,
    );
    if (!mounted || action == null) return;
    switch (action) {
      case ExtraGroupMenuAction.manageChapters:
        await _manageExtraGroupChapters(novel, chapters, group);
      case ExtraGroupMenuAction.rename:
        final nextName = await MediaExtraDialogs.promptGroupName(
          context,
          title: '重命名番外',
          initialName: group.name,
          confirmLabel: '保存',
        );
        if (nextName != null && nextName != group.name && mounted) {
          await widget.appState.renameNovelExtraGroup(
            novel.id,
            group.id,
            nextName,
          );
          if (mounted) {
            AioToast.show(
              context,
              '已重命名为「$nextName」',
              tone: AioToastTone.success,
            );
          }
        }
      case ExtraGroupMenuAction.delete:
        final confirmed = await MediaExtraDialogs.confirmDeleteGroup(
          context,
          groupName: group.name,
          itemCount: count,
          unitLabel: '章',
        );
        if (confirmed && mounted) {
          await widget.appState.deleteNovelExtraGroup(
            novel.id,
            group.id,
            tocChapters: chapters,
          );
          if (mounted) {
            if (_selectedExtraGroupId == group.id) {
              setState(() => _selectedExtraGroupId = null);
            }
            AioToast.show(context, '已删除番外分组「${group.name}」');
          }
        }
    }
  }

  Future<void> _confirmDelete() async {
    final isVault = widget.novel.absPath.startsWith('aiov://');
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(isVault ? '从隐私空间删除？' : '删除图书？'),
        content: Text(
          isVault
              ? '将永久删除隐私空间中的加密图书「${widget.novel.title}」，无法恢复。'
              : (widget.appState.global.useLocalTrash
                  ? '将把「${widget.novel.title}」移入本地回收站。'
                  : '将永久删除本地文件「${widget.novel.relPath}」。'),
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
      if (isVault) {
        await widget.appState.deleteVaultItem('novel', widget.novel.id);
      } else {
        await widget.appState.deleteItem(widget.novel.absPath);
      }
      if (!mounted) return;
      if (widget.fromReader) {
        Navigator.of(context).popUntil((r) => r.isFirst);
      } else {
        Navigator.of(context).pop();
      }
    }
  }

  Future<void> _renameBookmark(NovelBookmark bm) async {
    final ctrl = TextEditingController(text: bm.displayName);
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('重命名书签'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          maxLength: 40,
          decoration: const InputDecoration(
            hintText: '输入书签名称',
            border: OutlineInputBorder(),
            isDense: true,
          ),
          onSubmitted: (v) => Navigator.pop(ctx, v),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (result != null && result.trim().isNotEmpty) {
      await widget.appState.renameNovelBookmark(
        widget.novel.id,
        bm.id,
        result.trim(),
      );
    }
  }

  void _openBookmarksSheet() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => ListenableBuilder(
        listenable: widget.appState,
        builder: (_, _) {
          final bookmarks =
              widget.appState.novelBookmarks[widget.novel.id] ?? const [];
          final scheme = Theme.of(ctx).colorScheme;
          return SafeArea(
            child: SizedBox(
              height: MediaQuery.sizeOf(ctx).height * 0.62,
              child: Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
                    child: Row(
                      children: [
                        Text(
                          '书签（${bookmarks.length}）',
                          style: const TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const Divider(height: 1),
                  Expanded(
                    child: bookmarks.isEmpty
                        ? Center(
                            child: Text(
                              '阅读时长按选中词句即可添加命名书签',
                              style: TextStyle(
                                fontSize: 13,
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          )
                        : ListView.separated(
                            itemCount: bookmarks.length,
                            separatorBuilder: (_, _) =>
                                const Divider(height: 1, indent: 20),
                            itemBuilder: (_, i) {
                              final bm = bookmarks[i];
                              return ListTile(
                                contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 20,
                                  vertical: 4,
                                ),
                                title: Text(
                                  _convert(bm.displayName),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                subtitle: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    if (bm.snippet.isNotEmpty)
                                      Padding(
                                        padding: const EdgeInsets.only(top: 3),
                                        child: Text(
                                          _convert(bm.snippet),
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 12.5,
                                            color: scheme.onSurfaceVariant,
                                          ),
                                        ),
                                      ),
                                    Padding(
                                      padding: const EdgeInsets.only(top: 3),
                                      child: Text(
                                        '${_convert(bm.chapterTitle)} · ${(bm.scrollRatio * 100).round()}%',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: scheme.onSurfaceVariant
                                              .withValues(alpha: 0.78),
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
                                      icon: const Icon(
                                        Icons.edit_outlined,
                                        size: 18,
                                      ),
                                      onPressed: () => _renameBookmark(bm),
                                    ),
                                    IconButton(
                                      tooltip: '删除书签',
                                      icon: const Icon(
                                        Icons.delete_outline_rounded,
                                        size: 18,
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
                                  Navigator.pop(ctx);
                                  final chapters =
                                      _toc?.chapters ?? const <NovelChapterMeta>[];
                                  final resolved = resolveNovelExtras(
                                    chapters,
                                    widget.appState
                                        .novelExtraGroupsFor(widget.novel.id),
                                  );
                                  _enterReader(
                                    chapterIndex: bm.chapterIndex,
                                    scrollRatio: bm.scrollRatio,
                                    highlightText: bm.snippet.isNotEmpty
                                        ? bm.snippet
                                        : null,
                                    extraGroupId:
                                        resolved.chapterToGroupId[bm.chapterIndex],
                                  );
                                },
                              );
                            },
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

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.appState,
      builder: (context, _) {
        final scheme = Theme.of(context).colorScheme;
        final novel = _resolveLatest();
        final progress = widget.appState.novelProgress[novel.id];
        final bookmarks = widget.appState.novelBookmarks[novel.id] ?? const [];
        final toc = _toc;
        final chapters = toc?.chapters ?? const <NovelChapterMeta>[];
        final extraGroups = widget.appState.novelExtraGroupsFor(novel.id);
        final resolved = resolveNovelExtras(chapters, extraGroups);
        final activeExtra = resolved.groupById(_selectedExtraGroupId);
        final activeExtraGroupId = activeExtra?.group.id;
        final canHaveExtras = !_isPdf && chapters.length >= 2;

        final scopeChapters =
            activeExtra == null ? resolved.mainChapters : activeExtra.chapters;
        final activeScopeProgress = activeExtraGroupId == null
            ? progress
            : widget.appState
                .novelExtraProgressFor(novel.id, activeExtraGroupId);

        final tags = toc?.tags ?? const <String>[];
        final coverKey = 'nvl_${novel.id}_${novel.modifiedMs}';
        final double effectiveMainRatio = () {
          if (progress == null) return 0.0;
          if (_isPdf || resolved.mainChapters.isEmpty) {
            return progress.overallProgress;
          }
          final pos = resolved.mainChapters
              .indexWhere((c) => c.index == progress.chapterIndex);
          if (pos >= 0) {
            return ((pos + progress.scrollRatio.clamp(0.0, 1.0)) /
                    resolved.mainChapters.length)
                .clamp(0.0, 1.0);
          }
          return progress.overallProgress;
        }();
        final pct = (effectiveMainRatio * 100).round();

        final List<NovelChapterMeta> visibleChapters;
        if (_tocQuery.isEmpty) {
          visibleChapters =
              _reverseToc ? scopeChapters.reversed.toList() : scopeChapters;
        } else {
          final q = _tocQuery.toLowerCase();
          final matched = scopeChapters
              .where((c) =>
                  c.title.toLowerCase().contains(q) ||
                  _convert(c.title).toLowerCase().contains(q) ||
                  _convert(formatUnifiedChapterTitle(c.title))
                      .toLowerCase()
                      .contains(q))
              .toList();
          visibleChapters = _reverseToc ? matched.reversed.toList() : matched;
        }

        final width = MediaQuery.sizeOf(context).width;
        final isWide = width >= 640;
        final coverW = isWide ? 136.0 : 108.0;
        final coverH = coverW / 0.68;

        final displayTitle = _convert(
          (toc != null && toc.title.isNotEmpty) ? toc.title : novel.title,
        );
        final displayAuthor = _convert(
          (toc != null && toc.author.isNotEmpty) ? toc.author : novel.author,
        );
        final displayDesc = _convert(toc?.description ?? '');
        final charsLabel =
            toc != null ? _fmtChars(toc.totalChars.toInt()) : '';

        return StableSystemInsetsScope(
          child: Scaffold(
            appBar: AppBar(
            backgroundColor: Colors.transparent,
            elevation: 0,
            scrolledUnderElevation: 0,
            title: Text(
              '书籍详情',
              style: TextStyle(
                fontSize: 15.5,
                fontWeight: FontWeight.w600,
                color: scheme.onSurface,
              ),
            ),
            actions: [
              if (!_isPdf && novel.format == 'epub')
                IconButton(
                  tooltip: '编辑信息与封面',
                  icon: const Icon(Icons.edit_outlined, size: 20),
                  onPressed: () async {
                    final ok = await MediaMetadataEditor.editEpub(
                      context,
                      widget.appState,
                      novel,
                    );
                    if (ok && mounted) {
                      await _reloadTocFor(_resolveLatest());
                    }
                  },
                ),
              const SizedBox(width: 4),
            ],
          ),
          body: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 820),
              child: CustomScrollView(
                slivers: [
                  // 1. Cover + Title + Author + Metadata
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(20, 6, 20, 16),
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
                                  spacing: 7,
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
                                    if (_isPdf && (_pdfInfo?.pageCount ?? 0) > 0)
                                      _MetaPill(
                                        label: '${_pdfInfo!.pageCount} 页',
                                        color: scheme.onSurfaceVariant,
                                      ),
                                    if (!_isPdf && chapters.isNotEmpty)
                                      _MetaPill(
                                        label: resolved.formatCountLabel(),
                                        color: scheme.onSurfaceVariant,
                                      ),
                                    if (charsLabel.isNotEmpty)
                                      _MetaPill(
                                        label: charsLabel,
                                        color: scheme.onSurfaceVariant,
                                      ),
                                  ],
                                ),
                                if (tags.isNotEmpty) ...[
                                  const SizedBox(height: 8),
                                  Wrap(
                                    spacing: 6,
                                    runSpacing: 6,
                                    children: [
                                      for (final tag in tags.take(6))
                                        _MetaPill(
                                          label: _convert(tag),
                                          color: scheme.onSurfaceVariant,
                                        ),
                                    ],
                                  ),
                                ],
                                if (progress != null) ...[
                                  const SizedBox(height: 12),
                                  ClipRRect(
                                    borderRadius: BorderRadius.circular(4),
                                    child: LinearProgressIndicator(
                                      value: effectiveMainRatio,
                                      minHeight: 4,
                                      backgroundColor:
                                          scheme.surfaceContainerHighest,
                                    ),
                                  ),
                                  const SizedBox(height: 5),
                                  Text(
                                    () {
                                      if (_isPdf) {
                                        return '已读 $pct% · 第 ${progress.chapterIndex + 1} 页';
                                      }
                                      if (resolved.extraCount > 0 &&
                                          resolved.mainChapters.isNotEmpty) {
                                        final mainPos = resolved.mainChapters
                                            .indexWhere(
                                          (c) =>
                                              c.index == progress.chapterIndex,
                                        );
                                        if (mainPos >= 0) {
                                          return '正文已读 $pct% · 第 ${mainPos + 1}/${resolved.mainCount} 章';
                                        }
                                      }
                                      return '已读 $pct% · 第 ${progress.chapterIndex + 1} 章';
                                    }(),
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: scheme.onSurfaceVariant,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),

                  // 2. Synopsis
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
                                  Row(
                                    children: [
                                      Text(
                                        '简介',
                                        style: TextStyle(
                                          fontSize: 12.5,
                                          fontWeight: FontWeight.w600,
                                          color: scheme.onSurfaceVariant,
                                        ),
                                      ),
                                      const Spacer(),
                                      if (displayDesc.length > 90)
                                        Text(
                                          _expandDesc ? '收起' : '展开',
                                          style: TextStyle(
                                            fontSize: 12,
                                            color: scheme.primary,
                                          ),
                                        ),
                                    ],
                                  ),
                                  const SizedBox(height: 8),
                                  Text(
                                    displayDesc,
                                    maxLines: _expandDesc ? null : 4,
                                    overflow: _expandDesc
                                        ? TextOverflow.visible
                                        : TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 13.5,
                                      height: 1.7,
                                      color: scheme.onSurface
                                          .withValues(alpha: 0.9),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),

                  // 3. TOC Header + Filter + Reverse (EPUB/TXT) or PDF Page Overview
                  if (_isPdf)
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
                        child: Card(
                          child: Padding(
                            padding: const EdgeInsets.all(16),
                            child: Row(
                              children: [
                                Icon(
                                  Icons.picture_as_pdf_rounded,
                                  color: scheme.primary,
                                  size: 24,
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        _loading
                                            ? '正在读取 PDF 信息…'
                                            : (_error != null
                                                ? '读取失败：$_error'
                                                : '共 ${_pdfInfo?.pageCount ?? 0} 页 · 原生高清渲染'),
                                        style: const TextStyle(
                                          fontSize: 14,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                      const SizedBox(height: 3),
                                      Text(
                                        '支持连续滚读、单页/双页切换、无级缩放与夜间护眼反色',
                                        style: TextStyle(
                                          fontSize: 12,
                                          color: scheme.onSurfaceVariant,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    )
                  else ...[
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(20, 4, 16, 8),
                      child: Row(
                        children: [
                          Text(
                            '目录',
                            style: Theme.of(context)
                                .textTheme
                                .titleMedium
                                ?.copyWith(fontWeight: FontWeight.w600),
                          ),
                          if (chapters.isNotEmpty) ...[
                            const SizedBox(width: 8),
                            Text(
                              '共 ${resolved.formatCountLabel()}',
                              style: TextStyle(
                                fontSize: 12,
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                          const Spacer(),
                          if (canHaveExtras && !resolved.hasGroups)
                            TextButton.icon(
                              onPressed: () =>
                                  _createExtraGroup(novel, chapters),
                              style: TextButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                padding:
                                    const EdgeInsets.symmetric(horizontal: 8),
                              ),
                              icon: const Icon(Icons.add_rounded, size: 16),
                              label: const Text(
                                '番外',
                                style: TextStyle(fontSize: 12.5),
                              ),
                            ),
                          TextButton.icon(
                            onPressed: () =>
                                setState(() => _reverseToc = !_reverseToc),
                            style: TextButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 8),
                            ),
                            icon: Icon(
                              _reverseToc
                                  ? Icons.arrow_upward_rounded
                                  : Icons.arrow_downward_rounded,
                              size: 16,
                            ),
                            label: Text(
                              _reverseToc ? '倒序' : '正序',
                              style: const TextStyle(fontSize: 12.5),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),

                  if (canHaveExtras && resolved.hasGroups)
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.only(bottom: 10),
                        child: ExtraScopePillBar(
                          mainCount: resolved.mainCount,
                          extraGroups: [
                            for (final g in resolved.groups)
                              (
                                id: g.group.id,
                                name: g.group.name,
                                count: g.chapters.length,
                              ),
                          ],
                          selectedGroupId: activeExtraGroupId,
                          onSelect: (gid) => setState(() {
                            _selectedExtraGroupId = gid;
                            _tocQuery = '';
                          }),
                          onCreateExtra: () =>
                              _createExtraGroup(novel, chapters),
                          onGroupMenu: (gid, {globalPos}) {
                            final target = resolved.groupById(gid);
                            if (target != null) {
                              _handleExtraGroupMenu(
                                novel,
                                chapters,
                                target.group,
                                globalPos: globalPos,
                              );
                            }
                          },
                        ),
                      ),
                    ),

                  if (activeExtra != null)
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(20, 0, 14, 8),
                        child: Row(
                          children: [
                            Text(
                              '番外进度独立记录，不影响正文',
                              style: TextStyle(
                                fontSize: 12,
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                            const Spacer(),
                            TextButton.icon(
                              style: TextButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                padding:
                                    const EdgeInsets.symmetric(horizontal: 8),
                              ),
                              onPressed: () => _manageExtraGroupChapters(
                                novel,
                                chapters,
                                activeExtra.group,
                              ),
                              icon: const Icon(
                                Icons.checklist_rounded,
                                size: 16,
                              ),
                              label: const Text(
                                '选择章节',
                                style: TextStyle(fontSize: 12.5),
                              ),
                            ),
                            IconButton(
                              tooltip: '番外分组选项',
                              visualDensity: VisualDensity.compact,
                              icon: Icon(
                                Icons.more_horiz_rounded,
                                size: 19,
                                color: scheme.onSurfaceVariant,
                              ),
                              onPressed: () => _handleExtraGroupMenu(
                                novel,
                                chapters,
                                activeExtra.group,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),

                  if (scopeChapters.length > 12)
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
                        child: SizedBox(
                          height: 36,
                          child: TextField(
                            onChanged: (v) =>
                                setState(() => _tocQuery = v.trim()),
                            decoration: InputDecoration(
                              hintText: '筛选章节',
                              prefixIcon:
                                  const Icon(Icons.search_rounded, size: 17),
                              isDense: true,
                              filled: true,
                              fillColor: scheme.surface,
                              contentPadding:
                                  const EdgeInsets.symmetric(vertical: 6),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(18),
                                borderSide:
                                    BorderSide(color: scheme.outlineVariant),
                              ),
                              enabledBorder: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(18),
                                borderSide:
                                    BorderSide(color: scheme.outlineVariant),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),

                  // 4. TOC List
                  if (_loading)
                    const SliverToBoxAdapter(
                      child: Padding(
                        padding: EdgeInsets.all(40),
                        child: Center(child: CircularProgressIndicator()),
                      ),
                    )
                  else if (_error != null)
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Center(
                          child: Text(
                            '目录加载失败：$_error',
                            style: TextStyle(color: scheme.error),
                          ),
                        ),
                      ),
                    )
                  else if (visibleChapters.isEmpty)
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(20, 28, 20, 40),
                        child: Center(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                _tocQuery.isNotEmpty
                                    ? '没有匹配的章节'
                                    : (activeExtra != null
                                        ? '「${activeExtra.group.name}」还没有选入章节'
                                        : '全部章节已归入番外，切换上方番外标签即可阅读'),
                                style: TextStyle(
                                  fontSize: 13.5,
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                              if (activeExtra != null && _tocQuery.isEmpty) ...[
                                const SizedBox(height: 12),
                                FilledButton.tonalIcon(
                                  onPressed: () => _manageExtraGroupChapters(
                                    novel,
                                    chapters,
                                    activeExtra.group,
                                  ),
                                  icon: const Icon(
                                    Icons.checklist_rounded,
                                    size: 17,
                                  ),
                                  label: const Text('从目录选择章节'),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    )
                  else
                    SliverPadding(
                      padding: const EdgeInsets.fromLTRB(20, 0, 20, 28),
                      sliver: SliverList.separated(
                        itemCount: visibleChapters.length,
                        separatorBuilder: (_, _) => Divider(
                          height: 1,
                          color: scheme.outlineVariant.withValues(alpha: 0.45),
                        ),
                        itemBuilder: (_, i) {
                          final ch = visibleChapters[i];
                          final isCurrent = activeScopeProgress != null &&
                              activeScopeProgress.chapterIndex == ch.index;
                          final chChars = _fmtChars(ch.charCount);
                          final chPct = isCurrent
                              ? '${(activeScopeProgress.scrollRatio * 100).round()}%'
                              : '';
                          return ListTile(
                            dense: true,
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            leading: isCurrent
                                ? Icon(
                                    Icons.my_location_rounded,
                                    size: 16,
                                    color: scheme.primary,
                                  )
                                : null,
                            minLeadingWidth: 18,
                            title: Text(
                              _convert(formatUnifiedChapterTitle(ch.title)),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 14,
                                fontFeatures: kTabularFigures,
                                fontWeight: isCurrent
                                    ? FontWeight.w600
                                    : FontWeight.w400,
                                color: isCurrent
                                    ? scheme.primary
                                    : scheme.onSurface,
                              ),
                            ),
                            subtitle: chChars.isNotEmpty
                                ? Text(
                                    chChars,
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: scheme.onSurfaceVariant
                                          .withValues(alpha: 0.75),
                                    ),
                                  )
                                : null,
                            trailing: isCurrent
                                ? Text(
                                    '读到 $chPct',
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w600,
                                      color: scheme.primary,
                                    ),
                                  )
                                : null,
                            onTap: () => _enterReader(
                              chapterIndex: ch.index,
                              scrollRatio: isCurrent
                                  ? activeScopeProgress.scrollRatio
                                  : 0.0,
                              extraGroupId: activeExtraGroupId,
                            ),
                          );
                        },
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),

          // Fixed minimalist bottom action bar: Left [Bookmarks, More], Right [Read / Continue]
          bottomNavigationBar: Material(
            color: scheme.surface,
            elevation: 0,
            child: Container(
              decoration: BoxDecoration(
                border: Border(
                  top: BorderSide(
                    color: scheme.outlineVariant.withValues(alpha: 0.55),
                  ),
                ),
              ),
              child: SafeArea(
                top: false,
                child: Center(
                  heightFactor: 1,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 820),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
                      child: Row(
                        children: [
                          if (!_isPdf)
                            TextButton.icon(
                              onPressed: _openBookmarksSheet,
                              icon: const Icon(
                                Icons.bookmarks_outlined,
                                size: 19,
                              ),
                              label: Text(
                                bookmarks.isEmpty
                                    ? '书签'
                                    : '书签 ${bookmarks.length}',
                                style: const TextStyle(fontSize: 13),
                              ),
                            ),
                          TextButton.icon(
                            onPressed: () =>
                                NovelCategoryDialogs.pickCategoriesForBook(
                              context,
                              widget.appState,
                              novel,
                            ),
                            icon: const Icon(
                              Icons.label_outline_rounded,
                              size: 19,
                            ),
                            label: Text(
                              () {
                                final cnt = widget.appState
                                    .collectionIdsForNovel(novel.id)
                                    .length;
                                return cnt == 0 ? '分类' : '分类 $cnt';
                              }(),
                              style: const TextStyle(fontSize: 13),
                            ),
                          ),
                          const SizedBox(width: 4),
                          // More menu (reveal on Windows, delete book)
                          PopupMenuButton<String>(
                            tooltip: '更多',
                            icon: Icon(
                              Icons.more_horiz_rounded,
                              color: scheme.onSurfaceVariant,
                            ),
                            onSelected: (v) async {
                              if (v == 'vault_send' && widget.sync != null) {
                                await VaultSendDeviceSheet.show(
                                  context,
                                  sync: widget.sync!,
                                  category: 'novel',
                                  itemId: novel.id,
                                  displayTitle: novel.title,
                                );
                              } else if (v == 'export_file') {
                                await MediaExportService.exportNovel(
                                  context,
                                  novel,
                                );
                              } else if (v == 'export_public') {
                                await widget.appState.exportVaultItemToPublic(
                                  'novel',
                                  novel.id,
                                );
                                if (!context.mounted) return;
                                if (widget.fromReader) {
                                  Navigator.of(context).popUntil((r) => r.isFirst);
                                } else {
                                  Navigator.of(context).pop();
                                }
                              } else if (v == 'reveal') {
                                await widget.appState
                                    .revealInExplorer(novel.absPath);
                              } else if (v == 'delete') {
                                await _confirmDelete();
                              }
                            },
                            itemBuilder: (_) {
                              final isVault = novel.absPath.startsWith('aiov://');
                              return [
                                if (isVault && widget.sync != null)
                                  const PopupMenuItem(
                                    value: 'vault_send',
                                    child: Text('隐私互传给其他设备…'),
                                  ),
                                PopupMenuItem(
                                  value: 'export_file',
                                  child: Text(isVault ? '解密导出到本地…' : '导出到本地…'),
                                ),
                                if (isVault)
                                  const PopupMenuItem(
                                    value: 'export_public',
                                    child: Text('移出到公开书库'),
                                  ),
                                if (Platform.isWindows && !isVault)
                                  const PopupMenuItem(
                                    value: 'reveal',
                                    child: Text('在资源管理器中显示'),
                                  ),
                                PopupMenuItem(
                                  value: 'delete',
                                  child: Text(isVault ? '从隐私空间删除' : '删除本书'),
                                ),
                              ];
                            },
                          ),
                          const Spacer(),
                          FilledButton.icon(
                            onPressed: (!_isPdf &&
                                    !_loading &&
                                    scopeChapters.isEmpty)
                                ? null
                                : () => _enterReader(
                                      extraGroupId: activeExtraGroupId,
                                    ),
                            style: FilledButton.styleFrom(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 22,
                                vertical: 12,
                              ),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(14),
                              ),
                            ),
                            icon: const Icon(
                              Icons.auto_stories_rounded,
                              size: 18,
                            ),
                            label: Text(
                              activeExtraGroupId != null
                                  ? (activeScopeProgress != null
                                      ? '继续番外'
                                      : '阅读番外')
                                  : (progress != null ? '继续阅读' : '阅读'),
                              style: const TextStyle(
                                fontSize: 14.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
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
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.11),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 11.5,
          fontWeight: FontWeight.w500,
          color: color,
        ),
      ),
    );
  }
}

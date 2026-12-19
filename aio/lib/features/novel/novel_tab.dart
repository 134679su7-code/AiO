import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'package:aio/core/services/native_pdf_service.dart';
import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/core/widgets/async_cover.dart';
import 'package:aio/core/widgets/hover_card.dart';
import 'package:aio/core/widgets/library_welcome_card.dart';
import 'package:aio/core/widgets/media_metadata_editor.dart';
import 'package:aio/features/music/music_controller.dart';
import 'package:aio/features/novel/novel_category_dialogs.dart';
import 'package:aio/features/novel/novel_detail_page.dart';
import 'package:aio/features/novel/novel_reader_page.dart';
import 'package:aio/features/novel/novel_session_cache.dart';
import 'package:aio/features/novel/pdf_reader_page.dart';
import 'package:aio/features/sync/pending_offline_section.dart';
import 'package:aio/features/sync/sync_controller.dart';
import 'package:aio/features/vault/vault_ui.dart';
import 'package:aio/src/rust/api/models.dart';

enum _NovelView { recent, collection, folders }

class NovelTab extends StatefulWidget {
  final AioAppState appState;
  final MusicController music;
  final SyncController sync;
  final VoidCallback onOpenSettings;
  final Widget? mobileStatusBadge;
  final void Function(NovelItem novel)? onConvertTxtToEpub;

  const NovelTab({
    super.key,
    required this.appState,
    required this.music,
    required this.sync,
    required this.onOpenSettings,
    this.mobileStatusBadge,
    this.onConvertTxtToEpub,
  });

  @override
  State<NovelTab> createState() => _NovelTabState();
}

class _NovelTabState extends State<NovelTab> {
  _NovelView _view = _NovelView.recent;
  String? _selectedCollectionId;
  String _query = '';
  String? _selectedFolder;
  String? _lastPrewarmedKey;

  /// Unified ordering: read books first by most recently read, then unread books
  /// by most recently imported/modified (newest first).
  List<NovelItem> _sortByRecent(List<NovelItem> list) {
    final sorted = List<NovelItem>.from(list);
    sorted.sort((a, b) {
      final pa = widget.appState.novelProgress[a.id];
      final pb = widget.appState.novelProgress[b.id];
      if (pa != null && pb != null) {
        final cmp = pb.updatedAtMs.compareTo(pa.updatedAtMs);
        if (cmp != 0) return cmp;
      } else if (pa != null) {
        return -1;
      } else if (pb != null) {
        return 1;
      }
      final mCmp = b.modifiedMs.compareTo(a.modifiedMs);
      if (mCmp != 0) return mCmp;
      return a.title.compareTo(b.title);
    });
    return sorted;
  }

  void _maybePrewarmTopNovel(List<NovelItem> sortedNovels) {
    if (sortedNovels.isEmpty) return;
    final target = sortedNovels.first;
    final p = widget.appState.novelProgress[target.id];
    final targetCh = p?.chapterIndex ?? 0;
    final key = '${target.absPath}|${target.modifiedMs}|$targetCh';
    if (_lastPrewarmedKey == key) return;
    _lastPrewarmedKey = key;
    if (target.format == 'pdf') {
      NativePdfService.instance.getInfo(target.absPath).catchError(
            (_) => const PdfDocInfo(
              pageCount: 0,
              firstWidth: 595,
              firstHeight: 842,
            ),
          );
    } else {
      NovelSessionCache.instance.prewarm(target, chapterIndex: targetCh);
    }
  }

  void _openNovelDetail(NovelItem novel) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => NovelDetailPage(
          novel: novel,
          appState: widget.appState,
          music: widget.music,
          sync: widget.sync,
        ),
      ),
    );
  }

  void _openNovelReader(NovelItem novel) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => novel.format == 'pdf'
            ? PdfReaderPage(
                novel: novel,
                appState: widget.appState,
                music: widget.music,
              )
            : NovelReaderPage(
                novel: novel,
                appState: widget.appState,
                music: widget.music,
              ),
      ),
    );
  }

  void _handleNovelTap(NovelItem novel) {
    final hasProgress = widget.appState.novelProgress.containsKey(novel.id);
    if (hasProgress) {
      _openNovelReader(novel);
    } else {
      _openNovelDetail(novel);
    }
  }

  Future<void> _exportVaultNovel(NovelItem novel) async {
    try {
      await widget.appState.exportVaultItemToPublic('novel', novel.id);
      if (mounted) {
        AioToast.show(
          context,
          '已将《${novel.title}》移出到公开书库',
          tone: AioToastTone.success,
        );
      }
    } catch (e) {
      if (mounted) {
        AioToast.show(context, '移出失败：$e', tone: AioToastTone.error);
      }
    }
  }

  Future<void> _showMobileActionSheet(NovelItem novel) async {
    final isVault = novel.absPath.startsWith('aiov://');
    final choice = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.label_outline_rounded),
              title: const Text('加入分类'),
              onTap: () => Navigator.pop(ctx, 'category'),
            ),
            if (novel.format == 'epub')
              ListTile(
                leading: const Icon(Icons.edit_outlined),
                title: const Text('编辑信息与封面'),
                onTap: () => Navigator.pop(ctx, 'edit'),
              ),
            if ((novel.format == 'epub' || novel.format == 'txt') &&
                widget.onConvertTxtToEpub != null)
              ListTile(
                leading: const Icon(Icons.auto_fix_high_rounded),
                title: Text(
                  novel.format == 'epub' ? '编辑章节与续更…' : '整理为标准 EPUB 3…',
                ),
                onTap: () => Navigator.pop(ctx, 'to_epub'),
              ),
            ListTile(
              leading: const Icon(Icons.info_outline_rounded),
              title: const Text('查看详情'),
              onTap: () => Navigator.pop(ctx, 'detail'),
            ),
            ListTile(
              leading: const Icon(Icons.auto_stories_rounded),
              title: const Text('直接阅读'),
              onTap: () => Navigator.pop(ctx, 'open'),
            ),
            if (isVault)
              ListTile(
                leading: const Icon(Icons.enhanced_encryption_outlined),
                title: const Text('隐私互传给其他设备…'),
                onTap: () => Navigator.pop(ctx, 'vault_send'),
              ),
            if (isVault)
              ListTile(
                leading: const Icon(Icons.drive_file_move_rtl_outlined),
                title: const Text('移出到公开书库'),
                onTap: () => Navigator.pop(ctx, 'export_public'),
              ),
            if (Platform.isWindows && !isVault)
              ListTile(
                leading: const Icon(Icons.folder_open_rounded),
                title: const Text('在资源管理器中显示'),
                onTap: () => Navigator.pop(ctx, 'reveal'),
              ),
            ListTile(
              leading: Icon(
                Icons.delete_outline_rounded,
                color: Theme.of(ctx).colorScheme.error,
              ),
              title: Text(
                isVault ? '从隐私空间删除' : '删除本地文件',
                style: TextStyle(color: Theme.of(ctx).colorScheme.error),
              ),
              onTap: () => Navigator.pop(ctx, 'delete'),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (!mounted) return;
    if (choice == 'category') {
      await NovelCategoryDialogs.pickCategoriesForBook(
        context,
        widget.appState,
        novel,
      );
    } else if (choice == 'edit') {
      await MediaMetadataEditor.editEpub(context, widget.appState, novel);
    } else if (choice == 'to_epub') {
      widget.onConvertTxtToEpub?.call(novel);
    } else if (choice == 'detail') {
      _openNovelDetail(novel);
    } else if (choice == 'open') {
      _openNovelReader(novel);
    } else if (choice == 'vault_send') {
      await VaultSendDeviceSheet.show(
        context,
        sync: widget.sync,
        category: 'novel',
        itemId: novel.id,
        displayTitle: novel.title,
      );
    } else if (choice == 'export_public') {
      await _exportVaultNovel(novel);
    } else if (choice == 'reveal') {
      await widget.appState.revealInExplorer(novel.absPath);
    } else if (choice == 'delete') {
      await _confirmDelete(novel);
    }
  }

  Future<void> _confirmDelete(NovelItem novel) async {
    final isVault = novel.absPath.startsWith('aiov://');
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(isVault ? '从隐私空间删除？' : '删除图书？'),
        content: Text(
          isVault
              ? '将永久删除隐私空间中的加密图书「${novel.title}」，无法恢复。'
              : (widget.appState.global.useLocalTrash
                  ? '将把「${novel.title}」移入本地 .trash 回收缓冲。'
                  : '将永久删除本地文件「${novel.relPath}」。'),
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
        await widget.appState.deleteVaultItem('novel', novel.id);
      } else {
        await widget.appState.deleteItem(novel.absPath);
      }
    }
  }

  Future<void> _showContextMenu(NovelItem novel, Offset pos) async {
    final isVault = novel.absPath.startsWith('aiov://');
    final choice = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(pos.dx, pos.dy, pos.dx + 1, pos.dy + 1),
      items: [
        const PopupMenuItem(value: 'category', child: Text('加入分类')),
        if (novel.format == 'epub')
          const PopupMenuItem(value: 'edit', child: Text('编辑信息与封面')),
        if ((novel.format == 'epub' || novel.format == 'txt') &&
            widget.onConvertTxtToEpub != null)
          PopupMenuItem(
            value: 'to_epub',
            child: Text(
              novel.format == 'epub' ? '编辑章节与续更…' : '整理为标准 EPUB 3…',
            ),
          ),
        const PopupMenuItem(value: 'detail', child: Text('查看详情')),
        const PopupMenuItem(value: 'open', child: Text('直接阅读')),
        if (isVault)
          const PopupMenuItem(value: 'vault_send', child: Text('隐私互传给其他设备…')),
        if (isVault)
          const PopupMenuItem(value: 'export_public', child: Text('移出到公开书库')),
        if (Platform.isWindows && !isVault)
          const PopupMenuItem(value: 'reveal', child: Text('在资源管理器中显示')),
        PopupMenuItem(
          value: 'delete',
          child: Text(isVault ? '从隐私空间删除' : '删除本地文件'),
        ),
      ],
    );
    if (!mounted) return;
    if (choice == 'category') {
      await NovelCategoryDialogs.pickCategoriesForBook(
        context,
        widget.appState,
        novel,
      );
    } else if (choice == 'edit') {
      await MediaMetadataEditor.editEpub(context, widget.appState, novel);
    } else if (choice == 'to_epub') {
      widget.onConvertTxtToEpub?.call(novel);
    } else if (choice == 'detail') {
      _openNovelDetail(novel);
    } else if (choice == 'open') {
      _openNovelReader(novel);
    } else if (choice == 'vault_send') {
      await VaultSendDeviceSheet.show(
        context,
        sync: widget.sync,
        category: 'novel',
        itemId: novel.id,
        displayTitle: novel.title,
      );
    } else if (choice == 'export_public') {
      await _exportVaultNovel(novel);
    } else if (choice == 'reveal') {
      await widget.appState.revealInExplorer(novel.absPath);
    } else if (choice == 'delete') {
      await _confirmDelete(novel);
    }
  }

  Future<void> _showCollectionMenu(
    NovelCollection col, {
    Offset? globalPos,
  }) async {
    String? choice;
    if (globalPos != null) {
      choice = await showMenu<String>(
        context: context,
        position: RelativeRect.fromLTRB(
          globalPos.dx,
          globalPos.dy,
          globalPos.dx + 1,
          globalPos.dy + 1,
        ),
        items: const [
          PopupMenuItem(value: 'books', child: Text('管理书目')),
          PopupMenuItem(value: 'rename', child: Text('重命名分类')),
          PopupMenuItem(value: 'delete', child: Text('删除分类')),
        ],
      );
    } else {
      choice = await showModalBottomSheet<String>(
        context: context,
        showDragHandle: true,
        builder: (ctx) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                title: Text(
                  col.name,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle: Text('${col.novelIds.length} 本书'),
              ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.playlist_add_check_rounded),
                title: const Text('管理书目'),
                onTap: () => Navigator.pop(ctx, 'books'),
              ),
              ListTile(
                leading: const Icon(Icons.edit_outlined),
                title: const Text('重命名分类'),
                onTap: () => Navigator.pop(ctx, 'rename'),
              ),
              ListTile(
                leading: Icon(
                  Icons.delete_outline_rounded,
                  color: Theme.of(ctx).colorScheme.error,
                ),
                title: Text(
                  '删除分类',
                  style: TextStyle(color: Theme.of(ctx).colorScheme.error),
                ),
                onTap: () => Navigator.pop(ctx, 'delete'),
              ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      );
    }
    if (!mounted || choice == null) return;
    if (choice == 'books') {
      await NovelCategoryDialogs.manageBooksInCategory(
        context,
        widget.appState,
        col,
      );
    } else if (choice == 'rename') {
      await NovelCategoryDialogs.showRename(context, widget.appState, col);
    } else if (choice == 'delete') {
      final deleted =
          await NovelCategoryDialogs.confirmDelete(context, widget.appState, col);
      if (deleted && mounted && _selectedCollectionId == col.id) {
        setState(() {
          _view = _NovelView.recent;
          _selectedCollectionId = null;
        });
      }
    }
  }

  Future<void> _handleCreateCategory() async {
    final created =
        await NovelCategoryDialogs.showCreate(context, widget.appState);
    if (created != null && mounted) {
      setState(() {
        _view = _NovelView.collection;
        _selectedCollectionId = created.id;
        _selectedFolder = null;
      });
    }
  }

  Widget _buildGrid(List<NovelItem> list) {
    final scheme = Theme.of(context).colorScheme;
    final filtered = _query.isEmpty
        ? list
        : list.where((n) {
            final q = _query.toLowerCase();
            return n.title.toLowerCase().contains(q) ||
                n.author.toLowerCase().contains(q);
          }).toList();

    if (filtered.isEmpty) {
      return Center(
        child: Text(
          '没有匹配的图书',
          style: TextStyle(color: scheme.onSurfaceVariant),
        ),
      );
    }

    final width = MediaQuery.sizeOf(context).width;
    final cols =
        width >= 1150 ? 6 : (width >= 820 ? 4 : (width >= 560 ? 3 : 2));

    return GridView.builder(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 110),
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: cols,
        mainAxisSpacing: 18,
        crossAxisSpacing: 16,
        childAspectRatio: 0.62,
      ),
      itemCount: filtered.length,
      itemBuilder: (_, i) {
        final novel = filtered[i];
        final progress = widget.appState.novelProgress[novel.id];
        final pct = ((progress?.overallProgress ?? 0) * 100).round();

        final coverKey = 'nvl_${novel.id}_${novel.modifiedMs}';

        return HoverMediaCard(
          borderRadius: BorderRadius.circular(14),
          onSecondaryTap: (pos) => _showContextMenu(novel, pos),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(14),
                  child: Stack(
                    children: [
                      Positioned.fill(
                        child: AsyncCover(
                          cacheKey: coverKey,
                          initialBytes: widget.appState.peekCover(coverKey),
                          loader: () => widget.appState.loadNovelCover(novel),
                          fallbackLabel: novel.title,
                          fallbackIcon: novel.format == 'pdf'
                              ? Icons.picture_as_pdf_rounded
                              : Icons.menu_book_rounded,
                          borderRadius: BorderRadius.circular(14),
                        ),
                      ),
                      Positioned(
                        top: 8,
                        right: 8,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 2.5,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.56),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Text(
                            novel.format.toUpperCase(),
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 10,
                              fontWeight: FontWeight.w600,
                              letterSpacing: 0.4,
                            ),
                          ),
                        ),
                      ),
                      if (progress != null)
                        Positioned(
                          left: 0,
                          right: 0,
                          bottom: 0,
                          child: LinearProgressIndicator(
                            value: progress.overallProgress,
                            minHeight: 3.5,
                            backgroundColor: Colors.black26,
                          ),
                        ),
                      Positioned.fill(
                        child: Material(
                          type: MaterialType.transparency,
                          child: InkWell(
                            key: ValueKey('novel_cover_${novel.id}'),
                            borderRadius: BorderRadius.circular(14),
                            onTap: () => _handleNovelTap(novel),
                            onLongPress: () => _showMobileActionSheet(novel),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 4),
              Material(
                type: MaterialType.transparency,
                child: InkWell(
                  key: ValueKey('novel_info_${novel.id}'),
                  borderRadius: BorderRadius.circular(8),
                  onTap: () => _openNovelDetail(novel),
                  onLongPress: () => _showMobileActionSheet(novel),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(2, 4, 2, 2),
                    child: SizedBox(
                      width: double.infinity,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            novel.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontWeight: FontWeight.w600,
                              fontSize: 13.5,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            progress != null
                                ? '${novel.author} · $pct%'
                                : novel.author,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildCollectionView(
    NovelCollection col,
    List<NovelItem> allSortedNovels,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final idSet = col.novelIds.toSet();
    final books = allSortedNovels.where((n) => idSet.contains(n.id)).toList();

    if (books.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.bookmarks_outlined,
                size: 38,
                color: scheme.onSurfaceVariant.withValues(alpha: 0.55),
              ),
              const SizedBox(height: 10),
              Text(
                '「${col.name}」里还没有书',
                style: TextStyle(
                  fontSize: 14,
                  color: scheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 14),
              FilledButton.icon(
                onPressed: () => NovelCategoryDialogs.manageBooksInCategory(
                  context,
                  widget.appState,
                  col,
                ),
                icon: const Icon(Icons.playlist_add_rounded, size: 18),
                label: const Text('选择书目加入'),
              ),
            ],
          ),
        ),
      );
    }

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 2, 16, 2),
          child: Row(
            children: [
              Text(
                '${books.length} 本',
                style: TextStyle(
                  fontSize: 12.5,
                  color: scheme.onSurfaceVariant,
                ),
              ),
              const Spacer(),
              TextButton.icon(
                onPressed: () => NovelCategoryDialogs.manageBooksInCategory(
                  context,
                  widget.appState,
                  col,
                ),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                ),
                icon: const Icon(Icons.playlist_add_check_rounded, size: 17),
                label: const Text('管理书目', style: TextStyle(fontSize: 12.5)),
              ),
              IconButton(
                tooltip: '分类选项',
                visualDensity: VisualDensity.compact,
                icon: Icon(
                  Icons.more_horiz_rounded,
                  size: 19,
                  color: scheme.onSurfaceVariant,
                ),
                onPressed: () => _showCollectionMenu(col),
              ),
            ],
          ),
        ),
        Expanded(child: _buildGrid(books)),
      ],
    );
  }

  Widget _buildFoldersView(List<NovelItem> novels) {
    final Map<String, List<NovelItem>> byFolder = {};
    for (final n in novels) {
      final k = n.folder.isEmpty ? '根目录' : n.folder;
      byFolder.putIfAbsent(k, () => []).add(n);
    }

    if (_selectedFolder != null && byFolder.containsKey(_selectedFolder)) {
      return Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 4, 20, 4),
            child: Row(
              children: [
                IconButton(
                  icon: const Icon(Icons.arrow_back_rounded),
                  onPressed: () => setState(() => _selectedFolder = null),
                ),
                Text(
                  _selectedFolder!,
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
          Expanded(child: _buildGrid(_sortByRecent(byFolder[_selectedFolder]!))),
        ],
      );
    }

    final folders = byFolder.keys.toList()..sort();
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 110),
      itemCount: folders.length,
      separatorBuilder: (_, _) => const SizedBox(height: 10),
      itemBuilder: (_, i) {
        final f = folders[i];
        return Card(
          child: ListTile(
            leading: Icon(
              Icons.folder_outlined,
              color: Theme.of(context).colorScheme.primary,
            ),
            title: Text(f, style: const TextStyle(fontWeight: FontWeight.w500)),
            subtitle: Text('${byFolder[f]!.length} 本图书'),
            trailing: const Icon(Icons.chevron_right_rounded),
            onTap: () => setState(() => _selectedFolder = f),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([widget.appState, widget.sync.pendingRevision]),
      builder: (context, _) {
        final novels = widget.appState.novels;
        final sortedNovels = _sortByRecent(novels);
        _maybePrewarmTopNovel(sortedNovels);
        final pendingOffline = widget.sync.pendingForCategory('novel');
        final scheme = Theme.of(context).colorScheme;
        final collections = widget.appState.novelCollections;

        NovelCollection? activeCollection;
        if (_view == _NovelView.collection && _selectedCollectionId != null) {
          for (final c in collections) {
            if (c.id == _selectedCollectionId) {
              activeCollection = c;
              break;
            }
          }
          if (activeCollection == null) {
            _view = _NovelView.recent;
            _selectedCollectionId = null;
          }
        }

        if (novels.isEmpty) {
          return Column(
            children: [
              if (widget.mobileStatusBadge != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 12, 20, 0),
                  child: Row(
                    children: [
                      Text(
                        '图书',
                        style: Theme.of(context)
                            .textTheme
                            .headlineSmall
                            ?.copyWith(fontWeight: FontWeight.w600),
                      ),
                      const Spacer(),
                      widget.mobileStatusBadge!,
                    ],
                  ),
                ),
              if (pendingOffline.isNotEmpty && !widget.appState.isVaultUnlocked) ...[
                const SizedBox(height: 8),
                PendingOfflineBanner(
                  sync: widget.sync,
                  category: 'novel',
                  categoryLabel: '图书',
                ),
              ],
              Expanded(
                child: EmptyShelfHint(
                  appState: widget.appState,
                  icon: Icons.menu_book_rounded,
                  categoryLabel: '图书',
                  subdirName: 'Novels',
                  formatsHint: 'EPUB / PDF / TXT',
                ),
              ),
            ],
          );
        }

        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 8),
              child: Row(
                children: [
                  Text(
                    '图书',
                    style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: SizedBox(
                      height: 38,
                      child: TextField(
                        onChanged: (v) => setState(() => _query = v.trim()),
                        decoration: InputDecoration(
                          hintText: '搜索书名或作者',
                          prefixIcon: const Icon(Icons.search_rounded, size: 18),
                          isDense: true,
                          filled: true,
                          fillColor: scheme.surface,
                          contentPadding: const EdgeInsets.symmetric(vertical: 8),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(20),
                            borderSide: BorderSide(color: scheme.outlineVariant),
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(20),
                            borderSide: BorderSide(color: scheme.outlineVariant),
                          ),
                        ),
                      ),
                    ),
                  ),
                  if (widget.mobileStatusBadge != null) ...[
                    const SizedBox(width: 10),
                    widget.mobileStatusBadge!,
                  ],
                ],
              ),
            ),
            SizedBox(
              height: 44,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 20),
                children: [
                  // Default merged view: Recent (read first by recency, unread by import order)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ChoiceChip(
                      label: const Text('最近'),
                      selected: _view == _NovelView.recent,
                      onSelected: (_) => setState(() {
                        _view = _NovelView.recent;
                        _selectedCollectionId = null;
                        _selectedFolder = null;
                      }),
                    ),
                  ),
                  // User custom categories (flat pill tabs, long-press or right-click to manage)
                  for (final col in collections)
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: GestureDetector(
                        onLongPress: () => _showCollectionMenu(col),
                        onSecondaryTapDown: (d) => _showCollectionMenu(
                          col,
                          globalPos: d.globalPosition,
                        ),
                        child: ChoiceChip(
                          label: Text(col.name),
                          selected: _view == _NovelView.collection &&
                              _selectedCollectionId == col.id,
                          onSelected: (_) => setState(() {
                            _view = _NovelView.collection;
                            _selectedCollectionId = col.id;
                            _selectedFolder = null;
                          }),
                        ),
                      ),
                    ),
                  // Disk folders view
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ChoiceChip(
                      label: const Text('文件夹'),
                      selected: _view == _NovelView.folders,
                      onSelected: (_) => setState(() {
                        _view = _NovelView.folders;
                        _selectedCollectionId = null;
                        _selectedFolder = null;
                      }),
                    ),
                  ),
                  // Compact "+" chip to create a new custom category
                  ActionChip(
                    tooltip: '新建分类',
                    avatar: Icon(
                      Icons.add_rounded,
                      size: 16,
                      color: scheme.primary,
                    ),
                    label: Text(
                      '分类',
                      style: TextStyle(color: scheme.primary, fontSize: 13),
                    ),
                    onPressed: _handleCreateCategory,
                  ),
                ],
              ),
            ),
            const SizedBox(height: 4),
            if (!widget.appState.isVaultUnlocked)
              PendingOfflineBanner(
                sync: widget.sync,
                category: 'novel',
                categoryLabel: '图书',
              ),
            Expanded(
              child: switch (_view) {
                _NovelView.recent => _buildGrid(sortedNovels),
                _NovelView.collection => activeCollection != null
                    ? _buildCollectionView(activeCollection, sortedNovels)
                    : _buildGrid(sortedNovels),
                _NovelView.folders => _buildFoldersView(sortedNovels),
              },
            ),
          ],
        );
      },
    );
  }
}

import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/core/widgets/async_cover.dart';
import 'package:aio/core/widgets/hover_card.dart';
import 'package:aio/core/widgets/library_welcome_card.dart';
import 'package:aio/core/widgets/media_metadata_editor.dart';
import 'package:aio/core/widgets/shelf_bundle_ui.dart';
import 'package:aio/features/comic/comic_category_dialogs.dart';
import 'package:aio/features/comic/comic_detail_page.dart';
import 'package:aio/features/comic/comic_reader_page.dart';
import 'package:aio/features/music/music_controller.dart';
import 'package:aio/features/sync/pending_offline_section.dart';
import 'package:aio/features/sync/sync_controller.dart';
import 'package:aio/features/vault/vault_ui.dart';
import 'package:aio/src/rust/api/models.dart';

enum _ComicView { recent, collection, folders }

class _ComicShelfEntry {
  final ComicSeries? single;
  final ShelfBundle? bundle;
  final List<ComicSeries> members;
  final int activityMs;
  final int modifiedMs;
  final String sortTitle;

  _ComicShelfEntry.single(
    ComicSeries item, {
    required this.activityMs,
    required this.modifiedMs,
  })  : single = item,
        bundle = null,
        members = const [],
        sortTitle = item.title;

  _ComicShelfEntry.bundle(
    ShelfBundle b, {
    required this.members,
    required this.activityMs,
    required this.modifiedMs,
  })  : single = null,
        bundle = b,
        sortTitle = b.name;
}

class ComicTab extends StatefulWidget {
  final AioAppState appState;
  final MusicController music;
  final SyncController sync;
  final VoidCallback onOpenSettings;
  final Widget? mobileStatusBadge;
  final void Function(ComicSeries series)? onEditComicInOrganizer;

  const ComicTab({
    super.key,
    required this.appState,
    required this.music,
    required this.sync,
    required this.onOpenSettings,
    this.mobileStatusBadge,
    this.onEditComicInOrganizer,
  });

  @override
  State<ComicTab> createState() => _ComicTabState();
}

class _ComicTabState extends State<ComicTab> {
  _ComicView _view = _ComicView.recent;
  String? _selectedCollectionId;
  String _query = '';
  String? _selectedFolder;

  String _seriesRootAbsPath(ComicSeries series) {
    if (series.volumes.length <= 1) {
      return series.volumes.isNotEmpty
          ? series.volumes.first.absPath
          : series.coverVolumePath;
    }
    final root = widget.appState.resolvedLibraryRootPath;
    final sub = series.relPath.replaceAll('/', Platform.pathSeparator);
    return '$root${Platform.pathSeparator}$sub';
  }

  /// Unified ordering: read comics first by most recently read, then unread
  /// comics by most recently imported/modified (newest first).
  List<ComicSeries> _sortByRecent(List<ComicSeries> list) {
    final sorted = List<ComicSeries>.from(list);
    sorted.sort((a, b) {
      final ta = widget.appState.latestComicActivityMs(a.id);
      final tb = widget.appState.latestComicActivityMs(b.id);
      if (ta > 0 && tb > 0) {
        final cmp = tb.compareTo(ta);
        if (cmp != 0) return cmp;
      } else if (ta > 0) {
        return -1;
      } else if (tb > 0) {
        return 1;
      }
      final mCmp = b.modifiedMs.compareTo(a.modifiedMs);
      if (mCmp != 0) return mCmp;
      return a.title.compareTo(b.title);
    });
    return sorted;
  }

  void _openComicDetail(
    ComicSeries series, {
    bool manageChapters = false,
    BuildContext? navContext,
  }) {
    Navigator.of(navContext ?? context).push(
      MaterialPageRoute(
        builder: (_) => ComicDetailPage(
          series: series,
          appState: widget.appState,
          music: widget.music,
          sync: widget.sync,
          initialManageChapters: manageChapters,
        ),
      ),
    );
  }

  void _openComicReader(ComicSeries series, {BuildContext? navContext}) {
    if (series.volumes.isEmpty) return;
    final resolved = resolveComicExtras(
      series,
      widget.appState.comicExtraGroupsFor(series.id),
    );
    final mainVols = resolved.mainVolumes;
    if (mainVols.isEmpty) {
      _openComicDetail(series, navContext: navContext);
      return;
    }
    final prog = widget.appState.comicProgress[series.id];
    int volIdx = 0;
    int? pageIdx;
    if (prog != null) {
      final idx = mainVols.indexWhere((v) => v.id == prog.volumeId);
      if (idx >= 0) {
        volIdx = idx;
        pageIdx = prog.pageIndex;
      }
    }
    Navigator.of(navContext ?? context).push(
      MaterialPageRoute(
        builder: (_) => ComicReaderPage(
          series: series,
          initialVolumeIndex: volIdx,
          initialVolumeId: mainVols[volIdx].id,
          initialPageIndex: pageIdx,
          initialExtraGroupId: null,
          appState: widget.appState,
          music: widget.music,
        ),
      ),
    );
  }

  void _handleComicTap(ComicSeries series, {BuildContext? navContext}) {
    final hasProgress = widget.appState.comicProgress.containsKey(series.id);
    if (hasProgress) {
      _openComicReader(series, navContext: navContext);
    } else {
      _openComicDetail(series, navContext: navContext);
    }
  }

  Future<void> _exportVaultComic(ComicSeries series) async {
    try {
      await widget.appState.exportVaultItemToPublic('comic', series.id);
      if (mounted) {
        AioToast.show(
          context,
          '已将《${series.title}》移出到公开书库',
          tone: AioToastTone.success,
        );
      }
    } catch (e) {
      if (mounted) {
        AioToast.show(context, '移出失败：$e', tone: AioToastTone.error);
      }
    }
  }

  Future<bool> _confirmDeleteWholeSeries(ComicSeries series) async {
    final isVault = series.id.startsWith('vcms_');
    final targetPath = _seriesRootAbsPath(series);
    final isMulti = series.volumes.length > 1;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(isVault
            ? '从隐私空间删除？'
            : (isMulti ? '删除整部漫画？' : '删除漫画？')),
        content: Text(
          isVault
              ? '将永久删除隐私空间中的加密漫画《${series.title}》（共 ${series.volumes.length} 话），无法恢复。'
              : (widget.appState.global.useLocalTrash
                  ? (isMulti
                      ? '将把《${series.title}》整部目录（共 ${series.volumes.length} 话）移入本地回收站。'
                      : '将把《${series.title}》移入本地回收站。')
                  : '将永久删除本地文件「$targetPath」。'),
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
            child: Text(isMulti && !isVault ? '删除整部' : '删除'),
          ),
        ],
      ),
    );
    if (ok == true) {
      final res = isVault
          ? await widget.appState.deleteVaultItem('comic', series.id)
          : await widget.appState.deleteItem(targetPath);
      if (res && mounted) {
        AioToast.show(
          context,
          '已删除《${series.title}》',
          tone: AioToastTone.success,
        );
      }
      return res;
    }
    return false;
  }

  Future<void> _showMobileActionSheet(
    ComicSeries series, {
    BuildContext? actionContext,
    bool inBundlePopover = false,
  }) async {
    final hostCtx = actionContext ?? context;
    final isVault = series.id.startsWith('vcms_');
    final isMulti = series.volumes.length > 1;
    final currentBundle = widget.appState.bundleForComic(series.id);
    final choice = await showModalBottomSheet<String>(
      context: hostCtx,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (currentBundle != null)
              ListTile(
                leading: const Icon(Icons.link_off_rounded),
                title: Text('移出合集「${currentBundle.name}」'),
                onTap: () => Navigator.pop(ctx, 'bundle_remove'),
              ),
            ListTile(
              leading: const Icon(Icons.layers_outlined),
              title: Text(currentBundle != null ? '更换所属合集…' : '移入合集…'),
              onTap: () => Navigator.pop(ctx, 'bundle_pick'),
            ),
            ListTile(
              leading: const Icon(Icons.label_outline_rounded),
              title: const Text('加入分类'),
              onTap: () => Navigator.pop(ctx, 'category'),
            ),
            ListTile(
              leading: const Icon(Icons.edit_outlined),
              title: const Text('编辑信息与封面'),
              onTap: () => Navigator.pop(ctx, 'edit'),
            ),
            if (widget.onEditComicInOrganizer != null)
              ListTile(
                leading: const Icon(Icons.collections_bookmark_outlined),
                title: const Text('编辑章节与追加新话…'),
                onTap: () => Navigator.pop(ctx, 'organize_comic'),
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
            if (isMulti && !isVault)
              ListTile(
                leading: const Icon(Icons.delete_sweep_outlined),
                title: const Text('按话删除…'),
                onTap: () => Navigator.pop(ctx, 'delete_chapter'),
              ),
            ListTile(
              leading: Icon(
                Icons.delete_outline_rounded,
                color: Theme.of(ctx).colorScheme.error,
              ),
              title: Text(
                isVault
                    ? '从隐私空间删除'
                    : (isMulti ? '删除整部漫画' : '删除本地文件'),
                style: TextStyle(color: Theme.of(ctx).colorScheme.error),
              ),
              onTap: () => Navigator.pop(ctx, 'delete_whole'),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (!mounted || !hostCtx.mounted || choice == null) return;
    if (choice == 'bundle_remove') {
      await widget.appState.removeItemFromShelfBundle(
        isComic: true,
        itemId: series.id,
      );
      if (hostCtx.mounted) {
        AioToast.show(
          hostCtx,
          '已将《${series.title}》移回主书架',
          tone: AioToastTone.success,
        );
      }
    } else if (choice == 'bundle_pick') {
      await ShelfBundleDialogs.pickBundleForItem<ComicSeries>(
        context: hostCtx,
        appState: widget.appState,
        isComic: true,
        item: series,
        allItems: widget.appState.comics,
        unitLabel: '部',
        itemIdOf: (c) => c.id,
        itemTitleOf: (c) => c.title,
        itemSubtitleOf: (c) => c.author.isNotEmpty
            ? c.author
            : '${c.volumes.length} 话',
      );
    } else if (choice == 'category') {
      await ComicCategoryDialogs.pickCategoriesForSeries(
        hostCtx,
        widget.appState,
        series,
      );
    } else if (choice == 'edit') {
      await MediaMetadataEditor.editComic(hostCtx, widget.appState, series);
    } else if (choice == 'organize_comic') {
      if (inBundlePopover) {
        await Navigator.of(hostCtx).maybePop();
      }
      widget.onEditComicInOrganizer?.call(series);
    } else if (choice == 'detail') {
      _openComicDetail(series, navContext: hostCtx);
    } else if (choice == 'open') {
      _openComicReader(series, navContext: hostCtx);
    } else if (choice == 'vault_send') {
      await VaultSendDeviceSheet.show(
        hostCtx,
        sync: widget.sync,
        category: 'comic',
        itemId: series.id,
        displayTitle: series.title,
      );
    } else if (choice == 'export_public') {
      await _exportVaultComic(series);
    } else if (choice == 'reveal') {
      await widget.appState.revealInExplorer(_seriesRootAbsPath(series));
    } else if (choice == 'delete_chapter') {
      _openComicDetail(series, manageChapters: true, navContext: hostCtx);
    } else if (choice == 'delete_whole') {
      await _confirmDeleteWholeSeries(series);
    }
  }

  Future<void> _showContextMenu(
    ComicSeries series,
    Offset pos, {
    BuildContext? actionContext,
    bool inBundlePopover = false,
  }) async {
    final hostCtx = actionContext ?? context;
    final isVault = series.id.startsWith('vcms_');
    final isMulti = series.volumes.length > 1;
    final currentBundle = widget.appState.bundleForComic(series.id);
    final choice = await showMenu<String>(
      context: hostCtx,
      position: RelativeRect.fromLTRB(pos.dx, pos.dy, pos.dx + 1, pos.dy + 1),
      items: [
        if (currentBundle != null)
          PopupMenuItem(
            value: 'bundle_remove',
            child: Text('移出合集「${currentBundle.name}」'),
          ),
        PopupMenuItem(
          value: 'bundle_pick',
          child: Text(currentBundle != null ? '更换所属合集…' : '移入合集…'),
        ),
        const PopupMenuItem(value: 'category', child: Text('加入分类')),
        const PopupMenuItem(value: 'edit', child: Text('编辑信息与封面')),
        if (widget.onEditComicInOrganizer != null)
          const PopupMenuItem(
            value: 'organize_comic',
            child: Text('编辑章节与追加新话…'),
          ),
        const PopupMenuItem(value: 'detail', child: Text('查看详情')),
        const PopupMenuItem(value: 'open', child: Text('直接阅读')),
        if (isVault)
          const PopupMenuItem(value: 'vault_send', child: Text('隐私互传给其他设备…')),
        if (isVault)
          const PopupMenuItem(value: 'export_public', child: Text('移出到公开书库')),
        if (Platform.isWindows && !isVault)
          const PopupMenuItem(value: 'reveal', child: Text('在资源管理器中显示')),
        if (isMulti && !isVault)
          const PopupMenuItem(value: 'delete_chapter', child: Text('按话删除…')),
        PopupMenuItem(
          value: 'delete_whole',
          child: Text(isVault
              ? '从隐私空间删除'
              : (isMulti ? '删除整部漫画' : '删除本地文件')),
        ),
      ],
    );
    if (!mounted || !hostCtx.mounted || choice == null) return;
    if (choice == 'bundle_remove') {
      await widget.appState.removeItemFromShelfBundle(
        isComic: true,
        itemId: series.id,
      );
      if (hostCtx.mounted) {
        AioToast.show(
          hostCtx,
          '已将《${series.title}》移回主书架',
          tone: AioToastTone.success,
        );
      }
    } else if (choice == 'bundle_pick') {
      await ShelfBundleDialogs.pickBundleForItem<ComicSeries>(
        context: hostCtx,
        appState: widget.appState,
        isComic: true,
        item: series,
        allItems: widget.appState.comics,
        unitLabel: '部',
        itemIdOf: (c) => c.id,
        itemTitleOf: (c) => c.title,
        itemSubtitleOf: (c) => c.author.isNotEmpty
            ? c.author
            : '${c.volumes.length} 话',
      );
    } else if (choice == 'category') {
      await ComicCategoryDialogs.pickCategoriesForSeries(
        hostCtx,
        widget.appState,
        series,
      );
    } else if (choice == 'edit') {
      await MediaMetadataEditor.editComic(hostCtx, widget.appState, series);
    } else if (choice == 'organize_comic') {
      if (inBundlePopover) {
        await Navigator.of(hostCtx).maybePop();
      }
      widget.onEditComicInOrganizer?.call(series);
    } else if (choice == 'detail') {
      _openComicDetail(series, navContext: hostCtx);
    } else if (choice == 'open') {
      _openComicReader(series, navContext: hostCtx);
    } else if (choice == 'vault_send') {
      await VaultSendDeviceSheet.show(
        hostCtx,
        sync: widget.sync,
        category: 'comic',
        itemId: series.id,
        displayTitle: series.title,
      );
    } else if (choice == 'export_public') {
      await _exportVaultComic(series);
    } else if (choice == 'reveal') {
      await widget.appState.revealInExplorer(_seriesRootAbsPath(series));
    } else if (choice == 'delete_chapter') {
      _openComicDetail(series, manageChapters: true, navContext: hostCtx);
    } else if (choice == 'delete_whole') {
      await _confirmDeleteWholeSeries(series);
    }
  }

  Future<void> _showCollectionMenu(
    ComicCollection col, {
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
          PopupMenuItem(value: 'items', child: Text('管理漫画')),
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
                subtitle: Text('${col.comicIds.length} 部漫画'),
              ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.playlist_add_check_rounded),
                title: const Text('管理漫画'),
                onTap: () => Navigator.pop(ctx, 'items'),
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
    if (choice == 'items') {
      await ComicCategoryDialogs.manageSeriesInCategory(
        context,
        widget.appState,
        col,
      );
    } else if (choice == 'rename') {
      await ComicCategoryDialogs.showRename(context, widget.appState, col);
    } else if (choice == 'delete') {
      final deleted =
          await ComicCategoryDialogs.confirmDelete(context, widget.appState, col);
      if (deleted && mounted && _selectedCollectionId == col.id) {
        setState(() {
          _view = _ComicView.recent;
          _selectedCollectionId = null;
        });
      }
    }
  }

  Future<void> _handleCreateCategory() async {
    final created =
        await ComicCategoryDialogs.showCreate(context, widget.appState);
    if (created != null && mounted) {
      setState(() {
        _view = _ComicView.collection;
        _selectedCollectionId = created.id;
        _selectedFolder = null;
      });
    }
  }

  Widget _buildComicCard(
    BuildContext cardContext,
    ComicSeries series, {
    bool compact = false,
  }) {
    final scheme = Theme.of(cardContext).colorScheme;
    final extraGroups = widget.appState.comicExtraGroupsFor(series.id);
    final resolved = resolveComicExtras(series, extraGroups);
    final prog = widget.appState.comicProgress[series.id];
    final overallRatio = computeComicSeriesProgress(
      series,
      prog,
      extraGroups: extraGroups,
    );
    final pct = (overallRatio * 100).round();
    final coverKey = comicCoverCacheKey(series);
    final radius = BorderRadius.circular(compact ? 11 : 14);

    final subtitle = () {
      if (prog != null && resolved.mainVolumes.isNotEmpty) {
        final mainVols = resolved.mainVolumes;
        final volIdx = mainVols.indexWhere((v) => v.id == prog.volumeId);
        if (mainVols.length > 1 && volIdx >= 0) {
          return '第 ${volIdx + 1}/${mainVols.length} 话 · $pct%';
        }
        return '第 ${prog.pageIndex + 1}/${prog.totalPages} 页 · $pct%';
      }
      if (series.author.isNotEmpty) {
        return series.author;
      }
      return '${series.totalPagesHint} 页';
    }();

    return HoverMediaCard(
      borderRadius: radius,
      onSecondaryTap: (pos) => _showContextMenu(
        series,
        pos,
        actionContext: cardContext,
        inBundlePopover: compact,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: ClipRRect(
              borderRadius: radius,
              child: Stack(
                children: [
                  Positioned.fill(
                    child: AsyncCover(
                      cacheKey: coverKey,
                      initialBytes: widget.appState.peekCover(coverKey),
                      loader: () => widget.appState.loadComicCover(series),
                      fallbackLabel: series.title,
                      fallbackIcon: Icons.auto_stories_rounded,
                      borderRadius: radius,
                    ),
                  ),
                  Positioned(
                    top: compact ? 6 : 8,
                    right: compact ? 6 : 8,
                    child: Container(
                      padding: EdgeInsets.symmetric(
                        horizontal: compact ? 5.5 : 7,
                        vertical: compact ? 2 : 2.5,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.58),
                        borderRadius: BorderRadius.circular(compact ? 6 : 8),
                      ),
                      child: Text(
                        series.volumes.length > 1
                            ? resolved.formatCountLabel()
                            : '${series.totalPagesHint} 页',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: compact ? 9.5 : 10.5,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                  ),
                  if (prog != null)
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 0,
                      child: LinearProgressIndicator(
                        value: overallRatio,
                        minHeight: compact ? 3.0 : 3.5,
                        backgroundColor: Colors.black26,
                      ),
                    ),
                  Positioned.fill(
                    child: Material(
                      type: MaterialType.transparency,
                      child: InkWell(
                        key: ValueKey(
                          compact
                              ? 'bundle_comic_cover_${series.id}'
                              : 'comic_cover_${series.id}',
                        ),
                        borderRadius: radius,
                        onTap: () =>
                            _handleComicTap(series, navContext: cardContext),
                        onLongPress: () => _showMobileActionSheet(
                          series,
                          actionContext: cardContext,
                          inBundlePopover: compact,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          SizedBox(height: compact ? 3 : 4),
          Material(
            type: MaterialType.transparency,
            child: InkWell(
              key: ValueKey(
                compact
                    ? 'bundle_comic_info_${series.id}'
                    : 'comic_info_${series.id}',
              ),
              borderRadius: BorderRadius.circular(8),
              onTap: () => _openComicDetail(series, navContext: cardContext),
              onLongPress: () => _showMobileActionSheet(
                series,
                actionContext: cardContext,
                inBundlePopover: compact,
              ),
              child: Padding(
                padding: EdgeInsets.fromLTRB(2, compact ? 2.5 : 4, 2, 2),
                child: SizedBox(
                  width: double.infinity,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        series.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontWeight: FontWeight.w600,
                          fontSize: compact ? 12.0 : 13.5,
                        ),
                      ),
                      const SizedBox(height: 1.5),
                      Text(
                        subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: compact ? 10.5 : 11.5,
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
  }

  void _openComicBundlePopover(ShelfBundle bundle, {Rect? sourceRect}) {
    showShelfBundlePopover<ComicSeries>(
      context: context,
      appState: widget.appState,
      isComic: true,
      bundleId: bundle.id,
      unitLabel: '部',
      resolveAllItems: () => widget.appState.comics,
      sortMembers: _sortByRecent,
      itemIdOf: (c) => c.id,
      itemTitleOf: (c) => c.title,
      itemSubtitleOf: (c) =>
          c.author.isNotEmpty ? c.author : '${c.volumes.length} 话',
      compactItemBuilder: (popCtx, series) =>
          _buildComicCard(popCtx, series, compact: true),
      sourceRect: sourceRect,
    );
  }

  Widget _buildComicBundleCard(
    ShelfBundle bundle,
    List<ComicSeries> members,
    List<ComicSeries> allComics,
  ) {
    int startedCount = 0;
    double progressSum = 0;
    String? latestReadTitle;
    int latestReadTs = 0;

    for (final s in members) {
      final prog = widget.appState.comicProgress[s.id];
      if (prog != null) {
        startedCount++;
        progressSum += computeComicSeriesProgress(
          s,
          prog,
          extraGroups: widget.appState.comicExtraGroupsFor(s.id),
        );
        final ts = widget.appState.latestComicActivityMs(s.id);
        if (ts >= latestReadTs) {
          latestReadTs = ts;
          latestReadTitle = s.title;
        }
      }
    }

    final subtitle = startedCount > 0 && latestReadTitle != null
        ? '已读 $startedCount/${members.length} 部 · $latestReadTitle'
        : (bundle.description.isNotEmpty
            ? bundle.description
            : '合集 · ${members.length} 部');

    return ShelfBundleCard<ComicSeries>(
      bundle: bundle,
      members: members,
      unitLabel: '部',
      subtitle: subtitle,
      progressRatio:
          startedCount > 0 && members.isNotEmpty ? progressSum / members.length : null,
      itemIdOf: (s) => s.id,
      coverSpecOf: (s) {
        final key = comicCoverCacheKey(s);
        return BundleCoverSpec(
          cacheKey: key,
          initialBytes: widget.appState.peekCover(key),
          loader: () => widget.appState.loadComicCover(s),
          fallbackLabel: s.title,
          fallbackIcon: Icons.auto_stories_rounded,
        );
      },
      onTap: (rect) => _openComicBundlePopover(bundle, sourceRect: rect),
      onLongPress: () => ShelfBundleDialogs.showBundleMenu<ComicSeries>(
        context: context,
        appState: widget.appState,
        isComic: true,
        bundle: bundle,
        allItems: allComics,
        members: members,
        unitLabel: '部',
        itemIdOf: (c) => c.id,
        itemTitleOf: (c) => c.title,
        itemSubtitleOf: (c) =>
            c.author.isNotEmpty ? c.author : '${c.volumes.length} 话',
        onOpenPopover: () => _openComicBundlePopover(bundle),
      ),
      onSecondaryTap: (pos) => ShelfBundleDialogs.showBundleMenu<ComicSeries>(
        context: context,
        appState: widget.appState,
        isComic: true,
        bundle: bundle,
        allItems: allComics,
        members: members,
        unitLabel: '部',
        itemIdOf: (c) => c.id,
        itemTitleOf: (c) => c.title,
        itemSubtitleOf: (c) =>
            c.author.isNotEmpty ? c.author : '${c.volumes.length} 话',
        onOpenPopover: () => _openComicBundlePopover(bundle),
        globalPos: pos,
      ),
    );
  }

  Widget _buildRecentShelf(List<ComicSeries> sortedComics) {
    final scheme = Theme.of(context).colorScheme;
    final bundles = widget.appState.comicBundles;
    if (bundles.isEmpty) {
      return _buildGrid(sortedComics);
    }

    final byId = <String, ComicSeries>{for (final c in sortedComics) c.id: c};
    final entries = <_ComicShelfEntry>[];

    if (_query.isEmpty) {
      final bundledIds = <String>{};
      for (final b in bundles) {
        final members = <ComicSeries>[
          for (final id in b.itemIds)
            if (byId.containsKey(id)) byId[id]!,
        ];
        for (final m in members) {
          bundledIds.add(m.id);
        }
        final sortedMembers = _sortByRecent(members);
        entries.add(
          _ComicShelfEntry.bundle(
            b,
            members: sortedMembers,
            activityMs:
                widget.appState.latestComicBundleActivityMs(b, sortedMembers),
            modifiedMs:
                widget.appState.latestComicBundleModifiedMs(b, sortedMembers),
          ),
        );
      }
      for (final c in sortedComics) {
        if (!bundledIds.contains(c.id)) {
          entries.add(
            _ComicShelfEntry.single(
              c,
              activityMs: widget.appState.latestComicActivityMs(c.id),
              modifiedMs: c.modifiedMs,
            ),
          );
        }
      }
    } else {
      // Search penetrates bundles so users find individual short comics AND matching bundle names
      final q = _query.toLowerCase();
      for (final b in bundles) {
        if (b.name.toLowerCase().contains(q) ||
            b.description.toLowerCase().contains(q)) {
          final members = _sortByRecent([
            for (final id in b.itemIds)
              if (byId.containsKey(id)) byId[id]!,
          ]);
          entries.add(
            _ComicShelfEntry.bundle(
              b,
              members: members,
              activityMs:
                  widget.appState.latestComicBundleActivityMs(b, members),
              modifiedMs:
                  widget.appState.latestComicBundleModifiedMs(b, members),
            ),
          );
        }
      }
      for (final c in sortedComics) {
        final matches = c.title.toLowerCase().contains(q) ||
            c.author.toLowerCase().contains(q) ||
            c.tags.any((t) => t.toLowerCase().contains(q));
        if (matches) {
          entries.add(
            _ComicShelfEntry.single(
              c,
              activityMs: widget.appState.latestComicActivityMs(c.id),
              modifiedMs: c.modifiedMs,
            ),
          );
        }
      }
    }

    entries.sort((a, b) {
      if (a.activityMs > 0 && b.activityMs > 0) {
        final cmp = b.activityMs.compareTo(a.activityMs);
        if (cmp != 0) return cmp;
      } else if (a.activityMs > 0) {
        return -1;
      } else if (b.activityMs > 0) {
        return 1;
      }
      final mCmp = b.modifiedMs.compareTo(a.modifiedMs);
      if (mCmp != 0) return mCmp;
      return a.sortTitle.compareTo(b.sortTitle);
    });

    if (entries.isEmpty) {
      return Center(
        child: Text(
          '没有匹配的漫画',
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
      itemCount: entries.length,
      itemBuilder: (ctx, i) {
        final entry = entries[i];
        if (entry.bundle != null) {
          return _buildComicBundleCard(
            entry.bundle!,
            entry.members,
            sortedComics,
          );
        }
        return _buildComicCard(ctx, entry.single!);
      },
    );
  }

  Widget _buildGrid(List<ComicSeries> list) {
    final scheme = Theme.of(context).colorScheme;
    final filtered = _query.isEmpty
        ? list
        : list.where((c) {
            final q = _query.toLowerCase();
            if (c.title.toLowerCase().contains(q)) return true;
            if (c.author.toLowerCase().contains(q)) return true;
            for (final t in c.tags) {
              if (t.toLowerCase().contains(q)) return true;
            }
            return false;
          }).toList();

    if (filtered.isEmpty) {
      return Center(
        child: Text(
          '没有匹配的漫画',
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
      itemBuilder: (ctx, i) => _buildComicCard(ctx, filtered[i]),
    );
  }

  Widget _buildCollectionView(
    ComicCollection col,
    List<ComicSeries> allSortedComics,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final idSet = col.comicIds.toSet();
    final items = allSortedComics.where((c) => idSet.contains(c.id)).toList();

    if (items.isEmpty) {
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
                '「${col.name}」里还没有漫画',
                style: TextStyle(
                  fontSize: 14,
                  color: scheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 14),
              FilledButton.icon(
                onPressed: () => ComicCategoryDialogs.manageSeriesInCategory(
                  context,
                  widget.appState,
                  col,
                ),
                icon: const Icon(Icons.playlist_add_rounded, size: 18),
                label: const Text('选择漫画加入'),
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
                '${items.length} 部',
                style: TextStyle(
                  fontSize: 12.5,
                  color: scheme.onSurfaceVariant,
                ),
              ),
              const Spacer(),
              TextButton.icon(
                onPressed: () => ComicCategoryDialogs.manageSeriesInCategory(
                  context,
                  widget.appState,
                  col,
                ),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                ),
                icon: const Icon(Icons.playlist_add_check_rounded, size: 17),
                label: const Text('管理漫画', style: TextStyle(fontSize: 12.5)),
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
        Expanded(child: _buildGrid(items)),
      ],
    );
  }

  Widget _buildFoldersView(List<ComicSeries> comics) {
    final Map<String, List<ComicSeries>> byFolder = {};
    for (final c in comics) {
      final k = c.folder.isEmpty ? '根目录' : c.folder;
      byFolder.putIfAbsent(k, () => []).add(c);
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
            subtitle: Text('${byFolder[f]!.length} 部漫画'),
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
        final comics = widget.appState.comics;
        final sortedComics = _sortByRecent(comics);
        final pendingOffline = widget.sync.pendingForCategory('comic');
        final scheme = Theme.of(context).colorScheme;
        final collections = widget.appState.comicCollections;

        ComicCollection? activeCollection;
        if (_view == _ComicView.collection && _selectedCollectionId != null) {
          for (final c in collections) {
            if (c.id == _selectedCollectionId) {
              activeCollection = c;
              break;
            }
          }
          if (activeCollection == null) {
            _view = _ComicView.recent;
            _selectedCollectionId = null;
          }
        }

        if (comics.isEmpty) {
          return Column(
            children: [
              if (widget.mobileStatusBadge != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 12, 20, 0),
                  child: Row(
                    children: [
                      Text(
                        '漫画',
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
                  category: 'comic',
                  categoryLabel: '漫画',
                ),
              ],
              Expanded(
                child: EmptyShelfHint(
                  appState: widget.appState,
                  icon: Icons.auto_stories_rounded,
                  categoryLabel: '漫画',
                  subdirName: 'Comics',
                  formatsHint: 'CBZ / ZIP / 7Z / 图片文件夹',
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
                    '漫画',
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
                          hintText: '搜索漫画名称、作者或标签',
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
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ChoiceChip(
                      label: const Text('最近'),
                      selected: _view == _ComicView.recent,
                      onSelected: (_) => setState(() {
                        _view = _ComicView.recent;
                        _selectedCollectionId = null;
                        _selectedFolder = null;
                      }),
                    ),
                  ),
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
                          selected: _view == _ComicView.collection &&
                              _selectedCollectionId == col.id,
                          onSelected: (_) => setState(() {
                            _view = _ComicView.collection;
                            _selectedCollectionId = col.id;
                            _selectedFolder = null;
                          }),
                        ),
                      ),
                    ),
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ChoiceChip(
                      label: const Text('文件夹'),
                      selected: _view == _ComicView.folders,
                      onSelected: (_) => setState(() {
                        _view = _ComicView.folders;
                        _selectedCollectionId = null;
                        _selectedFolder = null;
                      }),
                    ),
                  ),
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
                category: 'comic',
                categoryLabel: '漫画',
              ),
            Expanded(
              child: switch (_view) {
                _ComicView.recent => _buildRecentShelf(sortedComics),
                _ComicView.collection => activeCollection != null
                    ? _buildCollectionView(activeCollection, sortedComics)
                    : _buildRecentShelf(sortedComics),
                _ComicView.folders => _buildFoldersView(sortedComics),
              },
            ),
          ],
        );
      },
    );
  }
}

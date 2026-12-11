import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/core/widgets/async_cover.dart';
import 'package:aio/core/widgets/hover_card.dart';
import 'package:aio/core/widgets/library_welcome_card.dart';
import 'package:aio/features/comic/comic_reader_page.dart';
import 'package:aio/features/music/music_controller.dart';
import 'package:aio/features/sync/pending_offline_section.dart';
import 'package:aio/features/sync/sync_controller.dart';
import 'package:aio/src/rust/api/models.dart';

class ComicTab extends StatefulWidget {
  final AioAppState appState;
  final MusicController music;
  final SyncController sync;
  final VoidCallback onOpenSettings;
  final Widget? mobileStatusBadge;

  const ComicTab({
    super.key,
    required this.appState,
    required this.music,
    required this.sync,
    required this.onOpenSettings,
    this.mobileStatusBadge,
  });

  @override
  State<ComicTab> createState() => _ComicTabState();
}

class _ComicTabState extends State<ComicTab> {
  String _query = '';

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

  void _openSeries(ComicSeries series, {bool focusDeleteMode = false}) {
    if (!focusDeleteMode && series.volumes.length == 1) {
      _openVolume(series, 0);
      return;
    }

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => ListenableBuilder(
        listenable: widget.appState,
        builder: (_, _) {
          final latestSeries = widget.appState.comics
              .where((c) => c.id == series.id)
              .firstOrNull;
          if (latestSeries == null || latestSeries.volumes.isEmpty) {
            return const SizedBox(
              height: 160,
              child: Center(child: Text('该漫画已从本地移除')),
            );
          }
          final saved = widget.appState.comicProgress[latestSeries.id];
          return DraggableScrollableSheet(
            expand: false,
            initialChildSize: 0.6,
            maxChildSize: 0.9,
            builder: (_, scrollCtrl) => Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 12, 10),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              latestSeries.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 17,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            Text(
                              focusDeleteMode
                                  ? '选择要单独删除的章节/卷（便于替换损坏章节）'
                                  : '共 ${latestSeries.volumes.length} 卷/话 · ${latestSeries.totalPagesHint} 页',
                              style: TextStyle(
                                fontSize: 12.5,
                                color: Theme.of(context)
                                    .colorScheme
                                    .onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (!focusDeleteMode && saved != null)
                        FilledButton.tonal(
                          onPressed: () {
                            final idx = latestSeries.volumes
                                .indexWhere((v) => v.id == saved.volumeId);
                            Navigator.pop(ctx);
                            _openVolume(latestSeries, idx >= 0 ? idx : 0);
                          },
                          child: const Text('继续阅读'),
                        ),
                      IconButton(
                        tooltip: '删除整部漫画',
                        icon: Icon(
                          Icons.delete_sweep_outlined,
                          color: Theme.of(context).colorScheme.error,
                        ),
                        onPressed: () async {
                          final deleted =
                              await _confirmDeleteWholeSeries(latestSeries);
                          if (deleted && ctx.mounted) {
                            Navigator.pop(ctx);
                          }
                        },
                      ),
                    ],
                  ),
                ),
                const Divider(),
                Expanded(
                  child: ListView.builder(
                    controller: scrollCtrl,
                    itemCount: latestSeries.volumes.length,
                    itemBuilder: (_, i) {
                      final v = latestSeries.volumes[i];
                      final isCurrent = saved?.volumeId == v.id;
                      return ListTile(
                        leading: Icon(
                          v.kind == 'cbz'
                              ? Icons.folder_zip_outlined
                              : Icons.photo_library_outlined,
                          color: isCurrent
                              ? Theme.of(context).colorScheme.primary
                              : null,
                        ),
                        title: Text(
                          v.title,
                          style: TextStyle(
                            fontWeight:
                                isCurrent ? FontWeight.w600 : FontWeight.w400,
                            color: isCurrent
                                ? Theme.of(context).colorScheme.primary
                                : null,
                          ),
                        ),
                        subtitle: Text(
                          isCurrent
                              ? '看到第 ${(saved!.pageIndex + 1)} / ${v.pageCount} 页'
                              : '${v.pageCount} 页',
                        ),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              tooltip: '仅删除这一话/卷',
                              icon: Icon(
                                Icons.delete_outline_rounded,
                                size: 20,
                                color: focusDeleteMode
                                    ? Theme.of(context).colorScheme.error
                                    : Theme.of(context)
                                        .colorScheme
                                        .onSurfaceVariant,
                              ),
                              onPressed: () =>
                                  _confirmDeleteVolume(latestSeries, v),
                            ),
                            if (!focusDeleteMode)
                              const Icon(Icons.chevron_right_rounded),
                          ],
                        ),
                        onTap: () {
                          if (focusDeleteMode) {
                            _confirmDeleteVolume(latestSeries, v);
                          } else {
                            Navigator.pop(ctx);
                            _openVolume(latestSeries, i);
                          }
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

  void _openVolume(ComicSeries series, int volumeIndex) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ComicReaderPage(
          series: series,
          initialVolumeIndex: volumeIndex,
          appState: widget.appState,
          music: widget.music,
        ),
      ),
    );
  }

  Future<bool> _confirmDeleteVolume(ComicSeries series, ComicVolume vol) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('仅删除这一话/卷？'),
        content: Text(
          widget.appState.global.useLocalTrash
              ? '将把《${series.title}》的「${vol.title}」移入本地 .trash 缓冲，其余章节不受影响（方便你重新放入替换）。'
              : '将永久删除「${vol.relPath}」，其余章节不受影响。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除此话'),
          ),
        ],
      ),
    );
    if (ok == true) {
      final res = await widget.appState.deleteItem(vol.absPath);
      if (res && mounted) {
        AioToast.show(
          context,
          '已删除章节「${vol.title}」',
          tone: AioToastTone.success,
        );
      }
      return res;
    }
    return false;
  }

  Future<bool> _confirmDeleteWholeSeries(ComicSeries series) async {
    final targetPath = _seriesRootAbsPath(series);
    final isMulti = series.volumes.length > 1;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(isMulti ? '删除整部漫画？' : '删除漫画？'),
        content: Text(
          widget.appState.global.useLocalTrash
              ? (isMulti
                  ? '将把《${series.title}》整部目录（共 ${series.volumes.length} 话/卷）移入本地 .trash 回收缓冲。'
                  : '将把《${series.title}》移入本地 .trash 回收缓冲。')
              : '将永久删除本地文件「$targetPath」。',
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
            child: Text(isMulti ? '删除整部' : '删除'),
          ),
        ],
      ),
    );
    if (ok == true) {
      final res = await widget.appState.deleteItem(targetPath);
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

  Future<void> _confirmDeleteSeries(ComicSeries series) async {
    if (series.volumes.length <= 1) {
      await _confirmDeleteWholeSeries(series);
      return;
    }

    final choice = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('删除《${series.title}》'),
        content: Text(
          '这部漫画包含 ${series.volumes.length} 个章节/卷。你想只删除其中某一话（方便替换），还是删除整部漫画？',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton.tonal(
            onPressed: () => Navigator.pop(ctx, 'chapter'),
            child: const Text('按章节删除'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(ctx, 'whole'),
            child: const Text('删除整部'),
          ),
        ],
      ),
    );

    if (choice == 'chapter') {
      _openSeries(series, focusDeleteMode: true);
    } else if (choice == 'whole') {
      await _confirmDeleteWholeSeries(series);
    }
  }

  Future<void> _showContextMenu(ComicSeries series, Offset pos) async {
    final isMulti = series.volumes.length > 1;
    final choice = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(pos.dx, pos.dy, pos.dx + 1, pos.dy + 1),
      items: [
        const PopupMenuItem(value: 'open', child: Text('打开阅读')),
        if (Platform.isWindows)
          const PopupMenuItem(value: 'reveal', child: Text('在资源管理器中显示')),
        if (isMulti)
          const PopupMenuItem(value: 'delete_chapter', child: Text('按章节删除…')),
        PopupMenuItem(
          value: 'delete_whole',
          child: Text(isMulti ? '删除整部漫画' : '删除本地文件'),
        ),
      ],
    );
    if (choice == 'open') {
      _openSeries(series);
    } else if (choice == 'reveal') {
      await widget.appState.revealInExplorer(_seriesRootAbsPath(series));
    } else if (choice == 'delete_chapter') {
      _openSeries(series, focusDeleteMode: true);
    } else if (choice == 'delete_whole') {
      await _confirmDeleteWholeSeries(series);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([widget.appState, widget.sync]),
      builder: (context, _) {
        final comics = widget.appState.comics;
        final pendingOffline = widget.sync.pendingForCategory('comic');
        final scheme = Theme.of(context).colorScheme;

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
              if (pendingOffline.isNotEmpty) ...[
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
                  formatsHint: 'CBZ / ZIP / 图片文件夹',
                ),
              ),
            ],
          );
        }

        final filtered = _query.isEmpty
            ? comics
            : comics
                .where((c) => c.title.toLowerCase().contains(_query.toLowerCase()))
                .toList();

        final width = MediaQuery.sizeOf(context).width;
        final cols = width >= 1150 ? 6 : (width >= 820 ? 4 : (width >= 560 ? 3 : 2));

        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 10),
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
                          hintText: '搜索漫画名称',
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
            PendingOfflineBanner(
              sync: widget.sync,
              category: 'comic',
              categoryLabel: '漫画',
            ),
            Expanded(
              child: GridView.builder(
                padding: const EdgeInsets.fromLTRB(20, 4, 20, 110),
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: cols,
                  mainAxisSpacing: 18,
                  crossAxisSpacing: 16,
                  childAspectRatio: 0.62,
                ),
                itemCount: filtered.length,
                itemBuilder: (_, i) {
                  final series = filtered[i];
                  final prog = widget.appState.comicProgress[series.id];
                  final stamp = series.volumes.isNotEmpty
                      ? series.volumes.first.modifiedMs
                      : 0;
                  final coverKey = 'cms_${series.id}_$stamp';
                  return HoverMediaCard(
                    borderRadius: BorderRadius.circular(14),
                    onTap: () => _openSeries(series),
                    onLongPress: () => _confirmDeleteSeries(series),
                    onSecondaryTap: (pos) => _showContextMenu(series, pos),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: Stack(
                            children: [
                              Positioned.fill(
                                child: AsyncCover(
                                  cacheKey: coverKey,
                                  initialBytes: widget.appState.peekCover(coverKey),
                                  loader: () =>
                                      widget.appState.loadComicCover(series),
                                  fallbackLabel: series.title,
                                  fallbackIcon: Icons.auto_stories_rounded,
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
                                    color: Colors.black.withValues(alpha: 0.58),
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                  child: Text(
                                    series.volumes.length > 1
                                        ? '${series.volumes.length} 话'
                                        : '${series.totalPagesHint} 页',
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 10.5,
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
                                  child: ClipRRect(
                                    borderRadius: const BorderRadius.vertical(
                                      bottom: Radius.circular(14),
                                    ),
                                    child: LinearProgressIndicator(
                                      value: prog.ratio,
                                      minHeight: 3.5,
                                      backgroundColor: Colors.black26,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 8),
                        Text(
                          series.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontWeight: FontWeight.w600,
                            fontSize: 13.5,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          prog != null
                              ? '第 ${prog.pageIndex + 1}/${prog.totalPages} 页'
                              : '${series.totalPagesHint} 页',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11.5,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ],
        );
      },
    );
  }
}

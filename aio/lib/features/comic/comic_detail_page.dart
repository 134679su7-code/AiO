import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/core/widgets/async_cover.dart';
import 'package:aio/core/widgets/media_metadata_editor.dart';
import 'package:aio/core/widgets/stable_safe_area.dart';
import 'package:aio/features/comic/comic_category_dialogs.dart';
import 'package:aio/features/comic/comic_reader_page.dart';
import 'package:aio/features/music/music_controller.dart';
import 'package:aio/features/sync/sync_controller.dart';
import 'package:aio/features/vault/vault_ui.dart';
import 'package:aio/src/rust/api/models.dart';

typedef ComicJumpResult = ({
  int volumeIndex,
  int pageIndex,
});

/// Computes overall reading progress ratio (0.0..1.0) across all volumes in a series.
double computeComicSeriesProgress(ComicSeries series, ComicProgress? prog) {
  if (prog == null || series.volumes.isEmpty) return 0.0;
  final volIdx = series.volumes.indexWhere((v) => v.id == prog.volumeId);
  if (volIdx < 0) return prog.ratio;
  int total = 0;
  int completedBefore = 0;
  for (int i = 0; i < series.volumes.length; i++) {
    final pc = series.volumes[i].pageCount > 0 ? series.volumes[i].pageCount : 1;
    if (i < volIdx) completedBefore += pc;
    total += pc;
  }
  if (total <= 0) return prog.ratio;
  final currentVolPages = series.volumes[volIdx].pageCount > 0
      ? series.volumes[volIdx].pageCount
      : (prog.totalPages > 0 ? prog.totalPages : 1);
  final currentRead = (prog.pageIndex + 1).clamp(0, currentVolPages);
  return ((completedBefore + currentRead) / total).clamp(0.0, 1.0);
}

String comicCoverCacheKey(ComicSeries series) {
  final stamp = series.modifiedMs != 0
      ? series.modifiedMs
      : (series.volumes.isNotEmpty ? series.volumes.first.modifiedMs : 0);
  return 'cms_${series.id}_${stamp}_${series.coverVolumeKind}_${series.coverVolumePath.hashCode}';
}

class ComicDetailPage extends StatefulWidget {
  final ComicSeries series;
  final AioAppState appState;
  final MusicController music;
  final SyncController? sync;
  final bool fromReader;
  final bool initialManageChapters;

  const ComicDetailPage({
    super.key,
    required this.series,
    required this.appState,
    required this.music,
    this.sync,
    this.fromReader = false,
    this.initialManageChapters = false,
  });

  @override
  State<ComicDetailPage> createState() => _ComicDetailPageState();
}

class _ComicDetailPageState extends State<ComicDetailPage> {
  bool _reverseChapters = false;
  String _chapterQuery = '';
  bool _expandDesc = false;
  late bool _manageChapters;

  @override
  void initState() {
    super.initState();
    _manageChapters = widget.initialManageChapters;
  }

  ComicSeries? _resolveLatest() {
    for (final c in widget.appState.comics) {
      if (c.id == widget.series.id) return c;
    }
    return null;
  }

  String _seriesRootAbsPath(ComicSeries s) {
    if (s.volumes.length <= 1) {
      return s.volumes.isNotEmpty ? s.volumes.first.absPath : s.coverVolumePath;
    }
    final root = widget.appState.resolvedLibraryRootPath;
    final sub = s.relPath.replaceAll('/', Platform.pathSeparator);
    return '$root${Platform.pathSeparator}$sub';
  }

  String _fmtSize(BigInt raw) {
    final b = raw.toInt();
    if (b <= 0) return '';
    if (b < 1024) return '$b B';
    if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)} KB';
    return '${(b / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  String _modeLabel(String mode) {
    switch (mode) {
      case 'single':
        return '单页';
      case 'double':
        return '双页';
      default:
        return '条漫';
    }
  }

  void _enterReader(
    ComicSeries s, {
    int? volumeIndex,
    int? pageIndex,
  }) {
    if (s.volumes.isEmpty) return;
    final prog = widget.appState.comicProgress[s.id];
    int resolvedVol = volumeIndex ?? 0;
    int? resolvedPage = pageIndex;
    if (volumeIndex == null && prog != null) {
      final idx = s.volumes.indexWhere((v) => v.id == prog.volumeId);
      if (idx >= 0) {
        resolvedVol = idx;
        resolvedPage = prog.pageIndex;
      }
    }
    resolvedVol = resolvedVol.clamp(0, s.volumes.length - 1);

    if (widget.fromReader) {
      if (volumeIndex != null) {
        Navigator.of(context).pop<ComicJumpResult>((
          volumeIndex: resolvedVol,
          pageIndex: resolvedPage ?? 0,
        ));
      } else {
        Navigator.of(context).pop();
      }
      return;
    }

    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ComicReaderPage(
          series: s,
          initialVolumeIndex: resolvedVol,
          initialPageIndex: resolvedPage,
          appState: widget.appState,
          music: widget.music,
        ),
      ),
    );
  }

  Future<void> _confirmDeleteVolume(ComicSeries s, ComicVolume vol) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('仅删除这一话？'),
        content: Text(
          widget.appState.global.useLocalTrash
              ? '将把《${s.title}》的「${vol.title}」移入本地回收站，其余章节不受影响（方便替换为正常文件）。'
              : '将永久删除「${vol.relPath}」，其余章节不受影响。',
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
            child: const Text('删除此话'),
          ),
        ],
      ),
    );
    if (ok == true) {
      final deleted = await widget.appState.deleteItem(vol.absPath);
      if (!mounted) return;
      if (deleted) {
        AioToast.show(
          context,
          '已删除章节「${vol.title}」',
          tone: AioToastTone.success,
        );
        if (_resolveLatest() == null) {
          if (widget.fromReader) {
            Navigator.of(context).popUntil((r) => r.isFirst);
          } else {
            Navigator.of(context).pop();
          }
        }
      }
    }
  }

  Future<void> _confirmDeleteWholeSeries(ComicSeries s) async {
    final isVault = s.id.startsWith('vcms_');
    final targetPath = _seriesRootAbsPath(s);
    final isMulti = s.volumes.length > 1;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(isVault
            ? '从隐私空间删除？'
            : (isMulti ? '删除整部漫画？' : '删除漫画？')),
        content: Text(
          isVault
              ? '将永久删除隐私空间中的加密漫画《${s.title}》（共 ${s.volumes.length} 话），无法恢复。'
              : (widget.appState.global.useLocalTrash
                  ? (isMulti
                      ? '将把《${s.title}》整部目录（共 ${s.volumes.length} 话）移入本地回收站。'
                      : '将把《${s.title}》移入本地回收站。')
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
      final deleted = isVault
          ? await widget.appState.deleteVaultItem('comic', s.id)
          : await widget.appState.deleteItem(targetPath);
      if (!mounted) return;
      if (deleted) {
        AioToast.show(
          context,
          '已删除《${s.title}》',
          tone: AioToastTone.success,
        );
        if (widget.fromReader) {
          Navigator.of(context).popUntil((r) => r.isFirst);
        } else {
          Navigator.of(context).pop();
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.appState,
      builder: (context, _) {
        final scheme = Theme.of(context).colorScheme;
        final s = _resolveLatest() ?? widget.series;
        final progress = widget.appState.comicProgress[s.id];
        final overallRatio = computeComicSeriesProgress(s, progress);
        final pct = (overallRatio * 100).round();
        final coverKey = comicCoverCacheKey(s);

        final mode = widget.appState.effectiveComicModeForSeries(s);
        final rtl = widget.appState.effectiveComicRtl(s);
        final volumes = s.volumes;

        final int currentVolIdx = progress == null
            ? -1
            : volumes.indexWhere((v) => v.id == progress.volumeId);
        final ComicVolume? currentVol =
            currentVolIdx >= 0 ? volumes[currentVolIdx] : null;

        final indexedVolumes = List.generate(
          volumes.length,
          (i) => (index: i, volume: volumes[i]),
        );
        final visibleVolumes = () {
          var list = indexedVolumes;
          if (_chapterQuery.isNotEmpty) {
            final q = _chapterQuery.toLowerCase();
            list = list
                .where((e) => e.volume.title.toLowerCase().contains(q))
                .toList();
          }
          return _reverseChapters ? list.reversed.toList() : list;
        }();

        final totalBytes = volumes.fold<BigInt>(
          BigInt.zero,
          (acc, v) => acc + v.sizeBytes,
        );
        final sizeLabel = _fmtSize(totalBytes);

        final width = MediaQuery.sizeOf(context).width;
        final isWide = width >= 640;
        final coverW = isWide ? 136.0 : 108.0;
        final coverH = coverW / 0.68;

        return StableSystemInsetsScope(
          child: Scaffold(
            appBar: AppBar(
              backgroundColor: Colors.transparent,
              elevation: 0,
              scrolledUnderElevation: 0,
              title: Text(
                '漫画详情',
                style: TextStyle(
                  fontSize: 15.5,
                  fontWeight: FontWeight.w600,
                  color: scheme.onSurface,
                ),
              ),
              actions: [
                IconButton(
                  tooltip: '编辑信息与封面',
                  icon: const Icon(Icons.edit_outlined, size: 20),
                  onPressed: () =>
                      MediaMetadataEditor.editComic(context, widget.appState, s),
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
                                loader: () => widget.appState.loadComicCover(s),
                                fallbackLabel: s.title,
                                fallbackIcon: Icons.auto_stories_rounded,
                                borderRadius: BorderRadius.circular(14),
                              ),
                            ),
                            const SizedBox(width: 18),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    s.title,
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
                                  if (s.author.isNotEmpty) ...[
                                    const SizedBox(height: 6),
                                    Text(
                                      s.author,
                                      style: TextStyle(
                                        fontSize: 13.5,
                                        color: scheme.onSurfaceVariant,
                                      ),
                                    ),
                                  ],
                                  const SizedBox(height: 10),
                                  Wrap(
                                    spacing: 7,
                                    runSpacing: 6,
                                    children: [
                                      _MetaPill(
                                        label: _modeLabel(mode),
                                        color: scheme.primary,
                                      ),
                                      if (mode != 'webtoon' || rtl)
                                        _MetaPill(
                                          label: rtl ? '日漫 R→L' : '左→右',
                                          color: scheme.onSurfaceVariant,
                                        ),
                                      _MetaPill(
                                        label: '${volumes.length} 话',
                                        color: scheme.onSurfaceVariant,
                                      ),
                                      _MetaPill(
                                        label: '${s.totalPagesHint} 页',
                                        color: scheme.onSurfaceVariant,
                                      ),
                                      if (sizeLabel.isNotEmpty)
                                        _MetaPill(
                                          label: sizeLabel,
                                          color: scheme.onSurfaceVariant,
                                        ),
                                    ],
                                  ),
                                  if (s.tags.isNotEmpty) ...[
                                    const SizedBox(height: 8),
                                    Wrap(
                                      spacing: 6,
                                      runSpacing: 6,
                                      children: [
                                        for (final tag in s.tags.take(6))
                                          _MetaPill(
                                            label: tag,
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
                                        value: overallRatio,
                                        minHeight: 4,
                                        backgroundColor:
                                            scheme.surfaceContainerHighest,
                                      ),
                                    ),
                                    const SizedBox(height: 5),
                                    Text(
                                      currentVol != null
                                          ? '已读 $pct% · ${currentVol.title} 第 ${progress.pageIndex + 1}/${progress.totalPages} 页'
                                          : '已读 $pct% · 第 ${progress.pageIndex + 1}/${progress.totalPages} 页',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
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
                    if (s.description.isNotEmpty)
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
                                        if (s.description.length > 90)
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
                                      s.description,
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

                    // 3. Chapter List Header + Sort + Per-Chapter Delete Toggle
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(20, 4, 14, 10),
                        child: Row(
                          children: [
                            Text(
                              '目录',
                              style: Theme.of(context)
                                  .textTheme
                                  .titleMedium
                                  ?.copyWith(fontWeight: FontWeight.w600),
                            ),
                            const SizedBox(width: 8),
                            Text(
                              '共 ${volumes.length} 话',
                              style: TextStyle(
                                fontSize: 12,
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                            const Spacer(),
                            if (volumes.length > 1 && !s.id.startsWith('vcms_'))
                              TextButton.icon(
                                onPressed: () => setState(
                                  () => _manageChapters = !_manageChapters,
                                ),
                                icon: Icon(
                                  _manageChapters
                                      ? Icons.check_rounded
                                      : Icons.delete_sweep_outlined,
                                  size: 16,
                                  color: _manageChapters
                                      ? scheme.primary
                                      : scheme.onSurfaceVariant,
                                ),
                                label: Text(
                                  _manageChapters ? '完成' : '管理',
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    color: _manageChapters
                                        ? scheme.primary
                                        : scheme.onSurfaceVariant,
                                  ),
                                ),
                              ),
                            TextButton.icon(
                              onPressed: () => setState(
                                () => _reverseChapters = !_reverseChapters,
                              ),
                              icon: Icon(
                                _reverseChapters
                                    ? Icons.arrow_upward_rounded
                                    : Icons.arrow_downward_rounded,
                                size: 16,
                              ),
                              label: Text(
                                _reverseChapters ? '倒序' : '正序',
                                style: const TextStyle(fontSize: 12.5),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),

                    if (_manageChapters)
                      SliverToBoxAdapter(
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 8,
                            ),
                            decoration: BoxDecoration(
                              color: scheme.errorContainer.withValues(alpha: 0.35),
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Row(
                              children: [
                                Icon(
                                  Icons.info_outline_rounded,
                                  size: 15,
                                  color: scheme.error,
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    '点击右侧删除图标可单独移除某一话，便于替换损坏章节',
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: scheme.onSurface,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),

                    if (volumes.length > 12)
                      SliverToBoxAdapter(
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
                          child: SizedBox(
                            height: 36,
                            child: TextField(
                              onChanged: (v) =>
                                  setState(() => _chapterQuery = v.trim()),
                              decoration: InputDecoration(
                                hintText: '筛选话数或标题',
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

                    // 4. Chapters List
                    SliverPadding(
                      padding: const EdgeInsets.fromLTRB(20, 0, 20, 28),
                      sliver: SliverList.separated(
                        itemCount: visibleVolumes.length,
                        separatorBuilder: (_, _) => Divider(
                          height: 1,
                          color: scheme.outlineVariant.withValues(alpha: 0.45),
                        ),
                        itemBuilder: (_, i) {
                          final entry = visibleVolumes[i];
                          final vol = entry.volume;
                          final volIdx = entry.index;
                          final isCurrent =
                              progress != null && progress.volumeId == vol.id;
                          final volSize = _fmtSize(vol.sizeBytes);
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
                                : Icon(
                                    vol.kind == 'cbz'
                                        ? Icons.folder_zip_outlined
                                        : Icons.photo_library_outlined,
                                    size: 17,
                                    color: scheme.onSurfaceVariant
                                        .withValues(alpha: 0.72),
                                  ),
                            minLeadingWidth: 20,
                            title: Text(
                              vol.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: isCurrent
                                    ? FontWeight.w600
                                    : FontWeight.w400,
                                color: isCurrent
                                    ? scheme.primary
                                    : scheme.onSurface,
                              ),
                            ),
                            subtitle: Text(
                              volSize.isNotEmpty
                                  ? '${vol.pageCount} 页 · $volSize'
                                  : '${vol.pageCount} 页',
                              style: TextStyle(
                                fontSize: 11,
                                color: scheme.onSurfaceVariant
                                    .withValues(alpha: 0.75),
                              ),
                            ),
                            trailing: _manageChapters
                                ? IconButton(
                                    tooltip: '仅删除这一话',
                                    icon: Icon(
                                      Icons.delete_outline_rounded,
                                      size: 20,
                                      color: scheme.error,
                                    ),
                                    onPressed: () =>
                                        _confirmDeleteVolume(s, vol),
                                  )
                                : isCurrent
                                    ? Text(
                                        '第 ${progress.pageIndex + 1}/${progress.totalPages} 页',
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          fontWeight: FontWeight.w600,
                                          color: scheme.primary,
                                        ),
                                      )
                                    : null,
                            onTap: () {
                              if (_manageChapters) {
                                _confirmDeleteVolume(s, vol);
                              } else {
                                _enterReader(
                                  s,
                                  volumeIndex: volIdx,
                                  pageIndex: isCurrent ? progress.pageIndex : 0,
                                );
                              }
                            },
                          );
                        },
                      ),
                    ),
                  ],
                ),
              ),
            ),

            // Fixed minimalist bottom bar: Left [Category, More], Right [Read / Continue]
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
                            TextButton.icon(
                              onPressed: () =>
                                  ComicCategoryDialogs.pickCategoriesForSeries(
                                context,
                                widget.appState,
                                s,
                              ),
                              icon: const Icon(
                                Icons.label_outline_rounded,
                                size: 19,
                              ),
                              label: Text(
                                () {
                                  final cnt = widget.appState
                                      .collectionIdsForComic(s.id)
                                      .length;
                                  return cnt == 0 ? '分类' : '分类 $cnt';
                                }(),
                                style: const TextStyle(fontSize: 13),
                              ),
                            ),
                            const SizedBox(width: 4),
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
                                    category: 'comic',
                                    itemId: s.id,
                                    displayTitle: s.title,
                                  );
                                } else if (v == 'export_public') {
                                  await widget.appState.exportVaultItemToPublic(
                                    'comic',
                                    s.id,
                                  );
                                  if (!context.mounted) return;
                                  AioToast.show(
                                    context,
                                    '已将《${s.title}》移出到公开书库',
                                    tone: AioToastTone.success,
                                  );
                                  if (widget.fromReader) {
                                    Navigator.of(context).popUntil((r) => r.isFirst);
                                  } else {
                                    Navigator.of(context).pop();
                                  }
                                } else if (v == 'reveal') {
                                  await widget.appState
                                      .revealInExplorer(_seriesRootAbsPath(s));
                                } else if (v == 'manage_chapters') {
                                  setState(
                                    () => _manageChapters = !_manageChapters,
                                  );
                                } else if (v == 'delete_whole') {
                                  await _confirmDeleteWholeSeries(s);
                                }
                              },
                              itemBuilder: (_) {
                                final isVault = s.id.startsWith('vcms_');
                                return [
                                  if (isVault && widget.sync != null)
                                    const PopupMenuItem(
                                      value: 'vault_send',
                                      child: Text('隐私互传给其他设备…'),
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
                                  if (volumes.length > 1 && !isVault)
                                    PopupMenuItem(
                                      value: 'manage_chapters',
                                      child: Text(
                                        _manageChapters ? '退出按话删除' : '按话删除…',
                                      ),
                                    ),
                                  PopupMenuItem(
                                    value: 'delete_whole',
                                    child: Text(
                                      isVault
                                          ? '从隐私空间删除'
                                          : (volumes.length > 1 ? '删除整部漫画' : '删除漫画'),
                                    ),
                                  ),
                                ];
                              },
                            ),
                            const Spacer(),
                            FilledButton.icon(
                              onPressed: volumes.isEmpty
                                  ? null
                                  : () => _enterReader(s),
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
                                progress != null ? '继续阅读' : '阅读',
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

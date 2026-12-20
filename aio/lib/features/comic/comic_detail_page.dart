import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'package:aio/core/services/media_export_service.dart';
import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/utils/chapter_title_formatter.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/core/widgets/async_cover.dart';
import 'package:aio/core/widgets/media_extra_dialogs.dart';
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
  String? extraGroupId,
  String? volumeId,
});

/// Computes overall reading progress ratio (0.0..1.0) across the Main (`正文`)
/// volumes of a series (excluding chapters assigned to Extra groups).
double computeComicSeriesProgress(
  ComicSeries series,
  ComicProgress? prog, {
  List<ComicExtraGroup> extraGroups = const [],
}) {
  if (prog == null || series.volumes.isEmpty) return 0.0;
  final targetVolumes = extraGroups.isEmpty
      ? series.volumes
      : resolveComicExtras(series, extraGroups).mainVolumes;
  if (targetVolumes.isEmpty) return 0.0;

  final volIdx = targetVolumes.indexWhere((v) => v.id == prog.volumeId);
  if (volIdx < 0) {
    if (extraGroups.isEmpty) return prog.ratio;
    // Fallback if a stale/synced progress points to a volume moved to extras:
    // map to completed main volumes preceding it.
    final origIdx = series.volumes.indexWhere((v) => v.id == prog.volumeId);
    if (origIdx < 0) return 0.0;
    final mainIds = {for (final v in targetVolumes) v.id};
    int total = 0;
    int completedBefore = 0;
    for (int i = 0; i < series.volumes.length; i++) {
      final v = series.volumes[i];
      if (!mainIds.contains(v.id)) continue;
      final pc = v.pageCount > 0 ? v.pageCount : 1;
      if (i < origIdx) completedBefore += pc;
      total += pc;
    }
    return total <= 0 ? 0.0 : (completedBefore / total).clamp(0.0, 1.0);
  }

  int total = 0;
  int completedBefore = 0;
  for (int i = 0; i < targetVolumes.length; i++) {
    final pc =
        targetVolumes[i].pageCount > 0 ? targetVolumes[i].pageCount : 1;
    if (i < volIdx) completedBefore += pc;
    total += pc;
  }
  if (total <= 0) return prog.ratio;
  final currentVolPages = targetVolumes[volIdx].pageCount > 0
      ? targetVolumes[volIdx].pageCount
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
  final String? initialExtraGroupId;

  const ComicDetailPage({
    super.key,
    required this.series,
    required this.appState,
    required this.music,
    this.sync,
    this.fromReader = false,
    this.initialManageChapters = false,
    this.initialExtraGroupId,
  });

  @override
  State<ComicDetailPage> createState() => _ComicDetailPageState();
}

class _ComicDetailPageState extends State<ComicDetailPage> {
  bool _reverseChapters = false;
  String _chapterQuery = '';
  bool _expandDesc = false;
  late bool _manageChapters;
  String? _selectedExtraGroupId;

  @override
  void initState() {
    super.initState();
    _manageChapters = widget.initialManageChapters;
    _selectedExtraGroupId = widget.initialExtraGroupId;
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
    String? extraGroupId,
    String? volumeId,
    int? pageIndex,
  }) {
    if (s.volumes.isEmpty) return;
    final resolved =
        resolveComicExtras(s, widget.appState.comicExtraGroupsFor(s.id));
    final scopeVolumes = extraGroupId == null
        ? resolved.mainVolumes
        : (resolved.groupById(extraGroupId)?.volumes ?? const <ComicVolume>[]);
    if (scopeVolumes.isEmpty) return;

    final prog = extraGroupId == null
        ? widget.appState.comicProgress[s.id]
        : widget.appState.comicExtraProgressFor(s.id, extraGroupId);
    int resolvedVol = 0;
    int? resolvedPage = pageIndex;

    if (volumeId != null) {
      final idx = scopeVolumes.indexWhere((v) => v.id == volumeId);
      if (idx >= 0) resolvedVol = idx;
    } else if (prog != null) {
      final idx = scopeVolumes.indexWhere((v) => v.id == prog.volumeId);
      if (idx >= 0) {
        resolvedVol = idx;
        resolvedPage = prog.pageIndex;
      }
    }
    resolvedVol = resolvedVol.clamp(0, scopeVolumes.length - 1);
    final targetVol = scopeVolumes[resolvedVol];

    if (widget.fromReader) {
      if (volumeId != null || extraGroupId != widget.initialExtraGroupId) {
        Navigator.of(context).pop<ComicJumpResult>((
          volumeIndex: resolvedVol,
          pageIndex: resolvedPage ?? 0,
          extraGroupId: extraGroupId,
          volumeId: targetVol.id,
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
          initialVolumeId: targetVol.id,
          initialPageIndex: resolvedPage,
          initialExtraGroupId: extraGroupId,
          appState: widget.appState,
          music: widget.music,
        ),
      ),
    );
  }

  List<ExtraPickEntry> _buildPickEntries(
    ComicSeries s,
    ResolvedComicExtras resolved, {
    String? editingGroupId,
  }) {
    final groupNameById = {
      for (final g in resolved.groups) g.group.id: g.group.name,
    };
    return List.generate(s.volumes.length, (i) {
      final vol = s.volumes[i];
      final ownerId = resolved.volumeToGroupId[vol.id];
      final otherName = (ownerId != null && ownerId != editingGroupId)
          ? groupNameById[ownerId]
          : null;
      final volSize = _fmtSize(vol.sizeBytes);
      return ExtraPickEntry(
        id: vol.id,
        orderNumber: i + 1,
        title: formatUnifiedChapterTitle(vol.title),
        subtitle:
            volSize.isNotEmpty ? '${vol.pageCount} 页 · $volSize' : '${vol.pageCount} 页',
        otherGroupName: otherName,
      );
    });
  }

  Future<void> _createExtraGroup(ComicSeries s) async {
    final name = await MediaExtraDialogs.promptGroupName(
      context,
      title: '新建番外',
      confirmLabel: '下一步：选择话次',
      hintText: '例如：番外篇、单行本特典、IF 线',
    );
    if (name == null || !mounted) return;
    final resolved =
        resolveComicExtras(s, widget.appState.comicExtraGroupsFor(s.id));
    final picked = await MediaExtraDialogs.pickExtraEntries(
      context,
      groupName: name,
      entries: _buildPickEntries(s, resolved),
      initialSelectedIds: const {},
      unitLabel: '话',
    );
    if (picked == null || !mounted) return;
    final created = await widget.appState.createComicExtraGroup(
      s.id,
      name,
      volumeIds: picked.toList(),
      series: s,
    );
    if (!mounted) return;
    setState(() => _selectedExtraGroupId = created.id);
    AioToast.show(
      context,
      '已创建番外「${created.name}」（${picked.length} 话）',
      tone: AioToastTone.success,
    );
  }

  Future<void> _manageExtraGroupVolumes(
    ComicSeries s,
    ComicExtraGroup group,
  ) async {
    final resolved =
        resolveComicExtras(s, widget.appState.comicExtraGroupsFor(s.id));
    final currentIds = {
      for (final v in (resolved.groupById(group.id)?.volumes ?? const <ComicVolume>[]))
        v.id,
    };
    final picked = await MediaExtraDialogs.pickExtraEntries(
      context,
      groupName: group.name,
      entries: _buildPickEntries(s, resolved, editingGroupId: group.id),
      initialSelectedIds: currentIds,
      unitLabel: '话',
    );
    if (picked == null || !mounted) return;
    await widget.appState.setComicExtraGroupVolumes(
      s.id,
      group.id,
      picked.toList(),
      series: s,
    );
    if (!mounted) return;
    AioToast.show(
      context,
      '已更新「${group.name}」（${picked.length} 话）',
      tone: AioToastTone.success,
    );
  }

  Future<void> _handleExtraGroupMenu(
    ComicSeries s,
    ComicExtraGroup group, {
    Offset? globalPos,
  }) async {
    final resolved =
        resolveComicExtras(s, widget.appState.comicExtraGroupsFor(s.id));
    final count = resolved.groupById(group.id)?.volumes.length ?? 0;
    final action = await MediaExtraDialogs.showGroupActionMenu(
      context,
      groupName: group.name,
      itemCount: count,
      unitLabel: '话',
      globalPos: globalPos,
    );
    if (!mounted || action == null) return;
    switch (action) {
      case ExtraGroupMenuAction.manageChapters:
        await _manageExtraGroupVolumes(s, group);
      case ExtraGroupMenuAction.rename:
        final nextName = await MediaExtraDialogs.promptGroupName(
          context,
          title: '重命名番外',
          initialName: group.name,
          confirmLabel: '保存',
        );
        if (nextName != null && nextName != group.name && mounted) {
          await widget.appState.renameComicExtraGroup(s.id, group.id, nextName);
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
          unitLabel: '话',
        );
        if (confirmed && mounted) {
          await widget.appState.deleteComicExtraGroup(
            s.id,
            group.id,
            series: s,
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

  Future<void> _confirmDeleteVolume(ComicSeries s, ComicVolume vol) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('仅删除这一话？'),
        content: Text(
          widget.appState.global.useLocalTrash
              ? '将把《${s.title}》的「${formatUnifiedChapterTitle(vol.title)}」移入本地回收站，其余章节不受影响（方便替换为正常文件）。'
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
          '已删除章节「${formatUnifiedChapterTitle(vol.title)}」',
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
        final extraGroups = widget.appState.comicExtraGroupsFor(s.id);
        final resolved = resolveComicExtras(s, extraGroups);
        final activeExtra = resolved.groupById(_selectedExtraGroupId);
        final activeExtraGroupId = activeExtra?.group.id;

        final progress = widget.appState.comicProgress[s.id];
        final overallRatio = computeComicSeriesProgress(
          s,
          progress,
          extraGroups: extraGroups,
        );
        final pct = (overallRatio * 100).round();
        final coverKey = comicCoverCacheKey(s);

        final mode = widget.appState.effectiveComicModeForSeries(s);
        final rtl = widget.appState.effectiveComicRtl(s);
        final volumes = s.volumes;
        final canHaveExtras = volumes.length >= 2;

        final int currentVolIdx = progress == null
            ? -1
            : resolved.mainVolumes.indexWhere((v) => v.id == progress.volumeId);
        final ComicVolume? currentVol =
            currentVolIdx >= 0 ? resolved.mainVolumes[currentVolIdx] : null;

        final scopeVolumes =
            activeExtra == null ? resolved.mainVolumes : activeExtra.volumes;
        final activeScopeProgress = activeExtraGroupId == null
            ? progress
            : widget.appState.comicExtraProgressFor(s.id, activeExtraGroupId);

        final indexedVolumes = List.generate(
          scopeVolumes.length,
          (i) => (index: i, volume: scopeVolumes[i]),
        );
        final visibleVolumes = () {
          var list = indexedVolumes;
          if (_chapterQuery.isNotEmpty) {
            final q = _chapterQuery.toLowerCase();
            list = list
                .where((e) =>
                    e.volume.title.toLowerCase().contains(q) ||
                    formatUnifiedChapterTitle(e.volume.title)
                        .toLowerCase()
                        .contains(q))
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
                                        label: resolved.formatCountLabel(),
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
                                          ? '已读 $pct% · ${formatUnifiedChapterTitle(currentVol.title)} 第 ${progress.pageIndex + 1}/${progress.totalPages} 页'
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

                    // 3. Chapter List Header + Extra Scope Pills + Sort + Per-Chapter Delete Toggle
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(20, 4, 14, 8),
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
                              '共 ${resolved.formatCountLabel()}',
                              style: TextStyle(
                                fontSize: 12,
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                            const Spacer(),
                            if (canHaveExtras && !resolved.hasGroups)
                              TextButton.icon(
                                onPressed: () => _createExtraGroup(s),
                                style: TextButton.styleFrom(
                                  visualDensity: VisualDensity.compact,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                  ),
                                ),
                                icon: const Icon(Icons.add_rounded, size: 16),
                                label: const Text(
                                  '番外',
                                  style: TextStyle(fontSize: 12.5),
                                ),
                              ),
                            if (volumes.length > 1 && !s.id.startsWith('vcms_'))
                              TextButton.icon(
                                onPressed: () => setState(
                                  () => _manageChapters = !_manageChapters,
                                ),
                                style: TextButton.styleFrom(
                                  visualDensity: VisualDensity.compact,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                  ),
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
                              style: TextButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                ),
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
                                  count: g.volumes.length,
                                ),
                            ],
                            selectedGroupId: activeExtraGroupId,
                            onSelect: (gid) => setState(() {
                              _selectedExtraGroupId = gid;
                              _chapterQuery = '';
                            }),
                            onCreateExtra: () => _createExtraGroup(s),
                            onGroupMenu: (gid, {globalPos}) {
                              final target = resolved.groupById(gid);
                              if (target != null) {
                                _handleExtraGroupMenu(
                                  s,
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
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                  ),
                                ),
                                onPressed: () => _manageExtraGroupVolumes(
                                  s,
                                  activeExtra.group,
                                ),
                                icon: const Icon(
                                  Icons.checklist_rounded,
                                  size: 16,
                                ),
                                label: const Text(
                                  '选择话次',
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
                                  s,
                                  activeExtra.group,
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

                    if (scopeVolumes.length > 12)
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
                    if (visibleVolumes.isEmpty)
                      SliverToBoxAdapter(
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(20, 28, 20, 40),
                          child: Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  _chapterQuery.isNotEmpty
                                      ? '没有匹配的话次'
                                      : (activeExtra != null
                                          ? '「${activeExtra.group.name}」还没有选入话次'
                                          : '全部话次已归入番外，切换上方番外标签即可阅读'),
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    color: scheme.onSurfaceVariant,
                                  ),
                                ),
                                if (activeExtra != null && _chapterQuery.isEmpty) ...[
                                  const SizedBox(height: 12),
                                  FilledButton.tonalIcon(
                                    onPressed: () => _manageExtraGroupVolumes(
                                      s,
                                      activeExtra.group,
                                    ),
                                    icon: const Icon(
                                      Icons.checklist_rounded,
                                      size: 17,
                                    ),
                                    label: const Text('从目录选择话次'),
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
                        itemCount: visibleVolumes.length,
                        separatorBuilder: (_, _) => Divider(
                          height: 1,
                          color: scheme.outlineVariant.withValues(alpha: 0.45),
                        ),
                        itemBuilder: (_, i) {
                          final entry = visibleVolumes[i];
                          final vol = entry.volume;
                          final isCurrent = activeScopeProgress != null &&
                              activeScopeProgress.volumeId == vol.id;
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
                              formatUnifiedChapterTitle(vol.title),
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
                                        '第 ${activeScopeProgress.pageIndex + 1}/${activeScopeProgress.totalPages} 页',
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
                                  extraGroupId: activeExtraGroupId,
                                  volumeId: vol.id,
                                  pageIndex: isCurrent
                                      ? activeScopeProgress.pageIndex
                                      : 0,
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
                                } else if (v == 'export_zip') {
                                  await MediaExportService.exportComic(
                                    context,
                                    widget.appState,
                                    s,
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
                                  PopupMenuItem(
                                    value: 'export_zip',
                                    child: Text(isVault ? '解密导出为 ZIP…' : '导出为 ZIP…'),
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
                              onPressed: scopeVolumes.isEmpty
                                  ? null
                                  : () => _enterReader(
                                        s,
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

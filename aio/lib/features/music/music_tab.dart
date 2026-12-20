import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'package:aio/core/services/media_export_service.dart';
import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/core/widgets/async_cover.dart';
import 'package:aio/core/widgets/hover_card.dart';
import 'package:aio/core/widgets/library_welcome_card.dart';
import 'package:aio/core/widgets/media_metadata_editor.dart';
import 'package:aio/features/music/music_controller.dart';
import 'package:aio/features/music/music_playlist_dialogs.dart';
import 'package:aio/features/sync/pending_offline_section.dart';
import 'package:aio/features/sync/sync_controller.dart';
import 'package:aio/features/vault/vault_ui.dart';
import 'package:aio/src/rust/api/models.dart';

enum _MusicView { all, favorites, playlist, recent, artists, albums, folders }

enum _MusicSort { defaultOrder, newest, title, artist }

class MusicTab extends StatefulWidget {
  final AioAppState appState;
  final MusicController music;
  final SyncController sync;
  final VoidCallback onOpenSettings;
  final Widget? mobileStatusBadge;

  const MusicTab({
    super.key,
    required this.appState,
    required this.music,
    required this.sync,
    required this.onOpenSettings,
    this.mobileStatusBadge,
  });

  @override
  State<MusicTab> createState() => _MusicTabState();
}

class _MusicTabState extends State<MusicTab> {
  _MusicView _view = _MusicView.all;
  _MusicSort _sort = _MusicSort.defaultOrder;
  String _query = '';
  String? _selectedPlaylistId;
  String? _selectedFolder;
  String? _selectedAlbum;
  String? _selectedArtist;
  bool _reorderingPlaylist = false;

  String _fmtDur(BigInt ms) {
    final d = Duration(milliseconds: ms.toInt());
    final m = d.inMinutes.toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  String _sortLabel(_MusicSort s) {
    switch (s) {
      case _MusicSort.newest:
        return '最近导入';
      case _MusicSort.title:
        return '按歌名';
      case _MusicSort.artist:
        return '按歌手';
      case _MusicSort.defaultOrder:
        return '默认排序';
    }
  }

  List<MusicTrack> _applySort(List<MusicTrack> input) {
    if (_sort == _MusicSort.defaultOrder) return input;
    final list = List<MusicTrack>.from(input);
    switch (_sort) {
      case _MusicSort.newest:
        list.sort((a, b) => b.modifiedMs.compareTo(a.modifiedMs));
      case _MusicSort.title:
        list.sort(
          (a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()),
        );
      case _MusicSort.artist:
        list.sort((a, b) {
          final cmp = a.artist.toLowerCase().compareTo(b.artist.toLowerCase());
          if (cmp != 0) return cmp;
          return a.title.toLowerCase().compareTo(b.title.toLowerCase());
        });
      case _MusicSort.defaultOrder:
        break;
    }
    return list;
  }

  Future<void> _handleCreatePlaylist() async {
    final created =
        await MusicPlaylistDialogs.showCreate(context, widget.appState);
    if (created != null && mounted) {
      setState(() {
        _view = _MusicView.playlist;
        _selectedPlaylistId = created.id;
        _reorderingPlaylist = false;
      });
    }
  }

  Future<void> _showPlaylistMenu(
    MusicPlaylist pl, {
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
          PopupMenuItem(value: 'tracks', child: Text('管理曲目')),
          PopupMenuItem(value: 'rename', child: Text('重命名歌单')),
          PopupMenuItem(value: 'delete', child: Text('删除歌单')),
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
                  pl.name,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle: Text('${pl.trackIds.length} 首歌曲'),
              ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.playlist_add_check_rounded),
                title: const Text('管理曲目'),
                onTap: () => Navigator.pop(ctx, 'tracks'),
              ),
              ListTile(
                leading: const Icon(Icons.edit_outlined),
                title: const Text('重命名歌单'),
                onTap: () => Navigator.pop(ctx, 'rename'),
              ),
              ListTile(
                leading: Icon(
                  Icons.delete_outline_rounded,
                  color: Theme.of(ctx).colorScheme.error,
                ),
                title: Text(
                  '删除歌单',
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
    if (choice == 'tracks') {
      await MusicPlaylistDialogs.manageTracksInPlaylist(
        context,
        widget.appState,
        pl,
      );
    } else if (choice == 'rename') {
      await MusicPlaylistDialogs.showRename(context, widget.appState, pl);
    } else if (choice == 'delete') {
      final deleted =
          await MusicPlaylistDialogs.confirmDelete(context, widget.appState, pl);
      if (deleted && mounted && _selectedPlaylistId == pl.id) {
        setState(() {
          _view = _MusicView.all;
          _selectedPlaylistId = null;
          _reorderingPlaylist = false;
        });
      }
    }
  }

  Future<void> _showTrackContextMenu(
    MusicTrack track,
    Offset pos, {
    String? insidePlaylistId,
  }) async {
    final isFav = widget.appState.isFavoriteTrack(track.id);
    final isVault = track.absPath.startsWith('aiov://');
    final choice = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(pos.dx, pos.dy, pos.dx + 1, pos.dy + 1),
      items: [
        const PopupMenuItem(value: 'next', child: Text('下一首播放')),
        PopupMenuItem(
          value: 'fav',
          child: Text(isFav ? '取消喜欢' : '加入「我喜欢」'),
        ),
        const PopupMenuItem(value: 'playlist', child: Text('加入歌单…')),
        if (insidePlaylistId != null)
          const PopupMenuItem(value: 'remove_pl', child: Text('从当前歌单移出')),
        const PopupMenuItem(value: 'edit', child: Text('编辑信息与封面')),
        const PopupMenuItem(value: 'info', child: Text('音频详情')),
        if (isVault)
          const PopupMenuItem(value: 'vault_send', child: Text('隐私互传给其他设备…')),
        PopupMenuItem(
          value: 'export_file',
          child: Text(isVault ? '解密导出音频…' : '导出音频…'),
        ),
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
    if (!mounted || choice == null) return;
    await _executeTrackAction(choice, track, insidePlaylistId: insidePlaylistId);
  }

  Future<void> _showTrackSheet(
    MusicTrack track, {
    String? insidePlaylistId,
  }) async {
    final isFav = widget.appState.isFavoriteTrack(track.id);
    final isVault = track.absPath.startsWith('aiov://');
    final choice = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              title: Text(
                track.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              subtitle: Text(
                '${MusicDisplayMeta.trackSubtitle(track)} · ${MusicDisplayMeta.detailedQualityPill(track)}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const Divider(height: 1),
            ListTile(
              leading: const Icon(Icons.playlist_play_rounded),
              title: const Text('下一首播放'),
              onTap: () => Navigator.pop(ctx, 'next'),
            ),
            ListTile(
              leading: Icon(
                isFav ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                color: isFav ? Colors.redAccent : null,
              ),
              title: Text(isFav ? '取消喜欢' : '加入「我喜欢」'),
              onTap: () => Navigator.pop(ctx, 'fav'),
            ),
            ListTile(
              leading: const Icon(Icons.playlist_add_rounded),
              title: const Text('加入歌单…'),
              onTap: () => Navigator.pop(ctx, 'playlist'),
            ),
            if (insidePlaylistId != null)
              ListTile(
                leading: const Icon(Icons.remove_circle_outline_rounded),
                title: const Text('从当前歌单移出'),
                onTap: () => Navigator.pop(ctx, 'remove_pl'),
              ),
            ListTile(
              leading: const Icon(Icons.edit_outlined),
              title: const Text('编辑信息与封面'),
              onTap: () => Navigator.pop(ctx, 'edit'),
            ),
            ListTile(
              leading: const Icon(Icons.info_outline_rounded),
              title: const Text('音频详情'),
              onTap: () => Navigator.pop(ctx, 'info'),
            ),
            if (isVault)
              ListTile(
                leading: const Icon(Icons.enhanced_encryption_outlined),
                title: const Text('隐私互传给其他设备…'),
                onTap: () => Navigator.pop(ctx, 'vault_send'),
              ),
            ListTile(
              leading: const Icon(Icons.download_outlined),
              title: Text(isVault ? '解密导出音频…' : '导出音频…'),
              onTap: () => Navigator.pop(ctx, 'export_file'),
            ),
            if (isVault)
              ListTile(
                leading: const Icon(Icons.drive_file_move_rtl_outlined),
                title: const Text('移出到公开书库'),
                onTap: () => Navigator.pop(ctx, 'export_public'),
              ),
            if (Platform.isWindows && !isVault)
              ListTile(
                leading: const Icon(Icons.folder_open_outlined),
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
    if (!mounted || choice == null) return;
    await _executeTrackAction(choice, track, insidePlaylistId: insidePlaylistId);
  }

  Future<void> _executeTrackAction(
    String action,
    MusicTrack track, {
    String? insidePlaylistId,
  }) async {
    if (action == 'next') {
      widget.music.insertNext(track);
      AioToast.show(context, '已设为下一首播放', tone: AioToastTone.success);
    } else if (action == 'fav') {
      await widget.appState.toggleFavoriteTrack(track.id);
    } else if (action == 'playlist') {
      await MusicPlaylistDialogs.pickPlaylistsForTrack(
        context,
        widget.appState,
        track,
      );
    } else if (action == 'remove_pl' && insidePlaylistId != null) {
      await widget.appState.removeTrackFromPlaylist(insidePlaylistId, track.id);
      if (mounted) {
        AioToast.show(context, '已从歌单移出');
      }
    } else if (action == 'edit') {
      await MediaMetadataEditor.editMusic(
        context,
        widget.appState,
        widget.music,
        track,
      );
    } else if (action == 'info') {
      await MusicPlaylistDialogs.showAudioInfoSheet(
        context,
        track,
        hasLoadedLyrics: widget.music.currentTrack?.id == track.id &&
            widget.music.lyrics.isNotEmpty,
      );
    } else if (action == 'vault_send') {
      await VaultSendDeviceSheet.show(
        context,
        sync: widget.sync,
        category: 'music',
        itemId: track.id,
        displayTitle: track.title,
      );
    } else if (action == 'export_file') {
      await MediaExportService.exportMusic(context, track);
    } else if (action == 'export_public') {
      try {
        await widget.appState.exportVaultItemToPublic(
          'music',
          track.id,
          music: widget.music,
        );
        if (mounted) {
          AioToast.show(
            context,
            '已将「${track.title}」移出到公开书库',
            tone: AioToastTone.success,
          );
        }
      } catch (e) {
        if (mounted) {
          AioToast.show(context, '移出失败：$e', tone: AioToastTone.error);
        }
      }
    } else if (action == 'reveal') {
      await widget.appState.revealInExplorer(track.absPath);
    } else if (action == 'delete') {
      await _confirmDeleteTrack(track);
    }
  }

  Future<void> _confirmDeleteTrack(MusicTrack track) async {
    final isVault = track.absPath.startsWith('aiov://');
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(isVault ? '从隐私空间删除？' : '删除曲目？'),
        content: Text(
          isVault
              ? '将永久删除隐私空间中的加密曲目「${track.title}」，无法恢复。'
              : (widget.appState.global.useLocalTrash
                  ? '将把「${track.title}」移入本地回收站。'
                  : '将永久删除本地文件「${track.relPath}」，此操作不可撤销。'),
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
            child: const Text('确认删除'),
          ),
        ],
      ),
    );
    if (ok == true) {
      final deleted = isVault
          ? await widget.appState.deleteVaultItem(
              'music',
              track.id,
              music: widget.music,
            )
          : await widget.appState.deleteItem(track.absPath);
      if (deleted && mounted) {
        AioToast.show(context, '已删除「${track.title}」', tone: AioToastTone.success);
      }
    }
  }

  Widget _buildTrackTile(
    MusicTrack t,
    int index,
    List<MusicTrack> queueSource, {
    String? insidePlaylistId,
    bool showDragHandle = false,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final active = widget.music.currentTrack?.id == t.id;
    final fav = widget.appState.isFavoriteTrack(t.id);
    final fmtTag = MusicDisplayMeta.compactFormatTag(t);
    final hiRes = MusicDisplayMeta.isHiRes(t);
    final coverKey = 'trk_${t.id}_${t.modifiedMs}';

    return GestureDetector(
      key: ValueKey('track_${insidePlaylistId ?? 'all'}_${t.id}_$index'),
      onSecondaryTapDown: (d) => _showTrackContextMenu(
        t,
        d.globalPosition,
        insidePlaylistId: insidePlaylistId,
      ),
      child: ListTile(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        selected: active,
        selectedTileColor: scheme.primary.withValues(alpha: 0.09),
        leading: SizedBox(
          width: 46,
          height: 46,
          child: Stack(
            children: [
              Positioned.fill(
                child: AsyncCover(
                  cacheKey: coverKey,
                  initialBytes: widget.appState.peekCover(coverKey),
                  loader: () => widget.appState.loadTrackCover(t),
                  fallbackLabel: '',
                  fallbackIcon: Icons.music_note_rounded,
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
              if (active)
                Positioned.fill(
                  child: Container(
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.44),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    alignment: Alignment.center,
                    child: Icon(
                      widget.music.isPlaying
                          ? Icons.graphic_eq_rounded
                          : Icons.pause_rounded,
                      size: 20,
                      color: Colors.white,
                    ),
                  ),
                ),
            ],
          ),
        ),
        title: Row(
          children: [
            Expanded(
              child: Text(
                t.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 14.5,
                  fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                  color: active ? scheme.primary : null,
                ),
              ),
            ),
            if (fmtTag.isNotEmpty) ...[
              const SizedBox(width: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
                decoration: BoxDecoration(
                  color: (hiRes
                          ? const Color(0xFFD99B26)
                          : scheme.onSurfaceVariant)
                      .withValues(alpha: hiRes ? 0.16 : 0.1),
                  borderRadius: BorderRadius.circular(5),
                ),
                child: Text(
                  fmtTag,
                  style: TextStyle(
                    fontSize: 9.5,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 0.2,
                    color: hiRes
                        ? const Color(0xFFD99B26)
                        : scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ],
        ),
        subtitle: Text(
          MusicDisplayMeta.trackSubtitle(t),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 12.5,
            color: scheme.onSurfaceVariant,
          ),
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (t.durationMs > BigInt.zero && !showDragHandle)
              Padding(
                padding: const EdgeInsets.only(right: 4),
                child: Text(
                  _fmtDur(t.durationMs),
                  style: TextStyle(
                    fontSize: 12,
                    color: scheme.onSurfaceVariant,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            if (!showDragHandle) ...[
              IconButton(
                tooltip: fav ? '取消喜欢' : '喜欢',
                visualDensity: VisualDensity.compact,
                icon: Icon(
                  fav ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                  size: 18,
                  color: fav ? Colors.redAccent : scheme.onSurfaceVariant,
                ),
                onPressed: () => widget.appState.toggleFavoriteTrack(t.id),
              ),
              IconButton(
                tooltip: '更多',
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.more_vert_rounded, size: 18),
                onPressed: () =>
                    _showTrackSheet(t, insidePlaylistId: insidePlaylistId),
              ),
            ] else
              ReorderableDragStartListener(
                index: index,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
                  child: Icon(
                    Icons.drag_handle_rounded,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
          ],
        ),
        onTap: showDragHandle
            ? null
            : () => widget.music.playQueue(queueSource, startIndex: index),
        onLongPress: showDragHandle
            ? null
            : () => _showTrackSheet(t, insidePlaylistId: insidePlaylistId),
      ),
    );
  }

  Widget _buildTrackList(
    List<MusicTrack> list, {
    String? headerTitle,
    VoidCallback? onBack,
    String? insidePlaylistId,
    bool showSort = false,
    Widget? extraHeaderActions,
    bool reorderable = false,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final filtered = _query.isEmpty
        ? list
        : list.where((t) {
            final q = _query.toLowerCase();
            return t.title.toLowerCase().contains(q) ||
                t.artist.toLowerCase().contains(q) ||
                t.album.toLowerCase().contains(q);
          }).toList();

    final allowReorder = reorderable && _query.isEmpty && insidePlaylistId != null;

    return Column(
      children: [
        if (headerTitle != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 2, 16, 6),
            child: Row(
              children: [
                if (onBack != null)
                  IconButton(
                    icon: const Icon(Icons.arrow_back_rounded),
                    onPressed: onBack,
                  ),
                Expanded(
                  child: Text(
                    '$headerTitle (${filtered.length})',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (filtered.isNotEmpty) ...[
                  IconButton(
                    tooltip: '随机播放',
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.shuffle_rounded, size: 20),
                    onPressed: () => widget.music.playShuffled(filtered),
                  ),
                  const SizedBox(width: 4),
                  FilledButton.tonalIcon(
                    onPressed: () =>
                        widget.music.playQueue(filtered, startIndex: 0),
                    icon: const Icon(Icons.play_arrow_rounded, size: 18),
                    label: const Text('播放'),
                  ),
                ],
              ],
            ),
          )
        else
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 2, 14, 6),
            child: Row(
              children: [
                Text(
                  '共 ${filtered.length} 首',
                  style: TextStyle(fontSize: 12.5, color: scheme.onSurfaceVariant),
                ),
                if (showSort) ...[
                  const SizedBox(width: 8),
                  PopupMenuButton<_MusicSort>(
                    tooltip: '排序方式',
                    initialValue: _sort,
                    onSelected: (v) => setState(() => _sort = v),
                    itemBuilder: (_) => [
                      for (final s in _MusicSort.values)
                        PopupMenuItem(
                          value: s,
                          child: Row(
                            children: [
                              if (_sort == s)
                                Icon(
                                  Icons.check_rounded,
                                  size: 16,
                                  color: scheme.primary,
                                )
                              else
                                const SizedBox(width: 16),
                              const SizedBox(width: 8),
                              Text(_sortLabel(s)),
                            ],
                          ),
                        ),
                    ],
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: scheme.surfaceContainerHighest.withValues(alpha: 0.6),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.sort_rounded,
                            size: 14,
                            color: scheme.onSurfaceVariant,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            _sortLabel(_sort),
                            style: TextStyle(
                              fontSize: 11.5,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
                const Spacer(),
                ?extraHeaderActions,
                if (filtered.isNotEmpty) ...[
                  IconButton(
                    tooltip: '随机播放',
                    visualDensity: VisualDensity.compact,
                    icon: Icon(
                      Icons.shuffle_rounded,
                      size: 19,
                      color: scheme.onSurfaceVariant,
                    ),
                    onPressed: () => widget.music.playShuffled(filtered),
                  ),
                  TextButton.icon(
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                    onPressed: () =>
                        widget.music.playQueue(filtered, startIndex: 0),
                    icon: const Icon(Icons.play_arrow_rounded, size: 18),
                    label: const Text('播放', style: TextStyle(fontSize: 12.5)),
                  ),
                ],
              ],
            ),
          ),
        Expanded(
          child: filtered.isEmpty
              ? Center(
                  child: Text(
                    '当前列表没有歌曲',
                    style: TextStyle(color: scheme.onSurfaceVariant),
                  ),
                )
              : allowReorder
                  ? ReorderableListView.builder(
                      buildDefaultDragHandles: false,
                      padding: const EdgeInsets.fromLTRB(12, 0, 12, 110),
                      itemCount: filtered.length,
                      onReorderItem: (oldIdx, newIdx) =>
                          widget.appState.reorderPlaylistTrack(
                        insidePlaylistId,
                        oldIdx,
                        newIdx,
                      ),
                      itemBuilder: (_, i) => _buildTrackTile(
                        filtered[i],
                        i,
                        filtered,
                        insidePlaylistId: insidePlaylistId,
                        showDragHandle: true,
                      ),
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.fromLTRB(12, 0, 12, 110),
                      itemCount: filtered.length,
                      itemBuilder: (_, i) => _buildTrackTile(
                        filtered[i],
                        i,
                        filtered,
                        insidePlaylistId: insidePlaylistId,
                      ),
                    ),
        ),
      ],
    );
  }

  Widget _buildPlaylistView(MusicPlaylist pl) {
    final scheme = Theme.of(context).colorScheme;
    final tracks = widget.appState.resolvePlaylistTracks(pl.trackIds);

    if (tracks.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.queue_music_rounded,
                size: 40,
                color: scheme.onSurfaceVariant.withValues(alpha: 0.55),
              ),
              const SizedBox(height: 10),
              Text(
                '歌单「${pl.name}」里还没有歌曲',
                style: TextStyle(fontSize: 14, color: scheme.onSurfaceVariant),
              ),
              const SizedBox(height: 14),
              Wrap(
                spacing: 10,
                children: [
                  FilledButton.icon(
                    onPressed: () => MusicPlaylistDialogs.manageTracksInPlaylist(
                      context,
                      widget.appState,
                      pl,
                    ),
                    icon: const Icon(Icons.playlist_add_rounded, size: 18),
                    label: const Text('选择歌曲加入'),
                  ),
                  OutlinedButton(
                    onPressed: () => _showPlaylistMenu(pl),
                    child: const Text('歌单选项'),
                  ),
                ],
              ),
            ],
          ),
        ),
      );
    }

    return _buildTrackList(
      tracks,
      insidePlaylistId: pl.id,
      reorderable: _reorderingPlaylist,
      extraHeaderActions: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (tracks.length > 1)
            TextButton.icon(
              style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
              onPressed: () =>
                  setState(() => _reorderingPlaylist = !_reorderingPlaylist),
              icon: Icon(
                _reorderingPlaylist
                    ? Icons.check_rounded
                    : Icons.drag_indicator_rounded,
                size: 16,
              ),
              label: Text(
                _reorderingPlaylist ? '完成' : '调序',
                style: const TextStyle(fontSize: 12.5),
              ),
            ),
          IconButton(
            tooltip: '管理曲目',
            visualDensity: VisualDensity.compact,
            icon: Icon(
              Icons.playlist_add_check_rounded,
              size: 19,
              color: scheme.onSurfaceVariant,
            ),
            onPressed: () => MusicPlaylistDialogs.manageTracksInPlaylist(
              context,
              widget.appState,
              pl,
            ),
          ),
          IconButton(
            tooltip: '歌单选项',
            visualDensity: VisualDensity.compact,
            icon: Icon(
              Icons.more_horiz_rounded,
              size: 19,
              color: scheme.onSurfaceVariant,
            ),
            onPressed: () => _showPlaylistMenu(pl),
          ),
        ],
      ),
    );
  }

  Widget _buildRecentView() {
    final recent =
        widget.appState.resolvePlaylistTracks(widget.appState.recentTrackIds);
    if (recent.isEmpty) {
      return Center(
        child: Text(
          '暂无播放记录',
          style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant),
        ),
      );
    }
    return _buildTrackList(recent);
  }

  Widget _buildArtistsView() {
    final Map<String, List<MusicTrack>> byArtist = {};
    for (final t in widget.appState.tracks) {
      final key = t.artist.trim().isEmpty ? '未知歌手' : t.artist.trim();
      byArtist.putIfAbsent(key, () => []).add(t);
    }

    if (_selectedArtist != null && byArtist.containsKey(_selectedArtist)) {
      return _buildTrackList(
        byArtist[_selectedArtist]!,
        headerTitle: _selectedArtist!,
        onBack: () => setState(() => _selectedArtist = null),
      );
    }

    final artists = byArtist.keys.toList()
      ..sort((a, b) {
        if (a == '未知歌手') return 1;
        if (b == '未知歌手') return -1;
        return byArtist[b]!.length.compareTo(byArtist[a]!.length);
      });
    final filteredArtists = _query.isEmpty
        ? artists
        : artists
            .where((a) => a.toLowerCase().contains(_query.toLowerCase()))
            .toList();

    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(20, 6, 20, 110),
      itemCount: filteredArtists.length,
      separatorBuilder: (_, _) => const SizedBox(height: 10),
      itemBuilder: (_, i) {
        final artist = filteredArtists[i];
        final list = byArtist[artist]!;
        final first = list.first;
        final realAlbums = list
            .map((e) => e.album)
            .where((a) => !MusicDisplayMeta.isDefaultAlbum(a))
            .toSet()
            .length;
        return Card(
          child: ListTile(
            leading: SizedBox(
              width: 44,
              height: 44,
              child: AsyncCover(
                cacheKey: 'trk_${first.id}_${first.modifiedMs}',
                initialBytes: widget.appState
                    .peekCover('trk_${first.id}_${first.modifiedMs}'),
                loader: () => widget.appState.loadTrackCover(first),
                fallbackLabel: '',
                fallbackIcon: Icons.person_rounded,
                borderRadius: BorderRadius.circular(22),
              ),
            ),
            title: Text(
              artist,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontWeight: FontWeight.w500),
            ),
            subtitle: Text(
              realAlbums > 0
                  ? '${list.length} 首 · $realAlbums 张专辑'
                  : '${list.length} 首',
            ),
            trailing: IconButton(
              tooltip: '播放全部',
              icon: const Icon(Icons.play_circle_outline_rounded),
              onPressed: () => widget.music.playQueue(list),
            ),
            onTap: () => setState(() => _selectedArtist = artist),
          ),
        );
      },
    );
  }

  Widget _buildFoldersView() {
    final Map<String, List<MusicTrack>> byFolder = {};
    for (final t in widget.appState.tracks) {
      final key = t.folder.isEmpty ? '根目录' : t.folder;
      byFolder.putIfAbsent(key, () => []).add(t);
    }

    if (_selectedFolder != null && byFolder.containsKey(_selectedFolder)) {
      return _buildTrackList(
        byFolder[_selectedFolder]!,
        headerTitle: _selectedFolder!,
        onBack: () => setState(() => _selectedFolder = null),
      );
    }

    final folders = byFolder.keys.toList()..sort();
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(20, 6, 20, 110),
      itemCount: folders.length,
      separatorBuilder: (_, _) => const SizedBox(height: 10),
      itemBuilder: (_, i) {
        final f = folders[i];
        final tracks = byFolder[f]!;
        return Card(
          child: ListTile(
            leading: Icon(
              Icons.folder_outlined,
              color: Theme.of(context).colorScheme.primary,
            ),
            title: Text(f, style: const TextStyle(fontWeight: FontWeight.w500)),
            subtitle: Text('${tracks.length} 首歌曲'),
            trailing: IconButton(
              tooltip: '播放整个文件夹',
              icon: const Icon(Icons.play_circle_outline_rounded),
              onPressed: () => widget.music.playQueue(tracks),
            ),
            onTap: () => setState(() => _selectedFolder = f),
          ),
        );
      },
    );
  }

  Widget _buildAlbumsView() {
    final Map<String, List<MusicTrack>> byAlbum = {};
    for (final t in widget.appState.tracks) {
      byAlbum.putIfAbsent(t.album, () => []).add(t);
    }

    if (_selectedAlbum != null && byAlbum.containsKey(_selectedAlbum)) {
      return _buildTrackList(
        byAlbum[_selectedAlbum]!,
        headerTitle: _selectedAlbum!,
        onBack: () => setState(() => _selectedAlbum = null),
      );
    }

    final albums = byAlbum.keys.toList()
      ..sort((a, b) {
        if (MusicDisplayMeta.isDefaultAlbum(a)) return 1;
        if (MusicDisplayMeta.isDefaultAlbum(b)) return -1;
        return a.compareTo(b);
      });
    final filteredAlbums = _query.isEmpty
        ? albums
        : albums
            .where((a) => a.toLowerCase().contains(_query.toLowerCase()))
            .toList();
    final width = MediaQuery.sizeOf(context).width;
    final cols = width >= 1100 ? 5 : (width >= 760 ? 4 : 2);

    return GridView.builder(
      padding: const EdgeInsets.fromLTRB(20, 6, 20, 110),
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: cols,
        mainAxisSpacing: 16,
        crossAxisSpacing: 16,
        childAspectRatio: 0.78,
      ),
      itemCount: filteredAlbums.length,
      itemBuilder: (_, i) {
        final album = filteredAlbums[i];
        final list = byAlbum[album]!;
        final first = list.first;
        final coverKey = 'trk_${first.id}_${first.modifiedMs}';
        return HoverMediaCard(
          borderRadius: BorderRadius.circular(16),
          onTap: () => setState(() => _selectedAlbum = album),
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
                        loader: () => widget.appState.loadTrackCover(first),
                        fallbackLabel: album,
                        fallbackIcon: Icons.album_rounded,
                        borderRadius: BorderRadius.circular(16),
                      ),
                    ),
                    Positioned(
                      right: 8,
                      bottom: 8,
                      child: Material(
                        color: Colors.black.withValues(alpha: 0.56),
                        shape: const CircleBorder(),
                        child: InkWell(
                          customBorder: const CircleBorder(),
                          onTap: () => widget.music.playQueue(list),
                          child: const Padding(
                            padding: EdgeInsets.all(7),
                            child: Icon(
                              Icons.play_arrow_rounded,
                              size: 18,
                              color: Colors.white,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              Text(
                album,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style:
                    const TextStyle(fontWeight: FontWeight.w600, fontSize: 13.5),
              ),
              Text(
                '${first.artist} · ${list.length} 首',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        widget.appState,
        widget.music.metaRevision,
        widget.sync.pendingRevision,
      ]),
      builder: (context, _) {
        final tracks = widget.appState.tracks;
        final pendingOffline = widget.sync.pendingForCategory('music');
        final scheme = Theme.of(context).colorScheme;
        final playlists = widget.appState.playlists;

        MusicPlaylist? activePlaylist;
        if (_view == _MusicView.playlist && _selectedPlaylistId != null) {
          for (final p in playlists) {
            if (p.id == _selectedPlaylistId) {
              activePlaylist = p;
              break;
            }
          }
          if (activePlaylist == null) {
            _view = _MusicView.all;
            _selectedPlaylistId = null;
            _reorderingPlaylist = false;
          }
        }

        if (tracks.isEmpty) {
          return Column(
            children: [
              if (widget.mobileStatusBadge != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 12, 20, 0),
                  child: Row(
                    children: [
                      Text(
                        '音乐',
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
                  category: 'music',
                  categoryLabel: '音乐',
                ),
              ],
              Expanded(
                child: EmptyShelfHint(
                  appState: widget.appState,
                  icon: Icons.music_note_rounded,
                  categoryLabel: '音乐',
                  subdirName: 'Music',
                  formatsHint: 'FLAC / MP3 / WAV / M4A (+ .lrc)',
                ),
              ),
            ],
          );
        }

        final favTracks = tracks
            .where((t) => widget.appState.isFavoriteTrack(t.id))
            .toList();

        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 8),
              child: Row(
                children: [
                  Text(
                    '音乐',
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
                          hintText: '搜索歌名、歌手或专辑',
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
                      label: const Text('全部'),
                      selected: _view == _MusicView.all,
                      onSelected: (_) => setState(() {
                        _view = _MusicView.all;
                        _selectedPlaylistId = null;
                        _selectedFolder = null;
                        _selectedAlbum = null;
                        _selectedArtist = null;
                        _reorderingPlaylist = false;
                      }),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ChoiceChip(
                      avatar: Icon(
                        Icons.favorite_rounded,
                        size: 14,
                        color: _view == _MusicView.favorites
                            ? Colors.redAccent
                            : scheme.onSurfaceVariant,
                      ),
                      label: const Text('我喜欢'),
                      selected: _view == _MusicView.favorites,
                      onSelected: (_) => setState(() {
                        _view = _MusicView.favorites;
                        _selectedPlaylistId = null;
                        _selectedFolder = null;
                        _selectedAlbum = null;
                        _selectedArtist = null;
                        _reorderingPlaylist = false;
                      }),
                    ),
                  ),
                  // Flat user custom playlists (long-press / right-click to manage)
                  for (final pl in playlists)
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: GestureDetector(
                        onLongPress: () => _showPlaylistMenu(pl),
                        onSecondaryTapDown: (d) => _showPlaylistMenu(
                          pl,
                          globalPos: d.globalPosition,
                        ),
                        child: ChoiceChip(
                          label: Text(pl.name),
                          selected: _view == _MusicView.playlist &&
                              _selectedPlaylistId == pl.id,
                          onSelected: (_) => setState(() {
                            _view = _MusicView.playlist;
                            _selectedPlaylistId = pl.id;
                            _selectedFolder = null;
                            _selectedAlbum = null;
                            _selectedArtist = null;
                            _reorderingPlaylist = false;
                          }),
                        ),
                      ),
                    ),
                  for (final entry in const [
                    (_MusicView.recent, '最近'),
                    (_MusicView.artists, '歌手'),
                    (_MusicView.albums, '专辑'),
                    (_MusicView.folders, '文件夹'),
                  ])
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: ChoiceChip(
                        label: Text(entry.$2),
                        selected: _view == entry.$1,
                        onSelected: (_) => setState(() {
                          _view = entry.$1;
                          _selectedPlaylistId = null;
                          _selectedFolder = null;
                          _selectedAlbum = null;
                          _selectedArtist = null;
                          _reorderingPlaylist = false;
                        }),
                      ),
                    ),
                  ActionChip(
                    tooltip: '新建歌单',
                    avatar: Icon(
                      Icons.add_rounded,
                      size: 16,
                      color: scheme.primary,
                    ),
                    label: Text(
                      '歌单',
                      style: TextStyle(color: scheme.primary, fontSize: 13),
                    ),
                    onPressed: _handleCreatePlaylist,
                  ),
                ],
              ),
            ),
            const SizedBox(height: 4),
            if (!widget.appState.isVaultUnlocked)
              PendingOfflineBanner(
                sync: widget.sync,
                category: 'music',
                categoryLabel: '音乐',
              ),
            Expanded(
              child: switch (_view) {
                _MusicView.all =>
                  _buildTrackList(_applySort(tracks), showSort: true),
                _MusicView.favorites => _buildTrackList(favTracks),
                _MusicView.playlist => activePlaylist != null
                    ? _buildPlaylistView(activePlaylist)
                    : _buildTrackList(_applySort(tracks), showSort: true),
                _MusicView.recent => _buildRecentView(),
                _MusicView.artists => _buildArtistsView(),
                _MusicView.albums => _buildAlbumsView(),
                _MusicView.folders => _buildFoldersView(),
              },
            ),
          ],
        );
      },
    );
  }
}

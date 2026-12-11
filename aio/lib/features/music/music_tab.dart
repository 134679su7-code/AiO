import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/core/widgets/async_cover.dart';
import 'package:aio/core/widgets/library_welcome_card.dart';
import 'package:aio/features/music/music_controller.dart';
import 'package:aio/features/sync/pending_offline_section.dart';
import 'package:aio/features/sync/sync_controller.dart';
import 'package:aio/src/rust/api/models.dart';

enum _MusicView { all, recent, playlists, artists, folders, albums }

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
  String _query = '';
  String? _selectedFolder;
  String? _selectedAlbum;
  String? _selectedArtist;
  String? _selectedPlaylistId; // '__favorites__' for favorites

  String _fmtDur(BigInt ms) {
    final d = Duration(milliseconds: ms.toInt());
    final m = d.inMinutes.toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  Future<void> _createPlaylistDialog() async {
    final ctrl = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('新建歌单'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(
            hintText: '输入歌单名称',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
            child: const Text('创建'),
          ),
        ],
      ),
    );
    if (name != null && name.isNotEmpty) {
      await widget.appState.createPlaylist(name);
    }
  }

  Future<void> _showTrackMenu(MusicTrack track, {String? insidePlaylistId}) async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              title: Text(track.title, maxLines: 1, overflow: TextOverflow.ellipsis),
              subtitle: Text('${track.artist} · ${track.relPath}', maxLines: 1),
            ),
            const Divider(),
            ListTile(
              leading: const Icon(Icons.playlist_play_rounded),
              title: const Text('下一首播放'),
              onTap: () {
                widget.music.insertNext(track);
                Navigator.pop(ctx);
              },
            ),
            ListTile(
              leading: Icon(
                widget.appState.isFavoriteTrack(track.id)
                    ? Icons.favorite_rounded
                    : Icons.favorite_border_rounded,
              ),
              title: Text(
                widget.appState.isFavoriteTrack(track.id) ? '取消喜欢' : '加入「我喜欢」',
              ),
              onTap: () async {
                await widget.appState.toggleFavoriteTrack(track.id);
                if (ctx.mounted) Navigator.pop(ctx);
              },
            ),
            ListTile(
              leading: const Icon(Icons.playlist_add_rounded),
              title: const Text('添加到自定义歌单'),
              onTap: () async {
                Navigator.pop(ctx);
                await _pickPlaylistForTrack(track);
              },
            ),
            if (insidePlaylistId != null && insidePlaylistId != '__favorites__')
              ListTile(
                leading: const Icon(Icons.remove_circle_outline),
                title: const Text('从当前歌单移出'),
                onTap: () async {
                  await widget.appState.removeTrackFromPlaylist(
                    insidePlaylistId,
                    track.id,
                  );
                  if (ctx.mounted) Navigator.pop(ctx);
                },
              ),
            if (Platform.isWindows)
              ListTile(
                leading: const Icon(Icons.folder_open_outlined),
                title: const Text('在资源管理器中显示'),
                onTap: () async {
                  Navigator.pop(ctx);
                  await widget.appState.revealInExplorer(track.absPath);
                },
              ),
            ListTile(
              leading: Icon(
                Icons.delete_outline,
                color: Theme.of(context).colorScheme.error,
              ),
              title: Text(
                '删除本地文件',
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
              onTap: () async {
                Navigator.pop(ctx);
                await _confirmDeleteTrack(track);
              },
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  Future<void> _pickPlaylistForTrack(MusicTrack track) async {
    final pls = widget.appState.playlists;
    if (pls.isEmpty) {
      await _createPlaylistDialog();
      if (widget.appState.playlists.isEmpty) return;
    }
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ListTile(
              title: Text('选择歌单', style: TextStyle(fontWeight: FontWeight.w600)),
            ),
            ...widget.appState.playlists.map(
              (pl) => ListTile(
                leading: const Icon(Icons.queue_music_rounded),
                title: Text(pl.name),
                subtitle: Text('${pl.trackIds.length} 首'),
                onTap: () async {
                  await widget.appState.addTrackToPlaylist(pl.id, track.id);
                  if (ctx.mounted) Navigator.pop(ctx);
                  if (mounted) {
                    AioToast.show(
                      context,
                      '已添加到「${pl.name}」',
                      tone: AioToastTone.success,
                    );
                  }
                },
              ),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  Future<void> _confirmDeleteTrack(MusicTrack track) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除曲目？'),
        content: Text(
          widget.appState.global.useLocalTrash
              ? '将把「${track.title}」移入媒体库 .trash 回收缓冲目录。'
              : '将永久删除本地文件「${track.relPath}」，此操作不可撤销。',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('确认删除'),
          ),
        ],
      ),
    );
    if (ok == true) {
      await widget.appState.deleteItem(track.absPath);
    }
  }

  Widget _buildTrackList(
    List<MusicTrack> list, {
    String? headerTitle,
    VoidCallback? onBack,
    String? insidePlaylistId,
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

    return Column(
      children: [
        if (headerTitle != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 20, 8),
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
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (filtered.isNotEmpty)
                  FilledButton.tonalIcon(
                    onPressed: () => widget.music.playQueue(filtered, startIndex: 0),
                    icon: const Icon(Icons.play_arrow_rounded, size: 18),
                    label: const Text('播放全部'),
                  ),
              ],
            ),
          )
        else if (filtered.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 2, 20, 8),
            child: Row(
              children: [
                Text(
                  '共 ${filtered.length} 首',
                  style: TextStyle(fontSize: 13, color: scheme.onSurfaceVariant),
                ),
                const Spacer(),
                TextButton.icon(
                  onPressed: () => widget.music.playQueue(filtered, startIndex: 0),
                  icon: const Icon(Icons.play_arrow_rounded, size: 18),
                  label: const Text('顺序播放'),
                ),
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
              : ListView.builder(
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 110),
                  itemCount: filtered.length,
                  itemBuilder: (_, i) {
                    final t = filtered[i];
                    final active = widget.music.currentTrack?.id == t.id;
                    final fav = widget.appState.isFavoriteTrack(t.id);
                    return ListTile(
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                      ),
                      selected: active,
                      selectedTileColor: scheme.primary.withValues(alpha: 0.08),
                      leading: SizedBox(
                        width: 44,
                        height: 44,
                        child: AsyncCover(
                          cacheKey: 'trk_${t.id}_${t.modifiedMs}',
                          initialBytes: widget.appState
                              .peekCover('trk_${t.id}_${t.modifiedMs}'),
                          loader: () => widget.appState.loadTrackCover(t),
                          fallbackLabel: '',
                          fallbackIcon: Icons.music_note_rounded,
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                      title: Text(
                        t.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                          color: active ? scheme.primary : null,
                        ),
                      ),
                      subtitle: Text(
                        '${t.artist} · ${t.album}',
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
                          if (t.durationMs > BigInt.zero)
                            Text(
                              _fmtDur(t.durationMs),
                              style: TextStyle(
                                fontSize: 12,
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            icon: Icon(
                              fav ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                              size: 18,
                              color: fav ? Colors.redAccent : scheme.onSurfaceVariant,
                            ),
                            onPressed: () => widget.appState.toggleFavoriteTrack(t.id),
                          ),
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(Icons.more_vert_rounded, size: 18),
                            onPressed: () =>
                                _showTrackMenu(t, insidePlaylistId: insidePlaylistId),
                          ),
                        ],
                      ),
                      onTap: () => widget.music.playQueue(filtered, startIndex: i),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildPlaylistsView() {
    if (_selectedPlaylistId != null) {
      if (_selectedPlaylistId == '__favorites__') {
        final favTracks = widget.appState.tracks
            .where((t) => widget.appState.isFavoriteTrack(t.id))
            .toList();
        return _buildTrackList(
          favTracks,
          headerTitle: '我喜欢',
          onBack: () => setState(() => _selectedPlaylistId = null),
          insidePlaylistId: '__favorites__',
        );
      }
      final pl = widget.appState.playlists
          .where((p) => p.id == _selectedPlaylistId)
          .firstOrNull;
      if (pl == null) {
        _selectedPlaylistId = null;
      } else {
        return _buildTrackList(
          widget.appState.resolvePlaylistTracks(pl.trackIds),
          headerTitle: pl.name,
          onBack: () => setState(() => _selectedPlaylistId = null),
          insidePlaylistId: pl.id,
        );
      }
    }

    final favCount = widget.appState.tracks
        .where((t) => widget.appState.isFavoriteTrack(t.id))
        .length;

    return ListView(
      padding: const EdgeInsets.fromLTRB(20, 6, 20, 110),
      children: [
        Card(
          child: ListTile(
            leading: Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                color: Colors.redAccent.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(12),
              ),
              child: const Icon(Icons.favorite_rounded, color: Colors.redAccent),
            ),
            title: const Text('我喜欢', style: TextStyle(fontWeight: FontWeight.w600)),
            subtitle: Text('$favCount 首歌曲'),
            trailing: const Icon(Icons.chevron_right_rounded),
            onTap: () => setState(() => _selectedPlaylistId = '__favorites__'),
          ),
        ),
        const SizedBox(height: 16),
        Row(
          children: [
            Text(
              '自定义歌单 (${widget.appState.playlists.length})',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
            const Spacer(),
            FilledButton.tonalIcon(
              onPressed: _createPlaylistDialog,
              icon: const Icon(Icons.add_rounded, size: 18),
              label: const Text('新建歌单'),
            ),
          ],
        ),
        const SizedBox(height: 10),
        if (widget.appState.playlists.isEmpty)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Center(
                child: Text(
                  '还没有自建歌单，点右上角新建一个吧',
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          )
        else
          ...widget.appState.playlists.map(
            (pl) => Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Card(
                child: ListTile(
                  leading: const CircleAvatar(
                    child: Icon(Icons.queue_music_rounded, size: 20),
                  ),
                  title: Text(pl.name, style: const TextStyle(fontWeight: FontWeight.w500)),
                  subtitle: Text('${pl.trackIds.length} 首歌曲'),
                  trailing: IconButton(
                    icon: const Icon(Icons.delete_outline, size: 20),
                    onPressed: () => widget.appState.deletePlaylist(pl.id),
                  ),
                  onTap: () => setState(() => _selectedPlaylistId = pl.id),
                ),
              ),
            ),
          ),
      ],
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

    final artists = byArtist.keys.toList()..sort();
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(20, 6, 20, 110),
      itemCount: artists.length,
      separatorBuilder: (_, _) => const SizedBox(height: 10),
      itemBuilder: (_, i) {
        final artist = artists[i];
        final list = byArtist[artist]!;
        final first = list.first;
        final albumCount = list.map((e) => e.album).toSet().length;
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
            subtitle: Text('${list.length} 首 · $albumCount 张专辑'),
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

    final albums = byAlbum.keys.toList()..sort();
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
      itemCount: albums.length,
      itemBuilder: (_, i) {
        final album = albums[i];
        final list = byAlbum[album]!;
        final first = list.first;
        return InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: () => setState(() => _selectedAlbum = album),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: AsyncCover(
                  cacheKey: 'trk_${first.id}_${first.modifiedMs}',
                  initialBytes: widget.appState
                      .peekCover('trk_${first.id}_${first.modifiedMs}'),
                  loader: () => widget.appState.loadTrackCover(first),
                  fallbackLabel: album,
                  fallbackIcon: Icons.album_rounded,
                  borderRadius: BorderRadius.circular(16),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                album,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13.5),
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
      listenable: Listenable.merge([widget.appState, widget.music, widget.sync]),
      builder: (context, _) {
        final tracks = widget.appState.tracks;
        final pendingOffline = widget.sync.pendingForCategory('music');
        final scheme = Theme.of(context).colorScheme;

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
              if (pendingOffline.isNotEmpty) ...[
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
                  for (final entry in const [
                    (_MusicView.all, '全部'),
                    (_MusicView.recent, '最近'),
                    (_MusicView.playlists, '歌单'),
                    (_MusicView.artists, '歌手'),
                    (_MusicView.folders, '文件夹'),
                    (_MusicView.albums, '专辑'),
                  ])
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: ChoiceChip(
                        label: Text(entry.$2),
                        selected: _view == entry.$1,
                        onSelected: (_) => setState(() {
                          _view = entry.$1;
                          _selectedFolder = null;
                          _selectedAlbum = null;
                          _selectedArtist = null;
                          _selectedPlaylistId = null;
                        }),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 6),
            PendingOfflineBanner(
              sync: widget.sync,
              category: 'music',
              categoryLabel: '音乐',
            ),
            Expanded(
              child: switch (_view) {
                _MusicView.all => _buildTrackList(tracks),
                _MusicView.recent => _buildRecentView(),
                _MusicView.playlists => _buildPlaylistsView(),
                _MusicView.artists => _buildArtistsView(),
                _MusicView.folders => _buildFoldersView(),
                _MusicView.albums => _buildAlbumsView(),
              },
            ),
          ],
        );
      },
    );
  }
}

import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/src/rust/api/models.dart';

/// Clean display helpers for audio metadata & lossless / Hi-Res badges.
class MusicDisplayMeta {
  static bool isDefaultAlbum(String album) {
    final t = album.trim();
    return t.isEmpty || t == '默认专辑';
  }

  static String trackSubtitle(MusicTrack t) {
    if (isDefaultAlbum(t.album)) return t.artist;
    return '${t.artist} · ${t.album}';
  }

  static bool isLossless(MusicTrack t) {
    switch (t.format.toLowerCase()) {
      case 'flac':
      case 'wav':
      case 'alac':
      case 'ape':
      case 'wv':
        return true;
      default:
        return false;
    }
  }

  static bool isHiRes(MusicTrack t) {
    final bd = t.bitDepth ?? 0;
    final sr = t.sampleRate ?? 0;
    return isLossless(t) && (bd >= 24 || sr > 48000);
  }

  /// Compact badge for track list rows (e.g. "Hi-Res", "FLAC", "MP3").
  static String compactFormatTag(MusicTrack t) {
    if (isHiRes(t)) return 'Hi-Res';
    if (t.format.isNotEmpty) return t.format.toUpperCase();
    return '';
  }

  /// Detailed pill for full player (e.g. "FLAC · 24bit/96kHz" or "MP3 · 320kbps").
  static String detailedQualityPill(MusicTrack t) {
    final fmt = t.format.isNotEmpty ? t.format.toUpperCase() : 'AUDIO';
    final sr = t.sampleRate;
    final bd = t.bitDepth;
    final br = t.bitrateKbps;

    if (isLossless(t) && sr != null && sr > 0) {
      final khz = (sr % 1000 == 0)
          ? '${sr ~/ 1000}kHz'
          : '${(sr / 1000.0).toStringAsFixed(1)}kHz';
      if (bd != null && bd > 0) {
        return '$fmt · ${bd}bit/$khz';
      }
      return '$fmt · $khz';
    }
    if (br != null && br > 0) {
      return '$fmt · ${br}kbps';
    }
    return fmt;
  }

  static String formatBytes(BigInt raw) {
    final b = raw.toInt();
    if (b < 1024) return '$b B';
    if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)} KB';
    return '${(b / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
}

/// Shared dialogs for managing cloud-synced Music playlists & inspecting audio metadata.
class MusicPlaylistDialogs {
  static Future<MusicPlaylist?> showCreate(
    BuildContext context,
    AioAppState appState, {
    String title = '新建歌单',
  }) async {
    final ctrl = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          maxLength: 28,
          decoration: const InputDecoration(
            hintText: '例如：深夜循环、运动燃曲、纯音乐',
            border: OutlineInputBorder(),
            isDense: true,
          ),
          onSubmitted: (v) => Navigator.pop(ctx, v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
            child: const Text('创建'),
          ),
        ],
      ),
    );
    if (name == null || name.isEmpty) return null;
    final pl = await appState.createPlaylist(name);
    if (context.mounted) {
      AioToast.show(context, '已创建歌单「${pl.name}」', tone: AioToastTone.success);
    }
    return pl;
  }

  static Future<void> showRename(
    BuildContext context,
    AioAppState appState,
    MusicPlaylist pl,
  ) async {
    final ctrl = TextEditingController(text: pl.name);
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('重命名歌单'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          maxLength: 28,
          decoration: const InputDecoration(
            hintText: '输入歌单名称',
            border: OutlineInputBorder(),
            isDense: true,
          ),
          onSubmitted: (v) => Navigator.pop(ctx, v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (name != null && name.isNotEmpty && name != pl.name) {
      await appState.renamePlaylist(pl.id, name);
      if (context.mounted) {
        AioToast.show(context, '已重命名为「$name」', tone: AioToastTone.success);
      }
    }
  }

  static Future<bool> confirmDelete(
    BuildContext context,
    AioAppState appState,
    MusicPlaylist pl,
  ) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('删除歌单「${pl.name}」？'),
        content: const Text('仅移除此歌单分组，本地音频文件不会受任何影响。'),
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
            child: const Text('删除歌单'),
          ),
        ],
      ),
    );
    if (ok == true) {
      await appState.deletePlaylist(pl.id);
      if (context.mounted) {
        AioToast.show(context, '已删除歌单「${pl.name}」');
      }
      return true;
    }
    return false;
  }

  /// Multi-select playlists for a single track (with inline "+ 新建歌单").
  static Future<void> pickPlaylistsForTrack(
    BuildContext context,
    AioAppState appState,
    MusicTrack track,
  ) async {
    final selected = Set<String>.from(appState.playlistIdsForTrack(track.id));
    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          final pls = appState.playlists;
          final scheme = Theme.of(ctx).colorScheme;
          return AlertDialog(
            title: const Text('加入歌单'),
            content: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 360, maxHeight: 380),
              child: SizedBox(
                width: double.maxFinite,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${track.title} · ${track.artist}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 10),
                    if (pls.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 16),
                        child: Text(
                          '还没有自定义歌单，点下方「新建歌单」创建一个吧。',
                          style: TextStyle(
                            fontSize: 13,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      )
                    else
                      Flexible(
                        child: ListView.builder(
                          shrinkWrap: true,
                          itemCount: pls.length,
                          itemBuilder: (_, i) {
                            final p = pls[i];
                            final checked = selected.contains(p.id);
                            return CheckboxListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              value: checked,
                              title: Text(p.name),
                              subtitle: Text(
                                '${p.trackIds.length} 首',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                              onChanged: (v) {
                                setModalState(() {
                                  if (v == true) {
                                    selected.add(p.id);
                                  } else {
                                    selected.remove(p.id);
                                  }
                                });
                              },
                            );
                          },
                        ),
                      ),
                    const SizedBox(height: 4),
                    TextButton.icon(
                      onPressed: () async {
                        final created = await showCreate(ctx, appState);
                        if (created != null) {
                          setModalState(() => selected.add(created.id));
                        }
                      },
                      icon: const Icon(Icons.add_rounded, size: 18),
                      label: const Text('新建歌单'),
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('确定'),
              ),
            ],
          );
        },
      ),
    );
    if (saved == true) {
      await appState.setPlaylistsForTrack(track.id, selected);
      if (context.mounted) {
        AioToast.show(
          context,
          selected.isEmpty ? '已从自建歌单移出' : '已更新歌单归属',
          tone: AioToastTone.success,
        );
      }
    }
  }

  /// Batch-select tracks belonging to a playlist while preserving existing order.
  static Future<void> manageTracksInPlaylist(
    BuildContext context,
    AioAppState appState,
    MusicPlaylist pl,
  ) async {
    final orderedSelected = List<String>.from(pl.trackIds);
    final selectedSet = orderedSelected.toSet();
    String filter = '';

    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          final scheme = Theme.of(ctx).colorScheme;
          final tracks = appState.tracks.where((t) {
            if (filter.isEmpty) return true;
            final q = filter.toLowerCase();
            return t.title.toLowerCase().contains(q) ||
                t.artist.toLowerCase().contains(q) ||
                t.album.toLowerCase().contains(q);
          }).toList();
          return AlertDialog(
            title: Text('管理「${pl.name}」曲目'),
            content: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420, maxHeight: 440),
              child: SizedBox(
                width: double.maxFinite,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextField(
                      onChanged: (v) => setModalState(() => filter = v.trim()),
                      decoration: const InputDecoration(
                        hintText: '筛选歌名、歌手或专辑',
                        prefixIcon: Icon(Icons.search_rounded, size: 18),
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Flexible(
                      child: tracks.isEmpty
                          ? Center(
                              child: Text(
                                '没有可选曲目',
                                style: TextStyle(color: scheme.onSurfaceVariant),
                              ),
                            )
                          : ListView.builder(
                              shrinkWrap: true,
                              itemCount: tracks.length,
                              itemBuilder: (_, i) {
                                final t = tracks[i];
                                final checked = selectedSet.contains(t.id);
                                return CheckboxListTile(
                                  dense: true,
                                  contentPadding: EdgeInsets.zero,
                                  value: checked,
                                  title: Text(
                                    t.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  subtitle: Text(
                                    MusicDisplayMeta.trackSubtitle(t),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: scheme.onSurfaceVariant,
                                    ),
                                  ),
                                  onChanged: (v) {
                                    setModalState(() {
                                      if (v == true) {
                                        if (selectedSet.add(t.id)) {
                                          orderedSelected.add(t.id);
                                        }
                                      } else {
                                        selectedSet.remove(t.id);
                                        orderedSelected.remove(t.id);
                                      }
                                    });
                                  },
                                );
                              },
                            ),
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: Text('保存（${orderedSelected.length} 首）'),
              ),
            ],
          );
        },
      ),
    );
    if (saved == true) {
      await appState.setTracksForPlaylist(pl.id, orderedSelected);
      if (context.mounted) {
        AioToast.show(
          context,
          '已更新「${pl.name}」（${orderedSelected.length} 首）',
          tone: AioToastTone.success,
        );
      }
    }
  }

  static Future<void> saveQueueAsPlaylist(
    BuildContext context,
    AioAppState appState,
    List<MusicTrack> queue,
  ) async {
    if (queue.isEmpty) return;
    final created = await showCreate(context, appState, title: '将当前队列存为歌单');
    if (created == null) return;
    await appState.setTracksForPlaylist(
      created.id,
      queue.map((t) => t.id).toList(),
    );
    if (context.mounted) {
      AioToast.show(
        context,
        '已保存 ${queue.length} 首到「${created.name}」',
        tone: AioToastTone.success,
      );
    }
  }

  /// Minimalist audio properties inspector sheet (format, sample rate, bit depth, bitrate, size, LRC, path).
  static Future<void> showAudioInfoSheet(
    BuildContext context,
    MusicTrack track, {
    bool hasLoadedLyrics = false,
  }) async {
    final scheme = Theme.of(context).colorScheme;
    final dur = Duration(milliseconds: track.durationMs.toInt());
    final durStr =
        '${dur.inMinutes.toString().padLeft(2, '0')}:${dur.inSeconds.remainder(60).toString().padLeft(2, '0')}';
    final srStr = track.sampleRate != null && track.sampleRate! > 0
        ? '${(track.sampleRate! / 1000.0).toStringAsFixed(track.sampleRate! % 1000 == 0 ? 0 : 1)} kHz (${track.sampleRate} Hz)'
        : '未知';
    final bdStr = track.bitDepth != null && track.bitDepth! > 0
        ? '${track.bitDepth} bit'
        : (MusicDisplayMeta.isLossless(track) ? '无损' : '有损压缩');
    final brStr = track.bitrateKbps != null && track.bitrateKbps! > 0
        ? '${track.bitrateKbps} kbps'
        : '未知';
    final chStr = track.channels == 1
        ? '单声道'
        : (track.channels == 2
            ? '立体声 (2ch)'
            : (track.channels != null ? '${track.channels} 声道' : '未知'));
    final lrcStr = track.lrcPath != null
        ? '外挂 .lrc 文件'
        : (hasLoadedLyrics ? '音频内嵌歌词' : '无');

    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      track.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: (MusicDisplayMeta.isHiRes(track)
                              ? const Color(0xFFD99B26)
                              : scheme.primary)
                          .withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      MusicDisplayMeta.detailedQualityPill(track),
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: MusicDisplayMeta.isHiRes(track)
                            ? const Color(0xFFD99B26)
                            : scheme.primary,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              const Divider(height: 1),
              const SizedBox(height: 10),
              _InfoRow(label: '歌手', value: track.artist),
              _InfoRow(label: '专辑', value: track.album),
              _InfoRow(
                label: '格式 / 规格',
                value: '${track.format.toUpperCase()} · $srStr · $bdStr',
              ),
              _InfoRow(label: '码率 / 声道', value: '$brStr · $chStr'),
              _InfoRow(
                label: '时长 / 大小',
                value: '$durStr · ${MusicDisplayMeta.formatBytes(track.sizeBytes)}',
              ),
              _InfoRow(label: '歌词来源', value: lrcStr),
              _InfoRow(label: '路径', value: track.relPath),
            ],
          ),
        ),
      ),
    );
  }
}

class _InfoRow extends StatelessWidget {
  final String label;
  final String value;

  const _InfoRow({required this.label, required this.value});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4.5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 82,
            child: Text(
              label,
              style: TextStyle(fontSize: 12.5, color: scheme.onSurfaceVariant),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500),
            ),
          ),
        ],
      ),
    );
  }
}

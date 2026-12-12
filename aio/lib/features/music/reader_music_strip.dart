import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/theme/aio_theme.dart';
import 'package:aio/core/theme/window_chrome.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/core/widgets/async_cover.dart';
import 'package:aio/features/music/full_player_page.dart';
import 'package:aio/features/music/music_controller.dart';
import 'package:aio/features/music/music_playlist_dialogs.dart';
import 'package:aio/src/rust/api/models.dart';

/// Compact top-HUD music note button for Novel / PDF / Comic readers.
/// Visible ONLY when the library has music tracks and nothing is currently loaded,
/// allowing 1-tap background music selection without ever leaving the book.
/// Subscribes strictly to [MusicController.metaRevision] (0 rebuilds on position ticks).
class ReaderMusicTopButton extends StatelessWidget {
  final AioAppState appState;
  final MusicController music;
  final Color iconColor;
  final VoidCallback? onAfterSheetClosed;

  const ReaderMusicTopButton({
    super.key,
    required this.appState,
    required this.music,
    required this.iconColor,
    this.onAfterSheetClosed,
  });

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([music.metaRevision, appState]),
      builder: (context, _) {
        if (appState.tracks.isEmpty || music.currentTrack != null) {
          return const SizedBox.shrink();
        }
        return IconButton(
          tooltip: '开启背景音乐',
          icon: Icon(Icons.music_note_rounded, size: 20, color: iconColor),
          onPressed: () async {
            await ReaderMusicPickerSheet.show(
              context,
              appState: appState,
              music: music,
            );
            onAfterSheetClosed?.call();
          },
        );
      },
    );
  }
}

/// Minimalist palette-adaptive music control capsule shown right below a reader's
/// top HUD bar whenever HUD is visible and a track is active.
/// Completely decoupled from 5-10Hz position ticks so the reader canvas does ZERO
/// extra repaints while music plays.
class ReaderMusicStrip extends StatelessWidget {
  final AioAppState appState;
  final MusicController music;
  final bool visible;
  final double topOffset;
  final Color surfaceColor;
  final Color textColor;
  final Color mutedColor;
  final Color borderColor;
  final Color accentColor;
  final bool isDark;
  final VoidCallback? onBeforeOpenFullPlayer;
  final VoidCallback? onAfterCloseFullPlayer;

  const ReaderMusicStrip({
    super.key,
    required this.appState,
    required this.music,
    required this.visible,
    required this.topOffset,
    required this.surfaceColor,
    required this.textColor,
    required this.mutedColor,
    required this.borderColor,
    required this.accentColor,
    required this.isDark,
    this.onBeforeOpenFullPlayer,
    this.onAfterCloseFullPlayer,
  });

  Future<void> _openFullPlayer(BuildContext context) async {
    onBeforeOpenFullPlayer?.call();
    if (Platform.isAndroid) {
      await WindowChrome.setImmersive(false);
    }
    if (!context.mounted) return;
    await Navigator.of(context).push<void>(
      PageRouteBuilder(
        transitionDuration: AioMotion.medium,
        reverseTransitionDuration: AioMotion.fast,
        pageBuilder: (_, _, _) => FullPlayerPage(
          appState: appState,
          music: music,
        ),
        transitionsBuilder: (_, anim, _, child) {
          final offset = anim.drive(
            Tween<Offset>(
              begin: const Offset(0, 1.0),
              end: Offset.zero,
            ).chain(CurveTween(curve: AioMotion.smooth)),
          );
          return SlideTransition(position: offset, child: child);
        },
      ),
    );
    if (Platform.isAndroid) {
      await WindowChrome.setImmersive(true);
    }
    onAfterCloseFullPlayer?.call();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([music.metaRevision, appState]),
      builder: (context, _) {
        final track = music.currentTrack;
        if (track == null) return const SizedBox.shrink();

        final lyric = music.isPlaying ? music.currentLyricText : null;
        final subtitle =
            (lyric != null && lyric.isNotEmpty)
                ? lyric
                : MusicDisplayMeta.trackSubtitle(track);
        final subtitleIsLyric = lyric != null && lyric.isNotEmpty;

        return AnimatedPositioned(
          duration: AioMotion.fast,
          curve: AioMotion.smooth,
          top: visible ? topOffset : -84,
          left: 14,
          right: 14,
          child: AnimatedOpacity(
            duration: AioMotion.fast,
            opacity: visible ? 1.0 : 0.0,
            child: IgnorePointer(
              ignoring: !visible,
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 520),
                  child: Material(
                    color: Colors.transparent,
                    child: Container(
                      height: 48,
                      decoration: BoxDecoration(
                        color: surfaceColor.withValues(alpha: 0.96),
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: borderColor),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(
                              alpha: isDark ? 0.34 : 0.08,
                            ),
                            blurRadius: 16,
                            offset: const Offset(0, 5),
                          ),
                        ],
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: Row(
                        children: [
                          Expanded(
                            child: InkWell(
                              onTap: () => _openFullPlayer(context),
                              child: Padding(
                                padding: const EdgeInsets.only(left: 8, right: 4),
                                child: Row(
                                  children: [
                                    Hero(
                                      tag: 'aio_music_cover_${track.id}',
                                      child: SizedBox(
                                        width: 32,
                                        height: 32,
                                        child: AsyncCover(
                                          cacheKey:
                                              'trk_${track.id}_${track.modifiedMs}',
                                          initialBytes: appState.peekCover(
                                            'trk_${track.id}_${track.modifiedMs}',
                                          ),
                                          loader: () =>
                                              appState.loadTrackCover(track),
                                          fallbackLabel: '',
                                          fallbackIcon: Icons.music_note_rounded,
                                          borderRadius:
                                              BorderRadius.circular(8),
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 9),
                                    Expanded(
                                      child: Column(
                                        mainAxisAlignment:
                                            MainAxisAlignment.center,
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            track.title,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 12.5,
                                              fontWeight: FontWeight.w600,
                                              color: textColor,
                                            ),
                                          ),
                                          const SizedBox(height: 1),
                                          Text(
                                            subtitle,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 11,
                                              color: subtitleIsLyric
                                                  ? accentColor.withValues(
                                                      alpha: 0.92,
                                                    )
                                                  : mutedColor,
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
                          _CompactStripBtn(
                            tooltip: '上一首',
                            icon: Icons.skip_previous_rounded,
                            size: 19,
                            color: textColor.withValues(alpha: 0.85),
                            onTap: music.previous,
                          ),
                          _CompactStripBtn(
                            tooltip: music.isPlaying ? '暂停' : '播放',
                            icon: music.isPlaying
                                ? Icons.pause_rounded
                                : Icons.play_arrow_rounded,
                            size: 22,
                            color: accentColor,
                            onTap: music.togglePlayPause,
                          ),
                          _CompactStripBtn(
                            tooltip: '下一首',
                            icon: Icons.skip_next_rounded,
                            size: 19,
                            color: textColor.withValues(alpha: 0.85),
                            onTap: music.next,
                          ),
                          _CompactStripBtn(
                            tooltip: '快选歌单 / 定时',
                            icon: Icons.queue_music_rounded,
                            size: 18,
                            color: mutedColor,
                            onTap: () async {
                              await ReaderMusicPickerSheet.show(
                                context,
                                appState: appState,
                                music: music,
                              );
                              if (Platform.isAndroid) {
                                await WindowChrome.setImmersive(true);
                              }
                              onAfterCloseFullPlayer?.call();
                            },
                          ),
                          const SizedBox(width: 4),
                        ],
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

class _CompactStripBtn extends StatelessWidget {
  final String tooltip;
  final IconData icon;
  final double size;
  final Color color;
  final VoidCallback onTap;

  const _CompactStripBtn({
    required this.tooltip,
    required this.icon,
    required this.size,
    required this.color,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: onTap,
        child: SizedBox(
          width: 34,
          height: 36,
          child: Center(child: Icon(icon, size: size, color: color)),
        ),
      ),
    );
  }
}

/// Quick in-reader background music picker & mini playback control sheet.
/// Lets the user start/switch playlists, shuffle all, adjust play mode, or set
/// a sleep timer without leaving the current book or comic.
class ReaderMusicPickerSheet {
  static IconData _modeIcon(AioPlayMode m) {
    switch (m) {
      case AioPlayMode.sequence:
        return Icons.repeat_rounded;
      case AioPlayMode.loopOne:
        return Icons.repeat_one_rounded;
      case AioPlayMode.shuffle:
        return Icons.shuffle_rounded;
    }
  }

  static String _modeLabel(AioPlayMode m) {
    switch (m) {
      case AioPlayMode.sequence:
        return '列表循环';
      case AioPlayMode.loopOne:
        return '单曲循环';
      case AioPlayMode.shuffle:
        return '随机播放';
    }
  }

  static Future<void> show(
    BuildContext context, {
    required AioAppState appState,
    required MusicController music,
  }) async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.56,
        minChildSize: 0.35,
        maxChildSize: 0.85,
        builder: (_, scrollCtrl) => ListenableBuilder(
          listenable: Listenable.merge([music.metaRevision, appState]),
          builder: (_, _) {
            final scheme = Theme.of(ctx).colorScheme;
            final allTracks = appState.tracks;
            final byId = {for (final t in allTracks) t.id: t};
            final favTracks = allTracks
                .where((t) => appState.favoriteTrackIds.contains(t.id))
                .toList();
            final recentTracks = <MusicTrack>[
              for (final id in appState.recentTrackIds)
                if (byId[id] != null) byId[id]!,
            ];
            final hasActive = music.currentTrack != null;
            final sleepLabel = music.sleepRemainingLabel;

            Future<void> startList(
              List<MusicTrack> list,
              String label, {
              bool shuffled = false,
            }) async {
              if (list.isEmpty) return;
              Navigator.pop(ctx);
              if (shuffled) {
                await music.playShuffled(list);
              } else {
                await music.playQueue(list);
              }
              if (context.mounted) {
                AioToast.show(
                  context,
                  '背景音乐：$label',
                  icon: Icons.music_note_rounded,
                  duration: const Duration(milliseconds: 1500),
                );
              }
            }

            return SafeArea(
              child: ListView(
                controller: scrollCtrl,
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 18),
                children: [
                  Row(
                    children: [
                      const Expanded(
                        child: Text(
                          '阅读背景音乐',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      if (hasActive)
                        TextButton.icon(
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            foregroundColor: scheme.onSurfaceVariant,
                          ),
                          onPressed: () async {
                            await music.stopAndClear();
                            if (ctx.mounted) Navigator.pop(ctx);
                          },
                          icon: const Icon(Icons.stop_circle_outlined, size: 17),
                          label: const Text(
                            '停止',
                            style: TextStyle(fontSize: 12.5),
                          ),
                        ),
                    ],
                  ),
                  if (hasActive) ...[
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        ActionChip(
                          avatar: Icon(_modeIcon(music.playMode), size: 16),
                          label: Text(_modeLabel(music.playMode)),
                          onPressed: music.cyclePlayMode,
                        ),
                        ActionChip(
                          avatar: Icon(
                            Icons.timer_outlined,
                            size: 16,
                            color: sleepLabel != null ? scheme.primary : null,
                          ),
                          label: Text(
                            sleepLabel != null ? '定时 $sleepLabel' : '定时关闭',
                          ),
                          onPressed: () {
                            if (music.hasSleepTimer) {
                              music.setSleepTimer(null);
                              AioToast.show(context, '已取消定时关闭');
                            } else {
                              music.setSleepTimer(const Duration(minutes: 30));
                              AioToast.show(context, '已设定 30 分钟后自动暂停');
                            }
                          },
                        ),
                        if (music.sleepRemainingLabel == null)
                          ActionChip(
                            avatar: const Icon(
                              Icons.music_off_outlined,
                              size: 16,
                            ),
                            label: const Text('播完本曲停'),
                            onPressed: () {
                              music.setStopAfterCurrentTrack(true);
                              AioToast.show(context, '将在播完本曲后自动暂停');
                            },
                          ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    const Divider(height: 1),
                  ],
                  if (allTracks.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 32),
                      child: Center(
                        child: Text(
                          '本地音乐库暂无曲目',
                          style: TextStyle(color: scheme.onSurfaceVariant),
                        ),
                      ),
                    )
                  else ...[
                    const SizedBox(height: 6),
                    ListTile(
                      dense: true,
                      contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                      leading: Icon(Icons.shuffle_rounded, color: scheme.primary),
                      title: const Text('随机播放全部音乐'),
                      subtitle: Text('${allTracks.length} 首'),
                      onTap: () =>
                          startList(allTracks, '随机全部', shuffled: true),
                    ),
                    if (favTracks.isNotEmpty)
                      ListTile(
                        dense: true,
                        contentPadding:
                            const EdgeInsets.symmetric(horizontal: 4),
                        leading: const Icon(
                          Icons.favorite_rounded,
                          color: Colors.redAccent,
                        ),
                        title: const Text('我喜欢'),
                        subtitle: Text('${favTracks.length} 首'),
                        onTap: () => startList(favTracks, '我喜欢'),
                      ),
                    if (recentTracks.isNotEmpty)
                      ListTile(
                        dense: true,
                        contentPadding:
                            const EdgeInsets.symmetric(horizontal: 4),
                        leading: const Icon(Icons.history_rounded),
                        title: const Text('最近播放'),
                        subtitle: Text('${recentTracks.length} 首'),
                        onTap: () => startList(recentTracks, '最近播放'),
                      ),
                    ListTile(
                      dense: true,
                      contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                      leading: const Icon(Icons.library_music_outlined),
                      title: const Text('全部音乐（顺序）'),
                      subtitle: Text('${allTracks.length} 首'),
                      onTap: () => startList(allTracks, '全部音乐'),
                    ),
                    if (appState.playlists.isNotEmpty) ...[
                      const Padding(
                        padding: EdgeInsets.fromLTRB(4, 10, 4, 4),
                        child: Text(
                          '我的歌单',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      for (final pl in appState.playlists)
                        Builder(
                          builder: (_) {
                            final plTracks = <MusicTrack>[
                              for (final id in pl.trackIds)
                                if (byId[id] != null) byId[id]!,
                            ];
                            return ListTile(
                              dense: true,
                              enabled: plTracks.isNotEmpty,
                              contentPadding:
                                  const EdgeInsets.symmetric(horizontal: 4),
                              leading: const Icon(Icons.queue_music_rounded),
                              title: Text(
                                pl.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              subtitle: Text('${plTracks.length} 首'),
                              onTap: plTracks.isEmpty
                                  ? null
                                  : () => startList(plTracks, pl.name),
                            );
                          },
                        ),
                    ],
                  ],
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}

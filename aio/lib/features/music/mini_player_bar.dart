import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/theme/aio_theme.dart';
import 'package:aio/core/widgets/async_cover.dart';
import 'package:aio/core/widgets/media_metadata_editor.dart';
import 'package:aio/features/music/audio_spectrum_visualizer.dart';
import 'package:aio/features/music/floating_lyrics_service.dart';
import 'package:aio/features/music/full_player_page.dart';
import 'package:aio/features/music/music_controller.dart';
import 'package:aio/features/music/music_playlist_dialogs.dart';

class MiniPlayerBar extends StatelessWidget {
  final AioAppState appState;
  final MusicController music;
  final bool compact;

  const MiniPlayerBar({
    super.key,
    required this.appState,
    required this.music,
    this.compact = false,
  });

  Future<void> _showContextMenu(BuildContext context, Offset pos) async {
    final track = music.currentTrack;
    if (track == null) return;
    final lyricsOn = appState.device.floatingLyricsEnabled;
    final lyricsLocked = appState.device.floatingLyricsLocked;
    final choice = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(pos.dx, pos.dy, pos.dx + 1, pos.dy + 1),
      items: [
        PopupMenuItem(
          value: 'toggle',
          child: Text(music.isPlaying ? '暂停播放' : '继续播放'),
        ),
        const PopupMenuItem(value: 'prev', child: Text('上一首')),
        const PopupMenuItem(value: 'next', child: Text('下一首')),
        const PopupMenuDivider(),
        PopupMenuItem(
          value: 'lyrics',
          child: Text(lyricsOn ? '关闭桌面歌词' : '开启桌面歌词'),
        ),
        if (lyricsOn && lyricsLocked)
          const PopupMenuItem(value: 'unlock_lyrics', child: Text('解锁桌面歌词')),
        const PopupMenuDivider(),
        const PopupMenuItem(value: 'edit', child: Text('编辑信息与封面')),
        const PopupMenuItem(value: 'info', child: Text('音频详情')),
        const PopupMenuItem(value: 'clear', child: Text('停止并关闭播放条')),
      ],
    );
    if (!context.mounted || choice == null) return;
    if (choice == 'toggle') {
      await music.togglePlayPause();
    } else if (choice == 'prev') {
      await music.previous();
    } else if (choice == 'next') {
      await music.next();
    } else if (choice == 'lyrics') {
      await FloatingLyricsService.instance.toggleEnabled(context, !lyricsOn);
    } else if (choice == 'unlock_lyrics') {
      await FloatingLyricsService.instance.setLocked(false);
    } else if (choice == 'edit') {
      await MediaMetadataEditor.editMusic(
        context,
        appState,
        music,
        track,
      );
    } else if (choice == 'info') {
      await MusicPlaylistDialogs.showAudioInfoSheet(
        context,
        track,
        hasLoadedLyrics: music.lyrics.isNotEmpty,
      );
    } else if (choice == 'clear') {
      await music.stopAndClear();
    }
  }

  @override
  Widget build(BuildContext context) {
    // Subscribe ONLY to low-frequency metaRevision + appState so the shadowed card,
    // cover, and controls NEVER rebuild on 5-10Hz positionStream ticks.
    return RepaintBoundary(
      child: ListenableBuilder(
        listenable: Listenable.merge([music.metaRevision, appState]),
        builder: (context, _) {
          final track = music.currentTrack;
          if (track == null) return const SizedBox.shrink();

          final scheme = Theme.of(context).colorScheme;
          final isDark = Theme.of(context).brightness == Brightness.dark;
          final width = MediaQuery.sizeOf(context).width;
          final showPrevBtn = !compact && (Platform.isWindows || width >= 680);
          final isFav = appState.isFavoriteTrack(track.id);
          final spectrumEnabled = appState.global.musicSpectrumEnabled;
          final subtitle =
              music.currentLyricText ?? MusicDisplayMeta.trackSubtitle(track);
          final cjkFont = Platform.isWindows ? 'Microsoft YaHei UI' : null;

          return GestureDetector(
            onSecondaryTapDown: Platform.isWindows
                ? (d) => _showContextMenu(context, d.globalPosition)
                : null,
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                borderRadius: BorderRadius.circular(18),
                onTap: () {
                  Navigator.of(context).push(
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
                        return SlideTransition(
                          position: offset,
                          child: child,
                        );
                      },
                    ),
                  );
                },
                child: SizedBox(
                  height: compact ? 58 : 64,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      // Static shadowed card background cached in its own RepaintBoundary
                      // so 60 FPS spectrum bars never force re-blurring the 18px BoxShadow.
                      RepaintBoundary(
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: scheme.surface.withValues(alpha: 0.96),
                            borderRadius: BorderRadius.circular(18),
                            border: Border.all(
                              color: scheme.outlineVariant.withValues(alpha: 0.8),
                            ),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withValues(
                                  alpha: isDark ? 0.35 : 0.08,
                                ),
                                blurRadius: 18,
                                offset: const Offset(0, 6),
                              ),
                            ],
                          ),
                        ),
                      ),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(18),
                        child: Column(
                    children: [
                      Expanded(
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            if (spectrumEnabled)
                              Positioned(
                                left: 0,
                                right: 0,
                                bottom: 0,
                                child: AudioSpectrumVisualizer(
                                  music: music,
                                  rainbow: true,
                                  height: compact ? 28 : 34,
                                  barPitch: compact ? 5.8 : 6.2,
                                  barFillRatio: 0.60,
                                  maxOpacity: isDark ? 0.54 : 0.42,
                                  minBarHeight: 2.0,
                                  horizontalPadding: 8,
                                  isDark: isDark,
                                ),
                              ),
                            Padding(
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 10),
                              child: Row(
                            children: [
                              Hero(
                                tag: 'aio_music_cover_${track.id}',
                                child: SizedBox(
                                  width: compact ? 40 : 44,
                                  height: compact ? 40 : 44,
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
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      track.title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 13.5,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    // Strictly sequential fade-out -> fade-in so previous and
                                    // next lyric lines NEVER overlap on screen.
                                    AnimatedSwitcher(
                                      duration:
                                          const Duration(milliseconds: 220),
                                      reverseDuration:
                                          const Duration(milliseconds: 220),
                                      switchInCurve: const Interval(
                                        0.52,
                                        1.0,
                                        curve: Curves.easeOutCubic,
                                      ),
                                      switchOutCurve: const Interval(
                                        0.52,
                                        1.0,
                                        curve: Curves.easeInCubic,
                                      ),
                                      layoutBuilder:
                                          (currentChild, previousChildren) {
                                        return Stack(
                                          alignment: Alignment.centerLeft,
                                          children: <Widget>[
                                            ...previousChildren,
                                            ?currentChild,
                                          ],
                                        );
                                      },
                                      child: Text(
                                        subtitle,
                                        key: ValueKey(subtitle),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontFamily: cjkFont,
                                          fontFamilyFallback:
                                              AioTheme.cjkFallback,
                                          fontSize: 11.5,
                                          color: scheme.onSurfaceVariant,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              if (!compact)
                                IconButton(
                                  tooltip: isFav ? '取消喜欢' : '喜欢',
                                  visualDensity: VisualDensity.compact,
                                  icon: Icon(
                                    isFav
                                        ? Icons.favorite_rounded
                                        : Icons.favorite_border_rounded,
                                    size: 20,
                                    color: isFav
                                        ? Colors.redAccent
                                        : scheme.onSurfaceVariant,
                                  ),
                                  onPressed: () =>
                                      appState.toggleFavoriteTrack(track.id),
                                ),
                              if (showPrevBtn)
                                IconButton(
                                  tooltip: '上一首',
                                  visualDensity: VisualDensity.compact,
                                  icon: const Icon(
                                    Icons.skip_previous_rounded,
                                    size: 24,
                                  ),
                                  onPressed: music.previous,
                                ),
                              IconButton(
                                tooltip: music.isPlaying ? '暂停' : '播放',
                                visualDensity: VisualDensity.compact,
                                icon: AnimatedSwitcher(
                                  duration: const Duration(milliseconds: 160),
                                  switchInCurve: const Interval(
                                    0.5,
                                    1.0,
                                    curve: Curves.easeOutCubic,
                                  ),
                                  switchOutCurve: const Interval(
                                    0.5,
                                    1.0,
                                    curve: Curves.easeInCubic,
                                  ),
                                  child: Icon(
                                    music.isPlaying
                                        ? Icons.pause_rounded
                                        : Icons.play_arrow_rounded,
                                    key: ValueKey(music.isPlaying),
                                    size: 26,
                                  ),
                                ),
                                onPressed: music.togglePlayPause,
                              ),
                              IconButton(
                                tooltip: '下一首',
                                visualDensity: VisualDensity.compact,
                                icon: const Icon(
                                  Icons.skip_next_rounded,
                                  size: 24,
                                ),
                                onPressed: music.next,
                              ),
                            ],
                          ),
                        ),
                          ],
                        ),
                      ),
                      // Isolated 2.5px progress hairline: the ONLY widget updating at 5-10Hz.
                      RepaintBoundary(
                        child: ListenableBuilder(
                          listenable: music,
                          builder: (_, _) {
                            final totalMs = music.duration.inMilliseconds;
                            final progress = totalMs > 0
                                ? (music.position.inMilliseconds / totalMs)
                                    .clamp(0.0, 1.0)
                                : 0.0;
                            return LinearProgressIndicator(
                              value: progress,
                              minHeight: 2.5,
                              backgroundColor: Colors.transparent,
                              valueColor: AlwaysStoppedAnimation<Color>(
                                scheme.primary,
                              ),
                            );
                          },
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
          );
        },
      ),
    );
  }
}

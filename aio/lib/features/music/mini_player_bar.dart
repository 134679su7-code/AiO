import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/theme/aio_theme.dart';
import 'package:aio/core/widgets/async_cover.dart';
import 'package:aio/features/music/full_player_page.dart';
import 'package:aio/features/music/music_controller.dart';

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

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([music, appState]),
      builder: (context, _) {
        final track = music.currentTrack;
        if (track == null) return const SizedBox.shrink();

        final scheme = Theme.of(context).colorScheme;
        final totalMs = music.duration.inMilliseconds;
        final progress = totalMs > 0
            ? (music.position.inMilliseconds / totalMs).clamp(0.0, 1.0)
            : 0.0;
        final isFav = appState.isFavoriteTrack(track.id);
        final subtitle = music.currentLyricText ?? track.artist;

        return Material(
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
                    final curved = CurvedAnimation(
                      parent: anim,
                      curve: AioMotion.smooth,
                    );
                    return SlideTransition(
                      position: Tween<Offset>(
                        begin: const Offset(0, 0.08),
                        end: Offset.zero,
                      ).animate(curved),
                      child: FadeTransition(opacity: curved, child: child),
                    );
                  },
                ),
              );
            },
            child: Container(
              height: compact ? 58 : 64,
              decoration: BoxDecoration(
                color: scheme.surface.withValues(alpha: 0.96),
                borderRadius: BorderRadius.circular(18),
                border: Border.all(
                  color: scheme.outlineVariant.withValues(alpha: 0.8),
                ),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(
                      alpha: Theme.of(context).brightness == Brightness.dark
                          ? 0.35
                          : 0.08,
                    ),
                    blurRadius: 18,
                    offset: const Offset(0, 6),
                  ),
                ],
              ),
              clipBehavior: Clip.antiAlias,
              child: Column(
                children: [
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      child: Row(
                        children: [
                          Hero(
                            tag: 'aio_music_cover_${track.id}',
                            child: SizedBox(
                              width: compact ? 40 : 44,
                              height: compact ? 40 : 44,
                              child: AsyncCover(
                                cacheKey: 'trk_${track.id}_${track.modifiedMs}',
                                initialBytes: appState
                                    .peekCover('trk_${track.id}_${track.modifiedMs}'),
                                loader: () => appState.loadTrackCover(track),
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
                                AnimatedSwitcher(
                                  duration: AioMotion.fast,
                                  child: Text(
                                    subtitle,
                                    key: ValueKey(subtitle),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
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
                              visualDensity: VisualDensity.compact,
                              icon: Icon(
                                isFav ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                                size: 20,
                                color: isFav ? Colors.redAccent : scheme.onSurfaceVariant,
                              ),
                              onPressed: () => appState.toggleFavoriteTrack(track.id),
                            ),
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            icon: AnimatedSwitcher(
                              duration: AioMotion.fast,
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
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(Icons.skip_next_rounded, size: 24),
                            onPressed: music.next,
                          ),
                        ],
                      ),
                    ),
                  ),
                  LinearProgressIndicator(
                    value: progress,
                    minHeight: 2.5,
                    backgroundColor: Colors.transparent,
                    valueColor: AlwaysStoppedAnimation<Color>(scheme.primary),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

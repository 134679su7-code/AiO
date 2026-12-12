import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/theme/aio_theme.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/core/widgets/async_cover.dart';
import 'package:aio/core/widgets/stable_safe_area.dart';
import 'package:aio/features/music/cover_ambient_color.dart';
import 'package:aio/features/music/music_controller.dart';
import 'package:aio/features/music/music_playlist_dialogs.dart';
import 'package:aio/src/rust/api/models.dart';

enum _PlayerLayoutMode { landscapeSplit, tabletPortrait, phonePortrait }

class FullPlayerPage extends StatefulWidget {
  final AioAppState appState;
  final MusicController music;

  const FullPlayerPage({
    super.key,
    required this.appState,
    required this.music,
  });

  @override
  State<FullPlayerPage> createState() => _FullPlayerPageState();
}

class _FullPlayerPageState extends State<FullPlayerPage> {
  bool _showLyricsOnPhone = false;
  final ScrollController _lyricScroll = ScrollController();
  final GlobalKey _lyricViewportKey = GlobalKey();
  List<GlobalKey> _lineKeys = const [];
  String? _lyricTrackId;
  int _lyricCount = 0;
  int _lastScrolledLine = -1;
  DateTime? _pauseAutoScrollUntil;
  Size? _lastViewportSize;

  // Smooth slider scrubbing state (seeks once on release instead of every frame)
  bool _isScrubbing = false;
  double _scrubMs = 0.0;

  // Cover ambient tint state
  String? _ambientCoverKey;
  Color? _ambientSeedColor;

  @override
  void initState() {
    super.initState();
    widget.music.addListener(_onMusicTick);
    if (Platform.isWindows) {
      HardwareKeyboard.instance.addHandler(_onDesktopKey);
    }
    _syncLineKeys();
    _ensureAmbientColor(widget.music.currentTrack);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scrollToActiveLine(jump: true);
    });
  }

  @override
  void dispose() {
    if (Platform.isWindows) {
      HardwareKeyboard.instance.removeHandler(_onDesktopKey);
    }
    widget.music.removeListener(_onMusicTick);
    _lyricScroll.dispose();
    super.dispose();
  }

  bool _onDesktopKey(KeyEvent event) {
    if (event is! KeyDownEvent) return false;
    if (ModalRoute.of(context)?.isCurrent != true) return false;
    final focusCtx = FocusManager.instance.primaryFocus?.context;
    if (focusCtx != null &&
        (focusCtx.widget is EditableText ||
            focusCtx.findAncestorWidgetOfExactType<EditableText>() != null)) {
      return false;
    }
    final key = event.logicalKey;
    final ctrl = HardwareKeyboard.instance.isControlPressed;
    if (key == LogicalKeyboardKey.escape) {
      Navigator.of(context).maybePop();
      return true;
    } else if (key == LogicalKeyboardKey.space) {
      widget.music.togglePlayPause();
      return true;
    } else if (ctrl && key == LogicalKeyboardKey.arrowRight) {
      widget.music.next();
      return true;
    } else if (ctrl && key == LogicalKeyboardKey.arrowLeft) {
      widget.music.previous();
      return true;
    } else if (key == LogicalKeyboardKey.arrowRight) {
      widget.music.seekBy(const Duration(seconds: 5));
      return true;
    } else if (key == LogicalKeyboardKey.arrowLeft) {
      widget.music.seekBy(const Duration(seconds: -5));
      return true;
    } else if (key == LogicalKeyboardKey.arrowUp) {
      widget.music.setVolume(widget.music.volume + 0.05);
      return true;
    } else if (key == LogicalKeyboardKey.arrowDown) {
      widget.music.setVolume(widget.music.volume - 0.05);
      return true;
    }
    return false;
  }

  void _ensureAmbientColor(MusicTrack? track) {
    if (track == null) return;
    final key = 'trk_${track.id}_${track.modifiedMs}';
    if (_ambientCoverKey == key) return;
    _ambientCoverKey = key;

    final cached = CoverAmbientColor.peek(key);
    if (cached != null) {
      _ambientSeedColor = cached;
      return;
    }

    widget.appState.loadTrackCover(track).then((bytes) async {
      final extracted = await CoverAmbientColor.extract(key, bytes);
      if (!mounted || _ambientCoverKey != key) return;
      if (extracted != _ambientSeedColor) {
        setState(() => _ambientSeedColor = extracted);
      }
    }).catchError((_) {});
  }

  void _syncLineKeys() {
    final track = widget.music.currentTrack;
    final trackId = track?.id;
    final count = widget.music.lyrics.length;
    if (trackId != _lyricTrackId || count != _lyricCount) {
      _lyricTrackId = trackId;
      _lyricCount = count;
      _lineKeys = List<GlobalKey>.generate(count, (_) => GlobalKey());
      _lastScrolledLine = -1;
      _pauseAutoScrollUntil = null;
    }
  }

  void _onMusicTick() {
    _syncLineKeys();
    _ensureAmbientColor(widget.music.currentTrack);
    final idx = widget.music.activeLyricIndex;
    if (idx != _lastScrolledLine && idx >= 0) {
      _lastScrolledLine = idx;
      final now = DateTime.now();
      if (_pauseAutoScrollUntil == null || now.isAfter(_pauseAutoScrollUntil!)) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _scrollToActiveLine(jump: false);
        });
      }
    }
  }

  /// Measures exact RenderBox geometry of the active lyric block inside the
  /// lyrics viewport so any wrapped or bilingual line always lands dead-center.
  void _scrollToActiveLine({required bool jump}) {
    if (!_lyricScroll.hasClients) return;
    final idx = widget.music.activeLyricIndex;
    if (idx < 0 || idx >= _lineKeys.length) return;

    final itemCtx = _lineKeys[idx].currentContext;
    final viewportCtx = _lyricViewportKey.currentContext;
    if (itemCtx == null || viewportCtx == null) return;

    final itemBox = itemCtx.findRenderObject() as RenderBox?;
    final viewportBox = viewportCtx.findRenderObject() as RenderBox?;
    if (itemBox == null ||
        viewportBox == null ||
        !itemBox.attached ||
        !viewportBox.attached) {
      return;
    }

    final itemTopInViewport =
        itemBox.localToGlobal(Offset.zero, ancestor: viewportBox).dy;
    final itemCenterInViewport = itemTopInViewport + itemBox.size.height / 2;
    final viewportCenter = viewportBox.size.height / 2;
    final delta = itemCenterInViewport - viewportCenter;
    final target = (_lyricScroll.offset + delta).clamp(
      0.0,
      _lyricScroll.position.maxScrollExtent,
    );

    if (jump) {
      _lyricScroll.jumpTo(target);
    } else if ((target - _lyricScroll.offset).abs() > 1.5) {
      _lyricScroll.animateTo(
        target,
        duration: const Duration(milliseconds: 360),
        curve: Curves.easeOutCubic,
      );
    }
  }

  String _fmt(Duration d) {
    final mins = d.inMinutes.toString().padLeft(2, '0');
    final secs = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$mins:$secs';
  }

  IconData _modeIcon(AioPlayMode m) {
    switch (m) {
      case AioPlayMode.sequence:
        return Icons.repeat_rounded;
      case AioPlayMode.loopOne:
        return Icons.repeat_one_rounded;
      case AioPlayMode.shuffle:
        return Icons.shuffle_rounded;
    }
  }

  String _modeLabel(AioPlayMode m) {
    switch (m) {
      case AioPlayMode.sequence:
        return '列表循环';
      case AioPlayMode.loopOne:
        return '单曲循环';
      case AioPlayMode.shuffle:
        return '随机播放';
    }
  }

  Future<void> _showSleepTimer() async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => ListenableBuilder(
        listenable: widget.music,
        builder: (_, _) {
          final scheme = Theme.of(ctx).colorScheme;
          final label = widget.music.sleepRemainingLabel;
          return SafeArea(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ListTile(
                  title: const Text(
                    '定时关闭',
                    style: TextStyle(fontWeight: FontWeight.w600),
                  ),
                  subtitle: label != null ? Text('当前状态：$label') : null,
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.timer_off_outlined),
                  title: const Text('关闭定时'),
                  trailing: !widget.music.hasSleepTimer
                      ? Icon(Icons.check_rounded, color: scheme.primary)
                      : null,
                  onTap: () {
                    widget.music.setSleepTimer(null);
                    Navigator.pop(ctx);
                  },
                ),
                ListTile(
                  leading: const Icon(Icons.music_off_outlined),
                  title: const Text('播完当前曲目后暂停'),
                  trailing: widget.music.stopAfterCurrentTrack
                      ? Icon(Icons.check_rounded, color: scheme.primary)
                      : null,
                  onTap: () {
                    widget.music.setStopAfterCurrentTrack(true);
                    Navigator.pop(ctx);
                    if (mounted) {
                      AioToast.show(context, '将在播完本曲后自动暂停');
                    }
                  },
                ),
                for (final mins in [15, 30, 45, 60, 90])
                  ListTile(
                    leading: const Icon(Icons.schedule_rounded),
                    title: Text('$mins 分钟后暂停'),
                    onTap: () {
                      widget.music.setSleepTimer(Duration(minutes: mins));
                      Navigator.pop(ctx);
                      if (mounted) {
                        AioToast.show(context, '已设定 $mins 分钟后暂停播放');
                      }
                    },
                  ),
                const SizedBox(height: 8),
              ],
            ),
          );
        },
      ),
    );
  }

  Future<void> _showQueueSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.62,
        maxChildSize: 0.9,
        builder: (_, scrollCtrl) => ListenableBuilder(
          listenable: widget.music,
          builder: (_, _) {
            final q = widget.music.queue;
            final scheme = Theme.of(ctx).colorScheme;
            return Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 12, 8),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          '播放队列 (${q.length})',
                          style: const TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      if (q.isNotEmpty) ...[
                        TextButton.icon(
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                          ),
                          onPressed: () =>
                              MusicPlaylistDialogs.saveQueueAsPlaylist(
                            ctx,
                            widget.appState,
                            q,
                          ),
                          icon: const Icon(Icons.playlist_add_rounded, size: 18),
                          label: const Text(
                            '存为歌单',
                            style: TextStyle(fontSize: 12.5),
                          ),
                        ),
                        IconButton(
                          tooltip: '清空队列',
                          visualDensity: VisualDensity.compact,
                          icon: Icon(
                            Icons.delete_sweep_outlined,
                            size: 20,
                            color: scheme.onSurfaceVariant,
                          ),
                          onPressed: () async {
                            await widget.music.stopAndClear();
                            if (ctx.mounted) Navigator.pop(ctx);
                            if (mounted) Navigator.pop(context);
                          },
                        ),
                      ],
                    ],
                  ),
                ),
                const Divider(height: 1),
                Expanded(
                  child: q.isEmpty
                      ? Center(
                          child: Text(
                            '播放队列为空',
                            style: TextStyle(color: scheme.onSurfaceVariant),
                          ),
                        )
                      : ReorderableListView.builder(
                          scrollController: scrollCtrl,
                          buildDefaultDragHandles: false,
                          itemCount: q.length,
                          onReorderItem: widget.music.reorderQueue,
                          itemBuilder: (_, i) {
                            final t = q[i];
                            final active = i == widget.music.currentIndex;
                            return ListTile(
                              key: ValueKey('queue_${t.id}_$i'),
                              dense: true,
                              leading: active
                                  ? Icon(
                                      Icons.graphic_eq_rounded,
                                      size: 19,
                                      color: scheme.primary,
                                    )
                                  : SizedBox(
                                      width: 22,
                                      child: Text(
                                        '${i + 1}',
                                        textAlign: TextAlign.center,
                                        style: TextStyle(
                                          fontSize: 12,
                                          color: scheme.onSurfaceVariant,
                                        ),
                                      ),
                                    ),
                              title: Text(
                                t.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontWeight:
                                      active ? FontWeight.w600 : FontWeight.w400,
                                  color: active ? scheme.primary : null,
                                ),
                              ),
                              subtitle: Text(
                                MusicDisplayMeta.trackSubtitle(t),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 12),
                              ),
                              trailing: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  IconButton(
                                    tooltip: '移出队列',
                                    visualDensity: VisualDensity.compact,
                                    icon: Icon(
                                      Icons.close_rounded,
                                      size: 17,
                                      color: scheme.onSurfaceVariant,
                                    ),
                                    onPressed: () =>
                                        widget.music.removeFromQueueAt(i),
                                  ),
                                  ReorderableDragStartListener(
                                    index: i,
                                    child: Padding(
                                      padding: const EdgeInsets.only(left: 2),
                                      child: Icon(
                                        Icons.drag_handle_rounded,
                                        size: 18,
                                        color: scheme.onSurfaceVariant
                                            .withValues(alpha: 0.7),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              onTap: () {
                                widget.music.playAt(i);
                                Navigator.pop(ctx);
                              },
                            );
                          },
                        ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _buildCoverWidget(
    MusicTrack track,
    double size, {
    VoidCallback? onTap,
    bool enableSwipeSkip = false,
  }) {
    final radius = math.max(14.0, size * 0.085);
    final cover = Hero(
      tag: 'aio_music_cover_${track.id}',
      child: Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(radius),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.22),
              blurRadius: 28,
              offset: const Offset(0, 14),
            ),
          ],
        ),
        child: AsyncCover(
          cacheKey: 'trk_${track.id}_${track.modifiedMs}',
          initialBytes:
              widget.appState.peekCover('trk_${track.id}_${track.modifiedMs}'),
          loader: () => widget.appState.loadTrackCover(track),
          fallbackLabel: track.album,
          fallbackIcon: Icons.album_rounded,
          borderRadius: BorderRadius.circular(radius),
        ),
      ),
    );

    return GestureDetector(
      onTap: onTap,
      onHorizontalDragEnd: enableSwipeSkip
          ? (details) {
              final v = details.primaryVelocity ?? 0;
              if (v < -320) {
                widget.music.next();
              } else if (v > 320) {
                widget.music.previous();
              }
            }
          : null,
      child: cover,
    );
  }

  Widget _buildQualityBadge(BuildContext context, MusicTrack track) {
    final scheme = Theme.of(context).colorScheme;
    final hiRes = MusicDisplayMeta.isHiRes(track);
    final accent = hiRes ? const Color(0xFFD99B26) : scheme.onSurfaceVariant;
    final label = MusicDisplayMeta.detailedQualityPill(track);

    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: () => MusicPlaylistDialogs.showAudioInfoSheet(
        context,
        track,
        hasLoadedLyrics: widget.music.lyrics.isNotEmpty,
      ),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
        decoration: BoxDecoration(
          color: accent.withValues(alpha: hiRes ? 0.16 : 0.11),
          borderRadius: BorderRadius.circular(7),
          border: Border.all(
            color: accent.withValues(alpha: hiRes ? 0.35 : 0.18),
            width: 0.7,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              label,
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.2,
                color: accent,
              ),
            ),
            const SizedBox(width: 3),
            Icon(Icons.info_outline_rounded, size: 11.5, color: accent),
          ],
        ),
      ),
    );
  }

  Widget _buildTrackInfoRow(BuildContext context, MusicTrack track) {
    final scheme = Theme.of(context).colorScheme;
    final isFav = widget.appState.isFavoriteTrack(track.id);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                track.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                MusicDisplayMeta.trackSubtitle(track),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13.5,
                  color: scheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 6),
              _buildQualityBadge(context, track),
            ],
          ),
        ),
        IconButton(
          tooltip: isFav ? '取消喜欢' : '加入「我喜欢」',
          icon: Icon(
            isFav ? Icons.favorite_rounded : Icons.favorite_border_rounded,
            color: isFav ? Colors.redAccent : scheme.onSurfaceVariant,
          ),
          onPressed: () => widget.appState.toggleFavoriteTrack(track.id),
        ),
        IconButton(
          tooltip: '加入歌单',
          icon: const Icon(Icons.playlist_add_rounded),
          onPressed: () => MusicPlaylistDialogs.pickPlaylistsForTrack(
            context,
            widget.appState,
            track,
          ),
        ),
      ],
    );
  }

  Widget _buildPlaybackBar(
    BuildContext context, {
    required bool showVolume,
    bool compact = false,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final durMs = widget.music.duration.inMilliseconds.toDouble();
    final maxMs = durMs > 0 ? durMs : 1.0;
    final livePosMs =
        widget.music.position.inMilliseconds.toDouble().clamp(0.0, maxMs);
    final displayedMs =
        _isScrubbing ? _scrubMs.clamp(0.0, maxMs) : livePosMs;

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SliderTheme(
          data: SliderTheme.of(context).copyWith(
            trackHeight: 3,
            thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6.5),
            overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
          ),
          child: Slider(
            value: displayedMs,
            min: 0,
            max: maxMs,
            onChangeStart: (v) {
              _pauseAutoScrollUntil = null;
              setState(() {
                _isScrubbing = true;
                _scrubMs = v;
              });
            },
            onChanged: (v) {
              setState(() => _scrubMs = v);
            },
            onChangeEnd: (v) {
              setState(() => _isScrubbing = false);
              _pauseAutoScrollUntil = null;
              widget.music.seek(Duration(milliseconds: v.round()));
            },
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                _fmt(Duration(milliseconds: displayedMs.round())),
                style: TextStyle(
                  fontSize: 12,
                  color: scheme.onSurfaceVariant,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              Text(
                _fmt(widget.music.duration),
                style: TextStyle(
                  fontSize: 12,
                  color: scheme.onSurfaceVariant,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
        ),
        SizedBox(height: compact ? 6 : 12),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          children: [
            IconButton(
              tooltip: _modeLabel(widget.music.playMode),
              icon: Icon(_modeIcon(widget.music.playMode)),
              onPressed: () {
                widget.music.cyclePlayMode();
                AioToast.show(context, _modeLabel(widget.music.playMode));
              },
            ),
            IconButton(
              tooltip: '上一首',
              iconSize: compact ? 30 : 34,
              icon: const Icon(Icons.skip_previous_rounded),
              onPressed: widget.music.previous,
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                shape: const CircleBorder(),
                padding: EdgeInsets.all(compact ? 14 : 18),
              ),
              onPressed: widget.music.togglePlayPause,
              child: Icon(
                widget.music.isPlaying
                    ? Icons.pause_rounded
                    : Icons.play_arrow_rounded,
                size: compact ? 28 : 32,
              ),
            ),
            IconButton(
              tooltip: '下一首',
              iconSize: compact ? 30 : 34,
              icon: const Icon(Icons.skip_next_rounded),
              onPressed: widget.music.next,
            ),
            IconButton(
              tooltip: '播放队列',
              icon: const Icon(Icons.queue_music_rounded),
              onPressed: _showQueueSheet,
            ),
          ],
        ),
        if (showVolume) ...[
          const SizedBox(height: 10),
          Row(
            children: [
              IconButton(
                tooltip: widget.music.volume > 0 ? '静音' : '恢复音量',
                visualDensity: VisualDensity.compact,
                icon: Icon(
                  widget.music.volume <= 0.01
                      ? Icons.volume_off_rounded
                      : Icons.volume_down_rounded,
                  size: 18,
                  color: scheme.onSurfaceVariant,
                ),
                onPressed: () =>
                    widget.music.setVolume(widget.music.volume > 0.01 ? 0.0 : 0.8),
              ),
              Expanded(
                child: SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 2.5,
                    thumbShape:
                        const RoundSliderThumbShape(enabledThumbRadius: 5.5),
                    overlayShape:
                        const RoundSliderOverlayShape(overlayRadius: 12),
                  ),
                  child: Slider(
                    value: widget.music.volume,
                    onChanged: widget.music.setVolume,
                  ),
                ),
              ),
              Icon(
                Icons.volume_up_rounded,
                size: 18,
                color: scheme.onSurfaceVariant,
              ),
            ],
          ),
        ],
      ],
    );
  }

  Widget _buildLyricsPanel(BuildContext context, {bool alignLeft = false}) {
    _syncLineKeys();
    final scheme = Theme.of(context).colorScheme;
    final lines = widget.music.lyrics;
    final active = widget.music.activeLyricIndex;

    if (lines.isEmpty) {
      return Center(
        child: Text(
          '暂无歌词\n可在音频同目录放置同名 .lrc 文件',
          textAlign: TextAlign.center,
          style: TextStyle(
            color: scheme.onSurfaceVariant,
            height: 1.7,
            fontSize: 14,
          ),
        ),
      );
    }

    final track = widget.music.currentTrack;
    final offsetMs = track == null ? 0 : widget.appState.lyricOffsetMs(track.id);
    final offsetSecText = offsetMs == 0
        ? '0.0s'
        : '${offsetMs > 0 ? '+' : ''}${(offsetMs / 1000.0).toStringAsFixed(1)}s';

    return LayoutBuilder(
      builder: (ctx, constraints) {
        final padY = math.max(80.0, constraints.maxHeight * 0.44);
        return Stack(
          children: [
            NotificationListener<ScrollNotification>(
              onNotification: (notification) {
                if (notification is ScrollStartNotification &&
                    notification.dragDetails != null) {
                  _pauseAutoScrollUntil =
                      DateTime.now().add(const Duration(seconds: 3));
                }
                return false;
              },
              child: ShaderMask(
                shaderCallback: (rect) => const LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    Colors.transparent,
                    Colors.black,
                    Colors.black,
                    Colors.transparent,
                  ],
                  stops: [0.0, 0.12, 0.88, 1.0],
                ).createShader(rect),
                blendMode: BlendMode.dstIn,
                child: ScrollConfiguration(
                  behavior: ScrollConfiguration.of(context).copyWith(
                    scrollbars: false,
                  ),
                  child: SingleChildScrollView(
                    key: _lyricViewportKey,
                    controller: _lyricScroll,
                    physics: const BouncingScrollPhysics(
                      parent: AlwaysScrollableScrollPhysics(),
                    ),
                    padding: EdgeInsets.symmetric(vertical: padY, horizontal: 16),
                    child: Column(
                      crossAxisAlignment: alignLeft
                          ? CrossAxisAlignment.start
                          : CrossAxisAlignment.stretch,
                      children: [
                        for (var i = 0; i < lines.length; i++)
                          _buildLyricBlock(
                            context,
                            key: _lineKeys[i],
                            line: lines[i],
                            isActive: i == active,
                            alignLeft: alignLeft,
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            if (track != null)
              Positioned(
                right: 4,
                bottom: 4,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                  decoration: BoxDecoration(
                    color: scheme.surface.withValues(alpha: 0.78),
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(
                      color: offsetMs != 0
                          ? scheme.primary.withValues(alpha: 0.45)
                          : scheme.outlineVariant.withValues(alpha: 0.6),
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        tooltip: '歌词提前 0.5s',
                        visualDensity: VisualDensity.compact,
                        constraints: const BoxConstraints(
                          minWidth: 28,
                          minHeight: 28,
                        ),
                        padding: EdgeInsets.zero,
                        icon: const Icon(Icons.remove_rounded, size: 15),
                        onPressed: () async {
                          await widget.appState
                              .setLyricOffsetMs(track.id, offsetMs - 500);
                          widget.music.refreshLyricOffset();
                        },
                      ),
                      InkWell(
                        borderRadius: BorderRadius.circular(10),
                        onTap: offsetMs == 0
                            ? null
                            : () async {
                                await widget.appState
                                    .setLyricOffsetMs(track.id, 0);
                                widget.music.refreshLyricOffset();
                              },
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 5,
                            vertical: 4,
                          ),
                          child: Text(
                            offsetSecText,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: offsetMs != 0
                                  ? scheme.primary
                                  : scheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: '歌词延后 0.5s',
                        visualDensity: VisualDensity.compact,
                        constraints: const BoxConstraints(
                          minWidth: 28,
                          minHeight: 28,
                        ),
                        padding: EdgeInsets.zero,
                        icon: const Icon(Icons.add_rounded, size: 15),
                        onPressed: () async {
                          await widget.appState
                              .setLyricOffsetMs(track.id, offsetMs + 500);
                          widget.music.refreshLyricOffset();
                        },
                      ),
                    ],
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _buildLyricBlock(
    BuildContext context, {
    required Key key,
    required LrcLine line,
    required bool isActive,
    required bool alignLeft,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final subLines = line.text
        .split('\n')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    if (subLines.isEmpty) return const SizedBox.shrink();

    final primaryText = subLines.first;
    final translations =
        subLines.length > 1 ? subLines.sublist(1) : const <String>[];
    final textAlign = alignLeft ? TextAlign.left : TextAlign.center;

    return Container(
      key: key,
      width: double.infinity,
      margin: const EdgeInsets.symmetric(vertical: 4),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () {
          _pauseAutoScrollUntil = null;
          widget.music.seek(Duration(milliseconds: line.timeMs.toInt()));
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _scrollToActiveLine(jump: false);
          });
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 10),
          child: Column(
            crossAxisAlignment:
                alignLeft ? CrossAxisAlignment.start : CrossAxisAlignment.center,
            children: [
              AnimatedDefaultTextStyle(
                duration: AioMotion.fast,
                style: TextStyle(
                  fontSize: isActive ? 20.0 : 15.5,
                  fontWeight: isActive ? FontWeight.w700 : FontWeight.w400,
                  color: isActive
                      ? scheme.onSurface
                      : scheme.onSurfaceVariant.withValues(alpha: 0.52),
                  height: 1.42,
                ),
                child: Text(primaryText, textAlign: textAlign),
              ),
              for (final tr in translations) ...[
                const SizedBox(height: 4),
                AnimatedDefaultTextStyle(
                  duration: AioMotion.fast,
                  style: TextStyle(
                    fontSize: isActive ? 15.0 : 12.5,
                    fontWeight: isActive ? FontWeight.w500 : FontWeight.w400,
                    color: isActive
                        ? scheme.primary.withValues(alpha: 0.95)
                        : scheme.onSurfaceVariant.withValues(alpha: 0.42),
                    height: 1.38,
                  ),
                  child: Text(tr, textAlign: textAlign),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildLandscapeSplitLayout(
    BuildContext context,
    MusicTrack track,
    Size size,
  ) {
    final compactHeight = size.height < 620;
    final coverSize = math.min(
      270.0,
      math.max(130.0, size.height - (Platform.isWindows ? 405.0 : 355.0)),
    );

    return Row(
      children: [
        Expanded(
          flex: 5,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    _buildCoverWidget(track, coverSize),
                    SizedBox(height: compactHeight ? 14 : 22),
                    _buildTrackInfoRow(context, track),
                    SizedBox(height: compactHeight ? 4 : 10),
                    _buildPlaybackBar(
                      context,
                      showVolume: Platform.isWindows && !compactHeight,
                      compact: compactHeight,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        const SizedBox(width: 28),
        Expanded(
          flex: 6,
          child: _buildLyricsPanel(context, alignLeft: true),
        ),
      ],
    );
  }

  /// Dedicated Tablet Portrait layout: compact cover + metadata on top,
  /// generous centered bilingual lyrics in the middle, controls anchored below.
  Widget _buildTabletPortraitLayout(BuildContext context, MusicTrack track) {
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 640),
        child: Column(
          children: [
            Row(
              children: [
                _buildCoverWidget(track, 96, enableSwipeSkip: true),
                const SizedBox(width: 18),
                Expanded(child: _buildTrackInfoRow(context, track)),
              ],
            ),
            const SizedBox(height: 14),
            Expanded(
              child: _buildLyricsPanel(context, alignLeft: false),
            ),
            const SizedBox(height: 10),
            _buildPlaybackBar(context, showVolume: false, compact: false),
          ],
        ),
      ),
    );
  }

  Widget _buildPhonePortraitLayout(
    BuildContext context,
    MusicTrack track,
    Size size,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final coverSize = math.min(264.0, math.max(180.0, size.width - 104));
    final previewLines = widget.music.currentLyricLines;

    return Column(
      children: [
        Expanded(
          child: AnimatedSwitcher(
            duration: AioMotion.fast,
            switchInCurve: const Interval(0.32, 1.0, curve: Curves.easeOutCubic),
            switchOutCurve: const Interval(0.68, 1.0, curve: Curves.easeInCubic),
            child: _showLyricsOnPhone
                ? GestureDetector(
                    key: const ValueKey('phone_lyrics'),
                    behavior: HitTestBehavior.translucent,
                    onTap: () => setState(() => _showLyricsOnPhone = false),
                    child: _buildLyricsPanel(context, alignLeft: false),
                  )
                : Column(
                    key: const ValueKey('phone_cover'),
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      _buildCoverWidget(
                        track,
                        coverSize,
                        enableSwipeSkip: true,
                        onTap: () {
                          setState(() => _showLyricsOnPhone = true);
                          WidgetsBinding.instance.addPostFrameCallback((_) {
                            if (mounted) _scrollToActiveLine(jump: true);
                          });
                        },
                      ),
                      const SizedBox(height: 22),
                      if (previewLines.isNotEmpty)
                        GestureDetector(
                          onTap: () {
                            setState(() => _showLyricsOnPhone = true);
                            WidgetsBinding.instance.addPostFrameCallback((_) {
                              if (mounted) _scrollToActiveLine(jump: true);
                            });
                          },
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 12),
                            child: Column(
                              children: [
                                Text(
                                  previewLines.first,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w500,
                                    color: scheme.onSurface,
                                  ),
                                ),
                                if (previewLines.length > 1) ...[
                                  const SizedBox(height: 3),
                                  Text(
                                    previewLines[1],
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: scheme.primary,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
          ),
        ),
        const SizedBox(height: 12),
        _buildTrackInfoRow(context, track),
        const SizedBox(height: 8),
        _buildPlaybackBar(context, showVolume: false, compact: false),
      ],
    );
  }

  _PlayerLayoutMode _resolveLayoutMode(Size size) {
    final isLandscape = size.width > size.height;
    final shortest = size.shortestSide;
    if (isLandscape && size.width >= 640) {
      return _PlayerLayoutMode.landscapeSplit;
    }
    if (shortest >= 560) {
      return _PlayerLayoutMode.tabletPortrait;
    }
    return _PlayerLayoutMode.phonePortrait;
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([widget.music, widget.appState]),
      builder: (context, _) {
        final track = widget.music.currentTrack;
        if (track == null) {
          return Scaffold(
            appBar: AppBar(),
            body: const Center(child: Text('当前没有正在播放的曲目')),
          );
        }

        _ensureAmbientColor(track);

        final size = MediaQuery.sizeOf(context);
        final mode = _resolveLayoutMode(size);
        final theme = Theme.of(context);
        final scheme = theme.colorScheme;
        final sleepLabel = widget.music.sleepRemainingLabel;

        // Re-center lyrics automatically when rotating tablet/phone or resizing window
        if (_lastViewportSize != size) {
          _lastViewportSize = size;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _scrollToActiveLine(jump: true);
          });
        }

        final bgColors = CoverAmbientColor.buildBackdropGradient(
          seed: _ambientSeedColor,
          baseSurface: theme.scaffoldBackgroundColor,
          brightness: theme.brightness,
        );

        return StableSystemInsetsScope(
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 450),
            curve: Curves.easeOutCubic,
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: bgColors,
              ),
            ),
            child: Scaffold(
              backgroundColor: Colors.transparent,
              appBar: AppBar(
                backgroundColor: Colors.transparent,
                elevation: 0,
                scrolledUnderElevation: 0,
                leading: IconButton(
                  tooltip: '收起播放器',
                  icon: const Icon(Icons.keyboard_arrow_down_rounded, size: 28),
                  onPressed: () => Navigator.pop(context),
                ),
                actions: [
                  if (mode == _PlayerLayoutMode.phonePortrait)
                    TextButton(
                      onPressed: () {
                        setState(() => _showLyricsOnPhone = !_showLyricsOnPhone);
                        if (_showLyricsOnPhone) {
                          WidgetsBinding.instance.addPostFrameCallback((_) {
                            if (mounted) _scrollToActiveLine(jump: true);
                          });
                        }
                      },
                      child: Text(_showLyricsOnPhone ? '封面' : '歌词'),
                    ),
                  if (sleepLabel != null)
                    Padding(
                      padding: const EdgeInsets.only(right: 4),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(14),
                        onTap: _showSleepTimer,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 9,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: scheme.primary.withValues(alpha: 0.16),
                            borderRadius: BorderRadius.circular(14),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.timer_outlined,
                                size: 14,
                                color: scheme.primary,
                              ),
                              const SizedBox(width: 4),
                              Text(
                                sleepLabel,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                  color: scheme.primary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    )
                  else
                    IconButton(
                      tooltip: '定时关闭',
                      icon: const Icon(Icons.timer_outlined),
                      onPressed: _showSleepTimer,
                    ),
                  const SizedBox(width: 8),
                ],
              ),
              body: SafeArea(
                child: Padding(
                  padding: EdgeInsets.fromLTRB(
                    mode == _PlayerLayoutMode.phonePortrait ? 24 : 28,
                    6,
                    mode == _PlayerLayoutMode.phonePortrait ? 24 : 28,
                    20,
                  ),
                  child: switch (mode) {
                    _PlayerLayoutMode.landscapeSplit =>
                      _buildLandscapeSplitLayout(context, track, size),
                    _PlayerLayoutMode.tabletPortrait =>
                      _buildTabletPortraitLayout(context, track),
                    _PlayerLayoutMode.phonePortrait =>
                      _buildPhonePortraitLayout(context, track, size),
                  },
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

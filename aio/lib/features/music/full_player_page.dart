import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/theme/aio_theme.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/core/widgets/async_cover.dart';
import 'package:aio/core/widgets/stable_safe_area.dart';
import 'package:aio/features/music/music_controller.dart';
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

  @override
  void initState() {
    super.initState();
    widget.music.addListener(_onMusicTick);
    if (Platform.isWindows) {
      HardwareKeyboard.instance.addHandler(_onDesktopKey);
    }
    _syncLineKeys();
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
    if (key == LogicalKeyboardKey.space) {
      widget.music.togglePlayPause();
      return true;
    } else if (ctrl && key == LogicalKeyboardKey.arrowRight) {
      widget.music.next();
      return true;
    } else if (ctrl && key == LogicalKeyboardKey.arrowLeft) {
      widget.music.previous();
      return true;
    }
    return false;
  }

  void _syncLineKeys() {
    final trackId = widget.music.currentTrack?.id;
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
    if (itemBox == null || viewportBox == null || !itemBox.attached || !viewportBox.attached) {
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
    final mins = d.inMinutes.remainder(60).toString().padLeft(2, '0');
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

  Future<void> _showAddToPlaylist(MusicTrack track) async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => ListenableBuilder(
        listenable: widget.appState,
        builder: (_, _) {
          final pls = widget.appState.playlists;
          return SafeArea(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const ListTile(
                  title: Text('添加到歌单', style: TextStyle(fontWeight: FontWeight.w600)),
                ),
                if (pls.isEmpty)
                  const Padding(
                    padding: EdgeInsets.all(20),
                    child: Text('暂无自定义歌单，可在音乐页「歌单」中新建'),
                  )
                else
                  ...pls.map(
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
                            '已加入「${pl.name}」',
                            tone: AioToastTone.success,
                          );
                        }
                      },
                    ),
                  ),
                const SizedBox(height: 12),
              ],
            ),
          );
        },
      ),
    );
  }

  Future<void> _showSleepTimer() async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ListTile(
              title: Text('定时关闭', style: TextStyle(fontWeight: FontWeight.w600)),
            ),
            for (final mins in [0, 15, 30, 45, 60])
              ListTile(
                title: Text(mins == 0 ? '关闭定时' : '$mins 分钟后暂停'),
                onTap: () {
                  widget.music.setSleepTimer(
                    mins == 0 ? null : Duration(minutes: mins),
                  );
                  Navigator.pop(ctx);
                },
              ),
          ],
        ),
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
        initialChildSize: 0.55,
        maxChildSize: 0.85,
        builder: (_, scrollCtrl) => ListenableBuilder(
          listenable: widget.music,
          builder: (_, _) {
            final q = widget.music.queue;
            return Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                  child: Row(
                    children: [
                      Text(
                        '播放队列 (${q.length})',
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
                const Divider(),
                Expanded(
                  child: ListView.builder(
                    controller: scrollCtrl,
                    itemCount: q.length,
                    itemBuilder: (_, i) {
                      final t = q[i];
                      final active = i == widget.music.currentIndex;
                      return ListTile(
                        dense: true,
                        leading: active
                            ? Icon(
                                Icons.graphic_eq_rounded,
                                color: Theme.of(context).colorScheme.primary,
                              )
                            : Text(
                                '${i + 1}',
                                style: TextStyle(
                                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                                ),
                              ),
                        title: Text(
                          t.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                            color: active
                                ? Theme.of(context).colorScheme.primary
                                : null,
                          ),
                        ),
                        subtitle: Text(
                          t.artist,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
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

  Widget _buildCoverWidget(MusicTrack track, double size, {VoidCallback? onTap}) {
    final radius = math.max(14.0, size * 0.085);
    return GestureDetector(
      onTap: onTap,
      child: Hero(
        tag: 'aio_music_cover_${track.id}',
        child: Container(
          width: size,
          height: size,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(radius),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.16),
                blurRadius: 24,
                offset: const Offset(0, 12),
              ),
            ],
          ),
          child: AsyncCover(
            cacheKey: 'trk_${track.id}_${track.modifiedMs}',
            initialBytes: widget.appState
                .peekCover('trk_${track.id}_${track.modifiedMs}'),
            loader: () => widget.appState.loadTrackCover(track),
            fallbackLabel: track.album,
            fallbackIcon: Icons.album_rounded,
            borderRadius: BorderRadius.circular(radius),
          ),
        ),
      ),
    );
  }

  Widget _buildTrackInfoRow(BuildContext context, MusicTrack track) {
    final scheme = Theme.of(context).colorScheme;
    final isFav = widget.appState.isFavoriteTrack(track.id);
    return Row(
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
                '${track.artist} · ${track.album}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13.5,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
        IconButton(
          icon: Icon(
            isFav ? Icons.favorite_rounded : Icons.favorite_border_rounded,
            color: isFav ? Colors.redAccent : scheme.onSurfaceVariant,
          ),
          onPressed: () => widget.appState.toggleFavoriteTrack(track.id),
        ),
        IconButton(
          tooltip: '加入歌单',
          icon: const Icon(Icons.playlist_add_rounded),
          onPressed: () => _showAddToPlaylist(track),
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
    final posMs = widget.music.position.inMilliseconds.toDouble().clamp(
          0.0,
          durMs > 0 ? durMs : 1.0,
        );

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Slider(
          value: posMs,
          min: 0,
          max: durMs > 0 ? durMs : 1.0,
          onChanged: (v) {
            _pauseAutoScrollUntil = null;
            widget.music.seek(Duration(milliseconds: v.toInt()));
          },
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                _fmt(widget.music.position),
                style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
              ),
              Text(
                _fmt(widget.music.duration),
                style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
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
              onPressed: widget.music.cyclePlayMode,
            ),
            IconButton(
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
          const SizedBox(height: 12),
          Row(
            children: [
              Icon(Icons.volume_down_rounded,
                  size: 18, color: scheme.onSurfaceVariant),
              Expanded(
                child: Slider(
                  value: widget.music.volume,
                  onChanged: widget.music.setVolume,
                ),
              ),
              Icon(Icons.volume_up_rounded,
                  size: 18, color: scheme.onSurfaceVariant),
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
    final translations = subLines.length > 1 ? subLines.sublist(1) : const <String>[];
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
      math.max(130.0, size.height - (Platform.isWindows ? 390.0 : 340.0)),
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
                    SizedBox(height: compactHeight ? 14 : 24),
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
                _buildCoverWidget(track, 96),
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
    final coverSize = math.min(260.0, math.max(180.0, size.width - 108));
    final previewLines = widget.music.currentLyricLines;

    return Column(
      children: [
        if (_showLyricsOnPhone)
          Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTap: () => setState(() => _showLyricsOnPhone = false),
              child: _buildLyricsPanel(context, alignLeft: false),
            ),
          )
        else
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                _buildCoverWidget(
                  track,
                  coverSize,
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

        final size = MediaQuery.sizeOf(context);
        final mode = _resolveLayoutMode(size);

        // Re-center lyrics automatically when rotating tablet/phone or resizing window
        if (_lastViewportSize != size) {
          _lastViewportSize = size;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _scrollToActiveLine(jump: true);
          });
        }

        return StableSystemInsetsScope(
          child: Scaffold(
            appBar: AppBar(
            leading: IconButton(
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
              IconButton(
                tooltip: '定时关闭',
                icon: Icon(
                  Icons.timer_outlined,
                  color: widget.music.sleepEndsAt != null
                      ? Theme.of(context).colorScheme.primary
                      : null,
                ),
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
        );
      },
    );
  }
}

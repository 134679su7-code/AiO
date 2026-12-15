import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show lerpDouble;

import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/theme/aio_theme.dart';
import 'package:aio/core/theme/window_chrome.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/core/widgets/async_cover.dart';
import 'package:aio/core/widgets/stable_safe_area.dart';
import 'package:aio/features/music/audio_spectrum_visualizer.dart';
import 'package:aio/features/music/cover_ambient_color.dart';
import 'package:aio/features/music/floating_lyrics_service.dart';
import 'package:aio/features/music/music_controller.dart';
import 'package:aio/features/music/music_playlist_dialogs.dart';
import 'package:aio/src/rust/api/models.dart';

enum _PlayerLayoutMode { landscapeSplit, tabletPortrait, phonePortrait }

class FullPlayerPage extends StatefulWidget {
  static final ValueNotifier<int> openCountNotifier = ValueNotifier<int>(0);
  static bool get isOpen => openCountNotifier.value > 0;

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

  // Cover ambient tint
  String? _ambientCoverKey;
  Color? _ambientSeedColor;
  Color _activeFadeTopColor = const Color(0xFF0F1013);
  Color _activeFadeBottomColor = const Color(0xFF0F1013);

  @override
  void initState() {
    super.initState();
    FullPlayerPage.openCountNotifier.value =
        FullPlayerPage.openCountNotifier.value + 1;
    widget.music.lyricRevision.addListener(_onLyricRevisionChanged);
    widget.music.addListener(_onTrackMetaChanged);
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
    FullPlayerPage.openCountNotifier.value =
        math.max(0, FullPlayerPage.openCountNotifier.value - 1);
    if (Platform.isWindows) {
      HardwareKeyboard.instance.removeHandler(_onDesktopKey);
    }
    widget.music.lyricRevision.removeListener(_onLyricRevisionChanged);
    widget.music.removeListener(_onTrackMetaChanged);
    WindowChrome.popScope(this);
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
    if (ctrl) return false;
    if (key == LogicalKeyboardKey.escape) {
      Navigator.of(context).maybePop();
      return true;
    } else if (key == LogicalKeyboardKey.space) {
      widget.music.togglePlayPause();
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

  void _onTrackMetaChanged() {
    _ensureAmbientColor(widget.music.currentTrack);
  }

  void _onLyricRevisionChanged() {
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

  /// Measures exact static RenderBox geometry of the active lyric block inside the
  /// lyrics viewport. Because active/inactive transitions use GPU-only Transform.scale
  /// and Opacity (zero font-size reflow), every line's center Y is 100% invariant and
  /// glides smoothly to dead-center.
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
    } else if ((target - _lyricScroll.offset).abs() > 1.0) {
      _lyricScroll.animateTo(
        target,
        duration: const Duration(milliseconds: 520),
        curve: Curves.easeOutQuart,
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

  Future<void> _showPlayerSettingsSheet(MusicTrack track) async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => ListenableBuilder(
        listenable: Listenable.merge([widget.appState, widget.music]),
        builder: (_, _) {
          final scheme = Theme.of(ctx).colorScheme;
          final d = widget.appState.device;
          final offsetMs = widget.appState.lyricOffsetMs(track.id);
          final offsetText = offsetMs == 0
              ? '0.0s'
              : '${offsetMs > 0 ? '+' : ''}${(offsetMs / 1000.0).toStringAsFixed(1)}s';
          final sleepLabel = widget.music.sleepRemainingLabel;

          return SafeArea(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 18),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    '播放器设置',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 14),

                  // 1. Lyric offset fine adjustment (±0.1s step)
                  Row(
                    children: [
                      const Icon(Icons.subtitles_outlined, size: 19),
                      const SizedBox(width: 10),
                      const Text(
                        '歌词时间微调',
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      const Spacer(),
                      if (offsetMs != 0)
                        TextButton(
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                          ),
                          onPressed: () async {
                            await widget.appState.setLyricOffsetMs(track.id, 0);
                            widget.music.refreshLyricOffset();
                          },
                          child: const Text('重置', style: TextStyle(fontSize: 12)),
                        ),
                      OutlinedButton(
                        style: OutlinedButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          minimumSize: const Size(52, 32),
                        ),
                        onPressed: () async {
                          await widget.appState
                              .setLyricOffsetMs(track.id, offsetMs - 100);
                          widget.music.refreshLyricOffset();
                        },
                        child: const Text('-0.1s', style: TextStyle(fontSize: 12)),
                      ),
                      SizedBox(
                        width: 54,
                        child: Text(
                          offsetText,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: offsetMs != 0
                                ? scheme.primary
                                : scheme.onSurface,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                      OutlinedButton(
                        style: OutlinedButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          minimumSize: const Size(52, 32),
                        ),
                        onPressed: () async {
                          await widget.appState
                              .setLyricOffsetMs(track.id, offsetMs + 100);
                          widget.music.refreshLyricOffset();
                        },
                        child: const Text('+0.1s', style: TextStyle(fontSize: 12)),
                      ),
                    ],
                  ),

                  const SizedBox(height: 12),
                  const Divider(height: 1),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    secondary: const Icon(Icons.equalizer_rounded, size: 20),
                    title: const Text(
                      '动态波形',
                      style: TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
                    ),
                    value: widget.appState.global.musicSpectrumEnabled,
                    onChanged: (v) async {
                      await widget.appState.updateGlobal(
                        widget.appState.global.copyWith(musicSpectrumEnabled: v),
                      );
                      if (v) {
                        widget.music.ensureSpectrumLoaded();
                      }
                    },
                  ),
                  const Divider(height: 1),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    secondary: const Icon(Icons.picture_in_picture_alt_outlined,
                        size: 20),
                    title: Text(
                      FloatingLyricsService.featureLabel,
                      style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    value: d.floatingLyricsEnabled,
                    onChanged: (v) =>
                        FloatingLyricsService.instance.toggleEnabled(ctx, v),
                  ),
                  if (d.floatingLyricsEnabled)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          FilterChip(
                            avatar: Icon(
                              d.floatingLyricsLocked
                                  ? Icons.lock_rounded
                                  : Icons.lock_open_rounded,
                              size: 15,
                            ),
                            label: Text(
                              d.floatingLyricsLocked ? '已锁定穿透' : '锁定穿透',
                              style: const TextStyle(fontSize: 12),
                            ),
                            selected: d.floatingLyricsLocked,
                            onSelected: (v) {
                              FloatingLyricsService.instance.setLocked(v);
                              AioToast.show(
                                context,
                                v
                                    ? (Platform.isWindows
                                        ? '已锁定桌面歌词（可从托盘或此处解锁）'
                                        : '已锁定悬浮歌词（可从此处或设置解锁）')
                                    : '已解锁${FloatingLyricsService.featureLabel}',
                              );
                            },
                          ),
                          for (final entry in const [
                            (true, '双行'),
                            (false, '单行'),
                          ])
                            ChoiceChip(
                              label: Text(
                                entry.$2,
                                style: const TextStyle(fontSize: 12),
                              ),
                              selected: d.floatingLyricsDualLine == entry.$1,
                              onSelected: (_) => FloatingLyricsService.instance
                                  .setDualLine(entry.$1),
                            ),
                          for (final entry in const [
                            (0, '小'),
                            (1, '中'),
                            (2, '大'),
                          ])
                            ChoiceChip(
                              label: Text(
                                entry.$2,
                                style: const TextStyle(fontSize: 12),
                              ),
                              selected: d.floatingLyricsSize == entry.$1,
                              onSelected: (_) => FloatingLyricsService.instance
                                  .setSizeLevel(entry.$1),
                            ),
                          ActionChip(
                            avatar: const Icon(Icons.my_location_rounded,
                                size: 15),
                            label: const Text(
                              '复位',
                              style: TextStyle(fontSize: 12),
                            ),
                            onPressed: () {
                              FloatingLyricsService.instance.resetPosition();
                              AioToast.show(context, '已复位歌词位置');
                            },
                          ),
                        ],
                      ),
                    ),
                  const Divider(height: 1),
                  const SizedBox(height: 12),

                  // 2. Sleep timer quick chips
                  Row(
                    children: [
                      const Icon(Icons.timer_outlined, size: 19),
                      const SizedBox(width: 10),
                      const Text(
                        '定时关闭',
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      const Spacer(),
                      if (sleepLabel != null)
                        Text(
                          sleepLabel,
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: scheme.primary,
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      ChoiceChip(
                        label: const Text('关闭'),
                        selected: !widget.music.hasSleepTimer,
                        onSelected: (_) => widget.music.setSleepTimer(null),
                      ),
                      ChoiceChip(
                        label: const Text('播完本曲'),
                        selected: widget.music.stopAfterCurrentTrack,
                        onSelected: (_) {
                          widget.music.setStopAfterCurrentTrack(true);
                          AioToast.show(context, '将在播完本曲后自动暂停');
                        },
                      ),
                      for (final mins in [15, 30, 45, 60])
                        ChoiceChip(
                          label: Text('$mins 分'),
                          selected: false,
                          onSelected: (_) {
                            widget.music.setSleepTimer(Duration(minutes: mins));
                            AioToast.show(context, '已设定 $mins 分钟后暂停播放');
                          },
                        ),
                    ],
                  ),

                  const SizedBox(height: 14),
                  const Divider(height: 1),

                  // 3. Track metadata & file reveal
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    leading: const Icon(Icons.info_outline_rounded, size: 20),
                    title: const Text('音频规格与详情'),
                    subtitle: Text(
                      MusicDisplayMeta.detailedQualityPill(track),
                      style: TextStyle(
                        fontSize: 12,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    trailing: const Icon(Icons.chevron_right_rounded, size: 18),
                    onTap: () {
                      Navigator.pop(ctx);
                      MusicPlaylistDialogs.showAudioInfoSheet(
                        context,
                        track,
                        hasLoadedLyrics: widget.music.lyrics.isNotEmpty,
                      );
                    },
                  ),
                  if (Platform.isWindows)
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      leading: const Icon(Icons.folder_open_outlined, size: 20),
                      title: const Text('在资源管理器中显示'),
                      onTap: () async {
                        Navigator.pop(ctx);
                        await widget.appState.revealInExplorer(track.absPath);
                      },
                    ),
                ],
              ),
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
    final radius = math.max(16.0, size * 0.068);
    final cover = RepaintBoundary(
      child: Hero(
        tag: 'aio_music_cover_${track.id}',
        child: Container(
          width: size,
          height: size,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(radius),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.28),
                blurRadius: 32,
                offset: const Offset(0, 16),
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
        IconButton(
          tooltip: '播放器设置',
          icon: Icon(
            Icons.tune_rounded,
            color: (widget.appState.lyricOffsetMs(track.id) != 0 ||
                    widget.music.hasSleepTimer)
                ? scheme.primary
                : scheme.onSurfaceVariant,
          ),
          onPressed: () => _showPlayerSettingsSheet(track),
        ),
      ],
    );
  }

  /// Isolated progress bar + transport controls (zero volume slider clutter).
  Widget _buildPlaybackBar(BuildContext context, {bool compact = false}) {
    final scheme = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: widget.music,
      builder: (context, _) {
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
                thumbShape:
                    const RoundSliderThumbShape(enabledThumbRadius: 6.5),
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
            SizedBox(height: compact ? 8 : 14),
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
          ],
        );
      },
    );
  }

  /// Decoupled from 5-10Hz position ticks: rebuilds ONLY when lyricRevision fires!
  Widget _buildLyricsPanel(BuildContext context, {bool alignLeft = false}) {
    return ListenableBuilder(
      listenable: widget.music.lyricRevision,
      builder: (context, _) {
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

        return LayoutBuilder(
          builder: (ctx, constraints) {
            final padY = math.max(80.0, constraints.maxHeight * 0.44);
            return NotificationListener<ScrollNotification>(
              onNotification: (notification) {
                if (notification is ScrollStartNotification &&
                    notification.dragDetails != null) {
                  _pauseAutoScrollUntil =
                      DateTime.now().add(const Duration(seconds: 3));
                }
                return false;
              },
              child: RepaintBoundary(
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    ScrollConfiguration(
                      behavior: ScrollConfiguration.of(context).copyWith(
                        scrollbars: false,
                      ),
                      child: SingleChildScrollView(
                        key: _lyricViewportKey,
                        controller: _lyricScroll,
                        physics: const BouncingScrollPhysics(
                          parent: AlwaysScrollableScrollPhysics(),
                        ),
                        padding:
                            EdgeInsets.symmetric(vertical: padY, horizontal: 16),
                        child: Column(
                          crossAxisAlignment: alignLeft
                              ? CrossAxisAlignment.start
                              : CrossAxisAlignment.stretch,
                          children: [
                            for (var i = 0; i < lines.length; i++)
                              Builder(
                                builder: (_) {
                                  final startMs = lines[i].timeMs.toInt();
                                  final nextStartMs = (i + 1 < lines.length)
                                      ? lines[i + 1].timeMs.toInt()
                                      : widget.music.duration.inMilliseconds;
                                  final lineDurMs = (nextStartMs > startMs
                                          ? nextStartMs - startMs
                                          : 4500)
                                      .clamp(650, 12000);
                                  return _LyricLineBlock(
                                    key: _lineKeys[i],
                                    line: lines[i],
                                    music: widget.music,
                                    startMs: startMs,
                                    durationMs: lineDurMs,
                                    isActive: i == active,
                                    alignLeft: alignLeft,
                                    onTap: () {
                                      _pauseAutoScrollUntil = null;
                                      widget.music.seek(
                                        Duration(milliseconds: startMs),
                                      );
                                      WidgetsBinding.instance
                                          .addPostFrameCallback((_) {
                                        if (mounted) {
                                          _scrollToActiveLine(jump: false);
                                        }
                                      });
                                    },
                                  );
                                },
                              ),
                          ],
                        ),
                      ),
                    ),
                    // Zero-saveLayer top/bottom fade masks (eliminates heavy ShaderMask dstIn offscreen blit)
                    Positioned(
                      top: 0,
                      left: 0,
                      right: 0,
                      height: 44,
                      child: IgnorePointer(
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.topCenter,
                              end: Alignment.bottomCenter,
                              colors: [
                                _activeFadeTopColor,
                                _activeFadeTopColor.withValues(alpha: 0.0),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                    Positioned(
                      bottom: 0,
                      left: 0,
                      right: 0,
                      height: 44,
                      child: IgnorePointer(
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.bottomCenter,
                              end: Alignment.topCenter,
                              colors: [
                                _activeFadeBottomColor,
                                _activeFadeBottomColor.withValues(alpha: 0.0),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  /// Landscape Split (Windows Desktop & Tablet Landscape):
  /// Larger album cover positioned boldly higher; track info + controls anchored
  /// calmly near the bottom for a grounded, steady visual weight.
  Widget _buildLandscapeSplitLayout(
    BuildContext context,
    MusicTrack track,
    Size size,
  ) {
    return Row(
      children: [
        Expanded(
          flex: 5,
          child: LayoutBuilder(
            builder: (ctx, col) {
              final availH = col.maxHeight;
              final availW = col.maxWidth;
              final compactHeight = availH < 480;
              // Reserve space for track info + slider + controls (~215px normal, ~185px compact)
              final controlsReserve = compactHeight ? 195.0 : 235.0;
              final maxCoverByH = math.max(150.0, availH - controlsReserve - 24.0);
              final maxCoverByW = math.min(390.0, availW * 0.88);
              final coverSize = math.min(maxCoverByH, maxCoverByW).clamp(150.0, 380.0);
              final panelMaxW = math.min(availW, math.max(coverSize + 12, 360.0));

              return Center(
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: panelMaxW),
                  child: Column(
                    children: [
                      const SizedBox(height: 6),
                      _buildCoverWidget(track, coverSize),
                      const Spacer(),
                      _buildTrackInfoRow(context, track),
                      SizedBox(height: compactHeight ? 6 : 12),
                      _buildPlaybackBar(context, compact: compactHeight),
                      SizedBox(height: compactHeight ? 4 : 10),
                    ],
                  ),
                ),
              );
            },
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
                _buildCoverWidget(track, 102, enableSwipeSkip: true),
                const SizedBox(width: 18),
                Expanded(child: _buildTrackInfoRow(context, track)),
              ],
            ),
            const SizedBox(height: 14),
            Expanded(
              child: _buildLyricsPanel(context, alignLeft: false),
            ),
            const SizedBox(height: 10),
            _buildPlaybackBar(context, compact: false),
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
                : LayoutBuilder(
                    key: const ValueKey('phone_cover'),
                    builder: (ctx, box) {
                      final coverSize = math
                          .min(316.0, math.min(size.width - 68, box.maxHeight * 0.72))
                          .clamp(180.0, 316.0);
                      return Column(
                        children: [
                          const Spacer(flex: 1),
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
                          ListenableBuilder(
                            listenable: widget.music.lyricRevision,
                            builder: (_, _) {
                              final previewLines = widget.music.currentLyricLines;
                              if (previewLines.isEmpty) {
                                return const SizedBox.shrink();
                              }
                              return GestureDetector(
                                onTap: () {
                                  setState(() => _showLyricsOnPhone = true);
                                  WidgetsBinding.instance.addPostFrameCallback((_) {
                                    if (mounted) _scrollToActiveLine(jump: true);
                                  });
                                },
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: 10),
                                  child: Column(
                                    children: [
                                      Text(
                                        previewLines.first,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        textAlign: TextAlign.center,
                                        style: TextStyle(
                                          fontFamily: Platform.isWindows
                                              ? 'Microsoft YaHei UI'
                                              : null,
                                          fontFamilyFallback: AioTheme.cjkFallback,
                                          fontSize: 14,
                                          fontWeight: FontWeight.w700,
                                          color: scheme.onSurface,
                                        ),
                                      ),
                                      if (previewLines.length > 1) ...[
                                        const SizedBox(height: 4),
                                        Text(
                                          previewLines[1],
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          textAlign: TextAlign.center,
                                          style: TextStyle(
                                            fontFamily: Platform.isWindows
                                                ? 'Microsoft YaHei UI'
                                                : null,
                                            fontFamilyFallback: AioTheme.cjkFallback,
                                            fontSize: 12.5,
                                            fontWeight: FontWeight.w400,
                                            color: scheme.primary,
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                              );
                            },
                          ),
                          const Spacer(flex: 2),
                        ],
                      );
                    },
                  ),
          ),
        ),
        const SizedBox(height: 8),
        _buildTrackInfoRow(context, track),
        const SizedBox(height: 8),
        _buildPlaybackBar(context, compact: false),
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
      listenable: Listenable.merge([widget.appState, widget.music.metaRevision]),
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
        _activeFadeTopColor = bgColors.first;
        _activeFadeBottomColor = bgColors.last;

        final isDark = theme.brightness == Brightness.dark;
        final spectrumEnabled = widget.appState.global.musicSpectrumEnabled;

        // Seamlessly adapt Windows 11 DWM title bar & border (and Android status bar)
        // via route-scoped ownership so background shell rebuilds can NEVER revert it!
        WindowChrome.syncScoped(
          this,
          isDark: isDark,
          bg: bgColors.first,
          text: scheme.onSurface,
          border: bgColors.first,
        );

        return PopScope(
          canPop: true,
          onPopInvokedWithResult: (didPop, _) {
            if (didPop) {
              WindowChrome.popScope(this);
            }
          },
          child: StableSystemInsetsScope(
            child: Stack(
              fit: StackFit.expand,
              children: [
                // Static full-screen ambient gradient cached in its own RepaintBoundary
                RepaintBoundary(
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
                  ),
                ),
                if (spectrumEnabled)
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    child: AudioSpectrumVisualizer(
                      music: widget.music,
                      rainbow: true,
                      height: mode == _PlayerLayoutMode.phonePortrait
                          ? 78
                          : 110,
                      barPitch: mode == _PlayerLayoutMode.phonePortrait
                          ? 7.2
                          : 8.4,
                      barFillRatio: 0.60,
                      maxOpacity: isDark ? 0.80 : 0.65,
                      minBarHeight: 3.0,
                      horizontalPadding: 10,
                      isDark: isDark,
                    ),
                  ),
                Scaffold(
                backgroundColor: Colors.transparent,
                appBar: AppBar(
                  toolbarHeight: Platform.isWindows ? 42 : kToolbarHeight,
                  backgroundColor: Colors.transparent,
                  elevation: 0,
                  scrolledUnderElevation: 0,
                  leading: IconButton(
                    tooltip: '收起播放器',
                    icon: const Icon(Icons.keyboard_arrow_down_rounded, size: 28),
                    onPressed: () {
                      WindowChrome.popScope(this);
                      Navigator.pop(context);
                    },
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
                  ListenableBuilder(
                    listenable: widget.music.metaRevision,
                    builder: (_, _) {
                      final sleepLabel = widget.music.sleepRemainingLabel;
                      if (sleepLabel == null) return const SizedBox.shrink();
                      return Padding(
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
                      );
                    },
                  ),
                  const SizedBox(width: 8),
                ],
              ),
              body: SafeArea(
                child: Padding(
                  padding: EdgeInsets.fromLTRB(
                    mode == _PlayerLayoutMode.phonePortrait ? 24 : 28,
                    4,
                    mode == _PlayerLayoutMode.phonePortrait ? 24 : 28,
                    18,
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
          ],
        ),
      ),
    );
      },
    );
  }
}

/// Zero-reflow GPU-composited bilingual lyric line with 60/120fps progressive
/// karaoke character sweep on the active line (progress bar formed by the glyphs).
///
/// Inactive lines stay completely static with zero Tickers or CustomPainters.
/// Only the single active line runs a local RepaintBoundary-isolated Ticker while
/// playing, sweeping multi-line wrapped lyrics strictly in reading order.
class _LyricLineBlock extends StatefulWidget {
  final LrcLine line;
  final MusicController music;
  final int startMs;
  final int durationMs;
  final bool isActive;
  final bool alignLeft;
  final VoidCallback onTap;

  const _LyricLineBlock({
    super.key,
    required this.line,
    required this.music,
    required this.startMs,
    required this.durationMs,
    required this.isActive,
    required this.alignLeft,
    required this.onTap,
  });

  @override
  State<_LyricLineBlock> createState() => _LyricLineBlockState();
}

class _LyricLineBlockState extends State<_LyricLineBlock>
    with SingleTickerProviderStateMixin {
  static const int _minFrameUs = 15500; // VSync-aligned 60 FPS cap (zero jitter)

  Ticker? _ticker;
  Duration? _lastPaintElapsed;
  final ValueNotifier<double> _progress = ValueNotifier<double>(0.0);
  bool _listening = false;

  @override
  void initState() {
    super.initState();
    WindowChrome.isRenderActiveNotifier.addListener(_syncTicker);
    _syncActiveState();
  }

  @override
  void didUpdateWidget(covariant _LyricLineBlock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.music != widget.music && _listening) {
      _detachListeners(oldWidget.music);
    }
    if (oldWidget.isActive != widget.isActive ||
        oldWidget.startMs != widget.startMs ||
        oldWidget.durationMs != widget.durationMs ||
        oldWidget.music != widget.music) {
      _syncActiveState();
    }
  }

  @override
  void dispose() {
    WindowChrome.isRenderActiveNotifier.removeListener(_syncTicker);
    _detachListeners(widget.music);
    _ticker?.dispose();
    _progress.dispose();
    super.dispose();
  }

  void _attachListeners() {
    if (_listening) return;
    _listening = true;
    widget.music.isPlayingNotifier.addListener(_onMusicEvent);
    widget.music.seekRevision.addListener(_onMusicEvent);
    widget.music.lyricRevision.addListener(_onMusicEvent);
  }

  void _detachListeners(MusicController m) {
    if (!_listening) return;
    _listening = false;
    m.isPlayingNotifier.removeListener(_onMusicEvent);
    m.seekRevision.removeListener(_onMusicEvent);
    m.lyricRevision.removeListener(_onMusicEvent);
  }

  double _computeProgress() {
    if (widget.durationMs <= 0) return 0.0;
    final effMs =
        widget.music.interpolatedPositionMs + widget.music.currentLyricOffsetMs;
    return ((effMs - widget.startMs) / widget.durationMs).clamp(0.0, 1.0);
  }

  void _onMusicEvent() {
    if (!widget.isActive) return;
    _progress.value = _computeProgress();
    _syncTicker();
  }

  void _syncActiveState() {
    if (!widget.isActive) {
      _detachListeners(widget.music);
      _ticker?.stop();
      _lastPaintElapsed = null;
      if (_progress.value != 0.0) {
        _progress.value = 0.0;
      }
      return;
    }
    _attachListeners();
    _progress.value = _computeProgress();
    _syncTicker();
  }

  void _syncTicker() {
    final shouldRun = WindowChrome.isRenderActiveNotifier.value &&
        widget.isActive &&
        widget.music.isPlaying &&
        _progress.value < 0.999;
    if (shouldRun) {
      _ticker ??= createTicker(_onTick);
      if (!_ticker!.isActive) {
        _lastPaintElapsed = null;
        _ticker!.start();
      }
    } else {
      _ticker?.stop();
      _lastPaintElapsed = null;
    }
  }

  void _onTick(Duration elapsed) {
    if (!widget.isActive ||
        !widget.music.isPlaying ||
        !WindowChrome.isRenderActiveNotifier.value) {
      _ticker?.stop();
      _lastPaintElapsed = null;
      return;
    }
    if (_lastPaintElapsed != null &&
        (elapsed - _lastPaintElapsed!).inMicroseconds < _minFrameUs) {
      return;
    }
    _lastPaintElapsed = elapsed;
    final next = _computeProgress();
    if ((next - _progress.value).abs() > 0.0015 || next >= 1.0) {
      _progress.value = next;
    }
    if (next >= 0.999) {
      _ticker?.stop();
      _lastPaintElapsed = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final subLines = widget.line.text
        .split('\n')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    if (subLines.isEmpty) return const SizedBox.shrink();

    final primaryText = subLines.first;
    final translations =
        subLines.length > 1 ? subLines.sublist(1) : const <String>[];
    final textAlign = widget.alignLeft ? TextAlign.left : TextAlign.center;
    final fontFam = Platform.isWindows ? 'Microsoft YaHei UI' : null;

    final primaryStyle = TextStyle(
      fontFamily: fontFam,
      fontFamilyFallback: AioTheme.cjkFallback,
      fontSize: 19.5,
      fontWeight: FontWeight.w700,
      color: scheme.onSurface,
      height: 1.42,
    );
    final transBaseStyle = TextStyle(
      fontFamily: fontFam,
      fontFamilyFallback: AioTheme.cjkFallback,
      fontSize: 14.5,
      // Pure Regular (w400) avoids Windows DirectWrite synthetic w500 CJK fallback
      fontWeight: FontWeight.w400,
      color: scheme.onSurfaceVariant.withValues(alpha: 0.42),
      height: 1.4,
    );

    final primaryHighlight =
        isDark ? const Color(0xFF4ABCFF) : scheme.primary;
    final transHighlight =
        isDark ? const Color(0xFF7AD2FF) : scheme.primary;
    final transActiveBase = scheme.onSurface.withValues(alpha: 0.62);

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.symmetric(vertical: 5),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: widget.onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 10),
          child: TweenAnimationBuilder<double>(
            tween: Tween<double>(end: widget.isActive ? 1.0 : 0.0),
            duration: const Duration(milliseconds: 360),
            curve: Curves.easeOutCubic,
            builder: (context, t, _) {
              final scale = lerpDouble(0.89, 1.0, t)!;
              final primaryOpacity = lerpDouble(0.38, 1.0, t)!;

              return Transform.scale(
                scale: scale,
                alignment:
                    widget.alignLeft ? Alignment.centerLeft : Alignment.center,
                child: Column(
                  crossAxisAlignment: widget.alignLeft
                      ? CrossAxisAlignment.start
                      : CrossAxisAlignment.center,
                  children: [
                    if (widget.isActive)
                      RepaintBoundary(
                        child: _KaraokeWrappedText(
                          text: primaryText,
                          style: primaryStyle,
                          textAlign: textAlign,
                          baseColor: scheme.onSurface,
                          highlightColor: primaryHighlight,
                          progressListenable: _progress,
                        ),
                      )
                    else
                      Opacity(
                        opacity: primaryOpacity,
                        child: Text(
                          primaryText,
                          textAlign: textAlign,
                          style: primaryStyle,
                        ),
                      ),
                    for (final tr in translations) ...[
                      const SizedBox(height: 5),
                      if (widget.isActive)
                        RepaintBoundary(
                          child: _KaraokeWrappedText(
                            text: tr,
                            style: transBaseStyle.copyWith(
                              color: transActiveBase,
                            ),
                            textAlign: textAlign,
                            baseColor: transActiveBase,
                            highlightColor: transHighlight,
                            progressListenable: _progress,
                          ),
                        )
                      else
                        Text(
                          tr,
                          textAlign: textAlign,
                          style: transBaseStyle,
                        ),
                    ],
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

/// Pixel-exact reading-order multi-line karaoke sweep text renderer.
/// Caches & properly disposes [TextPainter] paragraphs so 60/120fps sweep ticks
/// and parent scale transitions allocate ZERO text layouts or native paragraphs.
class _KaraokeWrappedText extends StatefulWidget {
  final String text;
  final TextStyle style;
  final TextAlign textAlign;
  final Color baseColor;
  final Color highlightColor;
  final ValueNotifier<double> progressListenable;

  const _KaraokeWrappedText({
    required this.text,
    required this.style,
    required this.textAlign,
    required this.baseColor,
    required this.highlightColor,
    required this.progressListenable,
  });

  @override
  State<_KaraokeWrappedText> createState() => _KaraokeWrappedTextState();
}

class _KaraokeWrappedTextState extends State<_KaraokeWrappedText> {
  TextPainter? _basePainter;
  TextPainter? _hiPainter;
  String? _cacheSig;

  void _ensurePainters({
    required double maxW,
    required TextScaler textScaler,
    required TextDirection dir,
  }) {
    final sig =
        '${widget.text}|${widget.style.fontSize}|${widget.style.fontWeight}|'
        '${widget.textAlign}|${widget.baseColor.toARGB32()}|'
        '${widget.highlightColor.toARGB32()}|${maxW.toStringAsFixed(1)}|'
        '${textScaler.scale(16.0).toStringAsFixed(2)}|$dir';
    if (_cacheSig == sig && _basePainter != null && _hiPainter != null) return;
    _basePainter?.dispose();
    _hiPainter?.dispose();
    _cacheSig = sig;

    _basePainter = TextPainter(
      text: TextSpan(
        text: widget.text,
        style: widget.style.copyWith(color: widget.baseColor),
      ),
      textAlign: widget.textAlign,
      textDirection: dir,
      textScaler: textScaler,
    )..layout(minWidth: maxW, maxWidth: maxW);

    _hiPainter = TextPainter(
      text: TextSpan(
        text: widget.text,
        style: widget.style.copyWith(color: widget.highlightColor),
      ),
      textAlign: widget.textAlign,
      textDirection: dir,
      textScaler: textScaler,
    )..layout(minWidth: maxW, maxWidth: maxW);
  }

  @override
  void dispose() {
    _basePainter?.dispose();
    _hiPainter?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final textScaler = MediaQuery.textScalerOf(context);
    final dir = Directionality.of(context);

    return LayoutBuilder(
      builder: (context, constraints) {
        final maxW = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : MediaQuery.sizeOf(context).width;
        _ensurePainters(maxW: maxW, textScaler: textScaler, dir: dir);

        return SizedBox(
          width: maxW,
          height: _basePainter!.height,
          child: CustomPaint(
            painter: _KaraokeWrappedPainter(
              basePainter: _basePainter!,
              hiPainter: _hiPainter!,
              progress: widget.progressListenable,
            ),
            willChange: true,
          ),
        );
      },
    );
  }
}

class _KaraokeWrappedPainter extends CustomPainter {
  final TextPainter basePainter;
  final TextPainter hiPainter;
  final ValueNotifier<double> progress;

  _KaraokeWrappedPainter({
    required this.basePainter,
    required this.hiPainter,
    required this.progress,
  }) : super(repaint: progress);

  @override
  void paint(Canvas canvas, Size size) {
    basePainter.paint(canvas, Offset.zero);

    final p = progress.value.clamp(0.0, 1.0);
    if (p <= 0.002) return;

    final metrics = basePainter.computeLineMetrics();
    if (metrics.isEmpty) return;

    var totalW = 0.0;
    for (final m in metrics) {
      totalW += m.width;
    }
    if (totalW <= 0.5) return;

    var remainingW = totalW * p;
    for (final m in metrics) {
      if (remainingW <= 0.5) break;
      final clipW = remainingW.clamp(0.0, m.width);
      remainingW -= m.width;

      final lineTop = m.baseline - m.ascent;
      canvas.save();
      canvas.clipRect(
        Rect.fromLTWH(
          m.left - 1.0,
          lineTop - 4.0,
          clipW + 1.0,
          m.height + 8.0,
        ),
      );
      hiPainter.paint(canvas, Offset.zero);
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(covariant _KaraokeWrappedPainter oldDelegate) {
    return oldDelegate.basePainter != basePainter ||
        oldDelegate.hiPainter != hiPainter;
  }
}

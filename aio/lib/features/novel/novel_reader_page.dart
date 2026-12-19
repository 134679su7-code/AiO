import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/gestures.dart'
    show PointerDeviceKind, kPrimaryMouseButton, kSecondaryMouseButton;
import 'package:flutter/rendering.dart' show RenderSliver, SelectedContent;
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/theme/aio_theme.dart';
import 'package:aio/core/theme/window_chrome.dart';
import 'package:aio/core/utils/chapter_title_formatter.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/core/widgets/desktop_edge_turn_arrows.dart';
import 'package:aio/features/music/music_controller.dart';
import 'package:aio/features/music/reader_music_strip.dart';
import 'package:aio/features/novel/novel_detail_page.dart';
import 'package:aio/features/novel/novel_session_cache.dart';
import 'package:aio/features/novel/novel_toc_sheet.dart';
import 'package:aio/src/rust/api/media.dart' as rust;
import 'package:aio/src/rust/api/models.dart';

enum _FloatingPanel { main, settings, more }

class _PageItem {
  final int origBlockIndex;
  final String kind; // 'title' | 'heading' | 'text' | 'quote' | 'divider' | 'image'
  final String text;
  final String alt;
  final bool isFirstSlice;

  const _PageItem({
    required this.origBlockIndex,
    required this.kind,
    required this.text,
    this.alt = '',
    this.isFirstSlice = true,
  });
}

class _ReadingOrigin {
  final int chapterIndex;
  final double scrollRatio;
  final int spreadIdx;
  final String chapterTitle;

  const _ReadingOrigin({
    required this.chapterIndex,
    required this.scrollRatio,
    required this.spreadIdx,
    required this.chapterTitle,
  });
}

class NovelReaderPage extends StatefulWidget {
  final NovelItem novel;
  final AioAppState appState;
  final MusicController music;
  final int? initialChapterIndex;
  final double? initialScrollRatio;
  final String? initialHighlightText;
  final String? initialExtraGroupId;

  const NovelReaderPage({
    super.key,
    required this.novel,
    required this.appState,
    required this.music,
    this.initialChapterIndex,
    this.initialScrollRatio,
    this.initialHighlightText,
    this.initialExtraGroupId,
  });

  @override
  State<NovelReaderPage> createState() => _NovelReaderPageState();
}

class _NovelReaderPageState extends State<NovelReaderPage>
    with TickerProviderStateMixin {
  static const _volChannel = MethodChannel('com.aio.media.aio/volume_keys');

  ScrollController _scrollCtrl = ScrollController();
  final List<ScrollController> _retiredScrollCtrls = [];
  final FocusNode _focusNode = FocusNode();

  NovelTocResult? _toc;
  NovelChapterContent? _chapter;
  int _chapterIndex = 0;
  String? _activeExtraGroupId;
  bool _loading = true;
  String? _error;

  // HUD & Floating Card state
  bool _showHud = false;
  _FloatingPanel _panel = _FloatingPanel.main;
  bool _draggingProgress = false;
  double _dragProgressVal = 0.0;

  // Chapter transition lock
  bool _turningChapter = false;
  double? _pendingScrollRatio;
  int? _pendingBlockIndex;

  // Progress persistence & sync guard
  Timer? _saveDebounce;
  bool _localDirty = false;
  int _lastSeenRemoteUpdatedMs = 0;

  // Clock & native battery for top-only status bar
  Timer? _clockTimer;
  Timer? _batteryTimer;
  String _clockLabel = '';
  ({int level, bool charging})? _batteryInfo;

  // Cached chapter prefetch & inline images
  final Map<int, NovelChapterContent> _chapterCache = {};
  final Map<String, Uint8List?> _imageCache = {};
  final Set<String> _imageLoading = {};

  // Paginated layout engine (slide / cover / none / dual-column wide)
  PageController? _pageCtrl;
  List<List<_PageItem>> _pages = const [];
  String _layoutKey = '';
  int _currentSpreadIdx = 0;

  // Cover page-turn animation state
  late final AnimationController _coverAnimCtrl;
  double _coverDragPx = 0.0;
  double _coverAnimStartPx = 0.0;
  double _coverAnimEndPx = 0.0;
  int _coverPendingDelta = 0; // -1 = prev, +1 = next, 0 = cancel

  // SelectionArea + 9-grid / desktop mouse tap disambiguation
  String _selectedText = '';
  Offset? _tapDownPos;
  DateTime? _tapDownTime;
  PointerDeviceKind _tapDownKind = PointerDeviceKind.touch;
  int _tapDownButtons = 0;
  bool _hadSelectionOnDown = false;
  DateTime _suppressTapUntil = DateTime.fromMillisecondsSinceEpoch(0);

  // Search Preview Mode (protects original reading progress)
  bool _inSearchPreview = false;
  _ReadingOrigin? _originSnap;
  List<NovelSearchMatch> _previewHits = const [];
  int _previewHitIdx = 0;
  String _highlightQuery = '';
  Timer? _bookmarkHighlightTimer;

  // Auto-read (60fps scroll ticker / timed paged turn)
  bool _autoReading = false;
  bool _autoReadPaused = false;
  late final Ticker _autoScrollTicker;
  Duration _lastAutoTick = Duration.zero;
  Timer? _autoPageTimer;

  // Scroll mode seamless infinite bidirectional chapter stream
  int _streamGeneration = 0;
  int _anchorChapterIdx = 0;
  GlobalKey _centerSliverKey = GlobalKey();
  final List<NovelChapterContent> _beforeChapters = []; // [anchor-1, anchor-2, ...]
  final List<NovelChapterContent> _fromAnchorChapters = []; // [anchor, anchor+1, ...]
  final Map<int, GlobalKey> _chapterSliverKeys = {};
  final Map<int, double> _chapterMeasuredHeights = {};
  final Map<String, GlobalKey> _streamBlockKeys = {};
  bool _appendingNext = false;
  bool _prependingPrev = false;
  double _activeChapterProgress = 0.0;
  bool _positionReady = true;
  // Freezes reader MediaQuery padding during immersive exit slide-out so neither the
  // exiting reader nor the revealed home page shifts when Android restores system bars at t=0ms.
  EdgeInsets? _frozenMediaPadding;
  EdgeInsets? _frozenMediaViewPadding;

  void _beginExitImmersive() {
    if (_frozenMediaPadding == null && mounted) {
      final mq = MediaQuery.of(context);
      _frozenMediaPadding = mq.padding;
      _frozenMediaViewPadding = mq.viewPadding;
    }
    WindowChrome.popScope(this);
    WindowChrome.setImmersive(false);
  }

  void _exitReader() {
    _beginExitImmersive();
    if (mounted) {
      Navigator.of(context).pop();
    }
  }

  // --- Logical Extra Scope Helpers ---

  ResolvedNovelExtras _resolvedExtrasFor(NovelTocResult toc) =>
      resolveNovelExtras(
        toc.chapters,
        widget.appState.novelExtraGroupsFor(widget.novel.id),
      );

  String? _activeExtraGroupName() {
    final toc = _toc;
    if (toc == null || _activeExtraGroupId == null) return null;
    return _resolvedExtrasFor(toc).groupById(_activeExtraGroupId)?.group.name;
  }

  List<int> _scopeChapterIndices([NovelTocResult? overrideToc]) {
    final toc = overrideToc ?? _toc;
    if (toc == null || toc.chapters.isEmpty) return const [];
    final resolved = _resolvedExtrasFor(toc);
    if (_activeExtraGroupId != null) {
      final grp = resolved.groupById(_activeExtraGroupId);
      if (grp != null && grp.chapters.isNotEmpty) {
        return [for (final c in grp.chapters) c.index];
      }
    }
    if (resolved.mainChapters.isNotEmpty) {
      return [for (final c in resolved.mainChapters) c.index];
    }
    return [for (final c in toc.chapters) c.index];
  }

  int _posInScope(int rawIdx, [List<int>? scope]) {
    final list = scope ?? _scopeChapterIndices();
    return list.indexOf(rawIdx);
  }

  int? _nextScopeChapter(int rawIdx, [NovelTocResult? overrideToc]) {
    final list = _scopeChapterIndices(overrideToc);
    if (list.isEmpty) return null;
    final pos = list.indexOf(rawIdx);
    if (pos >= 0) {
      return pos + 1 < list.length ? list[pos + 1] : null;
    }
    for (final idx in list) {
      if (idx > rawIdx) return idx;
    }
    return null;
  }

  int? _prevScopeChapter(int rawIdx, [NovelTocResult? overrideToc]) {
    final list = _scopeChapterIndices(overrideToc);
    if (list.isEmpty) return null;
    final pos = list.indexOf(rawIdx);
    if (pos >= 0) {
      return pos > 0 ? list[pos - 1] : null;
    }
    for (var i = list.length - 1; i >= 0; i--) {
      if (list[i] < rawIdx) return list[i];
    }
    return null;
  }

  bool _isFirstInScope(int rawIdx) {
    final list = _scopeChapterIndices();
    return list.isEmpty || list.first == rawIdx;
  }

  bool _isLastInScope(int rawIdx) {
    final list = _scopeChapterIndices();
    return list.isEmpty || list.last == rawIdx;
  }

  NovelProgress? _currentScopeSavedProgress() {
    final gid = _activeExtraGroupId;
    if (gid != null) {
      return widget.appState.novelExtraProgressFor(widget.novel.id, gid);
    }
    return widget.appState.novelProgress[widget.novel.id];
  }

  Future<void> _switchScopeAndLoad(
    String? nextExtraGroupId,
    int chapterIndex, {
    double scrollRatio = 0.0,
  }) async {
    if (nextExtraGroupId != _activeExtraGroupId) {
      if (_localDirty && !_inSearchPreview) {
        _persistProgressNow();
      }
      _activeExtraGroupId = nextExtraGroupId;
      _lastSeenRemoteUpdatedMs = _currentScopeSavedProgress()?.updatedAtMs ?? 0;
    }
    await _loadChapter(chapterIndex, scrollRatio: scrollRatio);
  }

  @override
  void initState() {
    super.initState();
    _clockLabel = _formatNowClock();
    _clockTimer = Timer.periodic(const Duration(seconds: 20), (_) {
      final next = _formatNowClock();
      if (next != _clockLabel && mounted) {
        setState(() => _clockLabel = next);
      }
    });
    _refreshBattery();
    _batteryTimer =
        Timer.periodic(const Duration(seconds: 30), (_) => _refreshBattery());

    _coverAnimCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 260),
    )
      ..addListener(() {
        final t = Curves.easeOutCubic.transform(_coverAnimCtrl.value);
        setState(() {
          _coverDragPx =
              _coverAnimStartPx + (_coverAnimEndPx - _coverAnimStartPx) * t;
        });
      })
      ..addStatusListener((status) {
        if (status == AnimationStatus.completed) {
          final delta = _coverPendingDelta;
          _coverPendingDelta = 0;
          _coverDragPx = 0.0;
          if (delta != 0) {
            _commitCoverDelta(delta);
          } else if (mounted) {
            setState(() {});
          }
        }
      });

    _autoScrollTicker = createTicker(_onAutoScrollTick);

    _activeExtraGroupId = widget.initialExtraGroupId;
    _scrollCtrl.addListener(_onScroll);
    widget.appState.addListener(_onAppStateChanged);
    widget.music.isPlayingNotifier.addListener(_applyAndroidVolumeIntercept);
    _lastSeenRemoteUpdatedMs = _currentScopeSavedProgress()?.updatedAtMs ?? 0;

    _applyAndroidVolumeIntercept();
    _applyReaderBrightness();
    WindowChrome.setImmersive(true);
    if (widget.appState.device.keepScreenAwakeInReader) {
      WindowChrome.setKeepScreenOn(true);
    }

    if (widget.initialHighlightText != null &&
        widget.initialHighlightText!.trim().isNotEmpty) {
      _highlightQuery = widget.initialHighlightText!.trim();
      _bookmarkHighlightTimer = Timer(const Duration(seconds: 5), () {
        if (mounted && !_inSearchPreview) {
          setState(() => _highlightQuery = '');
        }
      });
    }

    // 0ms instant synchronous hydration when book is already in NovelSessionCache
    final cachedToc = NovelSessionCache.instance.peekToc(widget.novel);
    if (cachedToc != null && cachedToc.chapters.isNotEmpty) {
      final scope = _scopeChapterIndices(cachedToc);
      final saved = _currentScopeSavedProgress();
      final maxIdx = math.max(0, cachedToc.chapters.length - 1);
      final int targetIdx;
      if (widget.initialChapterIndex != null) {
        targetIdx = widget.initialChapterIndex!.clamp(0, maxIdx);
      } else if (saved != null && scope.contains(saved.chapterIndex)) {
        targetIdx = saved.chapterIndex;
      } else if (scope.isNotEmpty) {
        targetIdx = scope.first;
      } else {
        targetIdx = (saved?.chapterIndex ?? 0).clamp(0, maxIdx);
      }
      final targetRatio = widget.initialScrollRatio ??
          (widget.initialChapterIndex == null &&
                  saved != null &&
                  saved.chapterIndex == targetIdx
              ? saved.scrollRatio
              : 0.0);
      final cachedCh =
          NovelSessionCache.instance.peekChapter(widget.novel, targetIdx);
      if (cachedCh != null) {
        _toc = cachedToc;
        _chapterIndex = targetIdx;
        _anchorChapterIdx = targetIdx;
        _chapter = cachedCh;
        _activeChapterProgress = targetRatio.clamp(0.0, 1.0);
        _chapterSliverKeys[targetIdx] = _centerSliverKey;
        _fromAnchorChapters.add(cachedCh);

        // Immediately attach adjacent cached chapters within current scope!
        final nextIdx = _nextScopeChapter(targetIdx, cachedToc);
        if (nextIdx != null) {
          final nextCached =
              NovelSessionCache.instance.peekChapter(widget.novel, nextIdx);
          if (nextCached != null) {
            _chapterSliverKeys[nextCached.index] = GlobalKey();
            _fromAnchorChapters.add(nextCached);
          }
        }
        final prevIdx = _prevScopeChapter(targetIdx, cachedToc);
        if (prevIdx != null) {
          final prevCached =
              NovelSessionCache.instance.peekChapter(widget.novel, prevIdx);
          if (prevCached != null) {
            _chapterSliverKeys[prevCached.index] = GlobalKey();
            _beforeChapters.add(prevCached);
          }
        }

        _loading = false;
        _pendingScrollRatio = targetRatio.clamp(0.0, 1.0);
        _positionReady = targetRatio <= 0.001;
        _applyPendingPosition();
        if (nextIdx != null) _prefetchNextChapter(nextIdx);
        return;
      }
    }

    _bootstrap();
  }

  @override
  void dispose() {
    _clockTimer?.cancel();
    _batteryTimer?.cancel();
    _saveDebounce?.cancel();
    _autoPageTimer?.cancel();
    _bookmarkHighlightTimer?.cancel();
    if (_autoScrollTicker.isActive) _autoScrollTicker.stop();
    _autoScrollTicker.dispose();
    _coverAnimCtrl.dispose();
    widget.appState.removeListener(_onAppStateChanged);
    widget.music.isPlayingNotifier.removeListener(_applyAndroidVolumeIntercept);
    final hasAnyProgress = _currentScopeSavedProgress() != null;
    if (!_inSearchPreview && (_localDirty || !hasAnyProgress)) {
      _persistProgressNow();
    }
    _scrollCtrl.removeListener(_onScroll);
    _scrollCtrl.dispose();
    for (final old in _retiredScrollCtrls) {
      old.dispose();
    }
    _retiredScrollCtrls.clear();
    _pageCtrl?.dispose();
    _focusNode.dispose();
    WindowChrome.popScope(this);
    WindowChrome.setKeepScreenOn(false);
    WindowChrome.setScreenBrightness(null);
    WindowChrome.setImmersive(false);
    if (Platform.isAndroid) {
      _volChannel.setMethodCallHandler(null);
      _volChannel.invokeMethod('setIntercept', false).catchError((_) {});
    }
    super.dispose();
  }

  String _formatNowClock() {
    final now = DateTime.now();
    return '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}';
  }

  Future<void> _refreshBattery() async {
    final info = await WindowChrome.getBatteryInfo();
    if (mounted) {
      setState(() => _batteryInfo = info);
    }
  }

  void _applyReaderBrightness() {
    final b = widget.appState.device.novelBrightness;
    if (Platform.isAndroid) {
      WindowChrome.setScreenBrightness(b < 0 ? null : b);
    }
  }

  void _showToast(String msg) {
    if (!mounted) return;
    AioToast.show(
      context,
      msg,
      duration: const Duration(milliseconds: 1600),
    );
  }

  void _onAppStateChanged() {
    if (!mounted || _toc == null || _inSearchPreview) return;
    final p = _currentScopeSavedProgress();
    if (p == null || p.updatedAtMs <= _lastSeenRemoteUpdatedMs) return;
    _lastSeenRemoteUpdatedMs = p.updatedAtMs;
    if (_localDirty) return;

    final scope = _scopeChapterIndices();
    if (!scope.contains(p.chapterIndex)) return;
    final remoteIdx = p.chapterIndex;
    if (remoteIdx != _chapterIndex) {
      _loadChapter(remoteIdx, scrollRatio: p.scrollRatio);
    } else if (_scrollCtrl.hasClients) {
      final curRatio = _activeChapterProgress;
      if ((curRatio - p.scrollRatio).abs() > 0.06) {
        _jumpToChapterRatioInScroll(remoteIdx, p.scrollRatio);
      }
    }
  }

  void _applyAndroidVolumeIntercept() {
    if (!Platform.isAndroid || !mounted) return;
    final d = widget.appState.device;
    final yieldToMusic = d.musicYieldsVolumeKeys && widget.music.isPlaying;
    final enable = d.novelVolumeKeyTurn && !yieldToMusic;
    _volChannel.invokeMethod('setIntercept', enable).catchError((_) {});
    _volChannel.setMethodCallHandler((call) async {
      if (call.method == 'volumeKey' && mounted) {
        if (call.arguments == 'up') {
          _turnPageBackward();
        } else if (call.arguments == 'down') {
          _turnPageForward();
        }
      }
    });
  }

  String _effectivePageMode(GlobalSettings g) {
    switch (g.novelPageMode) {
      case 'slide':
      case 'paged':
        return 'slide';
      case 'cover':
        return 'cover';
      case 'none':
        return 'none';
      default:
        return 'scroll';
    }
  }

  bool _isDualSpread(GlobalSettings g, double screenW) =>
      g.novelDualColumnWide && screenW >= 820;

  bool _usePagedMode(GlobalSettings g, double screenW) {
    final mode = _effectivePageMode(g);
    return mode != 'scroll' || _isDualSpread(g, screenW);
  }

  double _currentChapterProgressValue() {
    if (!mounted) return 0.0;
    final g = widget.appState.global;
    final screenW = MediaQuery.sizeOf(context).width;
    if (_usePagedMode(g, screenW)) {
      final total = _totalSpreads(_isDualSpread(g, screenW));
      if (total <= 1) return 1.0;
      return (_currentSpreadIdx / (total - 1)).clamp(0.0, 1.0);
    }
    return _activeChapterProgress.clamp(0.0, 1.0);
  }

  int _totalSpreads(bool dual) {
    if (_pages.isEmpty) return 1;
    return dual ? ((_pages.length + 1) ~/ 2) : _pages.length;
  }

  String _convertText(String raw) {
    final mode = widget.appState.global.novelScriptMode;
    if (mode == 'original' || raw.isEmpty) return raw;
    return rust.convertChineseScript(text: raw, mode: mode);
  }

  Future<void> _bootstrap() async {
    try {
      final toc = await NovelSessionCache.instance.getOrLoadToc(widget.novel);
      if (!mounted) return;
      final scope = _scopeChapterIndices(toc);
      final saved = _currentScopeSavedProgress();
      final maxIdx = math.max(0, toc.chapters.length - 1);
      final int targetIdx;
      if (widget.initialChapterIndex != null) {
        targetIdx = widget.initialChapterIndex!.clamp(0, maxIdx);
      } else if (saved != null && scope.contains(saved.chapterIndex)) {
        targetIdx = saved.chapterIndex;
      } else if (scope.isNotEmpty) {
        targetIdx = scope.first;
      } else {
        targetIdx = (saved?.chapterIndex ?? 0).clamp(0, maxIdx);
      }
      final targetRatio = widget.initialScrollRatio ??
          (widget.initialChapterIndex == null &&
                  saved != null &&
                  saved.chapterIndex == targetIdx
              ? saved.scrollRatio
              : 0.0);
      setState(() {
        _toc = toc;
        _chapterIndex = targetIdx;
      });
      await _loadChapter(
        targetIdx,
        scrollRatio: targetRatio,
        saveProgress: false,
      );
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = e.toString();
          _loading = false;
        });
      }
    }
  }

  Future<void> _loadChapter(
    int index, {
    double scrollRatio = 0.0,
    int? targetBlockIndex,
    bool preservePreview = false,
    bool saveProgress = true,
  }) async {
    final toc = _toc;
    if (toc == null || index < 0 || index >= toc.chapters.length) return;
    if (!preservePreview && _inSearchPreview) {
      // Switching chapter manually while in preview keeps preview until user confirms or returns.
    }
    final clampedRatio = scrollRatio.clamp(0.0, 1.0);
    final cachedNow = NovelSessionCache.instance.peekChapter(widget.novel, index);
    if (cachedNow != null) {
      _pendingScrollRatio = clampedRatio;
      _pendingBlockIndex = targetBlockIndex;
      final nextCenter = GlobalKey();
      _replaceScrollController(initialOffset: 0.0);
      setState(() {
        _loading = false;
        _error = null;
        _chapterIndex = index;
        _anchorChapterIdx = index;
        _streamGeneration++;
        _centerSliverKey = nextCenter;
        _beforeChapters.clear();
        _fromAnchorChapters
          ..clear()
          ..add(cachedNow);
        _chapterSliverKeys
          ..clear()
          ..[index] = nextCenter;
        _chapterMeasuredHeights.clear();
        _streamBlockKeys.clear();
        _appendingNext = false;
        _prependingPrev = false;
        _chapter = cachedNow;
        _activeChapterProgress = clampedRatio;
        _positionReady = clampedRatio <= 0.001 && targetBlockIndex == null;
        _layoutKey = '';
        _pages = const [];
        _currentSpreadIdx = 0;
        _selectedText = '';
      });
      _applyPendingPosition();
      final nextIdx = _nextScopeChapter(index);
      if (nextIdx != null) _prefetchNextChapter(nextIdx);
      if (saveProgress && !_inSearchPreview) {
        _scheduleSaveProgress();
      }
      return;
    }

    _replaceScrollController(initialOffset: 0.0);
    setState(() {
      _loading = true;
      _error = null;
      _chapterIndex = index;
      _anchorChapterIdx = index;
      _streamGeneration++;
      _centerSliverKey = GlobalKey();
      _beforeChapters.clear();
      _fromAnchorChapters.clear();
      _chapterSliverKeys.clear();
      _chapterMeasuredHeights.clear();
      _streamBlockKeys.clear();
      _appendingNext = false;
      _prependingPrev = false;
      _activeChapterProgress = clampedRatio;
      _positionReady = clampedRatio <= 0.001 && targetBlockIndex == null;
      _layoutKey = '';
      _pages = const [];
      _currentSpreadIdx = 0;
      _selectedText = '';
    });

    try {
      final content = await _fetchChapterCached(index);
      NovelChapterContent? nextContent;
      final nextIdx = _nextScopeChapter(index);
      if (clampedRatio > 0.001 && nextIdx != null) {
        try {
          nextContent = await _fetchChapterCached(nextIdx);
        } catch (_) {}
      }
      if (!mounted) return;
      _pendingScrollRatio = clampedRatio;
      _pendingBlockIndex = targetBlockIndex;
      _chapterSliverKeys[index] = _centerSliverKey;
      setState(() {
        _chapter = content;
        _fromAnchorChapters
          ..clear()
          ..add(content);
        if (nextContent != null) {
          _chapterSliverKeys[nextContent.index] = GlobalKey();
          _fromAnchorChapters.add(nextContent);
        }
        _loading = false;
      });
      _applyPendingPosition();
      if (nextIdx != null) _prefetchNextChapter(nextIdx);
      if (saveProgress && !_inSearchPreview) {
        _scheduleSaveProgress();
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = e.toString();
          _loading = false;
          _positionReady = true;
        });
      }
    }
  }

  Future<NovelChapterContent> _fetchChapterCached(int index) async {
    final content =
        await NovelSessionCache.instance.getOrLoadChapter(widget.novel, index);
    _chapterCache[index] = content;
    return content;
  }

  void _prefetchNextChapter(int nextIdx) {
    final toc = _toc;
    if (toc == null || nextIdx < 0 || nextIdx >= toc.chapters.length) return;
    if (NovelSessionCache.instance.peekChapter(widget.novel, nextIdx) != null) {
      return;
    }
    _fetchChapterCached(nextIdx).catchError((_) => _chapter!);
  }

  /// Exact scrollable denominator for a chapter in vertical scroll mode.
  /// Shared identically by BOTH save (`_updateActiveChapterFromScroll`) and restore
  /// (`_jumpToChapterRatioInScroll`) so exit/re-enter has 0.00px drift!
  double _chapterScrollableSpan(
    int chIdx,
    double chapterHeight,
    double viewportHeight,
  ) {
    final isLast = _isLastInScope(chIdx);
    if (isLast) {
      return math.max(1.0, chapterHeight - viewportHeight);
    }
    return math.max(1.0, chapterHeight);
  }

  double _measureSliverExtent(int chIdx) {
    final ro = _chapterSliverKeys[chIdx]?.currentContext?.findRenderObject();
    if (ro is RenderSliver && ro.geometry != null && ro.geometry!.scrollExtent > 0) {
      final ext = ro.geometry!.scrollExtent;
      _chapterMeasuredHeights[chIdx] = ext;
      return ext;
    }
    return _chapterMeasuredHeights[chIdx] ?? 1200.0;
  }

  ({double topY, double bottomY, double height})? _chapterViewportBounds(
    int chIdx,
  ) {
    if (!_scrollCtrl.hasClients) return null;
    final centerY = -_scrollCtrl.offset;

    var y = centerY;
    for (final ch in _fromAnchorChapters) {
      final h = _measureSliverExtent(ch.index);
      if (ch.index == chIdx) {
        return (topY: y, bottomY: y + h, height: h);
      }
      y += h;
    }

    y = centerY;
    for (final ch in _beforeChapters) {
      final h = _measureSliverExtent(ch.index);
      final topY = y - h;
      if (ch.index == chIdx) {
        return (topY: topY, bottomY: y, height: h);
      }
      y = topY;
    }
    return null;
  }

  void _jumpToChapterRatioInScroll(int chIdx, double ratio) {
    if (!_scrollCtrl.hasClients) return;
    final bounds = _chapterViewportBounds(chIdx);
    if (bounds == null) return;
    final pos = _scrollCtrl.position;
    final span = _chapterScrollableSpan(chIdx, bounds.height, pos.viewportDimension);
    final targetTopY = -(ratio.clamp(0.0, 1.0) * span);
    final targetOffset = (_scrollCtrl.offset + (bounds.topY - targetTopY))
        .clamp(pos.minScrollExtent, pos.maxScrollExtent);
    _scrollCtrl.jumpTo(targetOffset);
    _activeChapterProgress = ratio.clamp(0.0, 1.0);
  }

  void _updateActiveChapterFromScroll() {
    if (!_scrollCtrl.hasClients || _fromAnchorChapters.isEmpty) return;
    if (!_positionReady || _pendingScrollRatio != null) return;
    final pos = _scrollCtrl.position;
    final centerY = -pos.pixels;
    const probeY = 0.5;

    final entries = <({NovelChapterContent ch, double topY, double bottomY})>[];
    var y = centerY;
    for (final ch in _beforeChapters) {
      final h = _measureSliverExtent(ch.index);
      final topY = y - h;
      entries.add((ch: ch, topY: topY, bottomY: y));
      y = topY;
    }
    // Sort backward chapters into ascending chapter order
    entries.sort((a, b) => a.ch.index.compareTo(b.ch.index));

    y = centerY;
    for (final ch in _fromAnchorChapters) {
      final h = _measureSliverExtent(ch.index);
      entries.add((ch: ch, topY: y, bottomY: y + h));
      y += h;
    }
    if (entries.isEmpty) return;

    var active = entries.first;
    for (final e in entries) {
      if (e.topY <= probeY && e.bottomY > probeY) {
        active = e;
        break;
      }
      if (e.topY <= probeY) {
        active = e;
      }
    }

    final height = math.max(1.0, active.bottomY - active.topY);
    final span =
        _chapterScrollableSpan(active.ch.index, height, pos.viewportDimension);
    final pct = ((-active.topY) / span).clamp(0.0, 1.0);

    _chapterIndex = active.ch.index;
    _chapter = active.ch;
    _activeChapterProgress = pct;
  }

  Future<void> _maybeExtendScrollStream() async {
    final toc = _toc;
    if (toc == null || _loading || !mounted) return;
    final g = widget.appState.global;
    if (_usePagedMode(g, MediaQuery.sizeOf(context).width)) return;
    if (_fromAnchorChapters.isEmpty) return;

    final gen = _streamGeneration;
    final hasScroll = _scrollCtrl.hasClients;
    final vp = hasScroll ? _scrollCtrl.position.viewportDimension : 800.0;

    // 1. Seamlessly append next chapter in current scope whenever near bottom
    final lastLoadedIdx = _fromAnchorChapters.last.index;
    final nextIdx = _nextScopeChapter(lastLoadedIdx);
    final needMoreBelow = nextIdx != null &&
        (!hasScroll ||
            _fromAnchorChapters.length == 1 ||
            (_scrollCtrl.position.maxScrollExtent - _scrollCtrl.offset) <
                vp * 2.2);
    if (needMoreBelow && !_appendingNext) {
      _appendingNext = true;
      var appended = false;
      try {
        final nextCh = await _fetchChapterCached(nextIdx);
        if (mounted && gen == _streamGeneration) {
          if (!_fromAnchorChapters.any((c) => c.index == nextCh.index)) {
            _chapterSliverKeys.putIfAbsent(nextCh.index, () => GlobalKey());
            setState(() => _fromAnchorChapters.add(nextCh));
            appended = true;
          }
          final afterNext = _nextScopeChapter(nextCh.index);
          if (afterNext != null) _prefetchNextChapter(afterNext);
        }
      } catch (_) {
      } finally {
        _appendingNext = false;
      }
      if (appended && mounted && gen == _streamGeneration) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && gen == _streamGeneration) {
            _maybeExtendScrollStream();
          }
        });
      }
    }

    // 2. Seamlessly prepend previous chapter in current scope above center (ZERO scroll jump!)
    final firstLoadedIdx = _beforeChapters.isEmpty
        ? _anchorChapterIdx
        : _beforeChapters.last.index;
    final prevIdx = _prevScopeChapter(firstLoadedIdx);
    final needMoreAbove = prevIdx != null &&
        (!hasScroll ||
            (_scrollCtrl.offset - _scrollCtrl.position.minScrollExtent) <
                vp * 1.8);
    if (needMoreAbove && !_prependingPrev) {
      _prependingPrev = true;
      var prepended = false;
      try {
        final prevCh = await _fetchChapterCached(prevIdx);
        if (mounted && gen == _streamGeneration) {
          if (!_beforeChapters.any((c) => c.index == prevCh.index)) {
            _chapterSliverKeys.putIfAbsent(prevCh.index, () => GlobalKey());
            setState(() => _beforeChapters.add(prevCh));
            prepended = true;
          }
        }
      } catch (_) {
      } finally {
        _prependingPrev = false;
      }
      if (prepended && mounted && gen == _streamGeneration) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && gen == _streamGeneration) {
            _maybeExtendScrollStream();
          }
        });
      }
    }

    // 3. Zero-jump tail pruning of far-away chapters beyond ±3 from current chapter
    _pruneFarTailChapters();
  }

  void _replaceScrollController({double initialOffset = 0.0}) {
    final old = _scrollCtrl;
    old.removeListener(_onScroll);
    _retiredScrollCtrls.add(old);
    _scrollCtrl = ScrollController(initialScrollOffset: initialOffset)
      ..addListener(_onScroll);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_retiredScrollCtrls.remove(old)) {
        old.dispose();
      }
    });
  }

  void _dropChapterCachesOutside(Set<int> kept) {
    _chapterSliverKeys.removeWhere((k, _) => !kept.contains(k));
    _chapterMeasuredHeights.removeWhere((k, _) => !kept.contains(k));
    _chapterCache.removeWhere((k, _) => !kept.contains(k));
    _streamBlockKeys.removeWhere((k, _) {
      final sep = k.indexOf('_');
      if (sep <= 0) return true;
      final idx = int.tryParse(k.substring(0, sep));
      return idx == null || !kept.contains(idx);
    });
  }

  /// Safely prunes chapters far beyond the active viewport from the two open ends
  /// of the bidirectional CustomScrollView (zero pixel shift on screen).
  void _pruneFarTailChapters() {
    if (!mounted || _loading || !_positionReady) return;
    final scope = _scopeChapterIndices();
    final curPos = _posInScope(_chapterIndex, scope);
    if (curPos < 0) return;
    const maxTailDistance = 3;
    var changed = false;

    while (_beforeChapters.isNotEmpty) {
      final pos = _posInScope(_beforeChapters.last.index, scope);
      if (pos >= 0 && (curPos - pos) <= maxTailDistance) break;
      _beforeChapters.removeLast();
      changed = true;
    }
    while (_fromAnchorChapters.length > 1) {
      final pos = _posInScope(_fromAnchorChapters.last.index, scope);
      if (pos >= 0 && (pos - curPos) <= maxTailDistance) break;
      _fromAnchorChapters.removeLast();
      changed = true;
    }
    if (!changed) return;

    final kept = <int>{
      for (final c in _beforeChapters) c.index,
      for (final c in _fromAnchorChapters) c.index,
    };
    _dropChapterCachesOutside(kept);
    if (mounted) setState(() {});
  }

  /// Once scrolling settles after reading 5+ chapters away from the anchor,
  /// silently re-centers the CustomScrollView sliding window around `_chapterIndex`
  /// keeping only `[cur - 2 .. cur + 2]` within the current scope at the exact same pixel.
  void _maybePruneAndReanchorScrollWindow() {
    _pruneFarTailChapters();
    if (!mounted ||
        _loading ||
        !_positionReady ||
        _pendingScrollRatio != null ||
        _autoReading ||
        _selectedText.isNotEmpty ||
        _appendingNext ||
        _prependingPrev ||
        !_scrollCtrl.hasClients) {
      return;
    }
    final g = widget.appState.global;
    if (_usePagedMode(g, MediaQuery.sizeOf(context).width)) return;

    final scope = _scopeChapterIndices();
    final cur = _chapterIndex;
    final curPos = scope.indexOf(cur);
    final anchorPos = scope.indexOf(_anchorChapterIdx);
    const reanchorThreshold = 5;
    const windowRadius = 2;
    if (curPos < 0 ||
        anchorPos < 0 ||
        (curPos - anchorPos).abs() < reanchorThreshold) {
      return;
    }

    final bounds = _chapterViewportBounds(cur);
    if (bounds == null) return;

    final loadedByIdx = <int, NovelChapterContent>{
      for (final c in _beforeChapters) c.index: c,
      for (final c in _fromAnchorChapters) c.index: c,
    };
    final curCh = loadedByIdx[cur];
    if (curCh == null) return;

    final newBefore = <NovelChapterContent>[
      for (var p = curPos - 1; p >= math.max(0, curPos - windowRadius); p--)
        if (loadedByIdx.containsKey(scope[p])) loadedByIdx[scope[p]]!,
    ];
    final newFromAnchor = <NovelChapterContent>[
      curCh,
      for (var p = curPos + 1;
          p <= math.min(scope.length - 1, curPos + windowRadius);
          p++)
        if (loadedByIdx.containsKey(scope[p])) loadedByIdx[scope[p]]!,
    ];

    final minOffset = newBefore.isEmpty ? 0.0 : -bounds.height;
    final offsetInCurrent =
        (-bounds.topY).clamp(minOffset, math.max(0.0, bounds.height)).toDouble();

    final kept = <int>{
      for (final c in newBefore) c.index,
      for (final c in newFromAnchor) c.index,
    };
    final nextCenter = GlobalKey();
    final newKeys = <int, GlobalKey>{cur: nextCenter};
    for (final c in newBefore) {
      newKeys[c.index] = GlobalKey();
    }
    for (var i = 1; i < newFromAnchor.length; i++) {
      newKeys[newFromAnchor[i].index] = GlobalKey();
    }

    _replaceScrollController(initialOffset: offsetInCurrent);
    setState(() {
      _anchorChapterIdx = cur;
      _streamGeneration++;
      _centerSliverKey = nextCenter;
      _beforeChapters
        ..clear()
        ..addAll(newBefore);
      _fromAnchorChapters
        ..clear()
        ..addAll(newFromAnchor);
      _chapterSliverKeys
        ..clear()
        ..addAll(newKeys);
      _dropChapterCachesOutside(kept);
    });
  }

  void _applyPendingPosition() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final g = widget.appState.global;
      final screenW = MediaQuery.sizeOf(context).width;
      if (_usePagedMode(g, screenW)) {
        if (!_positionReady) setState(() => _positionReady = true);
        return;
      }

      final blockIdx = _pendingBlockIndex;
      if (blockIdx != null) {
        _pendingBlockIndex = null;
        _pendingScrollRatio = null;
        final keyStr = '${_anchorChapterIdx}_$blockIdx';
        final ctx = _streamBlockKeys[keyStr]?.currentContext;
        if (ctx != null) {
          Scrollable.ensureVisible(
            ctx,
            alignment: 0.25,
            duration: Duration.zero,
          );
        } else {
          final totalBlocks = math.max(1, _chapter?.blocks.length ?? 1);
          final estRatio = (blockIdx / totalBlocks).clamp(0.0, 1.0);
          _jumpToChapterRatioInScroll(_anchorChapterIdx, estRatio);
        }
        if (!_positionReady) setState(() => _positionReady = true);
        _maybeExtendScrollStream();
        return;
      }

      final ratio = _pendingScrollRatio;
      if (ratio != null && _scrollCtrl.hasClients) {
        _pendingScrollRatio = null;
        if (ratio > 0.001) {
          _jumpToChapterRatioInScroll(_anchorChapterIdx, ratio);
        } else {
          _scrollCtrl.jumpTo(0.0);
          _activeChapterProgress = 0.0;
        }
      }
      if (!_positionReady) setState(() => _positionReady = true);
      _maybeExtendScrollStream();
    });
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Paginated TextPainter Layout Engine (Slide / Cover / None / Dual-Column)
  // ─────────────────────────────────────────────────────────────────────────

  void _ensurePaginatedLayout({
    required double colWidth,
    required double colHeight,
    required GlobalSettings g,
    required TextStyle baseTextStyle,
  }) {
    final ch = _chapter;
    if (ch == null || colWidth < 120 || colHeight < 120) return;
    final dual = _isDualSpread(g, MediaQuery.sizeOf(context).width);
    final key =
        '${ch.index}|${colWidth.round()}|${colHeight.round()}|${g.novelFontSize}|${g.novelLineHeight}|${g.novelParagraphSpacing}|${g.novelFirstLineIndent}|${g.novelScriptMode}|$dual';
    if (_layoutKey == key && _pages.isNotEmpty) return;

    final prevRatio = _pages.isNotEmpty
        ? (_currentSpreadIdx / math.max(1, _totalSpreads(dual) - 1))
            .clamp(0.0, 1.0)
        : 0.0;

    final paraGap = g.novelFontSize * g.novelParagraphSpacing;
    final titleStyle = baseTextStyle.copyWith(
      fontSize: g.novelFontSize + 5,
      fontWeight: FontWeight.w700,
      height: 1.4,
    );
    final headingStyle = baseTextStyle.copyWith(
      fontSize: g.novelFontSize + 2,
      fontWeight: FontWeight.w600,
      height: 1.45,
    );
    final quoteStyle = baseTextStyle.copyWith(
      fontSize: math.max(13.0, g.novelFontSize - 1),
      height: g.novelLineHeight,
    );
    final imgBoxH = math.min(colHeight * 0.62, 320.0);

    final pages = <List<_PageItem>>[];
    var curPage = <_PageItem>[];
    var usedH = 0.0;

    void flushPage() {
      if (curPage.isNotEmpty) {
        pages.add(curPage);
        curPage = <_PageItem>[];
        usedH = 0.0;
      }
    }

    double measureText(String txt, TextStyle style, double maxW) {
      final tp = TextPainter(
        text: TextSpan(text: txt, style: style),
        textDirection: TextDirection.ltr,
      )..layout(maxWidth: maxW);
      return tp.height;
    }

    // Chapter title at top of page 0
    final chTitle = _convertText(formatUnifiedChapterTitle(ch.title));
    final titleH = measureText(chTitle, titleStyle, colWidth) + 22;
    curPage.add(_PageItem(origBlockIndex: -1, kind: 'title', text: chTitle));
    usedH += titleH;

    final blocks = ch.blocks.isNotEmpty
        ? ch.blocks
        : ch.paragraphs
            .map((p) => NovelContentBlock(kind: 'text', value: p, alt: ''))
            .toList();

    for (var bIdx = 0; bIdx < blocks.length; bIdx++) {
      final b = blocks[bIdx];
      if (b.kind == 'image') {
        if (usedH > 0 && usedH + imgBoxH + paraGap > colHeight) {
          flushPage();
        }
        curPage.add(_PageItem(
          origBlockIndex: bIdx,
          kind: 'image',
          text: b.value,
          alt: _convertText(b.alt),
        ));
        usedH += imgBoxH + paraGap;
        continue;
      }

      if (b.kind == 'divider') {
        const divH = 32.0;
        if (usedH > 0 && usedH + divH + paraGap > colHeight) {
          flushPage();
        }
        curPage.add(_PageItem(
          origBlockIndex: bIdx,
          kind: 'divider',
          text: b.value,
        ));
        usedH += divH + paraGap;
        continue;
      }

      final isHeading = b.kind == 'heading';
      final isQuote = b.kind == 'quote';
      final rawText = _convertText(b.value);
      final indent =
          (!isHeading && !isQuote && g.novelFirstLineIndent) ? '　　' : '';
      final style =
          isHeading ? headingStyle : (isQuote ? quoteStyle : baseTextStyle);
      final effectiveW = isQuote ? math.max(100.0, colWidth - 18) : colWidth;
      var remaining = '$indent$rawText';
      var firstSlice = true;

      while (remaining.isNotEmpty) {
        final fullH = measureText(remaining, style, effectiveW);
        final avail = colHeight - usedH;
        if (fullH <= avail) {
          curPage.add(_PageItem(
            origBlockIndex: bIdx,
            kind: b.kind,
            text: remaining,
            isFirstSlice: firstSlice,
          ));
          usedH += fullH + paraGap;
          break;
        }

        final minLineH = style.fontSize! * (style.height ?? 1.5);
        if (avail < minLineH * 1.15 && curPage.isNotEmpty) {
          flushPage();
          continue;
        }

        final tp = TextPainter(
          text: TextSpan(text: remaining, style: style),
          textDirection: TextDirection.ltr,
        )..layout(maxWidth: effectiveW);
        final lines = tp.computeLineMetrics();
        var accH = 0.0;
        var fitLines = 0;
        for (final lm in lines) {
          if (accH + lm.height <= avail) {
            accH += lm.height;
            fitLines++;
          } else {
            break;
          }
        }
        if (fitLines <= 0) {
          if (curPage.isNotEmpty) {
            flushPage();
            continue;
          }
          fitLines = 1;
        }

        final pos = tp.getPositionForOffset(
          Offset(effectiveW, math.max(1.0, accH - 2.0)),
        );
        var cut = pos.offset.clamp(1, remaining.length);
        if (cut == remaining.length && fitLines < lines.length) {
          cut = math.max(1, (remaining.length * fitLines) ~/ lines.length);
        }
        curPage.add(_PageItem(
          origBlockIndex: bIdx,
          kind: b.kind,
          text: remaining.substring(0, cut),
          isFirstSlice: firstSlice,
        ));
        remaining = remaining.substring(cut);
        firstSlice = false;
        flushPage();
      }
    }
    flushPage();
    if (pages.isEmpty) {
      pages.add([_PageItem(origBlockIndex: -1, kind: 'title', text: chTitle)]);
    }

    _pages = pages;
    _layoutKey = key;

    final totalSpreads = _totalSpreads(dual);
    int targetSpread;
    if (_pendingBlockIndex != null) {
      final pIdx = _findPageForBlock(_pendingBlockIndex!);
      targetSpread = dual ? (pIdx ~/ 2) : pIdx;
      _pendingBlockIndex = null;
      _pendingScrollRatio = null;
    } else if (_pendingScrollRatio != null) {
      targetSpread =
          (_pendingScrollRatio! * math.max(0, totalSpreads - 1)).round();
      _pendingScrollRatio = null;
    } else {
      targetSpread = (prevRatio * math.max(0, totalSpreads - 1)).round();
    }
    targetSpread = targetSpread.clamp(0, math.max(0, totalSpreads - 1));
    _currentSpreadIdx = targetSpread;

    final oldCtrl = _pageCtrl;
    if (oldCtrl == null) {
      _pageCtrl = PageController(initialPage: targetSpread);
    } else if (oldCtrl.hasClients &&
        (oldCtrl.page?.round() ?? 0) != targetSpread) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _pageCtrl != null && _pageCtrl!.hasClients) {
          _pageCtrl!.jumpToPage(targetSpread);
        }
      });
    }
  }

  int _findPageForBlock(int blockIdx) {
    for (var i = 0; i < _pages.length; i++) {
      for (final item in _pages[i]) {
        if (item.origBlockIndex == blockIdx) return i;
      }
    }
    return 0;
  }

  void _jumpToSpread(int spread) {
    final g = widget.appState.global;
    final total = _totalSpreads(_isDualSpread(g, MediaQuery.sizeOf(context).width));
    final clamped = spread.clamp(0, math.max(0, total - 1)).toInt();
    _currentSpreadIdx = clamped;
    if (_pageCtrl == null) {
      _pageCtrl = PageController(initialPage: clamped);
    } else if (_pageCtrl!.hasClients) {
      _pageCtrl!.jumpToPage(clamped);
    } else {
      _pageCtrl!.dispose();
      _pageCtrl = PageController(initialPage: clamped);
    }
    if (mounted) setState(() {});
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Progress Save
  // ─────────────────────────────────────────────────────────────────────────

  void _onScroll() {
    if (!_positionReady || _pendingScrollRatio != null) return;
    _updateActiveChapterFromScroll();
    _maybeExtendScrollStream();
    if (_inSearchPreview) {
      if (mounted) setState(() {});
      return;
    }
    _localDirty = true;
    _saveDebounce?.cancel();
    _saveDebounce = Timer(const Duration(milliseconds: 500), _persistProgressNow);
    if (mounted) setState(() {});
  }

  void _scheduleSaveProgress() {
    if (_inSearchPreview || _loading || !_positionReady) return;
    _localDirty = true;
    _saveDebounce?.cancel();
    _saveDebounce = Timer(const Duration(milliseconds: 500), _persistProgressNow);
  }

  void _persistProgressNow() {
    if (_inSearchPreview || _loading || !_positionReady) return;
    final toc = _toc;
    if (toc == null || toc.chapters.isEmpty) return;
    final ratio = _currentChapterProgressValue();
    final scope = _scopeChapterIndices(toc);
    final pos = _posInScope(_chapterIndex, scope);
    _localDirty = false;
    final gid = _activeExtraGroupId;
    if (gid != null) {
      widget.appState.saveNovelExtraProgress(
        widget.novel.id,
        gid,
        chapterIndex: _chapterIndex,
        scrollRatio: ratio,
        charOffset: (ratio * 1000).round(),
        totalChapters: scope.isNotEmpty ? scope.length : toc.chapters.length,
        scopePosition: pos >= 0 ? pos : null,
      );
    } else {
      widget.appState.saveNovelProgress(
        widget.novel.id,
        chapterIndex: _chapterIndex,
        scrollRatio: ratio,
        charOffset: (ratio * 1000).round(),
        totalChapters: toc.chapters.length,
        mainPosition: pos >= 0 ? pos : null,
        mainTotal: scope.isNotEmpty ? scope.length : toc.chapters.length,
      );
    }
    _lastSeenRemoteUpdatedMs =
        _currentScopeSavedProgress()?.updatedAtMs ?? _lastSeenRemoteUpdatedMs;
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Page Turning (9-Grid 4-4-1 + Scroll 2/3 + Slide + Cover + None)
  // ─────────────────────────────────────────────────────────────────────────

  void _turnPageForward() {
    final g = widget.appState.global;
    final screenW = MediaQuery.sizeOf(context).width;
    if (_usePagedMode(g, screenW)) {
      final total = _totalSpreads(_isDualSpread(g, screenW));
      final mode = _effectivePageMode(g);
      if (_currentSpreadIdx < total - 1) {
        if (mode == 'cover') {
          _animateCoverStep(1, screenW);
        } else if (mode == 'none') {
          _jumpToSpread(_currentSpreadIdx + 1);
          _scheduleSaveProgress();
        } else {
          _pageCtrl?.nextPage(
            duration: const Duration(milliseconds: 260),
            curve: Curves.easeOutCubic,
          );
        }
      } else {
        _goNextChapter();
      }
      return;
    }

    if (!_scrollCtrl.hasClients) return;
    final pos = _scrollCtrl.position;
    final lastLoadedIdx = _fromAnchorChapters.isNotEmpty
        ? _fromAnchorChapters.last.index
        : _chapterIndex;
    final atTrueBookEnd = _nextScopeChapter(lastLoadedIdx) == null &&
        pos.pixels >= pos.maxScrollExtent - 8;
    if (atTrueBookEnd) {
      _showToast(
        _activeExtraGroupName() != null ? '当前番外已是最后一章' : '已是最后一章',
      );
      return;
    }
    final step = pos.viewportDimension * 0.67;
    final target =
        (pos.pixels + step).clamp(pos.minScrollExtent, pos.maxScrollExtent);
    _scrollCtrl.animateTo(
      target,
      duration: const Duration(milliseconds: 280),
      curve: Curves.easeOutCubic,
    );
    _maybeExtendScrollStream();
  }

  void _turnPageBackward() {
    final g = widget.appState.global;
    final screenW = MediaQuery.sizeOf(context).width;
    if (_usePagedMode(g, screenW)) {
      final mode = _effectivePageMode(g);
      if (_currentSpreadIdx > 0) {
        if (mode == 'cover') {
          _animateCoverStep(-1, screenW);
        } else if (mode == 'none') {
          _jumpToSpread(_currentSpreadIdx - 1);
          _scheduleSaveProgress();
        } else {
          _pageCtrl?.previousPage(
            duration: const Duration(milliseconds: 260),
            curve: Curves.easeOutCubic,
          );
        }
      } else {
        _goPrevChapter(jumpToEnd: true);
      }
      return;
    }

    if (!_scrollCtrl.hasClients) return;
    final pos = _scrollCtrl.position;
    final firstLoadedIdx = _beforeChapters.isNotEmpty
        ? _beforeChapters.last.index
        : _anchorChapterIdx;
    final atTrueBookStart = _prevScopeChapter(firstLoadedIdx) == null &&
        pos.pixels <= pos.minScrollExtent + 8;
    if (atTrueBookStart) {
      _showToast('已是第一章');
      return;
    }
    final step = pos.viewportDimension * 0.67;
    final target =
        (pos.pixels - step).clamp(pos.minScrollExtent, pos.maxScrollExtent);
    _scrollCtrl.animateTo(
      target,
      duration: const Duration(milliseconds: 280),
      curve: Curves.easeOutCubic,
    );
    _maybeExtendScrollStream();
  }

  void _animateCoverStep(int delta, double screenW) {
    if (_coverAnimCtrl.isAnimating) return;
    _coverPendingDelta = delta;
    if (delta > 0) {
      _coverAnimStartPx = _coverDragPx;
      _coverAnimEndPx = -screenW;
    } else {
      _coverAnimStartPx = _coverDragPx == 0 ? -screenW : _coverDragPx;
      _coverAnimEndPx = 0.0;
    }
    _coverAnimCtrl.forward(from: 0.0);
  }

  void _commitCoverDelta(int delta) {
    final g = widget.appState.global;
    final total = _totalSpreads(_isDualSpread(g, MediaQuery.sizeOf(context).width));
    final next = _currentSpreadIdx + delta;
    if (next >= 0 && next < total) {
      setState(() => _currentSpreadIdx = next);
      _scheduleSaveProgress();
    } else if (delta > 0) {
      _goNextChapter();
    } else {
      _goPrevChapter(jumpToEnd: true);
    }
  }

  Future<void> _goNextChapter() async {
    final toc = _toc;
    if (toc == null || _turningChapter) return;
    final nextIdx = _nextScopeChapter(_chapterIndex);
    if (nextIdx == null) {
      if (_autoReading) _stopAutoRead();
      _showToast(
        _activeExtraGroupName() != null ? '当前番外已是最后一章' : '已是最后一章',
      );
      return;
    }
    _turningChapter = true;
    await _loadChapter(nextIdx, scrollRatio: 0.0);
    _turningChapter = false;
  }

  Future<void> _goPrevChapter({bool jumpToEnd = false}) async {
    if (_turningChapter) return;
    final prevIdx = _prevScopeChapter(_chapterIndex);
    if (prevIdx == null) {
      _showToast('已是第一章');
      return;
    }
    _turningChapter = true;
    await _loadChapter(
      prevIdx,
      scrollRatio: jumpToEnd ? 1.0 : 0.0,
    );
    _turningChapter = false;
  }

  void _toggleHudFromDesktopClick() {
    if (_autoReading && !_autoReadPaused) {
      _toggleAutoReadPause();
      return;
    }
    setState(() {
      _showHud = !_showHud;
      _panel = _FloatingPanel.main;
    });
  }

  /// 9-Grid 4-4-1 tap zones (touch / stylus only):
  /// - Center 1 cell (row 1, col 1): Toggle floating HUD
  /// - Prev 4 cells (top 3 + middle-left): Previous page
  /// - Next 4 cells (bottom 3 + middle-right): Next page
  void _handleNineGridTap(Offset localPos, Size size) {
    if (_autoReading && !_autoReadPaused) {
      _toggleAutoReadPause();
      return;
    }
    if (_showHud) {
      setState(() {
        _showHud = false;
        _panel = _FloatingPanel.main;
      });
      return;
    }

    final col = (localPos.dx / math.max(1.0, size.width) * 3).floor().clamp(0, 2);
    final row = (localPos.dy / math.max(1.0, size.height) * 3).floor().clamp(0, 2);

    if (row == 1 && col == 1) {
      setState(() {
        _showHud = true;
        _panel = _FloatingPanel.main;
      });
    } else if (row == 0 || (row == 1 && col == 0)) {
      _turnPageBackward();
    } else {
      _turnPageForward();
    }
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Auto-Read (60fps Smooth Scroll Ticker / Timed Paged Flip)
  // ─────────────────────────────────────────────────────────────────────────

  void _startAutoRead() {
    setState(() {
      _showHud = false;
      _panel = _FloatingPanel.main;
      _autoReading = true;
      _autoReadPaused = false;
    });
    _lastAutoTick = Duration.zero;
    _restartAutoReadEngine();
  }

  void _restartAutoReadEngine() {
    if (_autoScrollTicker.isActive) _autoScrollTicker.stop();
    _autoPageTimer?.cancel();
    if (!_autoReading || _autoReadPaused || !mounted) return;

    final g = widget.appState.global;
    final screenW = MediaQuery.sizeOf(context).width;
    if (_usePagedMode(g, screenW)) {
      final sec = (240.0 / g.novelAutoScrollSpeed.clamp(15.0, 140.0))
          .clamp(1.6, 15.0);
      _autoPageTimer = Timer.periodic(
        Duration(milliseconds: (sec * 1000).round()),
        (_) {
          if (mounted && _autoReading && !_autoReadPaused && !_loading) {
            _turnPageForward();
          }
        },
      );
    } else {
      _lastAutoTick = Duration.zero;
      _autoScrollTicker.start();
    }
  }

  void _onAutoScrollTick(Duration elapsed) {
    if (!_autoReading || _autoReadPaused || !mounted) return;
    if (_lastAutoTick == Duration.zero) {
      _lastAutoTick = elapsed;
      return;
    }
    final dt = (elapsed - _lastAutoTick).inMicroseconds / 1000000.0;
    _lastAutoTick = elapsed;
    if (dt <= 0 || dt > 0.25 || _loading || _turningChapter) return;
    if (!_scrollCtrl.hasClients) return;

    final pos = _scrollCtrl.position;
    final speed = widget.appState.global.novelAutoScrollSpeed;
    final next = pos.pixels + speed * dt;
    if (next >= pos.maxScrollExtent - 1.0) {
      final lastLoadedIdx = _fromAnchorChapters.isNotEmpty
          ? _fromAnchorChapters.last.index
          : _chapterIndex;
      if (_nextScopeChapter(lastLoadedIdx) != null) {
        _maybeExtendScrollStream();
      } else {
        _stopAutoRead();
        _showToast(
          _activeExtraGroupName() != null ? '当前番外已是最后一章' : '已是最后一章',
        );
      }
    } else {
      _scrollCtrl.jumpTo(next);
    }
  }

  void _toggleAutoReadPause() {
    if (!_autoReading) return;
    setState(() => _autoReadPaused = !_autoReadPaused);
    _restartAutoReadEngine();
  }

  void _stopAutoRead() {
    if (_autoScrollTicker.isActive) _autoScrollTicker.stop();
    _autoPageTimer?.cancel();
    if (mounted) {
      setState(() {
        _autoReading = false;
        _autoReadPaused = false;
      });
    }
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Named Bookmarks (via Long-Press Selection Menu)
  // ─────────────────────────────────────────────────────────────────────────

  Future<void> _openAddBookmarkDialog(String selectedText) async {
    final cleanSnippet = selectedText.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (cleanSnippet.isEmpty) return;
    final defaultName = cleanSnippet.length <= 16
        ? cleanSnippet
        : '${cleanSnippet.substring(0, 16)}…';
    final ctrl = TextEditingController(text: defaultName);
    final customName = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('添加书签'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: ctrl,
              autofocus: true,
              maxLength: 40,
              decoration: const InputDecoration(
                labelText: '书签名称',
                hintText: '为这个书签起个名字',
                border: OutlineInputBorder(),
                isDense: true,
              ),
              onSubmitted: (v) => Navigator.pop(ctx, v),
            ),
            const SizedBox(height: 8),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: Theme.of(ctx)
                    .colorScheme
                    .surfaceContainerHighest
                    .withValues(alpha: 0.55),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                cleanSnippet,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12.5,
                  height: 1.5,
                  color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text),
            child: const Text('保存书签'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (customName == null || !mounted) return;

    final ch = _chapter;
    final ratio = _currentChapterProgressValue();
    final bm = NovelBookmark(
      id: 'bm_${DateTime.now().millisecondsSinceEpoch}',
      name: customName.trim().isEmpty ? defaultName : customName.trim(),
      chapterIndex: _chapterIndex,
      chapterTitle: ch != null
          ? formatUnifiedChapterTitle(ch.title)
          : '${_chapterIndex + 1}',
      snippet: cleanSnippet.length > 140
          ? '${cleanSnippet.substring(0, 140)}…'
          : cleanSnippet,
      scrollRatio: ratio,
      createdAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    await widget.appState.addNovelBookmark(widget.novel.id, bm);
    _showToast('已保存书签「${bm.displayName}」');
  }

  Future<void> _renameBookmark(NovelBookmark bm) async {
    final ctrl = TextEditingController(text: bm.displayName);
    final res = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('重命名书签'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          maxLength: 40,
          decoration: const InputDecoration(
            border: OutlineInputBorder(),
            isDense: true,
          ),
          onSubmitted: (v) => Navigator.pop(ctx, v),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (res != null && res.trim().isNotEmpty) {
      await widget.appState
          .renameNovelBookmark(widget.novel.id, bm.id, res.trim());
    }
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Search Preview Mode (Protects Original Reading Progress)
  // ─────────────────────────────────────────────────────────────────────────

  Future<void> _enterSearchPreview({
    required List<NovelSearchMatch> hits,
    required int tappedIndex,
    required String query,
    required NovelSearchScope scope,
  }) async {
    if (hits.isEmpty) return;
    if (!_inSearchPreview) {
      _originSnap = _ReadingOrigin(
        chapterIndex: _chapterIndex,
        scrollRatio: _currentChapterProgressValue(),
        spreadIdx: _currentSpreadIdx,
        chapterTitle: _chapter != null
            ? formatUnifiedChapterTitle(_chapter!.title)
            : '${_chapterIndex + 1}',
      );
    }
    setState(() {
      _showHud = false;
      _inSearchPreview = true;
      _previewHits = hits;
      _previewHitIdx = tappedIndex.clamp(0, hits.length - 1);
      _highlightQuery = query;
    });
    await _jumpToPreviewHit(_previewHitIdx);
  }

  Future<void> _jumpToPreviewHit(int idx) async {
    if (_previewHits.isEmpty) return;
    final clamped = idx.clamp(0, _previewHits.length - 1);
    final hit = _previewHits[clamped];
    setState(() => _previewHitIdx = clamped);
    if (hit.chapterIndex == _chapterIndex) {
      final g = widget.appState.global;
      final screenW = MediaQuery.sizeOf(context).width;
      if (_usePagedMode(g, screenW)) {
        final pIdx = _findPageForBlock(hit.paragraphIndex);
        final dual = _isDualSpread(g, screenW);
        _jumpToSpread(dual ? (pIdx ~/ 2) : pIdx);
      } else {
        final ctx =
            _streamBlockKeys['${hit.chapterIndex}_${hit.paragraphIndex}']
                ?.currentContext;
        if (ctx != null) {
          Scrollable.ensureVisible(
            ctx,
            alignment: 0.25,
            duration: const Duration(milliseconds: 240),
            curve: Curves.easeOutCubic,
          );
        } else {
          await _loadChapter(
            hit.chapterIndex,
            targetBlockIndex: hit.paragraphIndex,
            preservePreview: true,
          );
        }
      }
    } else {
      await _loadChapter(
        hit.chapterIndex,
        targetBlockIndex: hit.paragraphIndex,
        preservePreview: true,
      );
    }
  }

  Future<void> _returnToOriginFromPreview() async {
    final origin = _originSnap;
    setState(() {
      _inSearchPreview = false;
      _originSnap = null;
      _previewHits = const [];
      _previewHitIdx = 0;
      _highlightQuery = '';
    });
    if (origin != null) {
      if (origin.chapterIndex == _chapterIndex) {
        final g = widget.appState.global;
        final screenW = MediaQuery.sizeOf(context).width;
        if (_usePagedMode(g, screenW)) {
          _jumpToSpread(origin.spreadIdx);
        } else if (_scrollCtrl.hasClients) {
          _jumpToChapterRatioInScroll(origin.chapterIndex, origin.scrollRatio);
        }
      } else {
        await _loadChapter(
          origin.chapterIndex,
          scrollRatio: origin.scrollRatio,
        );
      }
    }
    _showToast('已返回原阅读位置');
  }

  void _commitPreviewAsProgress() {
    final toc = _toc;
    final targetGroupId = toc != null
        ? _resolvedExtrasFor(toc).chapterToGroupId[_chapterIndex]
        : _activeExtraGroupId;
    setState(() {
      _activeExtraGroupId = targetGroupId;
      _inSearchPreview = false;
      _originSnap = null;
      _previewHits = const [];
      _previewHitIdx = 0;
      _highlightQuery = '';
    });
    _persistProgressNow();
    _showToast('已更新阅读进度至当前位置');
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Navigation & Sheets (`详情` / `目录` / `日夜切换`)
  // ─────────────────────────────────────────────────────────────────────────

  Future<void> _openDetailFromHud() async {
    setState(() {
      _showHud = false;
      _panel = _FloatingPanel.main;
    });
    _beginExitImmersive();
    final res = await Navigator.of(context).push<NovelJumpResult>(
      MaterialPageRoute(
        builder: (_) => NovelDetailPage(
          novel: widget.novel,
          appState: widget.appState,
          music: widget.music,
          fromReader: true,
          initialExtraGroupId: _activeExtraGroupId,
        ),
      ),
    );
    if (!mounted) return;
    _frozenMediaPadding = null;
    _frozenMediaViewPadding = null;
    WindowChrome.setImmersive(true);
    if (res != null) {
      if (res.highlightText != null && res.highlightText!.isNotEmpty) {
        setState(() => _highlightQuery = res.highlightText!);
        _bookmarkHighlightTimer?.cancel();
        _bookmarkHighlightTimer = Timer(const Duration(seconds: 5), () {
          if (mounted && !_inSearchPreview) {
            setState(() => _highlightQuery = '');
          }
        });
      }
      await _switchScopeAndLoad(
        res.extraGroupId,
        res.chapterIndex,
        scrollRatio: res.scrollRatio,
      );
    }
  }

  void _openTocSheet(
    NovelReaderPalette pal, {
    String? initialScopeGroupId,
  }) {
    final toc = _toc;
    if (toc == null) return;
    setState(() {
      _showHud = false;
      _panel = _FloatingPanel.main;
    });
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => NovelTocSheet(
        novel: widget.novel,
        toc: toc,
        appState: widget.appState,
        palette: pal,
        currentChapterIndex: _chapterIndex,
        currentChapterProgress: _currentChapterProgressValue(),
        activeExtraGroupId: _activeExtraGroupId,
        initialScopeGroupId: initialScopeGroupId,
        convertText: _convertText,
        onPickChapter: (idx) {
          if (_inSearchPreview) {
            setState(() {
              _inSearchPreview = false;
              _originSnap = null;
              _previewHits = const [];
              _highlightQuery = '';
            });
          }
          _loadChapter(idx, scrollRatio: 0.0);
        },
        onPickScopedChapter: (idx, gid) {
          if (_inSearchPreview) {
            setState(() {
              _inSearchPreview = false;
              _originSnap = null;
              _previewHits = const [];
              _highlightQuery = '';
            });
          }
          double ratio = 0.0;
          if (gid != _activeExtraGroupId) {
            final saved = gid == null
                ? widget.appState.novelProgress[widget.novel.id]
                : widget.appState.novelExtraProgressFor(widget.novel.id, gid);
            if (saved != null && saved.chapterIndex == idx) {
              ratio = saved.scrollRatio;
            }
          }
          _switchScopeAndLoad(gid, idx, scrollRatio: ratio);
        },
        onPickBookmark: (bm) {
          if (bm.snippet.isNotEmpty) {
            setState(() => _highlightQuery = bm.snippet);
            _bookmarkHighlightTimer?.cancel();
            _bookmarkHighlightTimer = Timer(const Duration(seconds: 5), () {
              if (mounted && !_inSearchPreview) {
                setState(() => _highlightQuery = '');
              }
            });
          }
          final targetGid = _resolvedExtrasFor(toc).chapterToGroupId[bm.chapterIndex];
          _switchScopeAndLoad(
            targetGid,
            bm.chapterIndex,
            scrollRatio: bm.scrollRatio,
          );
        },
        onRenameBookmark: _renameBookmark,
        onPickSearchMatch: ({
          required hits,
          required tappedIndex,
          required query,
          required scope,
        }) {
          _enterSearchPreview(
            hits: hits,
            tappedIndex: tappedIndex,
            query: query,
            scope: scope,
          );
        },
      ),
    );
  }

  void _toggleDayNight() {
    final g = widget.appState.global;
    final cur = NovelReaderPalette.byId(g.novelThemeId);
    if (cur.isDark) {
      final target = g.novelLastLightThemeId.isNotEmpty
          ? g.novelLastLightThemeId
          : 'paper';
      widget.appState.updateGlobal(
        g.copyWith(
          novelThemeId: target,
          novelLastDarkThemeId: cur.id,
        ),
      );
    } else {
      final target =
          g.novelLastDarkThemeId.isNotEmpty ? g.novelLastDarkThemeId : 'ink';
      widget.appState.updateGlobal(
        g.copyWith(
          novelThemeId: target,
          novelLastLightThemeId: cur.id,
        ),
      );
    }
  }

  void _selectBackgroundTheme(NovelReaderPalette next) {
    final g = widget.appState.global;
    widget.appState.updateGlobal(
      g.copyWith(
        novelThemeId: next.id,
        novelLastLightThemeId: next.isDark ? g.novelLastLightThemeId : next.id,
        novelLastDarkThemeId: next.isDark ? next.id : g.novelLastDarkThemeId,
      ),
    );
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Inline Images (EPUB Embedded / Data URI Images)
  // ─────────────────────────────────────────────────────────────────────────

  void _ensureImageLoaded(String imageRef) {
    if (_imageCache.containsKey(imageRef) || _imageLoading.contains(imageRef)) {
      return;
    }
    if (NovelSessionCache.instance.hasImage(widget.novel, imageRef)) {
      _imageCache[imageRef] =
          NovelSessionCache.instance.peekImage(widget.novel, imageRef);
      return;
    }
    _imageLoading.add(imageRef);
    rust
        .getNovelImage(
          absPath: widget.novel.absPath,
          format: widget.novel.format,
          imageRef: imageRef,
        )
        .then((bytes) {
      _imageLoading.remove(imageRef);
      _imageCache[imageRef] = bytes;
      NovelSessionCache.instance.putImage(widget.novel, imageRef, bytes);
      if (mounted) setState(() {});
    }).catchError((_) {
      _imageLoading.remove(imageRef);
      _imageCache[imageRef] = null;
      NovelSessionCache.instance.putImage(widget.novel, imageRef, null);
      if (mounted) setState(() {});
    });
  }

  void _openImageLightbox(Uint8List bytes, String alt) {
    _suppressTapUntil = DateTime.now().add(const Duration(milliseconds: 220));
    showDialog(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.92),
      builder: (ctx) => Scaffold(
        backgroundColor: Colors.transparent,
        appBar: AppBar(
          backgroundColor: Colors.transparent,
          foregroundColor: Colors.white,
          elevation: 0,
          title: alt.isNotEmpty
              ? Text(alt, style: const TextStyle(fontSize: 14))
              : null,
        ),
        body: Center(
          child: InteractiveViewer(
            minScale: 0.8,
            maxScale: 4.5,
            child: Image.memory(bytes, fit: BoxFit.contain),
          ),
        ),
      ),
    );
  }

  Widget _buildInlineImage(String imageRef, String alt, NovelReaderPalette pal) {
    _ensureImageLoaded(imageRef);
    final bytes = _imageCache[imageRef];
    if (bytes == null) {
      if (_imageLoading.contains(imageRef)) {
        return Container(
          height: 150,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: pal.surface.withValues(alpha: 0.5),
            borderRadius: BorderRadius.circular(12),
          ),
          child: SizedBox(
            width: 22,
            height: 22,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: pal.muted,
            ),
          ),
        );
      }
      return const SizedBox.shrink();
    }
    return Listener(
      onPointerDown: (_) {
        _suppressTapUntil =
            DateTime.now().add(const Duration(milliseconds: 350));
      },
      child: GestureDetector(
        onTap: () => _openImageLightbox(bytes, alt),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 360),
                child: Image.memory(bytes, fit: BoxFit.contain),
              ),
            ),
            if (alt.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  alt,
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 12, color: pal.muted),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildHighlightedText(String text, TextStyle style) {
    final q = _convertText(_highlightQuery).trim();
    if (q.isEmpty) return Text(text, style: style);
    final lower = text.toLowerCase();
    final qLower = q.toLowerCase();
    final spans = <TextSpan>[];
    var start = 0;
    while (true) {
      final idx = lower.indexOf(qLower, start);
      if (idx < 0) {
        if (start < text.length) {
          spans.add(TextSpan(text: text.substring(start)));
        }
        break;
      }
      if (idx > start) {
        spans.add(TextSpan(text: text.substring(start, idx)));
      }
      spans.add(
        TextSpan(
          text: text.substring(idx, idx + q.length),
          style: TextStyle(
            backgroundColor: const Color(0xFFFFB300).withValues(alpha: 0.34),
            fontWeight: FontWeight.w600,
          ),
        ),
      );
      start = idx + q.length;
    }
    return Text.rich(TextSpan(style: style, children: spans));
  }

  // ─────────────────────────────────────────────────────────────────────────
  // SelectionArea Wrapper (Custom 2-Button Menu: `添加书签` & `复制`)
  // ─────────────────────────────────────────────────────────────────────────

  Widget _wrapWithSelection(Widget child, NovelReaderPalette pal) {
    return SelectionArea(
      onSelectionChanged: (SelectedContent? content) {
        _selectedText = content?.plainText.trim() ?? '';
      },
      contextMenuBuilder: (ctx, selectableRegionState) {
        return AdaptiveTextSelectionToolbar.buttonItems(
          anchors: selectableRegionState.contextMenuAnchors,
          buttonItems: [
            ContextMenuButtonItem(
              label: '添加书签',
              onPressed: () {
                final text = _selectedText;
                selectableRegionState.hideToolbar();
                selectableRegionState.clearSelection();
                _selectedText = '';
                _openAddBookmarkDialog(text);
              },
            ),
            ContextMenuButtonItem(
              label: '复制',
              onPressed: () {
                final text = _selectedText;
                selectableRegionState.hideToolbar();
                selectableRegionState.clearSelection();
                _selectedText = '';
                if (text.isNotEmpty) {
                  Clipboard.setData(ClipboardData(text: text));
                  _showToast('已复制');
                }
              },
            ),
          ],
        );
      },
      child: child,
    );
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Renderers: Scroll View & Paged Spread View (Slide / Cover / None)
  // ─────────────────────────────────────────────────────────────────────────

  Widget _buildChapterBlockWidget({
    required NovelChapterContent ch,
    required List<NovelContentBlock> blocks,
    required int itemIdx,
    required GlobalSettings g,
    required NovelReaderPalette pal,
    required TextStyle textStyle,
    required double paraGap,
    required bool isFirstChapterOfBook,
    required bool isLastChapterOfBook,
  }) {
    // item 0: chapter title (with subtle top editorial divider when continuing from previous chapter)
    if (itemIdx == 0) {
      return Padding(
        padding: EdgeInsets.only(
          top: isFirstChapterOfBook ? 0 : 12,
          bottom: 22,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (!isFirstChapterOfBook)
              Padding(
                padding: const EdgeInsets.only(bottom: 24),
                child: Row(
                  children: [
                    Expanded(
                      child: Container(
                        height: 0.6,
                        color: pal.muted.withValues(alpha: 0.22),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      child: Text(
                        '·',
                        style: TextStyle(
                          fontSize: 16,
                          color: pal.muted.withValues(alpha: 0.5),
                        ),
                      ),
                    ),
                    Expanded(
                      child: Container(
                        height: 0.6,
                        color: pal.muted.withValues(alpha: 0.22),
                      ),
                    ),
                  ],
                ),
              ),
            Text(
              _convertText(formatUnifiedChapterTitle(ch.title)),
              style: textStyle.copyWith(
                fontSize: g.novelFontSize + 5,
                fontWeight: FontWeight.w700,
                fontFeatures: kTabularFigures,
                height: 1.4,
              ),
            ),
          ],
        ),
      );
    }

    // last item: breathing gap before next chapter, or scoped end footer
    if (itemIdx == blocks.length + 1) {
      if (isLastChapterOfBook) {
        final extraName = _activeExtraGroupName();
        final toc = _toc;
        final resolved = toc != null ? _resolvedExtrasFor(toc) : null;
        final showExtrasJump =
            extraName == null && resolved != null && resolved.hasGroups;
        return Padding(
          padding: const EdgeInsets.only(top: 32, bottom: 72),
          child: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  extraName != null
                      ? '— $extraName 完 —'
                      : (showExtrasJump ? '— 正文完 —' : '— 全文完 —'),
                  style: TextStyle(fontSize: 13, color: pal.muted),
                ),
                if (showExtrasJump) ...[
                  const SizedBox(height: 10),
                  TextButton.icon(
                    onPressed: () => _openTocSheet(
                      pal,
                      initialScopeGroupId: resolved.groups.first.group.id,
                    ),
                    style: TextButton.styleFrom(
                      foregroundColor: Theme.of(context).colorScheme.primary,
                      visualDensity: VisualDensity.compact,
                    ),
                    icon: const Icon(Icons.auto_stories_outlined, size: 15),
                    label: Text(
                      '查看番外（${resolved.extraCount} 章）',
                      style: const TextStyle(fontSize: 12.5),
                    ),
                  ),
                ],
              ],
            ),
          ),
        );
      }
      return const SizedBox(height: 36);
    }

    final bIdx = itemIdx - 1;
    final b = blocks[bIdx];
    final bKey =
        _streamBlockKeys.putIfAbsent('${ch.index}_$bIdx', () => GlobalKey());

    if (b.kind == 'image') {
      return KeyedSubtree(
        key: bKey,
        child: Padding(
          padding: EdgeInsets.only(bottom: paraGap + 4),
          child: Center(
            child: _buildInlineImage(b.value, _convertText(b.alt), pal),
          ),
        ),
      );
    }

    if (b.kind == 'divider') {
      return KeyedSubtree(
        key: bKey,
        child: Padding(
          padding: EdgeInsets.symmetric(vertical: paraGap + 6),
          child: Center(
            child: Text(
              '·   ·   ·',
              style: TextStyle(
                fontSize: 14,
                letterSpacing: 4,
                color: pal.muted.withValues(alpha: 0.7),
              ),
            ),
          ),
        ),
      );
    }

    if (b.kind == 'heading') {
      return KeyedSubtree(
        key: bKey,
        child: Padding(
          padding: EdgeInsets.only(top: 10, bottom: paraGap),
          child: _buildHighlightedText(
            _convertText(b.value),
            textStyle.copyWith(
              fontSize: g.novelFontSize + 2,
              fontWeight: FontWeight.w600,
              height: 1.45,
            ),
          ),
        ),
      );
    }

    if (b.kind == 'quote') {
      return KeyedSubtree(
        key: bKey,
        child: Container(
          margin: EdgeInsets.only(bottom: paraGap),
          padding: const EdgeInsets.fromLTRB(12, 6, 8, 6),
          decoration: BoxDecoration(
            border: Border(
              left: BorderSide(
                color: pal.muted.withValues(alpha: 0.45),
                width: 2.5,
              ),
            ),
          ),
          child: _buildHighlightedText(
            _convertText(b.value),
            textStyle.copyWith(
              fontSize: math.max(13.0, g.novelFontSize - 1),
              color: pal.muted,
            ),
          ),
        ),
      );
    }

    final display =
        '${g.novelFirstLineIndent ? "　　" : ""}${_convertText(b.value)}';
    return KeyedSubtree(
      key: bKey,
      child: Padding(
        padding: EdgeInsets.only(bottom: paraGap),
        child: _buildHighlightedText(display, textStyle),
      ),
    );
  }

  Widget _buildChapterSliver({
    required NovelChapterContent ch,
    required GlobalSettings g,
    required NovelReaderPalette pal,
    required TextStyle textStyle,
    required double topPad,
    required bool reversedGrowth,
    Key? sliverKey,
  }) {
    final blocks = ch.blocks.isNotEmpty
        ? ch.blocks
        : ch.paragraphs
            .map((p) => NovelContentBlock(kind: 'text', value: p, alt: ''))
            .toList();
    final paraGap = g.novelFontSize * g.novelParagraphSpacing;
    final isFirst = _isFirstInScope(ch.index);
    final isLast = _isLastInScope(ch.index);
    final itemCount = blocks.length + 2;

    // For normal chapters (<= 240 blocks), use exact-height SliverToBoxAdapter(Column)
    // so RenderSliver.geometry.scrollExtent is 100% exact on Frame 1 -> 0.00px restore drift!
    // Also keeps child order upright automatically even for chapters placed before `center`.
    if (blocks.length <= 240) {
      return SliverPadding(
        key: sliverKey,
        padding: EdgeInsets.fromLTRB(
          g.novelHorizontalPadding,
          isFirst ? topPad : 0,
          g.novelHorizontalPadding,
          0,
        ),
        sliver: SliverToBoxAdapter(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (var itemIdx = 0; itemIdx < itemCount; itemIdx++)
                _buildChapterBlockWidget(
                  ch: ch,
                  blocks: blocks,
                  itemIdx: itemIdx,
                  g: g,
                  pal: pal,
                  textStyle: textStyle,
                  paraGap: paraGap,
                  isFirstChapterOfBook: isFirst,
                  isLastChapterOfBook: isLast,
                ),
            ],
          ),
        ),
      );
    }

    return SliverPadding(
      key: sliverKey,
      padding: EdgeInsets.fromLTRB(
        g.novelHorizontalPadding,
        isFirst ? topPad : 0,
        g.novelHorizontalPadding,
        0,
      ),
      sliver: SliverList.builder(
        itemCount: itemCount,
        itemBuilder: (_, rawIdx) {
          // For slivers placed before `center`, Flutter lays out upward from bottom to top,
          // so reversing the index keeps reading order natural (title at top, last para at bottom).
          final itemIdx = reversedGrowth ? (itemCount - 1 - rawIdx) : rawIdx;
          return _buildChapterBlockWidget(
            ch: ch,
            blocks: blocks,
            itemIdx: itemIdx,
            g: g,
            pal: pal,
            textStyle: textStyle,
            paraGap: paraGap,
            isFirstChapterOfBook: isFirst,
            isLastChapterOfBook: isLast,
          );
        },
      ),
    );
  }

  Widget _buildScrollView(
    NovelChapterContent ch,
    GlobalSettings g,
    NovelReaderPalette pal,
    TextStyle textStyle,
  ) {
    const topPad = 14.0;
    final forwardList =
        _fromAnchorChapters.isNotEmpty ? _fromAnchorChapters : [ch];

    // Ensure every loaded chapter has a stable GlobalKey for RenderSliver geometry measurement
    for (var i = 0; i < forwardList.length; i++) {
      final c = forwardList[i];
      if (i == 0) {
        _chapterSliverKeys[c.index] = _centerSliverKey;
      } else {
        _chapterSliverKeys.putIfAbsent(c.index, () => GlobalKey());
      }
    }
    for (final c in _beforeChapters) {
      _chapterSliverKeys.putIfAbsent(c.index, () => GlobalKey());
    }

    return _wrapWithSelection(
      Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 780),
          child: ScrollConfiguration(
            behavior:
                ScrollConfiguration.of(context).copyWith(scrollbars: false),
            child: NotificationListener<ScrollNotification>(
              onNotification: (n) {
                if (n is ScrollEndNotification) {
                  _maybePruneAndReanchorScrollWindow();
                }
                return false;
              },
              child: CustomScrollView(
                key: ValueKey('stream_$_streamGeneration'),
                controller: _scrollCtrl,
                center: _centerSliverKey,
                scrollCacheExtent: const ScrollCacheExtent.pixels(1200),
                physics: const AlwaysScrollableScrollPhysics(
                  parent: BouncingScrollPhysics(),
                ),
                slivers: [
                  // Chapters BEFORE anchor (growing upward from center -> ZERO scroll jump!)
                  for (final prev in _beforeChapters)
                    _buildChapterSliver(
                      ch: prev,
                      g: g,
                      pal: pal,
                      textStyle: textStyle,
                      topPad: topPad,
                      reversedGrowth: true,
                      sliverKey: _chapterSliverKeys[prev.index],
                    ),

                  // Anchor chapter (`center`) + seamlessly appended subsequent chapters
                  for (var i = 0; i < forwardList.length; i++)
                    _buildChapterSliver(
                      ch: forwardList[i],
                      g: g,
                      pal: pal,
                      textStyle: textStyle,
                      topPad: topPad,
                      reversedGrowth: false,
                      sliverKey: i == 0
                          ? _centerSliverKey
                          : _chapterSliverKeys[forwardList[i].index],
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
      pal,
    );
  }

  Widget _buildSinglePageColumn(
    List<_PageItem> items,
    GlobalSettings g,
    NovelReaderPalette pal,
    TextStyle baseTextStyle,
  ) {
    final paraGap = g.novelFontSize * g.novelParagraphSpacing;
    final titleStyle = baseTextStyle.copyWith(
      fontSize: g.novelFontSize + 5,
      fontWeight: FontWeight.w700,
      height: 1.4,
    );
    final headingStyle = baseTextStyle.copyWith(
      fontSize: g.novelFontSize + 2,
      fontWeight: FontWeight.w600,
      height: 1.45,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final item in items)
          if (item.kind == 'title')
            Padding(
              padding: const EdgeInsets.only(bottom: 22),
              child: Text(item.text, style: titleStyle),
            )
          else if (item.kind == 'image')
            Padding(
              padding: EdgeInsets.only(bottom: paraGap),
              child: Center(
                child: _buildInlineImage(item.text, item.alt, pal),
              ),
            )
          else if (item.kind == 'divider')
            Padding(
              padding: EdgeInsets.only(bottom: paraGap),
              child: Center(
                child: Text(
                  '·   ·   ·',
                  style: TextStyle(
                    fontSize: 14,
                    letterSpacing: 4,
                    color: pal.muted.withValues(alpha: 0.7),
                  ),
                ),
              ),
            )
          else if (item.kind == 'heading')
            Padding(
              padding: EdgeInsets.only(bottom: paraGap),
              child: _buildHighlightedText(item.text, headingStyle),
            )
          else if (item.kind == 'quote')
            Container(
              margin: EdgeInsets.only(bottom: paraGap),
              padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
              decoration: BoxDecoration(
                border: Border(
                  left: BorderSide(
                    color: pal.muted.withValues(alpha: 0.45),
                    width: 2.5,
                  ),
                ),
              ),
              child: _buildHighlightedText(
                item.text,
                baseTextStyle.copyWith(
                  fontSize: math.max(13.0, g.novelFontSize - 1),
                  color: pal.muted,
                ),
              ),
            )
          else
            Padding(
              padding: EdgeInsets.only(bottom: paraGap),
              child: _buildHighlightedText(item.text, baseTextStyle),
            ),
      ],
    );
  }

  Widget _buildSpreadWidget({
    required int spreadIdx,
    required bool dual,
    required double colGap,
    required double colWidth,
    required double topPad,
    required double bottomPad,
    required double horizPad,
    required GlobalSettings g,
    required NovelReaderPalette pal,
    required TextStyle textStyle,
  }) {
    final Widget inner;
    if (dual) {
      final leftIdx = spreadIdx * 2;
      final rightIdx = leftIdx + 1;
      inner = Padding(
        padding: EdgeInsets.fromLTRB(horizPad, topPad, horizPad, bottomPad),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: leftIdx < _pages.length
                  ? _buildSinglePageColumn(_pages[leftIdx], g, pal, textStyle)
                  : const SizedBox.shrink(),
            ),
            Container(
              width: 1,
              margin: EdgeInsets.symmetric(horizontal: colGap / 2),
              color: pal.muted.withValues(alpha: 0.14),
            ),
            Expanded(
              child: rightIdx < _pages.length
                  ? _buildSinglePageColumn(_pages[rightIdx], g, pal, textStyle)
                  : const SizedBox.shrink(),
            ),
          ],
        ),
      );
    } else {
      inner = Container(
        padding: EdgeInsets.fromLTRB(horizPad, topPad, horizPad, bottomPad),
        alignment: Alignment.topCenter,
        child: SizedBox(
          width: colWidth,
          child: spreadIdx < _pages.length
              ? _buildSinglePageColumn(_pages[spreadIdx], g, pal, textStyle)
              : const SizedBox.shrink(),
        ),
      );
    }
    return Container(
      color: pal.bg,
      child: CustomPaint(
        painter: _ReaderTexturePainter(
          texture: pal.texture,
          inkColor: pal.text,
        ),
        child: inner,
      ),
    );
  }

  Widget _buildPagedView(
    NovelChapterContent ch,
    GlobalSettings g,
    NovelReaderPalette pal,
    TextStyle textStyle,
  ) {
    final mode = _effectivePageMode(g);
    return LayoutBuilder(
      builder: (context, constraints) {
        final screenW = constraints.maxWidth;
        final dual = _isDualSpread(g, screenW);
        const topPad = 14.0;
        const bottomPad = 24.0;
        final horizPad = g.novelHorizontalPadding;
        final colGap = dual ? 44.0 : 0.0;
        final colWidth = dual
            ? math.max(160.0, (screenW - horizPad * 2 - colGap) / 2)
            : math.min(720.0, math.max(160.0, screenW - horizPad * 2));
        final colHeight = math.max(160.0, constraints.maxHeight - topPad - bottomPad);

        _ensurePaginatedLayout(
          colWidth: colWidth,
          colHeight: colHeight,
          g: g,
          baseTextStyle: textStyle,
        );

        final totalSpreads = _totalSpreads(dual);
        Widget buildSpread(int idx) => _buildSpreadWidget(
              spreadIdx: idx,
              dual: dual,
              colGap: colGap,
              colWidth: colWidth,
              topPad: topPad,
              bottomPad: bottomPad,
              horizPad: horizPad,
              g: g,
              pal: pal,
              textStyle: textStyle,
            );

        // Mode 1: `cover` (authentic top-page card peel with drop shadow!)
        if (mode == 'cover') {
          final isTransitioning = _coverDragPx != 0.0 || _coverAnimCtrl.isAnimating;
          final bool peelingPrev = _coverPendingDelta < 0 ||
              (_coverPendingDelta == 0 && _coverDragPx > 0);
          final int underIdx = peelingPrev
              ? _currentSpreadIdx
              : math.min(totalSpreads - 1, _currentSpreadIdx + 1);
          final int topIdx = peelingPrev
              ? math.max(0, _currentSpreadIdx - 1)
              : _currentSpreadIdx;
          final double topOffsetX = peelingPrev
              ? (_coverPendingDelta < 0 ? _coverDragPx : -screenW + _coverDragPx)
              : _coverDragPx;

          return GestureDetector(
            behavior: HitTestBehavior.translucent,
            onHorizontalDragStart: (_) {
              if (_selectedText.isNotEmpty) return;
              if (_coverAnimCtrl.isAnimating) _coverAnimCtrl.stop();
              _coverPendingDelta = 0;
            },
            onHorizontalDragUpdate: (d) {
              if (_selectedText.isNotEmpty) return;
              setState(() {
                _coverDragPx = (_coverDragPx + d.delta.dx)
                    .clamp(-screenW, screenW);
              });
            },
            onHorizontalDragEnd: (d) {
              if (_selectedText.isNotEmpty) return;
              final vx = d.primaryVelocity ?? 0.0;
              if (_coverDragPx < -screenW * 0.16 || vx < -320) {
                if (_currentSpreadIdx < totalSpreads - 1) {
                  _coverPendingDelta = 1;
                  _coverAnimStartPx = _coverDragPx;
                  _coverAnimEndPx = -screenW;
                  _coverAnimCtrl.forward(from: 0.0);
                } else {
                  setState(() => _coverDragPx = 0.0);
                  _goNextChapter();
                }
              } else if (_coverDragPx > screenW * 0.16 || vx > 320) {
                if (_currentSpreadIdx > 0) {
                  _coverPendingDelta = -1;
                  _coverAnimStartPx = -screenW + _coverDragPx;
                  _coverAnimEndPx = 0.0;
                  _coverAnimCtrl.forward(from: 0.0);
                } else {
                  setState(() => _coverDragPx = 0.0);
                  _goPrevChapter(jumpToEnd: true);
                }
              } else {
                _coverPendingDelta = 0;
                _coverAnimStartPx = _coverDragPx;
                _coverAnimEndPx = 0.0;
                _coverAnimCtrl.forward(from: 0.0);
              }
            },
            child: Stack(
              fit: StackFit.expand,
              children: [
                if (isTransitioning)
                  Positioned.fill(child: buildSpread(underIdx)),
                Positioned.fill(
                  child: isTransitioning
                      ? Transform.translate(
                          offset: Offset(topOffsetX, 0),
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              boxShadow: [
                                BoxShadow(
                                  color: Colors.black.withValues(alpha: 0.28),
                                  blurRadius: 18,
                                  offset: const Offset(6, 0),
                                ),
                              ],
                            ),
                            child: buildSpread(topIdx),
                          ),
                        )
                      : _wrapWithSelection(buildSpread(_currentSpreadIdx), pal),
                ),
              ],
            ),
          );
        }

        // Mode 2: `none` (instant zero-animation page flip + swipe support)
        if (mode == 'none') {
          double swipeAccum = 0.0;
          return GestureDetector(
            behavior: HitTestBehavior.translucent,
            onHorizontalDragStart: (_) => swipeAccum = 0.0,
            onHorizontalDragUpdate: (d) {
              if (_selectedText.isNotEmpty) return;
              swipeAccum += d.delta.dx;
            },
            onHorizontalDragEnd: (d) {
              if (_selectedText.isNotEmpty) return;
              final vx = d.primaryVelocity ?? 0.0;
              if (swipeAccum < -42 || vx < -280) {
                _turnPageForward();
              } else if (swipeAccum > 42 || vx > 280) {
                _turnPageBackward();
              }
            },
            child: _wrapWithSelection(buildSpread(_currentSpreadIdx), pal),
          );
        }

        // Mode 3: `slide` (silky horizontal PageView)
        final ctrl = _pageCtrl ??= PageController(initialPage: _currentSpreadIdx);
        return NotificationListener<ScrollNotification>(
          onNotification: (n) {
            if (n is OverscrollNotification && !_turningChapter) {
              if (n.overscroll > 26 && _currentSpreadIdx >= totalSpreads - 1) {
                _goNextChapter();
              } else if (n.overscroll < -26 && _currentSpreadIdx <= 0) {
                _goPrevChapter(jumpToEnd: true);
              }
            }
            return false;
          },
          child: PageView.builder(
            controller: ctrl,
            physics: const BouncingScrollPhysics(),
            itemCount: totalSpreads,
            onPageChanged: (i) {
              setState(() => _currentSpreadIdx = i);
              _scheduleSaveProgress();
            },
            itemBuilder: (_, spreadIdx) =>
                _wrapWithSelection(buildSpread(spreadIdx), pal),
          ),
        );
      },
    );
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Minimalist Top-Only Reading Status Bar (Chapter · Chapter% | Clock · Battery)
  // ─────────────────────────────────────────────────────────────────────────

  Widget _buildTopOnlyStatusBar(
    NovelReaderPalette pal,
    GlobalSettings g,
  ) {
    final rawChTitle = _convertText(
      _chapter != null
          ? formatUnifiedChapterTitle(_chapter!.title)
          : widget.novel.title,
    );
    final extraName = _activeExtraGroupName();
    final chTitle = extraName != null ? '番外 · $extraName · $rawChTitle' : rawChTitle;
    final pct = (_currentChapterProgressValue() * 100).round();
    final mutedColor = pal.muted.withValues(alpha: 0.82);

    return IgnorePointer(
      child: Container(
        decoration: BoxDecoration(
          color: pal.bg,
          border: Border(
            bottom: BorderSide(
              color: pal.muted.withValues(alpha: 0.12),
              width: 0.5,
            ),
          ),
        ),
        child: SafeArea(
          bottom: false,
          child: Container(
            height: 30,
            padding: EdgeInsets.symmetric(
              horizontal: math.max(16.0, g.novelHorizontalPadding),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: Text(
                          chTitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11.5, color: mutedColor),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        '$pct%',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: mutedColor,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                Text(
                  _clockLabel,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: mutedColor,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
                if (_batteryInfo != null) ...[
                  const SizedBox(width: 6),
                  _BatteryBadge(
                    level: _batteryInfo!.level,
                    charging: _batteryInfo!.charging,
                    color: mutedColor,
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Top Slide-Down Bar (Strictly `< 返回` + `日/夜` Toggle)
  // ─────────────────────────────────────────────────────────────────────────

  Widget _buildTopSlideBar(NovelReaderPalette pal) {
    return AnimatedPositioned(
      duration: AioMotion.fast,
      curve: AioMotion.smooth,
      top: _showHud ? 0 : -110,
      left: 0,
      right: 0,
      child: Material(
        color: pal.surface.withValues(alpha: 0.96),
        elevation: 1,
        child: SafeArea(
          bottom: false,
          child: SizedBox(
            height: 52,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              child: Row(
                children: [
                  TextButton.icon(
                    onPressed: _exitReader,
                    style: TextButton.styleFrom(
                      foregroundColor: pal.text,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                    ),
                    icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 17),
                    label: const Text(
                      '返回',
                      style:
                          TextStyle(fontSize: 14.5, fontWeight: FontWeight.w500),
                    ),
                  ),
                  const Spacer(),
                  ReaderMusicTopButton(
                    appState: widget.appState,
                    music: widget.music,
                    iconColor: pal.text,
                    onAfterSheetClosed: () {
                      if (Platform.isAndroid) {
                        WindowChrome.setImmersive(true);
                      }
                    },
                  ),
                  IconButton(
                    tooltip: pal.isDark ? '切换日间背景' : '切换夜间背景',
                    onPressed: _toggleDayNight,
                    icon: Icon(
                      pal.isDark
                          ? Icons.light_mode_outlined
                          : Icons.dark_mode_outlined,
                      size: 21,
                      color: pal.text,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Bottom Floating Rounded Card (Main / Settings / More Typography)
  // ─────────────────────────────────────────────────────────────────────────

  Widget _buildFloatingCardOverlay(
    NovelReaderPalette pal,
    GlobalSettings g,
  ) {
    final screenW = MediaQuery.sizeOf(context).width;
    final accent = Theme.of(context).colorScheme.primary;
    final usePaged = _usePagedMode(g, screenW);
    final totalSpreads = _totalSpreads(_isDualSpread(g, screenW));
    final sliderVal =
        _draggingProgress ? _dragProgressVal : _currentChapterProgressValue();

    String dragTooltipLabel() {
      if (usePaged) {
        final p =
            (sliderVal * math.max(0, totalSpreads - 1)).round() + 1;
        return '本章第 $p / $totalSpreads 页';
      }
      return '本章 ${(sliderVal * 100).round()}%';
    }

    return AnimatedPositioned(
      duration: AioMotion.medium,
      curve: AioMotion.smooth,
      left: 16,
      right: 16,
      bottom: _showHud ? 16 : -540,
      child: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_draggingProgress && _panel == _FloatingPanel.main)
                  Container(
                    margin: const EdgeInsets.only(bottom: 10),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 6,
                    ),
                    decoration: BoxDecoration(
                      color: pal.surface.withValues(alpha: 0.96),
                      borderRadius: BorderRadius.circular(18),
                      border: Border.all(
                        color: pal.muted.withValues(alpha: 0.22),
                      ),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.16),
                          blurRadius: 14,
                          offset: const Offset(0, 4),
                        ),
                      ],
                    ),
                    child: Text(
                      dragTooltipLabel(),
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: pal.text,
                      ),
                    ),
                  ),
                Material(
                  color: pal.surface.withValues(alpha: 0.97),
                  elevation: 10,
                  shadowColor: Colors.black.withValues(alpha: 0.26),
                  borderRadius: BorderRadius.circular(24),
                  clipBehavior: Clip.antiAlias,
                  child: Container(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(24),
                      border: Border.all(
                        color: pal.muted.withValues(alpha: 0.18),
                      ),
                    ),
                    child: AnimatedSize(
                      duration: AioMotion.fast,
                      curve: AioMotion.smooth,
                      alignment: Alignment.bottomCenter,
                      child: switch (_panel) {
                        _FloatingPanel.main => _buildMainFloatingContent(
                            pal,
                            accent,
                            sliderVal,
                            usePaged,
                            totalSpreads,
                          ),
                        _FloatingPanel.settings =>
                          _buildSettingsFloatingContent(pal, g, accent),
                        _FloatingPanel.more =>
                          _buildMoreTypographyContent(pal, g, accent, screenW),
                      },
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildMainFloatingContent(
    NovelReaderPalette pal,
    Color accent,
    double sliderVal,
    bool usePaged,
    int totalSpreads,
  ) {
    final hasPrev = _prevScopeChapter(_chapterIndex) != null;
    final hasNext = _nextScopeChapter(_chapterIndex) != null;

    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Upper Row: Prev Chapter — Draggable In-Chapter Slider — Next Chapter
          Row(
            children: [
              TextButton(
                onPressed: hasPrev ? _goPrevChapter : null,
                style: TextButton.styleFrom(
                  foregroundColor: pal.text,
                  disabledForegroundColor: pal.muted.withValues(alpha: 0.4),
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  minimumSize: const Size(54, 34),
                ),
                child: const Text('上一章', style: TextStyle(fontSize: 12.5)),
              ),
              Expanded(
                child: SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 3.2,
                    thumbShape: const RoundSliderThumbShape(
                      enabledThumbRadius: 7,
                    ),
                    overlayShape: const RoundSliderOverlayShape(
                      overlayRadius: 15,
                    ),
                    activeTrackColor: accent,
                    inactiveTrackColor: pal.muted.withValues(alpha: 0.24),
                    thumbColor: accent,
                  ),
                  child: Slider(
                    value: sliderVal.clamp(0.0, 1.0),
                    onChangeStart: (v) {
                      setState(() {
                        _draggingProgress = true;
                        _dragProgressVal = v;
                      });
                    },
                    onChanged: (v) {
                      setState(() => _dragProgressVal = v);
                      if (usePaged) {
                        final target =
                            (v * math.max(0, totalSpreads - 1)).round();
                        if (target != _currentSpreadIdx) {
                          _jumpToSpread(target);
                        }
                      } else if (_scrollCtrl.hasClients) {
                        _jumpToChapterRatioInScroll(_chapterIndex, v);
                      }
                    },
                    onChangeEnd: (_) {
                      setState(() => _draggingProgress = false);
                      _scheduleSaveProgress();
                    },
                  ),
                ),
              ),
              TextButton(
                onPressed: hasNext ? _goNextChapter : null,
                style: TextButton.styleFrom(
                  foregroundColor: pal.text,
                  disabledForegroundColor: pal.muted.withValues(alpha: 0.4),
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  minimumSize: const Size(54, 34),
                ),
                child: const Text('下一章', style: TextStyle(fontSize: 12.5)),
              ),
            ],
          ),
          Divider(height: 12, color: pal.muted.withValues(alpha: 0.14)),
          // Lower Row: Strictly 3 buttons left-to-right -> `详情`, `目录`, `设置`
          Row(
            children: [
              Expanded(
                child: _FloatingDockAction(
                  icon: Icons.menu_book_outlined,
                  label: '详情',
                  color: pal.text,
                  onTap: _openDetailFromHud,
                ),
              ),
              Expanded(
                child: _FloatingDockAction(
                  icon: Icons.format_list_bulleted_rounded,
                  label: '目录',
                  color: pal.text,
                  onTap: () => _openTocSheet(pal),
                ),
              ),
              Expanded(
                child: _FloatingDockAction(
                  icon: Icons.tune_rounded,
                  label: '设置',
                  color: pal.text,
                  onTap: () => setState(() => _panel = _FloatingPanel.settings),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildSettingsFloatingContent(
    NovelReaderPalette pal,
    GlobalSettings g,
    Color accent,
  ) {
    final devB = widget.appState.device.novelBrightness;
    final sliderB = devB < 0 ? 0.82 : devB.clamp(0.05, 1.0);
    final curMode = _effectivePageMode(g);

    Widget labelCol(String t) => SizedBox(
          width: 44,
          child: Text(
            t,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w500,
              color: pal.muted,
            ),
          ),
        );

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Header: `< 返回` | `设置` | `更多排版 ›`
          Row(
            children: [
              InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: () => setState(() => _panel = _FloatingPanel.main),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 4,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.chevron_left_rounded,
                          size: 18, color: pal.muted),
                      Text(
                        '返回',
                        style: TextStyle(fontSize: 12.5, color: pal.muted),
                      ),
                    ],
                  ),
                ),
              ),
              const Spacer(),
              Text(
                '阅读设置',
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                  color: pal.text,
                ),
              ),
              const Spacer(),
              InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: () => setState(() => _panel = _FloatingPanel.more),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 4,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '更多排版',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w500,
                          color: accent,
                        ),
                      ),
                      Icon(Icons.chevron_right_rounded,
                          size: 17, color: accent),
                    ],
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),

          // 1. Brightness + System + Eye-Care
          Row(
            children: [
              labelCol('亮度'),
              Icon(Icons.brightness_low_rounded, size: 16, color: pal.muted),
              Expanded(
                child: SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 3,
                    thumbShape: const RoundSliderThumbShape(
                      enabledThumbRadius: 6.5,
                    ),
                    overlayShape: const RoundSliderOverlayShape(
                      overlayRadius: 14,
                    ),
                    activeTrackColor: accent,
                    inactiveTrackColor: pal.muted.withValues(alpha: 0.24),
                    thumbColor: accent,
                  ),
                  child: Slider(
                    value: sliderB,
                    min: 0.08,
                    max: 1.0,
                    onChanged: (v) {
                      widget.appState.updateDevice(
                        widget.appState.device.copyWith(novelBrightness: v),
                      );
                      _applyReaderBrightness();
                    },
                  ),
                ),
              ),
              const SizedBox(width: 4),
              _MiniToggleChip(
                label: '系统',
                active: devB < 0,
                palette: pal,
                accent: accent,
                onTap: () {
                  widget.appState.updateDevice(
                    widget.appState.device.copyWith(novelBrightness: -1.0),
                  );
                  _applyReaderBrightness();
                },
              ),
              const SizedBox(width: 6),
              _MiniToggleChip(
                label: '护眼',
                active: g.novelEyeCare,
                palette: pal,
                accent: const Color(0xFFD98A2B),
                onTap: () => widget.appState.updateGlobal(
                  g.copyWith(novelEyeCare: !g.novelEyeCare),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),

          // 2. Font Size (A- / Value / A+)
          Row(
            children: [
              labelCol('字号'),
              Expanded(
                child: _StepperPill(
                  label: 'A-',
                  palette: pal,
                  onTap: g.novelFontSize > 12
                      ? () => widget.appState.updateGlobal(
                            g.copyWith(
                              novelFontSize: (g.novelFontSize - 1).clamp(12, 34),
                            ),
                          )
                      : null,
                ),
              ),
              SizedBox(
                width: 46,
                child: Center(
                  child: Text(
                    '${g.novelFontSize.round()}',
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      color: pal.text,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ),
              Expanded(
                child: _StepperPill(
                  label: 'A+',
                  palette: pal,
                  onTap: g.novelFontSize < 34
                      ? () => widget.appState.updateGlobal(
                            g.copyWith(
                              novelFontSize: (g.novelFontSize + 1).clamp(12, 34),
                            ),
                          )
                      : null,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),

          // 3. Background (Unified pure colors + subtle textured preview cards)
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              labelCol('背景'),
              Expanded(
                child: SizedBox(
                  height: 54,
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
                    itemCount: NovelReaderPalette.all.length,
                    separatorBuilder: (_, _) => const SizedBox(width: 8),
                    itemBuilder: (_, i) {
                      final p = NovelReaderPalette.all[i];
                      final selected = p.id == g.novelThemeId;
                      return GestureDetector(
                        onTap: () => _selectBackgroundTheme(p),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            AnimatedContainer(
                              duration: AioMotion.fast,
                              width: 52,
                              height: 34,
                              decoration: BoxDecoration(
                                color: p.bg,
                                borderRadius: BorderRadius.circular(10),
                                border: Border.all(
                                  color: selected
                                      ? accent
                                      : pal.muted.withValues(alpha: 0.28),
                                  width: selected ? 2.0 : 1.0,
                                ),
                              ),
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(8),
                                child: CustomPaint(
                                  painter: _ReaderTexturePainter(
                                    texture: p.texture,
                                    inkColor: p.text,
                                  ),
                                  child: Center(
                                    child: Text(
                                      '文',
                                      style: TextStyle(
                                        fontSize: 12.5,
                                        fontWeight: FontWeight.w600,
                                        color: p.text,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(height: 3),
                            Text(
                              p.label,
                              style: TextStyle(
                                fontSize: 10,
                                fontWeight: selected
                                    ? FontWeight.w600
                                    : FontWeight.w400,
                                color: selected ? accent : pal.muted,
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),

          // 4. Page Turn Mode (`上下` / `平移` / `覆盖` / `无动画`)
          Row(
            children: [
              labelCol('翻页'),
              Expanded(
                child: Container(
                  padding: const EdgeInsets.all(3),
                  decoration: BoxDecoration(
                    color: pal.bg.withValues(alpha: 0.65),
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Row(
                    children: [
                      for (final entry in const [
                        ('scroll', '上下'),
                        ('slide', '平移'),
                        ('cover', '覆盖'),
                        ('none', '无动画'),
                      ])
                        Expanded(
                          child: GestureDetector(
                            onTap: () {
                              final prevRatio = _currentChapterProgressValue();
                              final prevCh = _chapterIndex;
                              final switchingToScroll =
                                  entry.$1 == 'scroll' && curMode != 'scroll';
                              final switchingFromScroll =
                                  entry.$1 != 'scroll' && curMode == 'scroll';
                              if (switchingFromScroll) {
                                _pendingScrollRatio = prevRatio;
                                _layoutKey = '';
                              }
                              widget.appState.updateGlobal(
                                g.copyWith(novelPageMode: entry.$1),
                              );
                              if (switchingToScroll) {
                                _loadChapter(prevCh, scrollRatio: prevRatio);
                              }
                            },
                            child: AnimatedContainer(
                              duration: AioMotion.fast,
                              padding: const EdgeInsets.symmetric(vertical: 7),
                              decoration: BoxDecoration(
                                color: curMode == entry.$1
                                    ? accent
                                    : Colors.transparent,
                                borderRadius: BorderRadius.circular(11),
                              ),
                              alignment: Alignment.center,
                              child: Text(
                                entry.$2,
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: curMode == entry.$1
                                      ? FontWeight.w600
                                      : FontWeight.w400,
                                  color: curMode == entry.$1
                                      ? Colors.white
                                      : pal.text,
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),

          // 5. Auto-Read + Speed Slider
          Row(
            children: [
              labelCol('自动'),
              FilledButton.tonalIcon(
                onPressed: _startAutoRead,
                style: FilledButton.styleFrom(
                  backgroundColor: accent.withValues(alpha: 0.14),
                  foregroundColor: accent,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6,
                  ),
                  minimumSize: const Size(0, 34),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
                icon: const Icon(Icons.play_arrow_rounded, size: 17),
                label: const Text('自动阅读', style: TextStyle(fontSize: 12.5)),
              ),
              const SizedBox(width: 10),
              Text('慢', style: TextStyle(fontSize: 11, color: pal.muted)),
              Expanded(
                child: SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 3,
                    thumbShape: const RoundSliderThumbShape(
                      enabledThumbRadius: 6.5,
                    ),
                    overlayShape: const RoundSliderOverlayShape(
                      overlayRadius: 13,
                    ),
                    activeTrackColor: accent,
                    inactiveTrackColor: pal.muted.withValues(alpha: 0.24),
                    thumbColor: accent,
                  ),
                  child: Slider(
                    value: g.novelAutoScrollSpeed.clamp(15.0, 140.0),
                    min: 15.0,
                    max: 140.0,
                    onChanged: (v) {
                      widget.appState.updateGlobal(
                        g.copyWith(novelAutoScrollSpeed: v),
                      );
                    },
                  ),
                ),
              ),
              Text('快', style: TextStyle(fontSize: 11, color: pal.muted)),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildMoreTypographyContent(
    NovelReaderPalette pal,
    GlobalSettings g,
    Color accent,
    double screenW,
  ) {
    Widget sliderRow(
      String label,
      double val,
      double min,
      double max,
      String valueText,
      ValueChanged<double> onChanged,
    ) {
      return Row(
        children: [
          SizedBox(
            width: 56,
            child: Text(label, style: TextStyle(fontSize: 12.5, color: pal.muted)),
          ),
          Expanded(
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 3,
                thumbShape:
                    const RoundSliderThumbShape(enabledThumbRadius: 6.5),
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 13),
                activeTrackColor: accent,
                inactiveTrackColor: pal.muted.withValues(alpha: 0.24),
                thumbColor: accent,
              ),
              child: Slider(value: val, min: min, max: max, onChanged: onChanged),
            ),
          ),
          SizedBox(
            width: 44,
            child: Text(
              valueText,
              textAlign: TextAlign.right,
              style: TextStyle(fontSize: 12, color: pal.text),
            ),
          ),
        ],
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: () => setState(() => _panel = _FloatingPanel.settings),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 4,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.chevron_left_rounded,
                          size: 18, color: accent),
                      Text(
                        '设置',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w500,
                          color: accent,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const Spacer(),
              Text(
                '更多排版',
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                  color: pal.text,
                ),
              ),
              const Spacer(),
              const SizedBox(width: 48),
            ],
          ),
          const SizedBox(height: 8),
          sliderRow(
            '行距',
            g.novelLineHeight.clamp(1.3, 2.5),
            1.3,
            2.5,
            g.novelLineHeight.toStringAsFixed(2),
            (v) => widget.appState.updateGlobal(g.copyWith(novelLineHeight: v)),
          ),
          sliderRow(
            '段距',
            g.novelParagraphSpacing.clamp(0.3, 1.4),
            0.3,
            1.4,
            '${g.novelParagraphSpacing.toStringAsFixed(2)}x',
            (v) => widget.appState
                .updateGlobal(g.copyWith(novelParagraphSpacing: v)),
          ),
          sliderRow(
            '边距',
            g.novelHorizontalPadding.clamp(8.0, 64.0),
            8.0,
            64.0,
            '${g.novelHorizontalPadding.round()}',
            (v) => widget.appState
                .updateGlobal(g.copyWith(novelHorizontalPadding: v)),
          ),
          const SizedBox(height: 8),
          // Script conversion
          Row(
            children: [
              SizedBox(
                width: 56,
                child: Text('繁简',
                    style: TextStyle(fontSize: 12.5, color: pal.muted)),
              ),
              for (final entry in const [
                ('original', '原版'),
                ('simplified', '简体'),
                ('traditional', '繁体'),
              ])
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: _MiniToggleChip(
                    label: entry.$2,
                    active: g.novelScriptMode == entry.$1,
                    palette: pal,
                    accent: accent,
                    onTap: () => widget.appState
                        .updateGlobal(g.copyWith(novelScriptMode: entry.$1)),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              _MiniToggleChip(
                label: '首行缩进',
                active: g.novelFirstLineIndent,
                palette: pal,
                accent: accent,
                onTap: () => widget.appState.updateGlobal(
                  g.copyWith(novelFirstLineIndent: !g.novelFirstLineIndent),
                ),
              ),
              _MiniToggleChip(
                label: '顶部状态栏',
                active: g.novelShowStatusBar,
                palette: pal,
                accent: accent,
                onTap: () => widget.appState.updateGlobal(
                  g.copyWith(novelShowStatusBar: !g.novelShowStatusBar),
                ),
              ),
              if (screenW >= 820)
                _MiniToggleChip(
                  label: '宽屏双栏',
                  active: g.novelDualColumnWide,
                  palette: pal,
                  accent: accent,
                  onTap: () => widget.appState.updateGlobal(
                    g.copyWith(novelDualColumnWide: !g.novelDualColumnWide),
                  ),
                ),
              if (Platform.isAndroid)
                _MiniToggleChip(
                  label: '音量键翻页',
                  active: widget.appState.device.novelVolumeKeyTurn,
                  palette: pal,
                  accent: accent,
                  onTap: () async {
                    await widget.appState.updateDevice(
                      widget.appState.device.copyWith(
                        novelVolumeKeyTurn:
                            !widget.appState.device.novelVolumeKeyTurn,
                      ),
                    );
                    _applyAndroidVolumeIntercept();
                  },
                ),
            ],
          ),
        ],
      ),
    );
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Floating Search Preview Pill (Protects Original Reading Progress)
  // ─────────────────────────────────────────────────────────────────────────

  Widget _buildSearchPreviewPill(NovelReaderPalette pal) {
    final accent = Theme.of(context).colorScheme.primary;
    final origin = _originSnap;
    final originLabel = origin != null
        ? '返回第 ${origin.chapterIndex + 1} 章'
        : '返回原处';
    final hasMulti = _previewHits.length > 1;

    return Positioned(
      left: 16,
      right: 16,
      bottom: 18,
      child: SafeArea(
        top: false,
        child: Center(
          child: Material(
            color: pal.surface.withValues(alpha: 0.96),
            elevation: 8,
            shadowColor: Colors.black.withValues(alpha: 0.24),
            borderRadius: BorderRadius.circular(24),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(24),
                border: Border.all(color: pal.muted.withValues(alpha: 0.22)),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (hasMulti) ...[
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      tooltip: '上一个',
                      onPressed: _previewHitIdx > 0
                          ? () => _jumpToPreviewHit(_previewHitIdx - 1)
                          : null,
                      icon: Icon(
                        Icons.keyboard_arrow_up_rounded,
                        size: 20,
                        color: pal.text,
                      ),
                    ),
                    Text(
                      '${_previewHitIdx + 1}/${_previewHits.length}',
                      style: TextStyle(
                        fontSize: 12,
                        color: pal.muted,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      tooltip: '下一个',
                      onPressed: _previewHitIdx < _previewHits.length - 1
                          ? () => _jumpToPreviewHit(_previewHitIdx + 1)
                          : null,
                      icon: Icon(
                        Icons.keyboard_arrow_down_rounded,
                        size: 20,
                        color: pal.text,
                      ),
                    ),
                    Container(
                      width: 1,
                      height: 18,
                      margin: const EdgeInsets.symmetric(horizontal: 6),
                      color: pal.muted.withValues(alpha: 0.22),
                    ),
                  ],
                  TextButton.icon(
                    onPressed: _returnToOriginFromPreview,
                    style: TextButton.styleFrom(
                      foregroundColor: pal.text,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      minimumSize: const Size(0, 34),
                    ),
                    icon: const Icon(Icons.undo_rounded, size: 16),
                    label: Text(originLabel, style: const TextStyle(fontSize: 12.5)),
                  ),
                  const SizedBox(width: 4),
                  FilledButton(
                    onPressed: _commitPreviewAsProgress,
                    style: FilledButton.styleFrom(
                      backgroundColor: accent,
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      minimumSize: const Size(0, 34),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(16),
                      ),
                    ),
                    child: const Text(
                      '从此处继续读',
                      style: TextStyle(fontSize: 12.5),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Floating Auto-Read Control Pill (Shown When Paused)
  // ─────────────────────────────────────────────────────────────────────────

  Widget _buildAutoReadPill(NovelReaderPalette pal, GlobalSettings g) {
    final accent = Theme.of(context).colorScheme.primary;
    return Positioned(
      left: 16,
      right: 16,
      bottom: 18,
      child: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Material(
              color: pal.surface.withValues(alpha: 0.96),
              elevation: 8,
              borderRadius: BorderRadius.circular(24),
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(24),
                  border: Border.all(color: pal.muted.withValues(alpha: 0.22)),
                ),
                child: Row(
                  children: [
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      tooltip: _autoReadPaused ? '继续自动阅读' : '暂停',
                      onPressed: _toggleAutoReadPause,
                      icon: Icon(
                        _autoReadPaused
                            ? Icons.play_arrow_rounded
                            : Icons.pause_rounded,
                        color: accent,
                      ),
                    ),
                    Text('慢', style: TextStyle(fontSize: 11, color: pal.muted)),
                    Expanded(
                      child: SliderTheme(
                        data: SliderTheme.of(context).copyWith(
                          trackHeight: 3,
                          thumbShape: const RoundSliderThumbShape(
                            enabledThumbRadius: 6,
                          ),
                          activeTrackColor: accent,
                          inactiveTrackColor: pal.muted.withValues(alpha: 0.24),
                          thumbColor: accent,
                        ),
                        child: Slider(
                          value: g.novelAutoScrollSpeed.clamp(15.0, 140.0),
                          min: 15.0,
                          max: 140.0,
                          onChanged: (v) {
                            widget.appState.updateGlobal(
                              g.copyWith(novelAutoScrollSpeed: v),
                            );
                            if (!_autoReadPaused) _restartAutoReadEngine();
                          },
                        ),
                      ),
                    ),
                    Text('快', style: TextStyle(fontSize: 11, color: pal.muted)),
                    const SizedBox(width: 6),
                    TextButton(
                      onPressed: _stopAutoRead,
                      style: TextButton.styleFrom(
                        foregroundColor: pal.text,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        minimumSize: const Size(0, 32),
                      ),
                      child: const Text('退出', style: TextStyle(fontSize: 12.5)),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Main Build
  // ─────────────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.appState,
      builder: (context, _) {
        final g = widget.appState.global;
        final pal = NovelReaderPalette.byId(g.novelThemeId);
        final screenW = MediaQuery.sizeOf(context).width;
        final usePaged = _usePagedMode(g, screenW);

        WindowChrome.syncScoped(
          this,
          isDark: pal.isDark,
          bg: pal.bg,
          text: pal.text,
          border: pal.surface,
        );

        final customFont = widget.appState.device.customFontFamily;
        final textStyle = TextStyle(
          fontFamily: customFont.isNotEmpty ? customFont : null,
          fontFamilyFallback: AioTheme.cjkFallback,
          fontSize: g.novelFontSize,
          height: g.novelLineHeight,
          color: pal.text,
          letterSpacing: 0.3,
        );

        // Software dimming scrim (active on Windows or extra-dim Android)
        final devB = widget.appState.device.novelBrightness;
        final double dimAlpha = devB < 0
            ? 0.0
            : (Platform.isAndroid
                ? (devB < 0.22 ? ((0.22 - devB) * 1.4).clamp(0.0, 0.36) : 0.0)
                : ((1.0 - devB) * 0.65).clamp(0.0, 0.62));

        final mq = MediaQuery.of(context);
        final readerScaffold = PopScope(
          canPop: true,
          onPopInvokedWithResult: (didPop, _) {
            if (didPop) {
              _beginExitImmersive();
            }
          },
          child: AnnotatedRegion<SystemUiOverlayStyle>(
          value: WindowChrome.androidOverlayStyle(isDark: pal.isDark),
          child: KeyboardListener(
            focusNode: _focusNode,
            autofocus: true,
            onKeyEvent: (ev) {
              if (ev is! KeyDownEvent) return;
              if (HardwareKeyboard.instance.isControlPressed ||
                  HardwareKeyboard.instance.isAltPressed) {
                return;
              }
              if (ev.logicalKey == LogicalKeyboardKey.arrowRight ||
                  ev.logicalKey == LogicalKeyboardKey.arrowDown ||
                  ev.logicalKey == LogicalKeyboardKey.pageDown ||
                  ev.logicalKey == LogicalKeyboardKey.space) {
                _turnPageForward();
              } else if (ev.logicalKey == LogicalKeyboardKey.arrowLeft ||
                  ev.logicalKey == LogicalKeyboardKey.arrowUp ||
                  ev.logicalKey == LogicalKeyboardKey.pageUp) {
                _turnPageBackward();
              } else if (ev.logicalKey == LogicalKeyboardKey.escape) {
                if (_showHud) {
                  setState(() {
                    _showHud = false;
                    _panel = _FloatingPanel.main;
                  });
                } else if (_autoReading) {
                  _stopAutoRead();
                } else if (_inSearchPreview) {
                  _returnToOriginFromPreview();
                } else {
                  _exitReader();
                }
              }
            },
            child: Scaffold(
              backgroundColor: pal.bg,
              body: Stack(
                fit: StackFit.expand,
                children: [
                  // 1. Background canvas + optional subtle vector paper/grain texture
                  Positioned.fill(
                    child: CustomPaint(
                      painter: _ReaderTexturePainter(
                        texture: pal.texture,
                        inkColor: pal.text,
                      ),
                    ),
                  ),

                  // 2. Main reading surface + 9-Grid 4-4-1 tap listener
                  Positioned.fill(
                    child: LayoutBuilder(
                      builder: (ctx, box) {
                        return Listener(
                          behavior: HitTestBehavior.translucent,
                          onPointerDown: (ev) {
                            _tapDownPos = ev.localPosition;
                            _tapDownTime = DateTime.now();
                            _tapDownKind = ev.kind;
                            _tapDownButtons = ev.buttons;
                            _hadSelectionOnDown = _selectedText.isNotEmpty;
                          },
                          onPointerUp: (ev) {
                            final downPos = _tapDownPos;
                            final downTime = _tapDownTime;
                            final downKind = _tapDownKind;
                            final downButtons = _tapDownButtons;
                            _tapDownPos = null;
                            _tapDownTime = null;
                            _tapDownButtons = 0;
                            if (downPos == null || downTime == null) return;
                            if (DateTime.now().isBefore(_suppressTapUntil)) {
                              return;
                            }
                            if (_hadSelectionOnDown || _selectedText.isNotEmpty) {
                              return;
                            }
                            final moved = (ev.localPosition - downPos).distance;
                            final elapsed =
                                DateTime.now().difference(downTime).inMilliseconds;
                            if (moved < 10.0 && elapsed < 280) {
                              final isDesktopPointer =
                                  downKind == PointerDeviceKind.mouse ||
                                      downKind == PointerDeviceKind.trackpad;
                              if ((downButtons & kSecondaryMouseButton) != 0) {
                                _toggleHudFromDesktopClick();
                              } else if (isDesktopPointer) {
                                if ((downButtons & kPrimaryMouseButton) != 0 ||
                                    downButtons == 0) {
                                  _toggleHudFromDesktopClick();
                                }
                              } else {
                                _handleNineGridTap(
                                  ev.localPosition,
                                  box.biggest,
                                );
                              }
                            }
                          },
                          child: Column(
                            children: [
                              if (g.novelShowStatusBar)
                                _buildTopOnlyStatusBar(pal, g)
                              else
                                const SafeArea(
                                  bottom: false,
                                  child: SizedBox.shrink(),
                                ),
                              Expanded(
                                child: ClipRect(
                                  child: _loading
                                      ? Center(
                                          child: CircularProgressIndicator(
                                            color: pal.muted,
                                            strokeWidth: 2.2,
                                          ),
                                        )
                                      : _error != null
                                          ? Center(
                                              child: Padding(
                                                padding:
                                                    const EdgeInsets.all(24),
                                                child: Text(
                                                  '加载失败：$_error',
                                                  style: TextStyle(
                                                    color: pal.muted,
                                                  ),
                                                ),
                                              ),
                                            )
                                          : (_chapter == null
                                              ? const SizedBox.shrink()
                                              : (usePaged
                                                  ? _buildPagedView(
                                                      _chapter!,
                                                      g,
                                                      pal,
                                                      textStyle,
                                                    )
                                                  : Opacity(
                                                      opacity: _positionReady
                                                          ? 1.0
                                                          : 0.0,
                                                      child: _buildScrollView(
                                                        _chapter!,
                                                        g,
                                                        pal,
                                                        textStyle,
                                                      ),
                                                    ))),
                                ),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                  ),

                  // 2b. Desktop hover edge arrows for horizontal paged mode
                  DesktopEdgeTurnArrows(
                    enabled: usePaged &&
                        !_showHud &&
                        !_loading &&
                        _error == null &&
                        _chapter != null,
                    isDark: pal.isDark,
                    onLeftTap: _turnPageBackward,
                    onRightTap: _turnPageForward,
                  ),

                  // 3. Eye-care warm filter & software dimming scrim (non-interactive)
                  if (g.novelEyeCare)
                    Positioned.fill(
                      child: IgnorePointer(
                        child: Container(
                          color: const Color(0xFFEDA63B).withValues(alpha: 0.12),
                        ),
                      ),
                    ),
                  if (dimAlpha > 0.005)
                    Positioned.fill(
                      child: IgnorePointer(
                        child: Container(
                          color: Colors.black.withValues(alpha: dimAlpha),
                        ),
                      ),
                    ),

                  // 5. Top slide-down bar (`< 返回` + `背景音乐` + `日/夜`)
                  _buildTopSlideBar(pal),

                  // 5b. Minimalist palette-adaptive music control capsule
                  ReaderMusicStrip(
                    appState: widget.appState,
                    music: widget.music,
                    visible: _showHud,
                    topOffset: mq.padding.top + 60,
                    surfaceColor: pal.surface,
                    textColor: pal.text,
                    mutedColor: pal.muted,
                    borderColor: pal.muted.withValues(alpha: 0.16),
                    accentColor: Theme.of(context).colorScheme.primary,
                    isDark: pal.isDark,
                    onBeforeOpenFullPlayer: () {
                      if (Platform.isAndroid) {
                        _volChannel
                            .invokeMethod('setIntercept', false)
                            .catchError((_) {});
                      }
                    },
                    onAfterCloseFullPlayer: () {
                      if (!mounted) return;
                      _applyAndroidVolumeIntercept();
                      _focusNode.requestFocus();
                    },
                  ),

                  // 6. Bottom floating rounded card (`详情` / `目录` / `设置` + In-chapter slider)
                  _buildFloatingCardOverlay(pal, g),

                  // 7. Search Preview Pill (when jumping from search)
                  if (_inSearchPreview && !_showHud)
                    _buildSearchPreviewPill(pal),

                  // 8. Auto-Read Paused Control Pill
                  if (_autoReading && _autoReadPaused && !_showHud)
                    _buildAutoReadPill(pal, g),
                ],
              ),
            ),
          ),
          ),
        );

        if (_frozenMediaPadding != null) {
          return MediaQuery(
            data: mq.copyWith(
              padding: _frozenMediaPadding!,
              viewPadding: _frozenMediaViewPadding ?? mq.viewPadding,
            ),
            child: readerScaffold,
          );
        }
        return readerScaffold;
      },
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Sub-widgets & Painters
// ─────────────────────────────────────────────────────────────────────────────

class _FloatingDockAction extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color color;
  final VoidCallback onTap;

  const _FloatingDockAction({
    required this.icon,
    required this.label,
    required this.color,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(14),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 21, color: color),
            const SizedBox(height: 3),
            Text(
              label,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w500,
                color: color,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _StepperPill extends StatelessWidget {
  final String label;
  final NovelReaderPalette palette;
  final VoidCallback? onTap;

  const _StepperPill({
    required this.label,
    required this.palette,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final enabled = onTap != null;
    return Material(
      color: palette.bg.withValues(alpha: 0.72),
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: onTap,
        child: SizedBox(
          height: 36,
          child: Center(
            child: Text(
              label,
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w600,
                color: enabled
                    ? palette.text
                    : palette.muted.withValues(alpha: 0.4),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _MiniToggleChip extends StatelessWidget {
  final String label;
  final bool active;
  final NovelReaderPalette palette;
  final Color accent;
  final VoidCallback onTap;

  const _MiniToggleChip({
    required this.label,
    required this.active,
    required this.palette,
    required this.accent,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: AioMotion.fast,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: active
              ? accent.withValues(alpha: 0.16)
              : palette.bg.withValues(alpha: 0.65),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: active ? accent : palette.muted.withValues(alpha: 0.22),
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: active ? FontWeight.w600 : FontWeight.w400,
            color: active ? accent : palette.text,
          ),
        ),
      ),
    );
  }
}

class _BatteryBadge extends StatelessWidget {
  final int level;
  final bool charging;
  final Color color;

  const _BatteryBadge({
    required this.level,
    required this.charging,
    required this.color,
  });

  @override
  Widget build(BuildContext context) {
    final fillFraction = (level.clamp(0, 100)) / 100.0;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          width: 22,
          height: 11,
          child: CustomPaint(
            painter: _BatteryIconPainter(
              fraction: fillFraction,
              color: color,
              low: level <= 15 && !charging,
            ),
          ),
        ),
        const SizedBox(width: 3),
        Text(
          '$level%',
          style: TextStyle(
            fontSize: 10.5,
            color: color,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      ],
    );
  }
}

class _BatteryIconPainter extends CustomPainter {
  final double fraction;
  final Color color;
  final bool low;

  _BatteryIconPainter({
    required this.fraction,
    required this.color,
    required this.low,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final bodyW = size.width - 3;
    final bodyRect = RRect.fromRectAndRadius(
      Rect.fromLTWH(0.5, 0.5, bodyW - 1, size.height - 1),
      const Radius.circular(2.5),
    );
    final strokePaint = Paint()
      ..color = color.withValues(alpha: 0.85)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0;
    canvas.drawRRect(bodyRect, strokePaint);

    // Battery cap
    final capRect = RRect.fromRectAndRadius(
      Rect.fromLTWH(bodyW + 0.5, size.height * 0.3, 2, size.height * 0.4),
      const Radius.circular(1),
    );
    canvas.drawRRect(capRect, Paint()..color = color.withValues(alpha: 0.75));

    // Inner fill
    final innerW = math.max(0.0, (bodyW - 4) * fraction);
    if (innerW > 0.5) {
      final fillRect = RRect.fromRectAndRadius(
        Rect.fromLTWH(2, 2, innerW, size.height - 4),
        const Radius.circular(1.2),
      );
      canvas.drawRRect(
        fillRect,
        Paint()
          ..color = low
              ? const Color(0xFFFF453A).withValues(alpha: 0.88)
              : color.withValues(alpha: 0.85),
      );
    }
  }

  @override
  bool shouldRepaint(covariant _BatteryIconPainter oldDelegate) =>
      oldDelegate.fraction != fraction ||
      oldDelegate.color != color ||
      oldDelegate.low != low;
}

class _ReaderTexturePainter extends CustomPainter {
  final String texture;
  final Color inkColor;

  _ReaderTexturePainter({
    required this.texture,
    required this.inkColor,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (texture == 'none') return;
    if (texture == 'parchment') {
      final paint = Paint()
        ..color = inkColor.withValues(alpha: 0.022)
        ..strokeWidth = 1.0;
      for (double y = 14; y < size.height; y += 26) {
        canvas.drawLine(Offset(0, y), Offset(size.width, y), paint);
      }
      final cornerPaint = Paint()
        ..shader = RadialGradient(
          colors: [
            Colors.transparent,
            inkColor.withValues(alpha: 0.035),
          ],
          radius: 1.05,
        ).createShader(Offset.zero & size);
      canvas.drawRect(Offset.zero & size, cornerPaint);
    } else if (texture == 'linen') {
      final paint = Paint()
        ..color = inkColor.withValues(alpha: 0.02)
        ..strokeWidth = 0.8;
      for (double x = 0; x < size.width; x += 18) {
        canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint);
      }
      for (double y = 0; y < size.height; y += 18) {
        canvas.drawLine(Offset(0, y), Offset(size.width, y), paint);
      }
    } else if (texture == 'night_grain') {
      final paint = Paint()
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            Colors.white.withValues(alpha: 0.025),
            Colors.transparent,
            Colors.black.withValues(alpha: 0.08),
          ],
        ).createShader(Offset.zero & size);
      canvas.drawRect(Offset.zero & size, paint);
    }
  }

  @override
  bool shouldRepaint(covariant _ReaderTexturePainter oldDelegate) =>
      oldDelegate.texture != texture || oldDelegate.inkColor != inkColor;
}

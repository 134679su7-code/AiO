import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/theme/aio_theme.dart';
import 'package:aio/core/theme/window_chrome.dart';
import 'package:aio/core/utils/chapter_title_formatter.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/core/widgets/desktop_edge_turn_arrows.dart';
import 'package:aio/features/comic/comic_detail_page.dart';
import 'package:aio/features/comic/comic_image_header.dart';
import 'package:aio/features/comic/comic_reader_logic.dart';
import 'package:aio/features/music/music_controller.dart';
import 'package:aio/features/music/reader_music_strip.dart';
import 'package:aio/features/sync/quick_drop_platform.dart';
import 'package:aio/src/rust/api/media.dart' as rust;
import 'package:aio/src/rust/api/models.dart';

const Color _kComicCanvasBg = Color(0xFF0A0B0E);
const Color _kComicHudBg = Color(0xF015171F);
const Color _kComicHudBorder = Color(0x28FFFFFF);
const double _kChapterBannerHeight = 34.0;
const double _kChapterFooterHeight = 36.0;
const double _kDefaultPageAspect = 0.70; // width / height fallback before header decode

class ComicReaderPage extends StatefulWidget {
  final ComicSeries series;
  final int initialVolumeIndex;
  final String? initialVolumeId;
  final int? initialPageIndex;
  final String? initialExtraGroupId;
  final AioAppState appState;
  final MusicController music;

  const ComicReaderPage({
    super.key,
    required this.series,
    required this.initialVolumeIndex,
    this.initialVolumeId,
    this.initialPageIndex,
    this.initialExtraGroupId,
    required this.appState,
    required this.music,
  });

  @override
  State<ComicReaderPage> createState() => _ComicReaderPageState();
}

class _ComicReaderPageState extends State<ComicReaderPage>
    with TickerProviderStateMixin {
  static const _volChannel = MethodChannel('com.aio.media.aio/volume_keys');

  // Active reading scope (`null` = 正文, non-null = named Extra group ID)
  String? _activeExtraGroupId;

  // Active series/volume/page tracking (indices into `_activeVolumes`)
  late int _volumeIndex;
  int _currentPage = 0;
  bool _initialLoading = true;
  String? _error;

  // Multi-chapter page index & distance-aware bounded cache (keyed by vol.id)
  final Map<String, List<ComicPageInfo>> _volumePages = {};
  final Set<String> _loadingVolumes = {};
  final LinkedHashMap<String, Uint8List> _pageBytesCache = LinkedHashMap();
  final Map<String, ImageProvider> _pageProviders = {};
  final Set<String> _precachedKeys = {};
  final Map<String, ValueNotifier<int>> _pageNotifiers = {};
  final Map<String, ({int volIdx, int pageIdx, bool forceRetry})>
      _pendingDecodeQueue = {};
  int _activeDecodes = 0;
  int _cachedBytesTotal = 0;
  int? _prevImageCacheMaxBytes;
  final Map<String, Size> _pageSizes = {};
  final Set<String> _inFlightPages = {};
  final Set<String> _failedPages = {};
  static const int _maxCachedPages = 96;
  static final int _maxCachedBytes = (Platform.isAndroid || Platform.isIOS)
      ? 128 * 1024 * 1024
      : 256 * 1024 * 1024;
  static final int _hardMaxCachedBytes = _maxCachedBytes * 2;
  static const int _minProtectedCachedPages = 14;
  static final int _maxConcurrentDecodes =
      (Platform.isAndroid || Platform.isIOS) ? 3 : 4;

  // Webtoon seamless multi-chapter sliding window
  int _anchorVol = 0;
  int _streamHeadVol = 0;
  int _streamTailVol = 0;
  int _scrollGeneration = 0;
  ScrollController _webtoonScroll = ScrollController();
  final List<ScrollController> _retiredScrollCtrls = [];
  final GlobalKey _viewportKey = GlobalKey();
  final Map<String, GlobalKey> _pageItemKeys = {};
  final Map<String, GlobalKey> _chapterHeaderKeys = {};
  final TransformationController _webtoonZoomCtrl = TransformationController();
  double _webtoonScale = 1.0;

  // Paged (single / smart dual) mode
  PageController? _pageCtrl;
  List<List<int>> _spreads = [];
  bool? _lastEffectiveDouble;
  bool? _lastCoverOffset;
  final Map<int, TransformationController> _pagedZoomCtrls = {};
  double _pagedScale = 1.0;
  DateTime? _lastSwipeChapterAt;

  // Smooth zoom animation
  AnimationController? _zoomAnimCtrl;
  Animation<Matrix4>? _zoomMatrixAnim;
  TransformationController? _zoomAnimTarget;
  Offset _doubleTapLocalPos = Offset.zero;

  // Auto-scroll ticker (webtoon mode)
  bool _autoScrolling = false;
  Ticker? _autoScrollTicker;
  Duration? _lastAutoTick;

  // HUD & panels
  bool _showHud = false;
  bool _showSettings = false;
  bool _draggingSlider = false;
  double _sliderValue = 0;
  final ValueNotifier<double> _webtoonProgressNotifier =
      ValueNotifier<double>(0.0);
  double? _scrubChapterStartOffset;
  double? _scrubChapterHeight;
  double? _scrubViewportHeight;
  List<double>? _scrubPageHeights;
  Timer? _scrubPrefetchDebounce;

  // Top status bar clock & battery
  Timer? _clockTimer;
  Timer? _batteryTimer;
  Timer? _saveDebounce;
  String _clockLabel = '';
  ({int level, bool charging})? _batteryInfo;

  // 0ms immersive exit padding freeze
  EdgeInsets? _frozenMediaPadding;
  EdgeInsets? _frozenMediaViewPadding;

  // Remote progress conflict protection
  int _lastLocalSavedMs = 0;
  int _dismissedRemoteMs = 0;
  bool _localDirty = false;
  ComicProgress? _remoteAhead;

  final FocusNode _focus = FocusNode();

  ComicSeries get _series {
    for (final c in widget.appState.comics) {
      if (c.id == widget.series.id) return c;
    }
    return widget.series;
  }

  ResolvedComicExtras get _resolvedExtras => resolveComicExtras(
        _series,
        widget.appState.comicExtraGroupsFor(_series.id),
      );

  String? get _activeExtraGroupName =>
      _resolvedExtras.groupById(_activeExtraGroupId)?.group.name;

  List<ComicVolume> get _activeVolumes {
    final resolved = _resolvedExtras;
    if (_activeExtraGroupId != null) {
      final grp = resolved.groupById(_activeExtraGroupId);
      if (grp != null && grp.volumes.isNotEmpty) {
        return grp.volumes;
      }
    }
    if (resolved.mainVolumes.isNotEmpty) {
      return resolved.mainVolumes;
    }
    return _series.volumes;
  }

  ComicProgress? _currentScopeSavedProgress() {
    final gid = _activeExtraGroupId;
    if (gid != null) {
      return widget.appState.comicExtraProgressFor(_series.id, gid);
    }
    return widget.appState.comicProgress[_series.id];
  }

  ComicVolume get _volume => _activeVolumes[_volumeIndex.clamp(
        0,
        math.max(0, _activeVolumes.length - 1),
      )];

  List<ComicPageInfo> get _currentVolPages {
    if (_activeVolumes.isEmpty) return const [];
    return _volumePages[_volume.id] ?? const [];
  }

  String get _mode => widget.appState.effectiveComicModeForSeries(_series);
  bool get _rtl => widget.appState.effectiveComicRtl(_series);
  bool get _coverOffset =>
      widget.appState.effectiveComicCoverOffset(_series.id);

  bool _isEffectiveDouble(Size size) =>
      _mode == 'double' && size.width > size.height && size.width >= 600;

  String _pageKey(int volIdx, int pageIdx) {
    final vols = _activeVolumes;
    if (volIdx < 0 || volIdx >= vols.length) return ':$pageIdx';
    return '${vols[volIdx].id}:$pageIdx';
  }

  GlobalKey _keyForPage(int volIdx, int pageIdx) =>
      _pageItemKeys.putIfAbsent(_pageKey(volIdx, pageIdx), GlobalKey.new);

  GlobalKey _keyForChapterHeader(int volIdx) {
    final vols = _activeVolumes;
    final key = (volIdx >= 0 && volIdx < vols.length)
        ? vols[volIdx].id
        : 'idx_$volIdx';
    return _chapterHeaderKeys.putIfAbsent(key, GlobalKey.new);
  }

  @override
  void initState() {
    super.initState();
    _clockLabel = _formatClock();
    _clockTimer = Timer.periodic(const Duration(seconds: 20), (_) {
      final next = _formatClock();
      if (next != _clockLabel && mounted) {
        setState(() => _clockLabel = next);
      }
    });
    _refreshBattery();
    _batteryTimer =
        Timer.periodic(const Duration(seconds: 30), (_) => _refreshBattery());

    _activeExtraGroupId = widget.initialExtraGroupId;
    final vols = _activeVolumes;
    var startVolIdx = widget.initialVolumeIndex;
    if (widget.initialVolumeId != null) {
      final found = vols.indexWhere((v) => v.id == widget.initialVolumeId);
      if (found >= 0) startVolIdx = found;
    }
    _volumeIndex = startVolIdx.clamp(
      0,
      math.max(0, vols.length - 1),
    );
    _anchorVol = _volumeIndex;
    _streamHeadVol = _volumeIndex;
    _streamTailVol = _volumeIndex;
    _lastLocalSavedMs = _currentScopeSavedProgress()?.updatedAtMs ?? 0;

    widget.appState.addListener(_onAppStateChanged);
    widget.music.isPlayingNotifier.addListener(_applyAndroidVolumeIntercept);
    _applyAndroidVolumeIntercept();
    _applyReaderBrightness();
    WindowChrome.setImmersive(true);
    if (widget.appState.device.keepScreenAwakeInReader) {
      WindowChrome.setKeepScreenOn(true);
    }

    // Temporarily give Flutter's decoded GPU ImageCache headroom for tall webtoon strips
    final imgCache = PaintingBinding.instance.imageCache;
    _prevImageCacheMaxBytes = imgCache.maximumSizeBytes;
    final desiredImgCache = (Platform.isAndroid || Platform.isIOS)
        ? 192 * 1024 * 1024
        : 320 * 1024 * 1024;
    if (imgCache.maximumSizeBytes < desiredImgCache) {
      imgCache.maximumSizeBytes = desiredImgCache;
    }

    _bootstrap();
  }

  @override
  void dispose() {
    _stopAutoScroll(notify: false);
    _autoScrollTicker?.dispose();
    _zoomAnimCtrl?.dispose();
    _clockTimer?.cancel();
    _batteryTimer?.cancel();
    _saveDebounce?.cancel();
    _scrubPrefetchDebounce?.cancel();
    _pendingDecodeQueue.clear();
    final imgCache = PaintingBinding.instance.imageCache;
    for (final provider in _pageProviders.values) {
      imgCache.evict(provider);
    }
    _pageProviders.clear();
    _precachedKeys.clear();
    _pageBytesCache.clear();
    if (_prevImageCacheMaxBytes != null) {
      imgCache.maximumSizeBytes = _prevImageCacheMaxBytes!;
    }
    for (final n in _pageNotifiers.values) {
      n.dispose();
    }
    _pageNotifiers.clear();
    _webtoonProgressNotifier.dispose();
    widget.appState.removeListener(_onAppStateChanged);
    widget.music.isPlayingNotifier.removeListener(_applyAndroidVolumeIntercept);

    if (Platform.isAndroid) {
      _volChannel.setMethodCallHandler(null);
      _volChannel.invokeMethod('setIntercept', false).catchError((_) {});
    }

    if (_localDirty || _currentScopeSavedProgress() == null) {
      _persistProgressNow();
    }

    WindowChrome.popScope(this);
    WindowChrome.setKeepScreenOn(false);
    WindowChrome.setScreenBrightness(null);
    WindowChrome.setImmersive(false);

    _webtoonScroll.dispose();
    for (final c in _retiredScrollCtrls) {
      c.dispose();
    }
    _webtoonZoomCtrl.dispose();
    _pageCtrl?.dispose();
    for (final c in _pagedZoomCtrls.values) {
      c.dispose();
    }
    _focus.dispose();
    super.dispose();
  }

  String _formatClock() {
    final now = DateTime.now();
    return '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}';
  }

  Future<void> _refreshBattery() async {
    final info = await WindowChrome.getBatteryInfo();
    if (mounted) setState(() => _batteryInfo = info);
  }

  void _applyReaderBrightness() {
    final b = widget.appState.device.novelBrightness;
    if (Platform.isAndroid) {
      WindowChrome.setScreenBrightness(b < 0 ? null : b);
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
          _turnBackward();
        } else if (call.arguments == 'down') {
          _turnForward();
        }
      }
    });
  }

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
    _stopAutoScroll(notify: false);
    _beginExitImmersive();
    if (mounted) {
      Navigator.of(context).pop();
    }
  }

  void _onAppStateChanged() {
    if (!mounted || _activeVolumes.isEmpty) return;
    final latest = _currentScopeSavedProgress();
    if (latest == null) return;
    if (latest.updatedAtMs > _lastLocalSavedMs &&
        latest.updatedAtMs != _dismissedRemoteMs) {
      if (!_activeVolumes.any((v) => v.id == latest.volumeId)) return;
      final diffVol = latest.volumeId != _volume.id;
      final diffPage = (latest.pageIndex - _currentPage).abs() >= 2;
      if ((diffVol || diffPage) &&
          _remoteAhead?.updatedAtMs != latest.updatedAtMs) {
        setState(() => _remoteAhead = latest);
      }
    }
  }

  // --- Data Loading & Caching ---

  Future<void> _bootstrap() async {
    if (_activeVolumes.isEmpty) {
      setState(() {
        _error = '该漫画暂无可读取的章节';
        _initialLoading = false;
      });
      return;
    }
    try {
      final pages = await _ensureVolumeListed(_volumeIndex);
      if (!mounted) return;

      int startPage = 0;
      if (widget.initialPageIndex != null) {
        startPage = widget.initialPageIndex!.clamp(
          0,
          math.max(0, pages.length - 1),
        );
      } else {
        final saved = _currentScopeSavedProgress();
        if (saved != null && saved.volumeId == _volume.id) {
          startPage = saved.pageIndex.clamp(0, math.max(0, pages.length - 1));
        }
      }

      // Preload first visible pages so initial aspect ratios & images are instant
      await Future.wait([
        for (int p = startPage;
            p <= math.min(startPage + 2, pages.length - 1);
            p++)
          _ensurePageLoaded(_volumeIndex, p, notify: false),
      ]);
      if (!mounted) return;

      _currentPage = startPage;
      _sliderValue = startPage.toDouble();
      _anchorVol = _volumeIndex;
      _streamHeadVol = _volumeIndex;
      _streamTailVol = _volumeIndex;

      final size = MediaQuery.sizeOf(context);
      final isDouble = _isEffectiveDouble(size);
      _lastEffectiveDouble = isDouble;
      _lastCoverOffset = _coverOffset;
      _rebuildSpreads(isDouble: isDouble);
      _resetPageController(
        initialSpread: _spreadIndexForPage(startPage),
      );

      final initialWebtoonOffset = _mode == 'webtoon' && startPage > 0
          ? _estimateOffsetForPage(_volumeIndex, startPage, size.width)
          : 0.0;
      _replaceWebtoonController(initialOffset: initialWebtoonOffset);
      if (_mode == 'webtoon') {
        _setInitialWebtoonProgressForPage(_volumeIndex, startPage, size.width);
      }

      setState(() => _initialLoading = false);

      _prefetchAround(_volumeIndex, startPage);
      // Pre-list adjacent chapters so seamless webtoon scrolling never pauses
      if (_mode == 'webtoon') {
        _maybeExpandWebtoonWindow();
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (startPage > 0) {
            _refineWebtoonScrollToPage(_volumeIndex, startPage);
          }
          _syncWebtoonProgressFromScroll();
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = e.toString();
          _initialLoading = false;
        });
      }
    }
  }

  Future<List<ComicPageInfo>> _ensureVolumeListed(int volIdx) async {
    final vols = _activeVolumes;
    if (volIdx < 0 || volIdx >= vols.length) return const [];
    final vol = vols[volIdx];
    final existing = _volumePages[vol.id];
    if (existing != null) return existing;
    if (_loadingVolumes.contains(vol.id)) {
      // Wait briefly until in-flight finishes
      for (int i = 0; i < 40; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
        if (_volumePages.containsKey(vol.id)) return _volumePages[vol.id]!;
      }
      return const [];
    }
    _loadingVolumes.add(vol.id);
    try {
      final list = await rust.listComicPages(
        absPath: vol.absPath,
        kind: vol.kind,
      );
      _volumePages[vol.id] = list;
      // Seed exact header dimensions immediately so webtoon placeholders & continuous
      // progress bar have 0px layout shift even before full image decoding finishes.
      for (final info in list) {
        if (info.width > 0 && info.height > 0) {
          _pageSizes['${vol.id}:${info.index}'] =
              Size(info.width.toDouble(), info.height.toDouble());
        }
      }
      return list;
    } finally {
      _loadingVolumes.remove(vol.id);
    }
  }

  List<int> _volumePageCountsSnapshot() {
    final vols = _activeVolumes;
    return List<int>.generate(
      vols.length,
      (i) {
        final listed = _volumePages[vols[i].id];
        if (listed != null && listed.isNotEmpty) return listed.length;
        return math.max(1, vols[i].pageCount);
      },
      growable: false,
    );
  }

  ValueNotifier<int> _notifierForPage(String key) =>
      _pageNotifiers.putIfAbsent(key, () => ValueNotifier<int>(0));

  void _notifyPageChanged(String key) {
    final n = _pageNotifiers[key];
    if (n != null && mounted) {
      n.value = n.value + 1;
    }
  }

  ImageProvider _buildProviderForPage(String key, Uint8List bytes) {
    final mem = MemoryImage(bytes);
    final sz = _pageSizes[key];
    if (sz != null && mounted) {
      final mq = MediaQuery.maybeOf(context);
      final screenW = mq?.size.width ?? 1080.0;
      final dpr = mq?.devicePixelRatio ?? 2.0;
      final maxTexW = math.max(2400, (screenW * dpr * 1.5).round());
      if (sz.width > maxTexW) {
        return ResizeImage.resizeIfNeeded(maxTexW, null, mem);
      }
    }
    return mem;
  }

  void _precachePageIfNear(String key, int volIdx, int pageIdx) {
    if (!mounted || _precachedKeys.contains(key)) return;
    final provider = _pageProviders[key];
    if (provider == null) return;
    final dist = computeSequentialComicPageDistance(
      volumePageCounts: _volumePageCountsSnapshot(),
      anchorVol: _volumeIndex,
      anchorPage: _currentPage,
      targetVol: volIdx,
      targetPage: pageIdx,
    );
    if (dist > 5) return;
    _precachedKeys.add(key);
    precacheImage(provider, context).catchError((_) {
      _precachedKeys.remove(key);
    });
  }

  Set<String> _collectVisiblePageKeys() {
    final visible = <String>{};
    if (_activeVolumes.isNotEmpty) {
      visible.add(_pageKey(_volumeIndex, _currentPage));
    }
    if (_mode != 'webtoon') return visible;
    final vpCtx = _viewportKey.currentContext;
    final vpBox = vpCtx?.findRenderObject() as RenderBox?;
    if (vpBox == null || !vpBox.hasSize) return visible;
    final vpH = vpBox.size.height;
    final vols = _activeVolumes;
    final maxV = math.min(_streamTailVol, vols.length - 1);
    for (int v = _streamHeadVol; v <= maxV; v++) {
      final pages = _volumePages[vols[v].id];
      if (pages == null) continue;
      for (int p = 0; p < pages.length; p++) {
        final key = _pageKey(v, p);
        final ctx = _pageItemKeys[key]?.currentContext;
        if (ctx == null) continue;
        final box = ctx.findRenderObject() as RenderBox?;
        if (box == null || !box.hasSize) continue;
        final top = box.localToGlobal(Offset.zero, ancestor: vpBox).dy;
        final bottom = top + box.size.height;
        if (bottom >= -200.0 && top <= vpH + 200.0) {
          visible.add(key);
        }
      }
    }
    return visible;
  }

  void _enqueuePageDecode(
    int volIdx,
    int pageIdx, {
    bool forceRetry = false,
  }) {
    final vols = _activeVolumes;
    if (volIdx < 0 || volIdx >= vols.length || pageIdx < 0) return;
    final key = '${vols[volIdx].id}:$pageIdx';
    if (_pageBytesCache.containsKey(key)) {
      _precachePageIfNear(key, volIdx, pageIdx);
      return;
    }
    if (_inFlightPages.contains(key)) return;
    if (!forceRetry && _failedPages.contains(key)) return;
    _pendingDecodeQueue[key] = (
      volIdx: volIdx,
      pageIdx: pageIdx,
      forceRetry: forceRetry,
    );
    _pumpDecodeQueue();
  }

  void _pumpDecodeQueue() {
    if (!mounted || _pendingDecodeQueue.isEmpty) return;
    final counts = _volumePageCountsSnapshot();

    // Drop stale unstarted jobs far from the user's current position (e.g. after rapid scrubbing)
    final staleKeys = <String>[];
    for (final entry in _pendingDecodeQueue.entries) {
      if (entry.value.forceRetry) continue;
      final dist = computeSequentialComicPageDistance(
        volumePageCounts: counts,
        anchorVol: _volumeIndex,
        anchorPage: _currentPage,
        targetVol: entry.value.volIdx,
        targetPage: entry.value.pageIdx,
      );
      if (dist > 14) {
        staleKeys.add(entry.key);
      }
    }
    for (final k in staleKeys) {
      _pendingDecodeQueue.remove(k);
    }

    while (_activeDecodes < _maxConcurrentDecodes &&
        _pendingDecodeQueue.isNotEmpty) {
      String? bestKey;
      int bestDist = 1 << 30;
      bool bestIsForward = false;

      for (final entry in _pendingDecodeQueue.entries) {
        final job = entry.value;
        final dist = computeSequentialComicPageDistance(
          volumePageCounts: counts,
          anchorVol: _volumeIndex,
          anchorPage: _currentPage,
          targetVol: job.volIdx,
          targetPage: job.pageIdx,
        );
        final isForward = job.volIdx > _volumeIndex ||
            (job.volIdx == _volumeIndex && job.pageIdx >= _currentPage);
        if (dist < bestDist ||
            (dist == bestDist && isForward && !bestIsForward)) {
          bestDist = dist;
          bestIsForward = isForward;
          bestKey = entry.key;
        }
      }
      if (bestKey == null) break;
      final job = _pendingDecodeQueue.remove(bestKey)!;
      _ensurePageLoaded(
        job.volIdx,
        job.pageIdx,
        forceRetry: job.forceRetry,
      );
    }
  }

  void _scheduleScrubPrefetch(int volIdx, int pageIdx) {
    _scrubPrefetchDebounce?.cancel();
    _scrubPrefetchDebounce = Timer(const Duration(milliseconds: 65), () {
      if (mounted) {
        _prefetchAround(volIdx, pageIdx);
      }
    });
  }

  void _prefetchAround(int volIdx, int centerPage) {
    final vols = _activeVolumes;
    if (volIdx < 0 || volIdx >= vols.length) return;
    final counts = _volumePageCountsSnapshot();
    final plan = buildPrioritizedPrefetchPlan(
      volumePageCounts: counts,
      anchorVol: volIdx,
      anchorPage: centerPage,
      forwardPages: 6,
      backwardPages: 3,
    );

    final unListedVols = <int>{};
    for (final item in plan) {
      final volId = vols[item.volIdx].id;
      final pages = _volumePages[volId];
      if (pages == null) {
        unListedVols.add(item.volIdx);
      } else if (item.pageIdx < pages.length) {
        _enqueuePageDecode(item.volIdx, item.pageIdx);
      }
    }

    for (final targetVol in unListedVols) {
      _ensureVolumeListed(targetVol).then((listed) {
        if (!mounted || listed.isEmpty) return;
        for (final item in plan) {
          if (item.volIdx == targetVol && item.pageIdx < listed.length) {
            _enqueuePageDecode(targetVol, item.pageIdx);
          }
        }
      }).catchError((_) {});
    }
  }

  void _evictCacheIfNeeded() {
    if (_pageBytesCache.isEmpty) return;
    final vols = _activeVolumes;
    final counts = _volumePageCountsSnapshot();
    final indexById = <String, int>{
      for (var i = 0; i < vols.length; i++) vols[i].id: i,
    };

    final entrySizes = <String, int>{};
    final entryDistances = <String, int>{};
    for (final entry in _pageBytesCache.entries) {
      final k = entry.key;
      entrySizes[k] = entry.value.length;
      final sep = k.lastIndexOf(':');
      if (sep <= 0) {
        entryDistances[k] = 999999;
        continue;
      }
      final volId = k.substring(0, sep);
      final p = int.tryParse(k.substring(sep + 1)) ?? 0;
      final v = indexById[volId];
      entryDistances[k] = v == null
          ? 999999
          : computeSequentialComicPageDistance(
              volumePageCounts: counts,
              anchorVol: _volumeIndex,
              anchorPage: _currentPage,
              targetVol: v,
              targetPage: p,
            );
    }

    final toEvict = selectComicCacheEvictionKeys(
      entryByteSizes: entrySizes,
      entryDistances: entryDistances,
      protectedVisibleKeys: _collectVisiblePageKeys(),
      maxPages: _maxCachedPages,
      maxBytes: _maxCachedBytes,
      hardMaxBytes: _hardMaxCachedBytes,
      protectedDistance: 6,
      minProtectedPages: _minProtectedCachedPages,
    );
    if (toEvict.isEmpty) return;

    final imgCache = PaintingBinding.instance.imageCache;
    for (final k in toEvict) {
      final removed = _pageBytesCache.remove(k);
      if (removed != null) {
        _cachedBytesTotal = math.max(0, _cachedBytesTotal - removed.length);
      }
      final provider = _pageProviders.remove(k);
      if (provider != null) {
        imgCache.evict(provider);
      }
      _precachedKeys.remove(k);
      _notifyPageChanged(k);
    }
  }

  Future<void> _ensurePageLoaded(
    int volIdx,
    int pageIdx, {
    bool notify = true,
    bool forceRetry = false,
  }) async {
    final vols = _activeVolumes;
    if (volIdx < 0 || volIdx >= vols.length) return;
    final vol = vols[volIdx];
    final key = '${vol.id}:$pageIdx';
    if (_pageBytesCache.containsKey(key) || _inFlightPages.contains(key)) {
      return;
    }
    if (!forceRetry && _failedPages.contains(key)) {
      return;
    }
    _pendingDecodeQueue.remove(key);
    _failedPages.remove(key);
    _inFlightPages.add(key);
    _activeDecodes++;
    try {
      final bytes = await rust.readComicPage(
        absPath: vol.absPath,
        kind: vol.kind,
        pageIndex: pageIdx,
      );
      if (!mounted) return;
      final prev = _pageBytesCache.remove(key);
      if (prev != null) {
        _cachedBytesTotal = math.max(0, _cachedBytesTotal - prev.length);
      }
      final prevProvider = _pageProviders.remove(key);
      if (prevProvider != null) {
        PaintingBinding.instance.imageCache.evict(prevProvider);
      }
      _precachedKeys.remove(key);

      final prevSize = _pageSizes[key];
      final decodedSize = decodeComicImageHeaderSize(bytes);
      bool spreadGeometryChanged = false;
      if (decodedSize != null) {
        _pageSizes[key] = decodedSize;
        if (volIdx == _volumeIndex &&
            _mode == 'double' &&
            prevSize == null &&
            decodedSize.width > decodedSize.height * 1.05) {
          spreadGeometryChanged = true;
        }
      }

      _pageBytesCache[key] = bytes;
      _cachedBytesTotal += bytes.length;
      _pageProviders[key] = _buildProviderForPage(key, bytes);
      _evictCacheIfNeeded();
      _precachePageIfNear(key, volIdx, pageIdx);

      if (notify && mounted) {
        if (spreadGeometryChanged) {
          final isDouble = _isEffectiveDouble(MediaQuery.sizeOf(context));
          if (isDouble) {
            _rebuildSpreads(isDouble: true);
            final targetSpread = _spreadIndexForPage(_currentPage);
            if (_pageCtrl != null && _pageCtrl!.hasClients) {
              _pageCtrl!.jumpToPage(targetSpread);
            }
          }
          setState(() {});
        } else {
          // Fine-grained per-tile update: zero full-reader rebuilds during scroll!
          _notifyPageChanged(key);
        }
      }
    } catch (_) {
      _failedPages.add(key);
      if (notify && mounted) {
        _notifyPageChanged(key);
      }
    } finally {
      _inFlightPages.remove(key);
      _activeDecodes = math.max(0, _activeDecodes - 1);
      _pumpDecodeQueue();
    }
  }

  // --- Progress Persistence ---

  void _scheduleSaveProgress() {
    _localDirty = true;
    _saveDebounce?.cancel();
    _saveDebounce = Timer(const Duration(milliseconds: 550), () {
      if (mounted) _persistProgressNow();
    });
  }

  void _persistProgressNow() {
    final pages = _currentVolPages;
    if (pages.isEmpty || _activeVolumes.isEmpty) return;
    _localDirty = false;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    _lastLocalSavedMs = nowMs + 50;
    _remoteAhead = null;
    final gid = _activeExtraGroupId;
    if (gid != null) {
      widget.appState.saveComicExtraProgress(
        _series.id,
        gid,
        volumeId: _volume.id,
        pageIndex: _currentPage.clamp(0, pages.length - 1),
        totalPages: pages.length,
      );
    } else {
      widget.appState.saveComicProgress(
        _series.id,
        volumeId: _volume.id,
        pageIndex: _currentPage.clamp(0, pages.length - 1),
        totalPages: pages.length,
      );
    }
    final persisted = _currentScopeSavedProgress();
    if (persisted != null) {
      _lastLocalSavedMs = persisted.updatedAtMs;
    }
  }

  // --- Smart Dual-Page Spread Builder ---

  bool _isWidePage(int volIdx, int pageIdx) {
    final sz = _pageSizes[_pageKey(volIdx, pageIdx)];
    return sz != null && sz.width > sz.height * 1.05;
  }

  void _rebuildSpreads({required bool isDouble}) {
    final pages = _currentVolPages;
    final res = <List<int>>[];
    if (pages.isEmpty) {
      _spreads = res;
      return;
    }
    if (!isDouble) {
      for (int i = 0; i < pages.length; i++) {
        res.add([i]);
      }
      _spreads = res;
      return;
    }

    int i = 0;
    final coverOff = _coverOffset;
    while (i < pages.length) {
      if (i == 0 && coverOff) {
        res.add([0]);
        i++;
      } else if (_isWidePage(_volumeIndex, i)) {
        res.add([i]);
        i++;
      } else if (i + 1 < pages.length && !_isWidePage(_volumeIndex, i + 1)) {
        res.add([i, i + 1]);
        i += 2;
      } else {
        res.add([i]);
        i++;
      }
    }
    _spreads = res;
  }

  int _spreadIndexForPage(int page) {
    for (int i = 0; i < _spreads.length; i++) {
      if (_spreads[i].contains(page)) return i;
    }
    return 0;
  }

  void _resetPageController({required int initialSpread}) {
    _pageCtrl?.dispose();
    _pageCtrl = PageController(
      initialPage: initialSpread.clamp(
        0,
        math.max(0, _spreads.length - 1),
      ),
    );
    for (final c in _pagedZoomCtrls.values) {
      c.dispose();
    }
    _pagedZoomCtrls.clear();
    _pagedScale = 1.0;
  }

  // --- Webtoon Sliding Window Management ---

  double _webtoonColumnWidth(double screenW) {
    final maxW = widget.appState.global.comicWebtoonMaxWidth;
    return screenW >= 720 ? math.min(screenW, maxW) : screenW;
  }

  double _estimatedPageHeight(int volIdx, int pageIdx, double colW) {
    final sz = _pageSizes[_pageKey(volIdx, pageIdx)];
    if (sz != null && sz.width > 0 && sz.height > 0) {
      return colW * (sz.height / sz.width);
    }
    return colW / _kDefaultPageAspect;
  }

  double _estimateOffsetForPage(int volIdx, int pageIdx, double screenW) {
    final colW = _webtoonColumnWidth(screenW);
    final gap = widget.appState.global.comicPageGap;
    double y = _kChapterBannerHeight;
    for (int p = 0; p < pageIdx; p++) {
      y += _estimatedPageHeight(volIdx, p, colW) + gap;
    }
    return y;
  }

  List<double> _chapterPageHeights(int volIdx, double colW) {
    final vols = _activeVolumes;
    if (volIdx < 0 || volIdx >= vols.length) return const [];
    final pages = _volumePages[vols[volIdx].id];
    final count = pages?.length ?? vols[volIdx].pageCount;
    return List<double>.generate(
      count,
      (p) => _estimatedPageHeight(volIdx, p, colW),
      growable: false,
    );
  }

  double _computeChapterTotalHeight(int volIdx, double colW) {
    final vols = _activeVolumes;
    if (volIdx < 0 || volIdx >= vols.length) return _kChapterBannerHeight;
    final gap = widget.appState.global.comicPageGap;
    final heights = _chapterPageHeights(volIdx, colW);
    double total = _kChapterBannerHeight;
    for (final h in heights) {
      total += h + gap;
    }
    if (volIdx >= vols.length - 1) {
      final showExtrasJump =
          _activeExtraGroupName == null && _resolvedExtras.hasGroups;
      total += _kChapterFooterHeight + (showExtrasJump ? 68.0 : 12.0);
    }
    return total;
  }

  ({
    double startOffset,
    double chapterHeight,
    double viewportHeight,
    List<double> pageHeights,
  })? _resolveWebtoonChapterBounds(int volIdx, double screenW) {
    if (!_webtoonScroll.hasClients) return null;
    final vols = _activeVolumes;
    if (volIdx < 0 || volIdx >= vols.length) return null;

    final colW = _webtoonColumnWidth(screenW);
    final pageHeights = _chapterPageHeights(volIdx, colW);
    final chapterHeight = _computeChapterTotalHeight(volIdx, colW);
    final pos = _webtoonScroll.position;
    final vpH = pos.viewportDimension > 0 ? pos.viewportDimension : 800.0;

    double? startOffset;
    final vpBox = _viewportKey.currentContext?.findRenderObject() as RenderBox?;
    if (vpBox != null && vpBox.hasSize) {
      final hdrBox = _chapterHeaderKeys[vols[volIdx].id]
          ?.currentContext
          ?.findRenderObject() as RenderBox?;
      if (hdrBox != null && hdrBox.hasSize) {
        final dy = hdrBox.localToGlobal(Offset.zero, ancestor: vpBox).dy;
        startOffset = pos.pixels + dy;
      } else {
        for (int p = 0; p < pageHeights.length; p++) {
          final pBox = _pageItemKeys[_pageKey(volIdx, p)]
              ?.currentContext
              ?.findRenderObject() as RenderBox?;
          if (pBox != null && pBox.hasSize) {
            final dy = pBox.localToGlobal(Offset.zero, ancestor: vpBox).dy;
            startOffset =
                (pos.pixels + dy) - _estimateOffsetForPage(volIdx, p, screenW);
            break;
          }
        }
      }
    }

    if (startOffset == null) {
      double acc = 0.0;
      if (volIdx > _anchorVol) {
        for (int v = _anchorVol; v < volIdx; v++) {
          acc += _computeChapterTotalHeight(v, colW);
        }
      } else if (volIdx < _anchorVol) {
        for (int v = volIdx; v < _anchorVol; v++) {
          acc -= _computeChapterTotalHeight(v, colW);
        }
      }
      startOffset = acc;
    }

    return (
      startOffset: startOffset,
      chapterHeight: chapterHeight,
      viewportHeight: vpH,
      pageHeights: pageHeights,
    );
  }

  void _setInitialWebtoonProgressForPage(
    int volIdx,
    int pageIdx,
    double screenW,
  ) {
    final colW = _webtoonColumnWidth(screenW);
    final chapterH = _computeChapterTotalHeight(volIdx, colW);
    final vpH = _webtoonScroll.hasClients &&
            _webtoonScroll.position.viewportDimension > 0
        ? _webtoonScroll.position.viewportDimension
        : (mounted ? MediaQuery.sizeOf(context).height : 800.0);
    final offset =
        pageIdx > 0 ? _estimateOffsetForPage(volIdx, pageIdx, screenW) : 0.0;
    _webtoonProgressNotifier.value = computeWebtoonChapterRatio(
      chapterStartOffset: 0.0,
      chapterHeight: chapterH,
      viewportHeight: vpH,
      currentScrollOffset: offset,
    );
  }

  void _syncWebtoonProgressFromScroll() {
    if (!mounted ||
        _mode != 'webtoon' ||
        _draggingSlider ||
        !_webtoonScroll.hasClients) {
      return;
    }
    final bounds = _resolveWebtoonChapterBounds(
      _volumeIndex,
      MediaQuery.sizeOf(context).width,
    );
    if (bounds == null) return;
    final ratio = computeWebtoonChapterRatio(
      chapterStartOffset: bounds.startOffset,
      chapterHeight: bounds.chapterHeight,
      viewportHeight: bounds.viewportHeight,
      currentScrollOffset: _webtoonScroll.offset,
    );
    if ((ratio - _webtoonProgressNotifier.value).abs() > 0.0005) {
      _webtoonProgressNotifier.value = ratio;
    }
  }

  void _applyWebtoonScrubRatio(double ratio) {
    if (!mounted || _mode != 'webtoon' || !_webtoonScroll.hasClients) return;
    final clamped = ratio.clamp(0.0, 1.0);
    final startOff = _scrubChapterStartOffset;
    final chH = _scrubChapterHeight;
    final vpH = _scrubViewportHeight;
    final pageHeights = _scrubPageHeights;
    if (startOff == null || chH == null || vpH == null || pageHeights == null) {
      return;
    }

    final resolved = resolveWebtoonScrollAtRatio(
      ratio: clamped,
      chapterStartOffset: startOff,
      bannerHeight: _kChapterBannerHeight,
      pageHeights: pageHeights,
      pageGap: widget.appState.global.comicPageGap,
      chapterHeight: chH,
      viewportHeight: vpH,
    );

    final pos = _webtoonScroll.position;
    final target = resolved.scrollOffset.clamp(
      pos.minScrollExtent,
      pos.maxScrollExtent,
    );
    if ((target - _webtoonScroll.offset).abs() > 0.5) {
      _webtoonScroll.jumpTo(target);
    }

    final total = _currentVolPages.length;
    final nextPage =
        total > 0 ? resolved.pageIndex.clamp(0, total - 1) : 0;
    if (nextPage != _currentPage) {
      setState(() {
        _currentPage = nextPage;
        _sliderValue = nextPage.toDouble();
      });
      _scheduleScrubPrefetch(_volumeIndex, nextPage);
    }
  }

  void _replaceWebtoonController({double initialOffset = 0.0}) {
    final old = _webtoonScroll;
    _retiredScrollCtrls.add(old);
    if (_retiredScrollCtrls.length > 4) {
      _retiredScrollCtrls.removeAt(0).dispose();
    }
    _scrollGeneration++;
    _webtoonScroll = ScrollController(initialScrollOffset: initialOffset);
    _webtoonZoomCtrl.value = Matrix4.identity();
    _webtoonScale = 1.0;
  }

  void _refineWebtoonScrollToPage(int volIdx, int pageIdx) {
    if (!mounted || _mode != 'webtoon' || !_webtoonScroll.hasClients) return;
    final key = _pageItemKeys[_pageKey(volIdx, pageIdx)];
    final ctx = key?.currentContext;
    final vpCtx = _viewportKey.currentContext;
    if (ctx == null || vpCtx == null) return;
    final box = ctx.findRenderObject() as RenderBox?;
    final vpBox = vpCtx.findRenderObject() as RenderBox?;
    if (box == null || vpBox == null || !box.hasSize || !vpBox.hasSize) return;
    final dy = box.localToGlobal(Offset.zero, ancestor: vpBox).dy;
    final target = (_webtoonScroll.offset + dy).clamp(
      _webtoonScroll.position.minScrollExtent,
      _webtoonScroll.position.maxScrollExtent,
    );
    if ((target - _webtoonScroll.offset).abs() > 2.0) {
      _webtoonScroll.jumpTo(target);
    }
  }

  void _maybeExpandWebtoonWindow() {
    if (_mode != 'webtoon' || _initialLoading) return;
    final vols = _activeVolumes;
    if (vols.isEmpty) return;
    if (!_webtoonScroll.hasClients) {
      // Pre-list next chapter immediately after boot if only 1 chapter mounted
      if (_streamTailVol + 1 < vols.length) {
        final next = _streamTailVol + 1;
        _ensureVolumeListed(next).then((pages) {
          if (!mounted || pages.isEmpty) return;
          if (_streamTailVol == next - 1) {
            setState(() => _streamTailVol = next);
          }
        }).catchError((_) {});
      }
      return;
    }

    final pos = _webtoonScroll.position;
    final vp = pos.viewportDimension > 0 ? pos.viewportDimension : 800.0;

    // Auto-append next chapter when approaching bottom
    if (_streamTailVol + 1 < vols.length &&
        (pos.maxScrollExtent - pos.pixels) < vp * 2.2) {
      final next = _streamTailVol + 1;
      if (!_loadingVolumes.contains(vols[next].id)) {
        _ensureVolumeListed(next).then((pages) {
          if (!mounted || pages.isEmpty) return;
          for (int p = 0; p < math.min(3, pages.length); p++) {
            _enqueuePageDecode(next, p);
          }
          if (_streamTailVol < next && next - _volumeIndex <= 2) {
            setState(() => _streamTailVol = next);
          }
        }).catchError((_) {});
      }
    }

    // Auto-prepend previous chapter when approaching top
    if (_streamHeadVol > 0 && (pos.pixels - pos.minScrollExtent) < vp * 2.0) {
      final prev = _streamHeadVol - 1;
      if (!_loadingVolumes.contains(vols[prev].id)) {
        _ensureVolumeListed(prev).then((pages) {
          if (!mounted || pages.isEmpty) return;
          final start = math.max(0, pages.length - 3);
          for (int p = pages.length - 1; p >= start; p--) {
            _enqueuePageDecode(prev, p);
          }
          if (_streamHeadVol > prev && _volumeIndex - prev <= 2) {
            setState(() => _streamHeadVol = prev);
          }
        }).catchError((_) {});
      }
    }
  }

  void _syncWebtoonReadingPosition() {
    if (!mounted || _mode != 'webtoon' || _draggingSlider) return;
    final vols = _activeVolumes;
    if (vols.isEmpty) return;
    final vpCtx = _viewportKey.currentContext;
    if (vpCtx == null) return;
    final vpBox = vpCtx.findRenderObject() as RenderBox?;
    if (vpBox == null || !vpBox.hasSize) return;

    const probeY = 96.0;
    int? bestVol;
    int? bestPage;
    double bestDist = double.infinity;

    final maxV = math.min(_streamTailVol, vols.length - 1);
    for (int v = _streamHeadVol; v <= maxV; v++) {
      final pages = _volumePages[vols[v].id];
      if (pages == null) continue;
      for (int p = 0; p < pages.length; p++) {
        final ctx = _pageItemKeys[_pageKey(v, p)]?.currentContext;
        if (ctx == null) continue;
        final box = ctx.findRenderObject() as RenderBox?;
        if (box == null || !box.hasSize) continue;
        final top = box.localToGlobal(Offset.zero, ancestor: vpBox).dy;
        final bottom = top + box.size.height;
        if (top <= probeY && bottom >= probeY) {
          bestVol = v;
          bestPage = p;
          bestDist = 0;
          break;
        }
        final dist = top > probeY ? (top - probeY) : (probeY - bottom);
        if (dist < bestDist) {
          bestDist = dist;
          bestVol = v;
          bestPage = p;
        }
      }
      if (bestDist == 0) break;
    }

    if (bestVol != null && bestPage != null) {
      final changed = bestVol != _volumeIndex || bestPage != _currentPage;
      if (changed) {
        setState(() {
          _volumeIndex = bestVol!;
          _currentPage = bestPage!;
          if (!_draggingSlider) {
            _sliderValue = bestPage.toDouble();
          }
        });
        _prefetchAround(bestVol, bestPage);
        _scheduleSaveProgress();
      }
    }
    _syncWebtoonProgressFromScroll();
  }

  void _pruneAndReanchorWebtoonOnIdle() {
    if (!mounted || _mode != 'webtoon' || !_webtoonScroll.hasClients) return;

    // 1. Cheap tail/head pruning when >= 3 chapters away from active volume (zero pixel jump)
    bool pruned = false;
    while (_volumeIndex - _streamHeadVol >= 3 && _streamHeadVol < _anchorVol) {
      _streamHeadVol++;
      pruned = true;
    }
    while (_streamTailVol - _volumeIndex >= 3 && _streamTailVol > _anchorVol) {
      _streamTailVol--;
      pruned = true;
    }
    if (pruned) {
      setState(() {});
    }

    // 2. If anchor drifted >= 4 chapters away from current chapter, re-anchor at 0px visual drift
    // (Using a fresh CustomScrollView ValueKey guarantees initialScrollOffset is applied accurately.)
    if ((_volumeIndex - _anchorVol).abs() >= 4) {
      final vols = _activeVolumes;
      if (vols.isEmpty) return;
      final vpCtx = _viewportKey.currentContext;
      final vpBox = vpCtx?.findRenderObject() as RenderBox?;
      if (vpBox == null || !vpBox.hasSize) return;

      double? newInitialOffset;
      final hdrCtx = _chapterHeaderKeys[vols[_volumeIndex].id]?.currentContext;
      final hdrBox = hdrCtx?.findRenderObject() as RenderBox?;
      if (hdrBox != null && hdrBox.hasSize) {
        final hdrDy = hdrBox.localToGlobal(Offset.zero, ancestor: vpBox).dy;
        newInitialOffset = -hdrDy;
      } else {
        final pageCtx =
            _pageItemKeys[_pageKey(_volumeIndex, _currentPage)]?.currentContext;
        final pageBox = pageCtx?.findRenderObject() as RenderBox?;
        if (pageBox != null && pageBox.hasSize) {
          final pageDy =
              pageBox.localToGlobal(Offset.zero, ancestor: vpBox).dy;
          final before = _estimateOffsetForPage(
            _volumeIndex,
            _currentPage,
            MediaQuery.sizeOf(context).width,
          );
          newInitialOffset = before - pageDy;
        }
      }

      if (newInitialOffset != null) {
        final clampedHead = math.max(0, _volumeIndex - 1);
        final clampedTail = math.min(vols.length - 1, _volumeIndex + 1);
        setState(() {
          _anchorVol = _volumeIndex;
          _streamHeadVol = _volumePages.containsKey(vols[clampedHead].id)
              ? clampedHead
              : _volumeIndex;
          _streamTailVol = _volumePages.containsKey(vols[clampedTail].id)
              ? clampedTail
              : _volumeIndex;
          _replaceWebtoonController(
            initialOffset: math.max(0.0, newInitialOffset!),
          );
        });
      }
    }
  }

  // --- Navigation & Switching ---

  Future<void> _switchScopeAndJump(
    String? nextExtraGroupId, {
    String? volumeId,
    int? pageIdx,
  }) async {
    if (nextExtraGroupId != _activeExtraGroupId) {
      if (_localDirty) _persistProgressNow();
      _activeExtraGroupId = nextExtraGroupId;
      _lastLocalSavedMs = _currentScopeSavedProgress()?.updatedAtMs ?? 0;
      _remoteAhead = null;
    }
    final vols = _activeVolumes;
    if (vols.isEmpty) return;
    int targetVolIdx = 0;
    int targetPage = pageIdx ?? 0;
    if (volumeId != null) {
      final found = vols.indexWhere((v) => v.id == volumeId);
      if (found >= 0) targetVolIdx = found;
    } else {
      final saved = _currentScopeSavedProgress();
      if (saved != null) {
        final found = vols.indexWhere((v) => v.id == saved.volumeId);
        if (found >= 0) {
          targetVolIdx = found;
          targetPage = pageIdx ?? saved.pageIndex;
        }
      }
    }
    await _jumpToVolumeAndPage(targetVolIdx, pageIdx: targetPage, save: true);
  }

  Future<void> _jumpToVolumeAndPage(
    int volIdx, {
    int pageIdx = 0,
    bool save = true,
  }) async {
    final vols = _activeVolumes;
    if (vols.isEmpty) return;
    _stopAutoScroll(notify: false);
    _scrubPrefetchDebounce?.cancel();
    _pendingDecodeQueue.clear();
    final safeVol = volIdx.clamp(0, vols.length - 1);
    final pages = await _ensureVolumeListed(safeVol);
    if (!mounted) return;
    final int safePage = pageIdx.clamp(0, math.max(0, pages.length - 1)).toInt();

    await Future.wait([
      for (int p = safePage;
          p <= math.min(safePage + 1, pages.length - 1);
          p++)
        _ensurePageLoaded(safeVol, p, notify: false),
    ]);
    if (!mounted) return;

    final size = MediaQuery.sizeOf(context);
    final isDouble = _isEffectiveDouble(size);
    _volumeIndex = safeVol;
    _currentPage = safePage;
    _sliderValue = safePage.toDouble();
    _anchorVol = safeVol;
    _streamHeadVol = safeVol;
    _streamTailVol = safeVol;

    _rebuildSpreads(isDouble: isDouble);
    _resetPageController(initialSpread: _spreadIndexForPage(safePage));

    final estOffset = _mode == 'webtoon' && safePage > 0
        ? _estimateOffsetForPage(safeVol, safePage, size.width)
        : 0.0;
    _replaceWebtoonController(initialOffset: estOffset);
    if (_mode == 'webtoon') {
      _setInitialWebtoonProgressForPage(safeVol, safePage, size.width);
    }

    setState(() {});
    _prefetchAround(safeVol, safePage);
    if (_mode == 'webtoon') {
      _maybeExpandWebtoonWindow();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (safePage > 0) {
          _refineWebtoonScrollToPage(safeVol, safePage);
        }
        _syncWebtoonProgressFromScroll();
      });
    }
    if (save) {
      _persistProgressNow();
    }
  }

  Future<void> _goPreviousVolume({bool jumpToEnd = false}) async {
    final vols = _activeVolumes;
    if (_volumeIndex <= 0) {
      AioToast.show(context, '已经是第一话了');
      return;
    }
    final prevVol = _volumeIndex - 1;
    final pages = await _ensureVolumeListed(prevVol);
    if (!mounted) return;
    final targetPage = jumpToEnd && pages.isNotEmpty ? pages.length - 1 : 0;
    await _jumpToVolumeAndPage(prevVol, pageIdx: targetPage);
    if (mounted && prevVol < vols.length) {
      AioToast.show(
        context,
        '已切换至：${formatUnifiedChapterTitle(vols[prevVol].title)}',
      );
    }
  }

  Future<void> _goNextVolume() async {
    final vols = _activeVolumes;
    if (_volumeIndex + 1 >= vols.length) {
      AioToast.show(
        context,
        _activeExtraGroupName != null ? '当前番外已是最后一话' : '已经是最后一话了',
      );
      return;
    }
    final nextVol = _volumeIndex + 1;
    await _jumpToVolumeAndPage(nextVol, pageIdx: 0);
    if (mounted && nextVol < vols.length) {
      AioToast.show(
        context,
        '已切换至：${formatUnifiedChapterTitle(vols[nextVol].title)}',
      );
    }
  }

  void _turnForward() {
    if (_mode == 'webtoon') {
      if (_webtoonScroll.hasClients) {
        final vp = _webtoonScroll.position.viewportDimension;
        final target = (_webtoonScroll.offset + vp * 0.68).clamp(
          _webtoonScroll.position.minScrollExtent,
          _webtoonScroll.position.maxScrollExtent,
        );
        _webtoonScroll.animateTo(
          target,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
        );
      }
      return;
    }
    if (_pageCtrl == null || !_pageCtrl!.hasClients) return;
    final cur = _pageCtrl!.page?.round() ?? _spreadIndexForPage(_currentPage);
    if (cur + 1 < _spreads.length) {
      _pageCtrl!.nextPage(
        duration: AioMotion.fast,
        curve: AioMotion.smooth,
      );
    } else if (_volumeIndex + 1 < _activeVolumes.length) {
      _goNextVolume();
    } else {
      AioToast.show(context, '已经是最后一页');
    }
  }

  void _turnBackward() {
    if (_mode == 'webtoon') {
      if (_webtoonScroll.hasClients) {
        final vp = _webtoonScroll.position.viewportDimension;
        final target = (_webtoonScroll.offset - vp * 0.68).clamp(
          _webtoonScroll.position.minScrollExtent,
          _webtoonScroll.position.maxScrollExtent,
        );
        _webtoonScroll.animateTo(
          target,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
        );
      }
      return;
    }
    if (_pageCtrl == null || !_pageCtrl!.hasClients) return;
    final cur = _pageCtrl!.page?.round() ?? _spreadIndexForPage(_currentPage);
    if (cur > 0) {
      _pageCtrl!.previousPage(
        duration: AioMotion.fast,
        curve: AioMotion.smooth,
      );
    } else if (_volumeIndex > 0) {
      _goPreviousVolume(jumpToEnd: true);
    } else {
      AioToast.show(context, '已经是第一页');
    }
  }

  void _switchMode(String newMode) {
    if (newMode == _mode) return;
    _stopAutoScroll(notify: false);
    widget.appState.setComicModeOverride(_series.id, newMode);
    final size = MediaQuery.sizeOf(context);
    final nextDouble =
        newMode == 'double' && size.width > size.height && size.width >= 600;
    _lastEffectiveDouble = nextDouble;
    _rebuildSpreads(isDouble: nextDouble);
    _resetPageController(initialSpread: _spreadIndexForPage(_currentPage));

    if (newMode == 'webtoon') {
      _anchorVol = _volumeIndex;
      _streamHeadVol = _volumeIndex;
      _streamTailVol = _volumeIndex;
      final estOffset = _currentPage > 0
          ? _estimateOffsetForPage(_volumeIndex, _currentPage, size.width)
          : 0.0;
      _replaceWebtoonController(initialOffset: estOffset);
      _setInitialWebtoonProgressForPage(_volumeIndex, _currentPage, size.width);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _maybeExpandWebtoonWindow();
        if (_currentPage > 0) {
          _refineWebtoonScrollToPage(_volumeIndex, _currentPage);
        }
        _syncWebtoonProgressFromScroll();
      });
    }
    setState(() {});
  }

  void _toggleRtl() {
    widget.appState.setComicRtlOverride(_series.id, !_rtl);
    setState(() {});
  }

  void _toggleCoverOffset() {
    final next = !_coverOffset;
    widget.appState.setComicCoverOffsetOverride(_series.id, next);
    final isDouble = _isEffectiveDouble(MediaQuery.sizeOf(context));
    _lastCoverOffset = next;
    _rebuildSpreads(isDouble: isDouble);
    _resetPageController(initialSpread: _spreadIndexForPage(_currentPage));
    setState(() {});
  }

  void _toggleHud([bool? show]) {
    final next = show ?? !_showHud;
    if (next) {
      _stopAutoScroll(notify: false);
      if (_mode == 'webtoon') {
        _syncWebtoonProgressFromScroll();
      }
    }
    setState(() {
      _showHud = next;
      if (!next) _showSettings = false;
    });
  }

  // --- Auto-Scroll (Webtoon) ---

  void _toggleAutoScroll() {
    if (_autoScrolling) {
      _stopAutoScroll();
    } else {
      _startAutoScroll();
    }
  }

  void _startAutoScroll() {
    if (_mode != 'webtoon') return;
    _autoScrollTicker ??= createTicker(_onAutoScrollTick);
    _lastAutoTick = null;
    if (!_autoScrollTicker!.isActive) {
      _autoScrollTicker!.start();
    }
    setState(() {
      _autoScrolling = true;
      _showHud = false;
      _showSettings = false;
    });
  }

  void _stopAutoScroll({bool notify = true}) {
    _autoScrollTicker?.stop();
    _lastAutoTick = null;
    if (_autoScrolling) {
      if (notify && mounted) {
        setState(() => _autoScrolling = false);
      } else {
        _autoScrolling = false;
      }
    }
  }

  void _onAutoScrollTick(Duration elapsed) {
    if (!mounted || !_autoScrolling || _mode != 'webtoon') {
      _stopAutoScroll(notify: false);
      return;
    }
    final prev = _lastAutoTick;
    _lastAutoTick = elapsed;
    if (prev == null || !_webtoonScroll.hasClients) return;
    final dt = (elapsed - prev).inMicroseconds / 1000000.0;
    if (dt <= 0 || dt > 0.25) return;
    final speed = widget.appState.global.comicAutoScrollSpeed;
    final next = _webtoonScroll.offset + speed * dt;
    final maxExt = _webtoonScroll.position.maxScrollExtent;
    if (next >= maxExt && _streamTailVol >= _activeVolumes.length - 1) {
      _webtoonScroll.jumpTo(maxExt);
      _stopAutoScroll();
      return;
    }
    _webtoonScroll.jumpTo(next.clamp(_webtoonScroll.position.minScrollExtent, maxExt));
  }

  // --- Centered Double-Tap Zoom ---

  void _animateZoom(
    TransformationController ctrl,
    Matrix4 target, {
    required VoidCallback onScaleUpdated,
  }) {
    _zoomAnimCtrl?.dispose();
    _zoomAnimTarget = ctrl;
    _zoomAnimCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 190),
    );
    _zoomMatrixAnim = Matrix4Tween(begin: ctrl.value, end: target).animate(
      CurvedAnimation(parent: _zoomAnimCtrl!, curve: Curves.easeOutCubic),
    )..addListener(() {
        _zoomAnimTarget?.value = _zoomMatrixAnim!.value;
      });
    _zoomAnimCtrl!.addStatusListener((status) {
      if (status == AnimationStatus.completed ||
          status == AnimationStatus.dismissed) {
        onScaleUpdated();
      }
    });
    _zoomAnimCtrl!.forward();
  }

  void _handleDoubleTapZoom(
    TransformationController ctrl,
    Size viewportSize, {
    required void Function(double scale) onScaleChanged,
  }) {
    final currentScale = ctrl.value.getMaxScaleOnAxis();
    if (currentScale > 1.05) {
      _animateZoom(
        ctrl,
        Matrix4.identity(),
        onScaleUpdated: () {
          if (mounted) onScaleChanged(1.0);
        },
      );
      onScaleChanged(1.0);
    } else {
      const targetScale = 2.25;
      final fx = _doubleTapLocalPos.dx.clamp(0.0, viewportSize.width);
      final fy = _doubleTapLocalPos.dy.clamp(0.0, viewportSize.height);
      final rawTx = fx * (1.0 - targetScale);
      final rawTy = fy * (1.0 - targetScale);
      final minTx = viewportSize.width * (1.0 - targetScale);
      final minTy = viewportSize.height * (1.0 - targetScale);
      final tx = rawTx.clamp(minTx, 0.0);
      final ty = rawTy.clamp(minTy, 0.0);
      final mat = Matrix4.identity()
        ..setEntry(0, 0, targetScale)
        ..setEntry(1, 1, targetScale)
        ..setEntry(0, 3, tx)
        ..setEntry(1, 3, ty);
      _animateZoom(
        ctrl,
        mat,
        onScaleUpdated: () {
          if (mounted) onScaleChanged(targetScale);
        },
      );
      onScaleChanged(targetScale);
    }
  }

  // --- 4-4-1 Tap Handling & Keyboard ---

  void _handleReaderTap(TapUpDetails details, Size contentSize) {
    if (_autoScrolling) {
      _stopAutoScroll();
      return;
    }
    if (details.kind == PointerDeviceKind.mouse ||
        details.kind == PointerDeviceKind.trackpad) {
      _toggleHud();
      return;
    }
    if (_showHud) {
      _toggleHud(false);
      return;
    }
    final activeScale = _mode == 'webtoon' ? _webtoonScale : _pagedScale;
    final x = details.localPosition.dx;
    final y = details.localPosition.dy;
    final col = x < contentSize.width / 3
        ? 0
        : (x < contentSize.width * 2 / 3 ? 1 : 2);
    final row = y < contentSize.height / 3
        ? 0
        : (y < contentSize.height * 2 / 3 ? 1 : 2);

    // Center cell ALWAYS toggles HUD
    if (row == 1 && col == 1) {
      _toggleHud();
      return;
    }

    // While zoomed in, avoid accidental page flips on edge taps
    if (activeScale > 1.03) {
      return;
    }

    if (_mode == 'webtoon') {
      // 4 upper cells (top row + mid-left) -> scroll up ~2/3
      // 4 lower cells (bottom row + mid-right) -> scroll down ~2/3
      if (row == 0 || (row == 1 && col == 0)) {
        _turnBackward();
      } else {
        _turnForward();
      }
    } else {
      // Horizontal paged mode: left 3 cells & right 3 cells respect RTL
      if (col == 0) {
        if (_rtl) {
          _turnForward();
        } else {
          _turnBackward();
        }
      } else if (col == 2) {
        if (_rtl) {
          _turnBackward();
        } else {
          _turnForward();
        }
      } else if (row == 0) {
        _turnBackward();
      } else {
        _turnForward();
      }
    }
  }

  void _handleKey(KeyEvent event) {
    if (event is! KeyDownEvent) return;
    if (HardwareKeyboard.instance.isControlPressed ||
        HardwareKeyboard.instance.isAltPressed) {
      return;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape) {
      if (_showSettings) {
        setState(() => _showSettings = false);
      } else if (_showHud) {
        _toggleHud(false);
      } else {
        _exitReader();
      }
      return;
    }
    if (_mode == 'webtoon') {
      if (key == LogicalKeyboardKey.arrowDown ||
          key == LogicalKeyboardKey.space ||
          key == LogicalKeyboardKey.pageDown) {
        _turnForward();
      } else if (key == LogicalKeyboardKey.arrowUp ||
          key == LogicalKeyboardKey.pageUp) {
        _turnBackward();
      }
    } else {
      if (key == LogicalKeyboardKey.space ||
          key == LogicalKeyboardKey.pageDown) {
        _turnForward();
      } else if (key == LogicalKeyboardKey.pageUp) {
        _turnBackward();
      } else if (key == LogicalKeyboardKey.arrowRight) {
        if (_rtl) {
          _turnBackward();
        } else {
          _turnForward();
        }
      } else if (key == LogicalKeyboardKey.arrowLeft) {
        if (_rtl) {
          _turnForward();
        } else {
          _turnBackward();
        }
      }
    }
  }

  // --- Secondary Sheets / Detail Navigation ---

  Future<void> _openDetailPage() async {
    _toggleHud(false);
    final res = await Navigator.of(context).push<ComicJumpResult>(
      MaterialPageRoute(
        builder: (_) => ComicDetailPage(
          series: _series,
          appState: widget.appState,
          music: widget.music,
          fromReader: true,
          initialExtraGroupId: _activeExtraGroupId,
        ),
      ),
    );
    if (!mounted) return;
    WindowChrome.setImmersive(true);
    if (res != null) {
      await _switchScopeAndJump(
        res.extraGroupId,
        volumeId: res.volumeId,
        pageIdx: res.pageIndex,
      );
    }
  }

  Future<void> _openChapterDrawer({String? initialScopeGroupId}) async {
    bool reverse = false;
    String query = '';
    String? drawerGroupId = initialScopeGroupId ?? _activeExtraGroupId;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF15171F),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          final resolved = _resolvedExtras;
          final activeGroup = resolved.groupById(drawerGroupId);
          final effGroupId = activeGroup?.group.id;
          final vols =
              activeGroup == null ? resolved.mainVolumes : activeGroup.volumes;
          final indexed = List.generate(vols.length, (i) => (i, vols[i]));
          var filtered = query.isEmpty
              ? indexed
              : indexed
                  .where(
                    (e) {
                      final q = query.toLowerCase();
                      return e.$2.title.toLowerCase().contains(q) ||
                          formatUnifiedChapterTitle(e.$2.title)
                              .toLowerCase()
                              .contains(q);
                    },
                  )
                  .toList();
          if (reverse) filtered = filtered.reversed.toList();
          final accent = Theme.of(context).colorScheme.primary;
          final scopeSaved = effGroupId == null
              ? widget.appState.comicProgress[_series.id]
              : widget.appState.comicExtraProgressFor(_series.id, effGroupId);

          return SafeArea(
            child: DraggableScrollableSheet(
              expand: false,
              initialChildSize: 0.62,
              maxChildSize: 0.9,
              builder: (_, scrollCtrl) => Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 0, 12, 8),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            '目录（共 ${resolved.formatCountLabel()}）',
                            style: const TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w600,
                              color: Colors.white,
                            ),
                          ),
                        ),
                        TextButton.icon(
                          onPressed: () =>
                              setModalState(() => reverse = !reverse),
                          icon: Icon(
                            reverse
                                ? Icons.arrow_upward_rounded
                                : Icons.arrow_downward_rounded,
                            size: 16,
                            color: Colors.white70,
                          ),
                          label: Text(
                            reverse ? '倒序' : '正序',
                            style: const TextStyle(
                              fontSize: 12.5,
                              color: Colors.white70,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (resolved.hasGroups)
                    SizedBox(
                      height: 34,
                      child: ListView(
                        scrollDirection: Axis.horizontal,
                        padding: const EdgeInsets.symmetric(horizontal: 20),
                        children: [
                          _ComicHudChip(
                            label: '正文 (${resolved.mainCount})',
                            active: effGroupId == null,
                            accent: accent,
                            onTap: () => setModalState(() {
                              drawerGroupId = null;
                              query = '';
                            }),
                          ),
                          for (final g in resolved.groups) ...[
                            const SizedBox(width: 8),
                            _ComicHudChip(
                              label: '${g.group.name} (${g.volumes.length})',
                              active: effGroupId == g.group.id,
                              accent: accent,
                              onTap: () => setModalState(() {
                                drawerGroupId = g.group.id;
                                query = '';
                              }),
                            ),
                          ],
                        ],
                      ),
                    ),
                  if (resolved.hasGroups) const SizedBox(height: 10),
                  if (vols.length > 12)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
                      child: SizedBox(
                        height: 36,
                        child: TextField(
                          style: const TextStyle(color: Colors.white, fontSize: 13),
                          onChanged: (v) =>
                              setModalState(() => query = v.trim()),
                          decoration: InputDecoration(
                            hintText: '筛选话数或标题',
                            hintStyle: const TextStyle(color: Colors.white38),
                            prefixIcon: const Icon(
                              Icons.search_rounded,
                              size: 17,
                              color: Colors.white54,
                            ),
                            isDense: true,
                            filled: true,
                            fillColor: Colors.white.withValues(alpha: 0.06),
                            contentPadding:
                                const EdgeInsets.symmetric(vertical: 6),
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(18),
                              borderSide: const BorderSide(color: _kComicHudBorder),
                            ),
                            enabledBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(18),
                              borderSide: const BorderSide(color: _kComicHudBorder),
                            ),
                          ),
                        ),
                      ),
                    ),
                  const Divider(height: 1, color: Color(0x1FFFFFFF)),
                  Expanded(
                    child: filtered.isEmpty
                        ? const Center(
                            child: Text(
                              '该分组暂无话次',
                              style: TextStyle(color: Colors.white54, fontSize: 13.5),
                            ),
                          )
                        : ListView.separated(
                            controller: scrollCtrl,
                            itemCount: filtered.length,
                            separatorBuilder: (_, _) => const Divider(
                              height: 1,
                              indent: 20,
                              color: Color(0x14FFFFFF),
                            ),
                            itemBuilder: (_, idx) {
                              final v = filtered[idx].$2;
                              final isActiveReading =
                                  effGroupId == _activeExtraGroupId &&
                                      v.id == _volume.id;
                              final isSavedInOtherScope =
                                  !isActiveReading &&
                                      scopeSaved != null &&
                                      scopeSaved.volumeId == v.id;
                              return ListTile(
                                dense: true,
                                leading: (isActiveReading || isSavedInOtherScope)
                                    ? Icon(
                                        Icons.my_location_rounded,
                                        size: 16,
                                        color: accent,
                                      )
                                    : null,
                                minLeadingWidth: 18,
                                title: Text(
                                  formatUnifiedChapterTitle(v.title),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 14,
                                    fontFeatures: kTabularFigures,
                                    fontWeight: isActiveReading
                                        ? FontWeight.w600
                                        : FontWeight.w400,
                                    color: isActiveReading
                                        ? accent
                                        : Colors.white.withValues(alpha: 0.9),
                                  ),
                                ),
                                subtitle: Text(
                                  isActiveReading
                                      ? '看到第 ${_currentPage + 1}/${v.pageCount} 页'
                                      : (isSavedInOtherScope
                                          ? '上次看到第 ${scopeSaved.pageIndex + 1}/${scopeSaved.totalPages} 页'
                                          : '${v.pageCount} 页'),
                                  style: const TextStyle(
                                    fontSize: 11.5,
                                    color: Colors.white54,
                                  ),
                                ),
                                onTap: () {
                                  Navigator.pop(ctx);
                                  _toggleHud(false);
                                  if (!isActiveReading) {
                                    _switchScopeAndJump(
                                      effGroupId,
                                      volumeId: v.id,
                                      pageIdx: isSavedInOtherScope
                                          ? scopeSaved.pageIndex
                                          : 0,
                                    );
                                  }
                                },
                              );
                            },
                          ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  // --- Per-Page Image Save & Copy (Untouched Original Format) ---

  static String _detectImageExt(String? pageName, Uint8List bytes) {
    if (pageName != null && pageName.isNotEmpty) {
      final dot = pageName.lastIndexOf('.');
      if (dot >= 0 && dot + 1 < pageName.length) {
        final rawExt = pageName.substring(dot + 1).toLowerCase();
        switch (rawExt) {
          case 'jpeg':
          case 'jpg':
            return 'jpg';
          case 'png':
          case 'webp':
          case 'avif':
          case 'gif':
          case 'bmp':
            return rawExt;
        }
      }
    }
    if (bytes.length >= 4 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47) {
      return 'png';
    }
    if (bytes.length >= 3 &&
        bytes[0] == 0xFF &&
        bytes[1] == 0xD8 &&
        bytes[2] == 0xFF) {
      return 'jpg';
    }
    if (bytes.length >= 12 &&
        bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45 &&
        bytes[10] == 0x42 &&
        bytes[11] == 0x50) {
      return 'webp';
    }
    if (bytes.length >= 12 &&
        bytes[4] == 0x66 &&
        bytes[5] == 0x74 &&
        bytes[6] == 0x79 &&
        bytes[7] == 0x70) {
      final brand = String.fromCharCodes(bytes.sublist(8, 12));
      if (brand == 'avif' || brand == 'avis' || brand == 'mif1') {
        return 'avif';
      }
    }
    if (bytes.length >= 4 &&
        bytes[0] == 0x47 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x38) {
      return 'gif';
    }
    if (bytes.length >= 2 && bytes[0] == 0x42 && bytes[1] == 0x4D) {
      return 'bmp';
    }
    return 'jpg';
  }

  static String _mimeForImageExt(String ext) {
    switch (ext) {
      case 'png':
        return 'image/png';
      case 'webp':
        return 'image/webp';
      case 'avif':
        return 'image/avif';
      case 'gif':
        return 'image/gif';
      case 'bmp':
        return 'image/bmp';
      default:
        return 'image/jpeg';
    }
  }

  static String _sanitizeFilePart(String raw) {
    final cleaned = raw
        .trim()
        .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]+'), '_')
        .replaceAll(RegExp(r'\s+'), ' ')
        .replaceAll(RegExp(r'^[\.\s_]+|[\.\s_]+$'), '');
    if (cleaned.length > 48) return cleaned.substring(0, 48).trim();
    return cleaned;
  }

  String _suggestPageFileName(int volIdx, int pageIdx, String ext) {
    final vols = _activeVolumes;
    final seriesPart = _sanitizeFilePart(_series.title);
    final volPart = (volIdx >= 0 && volIdx < vols.length)
        ? _sanitizeFilePart(formatUnifiedChapterTitle(vols[volIdx].title))
        : '';
    final pageStr = 'P${(pageIdx + 1).toString().padLeft(3, '0')}';
    final parts = <String>[
      if (seriesPart.isNotEmpty) seriesPart,
      if (volPart.isNotEmpty && volPart != seriesPart) volPart,
      pageStr,
    ];
    final base = parts.isEmpty ? 'AiO_$pageStr' : parts.join('_');
    return '$base.$ext';
  }

  Future<(Uint8List rawBytes, String ext, String fileName)?> _loadRawPageData(
    int volIdx,
    int pageIdx,
  ) async {
    final vols = _activeVolumes;
    if (volIdx < 0 || volIdx >= vols.length) return null;
    final vol = vols[volIdx];
    final raw = await rust.readComicPageRaw(
      absPath: vol.absPath,
      kind: vol.kind,
      pageIndex: pageIdx,
    );
    final pages = _volumePages[vol.id];
    final pageName =
        (pages != null && pageIdx >= 0 && pageIdx < pages.length)
            ? pages[pageIdx].name
            : null;
    final ext = _detectImageExt(pageName, raw);
    final fileName = _suggestPageFileName(volIdx, pageIdx, ext);
    return (raw, ext, fileName);
  }

  Future<void> _saveComicPageAsWindows(int volIdx, int pageIdx) async {
    try {
      final loaded = await _loadRawPageData(volIdx, pageIdx);
      if (loaded == null || !mounted) return;
      final (raw, ext, fileName) = loaded;
      final savedUri = await FilePicker.saveFile(
        fileName: fileName,
        bytes: raw,
        mimeType: _mimeForImageExt(ext),
        dialogTitle: '另存为原图',
      );
      if (!mounted || savedUri == null) return;
      final localPath = savedUri.scheme == 'file' ? savedUri.toFilePath() : null;
      AioToast.show(
        context,
        '已保存原图（${ext.toUpperCase()}）',
        tone: AioToastTone.success,
        actionLabel: localPath != null ? '查看' : null,
        onTap: localPath != null
            ? () => QuickDropPlatform.revealInFolder(localPath)
            : null,
      );
    } catch (e) {
      if (mounted) {
        AioToast.show(context, '保存失败：$e', tone: AioToastTone.error);
      }
    }
  }

  Future<void> _copyComicPageToClipboardWindows(int volIdx, int pageIdx) async {
    ui.Codec? codec;
    ui.Image? image;
    try {
      final vols = _activeVolumes;
      if (volIdx < 0 || volIdx >= vols.length) return;
      final vol = vols[volIdx];
      final key = _pageKey(volIdx, pageIdx);
      final displayBytes = _pageBytesCache[key] ??
          await rust.readComicPage(
            absPath: vol.absPath,
            kind: vol.kind,
            pageIndex: pageIdx,
          );
      codec = await ui.instantiateImageCodec(displayBytes);
      final frame = await codec.getNextFrame();
      image = frame.image;
      final rgba = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (rgba == null) {
        throw StateError('无法解码图片像素数据');
      }
      final ok = await QuickDropPlatform.copyRgbaImageToClipboard(
        width: image.width,
        height: image.height,
        rgba: rgba.buffer.asUint8List(
          rgba.offsetInBytes,
          rgba.lengthInBytes,
        ),
      );
      if (!mounted) return;
      if (ok) {
        AioToast.show(
          context,
          '已复制本张图片到剪贴板',
          tone: AioToastTone.success,
          duration: const Duration(milliseconds: 1600),
        );
      } else {
        AioToast.show(context, '复制到剪贴板失败', tone: AioToastTone.error);
      }
    } catch (e) {
      if (mounted) {
        AioToast.show(context, '复制失败：$e', tone: AioToastTone.error);
      }
    } finally {
      image?.dispose();
      codec?.dispose();
    }
  }

  Future<void> _saveComicPageOriginalAndroid(int volIdx, int pageIdx) async {
    try {
      final loaded = await _loadRawPageData(volIdx, pageIdx);
      if (loaded == null || !mounted) return;
      final (raw, ext, fileName) = loaded;
      await QuickDropPlatform.saveImageBytesToGallery(
        raw,
        fileName: fileName,
      );
      if (!mounted) return;
      AioToast.show(
        context,
        '已保存原图到相册（Pictures/AiO · ${ext.toUpperCase()}）',
        tone: AioToastTone.success,
      );
    } catch (e) {
      if (mounted) {
        AioToast.show(context, '保存到相册失败：$e', tone: AioToastTone.error);
      }
    }
  }

  Future<void> _showDesktopPageContextMenu(
    int volIdx,
    int pageIdx,
    Offset globalPos,
  ) async {
    final overlay =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    final size = overlay?.size ?? MediaQuery.sizeOf(context);
    final action = await showMenu<String>(
      context: context,
      color: const Color(0xFF1B1E28),
      elevation: 10,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: const BorderSide(color: _kComicHudBorder),
      ),
      position: RelativeRect.fromLTRB(
        globalPos.dx,
        globalPos.dy,
        math.max(0.0, size.width - globalPos.dx),
        math.max(0.0, size.height - globalPos.dy),
      ),
      items: const [
        PopupMenuItem<String>(
          value: 'save_as',
          height: 40,
          child: Row(
            children: [
              Icon(Icons.save_alt_rounded, size: 17, color: Colors.white),
              SizedBox(width: 10),
              Text(
                '另存为…',
                style: TextStyle(color: Colors.white, fontSize: 13.5),
              ),
            ],
          ),
        ),
        PopupMenuItem<String>(
          value: 'copy',
          height: 40,
          child: Row(
            children: [
              Icon(Icons.copy_rounded, size: 17, color: Colors.white),
              SizedBox(width: 10),
              Text(
                '复制本张',
                style: TextStyle(color: Colors.white, fontSize: 13.5),
              ),
            ],
          ),
        ),
      ],
    );
    if (!mounted || action == null) return;
    if (action == 'save_as') {
      await _saveComicPageAsWindows(volIdx, pageIdx);
    } else if (action == 'copy') {
      await _copyComicPageToClipboardWindows(volIdx, pageIdx);
    }
  }

  Future<void> _showMobilePageActionSheet(int volIdx, int pageIdx) async {
    HapticFeedback.mediumImpact();
    final vols = _activeVolumes;
    final volTitle = (volIdx >= 0 && volIdx < vols.length)
        ? formatUnifiedChapterTitle(vols[volIdx].title)
        : '';
    final chosen = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: const Color(0xFF15171F),
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        volTitle.isNotEmpty
                            ? '$volTitle · 第 ${pageIdx + 1} 页'
                            : '第 ${pageIdx + 1} 页',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white60,
                          fontSize: 12.5,
                          fontFeatures: kTabularFigures,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              ListTile(
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
                leading: const Icon(
                  Icons.download_rounded,
                  color: Colors.white,
                ),
                title: const Text(
                  '保存原图到相册',
                  style: TextStyle(color: Colors.white, fontSize: 15),
                ),
                subtitle: const Text(
                  '保持原格式无损保存到 Pictures/AiO',
                  style: TextStyle(color: Colors.white54, fontSize: 12),
                ),
                onTap: () => Navigator.pop(ctx, 'save_gallery'),
              ),
            ],
          ),
        ),
      ),
    );
    if (Platform.isAndroid) {
      WindowChrome.setImmersive(true);
    }
    if (!mounted || chosen != 'save_gallery') return;
    await _saveComicPageOriginalAndroid(volIdx, pageIdx);
  }

  Widget _wrapPageImageGestures({
    required int volIdx,
    required int pageIdx,
    required Widget child,
  }) {
    if (Platform.isWindows) {
      return GestureDetector(
        behavior: HitTestBehavior.translucent,
        onSecondaryTapUp: (d) =>
            _showDesktopPageContextMenu(volIdx, pageIdx, d.globalPosition),
        child: child,
      );
    }
    if (Platform.isAndroid) {
      return GestureDetector(
        behavior: HitTestBehavior.translucent,
        onLongPress: () => _showMobilePageActionSheet(volIdx, pageIdx),
        child: child,
      );
    }
    return child;
  }

  // --- Page Image Widgets ---

  Widget _buildWebtoonPageWidget(int volIdx, int pageIdx, double colW) {
    final key = _pageKey(volIdx, pageIdx);
    final gap = widget.appState.global.comicPageGap;

    return Padding(
      key: _keyForPage(volIdx, pageIdx),
      padding: EdgeInsets.only(bottom: gap),
      child: Center(
        child: ValueListenableBuilder<int>(
          valueListenable: _notifierForPage(key),
          builder: (context, _, _) {
            final bytes = _pageBytesCache[key];
            final provider =
                _pageProviders[key] ?? (bytes != null ? MemoryImage(bytes) : null);
            final failed = _failedPages.contains(key);
            if (provider == null && !failed) {
              _enqueuePageDecode(volIdx, pageIdx);
            }
            final estH = _estimatedPageHeight(volIdx, pageIdx, colW);

            return SizedBox(
              width: colW,
              height: estH,
              child: provider != null
                  ? _wrapPageImageGestures(
                      volIdx: volIdx,
                      pageIdx: pageIdx,
                      child: Image(
                        image: provider,
                        width: colW,
                        height: estH,
                        fit: BoxFit.fill,
                        gaplessPlayback: true,
                        filterQuality: FilterQuality.medium,
                      ),
                    )
                  : failed
                      ? Container(
                          color: const Color(0xFF12141B),
                          alignment: Alignment.center,
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(
                                Icons.broken_image_outlined,
                                color: Colors.white38,
                                size: 26,
                              ),
                              const SizedBox(height: 8),
                              Text(
                                '第 ${pageIdx + 1} 页读取失败',
                                style: const TextStyle(
                                  color: Colors.white54,
                                  fontSize: 12.5,
                                ),
                              ),
                              const SizedBox(height: 8),
                              TextButton(
                                onPressed: () => _enqueuePageDecode(
                                  volIdx,
                                  pageIdx,
                                  forceRetry: true,
                                ),
                                child: const Text('点击重试'),
                              ),
                            ],
                          ),
                        )
                      : Container(
                          color: const Color(0xFF12141B),
                          alignment: Alignment.center,
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const SizedBox(
                                width: 22,
                                height: 22,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: Colors.white38,
                                ),
                              ),
                              const SizedBox(height: 8),
                              Text(
                                '${pageIdx + 1}',
                                style: const TextStyle(
                                  color: Colors.white24,
                                  fontSize: 12,
                                ),
                              ),
                            ],
                          ),
                        ),
            );
          },
        ),
      ),
    );
  }

  Widget _buildChapterBanner(int volIdx) {
    final vols = _activeVolumes;
    if (volIdx < 0 || volIdx >= vols.length) {
      return const SizedBox(height: _kChapterBannerHeight);
    }
    final vol = vols[volIdx];
    return SizedBox(
      key: _keyForChapterHeader(volIdx),
      height: _kChapterBannerHeight,
      child: Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: Row(
            children: [
              const Expanded(
                child: Divider(
                  height: 1,
                  thickness: 0.6,
                  color: Color(0x24FFFFFF),
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                child: Text(
                  '${formatUnifiedChapterTitle(vol.title)} · ${vol.pageCount}页',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white54,
                    fontSize: 11.5,
                    fontFeatures: kTabularFigures,
                    fontWeight: FontWeight.w500,
                    letterSpacing: 0.2,
                  ),
                ),
              ),
              const Expanded(
                child: Divider(
                  height: 1,
                  thickness: 0.6,
                  color: Color(0x24FFFFFF),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildChapterEndDivider(int volIdx) {
    final vols = _activeVolumes;
    if (volIdx < 0 || volIdx >= vols.length) {
      return const SizedBox.shrink();
    }
    final vol = vols[volIdx];
    final pages = _volumePages[vol.id];
    final totalPages = pages?.length ?? vol.pageCount;
    final extraName = _activeExtraGroupName;
    final resolved = _resolvedExtras;
    final showExtrasJump = extraName == null && resolved.hasGroups;

    return Padding(
      padding: EdgeInsets.symmetric(vertical: showExtrasJump ? 14 : 6),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            height: _kChapterFooterHeight,
            child: Center(
              child: Text(
                extraName != null
                    ? '— $extraName 完（共 $totalPages 页）—'
                    : (showExtrasJump
                        ? '— 正文完（共 $totalPages 页）—'
                        : '— 全篇完（共 $totalPages 页）—'),
                style: const TextStyle(
                  color: Colors.white38,
                  fontSize: 11.5,
                  letterSpacing: 0.3,
                ),
              ),
            ),
          ),
          if (showExtrasJump)
            TextButton.icon(
              onPressed: () => _openChapterDrawer(
                initialScopeGroupId: resolved.groups.first.group.id,
              ),
              style: TextButton.styleFrom(
                foregroundColor: Colors.white70,
                visualDensity: VisualDensity.compact,
              ),
              icon: const Icon(Icons.auto_stories_outlined, size: 15),
              label: Text(
                '查看番外（${resolved.extraCount} 话）',
                style: const TextStyle(fontSize: 12),
              ),
            ),
        ],
      ),
    );
  }

  SliverList _buildWebtoonChapterSliver(
    int volIdx,
    double colW, {
    required bool reverseOrder,
    Key? sliverKey,
  }) {
    final vols = _activeVolumes;
    final vol = vols[volIdx];
    final pages = _volumePages[vol.id] ?? const <ComicPageInfo>[];
    final isLast = volIdx >= vols.length - 1;
    // Keep inter-chapter spacing ultra-tight: only the final chapter has an end footer
    final totalChildren = pages.length + 1 + (isLast ? 1 : 0);

    return SliverList(
      key: sliverKey,
      delegate: SliverChildBuilderDelegate(
        (context, rawIdx) {
          // For slivers placed BEFORE CustomScrollView.center (GrowthDirection.reverse),
          // index 0 is closest to the center sliver (bottom of chapter) and
          // index totalChildren-1 is furthest up (top banner of chapter).
          final logicalIdx =
              reverseOrder ? (totalChildren - 1 - rawIdx) : rawIdx;
          if (logicalIdx == 0) {
            return _buildChapterBanner(volIdx);
          }
          if (isLast && logicalIdx == totalChildren - 1) {
            return _buildChapterEndDivider(volIdx);
          }
          final pageIdx = logicalIdx - 1;
          return _buildWebtoonPageWidget(volIdx, pageIdx, colW);
        },
        childCount: totalChildren,
      ),
    );
  }

  Widget _buildWebtoonView(Size contentSize) {
    final colW = _webtoonColumnWidth(contentSize.width);
    final maxVol = math.max(0, _activeVolumes.length - 1);
    final safeAnchor = _anchorVol.clamp(0, maxVol);
    final safeHead = _streamHeadVol.clamp(0, safeAnchor);
    final safeTail = _streamTailVol.clamp(safeAnchor, maxVol);
    final centerKey = ValueKey('comic_anchor_${_scrollGeneration}_$safeAnchor');

    final slivers = <Widget>[
      // Flutter lays out slivers BEFORE `center` backwards starting from `center` toward index 0,
      // so `v = safeAnchor - 1` MUST be placed immediately before `center` (last in this loop),
      // and `v = safeHead` at index 0 (furthest up).
      for (int v = safeHead; v < safeAnchor; v++)
        _buildWebtoonChapterSliver(v, colW, reverseOrder: true),
      // Anchor chapter (center sliver)
      _buildWebtoonChapterSliver(
        safeAnchor,
        colW,
        reverseOrder: false,
        sliverKey: centerKey,
      ),
      // Subsequent chapters grow downwards after center
      for (int v = safeAnchor + 1; v <= safeTail; v++)
        _buildWebtoonChapterSliver(v, colW, reverseOrder: false),
    ];

    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTapUp: (d) => _handleReaderTap(d, contentSize),
      onDoubleTapDown: (d) => _doubleTapLocalPos = d.localPosition,
      onDoubleTap: () => _handleDoubleTapZoom(
        _webtoonZoomCtrl,
        contentSize,
        onScaleChanged: (s) => setState(() => _webtoonScale = s),
      ),
      child: InteractiveViewer(
        transformationController: _webtoonZoomCtrl,
        panEnabled: _webtoonScale > 1.02,
        scaleEnabled: true,
        minScale: 1.0,
        maxScale: 4.0,
        onInteractionEnd: (_) {
          final next = _webtoonZoomCtrl.value.getMaxScaleOnAxis();
          if ((next - _webtoonScale).abs() > 0.01) {
            setState(() => _webtoonScale = next);
          }
        },
        child: NotificationListener<ScrollNotification>(
          onNotification: (n) {
            if (n is ScrollUpdateNotification) {
              _syncWebtoonReadingPosition();
              _maybeExpandWebtoonWindow();
            } else if (n is ScrollEndNotification) {
              _syncWebtoonReadingPosition();
              _maybeExpandWebtoonWindow();
              _pruneAndReanchorWebtoonOnIdle();
            }
            return false;
          },
          child: SizedBox.expand(
            key: _viewportKey,
            child: CustomScrollView(
              key: ValueKey('comic_sv_$_scrollGeneration'),
              controller: _webtoonScroll,
              center: centerKey,
              scrollCacheExtent: ScrollCacheExtent.pixels(
                math.max(1600.0, contentSize.height * 2.0),
              ),
              physics: const BouncingScrollPhysics(
                parent: AlwaysScrollableScrollPhysics(),
              ),
              slivers: slivers,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildPagedPageImage(int volIdx, int pageIdx) {
    final key = _pageKey(volIdx, pageIdx);
    return ValueListenableBuilder<int>(
      valueListenable: _notifierForPage(key),
      builder: (context, _, _) {
        final bytes = _pageBytesCache[key];
        final provider =
            _pageProviders[key] ?? (bytes != null ? MemoryImage(bytes) : null);
        final failed = _failedPages.contains(key);
        if (provider == null && !failed) {
          _enqueuePageDecode(volIdx, pageIdx);
        }
        if (provider == null) {
          if (failed) {
            return Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(
                    Icons.broken_image_outlined,
                    color: Colors.white38,
                    size: 28,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '第 ${pageIdx + 1} 页读取失败',
                    style:
                        const TextStyle(color: Colors.white54, fontSize: 12.5),
                  ),
                  const SizedBox(height: 8),
                  TextButton(
                    onPressed: () => _enqueuePageDecode(
                      volIdx,
                      pageIdx,
                      forceRetry: true,
                    ),
                    child: const Text('点击重试'),
                  ),
                ],
              ),
            );
          }
          return const Center(
            child: SizedBox(
              width: 24,
              height: 24,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: Colors.white54,
              ),
            ),
          );
        }
        return _wrapPageImageGestures(
          volIdx: volIdx,
          pageIdx: pageIdx,
          child: Image(
            image: provider,
            fit: BoxFit.contain,
            gaplessPlayback: true,
            filterQuality: FilterQuality.medium,
          ),
        );
      },
    );
  }

  Widget _buildPagedView(Size contentSize, {required bool isDouble}) {
    final rtl = _rtl;
    final count = _spreads.length;

    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTapUp: (d) => _handleReaderTap(d, contentSize),
      child: NotificationListener<ScrollNotification>(
        onNotification: (n) {
          if (_pagedScale > 1.03 || count == 0) return false;
          if (n is ScrollUpdateNotification && n.dragDetails != null) {
            final now = DateTime.now();
            if (_lastSwipeChapterAt != null &&
                now.difference(_lastSwipeChapterAt!) <
                    const Duration(milliseconds: 900)) {
              return false;
            }
            if (n.metrics.pixels > n.metrics.maxScrollExtent + 64 &&
                _volumeIndex + 1 < _activeVolumes.length) {
              _lastSwipeChapterAt = now;
              _goNextVolume();
            } else if (n.metrics.pixels < n.metrics.minScrollExtent - 64 &&
                _volumeIndex > 0) {
              _lastSwipeChapterAt = now;
              _goPreviousVolume(jumpToEnd: true);
            }
          }
          return false;
        },
        child: PageView.builder(
          controller: _pageCtrl,
          reverse: rtl,
          physics: _pagedScale > 1.03
              ? const NeverScrollableScrollPhysics()
              : const BouncingScrollPhysics(),
          itemCount: count,
          onPageChanged: (spreadIdx) {
            if (spreadIdx < 0 || spreadIdx >= _spreads.length) return;
            final pages = _spreads[spreadIdx];
            if (pages.isNotEmpty) {
              // Reset zoom when changing pages
              _pagedScale = 1.0;
              setState(() {
                _currentPage = pages.first;
                if (!_draggingSlider) {
                  _sliderValue = pages.first.toDouble();
                }
              });
              _prefetchAround(_volumeIndex, pages.first);
              _scheduleSaveProgress();
            }
          },
          itemBuilder: (_, spreadIdx) {
            final indices = _spreads[spreadIdx];
            final ordered = rtl ? indices.reversed.toList() : indices;
            final zoomCtrl = _pagedZoomCtrls.putIfAbsent(
              spreadIdx,
              TransformationController.new,
            );
            return GestureDetector(
              onDoubleTapDown: (d) => _doubleTapLocalPos = d.localPosition,
              onDoubleTap: () => _handleDoubleTapZoom(
                zoomCtrl,
                contentSize,
                onScaleChanged: (s) => setState(() => _pagedScale = s),
              ),
              child: InteractiveViewer(
                transformationController: zoomCtrl,
                panEnabled: _pagedScale > 1.02,
                minScale: 1.0,
                maxScale: 4.0,
                onInteractionEnd: (_) {
                  final next = zoomCtrl.value.getMaxScaleOnAxis();
                  if ((next - _pagedScale).abs() > 0.01) {
                    setState(() => _pagedScale = next);
                  }
                },
                child: Center(
                  child: isDouble && ordered.length == 2
                      ? Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Expanded(
                              child: Align(
                                alignment: Alignment.centerRight,
                                child: _buildPagedPageImage(
                                  _volumeIndex,
                                  ordered[0],
                                ),
                              ),
                            ),
                            Expanded(
                              child: Align(
                                alignment: Alignment.centerLeft,
                                child: _buildPagedPageImage(
                                  _volumeIndex,
                                  ordered[1],
                                ),
                              ),
                            ),
                          ],
                        )
                      : _buildPagedPageImage(_volumeIndex, ordered.first),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  // --- Opaque Top Status Bar ---

  Widget _buildTopStatusBar() {
    final total = _currentVolPages.length;
    final pageText = total > 0 ? '${_currentPage + 1}/$total' : '';
    final bat = _batteryInfo;

    return Container(
      height: 26,
      color: _kComicCanvasBg,
      padding: const EdgeInsets.symmetric(horizontal: 14),
      child: Row(
        children: [
          Expanded(
            child: Text(
              () {
                final extraName = _activeExtraGroupName;
                final volDisplay = formatUnifiedChapterTitle(_volume.title);
                if (extraName != null) {
                  return '番外 · $extraName · $volDisplay';
                }
                return _series.volumes.length > 1
                    ? '${_series.title} · $volDisplay'
                    : _series.title;
              }(),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Colors.white54,
                fontSize: 11,
              ),
            ),
          ),
          const SizedBox(width: 10),
          if (pageText.isNotEmpty)
            Text(
              pageText,
              style: const TextStyle(
                color: Colors.white60,
                fontSize: 11,
                fontFeatures: [FontFeature.tabularFigures()],
              ),
            ),
          const SizedBox(width: 10),
          Text(
            _clockLabel,
            style: const TextStyle(
              color: Colors.white54,
              fontSize: 11,
              fontFeatures: [FontFeature.tabularFigures()],
            ),
          ),
          if (bat != null) ...[
            const SizedBox(width: 8),
            Icon(
              bat.charging
                  ? Icons.battery_charging_full_rounded
                  : (bat.level <= 20
                      ? Icons.battery_alert_rounded
                      : Icons.battery_std_rounded),
              size: 13,
              color: bat.level <= 20 && !bat.charging
                  ? const Color(0xFFFF6B6B)
                  : Colors.white54,
            ),
            const SizedBox(width: 2),
            Text(
              '${bat.level}%',
              style: const TextStyle(
                color: Colors.white54,
                fontSize: 10.5,
                fontFeatures: [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ],
      ),
    );
  }

  // --- Unified Floating HUD & Settings Panel ---

  Widget _buildTopHudBar(EdgeInsets safePadding) {
    final mode = _mode;
    return AnimatedPositioned(
      duration: AioMotion.fast,
      curve: AioMotion.smooth,
      top: _showHud ? 0 : -(safePadding.top + 68),
      left: 0,
      right: 0,
      child: AnimatedOpacity(
        duration: AioMotion.fast,
        opacity: _showHud ? 1.0 : 0.0,
        child: IgnorePointer(
          ignoring: !_showHud,
          child: Container(
            padding: EdgeInsets.fromLTRB(8, safePadding.top + 6, 12, 10),
            decoration: const BoxDecoration(
              color: _kComicHudBg,
              border: Border(
                bottom: BorderSide(color: _kComicHudBorder),
              ),
            ),
            child: Row(
              children: [
                IconButton(
                  tooltip: '返回',
                  icon: const Icon(
                    Icons.arrow_back_ios_new_rounded,
                    size: 18,
                    color: Colors.white,
                  ),
                  onPressed: _exitReader,
                ),
                const SizedBox(width: 2),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        _series.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 14.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Text(
                        _activeExtraGroupName != null
                            ? '番外 · $_activeExtraGroupName · ${formatUnifiedChapterTitle(_volume.title)}'
                            : formatUnifiedChapterTitle(_volume.title),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white60,
                          fontSize: 11.5,
                          fontFeatures: kTabularFigures,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                ReaderMusicTopButton(
                  appState: widget.appState,
                  music: widget.music,
                  iconColor: Colors.white,
                  onAfterSheetClosed: () {
                    if (Platform.isAndroid) {
                      WindowChrome.setImmersive(true);
                    }
                  },
                ),
                if (mode != 'webtoon')
                  InkWell(
                    borderRadius: BorderRadius.circular(12),
                    onTap: _toggleRtl,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 5,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.1),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: _kComicHudBorder),
                      ),
                      child: Text(
                        _rtl ? '日漫 R→L' : '左→右',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 11.5,
                          fontWeight: FontWeight.w500,
                        ),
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

  Widget _buildInlineSettingsPanel(Color accent, double screenW) {
    final g = widget.appState.global;
    final d = widget.appState.device;
    final mode = _mode;

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      decoration: BoxDecoration(
        color: _kComicHudBg,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: _kComicHudBorder),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 1. Mode selector (per-series cloud-synced)
          Row(
            children: [
              const SizedBox(
                width: 64,
                child: Text(
                  '阅读模式',
                  style: TextStyle(color: Colors.white70, fontSize: 12.5),
                ),
              ),
              Expanded(
                child: Row(
                  children: [
                    for (final entry in const [
                      ('webtoon', '条漫'),
                      ('single', '单页'),
                      ('double', '双页'),
                    ])
                      Expanded(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 3),
                          child: _ComicHudChip(
                            label: entry.$2,
                            active: mode == entry.$1,
                            accent: accent,
                            onTap: () => _switchMode(entry.$1),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),

          // 2. Paged mode options (RTL + Cover Offset)
          if (mode != 'webtoon') ...[
            const SizedBox(height: 10),
            Row(
              children: [
                const SizedBox(
                  width: 64,
                  child: Text(
                    '翻页方向',
                    style: TextStyle(color: Colors.white70, fontSize: 12.5),
                  ),
                ),
                Expanded(
                  child: Row(
                    children: [
                      Expanded(
                        child: _ComicHudChip(
                          label: '左 → 右',
                          active: !_rtl,
                          accent: accent,
                          onTap: () {
                            if (_rtl) _toggleRtl();
                          },
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: _ComicHudChip(
                          label: '日漫 R → L',
                          active: _rtl,
                          accent: accent,
                          onTap: () {
                            if (!_rtl) _toggleRtl();
                          },
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            if (mode == 'double') ...[
              const SizedBox(height: 10),
              Row(
                children: [
                  const SizedBox(
                    width: 64,
                    child: Text(
                      '跨页对齐',
                      style: TextStyle(color: Colors.white70, fontSize: 12.5),
                    ),
                  ),
                  _ComicHudChip(
                    label: '封面单独显示',
                    active: _coverOffset,
                    accent: accent,
                    onTap: _toggleCoverOffset,
                  ),
                ],
              ),
            ],
          ],

          // 3. Webtoon options (Page gap + Wide max width + Auto-scroll)
          if (mode == 'webtoon') ...[
            const SizedBox(height: 10),
            Row(
              children: [
                const SizedBox(
                  width: 64,
                  child: Text(
                    '页间距',
                    style: TextStyle(color: Colors.white70, fontSize: 12.5),
                  ),
                ),
                Expanded(
                  child: Row(
                    children: [
                      for (final entry in const [
                        (0.0, '无缝'),
                        (8.0, '微距'),
                        (16.0, '宽松'),
                      ])
                        Expanded(
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 3),
                            child: _ComicHudChip(
                              label: entry.$2,
                              active: (g.comicPageGap - entry.$1).abs() < 1.0,
                              accent: accent,
                              onTap: () => widget.appState.updateGlobal(
                                g.copyWith(comicPageGap: entry.$1),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
            if (screenW >= 720) ...[
              const SizedBox(height: 8),
              Row(
                children: [
                  const SizedBox(
                    width: 64,
                    child: Text(
                      '栏宽',
                      style: TextStyle(color: Colors.white70, fontSize: 12.5),
                    ),
                  ),
                  Expanded(
                    child: SliderTheme(
                      data: SliderTheme.of(context).copyWith(
                        trackHeight: 2.5,
                        thumbShape: const RoundSliderThumbShape(
                          enabledThumbRadius: 6.5,
                        ),
                      ),
                      child: Slider(
                        value: g.comicWebtoonMaxWidth.clamp(560.0, 1280.0),
                        min: 560.0,
                        max: 1280.0,
                        divisions: 18,
                        activeColor: accent,
                        inactiveColor: Colors.white24,
                        onChanged: (v) => widget.appState.updateGlobal(
                          g.copyWith(comicWebtoonMaxWidth: v),
                        ),
                      ),
                    ),
                  ),
                  SizedBox(
                    width: 44,
                    child: Text(
                      '${g.comicWebtoonMaxWidth.round()}',
                      textAlign: TextAlign.right,
                      style: const TextStyle(color: Colors.white60, fontSize: 11.5),
                    ),
                  ),
                ],
              ),
            ],
            const SizedBox(height: 6),
            Row(
              children: [
                const SizedBox(
                  width: 64,
                  child: Text(
                    '自动滚读',
                    style: TextStyle(color: Colors.white70, fontSize: 12.5),
                  ),
                ),
                _ComicHudChip(
                  label: _autoScrolling ? '停止' : '开始',
                  active: _autoScrolling,
                  accent: accent,
                  onTap: _toggleAutoScroll,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      trackHeight: 2.5,
                      thumbShape: const RoundSliderThumbShape(
                        enabledThumbRadius: 6.5,
                      ),
                    ),
                    child: Slider(
                      value: g.comicAutoScrollSpeed.clamp(15.0, 180.0),
                      min: 15.0,
                      max: 180.0,
                      activeColor: accent,
                      inactiveColor: Colors.white24,
                      onChanged: (v) => widget.appState.updateGlobal(
                        g.copyWith(comicAutoScrollSpeed: v),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ],

          // 4. Android screen brightness
          if (Platform.isAndroid) ...[
            const SizedBox(height: 6),
            Row(
              children: [
                const SizedBox(
                  width: 64,
                  child: Text(
                    '屏幕亮度',
                    style: TextStyle(color: Colors.white70, fontSize: 12.5),
                  ),
                ),
                _ComicHudChip(
                  label: '系统',
                  active: d.novelBrightness < 0,
                  accent: accent,
                  onTap: () async {
                    await widget.appState
                        .updateDevice(d.copyWith(novelBrightness: -1.0));
                    _applyReaderBrightness();
                  },
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      trackHeight: 2.5,
                      thumbShape: const RoundSliderThumbShape(
                        enabledThumbRadius: 6.5,
                      ),
                    ),
                    child: Slider(
                      value: d.novelBrightness < 0
                          ? 0.5
                          : d.novelBrightness.clamp(0.05, 1.0),
                      min: 0.05,
                      max: 1.0,
                      activeColor: accent,
                      inactiveColor: Colors.white24,
                      onChanged: (v) async {
                        await widget.appState
                            .updateDevice(d.copyWith(novelBrightness: v));
                        _applyReaderBrightness();
                      },
                    ),
                  ),
                ),
              ],
            ),
          ],

          // 5. Common toggles (Top status bar + Android volume keys)
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              _ComicHudChip(
                label: '顶部信息栏',
                active: g.comicShowStatusBar,
                accent: accent,
                onTap: () => widget.appState.updateGlobal(
                  g.copyWith(comicShowStatusBar: !g.comicShowStatusBar),
                ),
              ),
              if (Platform.isAndroid)
                _ComicHudChip(
                  label: '音量键翻页',
                  active: d.novelVolumeKeyTurn,
                  accent: accent,
                  onTap: () async {
                    await widget.appState.updateDevice(
                      d.copyWith(novelVolumeKeyTurn: !d.novelVolumeKeyTurn),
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

  Widget _buildBottomHudCard(EdgeInsets safePadding, double screenW) {
    final accent = Theme.of(context).colorScheme.primary;
    final total = _currentVolPages.length;
    final hasPrevVol = _volumeIndex > 0;
    final hasNextVol = _volumeIndex + 1 < _activeVolumes.length;
    final isWebtoon = _mode == 'webtoon';
    final activePagedSlider = total > 1
        ? (_draggingSlider ? _sliderValue : _currentPage.toDouble())
            .clamp(0.0, (total - 1).toDouble())
        : 0.0;

    void applyPagedScrubLive(double v) {
      if (total <= 1) return;
      final targetPage = v.round().clamp(0, total - 1);
      setState(() {
        _sliderValue = v;
        _currentPage = targetPage;
      });
      final spreadIdx = _spreadIndexForPage(targetPage);
      if (_pageCtrl != null && _pageCtrl!.hasClients) {
        final cur = _pageCtrl!.page?.round();
        if (cur != spreadIdx) {
          _pageCtrl!.jumpToPage(spreadIdx);
        }
      }
      _scheduleScrubPrefetch(_volumeIndex, targetPage);
    }

    return AnimatedPositioned(
      duration: AioMotion.fast,
      curve: AioMotion.smooth,
      bottom: _showHud ? (safePadding.bottom + 12) : -480,
      left: 12,
      right: 12,
      child: AnimatedOpacity(
        duration: AioMotion.fast,
        opacity: _showHud ? 1.0 : 0.0,
        child: IgnorePointer(
          ignoring: !_showHud,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 640),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_showSettings)
                    _buildInlineSettingsPanel(accent, screenW),
                  Container(
                    padding: const EdgeInsets.fromLTRB(14, 10, 14, 8),
                    decoration: BoxDecoration(
                      color: _kComicHudBg,
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(color: _kComicHudBorder),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.38),
                          blurRadius: 22,
                          offset: const Offset(0, 8),
                        ),
                      ],
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        // Chapter navigation + real-time continuous progress bar
                        if (isWebtoon)
                          ValueListenableBuilder<double>(
                            valueListenable: _webtoonProgressNotifier,
                            builder: (context, webtoonRatio, _) {
                              final clampedRatio = webtoonRatio.clamp(0.0, 1.0);
                              final pct = (clampedRatio * 100).round();
                              return Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Row(
                                    children: [
                                      TextButton(
                                        onPressed: hasPrevVol
                                            ? () => _goPreviousVolume()
                                            : null,
                                        style: TextButton.styleFrom(
                                          visualDensity: VisualDensity.compact,
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 8,
                                          ),
                                          foregroundColor: Colors.white,
                                          disabledForegroundColor:
                                              Colors.white24,
                                        ),
                                        child: const Text(
                                          '上一话',
                                          style: TextStyle(fontSize: 12.5),
                                        ),
                                      ),
                                      Expanded(
                                        child: total > 0
                                            ? SliderTheme(
                                                data: SliderTheme.of(context)
                                                    .copyWith(
                                                  trackHeight: 2.5,
                                                  thumbShape:
                                                      const RoundSliderThumbShape(
                                                    enabledThumbRadius: 7,
                                                  ),
                                                ),
                                                child: Slider(
                                                  value: clampedRatio,
                                                  min: 0.0,
                                                  max: 1.0,
                                                  activeColor: accent,
                                                  inactiveColor: Colors.white24,
                                                  onChangeStart: (v) {
                                                    _stopAutoScroll(
                                                      notify: false,
                                                    );
                                                    final bounds =
                                                        _resolveWebtoonChapterBounds(
                                                      _volumeIndex,
                                                      screenW,
                                                    );
                                                    _scrubChapterStartOffset =
                                                        bounds?.startOffset;
                                                    _scrubChapterHeight =
                                                        bounds?.chapterHeight;
                                                    _scrubViewportHeight =
                                                        bounds?.viewportHeight;
                                                    _scrubPageHeights =
                                                        bounds?.pageHeights;
                                                    setState(
                                                      () => _draggingSlider =
                                                          true,
                                                    );
                                                    _webtoonProgressNotifier
                                                        .value = v;
                                                    _applyWebtoonScrubRatio(v);
                                                  },
                                                  onChanged: (v) {
                                                    _webtoonProgressNotifier
                                                        .value = v;
                                                    _applyWebtoonScrubRatio(v);
                                                  },
                                                  onChangeEnd: (v) {
                                                    _webtoonProgressNotifier
                                                        .value = v;
                                                    _applyWebtoonScrubRatio(v);
                                                    _scrubChapterStartOffset =
                                                        null;
                                                    _scrubChapterHeight = null;
                                                    _scrubViewportHeight = null;
                                                    _scrubPageHeights = null;
                                                    _scrubPrefetchDebounce
                                                        ?.cancel();
                                                    setState(
                                                      () => _draggingSlider =
                                                          false,
                                                    );
                                                    _prefetchAround(
                                                      _volumeIndex,
                                                      _currentPage,
                                                    );
                                                    _maybeExpandWebtoonWindow();
                                                    _scheduleSaveProgress();
                                                  },
                                                ),
                                              )
                                            : const Center(
                                                child: Text(
                                                  '加载中…',
                                                  style: TextStyle(
                                                    color: Colors.white54,
                                                    fontSize: 12,
                                                  ),
                                                ),
                                              ),
                                      ),
                                      TextButton(
                                        onPressed:
                                            hasNextVol ? _goNextVolume : null,
                                        style: TextButton.styleFrom(
                                          visualDensity: VisualDensity.compact,
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 8,
                                          ),
                                          foregroundColor: Colors.white,
                                          disabledForegroundColor:
                                              Colors.white24,
                                        ),
                                        child: const Text(
                                          '下一话',
                                          style: TextStyle(fontSize: 12.5),
                                        ),
                                      ),
                                    ],
                                  ),
                                  if (total > 0)
                                    Padding(
                                      padding: const EdgeInsets.only(bottom: 4),
                                      child: Text(
                                        total > 1
                                            ? '$pct% · 第 ${(_currentPage + 1).clamp(1, total)} / $total 页'
                                            : '$pct% · 共 1 页',
                                        style: const TextStyle(
                                          color: Colors.white54,
                                          fontSize: 11.5,
                                          fontFeatures: [
                                            FontFeature.tabularFigures(),
                                          ],
                                        ),
                                      ),
                                    ),
                                ],
                              );
                            },
                          )
                        else ...[
                          Row(
                            children: [
                              TextButton(
                                onPressed: hasPrevVol
                                    ? () => _goPreviousVolume()
                                    : null,
                                style: TextButton.styleFrom(
                                  visualDensity: VisualDensity.compact,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                  ),
                                  foregroundColor: Colors.white,
                                  disabledForegroundColor: Colors.white24,
                                ),
                                child: const Text(
                                  '上一话',
                                  style: TextStyle(fontSize: 12.5),
                                ),
                              ),
                              Expanded(
                                child: total > 1
                                    ? SliderTheme(
                                        data: SliderTheme.of(context).copyWith(
                                          trackHeight: 2.5,
                                          thumbShape:
                                              const RoundSliderThumbShape(
                                            enabledThumbRadius: 7,
                                          ),
                                        ),
                                        child: Slider(
                                          value: activePagedSlider,
                                          min: 0,
                                          max: (total - 1).toDouble(),
                                          activeColor: accent,
                                          inactiveColor: Colors.white24,
                                          onChangeStart: (v) {
                                            _draggingSlider = true;
                                            applyPagedScrubLive(v);
                                          },
                                          onChanged: applyPagedScrubLive,
                                          onChangeEnd: (v) {
                                            final targetPage =
                                                v.round().clamp(0, total - 1);
                                            _scrubPrefetchDebounce?.cancel();
                                            setState(() {
                                              _draggingSlider = false;
                                              _currentPage = targetPage;
                                              _sliderValue =
                                                  targetPage.toDouble();
                                            });
                                            final spreadIdx =
                                                _spreadIndexForPage(targetPage);
                                            if (_pageCtrl != null &&
                                                _pageCtrl!.hasClients &&
                                                _pageCtrl!.page?.round() !=
                                                    spreadIdx) {
                                              _pageCtrl!.jumpToPage(spreadIdx);
                                            }
                                            _prefetchAround(
                                              _volumeIndex,
                                              targetPage,
                                            );
                                            _scheduleSaveProgress();
                                          },
                                        ),
                                      )
                                    : Center(
                                        child: Text(
                                          total == 1 ? '共 1 页' : '加载中…',
                                          style: const TextStyle(
                                            color: Colors.white54,
                                            fontSize: 12,
                                          ),
                                        ),
                                      ),
                              ),
                              TextButton(
                                onPressed: hasNextVol ? _goNextVolume : null,
                                style: TextButton.styleFrom(
                                  visualDensity: VisualDensity.compact,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                  ),
                                  foregroundColor: Colors.white,
                                  disabledForegroundColor: Colors.white24,
                                ),
                                child: const Text(
                                  '下一话',
                                  style: TextStyle(fontSize: 12.5),
                                ),
                              ),
                            ],
                          ),
                          if (total > 0)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 4),
                              child: Text(
                                '第 ${activePagedSlider.round() + 1} / $total 页',
                                style: const TextStyle(
                                  color: Colors.white54,
                                  fontSize: 11.5,
                                  fontFeatures: [FontFeature.tabularFigures()],
                                ),
                              ),
                            ),
                        ],

                        // 3 minimalist bottom actions: Detail / TOC / Settings
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceAround,
                          children: [
                            _ComicHudAction(
                              icon: Icons.info_outline_rounded,
                              label: '详情',
                              onTap: _openDetailPage,
                            ),
                            _ComicHudAction(
                              icon: Icons.format_list_bulleted_rounded,
                              label: '目录',
                              onTap: _openChapterDrawer,
                            ),
                            _ComicHudAction(
                              icon: Icons.tune_rounded,
                              label: '设置',
                              active: _showSettings,
                              accent: accent,
                              onTap: () => setState(
                                () => _showSettings = !_showSettings,
                              ),
                            ),
                          ],
                        ),
                      ],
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

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.of(context);
    final frozenMq = (_frozenMediaPadding != null)
        ? mq.copyWith(
            padding: _frozenMediaPadding,
            viewPadding: _frozenMediaViewPadding ?? _frozenMediaPadding,
          )
        : mq;

    return MediaQuery(
      data: frozenMq,
      child: PopScope(
        canPop: true,
        onPopInvokedWithResult: (didPop, _) {
          if (didPop) {
            _beginExitImmersive();
          }
        },
        child: ListenableBuilder(
          listenable: widget.appState,
          builder: (context, _) {
            WindowChrome.syncScoped(
              this,
              isDark: true,
              bg: _kComicCanvasBg,
              text: Colors.white,
              border: const Color(0xFF1E2028),
            );

            final size = frozenMq.size;
            final safePad = frozenMq.padding;
            final mode = _mode;
            final isDouble = _isEffectiveDouble(size);
            final coverOff = _coverOffset;

            // React smoothly to tablet rotation or cover-offset changes
            if (!_initialLoading &&
                mode != 'webtoon' &&
                (_lastEffectiveDouble != isDouble ||
                    _lastCoverOffset != coverOff)) {
              _lastEffectiveDouble = isDouble;
              _lastCoverOffset = coverOff;
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (!mounted) return;
                _rebuildSpreads(isDouble: isDouble);
                _resetPageController(
                  initialSpread: _spreadIndexForPage(_currentPage),
                );
                setState(() {});
              });
            }

            final showTopBar = widget.appState.global.comicShowStatusBar;

            return KeyboardListener(
              focusNode: _focus,
              autofocus: true,
              onKeyEvent: _handleKey,
              child: Scaffold(
                backgroundColor: _kComicCanvasBg,
                body: ScrollConfiguration(
                  behavior: ScrollConfiguration.of(context).copyWith(
                    scrollbars: false,
                  ),
                  child: Stack(
                    children: [
                      // Reading canvas + opaque top status bar
                      Column(
                        children: [
                          if (showTopBar) ...[
                            if (safePad.top > 0)
                              Container(
                                height: safePad.top,
                                color: _kComicCanvasBg,
                              ),
                            _buildTopStatusBar(),
                          ],
                          Expanded(
                            child: ClipRect(
                              child: LayoutBuilder(
                                builder: (context, constraints) {
                                  final contentSize = constraints.biggest;
                                  if (_initialLoading) {
                                    return const Center(
                                      child: CircularProgressIndicator(
                                        color: Colors.white60,
                                        strokeWidth: 2,
                                      ),
                                    );
                                  }
                                  if (_error != null) {
                                    return Center(
                                      child: Padding(
                                        padding: const EdgeInsets.all(24),
                                        child: Text(
                                          '读取漫画失败：$_error',
                                          style: const TextStyle(
                                            color: Colors.white70,
                                          ),
                                        ),
                                      ),
                                    );
                                  }
                                  return mode == 'webtoon'
                                      ? _buildWebtoonView(contentSize)
                                      : _buildPagedView(
                                          contentSize,
                                          isDouble: isDouble,
                                        );
                                },
                              ),
                            ),
                          ),
                        ],
                      ),

                      // Desktop hover edge arrows for horizontal paged / spread modes
                      DesktopEdgeTurnArrows(
                        enabled: mode != 'webtoon' &&
                            !_showHud &&
                            !_initialLoading &&
                            _error == null &&
                            _pagedScale <= 1.03,
                        isDark: true,
                        onLeftTap: _rtl ? _turnForward : _turnBackward,
                        onRightTap: _rtl ? _turnBackward : _turnForward,
                        leftTooltip: _rtl ? '下一页' : '上一页',
                        rightTooltip: _rtl ? '上一页' : '下一页',
                      ),

                      // Remote progress sync jump pill
                      if (_remoteAhead != null && !_showHud)
                        Positioned(
                          left: 16,
                          right: 16,
                          bottom: safePad.bottom + 20,
                          child: Center(
                            child: Material(
                              color: const Color(0xEE181B24),
                              borderRadius: BorderRadius.circular(22),
                              child: Container(
                                padding: const EdgeInsets.fromLTRB(
                                  14,
                                  8,
                                  8,
                                  8,
                                ),
                                decoration: BoxDecoration(
                                  borderRadius: BorderRadius.circular(22),
                                  border: Border.all(
                                    color: Theme.of(context)
                                        .colorScheme
                                        .primary
                                        .withValues(alpha: 0.45),
                                  ),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      Icons.sync_rounded,
                                      size: 16,
                                      color: Theme.of(context)
                                          .colorScheme
                                          .primary,
                                    ),
                                    const SizedBox(width: 8),
                                    Flexible(
                                      child: Text(
                                        () {
                                          final r = _remoteAhead!;
                                          final vIdx = _activeVolumes
                                              .indexWhere(
                                            (v) => v.id == r.volumeId,
                                          );
                                          final vTitle = vIdx >= 0
                                              ? _activeVolumes[vIdx].title
                                              : '';
                                          return vTitle.isNotEmpty
                                              ? '其他设备读至 $vTitle 第 ${r.pageIndex + 1} 页'
                                              : '其他设备已读至第 ${r.pageIndex + 1} 页';
                                        }(),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          color: Colors.white,
                                          fontSize: 12.5,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    TextButton(
                                      onPressed: () {
                                        final r = _remoteAhead!;
                                        final vIdx = _activeVolumes
                                            .indexWhere(
                                          (v) => v.id == r.volumeId,
                                        );
                                        setState(() {
                                          _remoteAhead = null;
                                          _lastLocalSavedMs = r.updatedAtMs;
                                        });
                                        if (vIdx >= 0) {
                                          _jumpToVolumeAndPage(
                                            vIdx,
                                            pageIdx: r.pageIndex,
                                            save: false,
                                          );
                                        }
                                      },
                                      style: TextButton.styleFrom(
                                        visualDensity: VisualDensity.compact,
                                      ),
                                      child: const Text('跳转'),
                                    ),
                                    IconButton(
                                      tooltip: '保留当前进度',
                                      visualDensity: VisualDensity.compact,
                                      icon: const Icon(
                                        Icons.close_rounded,
                                        size: 16,
                                        color: Colors.white60,
                                      ),
                                      onPressed: () => setState(() {
                                        _dismissedRemoteMs =
                                            _remoteAhead?.updatedAtMs ?? 0;
                                        _remoteAhead = null;
                                      }),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),

                      // Top & bottom unified floating HUD
                      _buildTopHudBar(safePad),
                      ReaderMusicStrip(
                        appState: widget.appState,
                        music: widget.music,
                        visible: _showHud,
                        topOffset: safePad.top + 72,
                        surfaceColor: _kComicHudBg,
                        textColor: Colors.white,
                        mutedColor: Colors.white60,
                        borderColor: _kComicHudBorder,
                        accentColor: Theme.of(context).colorScheme.primary,
                        isDark: true,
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
                          _focus.requestFocus();
                        },
                      ),
                      _buildBottomHudCard(safePad, size.width),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

class _ComicHudChip extends StatelessWidget {
  final String label;
  final bool active;
  final Color accent;
  final VoidCallback onTap;

  const _ComicHudChip({
    required this.label,
    required this.active,
    required this.accent,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: active
              ? accent.withValues(alpha: 0.22)
              : Colors.white.withValues(alpha: 0.06),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: active ? accent.withValues(alpha: 0.72) : _kComicHudBorder,
          ),
        ),
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 12,
            fontWeight: active ? FontWeight.w600 : FontWeight.w400,
            color: active ? Colors.white : Colors.white70,
          ),
        ),
      ),
    );
  }
}

class _ComicHudAction extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool active;
  final Color? accent;
  final VoidCallback onTap;

  const _ComicHudAction({
    required this.icon,
    required this.label,
    this.active = false,
    this.accent,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final c = active ? (accent ?? Colors.white) : Colors.white70;
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 20, color: c),
            const SizedBox(height: 3),
            Text(
              label,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                color: c,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

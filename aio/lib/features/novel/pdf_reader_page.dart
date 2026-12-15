import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:aio/core/services/native_pdf_service.dart';
import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/theme/aio_theme.dart';
import 'package:aio/core/theme/window_chrome.dart';
import 'package:aio/core/widgets/aio_toast.dart';
import 'package:aio/core/widgets/desktop_edge_turn_arrows.dart';
import 'package:aio/features/music/music_controller.dart';
import 'package:aio/features/music/reader_music_strip.dart';
import 'package:aio/src/rust/api/models.dart';

/// Soft warm-graphite color-inversion matrix for comfortable night PDF reading:
/// maps pure white paper (#FFFFFF) to deep ink (#181A20) and black text (#000000)
/// to warm off-white (#DDD9D0), avoiding harsh OLED contrast glare.
const ColorFilter _kPdfNightInvertFilter = ColorFilter.matrix(<double>[
  -0.78, 0.0, 0.0, 0.0, 222.0,
  0.0, -0.77, 0.0, 0.0, 218.0,
  0.0, 0.0, -0.75, 0.0, 208.0,
  0.0, 0.0, 0.0, 1.0, 0.0,
]);

/// Zero-bloat native PDF book reader backed by Android `PdfRenderer` & Windows WinRT `Windows.Data.Pdf`.
/// Supports continuous scroll, single-page, wide dual-page, pinch/double-tap zoom, night eye-care
/// inversion, immersive fullscreen with 0ms exit restore, and cross-device progress sync.
class PdfReaderPage extends StatefulWidget {
  final NovelItem novel;
  final AioAppState appState;
  final MusicController music;
  final int? initialPageIndex;

  const PdfReaderPage({
    super.key,
    required this.novel,
    required this.appState,
    required this.music,
    this.initialPageIndex,
  });

  @override
  State<PdfReaderPage> createState() => _PdfReaderPageState();
}

class _PdfReaderPageState extends State<PdfReaderPage> {
  final FocusNode _focusNode = FocusNode();
  final ScrollController _scrollCtrl = ScrollController();
  final TransformationController _scrollZoomCtrl = TransformationController();
  PageController? _pageCtrl;

  PdfDocInfo? _info;
  bool _loading = true;
  String? _error;

  int _pageIndex = 0;
  bool _showHud = false;
  bool _draggingSlider = false;
  double _sliderValue = 0;
  bool _localDirty = false;
  int _lastSeenRemoteUpdatedMs = 0;

  Timer? _saveDebounce;
  Timer? _clockTimer;
  Timer? _batteryTimer;
  String _clockLabel = '';
  ({int level, bool charging})? _batteryInfo;

  // Freezes reader MediaQuery padding during immersive exit slide-out (0px jump)
  EdgeInsets? _frozenMediaPadding;
  EdgeInsets? _frozenMediaViewPadding;

  double _lastScrollItemHeight = 800.0;
  int _lastRenderWidth = 1080;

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

    _scrollCtrl.addListener(_onScrollChanged);
    widget.appState.addListener(_onAppStateChanged);
    _lastSeenRemoteUpdatedMs =
        widget.appState.novelProgress[widget.novel.id]?.updatedAtMs ?? 0;

    final saved = widget.appState.novelProgress[widget.novel.id];
    _pageIndex = widget.initialPageIndex ?? saved?.chapterIndex ?? 0;

    _applyReaderBrightness();
    WindowChrome.setImmersive(true);
    if (widget.appState.device.keepScreenAwakeInReader) {
      WindowChrome.setKeepScreenOn(true);
    }

    _bootstrap();
  }

  @override
  void dispose() {
    _clockTimer?.cancel();
    _batteryTimer?.cancel();
    _saveDebounce?.cancel();
    _scrollCtrl.removeListener(_onScrollChanged);
    _scrollCtrl.dispose();
    _scrollZoomCtrl.dispose();
    _pageCtrl?.dispose();
    _focusNode.dispose();
    widget.appState.removeListener(_onAppStateChanged);
    if (_info != null && _info!.pageCount > 0) {
      final hasAny = widget.appState.novelProgress.containsKey(widget.novel.id);
      if (_localDirty || !hasAny) {
        _persistProgressNow();
      }
    }
    WindowChrome.popScope(this);
    WindowChrome.setKeepScreenOn(false);
    WindowChrome.setScreenBrightness(null);
    WindowChrome.setImmersive(false);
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

  Future<void> _bootstrap() async {
    try {
      final info = await NativePdfService.instance.getInfo(widget.novel.absPath);
      if (!mounted) return;
      if (info.pageCount <= 0) {
        setState(() {
          _error = 'PDF 文件不包含有效页面或无法解码';
          _loading = false;
        });
        return;
      }
      final safePage = _pageIndex.clamp(0, info.pageCount - 1);
      setState(() {
        _info = info;
        _pageIndex = safePage;
        _sliderValue = safePage.toDouble();
        _loading = false;
      });
      _jumpToPageAfterLayout(safePage);
      _prewarmAround(safePage);
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = '无法打开 PDF：$e';
          _loading = false;
        });
      }
    }
  }

  void _onAppStateChanged() {
    if (!mounted || _info == null) return;
    final p = widget.appState.novelProgress[widget.novel.id];
    if (p == null || p.updatedAtMs <= _lastSeenRemoteUpdatedMs) return;
    _lastSeenRemoteUpdatedMs = p.updatedAtMs;
    if (_localDirty) return;
    final target = p.chapterIndex.clamp(0, math.max(0, _info!.pageCount - 1)).toInt();
    if (target != _pageIndex) {
      _jumpToPage(target, save: false);
    }
  }

  bool _isDoubleEffective(GlobalSettings g, double screenW) {
    return g.pdfViewMode == 'double' && screenW >= 720;
  }

  int _spreadCount(int pageCount, bool dual) {
    if (pageCount <= 0) return 0;
    return dual ? (pageCount + 1) ~/ 2 : pageCount;
  }

  int _spreadForPage(int page, bool dual) => dual ? page ~/ 2 : page;

  void _jumpToPageAfterLayout(int page) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _jumpToPage(page, save: false);
    });
  }

  void _jumpToPage(int page, {bool save = true}) {
    final info = _info;
    if (info == null || info.pageCount <= 0) return;
    final clamped = page.clamp(0, info.pageCount - 1);
    final g = widget.appState.global;
    final screenW = MediaQuery.sizeOf(context).width;
    final dual = _isDoubleEffective(g, screenW);

    setState(() {
      _pageIndex = clamped;
      _sliderValue = clamped.toDouble();
    });
    if (g.pdfViewMode == 'scroll') {
      if (_scrollCtrl.hasClients && _lastScrollItemHeight > 10) {
        final target = (clamped * _lastScrollItemHeight)
            .clamp(0.0, _scrollCtrl.position.maxScrollExtent);
        _scrollCtrl.jumpTo(target);
      }
    } else {
      final spread = _spreadForPage(clamped, dual);
      if (_pageCtrl != null && _pageCtrl!.hasClients) {
        _pageCtrl!.jumpToPage(spread);
      }
    }
    _prewarmAround(clamped);
    if (save) {
      _localDirty = true;
      _scheduleSaveProgress();
    }
  }

  void _onScrollChanged() {
    final info = _info;
    if (info == null || !_scrollCtrl.hasClients || _lastScrollItemHeight <= 10) {
      return;
    }
    final est = (_scrollCtrl.offset / _lastScrollItemHeight)
        .round()
        .clamp(0, info.pageCount - 1);
    if (est != _pageIndex) {
      setState(() {
        _pageIndex = est;
        if (!_draggingSlider) _sliderValue = est.toDouble();
      });
      _localDirty = true;
      _scheduleSaveProgress();
      _prewarmAround(est);
    }
  }

  void _prewarmAround(int centerPage) {
    final info = _info;
    if (info == null || info.pageCount <= 0) return;
    final w = _lastRenderWidth;
    for (final delta in const [1, 2, -1]) {
      final idx = centerPage + delta;
      if (idx >= 0 && idx < info.pageCount) {
        NativePdfService.instance
            .renderPage(widget.novel.absPath, idx, widthPx: w);
      }
    }
  }

  void _scheduleSaveProgress() {
    _saveDebounce?.cancel();
    _saveDebounce = Timer(const Duration(milliseconds: 500), () {
      _persistProgressNow();
    });
  }

  void _persistProgressNow() {
    final info = _info;
    if (info == null || info.pageCount <= 0) return;
    widget.appState.saveNovelProgress(
      widget.novel.id,
      chapterIndex: _pageIndex,
      scrollRatio: 0.0,
      charOffset: 0,
      totalChapters: info.pageCount,
    );
  }

  void _turnForward() {
    final info = _info;
    if (info == null || info.pageCount <= 0) return;
    final g = widget.appState.global;
    final screenW = MediaQuery.sizeOf(context).width;
    if (g.pdfViewMode == 'scroll') {
      if (!_scrollCtrl.hasClients) return;
      final vp = _scrollCtrl.position.viewportDimension;
      final target = (_scrollCtrl.offset + vp * 0.85)
          .clamp(0.0, _scrollCtrl.position.maxScrollExtent);
      if (target <= _scrollCtrl.offset + 2) {
        AioToast.show(context, '已是最后一页');
        return;
      }
      _scrollCtrl.animateTo(
        target,
        duration: const Duration(milliseconds: 260),
        curve: Curves.easeOutCubic,
      );
      return;
    }
    final dual = _isDoubleEffective(g, screenW);
    final step = dual ? 2 : 1;
    if (_pageIndex + step >= info.pageCount) {
      AioToast.show(context, '已是最后一页');
      return;
    }
    final nextSpread = _spreadForPage(_pageIndex + step, dual);
    _pageCtrl?.animateToPage(
      nextSpread,
      duration: const Duration(milliseconds: 240),
      curve: Curves.easeOutCubic,
    );
  }

  void _turnBackward() {
    final info = _info;
    if (info == null || info.pageCount <= 0) return;
    final g = widget.appState.global;
    final screenW = MediaQuery.sizeOf(context).width;
    if (g.pdfViewMode == 'scroll') {
      if (!_scrollCtrl.hasClients) return;
      final vp = _scrollCtrl.position.viewportDimension;
      final target = (_scrollCtrl.offset - vp * 0.85)
          .clamp(0.0, _scrollCtrl.position.maxScrollExtent);
      if (target >= _scrollCtrl.offset - 2) {
        AioToast.show(context, '已是第一页');
        return;
      }
      _scrollCtrl.animateTo(
        target,
        duration: const Duration(milliseconds: 260),
        curve: Curves.easeOutCubic,
      );
      return;
    }
    final dual = _isDoubleEffective(g, screenW);
    final step = dual ? 2 : 1;
    if (_pageIndex - step < 0) {
      AioToast.show(context, '已是第一页');
      return;
    }
    final prevSpread = _spreadForPage((_pageIndex - step).clamp(0, info.pageCount - 1), dual);
    _pageCtrl?.animateToPage(
      prevSpread,
      duration: const Duration(milliseconds: 240),
      curve: Curves.easeOutCubic,
    );
  }

  Future<void> _showJumpPageDialog() async {
    final info = _info;
    if (info == null || info.pageCount <= 0) return;
    final ctrl = TextEditingController(text: '${_pageIndex + 1}');
    final res = await showDialog<int>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('跳转到指定页'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          keyboardType: TextInputType.number,
          decoration: InputDecoration(
            hintText: '输入页码（1 ~ ${info.pageCount}）',
            border: const OutlineInputBorder(),
            isDense: true,
          ),
          onSubmitted: (v) {
            final n = int.tryParse(v.trim());
            Navigator.pop(ctx, n);
          },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, int.tryParse(ctrl.text.trim())),
            child: const Text('跳转'),
          ),
        ],
      ),
    );
    if (res != null && mounted) {
      _jumpToPage((res - 1).clamp(0, info.pageCount - 1));
    }
  }

  void _setViewMode(String mode) {
    if (widget.appState.global.pdfViewMode == mode) return;
    final targetPage = _pageIndex;
    _scrollZoomCtrl.value = Matrix4.identity();
    widget.appState.updateGlobal(
      widget.appState.global.copyWith(pdfViewMode: mode),
    );
    _jumpToPageAfterLayout(targetPage);
  }

  void _toggleNightInvert() {
    final next = !widget.appState.global.pdfNightInvert;
    widget.appState.updateGlobal(
      widget.appState.global.copyWith(pdfNightInvert: next),
    );
  }

  Widget _buildTopStatusBar(bool isDark, Color bg, Color muted) {
    final total = _info?.pageCount ?? 0;
    final pageLabel = total > 0 ? '${_pageIndex + 1} / $total 页' : 'PDF';
    return IgnorePointer(
      child: Container(
        decoration: BoxDecoration(
          color: bg,
          border: Border(
            bottom: BorderSide(
              color: muted.withValues(alpha: 0.14),
              width: 0.5,
            ),
          ),
        ),
        child: SafeArea(
          bottom: false,
          child: Container(
            height: 30,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(
              children: [
                Expanded(
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: Text(
                          widget.novel.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11.5, color: muted),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        pageLabel,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: muted,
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
                    color: muted,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
                if (_batteryInfo != null) ...[
                  const SizedBox(width: 6),
                  Text(
                    '${_batteryInfo!.charging ? '⚡' : ''}${_batteryInfo!.level}%',
                    style: TextStyle(
                      fontSize: 11,
                      color: muted,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildScrollView(PdfDocInfo info, bool nightInvert, double dpr) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxPageW = math.min(constraints.maxWidth - 20.0, 880.0);
        final pageW = math.max(240.0, maxPageW);
        final pageH = pageW * info.defaultAspect;
        const gap = 12.0;
        _lastScrollItemHeight = pageH + gap;
        _lastRenderWidth = (pageW * math.min(dpr, 2.2)).round().clamp(480, 2200);

        return InteractiveViewer(
          transformationController: _scrollZoomCtrl,
          minScale: 1.0,
          maxScale: 3.5,
          panEnabled: true,
          scaleEnabled: true,
          child: ScrollConfiguration(
            behavior:
                ScrollConfiguration.of(context).copyWith(scrollbars: false),
            child: ListView.builder(
              controller: _scrollCtrl,
              padding: const EdgeInsets.fromLTRB(10, 12, 10, 36),
              itemCount: info.pageCount,
              itemExtent: _lastScrollItemHeight,
              itemBuilder: (ctx, i) {
                return Padding(
                  padding: const EdgeInsets.only(bottom: gap),
                  child: Center(
                    child: SizedBox(
                      width: pageW,
                      height: pageH,
                      child: _PdfPageTile(
                        absPath: widget.novel.absPath,
                        pageIndex: i,
                        renderWidth: _lastRenderWidth,
                        nightInvert: nightInvert,
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        );
      },
    );
  }

  Widget _buildPagedView(
    PdfDocInfo info,
    bool dual,
    bool nightInvert,
    double dpr,
  ) {
    final spreads = _spreadCount(info.pageCount, dual);
    final desiredSpread = _spreadForPage(_pageIndex, dual);
    _pageCtrl ??= PageController(initialPage: desiredSpread);

    return LayoutBuilder(
      builder: (context, constraints) {
        final singleW =
            dual ? (constraints.maxWidth - 28.0) / 2.0 : constraints.maxWidth - 16.0;
        _lastRenderWidth =
            (math.max(240.0, singleW) * math.min(dpr, 2.2)).round().clamp(480, 2200);

        return ScrollConfiguration(
          behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
          child: PageView.builder(
            controller: _pageCtrl,
            itemCount: spreads,
            onPageChanged: (spread) {
              final nextPage = dual ? spread * 2 : spread;
              if (nextPage != _pageIndex) {
                setState(() {
                  _pageIndex = nextPage.clamp(0, info.pageCount - 1);
                  if (!_draggingSlider) _sliderValue = _pageIndex.toDouble();
                });
                _localDirty = true;
                _scheduleSaveProgress();
                _prewarmAround(_pageIndex);
              }
            },
            itemBuilder: (ctx, spread) {
              if (!dual) {
                return InteractiveViewer(
                  minScale: 1.0,
                  maxScale: 4.0,
                  child: Center(
                    child: Padding(
                      padding: const EdgeInsets.all(8),
                      child: _PdfPageTile(
                        absPath: widget.novel.absPath,
                        pageIndex: spread,
                        renderWidth: _lastRenderWidth,
                        nightInvert: nightInvert,
                        fitContain: true,
                      ),
                    ),
                  ),
                );
              }
              final leftIdx = spread * 2;
              final rightIdx = leftIdx + 1;
              return InteractiveViewer(
                minScale: 1.0,
                maxScale: 3.5,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Expanded(
                        child: _PdfPageTile(
                          absPath: widget.novel.absPath,
                          pageIndex: leftIdx,
                          renderWidth: _lastRenderWidth,
                          nightInvert: nightInvert,
                          fitContain: true,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: rightIdx < info.pageCount
                            ? _PdfPageTile(
                                absPath: widget.novel.absPath,
                                pageIndex: rightIdx,
                                renderWidth: _lastRenderWidth,
                                nightInvert: nightInvert,
                                fitContain: true,
                              )
                            : const SizedBox.shrink(),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        );
      },
    );
  }

  Widget _buildTopHudBar(Color surface, Color ink, bool nightInvert) {
    return AnimatedPositioned(
      duration: AioMotion.fast,
      curve: AioMotion.smooth,
      top: _showHud ? 0 : -110,
      left: 0,
      right: 0,
      child: Material(
        color: surface.withValues(alpha: 0.96),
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
                      foregroundColor: ink,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                    ),
                    icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 17),
                    label: const Text(
                      '返回',
                      style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w500),
                    ),
                  ),
                  Expanded(
                    child: Text(
                      widget.novel.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: ink,
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  ReaderMusicTopButton(
                    appState: widget.appState,
                    music: widget.music,
                    iconColor: ink,
                    onAfterSheetClosed: () {
                      if (Platform.isAndroid) {
                        WindowChrome.setImmersive(true);
                      }
                    },
                  ),
                  IconButton(
                    tooltip: nightInvert ? '切换原色显示' : '切换夜间护眼反色',
                    onPressed: _toggleNightInvert,
                    icon: Icon(
                      nightInvert
                          ? Icons.light_mode_outlined
                          : Icons.dark_mode_outlined,
                      size: 20,
                      color: ink,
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

  Widget _buildBottomHudCard(
    GlobalSettings g,
    Color surface,
    Color ink,
    Color muted,
    Color accent,
    bool canDouble,
  ) {
    final total = _info?.pageCount ?? 1;
    final maxSlider = math.max(1, total - 1).toDouble();
    final curSlider =
        (_draggingSlider ? _sliderValue : _pageIndex.toDouble()).clamp(0.0, maxSlider);

    return AnimatedPositioned(
      duration: AioMotion.fast,
      curve: AioMotion.smooth,
      left: 14,
      right: 14,
      bottom: _showHud ? 14 : -260,
      child: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            child: Material(
              color: surface.withValues(alpha: 0.96),
              elevation: 8,
              borderRadius: BorderRadius.circular(22),
              clipBehavior: Clip.antiAlias,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        IconButton(
                          tooltip: '上一页',
                          onPressed: _turnBackward,
                          icon: Icon(Icons.chevron_left_rounded, color: ink),
                          visualDensity: VisualDensity.compact,
                        ),
                        Expanded(
                          child: Slider(
                            value: total <= 1 ? 0 : curSlider,
                            min: 0,
                            max: total <= 1 ? 1 : maxSlider,
                            onChanged: total <= 1
                                ? null
                                : (v) => setState(() {
                                      _draggingSlider = true;
                                      _sliderValue = v;
                                    }),
                            onChangeEnd: total <= 1
                                ? null
                                : (v) {
                                    setState(() => _draggingSlider = false);
                                    _jumpToPage(v.round());
                                  },
                          ),
                        ),
                        IconButton(
                          tooltip: '下一页',
                          onPressed: _turnForward,
                          icon: Icon(Icons.chevron_right_rounded, color: ink),
                          visualDensity: VisualDensity.compact,
                        ),
                        InkWell(
                          borderRadius: BorderRadius.circular(10),
                          onTap: _showJumpPageDialog,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 5,
                            ),
                            child: Text(
                              '${curSlider.round() + 1}/$total',
                              style: TextStyle(
                                color: accent,
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      alignment: WrapAlignment.center,
                      children: [
                        ChoiceChip(
                          label: const Text('连续滚读'),
                          selected: g.pdfViewMode == 'scroll',
                          onSelected: (_) => _setViewMode('scroll'),
                        ),
                        ChoiceChip(
                          label: const Text('单页'),
                          selected: g.pdfViewMode == 'single',
                          onSelected: (_) => _setViewMode('single'),
                        ),
                        if (canDouble)
                          ChoiceChip(
                            label: const Text('双页'),
                            selected: g.pdfViewMode == 'double',
                            onSelected: (_) => _setViewMode('double'),
                          ),
                        FilterChip(
                          label: Text(g.pdfNightInvert ? '夜间护眼' : '原色'),
                          selected: g.pdfNightInvert,
                          onSelected: (_) => _toggleNightInvert(),
                        ),
                      ],
                    ),
                    if (Platform.isAndroid) ...[
                      const SizedBox(height: 6),
                      Row(
                        children: [
                          Icon(Icons.brightness_6_outlined, size: 17, color: muted),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Slider(
                              value: widget.appState.device.novelBrightness < 0
                                  ? 0.5
                                  : widget.appState.device.novelBrightness
                                      .clamp(0.05, 1.0),
                              min: 0.05,
                              max: 1.0,
                              onChanged: (v) {
                                widget.appState.updateDevice(
                                  widget.appState.device
                                      .copyWith(novelBrightness: v),
                                );
                                WindowChrome.setScreenBrightness(v);
                              },
                            ),
                          ),
                          TextButton(
                            onPressed: () {
                              widget.appState.updateDevice(
                                widget.appState.device
                                    .copyWith(novelBrightness: -1.0),
                              );
                              WindowChrome.setScreenBrightness(null);
                            },
                            child: Text(
                              widget.appState.device.novelBrightness < 0
                                  ? '系统'
                                  : '自动',
                              style: TextStyle(fontSize: 12, color: muted),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.appState,
      builder: (context, _) {
        final g = widget.appState.global;
        final nightInvert = g.pdfNightInvert;
        final theme = Theme.of(context);
        final isDark = nightInvert || theme.brightness == Brightness.dark;
        final bg = nightInvert
            ? const Color(0xFF101216)
            : (isDark ? const Color(0xFF13151A) : const Color(0xFFECEAE4));
        final surface =
            isDark ? const Color(0xFF1C1F27) : const Color(0xFFFFFFFF);
        final ink = isDark ? const Color(0xFFEDEAE2) : const Color(0xFF1C1D20);
        final muted =
            isDark ? const Color(0xFF8C909C) : const Color(0xFF6B6E76);
        final accent = theme.colorScheme.primary;

        WindowChrome.syncScoped(this, isDark: isDark, bg: bg, text: ink);

        final mq = MediaQuery.of(context);
        final screenW = mq.size.width;
        final canDouble = screenW >= 720;
        final dual = _isDoubleEffective(g, screenW);

        final readerWidget = PopScope(
          canPop: true,
          onPopInvokedWithResult: (didPop, _) {
            if (didPop) _beginExitImmersive();
          },
          child: AnnotatedRegion<SystemUiOverlayStyle>(
            value: WindowChrome.androidOverlayStyle(isDark: isDark),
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
                  _turnForward();
                } else if (ev.logicalKey == LogicalKeyboardKey.arrowLeft ||
                    ev.logicalKey == LogicalKeyboardKey.arrowUp ||
                    ev.logicalKey == LogicalKeyboardKey.pageUp) {
                  _turnBackward();
                } else if (ev.logicalKey == LogicalKeyboardKey.escape) {
                  if (_showHud) {
                    setState(() => _showHud = false);
                  } else {
                    _exitReader();
                  }
                }
              },
              child: Scaffold(
                backgroundColor: bg,
                body: Stack(
                  fit: StackFit.expand,
                  children: [
                    Column(
                      children: [
                        if (g.novelShowStatusBar)
                          _buildTopStatusBar(isDark, bg, muted)
                        else
                          const SafeArea(
                            bottom: false,
                            child: SizedBox.shrink(),
                          ),
                        Expanded(
                          child: ClipRect(
                            child: GestureDetector(
                              behavior: HitTestBehavior.translucent,
                              onSecondaryTapUp: (_) =>
                                  setState(() => _showHud = !_showHud),
                              onTapUp: (details) {
                                if (details.kind == PointerDeviceKind.mouse ||
                                    details.kind == PointerDeviceKind.trackpad) {
                                  setState(() => _showHud = !_showHud);
                                  return;
                                }
                                final box =
                                    context.findRenderObject() as RenderBox?;
                                if (box == null) {
                                  setState(() => _showHud = !_showHud);
                                  return;
                                }
                                final sz = box.size;
                                final dx = details.localPosition.dx;
                                final dy = details.localPosition.dy;
                                if (_showHud) {
                                  setState(() => _showHud = false);
                                  return;
                                }
                                final inCenterX =
                                    dx >= sz.width * 0.28 && dx <= sz.width * 0.72;
                                final inCenterY =
                                    dy >= sz.height * 0.25 && dy <= sz.height * 0.75;
                                if (inCenterX && inCenterY) {
                                  setState(() => _showHud = true);
                                } else if (dx < sz.width * 0.35 ||
                                    dy < sz.height * 0.28) {
                                  _turnBackward();
                                } else {
                                  _turnForward();
                                }
                              },
                              child: _loading
                                  ? Center(
                                      child: CircularProgressIndicator(
                                        color: muted,
                                        strokeWidth: 2.2,
                                      ),
                                    )
                                  : _error != null
                                      ? Center(
                                          child: Padding(
                                            padding: const EdgeInsets.all(24),
                                            child: Text(
                                              _error!,
                                              style: TextStyle(color: muted),
                                            ),
                                          ),
                                        )
                                      : (_info == null
                                          ? const SizedBox.shrink()
                                          : (g.pdfViewMode == 'scroll'
                                              ? _buildScrollView(
                                                  _info!,
                                                  nightInvert,
                                                  mq.devicePixelRatio,
                                                )
                                              : _buildPagedView(
                                                  _info!,
                                                  dual,
                                                  nightInvert,
                                                  mq.devicePixelRatio,
                                                ))),
                            ),
                          ),
                        ),
                      ],
                    ),
                    DesktopEdgeTurnArrows(
                      enabled: g.pdfViewMode != 'scroll' &&
                          !_showHud &&
                          !_loading &&
                          _error == null &&
                          _info != null,
                      isDark: isDark,
                      onLeftTap: _turnBackward,
                      onRightTap: _turnForward,
                    ),
                    _buildTopHudBar(surface, ink, nightInvert),
                    ReaderMusicStrip(
                      appState: widget.appState,
                      music: widget.music,
                      visible: _showHud,
                      topOffset: mq.padding.top + 60,
                      surfaceColor: surface,
                      textColor: ink,
                      mutedColor: muted,
                      borderColor: muted.withValues(alpha: 0.18),
                      accentColor: accent,
                      isDark: isDark,
                      onAfterCloseFullPlayer: () {
                        if (!mounted) return;
                        _focusNode.requestFocus();
                      },
                    ),
                    _buildBottomHudCard(
                      g,
                      surface,
                      ink,
                      muted,
                      accent,
                      canDouble,
                    ),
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
            child: readerWidget,
          );
        }
        return readerWidget;
      },
    );
  }
}

class _PdfPageTile extends StatefulWidget {
  final String absPath;
  final int pageIndex;
  final int renderWidth;
  final bool nightInvert;
  final bool fitContain;

  const _PdfPageTile({
    required this.absPath,
    required this.pageIndex,
    required this.renderWidth,
    required this.nightInvert,
    this.fitContain = false,
  });

  @override
  State<_PdfPageTile> createState() => _PdfPageTileState();
}

class _PdfPageTileState extends State<_PdfPageTile> {
  PdfRenderedPage? _page;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant _PdfPageTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.absPath != widget.absPath ||
        oldWidget.pageIndex != widget.pageIndex ||
        (oldWidget.renderWidth - widget.renderWidth).abs() > 140) {
      _load();
    }
  }

  void _load() {
    final hit = NativePdfService.instance.peekPage(
      widget.absPath,
      widget.pageIndex,
      widget.renderWidth,
    );
    if (hit != null) {
      _page = hit;
      _failed = false;
      return;
    }
    _page = null;
    _failed = false;
    final reqPath = widget.absPath;
    final reqIdx = widget.pageIndex;
    final reqW = widget.renderWidth;
    NativePdfService.instance
        .renderPage(reqPath, reqIdx, widthPx: reqW)
        .then((rendered) {
      if (!mounted || widget.absPath != reqPath || widget.pageIndex != reqIdx) {
        return;
      }
      setState(() {
        _page = rendered;
        _failed = rendered == null;
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    final paperColor =
        widget.nightInvert ? const Color(0xFF181A20) : Colors.white;

    Widget content;
    if (_page != null) {
      final img = Image.memory(
        _page!.bytes,
        fit: widget.fitContain ? BoxFit.contain : BoxFit.fitWidth,
        gaplessPlayback: true,
        filterQuality: FilterQuality.medium,
      );
      content = widget.nightInvert
          ? ColorFiltered(colorFilter: _kPdfNightInvertFilter, child: img)
          : img;
    } else if (_failed) {
      content = Center(
        child: Text(
          '第 ${widget.pageIndex + 1} 页渲染失败',
          style: TextStyle(
            fontSize: 12,
            color: widget.nightInvert ? Colors.white54 : Colors.black45,
          ),
        ),
      );
    } else {
      content = Center(
        child: Text(
          '${widget.pageIndex + 1}',
          style: TextStyle(
            fontSize: 14,
            color: widget.nightInvert ? Colors.white24 : Colors.black26,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      );
    }

    if (widget.fitContain) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(6),
        child: content,
      );
    }

    return Container(
      decoration: BoxDecoration(
        color: paperColor,
        borderRadius: BorderRadius.circular(6),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: widget.nightInvert ? 0.28 : 0.08),
            blurRadius: 10,
            offset: const Offset(0, 3),
          ),
        ],
      ),
      clipBehavior: Clip.antiAlias,
      child: content,
    );
  }
}

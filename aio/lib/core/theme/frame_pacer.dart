import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';

import 'package:aio/core/theme/window_chrome.dart';

typedef AioFrameTickCallback = void Function(int timestampUs);

/// Unified, ref-counted 60 FPS hardware-VSync frame pacer for continuous decorative
/// animations (audio spectrum bars, karaoke sweep, sync transfer arrows).
///
/// Why this exists instead of Flutter [Ticker] or [Timer.periodic]:
/// - A standard Flutter [Ticker] forces `SchedulerBinding.scheduleFrame()` on EVERY
///   hardware VSync (120-240x/sec on high-refresh monitors) even if the callback
///   returns early, causing heavy GPU churn on Windows Impeller.
/// - Dart's [Timer.periodic] suffers from Windows' 15.625ms OS timer quantization
///   (turning 33ms into uneven 31ms/47ms ~21 FPS judder).
/// - On Windows, this pacer is driven by native `DwmFlush()` VBlank pacing (exact
///   every 4th VSync on 240Hz, every 2nd on 120Hz, every 1st on 60Hz -> locked
///   60.000 FPS, zero timer jitter, zero empty 120/240Hz Flutter frames).
/// - All active animations advance together in the EXACT SAME single frame, and
///   when no listeners remain or the window is minimized/hidden in tray, the
///   native thread sleeps on a condition variable (0.0% CPU / 0.0% GPU).
/// - On Android (and in headless widget tests), falls back cleanly to a single
///   shared 60 FPS gated [Ticker].
class AioFramePacer {
  AioFramePacer._() {
    WindowChrome.isRenderActiveNotifier.addListener(_syncRunningState);
  }

  static final AioFramePacer instance = AioFramePacer._();

  static const int _minFallbackIntervalUs = 14500;
  static const Duration _nativeWatchdogTimeout = Duration(milliseconds: 1200);

  final Set<AioFrameTickCallback> _listeners = <AioFrameTickCallback>{};
  bool _nativeHandlerAttached = false;
  bool _nativeRequested = false;
  bool _nativeConfirmed = false;
  bool _nativeTickSeen = false;
  Timer? _nativeWatchdog;
  int _syncGen = 0;

  Ticker? _fallbackTicker;
  Duration? _lastFallbackElapsed;

  @visibleForTesting
  int get listenerCountForTest => _listeners.length;

  @visibleForTesting
  bool get isNativeActiveForTest => _nativeConfirmed;

  @visibleForTesting
  bool get isFallbackTickerActiveForTest => _fallbackTicker?.isActive ?? false;

  void addListener(AioFrameTickCallback listener) {
    if (_listeners.add(listener)) {
      _syncRunningState();
    }
  }

  void removeListener(AioFrameTickCallback listener) {
    if (_listeners.remove(listener)) {
      _syncRunningState();
    }
  }

  bool get _shouldRun =>
      _listeners.isNotEmpty && WindowChrome.isRenderActiveNotifier.value;

  void _ensureNativeHandler() {
    if (_nativeHandlerAttached || !Platform.isWindows) return;
    _nativeHandlerAttached = true;
    WindowChrome.setFramePacerTickHandler(_dispatchTick);
  }

  void _cancelWatchdog() {
    _nativeWatchdog?.cancel();
    _nativeWatchdog = null;
  }

  void _armNativeWatchdog(int gen) {
    _cancelWatchdog();
    _nativeTickSeen = false;
    _nativeWatchdog = Timer(_nativeWatchdogTimeout, () {
      _nativeWatchdog = null;
      if (gen != _syncGen || !_shouldRun || _nativeTickSeen) return;
      // Native runner failed to deliver any VBlank ticks within 350ms:
      // seamlessly fall back to the shared 60 FPS gated Ticker so animations
      // can NEVER silently stall.
      _nativeRequested = false;
      _nativeConfirmed = false;
      WindowChrome.setFramePacerActive(false);
      _startFallbackTicker();
    });
  }

  void _syncRunningState() {
    final wantRun = _shouldRun;

    if (!wantRun) {
      _syncGen++;
      _cancelWatchdog();
      _stopFallbackTicker();
      if (_nativeRequested || _nativeConfirmed) {
        _nativeRequested = false;
        _nativeConfirmed = false;
        WindowChrome.setFramePacerActive(false);
      }
      return;
    }

    if (Platform.isWindows) {
      _ensureNativeHandler();
      if (_nativeRequested || _nativeConfirmed) return;
      _nativeRequested = true;
      final gen = ++_syncGen;
      WindowChrome.setFramePacerActive(true).then((ok) {
        if (gen != _syncGen) {
          if (ok && !_shouldRun) {
            WindowChrome.setFramePacerActive(false);
          }
          return;
        }
        if (ok) {
          _stopFallbackTicker();
          _nativeConfirmed = true;
          _armNativeWatchdog(gen);
        } else {
          // Headless flutter test environment on Windows host (no native runner)
          _nativeRequested = false;
          _nativeConfirmed = false;
          _startFallbackTicker();
        }
      });
    } else {
      _startFallbackTicker();
    }
  }

  void _startFallbackTicker() {
    _fallbackTicker ??= Ticker(_onFallbackTick);
    if (!_fallbackTicker!.isActive) {
      _lastFallbackElapsed = null;
      _fallbackTicker!.start();
    }
  }

  void _stopFallbackTicker() {
    if (_fallbackTicker != null && _fallbackTicker!.isActive) {
      _fallbackTicker!.stop();
    }
    _lastFallbackElapsed = null;
  }

  void _onFallbackTick(Duration elapsed) {
    if (!_shouldRun) {
      _stopFallbackTicker();
      return;
    }
    if (_lastFallbackElapsed != null &&
        (elapsed - _lastFallbackElapsed!).inMicroseconds <
            _minFallbackIntervalUs) {
      return;
    }
    _lastFallbackElapsed = elapsed;
    _dispatchTick(elapsed.inMicroseconds);
  }

  void _dispatchTick(int timestampUs) {
    if (!_shouldRun) return;
    if (_nativeConfirmed && !_nativeTickSeen) {
      _nativeTickSeen = true;
      _cancelWatchdog();
    }
    final snapshot = List<AioFrameTickCallback>.of(_listeners);
    for (final cb in snapshot) {
      if (_listeners.contains(cb)) {
        cb(timestampUs);
      }
    }
  }

  @visibleForTesting
  void dispatchTickForTest(int timestampUs) {
    _dispatchTick(timestampUs);
  }

  @visibleForTesting
  void resetForTest() {
    _listeners.clear();
    _syncGen++;
    _cancelWatchdog();
    _nativeTickSeen = false;
    _stopFallbackTicker();
    _fallbackTicker?.dispose();
    _fallbackTicker = null;
    if (_nativeRequested || _nativeConfirmed) {
      _nativeRequested = false;
      _nativeConfirmed = false;
      WindowChrome.setFramePacerActive(false);
    }
  }
}

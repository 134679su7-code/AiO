import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';

import 'package:aio/core/theme/window_chrome.dart';
import 'package:aio/src/rust/api/media.dart' as rust;
import 'package:aio/src/rust/api/models.dart';
import 'package:aio/src/rust/api/vault.dart' as rust_vault;

enum AioPlayMode { sequence, loopOne, shuffle }

String playModeToKey(AioPlayMode mode) {
  switch (mode) {
    case AioPlayMode.loopOne:
      return 'loopOne';
    case AioPlayMode.shuffle:
      return 'shuffle';
    case AioPlayMode.sequence:
      return 'sequence';
  }
}

AioPlayMode playModeFromKey(String raw) {
  switch (raw) {
    case 'loopOne':
      return AioPlayMode.loopOne;
    case 'shuffle':
      return AioPlayMode.shuffle;
    default:
      return AioPlayMode.sequence;
  }
}

typedef MusicSessionPersistCallback = void Function({
  required String playMode,
  required double volume,
  required String lastTrackId,
  required int positionMs,
  required List<String> queueIds,
});

class MusicController extends ChangeNotifier {
  AudioPlayer? _player;
  _AioAudioHandler? _androidHandler;
  Future<void>? _initFuture;

  List<MusicTrack> _queue = [];
  int _currentIndex = -1;
  AioPlayMode _playMode = AioPlayMode.sequence;

  bool _isPlaying = false;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  double _volume = 1.0;

  // High-resolution monotonic position anchor for smooth 60/120fps spectrum playback
  // between 100-200ms audio engine position ticks.
  int _posAnchorMs = 0;
  DateTime _posAnchorAt = DateTime.now();

  /// True when a track was silently restored from disk on startup and hasn't been
  /// loaded into the native audio player yet (lazy-loaded on first Play/Seek).
  bool _pendingLazyLoad = false;

  List<LrcLine> _lyrics = [];
  int _activeLyricIndex = -1;
  /// Increments ONLY when track lyrics, active lyric line, or lyric offset changes,
  /// allowing the lyrics scroll view to stay decoupled from 5-10Hz position ticks.
  final ValueNotifier<int> lyricRevision = ValueNotifier<int>(0);

  /// Fires ONLY on explicit seek actions so native floating lyrics snap karaoke progress immediately.
  final ValueNotifier<int> seekRevision = ValueNotifier<int>(0);

  /// Fires ONLY on play/pause transitions (zero rebuilds on 5-10Hz position ticks).
  /// Used by Android readers to yield physical volume keys while music is playing.
  final ValueNotifier<bool> isPlayingNotifier = ValueNotifier<bool>(false);

  /// Increments ONLY on track switch, play/pause, playMode, lyric line, or sleep timer
  /// changes — completely decoupled from 5-10Hz position ticks so reader HUD strips
  /// and FullPlayerPage headers stay ultra-lightweight.
  final ValueNotifier<int> metaRevision = ValueNotifier<int>(0);

  /// Real FFT audio spectrum envelope for the currently loaded track (~100KB, cached on disk).
  AudioSpectrumData? _spectrum;
  String? _spectrumTrackId;
  bool _loadingSpectrum = false;
  final ValueNotifier<int> spectrumRevision = ValueNotifier<int>(0);

  Timer? _sleepTimer;
  Timer? _sleepTickTimer;
  DateTime? _sleepEndsAt;
  bool _stopAfterCurrentTrack = false;

  Timer? _sessionSaveDebounce;
  DateTime? _lastPosPersistAt;
  DateTime? _lastPositionNotifyAt;
  bool _renderActiveListenerAttached = false;

  final List<StreamSubscription<dynamic>> _subs = [];
  final Random _rng = Random();

  Future<Uri?> Function(MusicTrack track)? artUriResolver;
  int Function(String trackId)? lyricOffsetProvider;
  bool Function()? spectrumEnabledProvider;
  Future<AudioSpectrumData?> Function(MusicTrack track)? spectrumResolver;
  void Function(MusicTrack track)? onTrackPlayed;
  void Function(String message)? onPlaybackError;
  MusicSessionPersistCallback? onSessionChanged;

  List<MusicTrack> get queue => List.unmodifiable(_queue);
  int get currentIndex => _currentIndex;
  MusicTrack? get currentTrack =>
      (_currentIndex >= 0 && _currentIndex < _queue.length)
          ? _queue[_currentIndex]
          : null;
  AioPlayMode get playMode => _playMode;
  bool get isPlaying => _isPlaying;
  Duration get position => _position;
  Duration get duration => _duration;
  double get volume => _volume;
  AudioSpectrumData? get spectrum => _spectrum;
  List<LrcLine> get lyrics => List.unmodifiable(_lyrics);

  /// Monotonically interpolated playback position in milliseconds for silky 60/120fps
  /// audio-reactive spectrum visualization between native audio engine position ticks.
  int get interpolatedPositionMs {
    if (!_isPlaying) return _position.inMilliseconds;
    final elapsed = DateTime.now().difference(_posAnchorAt).inMilliseconds;
    final est = _posAnchorMs + (elapsed > 0 ? elapsed : 0);
    final maxMs = _duration.inMilliseconds;
    if (maxMs > 0 && est > maxMs) return maxMs;
    return est < 0 ? 0 : est;
  }

  void _syncPositionAnchor(Duration pos) {
    _posAnchorMs = pos.inMilliseconds;
    _posAnchorAt = DateTime.now();
  }

  @visibleForTesting
  void setSpectrumForTest(AudioSpectrumData? data) {
    _spectrum = data;
    _spectrumTrackId = currentTrack?.id;
    spectrumRevision.value = spectrumRevision.value + 1;
  }
  int get activeLyricIndex => _activeLyricIndex;
  DateTime? get sleepEndsAt => _sleepEndsAt;
  bool get stopAfterCurrentTrack => _stopAfterCurrentTrack;
  bool get hasSleepTimer => _sleepEndsAt != null || _stopAfterCurrentTrack;

  String? get sleepRemainingLabel {
    if (_stopAfterCurrentTrack) return '本曲后停';
    final ends = _sleepEndsAt;
    if (ends == null) return null;
    final rem = ends.difference(DateTime.now());
    if (rem.isNegative || rem.inSeconds <= 0) return null;
    if (rem.inMinutes >= 1) {
      return '${rem.inMinutes + (rem.inSeconds % 60 >= 30 ? 1 : 0)}分';
    }
    return '${rem.inSeconds}秒';
  }

  String? get currentLyricText {
    if (_activeLyricIndex >= 0 && _activeLyricIndex < _lyrics.length) {
      return _lyrics[_activeLyricIndex].text.replaceAll('\n', ' · ');
    }
    return null;
  }

  List<String> get currentLyricLines {
    if (_activeLyricIndex >= 0 && _activeLyricIndex < _lyrics.length) {
      return _lyrics[_activeLyricIndex]
          .text
          .split('\n')
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toList();
    }
    return const [];
  }

  Future<void> init() {
    return _initFuture ??= _doInit();
  }

  Future<void> _doInit() async {
    final player = AudioPlayer();
    _player = player;
    await player.setVolume(_volume);

    if (Platform.isAndroid) {
      try {
        _androidHandler = await AudioService.init(
          builder: () => _AioAudioHandler(
            player: player,
            onNext: () => next(),
            onPrevious: () => previous(),
          ),
          config: const AudioServiceConfig(
            androidNotificationChannelId: 'com.aio.media.aio.channel.audio',
            androidNotificationChannelName: 'AiO 音乐播放',
            androidNotificationOngoing: true,
            androidStopForegroundOnPause: true,
          ),
        );
      } catch (e) {
        debugPrint('AudioService init fallback: $e');
      }
    }

    _subs.add(
      player.playingStream.listen((playing) {
        final changed = _isPlaying != playing;
        _isPlaying = playing;
        _syncPositionAnchor(_position);
        if (isPlayingNotifier.value != playing) {
          isPlayingNotifier.value = playing;
        }
        if (playing) {
          ensureSpectrumLoaded();
        }
        if (changed) {
          _bumpMetaRevision();
        }
        if (!playing) {
          _schedulePersistSession(immediate: true);
        }
        notifyListeners();
      }),
    );

    if (!_renderActiveListenerAttached) {
      _renderActiveListenerAttached = true;
      WindowChrome.isRenderActiveNotifier.addListener(_onRenderActiveChanged);
    }

    _subs.add(
      player.positionStream.listen((pos) {
        if (_pendingLazyLoad) return;
        _position = pos;
        _syncPositionAnchor(pos);
        _updateActiveLyric(pos.inMilliseconds);
        final now = DateTime.now();
        if (_isPlaying &&
            (_lastPosPersistAt == null ||
                now.difference(_lastPosPersistAt!) >=
                    const Duration(seconds: 10))) {
          _lastPosPersistAt = now;
          _schedulePersistSession();
        }
        // Throttle UI progress bar notifications to 4Hz (250ms) and suppress completely
        // while minimized/hidden in tray (0% background GPU frames).
        if (!WindowChrome.isRenderActiveNotifier.value) return;
        if (_lastPositionNotifyAt != null &&
            now.difference(_lastPositionNotifyAt!) <
                const Duration(milliseconds: 250)) {
          return;
        }
        _lastPositionNotifyAt = now;
        notifyListeners();
      }),
    );

    _subs.add(
      player.durationStream.listen((dur) {
        if (dur != null && dur > Duration.zero) {
          _duration = dur;
          notifyListeners();
        }
      }),
    );

    _subs.add(
      player.processingStateStream.listen((state) {
        if (state == ProcessingState.completed) {
          _onTrackCompleted();
        }
      }),
    );
  }

  /// Restores last local playback context silently on startup (paused — never auto-blasts audio).
  void restoreSession({
    required List<MusicTrack> libraryTracks,
    required String playModeKey,
    required double volume,
    required String lastTrackId,
    required List<String> queueIds,
    required int positionMs,
  }) {
    _playMode = playModeFromKey(playModeKey);
    _volume = volume.clamp(0.0, 1.0);
    _player?.setVolume(_volume);

    if (libraryTracks.isEmpty || lastTrackId.isEmpty) {
      notifyListeners();
      return;
    }

    final byId = {for (final t in libraryTracks) t.id: t};
    final restoredQueue = <MusicTrack>[];
    for (final id in queueIds) {
      final t = byId[id];
      if (t != null) restoredQueue.add(t);
    }
    if (restoredQueue.isEmpty) {
      final single = byId[lastTrackId];
      if (single != null) restoredQueue.add(single);
    }
    if (restoredQueue.isEmpty) {
      notifyListeners();
      return;
    }

    var idx = restoredQueue.indexWhere((t) => t.id == lastTrackId);
    if (idx < 0) idx = 0;

    _queue = restoredQueue;
    _currentIndex = idx;
    final track = _queue[_currentIndex];
    final maxMs = track.durationMs.toInt();
    final safePosMs = maxMs > 0 ? positionMs.clamp(0, maxMs) : 0;
    _position = Duration(milliseconds: safePosMs);
    _syncPositionAnchor(_position);
    _duration = Duration(milliseconds: maxMs);
    _pendingLazyLoad = true;
    _spectrum = null;
    _spectrumTrackId = null;
    _bumpLyricRevision();
    _loadLyricsAsync(track);
    notifyListeners();
  }

  /// Keeps active queue track metadata fresh after a library rescan (e.g. updated artist/tags).
  void syncLibraryMetadata(List<MusicTrack> freshTracks) {
    if (_queue.isEmpty || freshTracks.isEmpty) return;
    final byId = {for (final t in freshTracks) t.id: t};
    var changed = false;
    var activeChanged = false;
    final nextQueue = <MusicTrack>[];
    final prevActive = currentTrack;
    final activeId = prevActive?.id;
    for (final old in _queue) {
      final updated = byId[old.id];
      if (updated != null) {
        if (updated != old) {
          changed = true;
          if (old.id == activeId) activeChanged = true;
        }
        nextQueue.add(updated);
      } else {
        changed = true;
      }
    }
    if (!changed) return;
    _queue = nextQueue;
    if (_queue.isEmpty) {
      _currentIndex = -1;
      _pendingLazyLoad = false;
    } else if (activeId != null) {
      final newIdx = _queue.indexWhere((t) => t.id == activeId);
      _currentIndex = newIdx >= 0 ? newIdx : _currentIndex.clamp(0, _queue.length - 1);
    }
    if (activeChanged && currentTrack != null) {
      _loadLyricsAsync(currentTrack!);
    }
    _bumpMetaRevision();
    notifyListeners();
  }

  /// Safely runs an in-place audio file edit (`lofty` tag/cover write-back).
  /// If [trackId] is currently loaded in the native audio player (which holds an exclusive
  /// file lock on Windows), temporarily stops playback to release the OS handle, runs [action],
  /// then calls [afterAction] (rescan) and seamlessly resumes at the exact prior position.
  Future<T> runWithReleasedFileHandle<T>(
    String trackId,
    Future<T> Function() action, {
    Future<void> Function()? afterAction,
  }) async {
    final isLoadedTarget = currentTrack?.id == trackId && !_pendingLazyLoad;
    if (!isLoadedTarget) {
      final res = await action();
      if (afterAction != null) await afterAction();
      return res;
    }
    final wasPlaying = _isPlaying;
    final savedPos = _position;
    try {
      await _player?.stop();
      // Give native mpv / Windows media handle a brief moment to close cleanly
      await Future<void>.delayed(const Duration(milliseconds: 90));
    } catch (_) {}
    T result;
    try {
      result = await action();
    } finally {
      if (afterAction != null) {
        await afterAction();
      }
      final track = currentTrack;
      if (track != null && track.id == trackId) {
        await _reloadTrackAtPosition(track, savedPos, autoPlay: wasPlaying);
      }
    }
    return result;
  }

  Future<AudioSource> _buildAudioSource(MusicTrack track) async {
    if (track.absPath.startsWith('aiov://')) {
      final url = await rust_vault.vaultGetStreamUrl(
        blobUri: track.absPath,
        extHint: track.format,
      );
      return AudioSource.uri(Uri.parse(url));
    }
    return AudioSource.file(track.absPath);
  }

  bool get isPlayingVaultQueue =>
      (currentTrack?.absPath.startsWith('aiov://') ?? false) ||
      _queue.any((t) => t.absPath.startsWith('aiov://'));

  Future<void> stopIfVaultTrack() async {
    if (isPlayingVaultQueue) {
      await stopAndClear();
    }
  }

  Future<void> _reloadTrackAtPosition(
    MusicTrack track,
    Duration pos, {
    required bool autoPlay,
  }) async {
    _position = pos;
    _syncPositionAnchor(pos);
    _pendingLazyLoad = false;
    _loadLyricsAsync(track);
    try {
      await init();
      final player = _player;
      if (player == null) {
        _pendingLazyLoad = true;
      } else {
        final source = await _buildAudioSource(track);
        await player.setAudioSource(
          source,
          initialPosition: pos,
        );
        if (autoPlay) {
          await player.play();
        }
      }
    } catch (_) {
      _pendingLazyLoad = true;
    }
    _bumpMetaRevision();
    notifyListeners();
  }

  void _schedulePersistSession({bool immediate = false}) {
    final cb = onSessionChanged;
    if (cb == null || isPlayingVaultQueue) return;
    void emit() {
      cb(
        playMode: playModeToKey(_playMode),
        volume: _volume,
        lastTrackId: currentTrack?.id ?? '',
        positionMs: _position.inMilliseconds,
        queueIds: _queue.map((t) => t.id).toList(),
      );
    }

    _sessionSaveDebounce?.cancel();
    if (immediate) {
      emit();
    } else {
      _sessionSaveDebounce = Timer(const Duration(milliseconds: 800), emit);
    }
  }

  Future<void> playQueue(List<MusicTrack> tracks, {int startIndex = 0}) async {
    if (tracks.isEmpty) return;
    _queue = List<MusicTrack>.from(tracks);
    _currentIndex = startIndex.clamp(0, _queue.length - 1);
    _pendingLazyLoad = false;
    await _loadAndPlayCurrent();
  }

  Future<void> playShuffled(List<MusicTrack> tracks) async {
    if (tracks.isEmpty) return;
    _playMode = AioPlayMode.shuffle;
    _queue = List<MusicTrack>.from(tracks);
    _currentIndex = _rng.nextInt(_queue.length);
    _pendingLazyLoad = false;
    await _loadAndPlayCurrent();
  }

  Future<void> playAt(int index) async {
    if (index < 0 || index >= _queue.length) return;
    _currentIndex = index;
    _pendingLazyLoad = false;
    await _loadAndPlayCurrent();
  }

  void insertNext(MusicTrack track) {
    if (_queue.isEmpty) {
      playQueue([track]);
      return;
    }
    final insertAt = (_currentIndex + 1).clamp(0, _queue.length);
    _queue.insert(insertAt, track);
    _schedulePersistSession();
    notifyListeners();
  }

  Future<void> removeFromQueueAt(int index) async {
    if (index < 0 || index >= _queue.length) return;
    if (_queue.length == 1) {
      await stopAndClear();
      return;
    }
    final removingCurrent = index == _currentIndex;
    _queue.removeAt(index);
    if (index < _currentIndex) {
      _currentIndex -= 1;
      _schedulePersistSession();
      notifyListeners();
    } else if (removingCurrent) {
      _currentIndex = _currentIndex.clamp(0, _queue.length - 1);
      if (_isPlaying) {
        await _loadAndPlayCurrent();
      } else {
        _pendingLazyLoad = true;
        final t = _queue[_currentIndex];
        _position = Duration.zero;
        _syncPositionAnchor(_position);
        _duration = Duration(milliseconds: t.durationMs.toInt());
        _spectrum = null;
        _spectrumTrackId = null;
        spectrumRevision.value = spectrumRevision.value + 1;
        _bumpLyricRevision();
        _loadLyricsAsync(t);
        _schedulePersistSession(immediate: true);
        notifyListeners();
      }
    } else {
      _schedulePersistSession();
      notifyListeners();
    }
  }

  /// Moves queue track from [oldIndex] to final destination [newIndex] (matches Flutter's `onReorderItem`).
  void reorderQueue(int oldIndex, int newIndex) {
    if (oldIndex < 0 || oldIndex >= _queue.length) return;
    final target = newIndex.clamp(0, _queue.length - 1);
    if (target == oldIndex) return;

    final currentId = currentTrack?.id;
    final moved = _queue.removeAt(oldIndex);
    _queue.insert(target, moved);
    if (oldIndex == _currentIndex) {
      _currentIndex = target;
    } else if (currentId != null) {
      final found = _queue.indexWhere((t) => t.id == currentId);
      if (found >= 0) _currentIndex = found;
    }
    _schedulePersistSession();
    notifyListeners();
  }

  int get currentLyricOffsetMs {
    final t = currentTrack;
    if (t == null) return 0;
    return lyricOffsetProvider?.call(t.id) ?? 0;
  }

  void _bumpMetaRevision() {
    metaRevision.value = metaRevision.value + 1;
  }

  void _bumpLyricRevision() {
    lyricRevision.value = lyricRevision.value + 1;
    _bumpMetaRevision();
  }

  void refreshLyricOffset() {
    _updateActiveLyric(_position.inMilliseconds);
    _bumpLyricRevision();
    notifyListeners();
  }

  Future<void> _loadAndPlayCurrent({Duration? startAt}) async {
    await init();
    final player = _player;
    final track = currentTrack;
    if (track == null || player == null) return;
    _pendingLazyLoad = false;
    _lyrics = [];
    _activeLyricIndex = -1;
    _spectrum = null;
    _spectrumTrackId = null;
    _loadingSpectrum = false;
    spectrumRevision.value = spectrumRevision.value + 1;
    _bumpLyricRevision();
    _position = startAt ?? Duration.zero;
    _syncPositionAnchor(_position);
    _duration = Duration(milliseconds: track.durationMs.toInt());
    notifyListeners();

    try {
      final source = await _buildAudioSource(track);
      await player.setAudioSource(
        source,
        initialPosition:
            (startAt != null && startAt > Duration.zero) ? startAt : null,
      );
      _androidHandler?.updateNowPlaying(track);
      onTrackPlayed?.call(track);
      _loadLyricsAsync(track);
      _loadLockscreenArtAsync(track);
      ensureSpectrumLoaded();
      _schedulePersistSession(immediate: true);
      await player.play();
    } catch (e) {
      debugPrint('Audio play error (${track.absPath}): $e');
      onPlaybackError?.call('无法播放「${track.title}」');
    }
  }

  Future<void> _loadLockscreenArtAsync(MusicTrack track) async {
    if (!Platform.isAndroid ||
        artUriResolver == null ||
        _androidHandler == null ||
        track.absPath.startsWith('aiov://')) {
      return;
    }
    try {
      final uri = await artUriResolver!(track);
      if (uri != null && currentTrack?.id == track.id) {
        _androidHandler?.updateNowPlaying(track, artUri: uri);
      }
    } catch (_) {}
  }

  /// Lazily extracts or loads the cached real 24-band FFT spectrum for [currentTrack].
  /// Strictly skipped when the user has disabled dynamic waveform in settings.
  void ensureSpectrumLoaded() {
    final track = currentTrack;
    final resolver = spectrumResolver;
    if (track == null || resolver == null) return;
    if (spectrumEnabledProvider != null && !spectrumEnabledProvider!()) return;
    if (_spectrumTrackId == track.id && (_spectrum != null || _loadingSpectrum)) {
      return;
    }

    final reqId = track.id;
    _spectrumTrackId = reqId;
    _loadingSpectrum = true;
    resolver(track).then((data) {
      if (currentTrack?.id != reqId) return;
      _loadingSpectrum = false;
      _spectrum = (data != null && data.frameCount > 0) ? data : null;
      spectrumRevision.value = spectrumRevision.value + 1;
    }).catchError((_) {
      if (currentTrack?.id == reqId) {
        _loadingSpectrum = false;
      }
    });
  }

  Future<void> _loadLyricsAsync(MusicTrack track) async {
    try {
      final loaded = await rust.loadTrackLyrics(
        absPath: track.absPath,
        lrcPath: track.lrcPath,
      );
      if (currentTrack?.id == track.id) {
        _lyrics = loaded;
        _updateActiveLyric(_position.inMilliseconds);
        _bumpLyricRevision();
        notifyListeners();
      }
    } catch (_) {}
  }

  void _updateActiveLyric(int posMs) {
    final prev = _activeLyricIndex;
    if (_lyrics.isEmpty) {
      _activeLyricIndex = -1;
      if (prev != _activeLyricIndex) _bumpLyricRevision();
      return;
    }
    final effectiveMs = posMs + currentLyricOffsetMs;
    int idx = -1;
    for (int i = 0; i < _lyrics.length; i++) {
      if (_lyrics[i].timeMs.toInt() <= effectiveMs + 120) {
        idx = i;
      } else {
        break;
      }
    }
    _activeLyricIndex = idx;
    if (prev != _activeLyricIndex) {
      _bumpLyricRevision();
    }
  }

  Future<void> _onTrackCompleted() async {
    if (_queue.isEmpty) return;
    if (_stopAfterCurrentTrack) {
      _stopAfterCurrentTrack = false;
      await _player?.pause();
      await _player?.seek(Duration.zero);
      _position = Duration.zero;
      notifyListeners();
      return;
    }
    if (_playMode == AioPlayMode.loopOne) {
      await _player?.seek(Duration.zero);
      await _player?.play();
      return;
    }
    await next();
  }

  Future<void> togglePlayPause() async {
    if (currentTrack == null) return;
    await init();
    if (_pendingLazyLoad) {
      await _loadAndPlayCurrent(startAt: _position);
      return;
    }
    if (_isPlaying) {
      await _player?.pause();
    } else {
      await _player?.play();
    }
  }

  Future<void> next() async {
    if (_queue.isEmpty) return;
    if (_playMode == AioPlayMode.shuffle && _queue.length > 1) {
      int nextIdx = _currentIndex;
      while (nextIdx == _currentIndex) {
        nextIdx = _rng.nextInt(_queue.length);
      }
      _currentIndex = nextIdx;
    } else {
      _currentIndex = (_currentIndex + 1) % _queue.length;
    }
    await _loadAndPlayCurrent();
  }

  Future<void> previous() async {
    if (_queue.isEmpty) return;
    if (_position.inSeconds > 4 && !_pendingLazyLoad) {
      await seek(Duration.zero);
      return;
    }
    _currentIndex = (_currentIndex - 1 + _queue.length) % _queue.length;
    await _loadAndPlayCurrent();
  }

  Future<void> seek(Duration pos) async {
    final maxMs = _duration.inMilliseconds;
    final clamped = Duration(
      milliseconds: maxMs > 0 ? pos.inMilliseconds.clamp(0, maxMs) : 0,
    );
    if (_pendingLazyLoad) {
      _position = clamped;
      _syncPositionAnchor(clamped);
      _updateActiveLyric(clamped.inMilliseconds);
      seekRevision.value = seekRevision.value + 1;
      _schedulePersistSession();
      notifyListeners();
      return;
    }
    await _player?.seek(clamped);
    _position = clamped;
    _syncPositionAnchor(clamped);
    _updateActiveLyric(clamped.inMilliseconds);
    seekRevision.value = seekRevision.value + 1;
    _schedulePersistSession();
    notifyListeners();
  }

  Future<void> seekBy(Duration delta) async {
    if (currentTrack == null) return;
    await seek(_position + delta);
  }

  Future<void> setVolume(double v) async {
    _volume = v.clamp(0.0, 1.0);
    await _player?.setVolume(_volume);
    _schedulePersistSession();
    notifyListeners();
  }

  void cyclePlayMode() {
    switch (_playMode) {
      case AioPlayMode.sequence:
        _playMode = AioPlayMode.loopOne;
      case AioPlayMode.loopOne:
        _playMode = AioPlayMode.shuffle;
      case AioPlayMode.shuffle:
        _playMode = AioPlayMode.sequence;
    }
    _schedulePersistSession(immediate: true);
    _bumpMetaRevision();
    notifyListeners();
  }

  void setSleepTimer(Duration? dur) {
    _sleepTimer?.cancel();
    _sleepTickTimer?.cancel();
    _sleepTimer = null;
    _sleepTickTimer = null;
    _sleepEndsAt = null;
    _stopAfterCurrentTrack = false;
    if (dur != null && dur > Duration.zero) {
      _sleepEndsAt = DateTime.now().add(dur);
      _sleepTimer = Timer(dur, () {
        _player?.pause();
        _sleepEndsAt = null;
        _sleepTickTimer?.cancel();
        _sleepTickTimer = null;
        _bumpMetaRevision();
        notifyListeners();
      });
      _sleepTickTimer = Timer.periodic(const Duration(seconds: 15), (_) {
        if (_sleepEndsAt == null) {
          _sleepTickTimer?.cancel();
          return;
        }
        _bumpMetaRevision();
        notifyListeners();
      });
    }
    _bumpMetaRevision();
    notifyListeners();
  }

  void setStopAfterCurrentTrack(bool enable) {
    _sleepTimer?.cancel();
    _sleepTickTimer?.cancel();
    _sleepTimer = null;
    _sleepTickTimer = null;
    _sleepEndsAt = null;
    _stopAfterCurrentTrack = enable;
    _bumpMetaRevision();
    notifyListeners();
  }

  Future<void> stopAndClear() async {
    await _player?.stop();
    _isPlaying = false;
    if (isPlayingNotifier.value) {
      isPlayingNotifier.value = false;
    }
    _queue = [];
    _currentIndex = -1;
    _lyrics = [];
    _activeLyricIndex = -1;
    _spectrum = null;
    _spectrumTrackId = null;
    _loadingSpectrum = false;
    spectrumRevision.value = spectrumRevision.value + 1;
    _bumpLyricRevision();
    _position = Duration.zero;
    _syncPositionAnchor(Duration.zero);
    _duration = Duration.zero;
    _pendingLazyLoad = false;
    _stopAfterCurrentTrack = false;
    _schedulePersistSession(immediate: true);
    notifyListeners();
  }

  void _onRenderActiveChanged() {
    if (WindowChrome.isRenderActiveNotifier.value) {
      _lastPositionNotifyAt = null;
      notifyListeners();
    }
  }

  @override
  void dispose() {
    if (_renderActiveListenerAttached) {
      _renderActiveListenerAttached = false;
      WindowChrome.isRenderActiveNotifier.removeListener(_onRenderActiveChanged);
    }
    _sessionSaveDebounce?.cancel();
    _sleepTimer?.cancel();
    _sleepTickTimer?.cancel();
    for (final s in _subs) {
      s.cancel();
    }
    _player?.dispose();
    lyricRevision.dispose();
    seekRevision.dispose();
    isPlayingNotifier.dispose();
    metaRevision.dispose();
    spectrumRevision.dispose();
    super.dispose();
  }
}

class _AioAudioHandler extends BaseAudioHandler with SeekHandler {
  final AudioPlayer player;
  final Future<void> Function() onNext;
  final Future<void> Function() onPrevious;

  _AioAudioHandler({
    required this.player,
    required this.onNext,
    required this.onPrevious,
  }) {
    player.playbackEventStream.map(_transformEvent).pipe(playbackState);
  }

  void updateNowPlaying(MusicTrack track, {Uri? artUri}) {
    mediaItem.add(
      MediaItem(
        id: track.id,
        title: track.title,
        artist: track.artist,
        album: track.album,
        duration: Duration(milliseconds: track.durationMs.toInt()),
        artUri: artUri,
      ),
    );
  }

  @override
  Future<void> play() => player.play();

  @override
  Future<void> pause() => player.pause();

  @override
  Future<void> seek(Duration position) => player.seek(position);

  @override
  Future<void> stop() => player.stop();

  @override
  Future<void> skipToNext() => onNext();

  @override
  Future<void> skipToPrevious() => onPrevious();

  PlaybackState _transformEvent(PlaybackEvent event) {
    return PlaybackState(
      controls: [
        MediaControl.skipToPrevious,
        if (player.playing) MediaControl.pause else MediaControl.play,
        MediaControl.skipToNext,
      ],
      systemActions: const {
        MediaAction.seek,
        MediaAction.seekForward,
        MediaAction.seekBackward,
        MediaAction.skipToNext,
        MediaAction.skipToPrevious,
      },
      androidCompactActionIndices: const [0, 1, 2],
      processingState: const {
        ProcessingState.idle: AudioProcessingState.idle,
        ProcessingState.loading: AudioProcessingState.loading,
        ProcessingState.buffering: AudioProcessingState.buffering,
        ProcessingState.ready: AudioProcessingState.ready,
        ProcessingState.completed: AudioProcessingState.completed,
      }[player.processingState]!,
      playing: player.playing,
      updatePosition: player.position,
      bufferedPosition: player.bufferedPosition,
      speed: player.speed,
    );
  }
}

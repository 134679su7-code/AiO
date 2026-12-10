import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';

import 'package:aio/src/rust/api/media.dart' as rust;
import 'package:aio/src/rust/api/models.dart';

enum AioPlayMode { sequence, loopOne, shuffle }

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

  List<LrcLine> _lyrics = [];
  int _activeLyricIndex = -1;

  Timer? _sleepTimer;
  DateTime? _sleepEndsAt;

  final List<StreamSubscription<dynamic>> _subs = [];
  final Random _rng = Random();

  Future<Uri?> Function(MusicTrack track)? artUriResolver;
  int Function(String trackId)? lyricOffsetProvider;
  void Function(MusicTrack track)? onTrackPlayed;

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
  List<LrcLine> get lyrics => List.unmodifiable(_lyrics);
  int get activeLyricIndex => _activeLyricIndex;
  DateTime? get sleepEndsAt => _sleepEndsAt;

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
        _isPlaying = playing;
        notifyListeners();
      }),
    );

    _subs.add(
      player.positionStream.listen((pos) {
        _position = pos;
        _updateActiveLyric(pos.inMilliseconds);
        notifyListeners();
      }),
    );

    _subs.add(
      player.durationStream.listen((dur) {
        if (dur != null) {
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

  Future<void> playQueue(List<MusicTrack> tracks, {int startIndex = 0}) async {
    if (tracks.isEmpty) return;
    _queue = List<MusicTrack>.from(tracks);
    _currentIndex = startIndex.clamp(0, _queue.length - 1);
    await _loadAndPlayCurrent();
  }

  Future<void> playAt(int index) async {
    if (index < 0 || index >= _queue.length) return;
    _currentIndex = index;
    await _loadAndPlayCurrent();
  }

  void insertNext(MusicTrack track) {
    if (_queue.isEmpty) {
      playQueue([track]);
      return;
    }
    final insertAt = (_currentIndex + 1).clamp(0, _queue.length);
    _queue.insert(insertAt, track);
    notifyListeners();
  }

  int get currentLyricOffsetMs {
    final t = currentTrack;
    if (t == null) return 0;
    return lyricOffsetProvider?.call(t.id) ?? 0;
  }

  void refreshLyricOffset() {
    _updateActiveLyric(_position.inMilliseconds);
    notifyListeners();
  }

  Future<void> _loadAndPlayCurrent() async {
    await init();
    final player = _player;
    final track = currentTrack;
    if (track == null || player == null) return;
    _lyrics = [];
    _activeLyricIndex = -1;
    _position = Duration.zero;
    _duration = Duration(milliseconds: track.durationMs.toInt());
    notifyListeners();

    try {
      await player.setFilePath(track.absPath);
      _androidHandler?.updateNowPlaying(track);
      onTrackPlayed?.call(track);
      _loadLyricsAsync(track);
      _loadLockscreenArtAsync(track);
      await player.play();
    } catch (e) {
      debugPrint('Audio play error (${track.absPath}): $e');
    }
  }

  Future<void> _loadLockscreenArtAsync(MusicTrack track) async {
    if (!Platform.isAndroid || artUriResolver == null || _androidHandler == null) {
      return;
    }
    try {
      final uri = await artUriResolver!(track);
      if (uri != null && currentTrack?.id == track.id) {
        _androidHandler?.updateNowPlaying(track, artUri: uri);
      }
    } catch (_) {}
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
        notifyListeners();
      }
    } catch (_) {}
  }

  void _updateActiveLyric(int posMs) {
    if (_lyrics.isEmpty) {
      _activeLyricIndex = -1;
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
  }

  Future<void> _onTrackCompleted() async {
    if (_queue.isEmpty) return;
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
    if (_position.inSeconds > 4) {
      await seek(Duration.zero);
      return;
    }
    _currentIndex = (_currentIndex - 1 + _queue.length) % _queue.length;
    await _loadAndPlayCurrent();
  }

  Future<void> seek(Duration pos) async {
    await _player?.seek(pos);
    _position = pos;
    _updateActiveLyric(pos.inMilliseconds);
    notifyListeners();
  }

  Future<void> setVolume(double v) async {
    _volume = v.clamp(0.0, 1.0);
    await _player?.setVolume(_volume);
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
    notifyListeners();
  }

  void setSleepTimer(Duration? dur) {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepEndsAt = null;
    if (dur != null) {
      _sleepEndsAt = DateTime.now().add(dur);
      _sleepTimer = Timer(dur, () {
        _player?.pause();
        _sleepEndsAt = null;
        notifyListeners();
      });
    }
    notifyListeners();
  }

  Future<void> stopAndClear() async {
    await _player?.stop();
    _queue = [];
    _currentIndex = -1;
    _lyrics = [];
    _activeLyricIndex = -1;
    notifyListeners();
  }

  @override
  void dispose() {
    _sleepTimer?.cancel();
    for (final s in _subs) {
      s.cancel();
    }
    _player?.dispose();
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

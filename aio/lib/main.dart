import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:just_audio_media_kit/just_audio_media_kit.dart';

import 'package:aio/app.dart';
import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/theme/window_chrome.dart';
import 'package:aio/features/music/floating_lyrics_service.dart';
import 'package:aio/features/music/music_controller.dart';
import 'package:aio/features/sync/sync_controller.dart';
import 'package:aio/features/update/update_controller.dart';
import 'package:aio/src/rust/api/media.dart' as rust;
import 'package:aio/src/rust/frb_generated.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Keep decoded bitmap cache lean (48 MB / 200 entries instead of Flutter's 100 MB default)
  // so high-res covers and comic pages never bloat desktop/mobile RAM.
  PaintingBinding.instance.imageCache.maximumSizeBytes = 48 << 20;
  PaintingBinding.instance.imageCache.maximumSize = 200;

  // Only perform instant, non-blocking startup work before painting frame #1.
  await RustLib.init();

  if (Platform.isWindows) {
    JustAudioMediaKit.title = 'AiO';
    JustAudioMediaKit.ensureInitialized(windows: true, android: false);
  } else if (Platform.isAndroid) {
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  }

  final appState = AioAppState();
  await appState.initFast();
  WindowChrome.syncMinimizeToTray(appState.device.minimizeToTrayOnClose);

  final music = MusicController()
    ..artUriResolver = appState.resolveTrackArtUri
    ..lyricOffsetProvider = appState.lyricOffsetMs
    ..spectrumEnabledProvider = (() => appState.global.musicSpectrumEnabled)
    ..spectrumResolver = ((track) async {
      return rust.extractTrackSpectrum(
        absPath: track.absPath,
        modifiedMs: track.modifiedMs,
        cacheDir: appState.thumbsDirPath,
      );
    })
    ..onTrackPlayed = ((track) {
      appState.recordRecentTrack(track.id);
    })
    ..onSessionChanged = ({
      required String playMode,
      required double volume,
      required String lastTrackId,
      required int positionMs,
      required List<String> queueIds,
    }) {
      appState.saveLocalMusicSession(
        playMode: playMode,
        volume: volume,
        lastTrackId: lastTrackId,
        positionMs: positionMs,
        queueIds: queueIds,
      );
    };

  // Restore last paused session silently from cached public library before frame #1
  if (!appState.isVaultUnlocked && !appState.hasPendingVaultSessionRestore) {
    music.restoreSession(
      libraryTracks: appState.publicTracks,
      playModeKey: appState.device.musicPlayMode,
      volume: appState.device.musicVolume,
      lastTrackId: appState.device.lastPlayedTrackId,
      queueIds: appState.device.lastPlayedQueueIds,
      positionMs: appState.device.lastPlayedPositionMs,
    );
  }
  FloatingLyricsService.instance.attach(appState: appState, music: music);

  // Keep active queue metadata synced whenever library rescans (e.g. improved tags/artists)
  appState.addListener(() {
    if (appState.isVaultUnlocked) {
      if (music.isPlayingVaultQueue && appState.tracks.isNotEmpty) {
        music.syncLibraryMetadata(appState.tracks);
      }
    } else if (appState.publicTracks.isNotEmpty) {
      if (music.currentTrack == null &&
          appState.device.lastPlayedTrackId.isNotEmpty) {
        music.restoreSession(
          libraryTracks: appState.publicTracks,
          playModeKey: appState.device.musicPlayMode,
          volume: appState.device.musicVolume,
          lastTrackId: appState.device.lastPlayedTrackId,
          queueIds: appState.device.lastPlayedQueueIds,
          positionMs: appState.device.lastPlayedPositionMs,
        );
      } else if (!music.isPlayingVaultQueue) {
        music.syncLibraryMetadata(appState.publicTracks);
      }
    }
    if (appState.global.musicSpectrumEnabled && music.isPlaying) {
      music.ensureSpectrumLoaded();
    }
  });

  final sync = SyncController(appState);
  final updater = UpdateController(appState);

  // Paint the very first frame immediately with cached library & theme (zero white flash).
  runApp(AioApp(appState: appState, music: music, sync: sync, updater: updater));

  // Defer audio engine initialization, sync handshake, background scan, and optional update check until after frame #1.
  // Start sync BEFORE background disk scan (staggered slightly when cached index is already painted)
  // so initial coordinator registration & WebSocket connection complete with zero disk I/O contention.
  WidgetsBinding.instance.addPostFrameCallback((_) {
    music.init();
    sync.initAfterFirstFrame();
    appState.refreshInBackground(
      scanDelay: appState.device.syncEnabled && appState.library != null
          ? const Duration(milliseconds: 400)
          : Duration.zero,
    );
    updater.initAfterFirstFrame();
  });
}

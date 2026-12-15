import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/core/theme/window_chrome.dart';
import 'package:aio/src/rust/api/models.dart';
import 'package:aio/src/rust/frb_generated.dart';

class _FakeVaultRustApi implements RustLibApi {
  bool configured = true;
  bool unlocked = false;
  Uint8List? expectedKey;
  int unlockWithRawKeyCalls = 0;
  int lockCalls = 0;

  @override
  Future<bool> crateApiVaultVaultIsConfigured({required String rootPath}) async =>
      configured;

  @override
  Future<bool> crateApiVaultVaultIsUnlocked() async => unlocked;

  @override
  Future<bool> crateApiVaultVaultUnlockWithRawKey({
    required String rootPath,
    required List<int> rawKey,
  }) async {
    unlockWithRawKeyCalls++;
    if (!configured || rawKey.length != 32) return false;
    if (expectedKey != null) {
      for (var i = 0; i < 32; i++) {
        if (rawKey[i] != expectedKey![i]) return false;
      }
    }
    unlocked = true;
    return true;
  }

  @override
  Future<bool> crateApiVaultVaultLock() async {
    lockCalls++;
    unlocked = false;
    return true;
  }

  @override
  Future<int> crateApiVaultVaultDrainSealedInbox() async => 0;

  @override
  Future<String> crateApiVaultVaultReadStateJson() async => '{}';

  @override
  Future<LibraryScanResult> crateApiVaultVaultScanLibrary() async =>
      LibraryScanResult(
        rootPath: '/vault',
        hasSentinel: true,
        tracks: const [],
        novels: const [],
        comics: const [],
        scannedAtMs: 1,
      );

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('Unexpected Rust API call: ${invocation.memberName}');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channelName = 'com.aio.media.aio/window_chrome';
  const codec = StandardMethodCodec();
  final fakeApi = _FakeVaultRustApi();

  setUpAll(() {
    RustLib.initMock(api: fakeApi);
  });

  setUp(() {
    fakeApi
      ..configured = true
      ..unlocked = false
      ..expectedKey = null
      ..unlockWithRawKeyCalls = 0
      ..lockCalls = 0;
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMessageHandler(channelName, null);
  });

  test(
    'WindowChrome.unsealVaultSessionDetailed copies Flutter Engine unmodifiable ByteData into mutable Uint8List',
    () async {
      final rawKey = Uint8List.fromList(List<int>.generate(32, (i) => i + 7));
      // Mirror Flutter Engine's `_wrapUnmodifiableByteData(byteData)` which wraps
      // every platform channel response in `UnmodifiableByteDataView`.
      final unmodifiableEnvelope =
          codec.encodeSuccessEnvelope(rawKey).asUnmodifiableView();

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMessageHandler(channelName, (ByteData? message) async {
        final call = codec.decodeMethodCall(message);
        if (call.method == 'unsealVaultSession') {
          return unmodifiableEnvelope;
        }
        return codec.encodeSuccessEnvelope(null);
      });

      final res = await WindowChrome.unsealVaultSessionDetailed(
        Uint8List.fromList([1, 2, 3, 4]),
      );
      expect(res.status, VaultSessionUnsealStatus.ok);
      expect(res.bytes, isNotNull);
      expect(res.bytes!.length, 32);
      expect(res.bytes, orderedEquals(rawKey));

      // Must be mutable so in-place key zeroing never throws UnsupportedError!
      expect(() => res.bytes!.fillRange(0, res.bytes!.length, 0), returnsNormally);
      expect(res.bytes!.every((b) => b == 0), isTrue);
    },
  );

  test(
    'AioAppState restores unlocked Vault across restart even when platform channel returns unmodifiable ByteData',
    () async {
      final tmp = Directory.systemTemp.createTempSync('aio_vault_sess_test_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      final configDir = Directory('${tmp.path}${Platform.pathSeparator}config')
        ..createSync(recursive: true);
      final libDir = Directory('${tmp.path}${Platform.pathSeparator}Library')
        ..createSync(recursive: true);
      final sessFile =
          File('${configDir.path}${Platform.pathSeparator}vault_session.bin')
            ..writeAsBytesSync(Uint8List.fromList(List<int>.filled(64, 0xAB)));

      final expectedKey = Uint8List.fromList(List<int>.generate(32, (i) => 255 - i));
      fakeApi.expectedKey = expectedKey;

      // 1. Simulate cold start with Flutter Engine's unmodifiable platform response.
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMessageHandler(channelName, (ByteData? message) async {
        final call = codec.decodeMethodCall(message);
        if (call.method == 'unsealVaultSession') {
          return codec.encodeSuccessEnvelope(expectedKey).asUnmodifiableView();
        }
        if (call.method == 'clearVaultSession') {
          return codec.encodeSuccessEnvelope(true);
        }
        return codec.encodeSuccessEnvelope(null);
      });

      final appState = AioAppState();
      await appState.configurePathsAndRestoreVaultForTest(
        configDir: configDir,
        libraryRoot: libDir.path,
      );

      expect(appState.isVaultConfigured, isTrue);
      expect(appState.isVaultUnlocked, isTrue);
      expect(appState.hasPendingVaultSessionRestore, isFalse);
      expect(fakeApi.unlockWithRawKeyCalls, 1);
      expect(sessFile.existsSync(), isTrue);

      // 2. Explicit manual lock MUST lock Vault and delete vault_session.bin.
      await appState.lockVault();
      expect(appState.isVaultUnlocked, isFalse);
      expect(fakeApi.lockCalls, 1);
      expect(sessFile.existsSync(), isFalse);
    },
  );

  test(
    'Transient MissingPluginException preserves vault_session.bin and succeeds on retryPendingVaultSessionRestore',
    () async {
      final tmp = Directory.systemTemp.createTempSync('aio_vault_retry_test_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      final configDir = Directory('${tmp.path}${Platform.pathSeparator}config')
        ..createSync(recursive: true);
      final libDir = Directory('${tmp.path}${Platform.pathSeparator}Library')
        ..createSync(recursive: true);
      final sessFile =
          File('${configDir.path}${Platform.pathSeparator}vault_session.bin')
            ..writeAsBytesSync(Uint8List.fromList(List<int>.filled(64, 0xCD)));

      final expectedKey = Uint8List.fromList(List<int>.generate(32, (i) => i * 3));
      fakeApi.expectedKey = expectedKey;

      // Channel not yet registered -> returns null message (MissingPluginException)
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMessageHandler(channelName, null);

      final appState = AioAppState();
      await appState.configurePathsAndRestoreVaultForTest(
        configDir: configDir,
        libraryRoot: libDir.path,
      );

      expect(appState.isVaultUnlocked, isFalse);
      expect(appState.hasPendingVaultSessionRestore, isTrue);
      // Session file MUST NOT be wiped while channel was unavailable!
      expect(sessFile.existsSync(), isTrue);

      // Now native channel attaches -> retry succeeds!
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMessageHandler(channelName, (ByteData? message) async {
        final call = codec.decodeMethodCall(message);
        if (call.method == 'unsealVaultSession') {
          return codec.encodeSuccessEnvelope(expectedKey).asUnmodifiableView();
        }
        return codec.encodeSuccessEnvelope(null);
      });

      var notified = 0;
      appState.addListener(() => notified++);
      await appState.retryPendingVaultSessionRestore();

      expect(appState.isVaultUnlocked, isTrue);
      expect(appState.hasPendingVaultSessionRestore, isFalse);
      expect(notified, greaterThan(0));
      expect(sessFile.existsSync(), isTrue);
    },
  );

  test(
    'Genuine native unseal failure (corrupt/foreign blob) cleans up stale vault_session.bin',
    () async {
      final tmp = Directory.systemTemp.createTempSync('aio_vault_corrupt_test_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      final configDir = Directory('${tmp.path}${Platform.pathSeparator}config')
        ..createSync(recursive: true);
      final libDir = Directory('${tmp.path}${Platform.pathSeparator}Library')
        ..createSync(recursive: true);
      final sessFile =
          File('${configDir.path}${Platform.pathSeparator}vault_session.bin')
            ..writeAsBytesSync(Uint8List.fromList(List<int>.filled(32, 0xEF)));

      // Native handler responds with null -> genuine DPAPI/Keystore decryption failure.
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMessageHandler(channelName, (ByteData? message) async {
        return codec.encodeSuccessEnvelope(null);
      });

      final appState = AioAppState();
      await appState.configurePathsAndRestoreVaultForTest(
        configDir: configDir,
        libraryRoot: libDir.path,
      );

      expect(appState.isVaultUnlocked, isFalse);
      expect(appState.hasPendingVaultSessionRestore, isFalse);
      expect(sessFile.existsSync(), isFalse);
    },
  );
}

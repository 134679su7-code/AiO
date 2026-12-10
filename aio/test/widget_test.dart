import 'package:flutter_test/flutter_test.dart';

import 'package:aio/core/state/aio_store.dart';

void main() {
  test('GlobalSettings defaults match AiO design spec and exclude device-only keys', () {
    const settings = GlobalSettings();
    final json = settings.toJson();
    expect(settings.comicDefaultMode, 'webtoon');
    expect(settings.syncDeleteEnabled, true);
    expect(settings.useLocalTrash, true);
    expect(json.containsKey('desktopDropBehavior'), false);
    expect(json.containsKey('novelVolumeKeyTurn'), false);
  });

  test('DeviceSettings holds local-only platform options and defaults to 100% offline', () {
    const dev = DeviceSettings();
    expect(dev.syncNovels, true);
    expect(dev.syncComics, true);
    expect(dev.syncMusic, true);
    expect(dev.desktopDropBehavior, 'ask');
    expect(dev.novelVolumeKeyTurn, true);
    expect(dev.syncEnabled, false);
    expect(dev.syncServerUrl, '');
    expect(dev.syncRelayUrl, '');
    expect(dev.familyKey, '');
    expect(dev.hasCloudConfig, false);
  });

  test('Global sync bundle merges progress without touching local DeviceSettings', () async {
    final pc = AioAppState();
    pc.device = const DeviceSettings(
      deviceId: 'win_aaa',
      deviceName: 'Windows PC',
      desktopDropBehavior: 'move',
      syncComics: false,
    );
    await pc.updateGlobal(pc.global.copyWith(novelFontSize: 20.5));
    await pc.saveNovelProgress(
      'nvl_1',
      chapterIndex: 5,
      scrollRatio: 0.4,
      charOffset: 1200,
      totalChapters: 20,
    );

    final bundle = pc.exportGlobalSyncBundleJson();
    expect(bundle.contains('desktopDropBehavior'), false);
    expect(bundle.contains('win_aaa'), false);

    final phone = AioAppState();
    phone.device = const DeviceSettings(
      deviceId: 'and_bbb',
      deviceName: 'Android Phone',
      desktopDropBehavior: 'ask',
      syncComics: true,
    );
    await phone.mergeRemoteGlobalSyncBundleJson(bundle, 3);

    expect(phone.global.novelFontSize, 20.5);
    expect(phone.novelProgress['nvl_1']?.chapterIndex, 5);
    expect(phone.device.deviceId, 'and_bbb');
    expect(phone.device.desktopDropBehavior, 'ask');
    expect(phone.device.syncComics, true);
    expect(phone.device.lastAppliedStateRevision, 3);
  });
}

import 'package:flutter_test/flutter_test.dart';

import 'package:aio/core/state/aio_store.dart';

void main() {
  group('DeviceSettings Android privacy & keep-alive preferences', () {
    test('default to enabled for backward compatibility with legacy configs', () {
      final legacy = DeviceSettings.fromJson({
        'deviceId': 'and_legacy01',
        'deviceName': '手机 1',
        'deviceType': 'phone',
      });
      expect(legacy.vaultPrivacyGuard, isTrue);
      expect(legacy.androidBackgroundKeepAlive, isTrue);
    });

    test('round-trip cleanly through toJson/fromJson and copyWith', () {
      const base = DeviceSettings(
        deviceId: 'and_test01',
        deviceName: '平板 1',
        deviceType: 'tablet',
      );
      expect(base.vaultPrivacyGuard, isTrue);
      expect(base.androidBackgroundKeepAlive, isTrue);

      final toggled = base.copyWith(
        vaultPrivacyGuard: false,
        androidBackgroundKeepAlive: false,
      );
      final json = toggled.toJson();
      expect(json['vaultPrivacyGuard'], isFalse);
      expect(json['androidBackgroundKeepAlive'], isFalse);

      final restored = DeviceSettings.fromJson(json);
      expect(restored.vaultPrivacyGuard, isFalse);
      expect(restored.androidBackgroundKeepAlive, isFalse);
    });
  });
}

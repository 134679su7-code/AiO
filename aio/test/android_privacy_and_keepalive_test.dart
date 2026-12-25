import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:aio/core/state/aio_store.dart';
import 'package:aio/features/music/music_controller.dart';
import 'package:aio/features/vault/vault_ui.dart';

void main() {
  group('DeviceSettings Android privacy, keep-alive & Vault ball position', () {
    test('default cleanly for backward compatibility with legacy configs', () {
      final legacy = DeviceSettings.fromJson({
        'deviceId': 'and_legacy01',
        'deviceName': '手机 1',
        'deviceType': 'phone',
      });
      expect(legacy.vaultPrivacyGuard, isTrue);
      expect(legacy.androidBackgroundKeepAlive, isTrue);
      expect(legacy.vaultBallX, closeTo(0.92, 0.001));
      expect(legacy.vaultBallY, closeTo(0.78, 0.001));
    });

    test('round-trip cleanly through toJson/fromJson and clamp coordinates', () {
      const base = DeviceSettings(
        deviceId: 'and_test01',
        deviceName: '平板 1',
        deviceType: 'tablet',
      );
      final updated = base.copyWith(
        vaultPrivacyGuard: false,
        androidBackgroundKeepAlive: false,
        vaultBallX: 0.37,
        vaultBallY: 0.42,
      );
      final json = updated.toJson();
      expect(json['vaultPrivacyGuard'], isFalse);
      expect(json['androidBackgroundKeepAlive'], isFalse);
      expect(json['vaultBallX'], closeTo(0.37, 0.0001));
      expect(json['vaultBallY'], closeTo(0.42, 0.0001));

      final restored = DeviceSettings.fromJson(json);
      expect(restored.vaultPrivacyGuard, isFalse);
      expect(restored.androidBackgroundKeepAlive, isFalse);
      expect(restored.vaultBallX, closeTo(0.37, 0.0001));
      expect(restored.vaultBallY, closeTo(0.42, 0.0001));

      final clamped = base.copyWith(vaultBallX: 1.5, vaultBallY: -0.4);
      expect(clamped.vaultBallX, 1.0);
      expect(clamped.vaultBallY, 0.0);
    });
  });

  group('computeVaultSatelliteCenters boundary avoidance', () {
    const safe = Rect.fromLTRB(8, 32, 412, 852);
    const hw = 30.0;
    const hh = 34.0;

    test('fans satellites strictly inside safe bounds across center, edges, and all 4 corners', () {
      final probes = <Offset>[
        const Offset(210, 440), // center
        const Offset(30, 54), // top-left corner
        const Offset(390, 54), // top-right corner
        const Offset(30, 830), // bottom-left corner
        const Offset(390, 830), // bottom-right corner
        const Offset(390, 440), // right edge
        const Offset(30, 440), // left edge
      ];

      for (final center in probes) {
        for (final count in const [2, 3]) {
          final pts = computeVaultSatelliteCenters(
            ballCenter: center,
            safeRect: safe,
            count: count,
            itemHalfW: hw,
            itemHalfH: hh,
          );
          expect(pts.length, count);
          for (final p in pts) {
            expect(p.dx, greaterThanOrEqualTo(safe.left + hw - 0.01));
            expect(p.dx, lessThanOrEqualTo(safe.right - hw + 0.01));
            expect(p.dy, greaterThanOrEqualTo(safe.top + hh - 0.01));
            expect(p.dy, lessThanOrEqualTo(safe.bottom - hh + 0.01));
          }
        }
      }
    });
  });

  group('VaultFloatingBall radial menu & interactions (Desktop vs Mobile)', () {
    Widget buildHarness({
      required AioAppState appState,
      required MusicController music,
      required GlobalKey<NavigatorState> navKey,
      required bool isDesktop,
      Future<void> Function()? onQuickLock,
    }) {
      return MaterialApp(
        navigatorKey: navKey,
        builder: (context, child) {
          return Stack(
            fit: StackFit.expand,
            children: [
              child ?? const SizedBox.shrink(),
              VaultFloatingBall(
                appState: appState,
                music: music,
                navigatorKey: navKey,
                isDesktopOverride: isDesktop,
                onQuickLockOverride: onQuickLock,
              ),
            ],
          );
        },
        home: const Scaffold(body: Center(child: Text('Home'))),
      );
    }

    testWidgets(
      'Windows desktop: renders without Overlay ancestor, free-drag never snaps, right-click expands radial menu around ball, long-press ignored, left-click locks',
      (tester) async {
        tester.view.physicalSize = const Size(1200, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final appState = AioAppState();
        final music = MusicController();
        final navKey = GlobalKey<NavigatorState>();
        var lockCount = 0;

        await tester.pumpWidget(
          buildHarness(
            appState: appState,
            music: music,
            navKey: navKey,
            isDesktop: true,
            onQuickLock: () async => lockCount++,
          ),
        );
        await tester.pumpAndSettle();

        final ballFinder = find.byIcon(Icons.lock_open_rounded);
        expect(ballFinder, findsOneWidget);

        // 1. Free drag to mid-screen: stays where dropped (no edge snap) and never locks
        final beforeCenter = tester.getCenter(ballFinder);
        await tester.drag(ballFinder, const Offset(-450, -250));
        await tester.pumpAndSettle();
        final afterCenter = tester.getCenter(ballFinder);
        expect(lockCount, 0);
        expect((afterCenter - beforeCenter).distance, greaterThan(450));
        expect(appState.device.vaultBallX, greaterThan(0.25));
        expect(appState.device.vaultBallX, lessThan(0.75));
        expect(appState.device.vaultBallY, greaterThan(0.20));
        expect(appState.device.vaultBallY, lessThan(0.80));

        // 2. Desktop long-press must NOT expand radial menu
        await tester.longPress(ballFinder);
        await tester.pumpAndSettle();
        expect(find.text('导入'), findsNothing);
        expect(find.text('移入'), findsNothing);

        // 3. Desktop right-click expands radial satellites orbiting around the ball (without mobile-only 防窥)
        await tester.tapAt(
          tester.getCenter(ballFinder),
          buttons: kSecondaryMouseButton,
        );
        await tester.pumpAndSettle();
        expect(find.text('导入'), findsOneWidget);
        expect(find.text('移入'), findsOneWidget);
        expect(find.text('防窥开'), findsNothing);
        expect(lockCount, 0);

        // Verify satellites actually orbit near the ball (not at bottom of screen)
        final ballPos = tester.getCenter(ballFinder);
        final importPos = tester.getCenter(find.text('导入'));
        expect((importPos - ballPos).distance, lessThan(130));

        // Clicking empty space outside collapses radial menu cleanly without locking
        await tester.tapAt(const Offset(40, 40));
        await tester.pumpAndSettle();
        expect(find.text('导入'), findsNothing);
        expect(lockCount, 0);

        // 4. Single left-click on ball locks immediately
        await tester.tap(ballFinder);
        await tester.pumpAndSettle();
        expect(lockCount, 1);
      },
    );

    testWidgets(
      'Mobile Android: free-drag stays without snapping, long-press expands orbiting satellites with inline privacy toggle, tap on ball locks',
      (tester) async {
        tester.view.physicalSize = const Size(420, 860);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final appState = AioAppState();
        final music = MusicController();
        final navKey = GlobalKey<NavigatorState>();
        var lockCount = 0;

        await tester.pumpWidget(
          buildHarness(
            appState: appState,
            music: music,
            navKey: navKey,
            isDesktop: false,
            onQuickLock: () async => lockCount++,
          ),
        );
        await tester.pumpAndSettle();

        final ballFinder = find.byIcon(Icons.lock_open_rounded);
        expect(ballFinder, findsOneWidget);

        // 1. Free drag to center — stays mid-screen, no edge snap, no accidental lock
        final beforeCenter = tester.getCenter(ballFinder);
        await tester.drag(ballFinder, const Offset(-160, -260));
        await tester.pumpAndSettle();
        final afterCenter = tester.getCenter(ballFinder);
        expect(lockCount, 0);
        expect((afterCenter - beforeCenter).distance, greaterThan(240));
        expect(appState.device.vaultBallX, greaterThan(0.20));
        expect(appState.device.vaultBallX, lessThan(0.80));

        // 2. Mobile long-press expands radial satellites around the ball
        await tester.longPress(ballFinder);
        await tester.pumpAndSettle();
        expect(find.text('导入'), findsOneWidget);
        expect(find.text('移入'), findsOneWidget);
        expect(find.text('防窥开'), findsOneWidget);
        expect(lockCount, 0);

        // Satellites orbit closely around the ball
        final ballPos = tester.getCenter(ballFinder);
        final privacyPos = tester.getCenter(find.byIcon(Icons.verified_user_rounded));
        expect((privacyPos - ballPos).distance, lessThan(110));

        // Tap 防窥 satellite in-place -> switches immediately from 防窥开 to 防窥关
        expect(appState.device.vaultPrivacyGuard, isTrue);
        await tester.tap(find.byIcon(Icons.verified_user_rounded));
        await tester.pumpAndSettle();
        expect(appState.device.vaultPrivacyGuard, isFalse);
        expect(find.text('防窥关'), findsOneWidget);

        // 3. Single tap on the center ball locks immediately (even while radial menu is open)
        await tester.tap(ballFinder);
        await tester.pumpAndSettle();
        expect(lockCount, 1);
      },
    );
  });
}

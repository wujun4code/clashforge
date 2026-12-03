// iOS Simulator Full-Lifecycle E2E Integration Test — ClashForge Mobile
//
// Runs inside a real booted iOS Simulator on macOS CI.
//
// Because Apple's iOS Simulator runtime does not support kernel NEPacketTunnelProvider
// tunnels (NETunnelProviderManager.saveToPreferences fails on Simulator), the live
// Mihomo core proxy/routing/reconnect lifecycle is verified in parallel by
// mobile/ios/MihomoBridge/lifecycle_e2e_test.go against the exact same real
// SUBSCRIPTION_URL and geodata.
//
// This Simulator E2E verifies the real iOS Flutter + Swift native application stack:
//   1. Baseline network check inside the Simulator
//   2. Real subscription fetch + parse via iOS native HttpChannelHandler (URLSession)
//   3. Expected AnyTLS node survival in Routes tab
//   4. Native iOS VpnChannelHandler & SharedPaths container (getFilesDir, writeConfig,
//      getSystemInfo, stopVpn)
//   5. Full Settings UI lifecycle (Runtime Profile, DNS Interception Mode, DNS Strategy,
//      iOS-specific hiding of Android App Routing, Logs EventChannel, About native stats)
//   6. Graceful non-crashing startVpn handling on Simulator + subscription persistence
//
// Required: --dart-define=SUBSCRIPTION_URL=<url>

import 'dart:convert';
import 'dart:io' show File;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:http/http.dart' as http;
import 'package:clashforge_mobile/config/vpn_manager.dart';
import 'package:clashforge_mobile/main.dart';
import 'settings_about_navigation.dart';

const _subUrl = String.fromEnvironment('SUBSCRIPTION_URL');
const _expectedNode =
    String.fromEnvironment('E2E_EXPECTED_NODE', defaultValue: 'Tokyo-AnyTLS');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'iOS Simulator E2E: subscription import → native channels → Settings lifecycle',
    (tester) async {
      expect(_subUrl, isNotEmpty,
          reason: 'Real subscription iOS Simulator E2E requires SUBSCRIPTION_URL');

      tester.binding.platformDispatcher.semanticsEnabledTestValue = false;

      await tester.pumpWidget(const ClashForgeApp());
      await tester.pumpAndSettle();

      // ── Step 1: Baseline network check inside Simulator ──────────────
      _log('Step 1: probing direct baseline IP in iOS Simulator');
      final baselineIp = await _probeIp();
      expect(baselineIp, isNotEmpty,
          reason: 'iOS Simulator must have direct network access');
      _log('Step 1 ✓ Simulator baseline IP detected');

      // ── Step 2: Real subscription import (uses iOS URLSession channel) ─
      _log('Step 2: importing real subscription via Subscriptions tab');
      await tester.tap(find.text('Subscriptions'));
      await tester.pumpAndSettle();

      await tester.enterText(
          find.byKey(const Key('subscription_url_field')), _subUrl);
      await tester.pumpAndSettle();
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pumpAndSettle();

      final importBtn = find.byKey(const Key('subscription_import_button'));
      expect(importBtn, findsOneWidget);
      await tester.ensureVisible(importBtn);
      await tester.tap(importBtn);
      await tester.pump();

      await _waitUntil(
        tester,
        () =>
            find.byKey(const Key('save_nickname')).evaluate().isNotEmpty ||
            find
                .byKey(const Key('subscription_import_result_banner'))
                .evaluate()
                .isNotEmpty,
        timeout: const Duration(seconds: 75),
        label: 'iOS subscription fetch',
      );

      final saveNickname = find.byKey(const Key('save_nickname'));
      if (saveNickname.evaluate().isEmpty) {
        fail(
            '[iOS E2E] Subscription fetch failed before nickname dialog. Screen: ${_visibleTexts(tester)}');
      }

      await tester.tap(saveNickname);
      await tester.pump();

      await _waitUntil(
        tester,
        () =>
            _hasText(tester, 'SAVED SUBSCRIPTIONS') ||
            _hasText(tester, '已保存') ||
            find
                .byKey(const Key('subscription_import_result_banner'))
                .evaluate()
                .isNotEmpty,
        timeout: const Duration(seconds: 60),
        label: 'iOS import result',
      );

      if (_hasAnyTextCI(tester, const ['error', 'failed', '错误', '失败'])) {
        fail('[iOS E2E] Import failed. Screen: ${_visibleTexts(tester)}');
      }

      // Dismiss post-import DNS mode modal (select Fake-IP)
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      final dnsCardFinder = find.byKey(const Key('dns_mode_card_fake_ip'));
      if (dnsCardFinder.evaluate().isNotEmpty) {
        await tester.tap(dnsCardFinder);
        await tester.pumpAndSettle();
      }
      _log('Step 2 ✓ Real subscription imported on iOS Simulator');

      // ── Step 3: Verify expected AnyTLS node in Routes tab ────────────
      _log('Step 3: verifying Routes tab contains $_expectedNode');
      await tester.tap(find.text('Routes'));
      await tester.pumpAndSettle();
      expect(find.text('No nodes yet').evaluate().isEmpty, isTrue,
          reason: 'Routes list must be non-empty after import');
      expect(find.text(_expectedNode), findsWidgets,
          reason: 'Expected AnyTLS node must survive iOS subscription import');
      _log('Step 3 ✓ $_expectedNode verified in Routes');

      // ── Step 4: Native iOS VpnChannelHandler & SharedPaths checks ────
      _log('Step 4: verifying native iOS VpnChannelHandler MethodChannels');
      final filesDir = await VpnManager.getFilesDir();
      expect(filesDir, isNotEmpty);
      expect(filesDir.startsWith('error:'), isFalse,
          reason: 'getFilesDir must succeed on iOS: $filesDir');

      const sampleYaml =
          'mode: rule\ndns:\n  enable: true\n  enhanced-mode: fake-ip\n# ios-e2e-marker\n';
      final writeRes = await VpnManager.writeConfig(sampleYaml);
      expect(writeRes, equals('written'),
          reason: 'VpnManager.writeConfig must persist config.yaml');
      final persisted = await File('$filesDir/config.yaml').readAsString();
      expect(persisted, contains('# ios-e2e-marker'),
          reason: 'Written config.yaml must exist in iOS SharedPaths container');

      final sysInfo = await VpnManager.getSystemInfo();
      expect(sysInfo['error'], isNull,
          reason: 'getSystemInfo must not return error');
      expect((sysInfo['app_version'] ?? '').toString(), isNotEmpty,
          reason: 'iOS getSystemInfo must report CFBundleShortVersionString');
      expect(sysInfo['device_abi'], equals('arm64'));
      expect(((sysInfo['memory_available_mb'] as num?) ?? 0) > 0, isTrue,
          reason: 'iOS getSystemInfo must report physicalMemory > 0');

      final stopRes = await VpnManager.stopVpn();
      expect(stopRes, equals('stopped'),
          reason: 'stopVpn must complete cleanly on iOS Simulator');
      _log('Step 4 ✓ Native iOS MethodChannels verified');

      // ── Step 5: Full Settings UI lifecycle on iOS Simulator ──────────
      _log('Step 5: exercising iOS Settings screens and native bridges');
      await tester.tap(find.text('Settings'));
      await tester.pumpAndSettle();

      // Per-app routing is Android-only and must stay hidden on iOS.
      expect(find.text('App Routing'), findsNothing,
          reason: 'App Routing must not be displayed on iOS');

      // 5a Runtime Profile switching (Balanced → Battery Saver → Performance → Balanced)
      await _tapSettingsTile(tester, 'Runtime Profile');
      await _tapVisibleText(tester, 'Battery Saver');
      await _waitUntil(
        tester,
        () => find.text('Current: Battery Saver').evaluate().isNotEmpty,
        timeout: const Duration(seconds: 10),
        label: 'iOS Battery Saver profile',
      );
      await _tapSettingsTile(tester, 'Runtime Profile');
      await _tapVisibleText(tester, 'Performance');
      await _waitUntil(
        tester,
        () => find.text('Current: Performance').evaluate().isNotEmpty,
        timeout: const Duration(seconds: 10),
        label: 'iOS Performance profile',
      );
      await _tapSettingsTile(tester, 'Runtime Profile');
      await _tapVisibleText(tester, 'Balanced');
      await _waitUntil(
        tester,
        () => find.text('Current: Balanced').evaluate().isNotEmpty,
        timeout: const Duration(seconds: 10),
        label: 'iOS Balanced profile',
      );

      // 5b DNS Interception Mode switching (Fake-IP → Redir-Host → Fake-IP)
      await _tapSettingsTile(tester, 'DNS Interception Mode');
      await _tapVisibleText(tester, 'Redir-Host');
      await _waitUntil(
        tester,
        () => find.text('Current: redir-host').evaluate().isNotEmpty,
        timeout: const Duration(seconds: 10),
        label: 'iOS Redir-Host DNS mode',
      );
      await _tapSettingsTile(tester, 'DNS Interception Mode');
      await _tapVisibleText(tester, 'Fake-IP');
      await _waitUntil(
        tester,
        () => find.text('Current: fake-ip').evaluate().isNotEmpty,
        timeout: const Duration(seconds: 10),
        label: 'iOS Fake-IP DNS mode',
      );

      // 5c Logs screen (verifies native iOS LogEventBridge EventChannel attaches cleanly)
      await _tapSettingsTile(tester, 'Logs');
      await _waitUntil(
        tester,
        () => find.text('Logs').evaluate().isNotEmpty,
        timeout: const Duration(seconds: 10),
        label: 'iOS Logs screen',
      );
      await tester.tap(find.byIcon(Icons.arrow_back));
      await tester.pumpAndSettle();

      // 5d About screen (verifies native iOS getSystemInfo UI rendering)
      await openSettingsAbout(tester);
      await Future<void>.delayed(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(find.text('Nodes loaded'), findsOneWidget);
      await tester.tap(find.byIcon(Icons.arrow_back));
      await tester.pumpAndSettle();
      _log('Step 5 ✓ Settings, Logs, and About verified on iOS Simulator');

      // ── Step 6: Graceful Home toggle + Subscription persistence ──────
      _log('Step 6: verifying Home VPN toggle graceful behavior & persistence');
      await tester.tap(find.text('Home'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('vpn_toggle')), findsOneWidget);
      await tester.tap(find.byKey(const Key('vpn_toggle')));
      await tester.pump(const Duration(seconds: 3));
      // On Simulator, NEPacketTunnelProvider cannot create a kernel utun; app
      // must handle this cleanly without crashing.
      expect(find.byKey(const Key('vpn_toggle')), findsOneWidget);

      await tester.tap(find.text('Subscriptions'));
      await tester.pumpAndSettle();
      if (find.text('我的订阅').evaluate().isNotEmpty) {
        await tester.tap(find.text('我的订阅'));
        await tester.pumpAndSettle();
      }
      expect(find.byKey(const ValueKey('panel_my_subscriptions')), findsOneWidget,
          reason: 'My Subscriptions panel must open on iOS');
      expect(find.text('Active'), findsWidgets,
          reason: 'Imported subscription must remain Active on iOS');

      _drainPendingFlutterExceptions(tester);
      _log('=== iOS SIMULATOR E2E COMPLETE ✓ ===');
    },
    timeout: const Timeout(Duration(minutes: 6)),
    semanticsEnabled: false,
  );
}

void _log(String msg) => debugPrint('[iOS E2E] $msg');

Future<String> _probeIp() async {
  for (final endpoint in [
    'https://api.ipify.org?format=json',
    'https://api4.ipify.org?format=json',
    'https://httpbin.org/ip',
  ]) {
    try {
      final resp = await http
          .get(Uri.parse(endpoint))
          .timeout(const Duration(seconds: 15));
      if (resp.statusCode == 200) {
        final body = jsonDecode(resp.body) as Map<String, dynamic>;
        final ip = (body['ip'] ?? body['origin']) as String?;
        if (ip != null && ip.isNotEmpty) return ip.split(',').first.trim();
      }
    } catch (e) {
      _log('Probe $endpoint failed: $e');
    }
  }
  return '';
}

Future<void> _tapSettingsTile(WidgetTester tester, String title) async {
  final finder = find.text(title);
  expect(finder, findsOneWidget, reason: 'Settings tile "$title" must exist');
  final row = find.ancestor(of: finder, matching: find.byType(InkWell)).first;
  await tester.ensureVisible(row);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> _tapVisibleText(WidgetTester tester, String text) async {
  await _waitUntil(
    tester,
    () => find.text(text).evaluate().isNotEmpty,
    timeout: const Duration(seconds: 15),
    label: 'modal option "$text"',
  );
  final finder = find.text(text).last;
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

String _visibleTexts(WidgetTester tester) => tester.allWidgets
    .whereType<Text>()
    .map((t) => t.data ?? '')
    .where((s) => s.isNotEmpty)
    .take(30)
    .map((s) => '"$s"')
    .join(', ');

bool _hasText(WidgetTester tester, String substring) => tester.allWidgets
    .whereType<Text>()
    .any((t) => (t.data ?? '').contains(substring));

bool _hasAnyTextCI(WidgetTester tester, List<String> keywords) =>
    tester.allWidgets
        .whereType<Text>()
        .map((t) => (t.data ?? '').toLowerCase())
        .any((text) => keywords.any((k) => text.contains(k.toLowerCase())));

Future<void> _waitUntil(
  WidgetTester tester,
  bool Function() condition, {
  required Duration timeout,
  required String label,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      _log('Timeout $label — visible texts: ${_visibleTexts(tester)}');
      throw Exception(
          '[iOS E2E] Timed out waiting for: $label (${timeout.inSeconds}s)');
    }
    await tester.pump(const Duration(milliseconds: 500));
  }
}

void _drainPendingFlutterExceptions(WidgetTester tester) {
  while (true) {
    final error = tester.takeException();
    if (error == null) return;
    final message = error.toString();
    if (message.contains('SemanticsHandle was active')) {
      _log('[WARN] Suppressed known semantics teardown false-positive');
      continue;
    }
    fail('[iOS E2E] Unexpected Flutter exception: $message');
  }
}

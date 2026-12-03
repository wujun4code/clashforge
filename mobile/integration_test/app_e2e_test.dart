// E2E Integration Test — ClashForge Mobile
//
// Mirrors the OpenWrt E2E 3-round pattern:
//   Round 1  — Baseline IP (no VPN)
//   Import subscription → select first node → connect VPN
//   Round 2  — IP probe through VPN (must differ from baseline)
//   Disconnect VPN
//   Round 3  — IP probe restored (must match baseline)
//
// Required: --dart-define=SUBSCRIPTION_URL=<url>
// CI: a background adb loop (uiautomator dump + tap) auto-dismisses the VPN consent dialog.

import 'dart:convert';
import 'dart:io' show File, HttpClient;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:http/http.dart' as http;
import 'package:clashforge_mobile/config/vpn_manager.dart';
import 'package:clashforge_mobile/main.dart';
import 'proxy_route_contract.dart';
import 'native_reconnect_contract.dart';
import 'settings_about_navigation.dart';

const _subUrl = String.fromEnvironment('SUBSCRIPTION_URL');
const _expectedNode =
    String.fromEnvironment('E2E_EXPECTED_NODE', defaultValue: 'Tokyo-AnyTLS');
const _requireExternalTunProbe =
    bool.fromEnvironment('E2E_REQUIRE_EXTERNAL_TUN_PROBE');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'E2E: subscription import → VPN on (Round 2 probe) → VPN off (Round 3 restore)',
    (tester) async {
      expect(_subUrl, isNotEmpty,
          reason: 'Real subscription E2E requires SUBSCRIPTION_URL');

      // Keep semantics disabled for the whole integration test run.
      // This avoids sporadic platform-driven semantics toggles that can leave
      // an outstanding SemanticsHandle at end-of-test on emulator runners.
      tester.binding.platformDispatcher.semanticsEnabledTestValue = false;

      await tester.pumpWidget(const ClashForgeApp());
      await tester.pumpAndSettle();

      // ── Round 1: Baseline IP (no VPN) ──────────────────────────────
      _log('Round 1: probing baseline IP (no VPN)');
      final baselineIp = await _probeIp();
      expect(baselineIp, isNotEmpty,
          reason: 'Emulator must have network access before VPN');
      _log('Round 1 baseline: $baselineIp');
      await _resetExternalTunProbeResultIfNeeded();

      // ── Step 1: Import subscription ─────────────────────────────────
      _log('Navigating to Subscriptions tab');
      await tester.tap(find.text('Subscriptions'));
      await tester.pumpAndSettle();

      _log('Entering subscription URL');
      await tester.enterText(
          find.byKey(const Key('subscription_url_field')), _subUrl);
      await tester.pumpAndSettle();

      // Unfocus URL field so soft keyboard does not obstruct the import button.
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pumpAndSettle();

      _log('Tapping Import');
      final importBtn = find.byKey(const Key('subscription_import_button'));
      expect(importBtn, findsOneWidget);
      await tester.ensureVisible(importBtn);
      await tester.tap(importBtn);
      await tester.pump();

      _log('Waiting for import flow to start…');
      final importStarted = await _waitUntilQuiet(
        tester,
        () =>
            !_isButtonEnabled<FilledButton>(tester, importBtn) ||
            find.byKey(const Key('save_nickname')).evaluate().isNotEmpty ||
            find
                .byKey(const Key('subscription_import_result_banner'))
                .evaluate()
                .isNotEmpty,
        timeout: const Duration(seconds: 12),
      );
      if (!importStarted) {
        _log('Import did not start on first tap, retrying via tapAt center');
        await tester.tapAt(tester.getCenter(importBtn));
        await tester.pump();
      }

      // Wait for fetch + parse + dialog/result (real network; native+fallback can hit ~30s)
      _log('Waiting for subscription fetch…');
      await _waitUntil(
        tester,
        () =>
            find.byKey(const Key('save_nickname')).evaluate().isNotEmpty ||
            find
                .byKey(const Key('subscription_import_result_banner'))
                .evaluate()
                .isNotEmpty,
        timeout: const Duration(seconds: 75),
        label: 'subscription fetch',
      );

      final saveNickname = find.byKey(const Key('save_nickname'));
      final importBanner =
          find.byKey(const Key('subscription_import_result_banner'));
      if (saveNickname.evaluate().isEmpty &&
          importBanner.evaluate().isNotEmpty) {
        fail(
            '[E2E] Subscription fetch failed before nickname dialog. Screen: ${_visibleTexts(tester)}');
      }

      // Dismiss nickname dialog.
      // - autofocus: false in the dialog prevents the soft keyboard from opening
      //   (keyboard would push Save off-screen on the emulator).
      // - Do NOT pumpAndSettle() before tap: the dialog's CircularProgressIndicator
      //   spins forever while _loading=true, causing pumpAndSettle to hang 9 min.
      // - _waitUntil already pumped every 500ms until 'Save' appeared, so the
      //   dialog open animation has long since completed.
      _log('Saving subscription nickname');
      await tester.tap(saveNickname);
      // One pump (not pumpAndSettle) to process the tap gesture and run the
      // microtask that resumes _import() after showDialog resolves. The spinner
      // (_loading=true) would cause pumpAndSettle to hang indefinitely, but a
      // single pump is safe — it just renders one frame.
      await tester.pump();

      // Wait for import to complete. Three signals, any one is enough:
      //   1. '已保存' — subscription list header, set by parent setState in
      //      _onNodesImported. Appears even if child setState is delayed.
      //   2. 'Imported'/'nodes' — success banner text from child setState.
      //   3. 'Error:' — error banner; fail fast with the actual message.
      // Uses _hasText (allWidgets, no skipOffstage) instead of find.textContaining
      // because the banner widget can be briefly off-stage while the dialog close
      // animation plays, causing find.textContaining(skipOffstage:true) to miss it.
      await _waitUntil(
        tester,
        () =>
            _hasText(tester, '已保存') ||
            find
                .byKey(const Key('subscription_import_result_banner'))
                .evaluate()
                .isNotEmpty,
        timeout: const Duration(seconds: 60),
        label: 'import result',
      );

      _log('Screen after import: ${_visibleTexts(tester)}');

      if (_hasAnyTextCI(tester, const ['error', 'failed', '错误', '失败'])) {
        fail('[E2E] Import failed. Screen: ${_visibleTexts(tester)}');
      }
      _log('Subscription imported successfully');

      // Dismiss DNS-mode selection modal if it appeared after import.
      // _showDnsModeAfterImport() schedules showModalBottomSheet via
      // addPostFrameCallback, so it fires on the NEXT pump after the import
      // result is detected. Two pumps: one to fire the callback, one to let
      // the slide-in animation reach a tappable state.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      final dnsCardFinder = find.byKey(const Key('dns_mode_card_fake_ip'));
      if (dnsCardFinder.evaluate().isNotEmpty) {
        _log('Dismissing DNS mode modal (selecting Fake-IP)');
        await tester.tap(dnsCardFinder);
        await tester.pumpAndSettle();
      } else {
        _log('DNS mode modal not detected — continuing');
      }

      // ── Step 2: Verify nodes in Proxies tab ─────────────────────────
      _log('Checking Proxies tab');
      await tester.tap(find.text('Routes'));
      await tester.pumpAndSettle();
      expect(
        find.text('No nodes yet').evaluate().isEmpty,
        isTrue,
        reason: 'Proxy list must be non-empty after import',
      );
      expect(find.text(_expectedNode), findsWidgets,
          reason: 'The real v11 node must survive subscription import');

      // ── Step 3: Connect VPN ─────────────────────────────────────────
      _log('Navigating to Home tab');
      await tester.tap(find.text('Home'));
      await tester.pumpAndSettle();

      _log('Tapping VPN toggle (connect)');
      await tester.tap(find.byKey(const Key('vpn_toggle')));
      await tester.pump();

      _log('Waiting for VPN to connect…');
      await _waitUntil(
        tester,
        () =>
            find.text('Connected').evaluate().isNotEmpty ||
            find.textContaining('Error:').evaluate().isNotEmpty ||
            find
                .text('Grant network permission, then tap again')
                .evaluate()
                .isNotEmpty,
        timeout: const Duration(seconds: 30),
        label: 'VPN connect',
      );

      // VPN consent dialog appeared — the background CI adb loop (uiautomator dump + tap)
      // will dismiss it within a few seconds; onActivityResult then starts the VPN service.
      // Wait for the clicker, then tap the toggle again so Flutter gets 'started' → Connected.
      if (find
          .text('Grant network permission, then tap again')
          .evaluate()
          .isNotEmpty) {
        _log(
            '[E2E] VPN consent dialog detected — waiting 15 s for CI clicker to dismiss it…');
        await Future<void>.delayed(const Duration(seconds: 15));
        await tester.pumpAndSettle();

        _log('[E2E] Tapping VPN toggle again after permission grant');
        await tester.tap(find.byKey(const Key('vpn_toggle')));
        await tester.pump();

        await _waitUntil(
          tester,
          () =>
              find.text('Connected').evaluate().isNotEmpty ||
              find.textContaining('Error:').evaluate().isNotEmpty,
          timeout: const Duration(seconds: 30),
          label: 'VPN connect (after permission grant)',
        );
      }

      if (find.textContaining('Error:').evaluate().isNotEmpty) {
        fail(
            '[E2E] VPN connect error: ${_widgetText(find.textContaining("Error:"))}');
      }

      expect(find.text('Connected'), findsOneWidget,
          reason: 'VPN must report Connected');
      _log('VPN connected (UI)');

      // Give mihomo time to fully start and establish proxy connections
      _log('Waiting 15 s for mihomo to establish connections…');
      await Future<void>.delayed(const Duration(seconds: 15));
      await tester.pumpAndSettle();

      // ── Step 4: Verify VPN + mihomo running (About screen) ──────────
      _log('Checking About screen for runtime status');
      await tester.tap(find.text('Settings'));
      await tester.pumpAndSettle();
      await openSettingsAbout(tester);
      await Future<void>.delayed(const Duration(seconds: 2));
      await tester.pumpAndSettle();

      // VPN row
      expect(
        find.textContaining('Running').evaluate().isNotEmpty,
        isTrue,
        reason: 'About screen must show at least one Running service',
      );

      // Mihomo specifically — text is "Running (PID …)"
      final mihomoRunning =
          find.textContaining('Running (PID').evaluate().isNotEmpty;
      if (!mihomoRunning) {
        fail(
            '[E2E] mihomo is not running — binary may be incompatible with emulator ABI');
      }
      _log('VPN service: running. Mihomo: running');

      // Establish the actual selected AnyTLS chain before transport probes;
      // a running process alone does not prove the imported outbound is used.
      await _assertExpectedProxyRoute();
      final coreVersion = await http
          .get(Uri.parse('http://127.0.0.1:9090/version'))
          .timeout(const Duration(seconds: 5));
      expect(coreVersion.statusCode, 200,
          reason: 'Live core version must be readable');
      final version = jsonDecode(coreVersion.body) as Map<String, dynamic>;
      _log('Live core version: ${version['version']}');

      // ── Round 2: IP probe through VPN ───────────────────────────────
      // MUST use mihomo HTTP proxy (127.0.0.1:7890), NOT a direct HTTP request.
      // Reason: the ClashForge app process is excluded from VPN routing via
      // addDisallowedApplication(packageName) to prevent the TUN→mihomo→TUN
      // loopback.  Any direct HTTP request from this test process bypasses the
      // VPN TUN and returns the baseline (Azure runner) IP — not the proxy IP.
      // Loopback (127.0.0.1) also bypasses Android VPN routing, so mihomo port
      // 7890 is reachable directly; mihomo then forwards through the proxy node.
      _log(
          'Round 2: probing IP via mihomo HTTP proxy 127.0.0.1:7890 (up to 5 attempts)…');
      String vpnIp = '';
      for (var attempt = 1; attempt <= 5; attempt++) {
        vpnIp = await _probeIpViaHttpProxy('127.0.0.1', 7890);
        if (vpnIp.isNotEmpty) break;
        _log('Round 2 attempt $attempt — empty, waiting 6 s…');
        await Future<void>.delayed(const Duration(seconds: 6));
        await tester.pumpAndSettle();
      }
      _log('Round 2 VPN IP: $vpnIp');
      expect(vpnIp, isNotEmpty,
          reason: 'Network must be reachable through VPN');
      expect(
        vpnIp,
        isNot(equals(baselineIp)),
        reason:
            'Exit IP must differ from baseline — traffic must route through proxy',
      );
      _log('[PASS] PR-01 Exit IP changed — $baselineIp → $vpnIp');

      // Ingress and exit IPs need not match (NAT/multi-hop). Require the
      // imported AnyTLS node and selected chain, not a Tor replacement or a
      // warning-only server-field query (/proxies does not expose server).
      await _assertExpectedProxyRoute();

      // ── PR-02: Target website connectivity via mihomo HTTP proxy ─────────
      // All probes route through 127.0.0.1:7890 (mihomo HTTP proxy) so they
      // work even when TUN fails (packages.xml permission denied on real devices).
      // Mirrors OpenWrt probe.sh PR-02 target list.
      _log(
          '[E2E] PR-02: connectivity probes via mihomo HTTP proxy 127.0.0.1:7890…');
      final pr02Targets = {
        'taobao': 'https://www.taobao.com',
        'music163': 'https://music.163.com',
        'github': 'https://github.com',
        'google': 'https://www.google.com',
      };
      final conn = await _probeConnectivity(pr02Targets);
      var pr02Ok = 0;
      for (final e in conn.entries) {
        final ok = e.value >= 200 && e.value < 400;
        if (ok) pr02Ok++;
        _log('[${ok ? "PASS" : "FAIL"}] PR-02 ${e.key} — HTTP ${e.value}');
      }
      _log('[E2E] PR-02: $pr02Ok/${pr02Targets.length} targets accessible');

      final googleCode = conn['google'] ?? 0;
      expect(
        googleCode >= 200 && googleCode < 400,
        isTrue,
        reason:
            '[E2E] PR-02 FAIL: google.com not reachable via VPN proxy (HTTP $googleCode) — proxy node may be down or routing is broken',
      );

      await _waitForExternalTunProbeIfRequired(baselineIp);
      _milestone('round2_tun_ok');

      // ── Step 4.5: Full-lifecycle Settings checks while VPN is connected ───
      // Back from About → Settings
      await tester.tap(find.byIcon(Icons.arrow_back));
      await tester.pumpAndSettle();

      // 4.5a Native logs & Logs UI
      _log('Step 4.5a: verifying native log history & Logs screen');
      final nativeLogs = await VpnManager.readNativeLogs();
      expect(nativeLogs.trim(), isNotEmpty,
          reason: 'Running VPN + Mihomo must populate native log history');
      await _tapSettingsTile(tester, 'Logs');
      await _waitUntil(
        tester,
        () =>
            find.text('Logs').evaluate().isNotEmpty &&
            find.text('No logs yet').evaluate().isEmpty,
        timeout: const Duration(seconds: 15),
        label: 'Logs screen populated',
      );
      await tester.tap(find.byIcon(Icons.arrow_back));
      await tester.pumpAndSettle();
      _log('[PASS] Step 4.5a Logs screen & native log history verified');
      _milestone('step4_5a_logs_ok');

      final filesDir = await VpnManager.getFilesDir();

      // 4.5b Runtime Profile live switch (Balanced → Battery Saver → Balanced)
      _log('Step 4.5b: switching Runtime Profile → Battery Saver (live restart)');
      var pidBefore = await _currentMihomoPid();
      await _tapSettingsTile(tester, 'Runtime Profile');
      await _tapVisibleText(tester, 'Battery Saver');
      await _waitUntil(
        tester,
        () => find.text('Current: Battery Saver').evaluate().isNotEmpty,
        timeout: const Duration(seconds: 15),
        label: 'Battery Saver subtitle',
      );
      await _waitForLiveRestart(
        tester,
        previousPid: pidBefore,
        filesDir: filesDir,
        expectedConfigSubstring: 'tcp-concurrent: false',
        baselineIp: baselineIp,
        label: 'Battery Saver profile',
      );
      _milestone('step4_5b_battery_ok');

      _log('Step 4.5b: switching Runtime Profile → Balanced (live restart)');
      pidBefore = await _currentMihomoPid();
      await _tapSettingsTile(tester, 'Runtime Profile');
      await _tapVisibleText(tester, 'Balanced');
      await _waitUntil(
        tester,
        () => find.text('Current: Balanced').evaluate().isNotEmpty,
        timeout: const Duration(seconds: 15),
        label: 'Balanced subtitle',
      );
      await _waitForLiveRestart(
        tester,
        previousPid: pidBefore,
        filesDir: filesDir,
        expectedConfigSubstring: 'tcp-concurrent: true',
        baselineIp: baselineIp,
        label: 'Balanced profile',
      );
      _log('[PASS] Step 4.5b Runtime Profile live switch verified');
      _milestone('step4_5b_balanced_ok');

      // 4.5c DNS Interception Mode live switch (Fake-IP → Redir-Host → Fake-IP)
      _log('Step 4.5c: switching DNS Mode → Redir-Host (live restart)');
      pidBefore = await _currentMihomoPid();
      await _tapSettingsTile(tester, 'DNS Interception Mode');
      await _tapVisibleText(tester, 'Redir-Host');
      await _waitUntil(
        tester,
        () => find.text('Current: redir-host').evaluate().isNotEmpty,
        timeout: const Duration(seconds: 15),
        label: 'Redir-Host subtitle',
      );
      await _waitForLiveRestart(
        tester,
        previousPid: pidBefore,
        filesDir: filesDir,
        expectedConfigSubstring: 'enhanced-mode: redir-host',
        baselineIp: baselineIp,
        label: 'Redir-Host DNS mode',
      );
      _milestone('step4_5c_redir_host_ok');

      _log('Step 4.5c: switching DNS Mode → Fake-IP (live restart)');
      pidBefore = await _currentMihomoPid();
      await _tapSettingsTile(tester, 'DNS Interception Mode');
      await _tapVisibleText(tester, 'Fake-IP');
      await _waitUntil(
        tester,
        () => find.text('Current: fake-ip').evaluate().isNotEmpty,
        timeout: const Duration(seconds: 15),
        label: 'Fake-IP subtitle',
      );
      await _waitForLiveRestart(
        tester,
        previousPid: pidBefore,
        filesDir: filesDir,
        expectedConfigSubstring: 'enhanced-mode: fake-ip',
        baselineIp: baselineIp,
        label: 'Fake-IP DNS mode',
      );
      _log('[PASS] Step 4.5c DNS Interception Mode live switch verified');
      _milestone('step4_5c_fake_ip_ok');

      // ── Step 5: Disconnect VPN ──────────────────────────────────────
      _log('Navigating back to Home');
      await tester.tap(find.text('Home'));
      await tester.pumpAndSettle();

      _log('Tapping VPN toggle (disconnect)');
      await tester.tap(find.byKey(const Key('vpn_toggle')));
      await tester.pump();

      _log('Waiting for VPN to disconnect…');
      await _waitUntil(
        tester,
        () => find.text('Tap to connect').evaluate().isNotEmpty,
        timeout: const Duration(seconds: 20),
        label: 'VPN disconnect',
      );
      expect(find.text('Tap to connect'), findsOneWidget,
          reason: 'VPN must be off');
      _log('VPN disconnected (UI)');

      // Allow kernel to release the TUN fd and clear routes
      await Future<void>.delayed(const Duration(seconds: 5));

      // ── Round 3: IP probe — must restore to baseline ─────────────────
      _log('Round 3: probing IP after VPN off…');
      final restoredIp = await _probeIp();
      _log('Round 3 restored IP: $restoredIp');
      expect(
        restoredIp,
        equals(baselineIp),
        reason: 'Exit IP must return to baseline after VPN is stopped',
      );
      _log('Round 3 ✓ IP restored ($restoredIp == $baselineIp)');

      // Real Android service regression, after all three original IP rounds.
      // Keep the imported AnyTLS configuration and already-granted permission;
      // use the real VpnManager MethodChannel, not the UI's busy-operation guard.
      _log('Native rapid cancel/reconnect: dispatching START then STOP');
      await assertNativeRapidReconnect(
        start: VpnManager.startVpn,
        stop: VpnManager.stopVpn,
        systemInfo: VpnManager.getSystemInfo,
        assertCoreReady: () async {
          final response = await http
              .get(Uri.parse('http://127.0.0.1:9090/version'))
              .timeout(const Duration(seconds: 5));
          expect(response.statusCode, 200,
              reason: 'Replacement core API must be ready now');
          final data = jsonDecode(response.body) as Map<String, dynamic>;
          expect(data['version'], isNotEmpty,
              reason: 'Replacement must expose a live core version');
          await _assertExpectedProxyRoute();
        },
      );
      _log('[PASS] Native rapid cancel/reconnect completed and service is off');
      _milestone('round3_and_rapid_reconnect_ok');

      // ── Step 6: Per-App Routing & Subscription persistence ──────────
      _log('Step 6: verifying Per-App Routing & subscription persistence');
      final installedApps = await VpnManager.listInstalledApps();
      expect(installedApps, isNotEmpty,
          reason: 'Android listInstalledApps must return installed apps');
      _milestone('step6a_list_apps_ok');

      await tester.tap(find.text('Settings'));
      await tester.pumpAndSettle();
      await _tapSettingsTile(tester, 'App Routing');
      await _waitUntil(
        tester,
        () => find.text('Bypass Selected Apps').evaluate().isNotEmpty,
        timeout: const Duration(seconds: 15),
        label: 'App Routing sheet',
      );
      await tester.tap(find.text('Bypass Selected Apps'));
      await tester.pump();
      await _waitUntil(
        tester,
        () => find.byType(CheckboxListTile).evaluate().isNotEmpty,
        timeout: const Duration(seconds: 20),
        label: 'installed app checkboxes',
      );
      await tester.tap(find.byType(CheckboxListTile).first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save'));
      await tester.pump();
      await _waitUntil(
        tester,
        () =>
            find.byType(AppRoutingSheet).evaluate().isEmpty &&
            find.text('1 selected apps bypass VPN').evaluate().isNotEmpty,
        timeout: const Duration(seconds: 15),
        label: 'bypass routing saved',
      );
      await tester.pumpAndSettle();
      _milestone('step6a_bypass_saved');

      // Reset App Routing back to All Apps cleanly
      await _tapSettingsTile(tester, 'App Routing');
      await _waitUntil(
        tester,
        () => find.text('All Apps').evaluate().isNotEmpty,
        timeout: const Duration(seconds: 15),
        label: 'App Routing sheet reopen',
      );
      await tester.tap(find.text('All Apps'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save'));
      await tester.pump();
      await _waitUntil(
        tester,
        () =>
            find.byType(AppRoutingSheet).evaluate().isEmpty &&
            find.text('All apps use VPN').evaluate().isNotEmpty,
        timeout: const Duration(seconds: 15),
        label: 'all apps routing restored',
      );
      await tester.pumpAndSettle();
      _log('[PASS] Step 6a Per-App Routing save/restore verified');
      _milestone('step6a_app_routing_ok');

      await tester.tap(find.text('Subscriptions'));
      await tester.pumpAndSettle();
      if (find.text('我的订阅').evaluate().isNotEmpty) {
        await tester.tap(find.text('我的订阅'));
        await tester.pumpAndSettle();
      }
      expect(find.byKey(const ValueKey('panel_my_subscriptions')), findsOneWidget,
          reason: 'My Subscriptions panel must open');
      expect(find.text('Active'), findsWidgets,
          reason: 'Imported subscription must remain Active after full lifecycle');
      _log('[PASS] Step 6b Subscription persistence verified');
      _milestone('step6b_complete');

      _log('=== E2E COMPLETE ✓ ===');
      await tester.pump(const Duration(milliseconds: 200));
      _drainPendingFlutterExceptions(tester);
    },
    timeout: const Timeout(Duration(minutes: 9)),
    semanticsEnabled: false,
  );
}

// ── Helpers ──────────────────────────────────────────────────────────────────

void _log(String msg) => debugPrint('[E2E] $msg');

void _milestone(String id) => debugPrint('[E2E_MILESTONE] $id');

String _widgetText(Finder f) {
  try {
    final w = f.evaluate().first.widget;
    if (w is Text) return w.data ?? '';
  } catch (_) {}
  return '(unknown)';
}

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

// Probes the public IP by routing through mihomo's HTTP proxy via HTTP CONNECT.
// Android VPN with route 0.0.0.0/0 does NOT send loopback traffic through TUN,
// so 127.0.0.1:7890 reaches mihomo directly even when the VPN TUN is broken.
// mihomo must forward through the imported subscription's real proxy node.
Future<String> _probeIpViaHttpProxy(String proxyHost, int proxyPort) async {
  for (final endpoint in [
    'https://api.ipify.org?format=json',
    'https://api4.ipify.org?format=json',
    'https://httpbin.org/ip',
  ]) {
    try {
      final httpClient = HttpClient()
        ..findProxy = (uri) => 'PROXY $proxyHost:$proxyPort';
      try {
        final uri = Uri.parse(endpoint);
        final request =
            await httpClient.getUrl(uri).timeout(const Duration(seconds: 15));
        final response =
            await request.close().timeout(const Duration(seconds: 15));
        if (response.statusCode == 200) {
          final body = await response.transform(utf8.decoder).join();
          final json = jsonDecode(body) as Map<String, dynamic>;
          final ip = (json['ip'] ?? json['origin']) as String?;
          if (ip != null && ip.isNotEmpty) return ip.split(',').first.trim();
        }
      } finally {
        httpClient.close();
      }
    } catch (e) {
      _log('Proxy probe $endpoint via $proxyHost:$proxyPort failed: $e');
    }
  }
  return '';
}

String _visibleTexts(WidgetTester tester) => tester.allWidgets
    .whereType<Text>()
    .map((t) => t.data ?? '')
    .where((s) => s.isNotEmpty)
    .take(30)
    .map((s) => '"$s"')
    .join(', ');

// find.textContaining() uses skipOffstage:true by default, which misses widgets
// that are briefly off-stage during the dialog close animation (the banner is set
// in the underlying route while the dialog route is still animating out).
// This helper uses allWidgets (no offstage filter) to match what _visibleTexts sees.
bool _hasText(WidgetTester tester, String substring) => tester.allWidgets
    .whereType<Text>()
    .any((t) => (t.data ?? '').contains(substring));

bool _hasAnyTextCI(WidgetTester tester, List<String> keywords) =>
    tester.allWidgets
        .whereType<Text>()
        .map((t) => (t.data ?? '').toLowerCase())
        .any((text) => keywords.any((k) => text.contains(k.toLowerCase())));

bool _isButtonEnabled<T extends ButtonStyleButton>(
    WidgetTester tester, Finder finder) {
  if (finder.evaluate().isEmpty) return false;
  try {
    return tester.widget<T>(finder).enabled;
  } catch (_) {
    return false;
  }
}

Future<bool> _waitUntilQuiet(
  WidgetTester tester,
  bool Function() condition, {
  required Duration timeout,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) return false;
    await tester.pump(const Duration(milliseconds: 500));
  }
  return true;
}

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
          '[E2E] Timed out waiting for: $label (${timeout.inSeconds}s)');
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
    fail('[E2E] Unexpected Flutter exception: $message');
  }
}

// ── PR-01b / PR-02 helpers ────────────────────────────────────────────────────

// Resolve the selected group chain in the live core. A non-empty registry by
// itself is not enough: DIRECT, a missing group or a cycle must fail.
Future<void> _assertExpectedProxyRoute() async {
  final resp = await http
      .get(Uri.parse('http://127.0.0.1:9090/proxies'))
      .timeout(const Duration(seconds: 5));
  expect(resp.statusCode, 200, reason: 'Live proxy registry must be readable');
  final data = jsonDecode(resp.body) as Map<String, dynamic>;
  assertExpectedAnyTlsRoute(data, _expectedNode);
  _log('[PASS] PR-01b Selected route reaches $_expectedNode / anytls');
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
  await tester.pump();
}

Future<int> _currentMihomoPid() async {
  final info = await VpnManager.getSystemInfo();
  final pid = info['mihomo_pid'];
  return pid is num ? pid.toInt() : -1;
}

Future<void> _waitForLiveRestart(
  WidgetTester tester, {
  required int previousPid,
  required String filesDir,
  required String expectedConfigSubstring,
  required String baselineIp,
  required String label,
}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 60));
  Object? lastError;
  while (DateTime.now().isBefore(deadline)) {
    await tester.pump(const Duration(milliseconds: 500));
    try {
      final info = await VpnManager.getSystemInfo();
      final vpnRunning = info['vpn_running'] == true;
      final mihomoRunning = info['mihomo_running'] == true;
      final pid = info['mihomo_pid'] is num ? (info['mihomo_pid'] as num).toInt() : -1;
      if (!vpnRunning || !mihomoRunning || pid <= 0 || pid == previousPid) {
        lastError =
            'waiting for new PID (vpn=$vpnRunning core=$mihomoRunning pid=$pid prev=$previousPid)';
        await Future<void>.delayed(const Duration(seconds: 1));
        continue;
      }
      final cfg = await File('$filesDir/config.yaml').readAsString();
      if (!cfg.contains(expectedConfigSubstring)) {
        lastError = 'config.yaml missing "$expectedConfigSubstring"';
        await Future<void>.delayed(const Duration(seconds: 1));
        continue;
      }
      final verResp = await http
          .get(Uri.parse('http://127.0.0.1:9090/version'))
          .timeout(const Duration(seconds: 4));
      if (verResp.statusCode != 200) {
        lastError = 'version HTTP ${verResp.statusCode}';
        await Future<void>.delayed(const Duration(seconds: 2));
        continue;
      }
      await _assertExpectedProxyRoute();
      final vpnIp = await _probeIpViaHttpProxy('127.0.0.1', 7890);
      if (vpnIp.isNotEmpty && vpnIp != baselineIp) {
        _log(
            '[PASS] $label restarted (PID $previousPid → $pid) & proxy ready ($baselineIp → $vpnIp)');
        return;
      }
      lastError = 'proxy IP empty or unchanged ($vpnIp)';
    } catch (e) {
      lastError = e;
    }
    await Future<void>.delayed(const Duration(seconds: 2));
  }
  fail('[E2E] Timed out waiting for $label live restart: $lastError');
}

// Probe a map of named URLs via mihomo HTTP proxy (127.0.0.1:7890).
// Returns name → HTTP status code; 0 means connection failed entirely.
// Uses GET + drain to avoid full body download; follows redirects by default.
Future<Map<String, int>> _probeConnectivity(Map<String, String> targets) async {
  final results = <String, int>{};
  for (final entry in targets.entries) {
    final name = entry.key;
    final url = entry.value;
    var code = 0;
    final httpClient = HttpClient()..findProxy = (_) => 'PROXY 127.0.0.1:7890';
    try {
      final request = await httpClient
          .getUrl(Uri.parse(url))
          .timeout(const Duration(seconds: 12));
      final response =
          await request.close().timeout(const Duration(seconds: 12));
      code = response.statusCode;
      await response.drain<void>();
    } catch (e) {
      _log('probeConnectivity $name: $e');
    } finally {
      httpClient.close();
    }
    results[name] = code;
  }
  return results;
}

Future<File> _externalTunProbeResultFile() async {
  final filesDir = await VpnManager.getFilesDir();
  return File('$filesDir/e2e_tun_probe_result.json');
}

Future<void> _resetExternalTunProbeResultIfNeeded() async {
  if (!_requireExternalTunProbe) return;
  try {
    final file = await _externalTunProbeResultFile();
    if (await file.exists()) {
      await file.delete();
    }
  } catch (e) {
    _log('[WARN] Could not reset external TUN probe result: $e');
  }
}

Future<void> _waitForExternalTunProbeIfRequired(
    String flutterBaselineIp) async {
  if (!_requireExternalTunProbe) return;

  _log(
      '[E2E_READY_FOR_EXTERNAL_TUN_PROBE] VPN is connected; run adb-shell TUN probe now');
  final file = await _externalTunProbeResultFile();
  final deadline = DateTime.now().add(const Duration(seconds: 120));
  while (!await file.exists()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('[E2E] External TUN probe result was not written within 120s');
    }
    await Future<void>.delayed(const Duration(seconds: 1));
  }

  final body = await file.readAsString();
  final data = jsonDecode(body) as Map<String, dynamic>;
  final ok = data['ok'] == true;
  final shellBaselineIp = (data['baseline_ip'] ?? '').toString();
  final shellVpnIp = (data['vpn_ip'] ?? '').toString();
  final detail = (data['detail'] ?? '').toString();

  _log(
      '[E2E] External TUN probe result: baseline=$shellBaselineIp vpn=$shellVpnIp ok=$ok detail=$detail');
  expect(shellBaselineIp, isNotEmpty,
      reason: '[E2E] External TUN probe must record shell baseline IP');
  expect(shellVpnIp, isNotEmpty,
      reason: '[E2E] External TUN probe must record shell VPN IP');
  expect(ok, isTrue,
      reason:
          '[E2E] External adb-shell traffic did not route through VPN/TUN. Flutter baseline=$flutterBaselineIp shell baseline=$shellBaselineIp shell vpn=$shellVpnIp detail=$detail');
}

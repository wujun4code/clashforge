import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/foundation.dart' show LicenseEntryWithLineBreaks, LicenseRegistry;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:pointycastle/export.dart' as pc;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'subscription/parsed_subscription.dart';
import 'subscription/subscription_parser.dart';
import 'subscription/subscription_store.dart';
import 'subscription/proxy_node.dart';
import 'config/vpn_manager.dart';
import 'config/app_routing_controller.dart';
import 'config/config_generator.dart';
import 'config/free_node_config.dart';
import 'config/bundled_subscriptions_config.dart';
import 'logger/app_logger.dart';
import 'logger/log_entry.dart';
import 'logger/native_log_history.dart';
import 'update_checker.dart';
import 'l10n/app_localizations.dart';

Future<void> _launchUrl(String url) async {
  final uri = Uri.parse(url);
  if (await canLaunchUrl(uri)) {
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  }
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  LicenseRegistry.addLicense(() async* {
    yield LicenseEntryWithLineBreaks(const ['ClashForge'],
        await rootBundle.loadString('assets/licenses/ClashForge-MIT.txt'));
    yield LicenseEntryWithLineBreaks(const ['Mihomo'],
        await rootBundle.loadString('assets/licenses/Mihomo-LICENSE.txt'));
  });
  // Cap Flutter's decoded-image cache at 20 MB (default: 100 MB).
  PaintingBinding.instance.imageCache.maximumSizeBytes = 20 << 20;
  runApp(const ClashForgeApp());
}

// ─── Brand tokens ─────────────────────────────────────────────
// Pulled from ClashForge Nebula theme (web UI / favicon.svg)
const _kBg = Color(0xFF0B0A1A); // deep indigo-black
const _kSurface = Color(0xFF13112B); // nav bar / surface
const _kCard = Color(0xFF1A1830); // card bg
const _kCardGrad = Color(0xFF201D3A); // card gradient end
const _kBorder = Color(0xFF2A2750); // card border
const _kBrand = Color(0xFF863BFF); // violet — primary brand
const _kConnected = Color(0xFF22D3EE); // neon cyan — VPN on
const _kError = Color(0xFFEF5350);
const _kTextHi = Color(0xFFEEEBFF); // lavender-white
const _kTextMuted = Color(0xFF9B8CC4); // muted lavender
const _kTextFaint = Color(0xFF4A4570); // very faint

const _kClashControllerHost = '127.0.0.1';
const _kClashControllerPort = 9090;
const _kHttpProxyPort = 7890;
const _kMainProxyGroup = '🚀 Proxy';

class _IpInfo {
  const _IpInfo(
      {required this.ip, required this.location, required this.source});
  final String ip;
  final String location;
  final String source;
}

class _SiteCheckResult {
  const _SiteCheckResult({
    required this.name,
    required this.description,
    required this.ok,
    this.latencyMs,
    this.dnsLabel,
    this.error,
  });
  final String name;
  final String description;
  final bool ok;
  final int? latencyMs;
  final String? dnsLabel;
  final String? error;
}

class _ConnectivitySnapshot {
  const _ConnectivitySnapshot({
    required this.checkedAt,
    required this.directIpResults,
    required this.proxyIpResults,
    required this.domesticResults,
    required this.foreignResults,
    required this.playResults,
    required this.aiResults,
  });
  final DateTime checkedAt;
  final List<_IpInfo> directIpResults;
  final List<_IpInfo> proxyIpResults;
  final List<_SiteCheckResult> domesticResults;
  final List<_SiteCheckResult> foreignResults;
  final List<_SiteCheckResult> playResults;
  final List<_SiteCheckResult> aiResults;
}

class _DnsDomainResult {
  const _DnsDomainResult({required this.domain, required this.ips});
  final String domain;
  final List<String> ips;
}

class _DnsGroupResult {
  const _DnsGroupResult({
    required this.label,
    required this.expectFakeIp,
    required this.domains,
  });
  final String label;
  final bool expectFakeIp;
  final List<_DnsDomainResult> domains;

  bool get ok => domains.every((d) {
        if (d.ips.isEmpty) return false;
        return expectFakeIp
            ? d.ips.any(_isFakeIp)
            : d.ips.any((ip) => !_isFakeIp(ip));
      });
}

class _BrowserDnsSnapshot {
  const _BrowserDnsSnapshot({
    required this.checkedAt,
    required this.privateDnsOk,
    required this.privateDnsDetail,
    required this.dnsGroups,
    required this.proxyChainOk,
    required this.proxyChainDetail,
    required this.summary,
  });

  final DateTime checkedAt;
  final bool privateDnsOk;
  final String privateDnsDetail;
  final List<_DnsGroupResult> dnsGroups;
  final bool proxyChainOk;
  final String proxyChainDetail;
  final String summary;

  bool get healthy =>
      privateDnsOk && dnsGroups.every((g) => g.ok) && proxyChainOk;
}

// ─── DNS probe utilities ──────────────────────────────────────

// Prefixes of Mihomo's configured fake-ip pool. '28.18.' is the current
// default (see ConfigGenerator._buildDns / mobile/cfgen/generator.go /
// configpatch.go — all three changed from 198.18.0.0/15 to 28.18.0.1/16 to
// avoid colliding with Loyalsoldier's lancidr rule-set). '198.18.'/'198.19.'
// are kept so this check still recognizes a device that hasn't regenerated
// its config yet (see the "regenerate config" action in the Subscriptions
// tab) as correctly running fake-ip, instead of flagging a false
// "Mihomo isn't running" warning.
const _fakeIpPrefixes = ['28.18.', '198.18.', '198.19.'];

bool _isFakeIp(String ip) => _fakeIpPrefixes.any(ip.startsWith);

Uint8List _buildDnsQuery(int id, String domain) {
  final buf = BytesBuilder();
  buf.addByte((id >> 8) & 0xff);
  buf.addByte(id & 0xff);
  buf.addByte(0x01);
  buf.addByte(0x00); // flags: standard query, recursion desired
  buf.addByte(0x00);
  buf.addByte(0x01); // QDCOUNT = 1
  buf.addByte(0x00);
  buf.addByte(0x00); // ANCOUNT = 0
  buf.addByte(0x00);
  buf.addByte(0x00); // NSCOUNT = 0
  buf.addByte(0x00);
  buf.addByte(0x00); // ARCOUNT = 0
  for (final label in domain.split('.')) {
    buf.addByte(label.length);
    buf.add(label.codeUnits);
  }
  buf.addByte(0x00); // end of QNAME
  buf.addByte(0x00);
  buf.addByte(0x01); // QTYPE = A
  buf.addByte(0x00);
  buf.addByte(0x01); // QCLASS = IN
  return buf.toBytes();
}

List<String> _parseDnsARecords(Uint8List data, int expectedId) {
  if (data.length < 12) return const [];
  final id = (data[0] << 8) | data[1];
  if (id != expectedId) return const [];
  final ancount = (data[6] << 8) | data[7];
  if (ancount == 0) return const [];

  int pos = 12;
  // skip QNAME in the question section
  while (pos < data.length) {
    final len = data[pos];
    if (len == 0) {
      pos++;
      break;
    }
    if ((len & 0xC0) == 0xC0) {
      pos += 2;
      break;
    } // compression pointer
    pos += len + 1;
  }
  pos += 4; // QTYPE + QCLASS

  final ips = <String>[];
  for (int i = 0; i < ancount && pos + 10 < data.length; i++) {
    if ((data[pos] & 0xC0) == 0xC0) {
      pos += 2;
    } else {
      while (pos < data.length && data[pos] != 0) {
        pos += data[pos] + 1;
      }
      pos++;
    }
    if (pos + 10 > data.length) break;
    final type = (data[pos] << 8) | data[pos + 1];
    final rdlength = (data[pos + 8] << 8) | data[pos + 9];
    pos += 10;
    if (type == 1 && rdlength == 4 && pos + 4 <= data.length) {
      ips.add(
          '${data[pos]}.${data[pos + 1]}.${data[pos + 2]}.${data[pos + 3]}');
    }
    pos += rdlength;
  }
  return ips;
}

Future<List<String>> _queryDnsPort1053(String domain) async {
  RawDatagramSocket? sock;
  try {
    sock = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    final id = DateTime.now().millisecondsSinceEpoch & 0xFFFF;
    final completer = Completer<List<String>>();
    late final StreamSubscription<RawSocketEvent> sub;
    sub = sock.listen((event) {
      if (event != RawSocketEvent.read || completer.isCompleted) return;
      final dg = sock?.receive();
      if (dg == null) return;
      completer.complete(_parseDnsARecords(dg.data, id));
    });
    sock.send(_buildDnsQuery(id, domain), InternetAddress.loopbackIPv4, 1053);
    try {
      return await completer.future.timeout(const Duration(seconds: 4));
    } finally {
      await sub.cancel();
    }
  } on TimeoutException {
    return const [];
  } catch (_) {
    return const [];
  } finally {
    sock?.close();
  }
}

// ─── Minimal YAML serialiser ──────────────────────────────────
String _mapToYaml(Map<String, dynamic> m) {
  final buf = StringBuffer();
  _writeYamlMap(buf, m, 0);
  return buf.toString();
}

void _writeYamlMap(StringBuffer buf, Map<String, dynamic> m, int depth) {
  final pad = '  ' * depth;
  for (final e in m.entries) {
    final v = e.value;
    if (v is Map<String, dynamic>) {
      buf.writeln('$pad${e.key}:');
      _writeYamlMap(buf, v, depth + 1);
    } else if (v is List) {
      buf.writeln('$pad${e.key}:');
      _writeYamlList(buf, v, depth + 1);
    } else {
      buf.writeln('$pad${e.key}: ${_yamlScalar(v)}');
    }
  }
}

void _writeYamlList(StringBuffer buf, List<dynamic> list, int depth) {
  final pad = '  ' * depth;
  for (final item in list) {
    if (item is Map<String, dynamic>) {
      var first = true;
      for (final e in item.entries) {
        final prefix = first ? '$pad- ' : '$pad  ';
        final v = e.value;
        if (v is List) {
          buf.writeln('$prefix${e.key}:');
          _writeYamlList(buf, v, depth + 1);
        } else if (v is Map<String, dynamic>) {
          buf.writeln('$prefix${e.key}:');
          _writeYamlMap(buf, v, depth + 2);
        } else {
          buf.writeln('$prefix${e.key}: ${_yamlScalar(v)}');
        }
        first = false;
      }
    } else {
      buf.writeln('$pad- ${_yamlScalar(item)}');
    }
  }
}

String _yamlScalar(dynamic v) {
  if (v is bool || v is int || v is double) return v.toString();
  final s = v.toString();
  if (s.isEmpty ||
      s.contains(':') ||
      s.contains('#') ||
      s.contains("'") ||
      s.startsWith('*') ||
      s.startsWith('!') ||
      s == 'true' ||
      s == 'false' ||
      s == 'null') {
    return '"${s.replaceAll('\\', '\\\\').replaceAll('"', '\\"')}"';
  }
  return s;
}

// ─── App root ─────────────────────────────────────────────────
class ClashForgeApp extends StatefulWidget {
  const ClashForgeApp({super.key});

  @override
  State<ClashForgeApp> createState() => _ClashForgeAppState();
}

class _ClashForgeAppState extends State<ClashForgeApp> {
  Locale? _locale;

  static const _kLocaleKey = 'app_locale';

  @override
  void initState() {
    super.initState();
    _loadLocale();
  }

  Future<void> _loadLocale() async {
    final prefs = await SharedPreferences.getInstance();
    final code = prefs.getString(_kLocaleKey);
    if (code != null && mounted) {
      setState(() => _locale = Locale(code));
    }
  }

  void _setLocale(Locale locale) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kLocaleKey, locale.languageCode);
    if (mounted) setState(() => _locale = locale);
  }

  @override
  Widget build(BuildContext context) {
    const seed = _kBrand;
    final scheme =
        ColorScheme.fromSeed(seedColor: seed, brightness: Brightness.dark)
            .copyWith(
      primary: seed,
      onPrimary: Colors.white,
      secondary: _kConnected,
      surface: _kSurface,
      onSurface: _kTextHi,
      surfaceContainerHighest: _kCard,
      secondaryContainer: seed.withAlpha(40),
      onSecondaryContainer: seed,
    );

    return MaterialApp(
      title: 'ClashForge',
      debugShowCheckedModeBanner: false,
      locale: _locale,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      theme: ThemeData(
        colorScheme: scheme,
        useMaterial3: true,
        scaffoldBackgroundColor: _kBg,
        cardTheme: CardThemeData(
          color: _kCard,
          elevation: 0,
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        ),
        navigationBarTheme: NavigationBarThemeData(
          backgroundColor: _kSurface,
          surfaceTintColor: Colors.transparent,
          shadowColor: Colors.transparent,
          indicatorColor: seed.withAlpha(35),
        ),
        dividerTheme: const DividerThemeData(color: _kBorder, space: 1),
        textTheme: const TextTheme(
          bodyMedium: TextStyle(color: _kTextMuted),
        ),
        dialogTheme: const DialogThemeData(
          backgroundColor: _kCard,
          surfaceTintColor: Colors.transparent,
          titleTextStyle: TextStyle(
              color: _kTextHi, fontSize: 17, fontWeight: FontWeight.w600),
        ),
        snackBarTheme: SnackBarThemeData(
          backgroundColor: _kCardGrad,
          contentTextStyle: const TextStyle(color: _kTextHi),
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          behavior: SnackBarBehavior.floating,
        ),
      ),
      home: HomeScreen(onLocaleChanged: _setLocale),
    );
  }
}

// ─────────────────────────────────────────────────────────────
// Root screen — shared state
// ─────────────────────────────────────────────────────────────
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, required this.onLocaleChanged});
  final void Function(Locale) onLocaleChanged;
  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  // (url, source-label, parse-type)  parse-type: 'upaiyun' | 'ipsb' | 'ipinfo'
  static const _directIpCandidates = [
    ('https://pubstatic.b0.upaiyun.com/?_upnode', 'UpaiYun', 'upaiyun'),
    ('https://api.ip.sb/geoip', 'IP.SB', 'ipsb'),
    ('https://ipinfo.io/json', 'IPInfo', 'ipinfo'),
  ];
  static const _proxyIpCandidates = [
    ('https://api.ip.sb/geoip', 'IP.SB', 'ipsb'),
    ('https://ipinfo.io/json', 'IPInfo', 'ipinfo'),
  ];

  // (url, domain-for-DNS-query) — names and descriptions come from l10n
  static const _domesticSiteUrls = [
    ('https://www.taobao.com', 'www.taobao.com'),
    ('https://music.163.com', 'music.163.com'),
  ];
  static const _foreignSiteUrls = [
    ('https://github.com', 'github.com'),
    ('https://www.google.com', 'www.google.com'),
  ];
  static const _googlePlaySiteUrls = [
    ('https://play.googleapis.com/generate_204', 'play.googleapis.com'),
    (
      'https://rr4---sn-2x3een7k.xn--ngstr-lra8j.com/generate_204',
      'rr4---sn-2x3een7k.xn--ngstr-lra8j.com'
    ),
  ];
  static const _aiSiteUrls = [
    ('https://chat.openai.com', 'chat.openai.com'),
    ('https://gemini.google.com', 'gemini.google.com'),
  ];

  List<(String, String, String, String)> _domesticSites(
          AppLocalizations l10n) =>
      [
        (
          l10n.siteTaobaoName,
          l10n.siteTaobaoDesc,
          _domesticSiteUrls[0].$1,
          _domesticSiteUrls[0].$2
        ),
        (
          l10n.siteNeteaseName,
          l10n.siteNeteaseDesc,
          _domesticSiteUrls[1].$1,
          _domesticSiteUrls[1].$2
        ),
      ];
  List<(String, String, String, String)> _foreignSites(AppLocalizations l10n) =>
      [
        (
          'GitHub',
          l10n.siteGitHubDesc,
          _foreignSiteUrls[0].$1,
          _foreignSiteUrls[0].$2
        ),
        (
          'Google',
          l10n.siteGoogleDesc,
          _foreignSiteUrls[1].$1,
          _foreignSiteUrls[1].$2
        ),
      ];
  List<(String, String, String, String)> _googlePlaySites(
          AppLocalizations l10n) =>
      [
        (
          'Play API',
          l10n.siteGooglePlayApiDesc,
          _googlePlaySiteUrls[0].$1,
          _googlePlaySiteUrls[0].$2
        ),
        (
          'Play CDN',
          l10n.siteGooglePlayCdnDesc,
          _googlePlaySiteUrls[1].$1,
          _googlePlaySiteUrls[1].$2
        ),
      ];
  List<(String, String, String, String)> _aiSites(AppLocalizations l10n) => [
        ('OpenAI', l10n.siteOpenAIDesc, _aiSiteUrls[0].$1, _aiSiteUrls[0].$2),
        ('Gemini', l10n.siteGeminiDesc, _aiSiteUrls[1].$1, _aiSiteUrls[1].$2),
      ];

  static const _kDnsStrategyKey = 'dns_strategy';
  static const _kDnsModeKey = 'dns_mode';
  static const _kPowerProfileKey = 'power_profile';
  static const _kVpnRoutingModeKey = 'vpn_routing_mode';
  static const _kVpnRoutingPackagesKey = 'vpn_routing_packages';

  int _tabIndex = 0;
  bool _isConnected = false;
  bool _isConnecting = false;
  bool _probeLoading = false;
  bool _browserDnsLoading = false;
  bool _switchingNode = false;
  String _connectionStatus = '';
  String? _probeMessage;
  String? _browserDnsMessage;
  String? _privateDnsWarning;
  _ConnectivitySnapshot? _connectivitySnapshot;
  _BrowserDnsSnapshot? _browserDnsSnapshot;
  final List<ProxyNode> _nodes = [];
  ProxyNode? _selectedNode;
  Map<String, String> _proxyNowMap = {};
  final List<Subscription> _subscriptions = [];
  String? _activeSubscriptionId;
  String _dnsStrategy = 'split';
  String _dnsMode = 'fake-ip';
  PowerProfile _powerProfile = PowerProfile.balanced;
  String _vpnRoutingMode = 'all';
  Set<String> _vpnRoutingPackages = {};

  @override
  void initState() {
    super.initState();
    AppLogger.instance.info('app', 'ClashForge started');
    _loadPersistedData();
  }

  Future<void> _loadPersistedData() async {
    final prefs = await SharedPreferences.getInstance();
    final savedStrategy = prefs.getString(_kDnsStrategyKey);
    if (savedStrategy != null &&
        ['split', 'privacy', 'legacy'].contains(savedStrategy)) {
      setState(() => _dnsStrategy = savedStrategy);
    }
    final savedMode = prefs.getString(_kDnsModeKey);
    if (savedMode != null && ['fake-ip', 'redir-host'].contains(savedMode)) {
      setState(() => _dnsMode = savedMode);
    }
    final savedPowerProfile = PowerProfile.parse(
      prefs.getString(_kPowerProfileKey),
    );
    setState(() => _powerProfile = savedPowerProfile);
    final savedRoutingMode = prefs.getString(_kVpnRoutingModeKey);
    final routingMode = const {'allowlist', 'bypass'}.contains(savedRoutingMode)
        ? savedRoutingMode!
        : 'all';
    final routingPackages =
        (prefs.getStringList(_kVpnRoutingPackagesKey) ?? const <String>[])
            .where((value) => value.isNotEmpty)
            .toSet();
    setState(() {
      _vpnRoutingMode = routingMode;
      _vpnRoutingPackages = routingPackages;
    });
    if (Platform.isAndroid) {
      await VpnManager.setAppRouting(routingMode, routingPackages);
    }

    final subs = await SubscriptionStore.loadSubscriptions();
    final activeId = await SubscriptionStore.loadActiveId();
    if (subs.isNotEmpty) {
      final active = subs.firstWhere(
        (s) => s.id == activeId,
        orElse: () => subs.first,
      );
      final defaultSelectNow = _defaultSelectNowMapFor(active);
      setState(() {
        _subscriptions.addAll(subs);
        _activeSubscriptionId = active.id;
        _nodes.addAll(active.nodes);
        _selectedNode = active.nodes.isEmpty ? null : active.nodes.first;
        _proxyNowMap = defaultSelectNow;
      });
      AppLogger.instance.info('app', 'Loaded subscriptions',
          fields: {'count': subs.length, 'active': active.nickname});
    }
    // Always ensure the builtin subscription is present, regardless of
    // whether other subscriptions exist. Skips silently if already imported.
    await _ensureBuiltinSub();
    // Auto-import any subscriptions bundled at build time.
    await _ensurePreSeededSubs();
  }

  Future<void> _setDnsStrategy(String strategy) async {
    if (_dnsStrategy == strategy) return;
    setState(() => _dnsStrategy = strategy);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kDnsStrategyKey, strategy);
    if (_isConnected && mounted) {
      final l10n = AppLocalizations.of(context);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(l10n.dnsStrategyReconnectHint),
          duration: const Duration(seconds: 3),
        ),
      );
    }
  }

  Future<void> _setDnsMode(String mode) async {
    if (_dnsMode == mode) return;
    setState(() => _dnsMode = mode);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kDnsModeKey, mode);

    if (!_isConnected || !mounted) return;

    // VPN is running — restart immediately so the new DNS mode takes effect.
    final l10n = AppLocalizations.of(context);
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(
        content: Text(l10n.dnsModeApplying),
        duration: const Duration(seconds: 10),
      ));

    final result = await _restartVpnAfterSubscriptionChange();
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(
        content: Text(result.success ? l10n.dnsModeApplied : result.message),
        duration: const Duration(seconds: 3),
      ));
  }

  Future<void> _setPowerProfile(PowerProfile profile) async {
    if (_powerProfile == profile) return;
    setState(() => _powerProfile = profile);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kPowerProfileKey, profile.name);
    if (!_isConnected || !mounted) return;

    final l10n = AppLocalizations.of(context);
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(
        content: Text(l10n.powerProfileApplying),
        duration: const Duration(seconds: 10),
      ));
    final result = await _restartVpnAfterSubscriptionChange();
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(
        content:
            Text(result.success ? l10n.powerProfileApplied : result.message),
        duration: const Duration(seconds: 3),
      ));
  }

  late final _routingController = AppRoutingController(
    setNative: (setting) => VpnManager.setAppRouting(setting.mode, setting.packages),
    persist: (setting) async {
      final prefs = await SharedPreferences.getInstance();
      if (!await prefs.setString(_kVpnRoutingModeKey, setting.mode)) {
        throw StateError('保存分应用模式失败');
      }
      if (!await prefs.setStringList(_kVpnRoutingPackagesKey,
          setting.packages.toList()..sort())) {
        throw StateError('保存分应用列表失败');
      }
    },
    restart: () async {
      final result = await _restartVpnAfterSubscriptionChange();
      return AppRoutingResult(success: result.success, message: result.message);
    },
  );

  Future<AppRoutingResult> _setAppRouting(String mode, Set<String> packages) async {
    if (_isConnecting) {
      return const AppRoutingResult(success: false, message: '连接操作进行中，请稍后重试');
    }
    final normalizedMode =
        const {'allowlist', 'bypass'}.contains(mode) ? mode : 'all';
    final result = await _routingController.apply(
      previous: AppRoutingSetting(_vpnRoutingMode, _vpnRoutingPackages),
      desired: AppRoutingSetting(normalizedMode, packages),
      connected: _isConnected,
      preflightError: _selectedNode == null || _activeSubscription() == null
          ? '重启失败：当前无可用节点' : null,
    );
    if (mounted && result.success) {
      setState(() {
        _vpnRoutingMode = normalizedMode;
        _vpnRoutingPackages = Set<String>.from(packages);
      });
    }
    return result;
  }

  void _showDnsModeAfterImport() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final l10n = AppLocalizations.of(context);
      showModalBottomSheet(
        context: context,
        backgroundColor: const Color(0xFF1C1C2E),
        isScrollControlled: true,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
        builder: (_) => StatefulBuilder(
          builder: (ctx, setModalState) => Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 40),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Center(
                  child: Container(
                    width: 36,
                    height: 4,
                    decoration: BoxDecoration(
                      color: const Color(0xFF2D2D44),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                const SizedBox(height: 20),
                Row(children: [
                  const Icon(Icons.tune_outlined,
                      color: Color(0xFF8B5CF6), size: 20),
                  const SizedBox(width: 8),
                  Text(l10n.dnsModeImportPromptTitle,
                      style: const TextStyle(
                          color: Colors.white,
                          fontSize: 18,
                          fontWeight: FontWeight.bold)),
                ]),
                const SizedBox(height: 16),
                _DnsModeCard(
                  key: const Key('dns_mode_card_fake_ip'),
                  value: 'fake-ip',
                  selected: _dnsMode == 'fake-ip',
                  label: l10n.dnsModeFakeIpLabel,
                  badge: l10n.dnsModeFakeIpBadge,
                  badgeColor: const Color(0xFF8B5CF6),
                  description: l10n.dnsModeFakeIpDesc,
                  onTap: () {
                    Navigator.pop(ctx);
                    _setDnsMode('fake-ip');
                  },
                ),
                const SizedBox(height: 10),
                _DnsModeCard(
                  value: 'redir-host',
                  selected: _dnsMode == 'redir-host',
                  label: l10n.dnsModeRedirHostLabel,
                  badge: l10n.dnsModeRedirHostBadge,
                  badgeColor: const Color(0xFF22D3EE),
                  description: l10n.dnsModeRedirHostDesc,
                  onTap: () {
                    Navigator.pop(ctx);
                    _setDnsMode('redir-host');
                  },
                ),
              ],
            ),
          ),
        ),
      );
    });
  }

  Future<void> _ensureBuiltinSub() async {
    final url = FreeNodeConfig.subscriptionUrl;
    if (url == null) return;

    final existingIdx = _subscriptions.indexWhere((s) => s.url == url);
    if (existingIdx >= 0) {
      final existing = _subscriptions[existingIdx];
      // Migration: users upgrading from pre-rc75 have the Free subscription saved
      // without isBuiltIn=true, so the UI still shows server/port/protocol.
      // Retroactively set the flag and persist without re-fetching.
      if (!existing.isBuiltIn) {
        final fixed = Subscription(
          id: existing.id,
          nickname: existing.nickname,
          url: existing.url,
          nodes: existing.nodes,
          customRules: existing.customRules,
          customProxyGroups: existing.customProxyGroups,
          customRuleProviders: existing.customRuleProviders,
          isBuiltIn: true,
          isBundled: existing.isBundled,
          importedAt: existing.importedAt,
        );
        setState(() => _subscriptions[existingIdx] = fixed);
        await SubscriptionStore.saveSubscriptions(List.of(_subscriptions));
        AppLogger.instance
            .info('app', 'Retroactively marked built-in subscription');
      }
      await SubscriptionStore.markUrlAutoImported(url);
      return;
    }

    // Sub is absent. If it was ever auto-imported the user chose to delete it —
    // respect that decision and don't re-import.
    final everImported = await SubscriptionStore.loadEverImportedUrls();
    if (everImported.contains(url)) return;

    AppLogger.instance.info('app', 'Importing built-in subscription');
    try {
      final response =
          await http.get(Uri.parse(url)).timeout(const Duration(seconds: 20));
      if (response.statusCode != 200) return;
      final content =
          _decryptResponseOrFallback(response.bodyBytes, response.body);
      final parsed = SubscriptionParser.parse(content);
      if (parsed.proxies.isEmpty) return;
      _onNodesImported(parsed, url: url, nickname: 'Free', isBuiltIn: true);
      await SubscriptionStore.markUrlAutoImported(url);
      AppLogger.instance.info('app', 'Built-in subscription imported',
          fields: {'nodes': parsed.proxies.length});
    } catch (e) {
      AppLogger.instance.warn('app', 'Built-in subscription import failed',
          fields: {'error': e.toString()});
    }
  }

  /// Auto-import subscriptions bundled at build time via CLASHFORGE_BUNDLED_SUBS.
  /// Skips URLs the user has already deleted (tracked via ever-imported set).
  Future<void> _ensurePreSeededSubs() async {
    final urls = BundledSubscriptionsConfig.urls;
    if (urls.isEmpty) return;

    final everImported = await SubscriptionStore.loadEverImportedUrls();

    for (final url in urls) {
      if (_subscriptions.any((s) => s.url == url)) {
        await SubscriptionStore.markUrlAutoImported(url);
        continue;
      }
      // User deleted this bundled sub — respect that.
      if (everImported.contains(url)) continue;

      AppLogger.instance
          .info('app', 'Importing bundled subscription', fields: {'url': url});
      try {
        final response =
            await http.get(Uri.parse(url)).timeout(const Duration(seconds: 20));
        if (response.statusCode != 200) {
          AppLogger.instance.warn('app', 'Bundled sub fetch failed',
              fields: {'url': url, 'status': response.statusCode});
          continue;
        }
        final parsed = SubscriptionParser.parse(response.body);
        if (parsed.proxies.isEmpty) {
          AppLogger.instance
              .warn('app', 'Bundled sub has no proxies', fields: {'url': url});
          continue;
        }
        _onNodesImported(parsed,
            url: url,
            nickname: _uniqueNicknameForUrl(url),
            isBundled: true,
            importedAt: BundledSubscriptionsConfig.buildTime,
            silent: true);
        await SubscriptionStore.markUrlAutoImported(url);
        AppLogger.instance.info('app', 'Bundled subscription imported',
            fields: {'url': url, 'nodes': parsed.proxies.length});
      } catch (e) {
        AppLogger.instance.warn('app', 'Bundled sub import failed',
            fields: {'url': url, 'error': e.toString()});
      }
    }
  }

  String _uniqueNicknameForUrl(String url) =>
      nicknameForUrl(url, _subscriptions.map((s) => s.nickname).toSet());

  /// Derives a human-readable, globally-unique nickname from a subscription URL.
  ///
  /// [existing] — the set of nicknames already in use; used to add a counter
  /// suffix when two subscriptions resolve to the same base name.
  ///
  /// Steps:
  ///   1. Strip noise subdomain prefixes (www/sub/api/cdn/node/speed/clash/proxy).
  ///   2. Append a meaningful last path segment when one exists (skips generic
  ///      words, file extensions, UUIDs, and long tokens).
  ///   3. Disambiguate against [existing] with " (2)", " (3)", …
  static String nicknameForUrl(String url, Set<String> existing) {
    String base;
    try {
      final uri = Uri.parse(url);

      // 1. Clean hostname: drop common noise prefixes.
      final host = uri.host.replaceFirst(
          RegExp(r'^(www|sub|api|cdn|node|speed|clash|proxy)\.',
              caseSensitive: false),
          '');

      // 2. Extract a meaningful last path segment.
      const skipSegments = {
        'sub',
        'subscribe',
        'subscription',
        'clash',
        'api',
        'v1',
        'v2',
        'v3',
        'client',
        'config',
        'download',
        'get',
        'fetch',
        'link',
        'node',
      };
      final segments = uri.pathSegments
          .map((s) => s.replaceFirst(RegExp(r'\.\w{1,5}$'), '')) // strip ext
          .where((s) =>
              s.length >= 2 &&
              s.length <= 20 &&
              !skipSegments.contains(s.toLowerCase()) &&
              !RegExp(r'^[a-f0-9\-]{16,}$').hasMatch(s)) // skip UUID/token
          .toList();
      final hint = segments.isNotEmpty ? segments.last : null;

      base = hint != null ? '$host · $hint' : host;
      if (base.isEmpty) base = 'Subscription';
    } catch (_) {
      base = 'Subscription';
    }

    // 3. Ensure uniqueness.
    if (!existing.contains(base)) return base;
    for (int i = 2; i <= 99; i++) {
      final candidate = '$base ($i)';
      if (!existing.contains(candidate)) return candidate;
    }
    return base;
  }

  // Try AES-256-GCM decryption (nonce=12, tag=16) with the hex-decoded key.
  // Falls back to the raw body string if the key is absent or decryption fails.
  String _decryptResponseOrFallback(Uint8List bytes, String fallback) {
    final key = FreeNodeConfig.rawKeyBytes;
    if (key == null || bytes.length < 29) return fallback;
    try {
      final nonce = bytes.sublist(0, 12);
      final cipherAndTag = bytes.sublist(12);
      final cipher = pc.GCMBlockCipher(pc.AESEngine());
      cipher.init(false,
          pc.AEADParameters(pc.KeyParameter(key), 128, nonce, Uint8List(0)));
      final plain = cipher.process(cipherAndTag);
      return String.fromCharCodes(plain);
    } catch (_) {
      return fallback;
    }
  }

  Subscription? _activeSubscription() {
    for (final sub in _subscriptions) {
      if (sub.id == _activeSubscriptionId) return sub;
    }
    return null;
  }

  Map<String, List<String>> _selectGroupsFromSubscription(Subscription? sub) {
    final out = <String, List<String>>{};
    if (sub == null) return out;

    for (final raw in sub.customProxyGroups) {
      final type = (raw['type'] ?? '').toString().trim().toLowerCase();
      if (type != 'select') continue;
      final name = (raw['name'] ?? '').toString().trim();
      if (name.isEmpty) continue;
      final proxies = raw['proxies'];
      if (proxies is! List) continue;

      final members = <String>[];
      for (final item in proxies) {
        final member = (item ?? '').toString().trim();
        if (member.isNotEmpty) members.add(member);
      }
      if (members.isEmpty) continue;
      out[name] = members;
    }

    // No custom select groups: use the app's default main selector.
    if (out.isEmpty && _nodes.isNotEmpty) {
      final memberNames = _nodes.map((n) => n.name).toList();
      out[_kMainProxyGroup] = [...memberNames, 'Auto', 'DIRECT'];
    }
    return out;
  }

  Map<String, String> _defaultSelectNowMapFor(Subscription? sub) {
    final groups = _selectGroupsFromSubscription(sub);
    final out = <String, String>{};
    for (final entry in groups.entries) {
      if (entry.value.isNotEmpty) out[entry.key] = entry.value.first;
    }
    return out;
  }

  String? _resolveNodeFromSelectionValue({
    required String value,
    required Map<String, String> nowMap,
    required Map<String, List<String>> selectGroups,
    required Set<String> nodeNames,
    required Set<String> visiting,
  }) {
    final current = value.trim();
    if (current.isEmpty) return null;
    if (nodeNames.contains(current)) return current;

    final members = selectGroups[current];
    if (members == null || members.isEmpty) return null;
    if (!visiting.add(current)) return null;

    final selected = (nowMap[current] ?? '').trim();
    final fallback = members.first.trim();
    final next = selected.isNotEmpty ? selected : fallback;
    return _resolveNodeFromSelectionValue(
      value: next,
      nowMap: nowMap,
      selectGroups: selectGroups,
      nodeNames: nodeNames,
      visiting: visiting,
    );
  }

  String? _deriveSelectedNodeNameFromNowMap(Map<String, String> nowMap,
      {Subscription? sub}) {
    if (_nodes.isEmpty || nowMap.isEmpty) return null;
    final nodeNames = _nodes.map((n) => n.name).toSet();
    final groups = _selectGroupsFromSubscription(sub ?? _activeSubscription());
    if (groups.isEmpty) return null;

    const preferred = <String>[
      '🚀 Proxy',
      '🚀 节点选择',
      'Proxy',
      'GLOBAL',
    ];

    final order = <String>[];
    for (final key in preferred) {
      if (groups.containsKey(key)) order.add(key);
    }
    for (final key in groups.keys) {
      if (!order.contains(key)) order.add(key);
    }

    for (final groupName in order) {
      final selected = (nowMap[groupName] ?? '').trim();
      final fallbackMembers = groups[groupName] ?? const <String>[];
      final seed = selected.isNotEmpty
          ? selected
          : (fallbackMembers.isNotEmpty ? fallbackMembers.first : '');
      if (seed.isEmpty) continue;
      final nodeName = _resolveNodeFromSelectionValue(
        value: seed,
        nowMap: nowMap,
        selectGroups: groups,
        nodeNames: nodeNames,
        visiting: {groupName},
      );
      if (nodeName != null) return nodeName;
    }
    return null;
  }

  ProxyNode? _nodeByName(String name) {
    for (final node in _nodes) {
      if (node.name == name) return node;
    }
    return null;
  }

  String? _preferredGroupForNodeName(String nodeName, {Subscription? sub}) {
    final groups = _selectGroupsFromSubscription(sub ?? _activeSubscription());
    if (groups.isEmpty) return null;

    const preferred = <String>[
      '🚀 Proxy',
      '🚀 节点选择',
      'Proxy',
      'GLOBAL',
    ];
    for (final groupName in preferred) {
      final members = groups[groupName];
      if (members != null && members.contains(nodeName)) return groupName;
    }
    for (final entry in groups.entries) {
      if (entry.value.contains(nodeName)) return entry.key;
    }
    return null;
  }

  Future<void> _applyDefaultSelectChoices() async {
    if (!_isConnected) return;
    final groups = _selectGroupsFromSubscription(_activeSubscription());
    if (groups.isEmpty) return;

    for (final entry in groups.entries) {
      final members = entry.value;
      if (members.isEmpty) continue;
      final target = members.first;
      final uri = Uri.parse(
        'http://$_kClashControllerHost:$_kClashControllerPort/proxies/'
        '${Uri.encodeComponent(entry.key)}',
      );
      try {
        await http
            .put(uri,
                headers: {'Content-Type': 'application/json'},
                body: jsonEncode({'name': target}))
            .timeout(const Duration(seconds: 2));
      } catch (_) {}
    }
  }

  void _onNodesImported(ParsedSubscription parsed,
      {String url = '',
      String nickname = '',
      bool isBuiltIn = false,
      bool isBundled = false,
      DateTime? importedAt,
      bool silent = false}) {
    final id = '${DateTime.now().millisecondsSinceEpoch}';
    final sub = Subscription(
      id: id,
      nickname: nickname,
      url: url,
      nodes: parsed.proxies,
      customRules: parsed.rules,
      customProxyGroups: parsed.proxyGroups,
      customRuleProviders: parsed.ruleProviders,
      isBuiltIn: isBuiltIn,
      isBundled: isBundled,
      importedAt: importedAt,
    );

    final previousSelected = _selectedNode?.name;
    ProxyNode? nextSelected;
    if (previousSelected != null) {
      for (final item in parsed.proxies) {
        if (item.name == previousSelected) {
          nextSelected = item;
          break;
        }
      }
    }
    nextSelected ??= parsed.proxies.isEmpty ? null : parsed.proxies.first;

    setState(() {
      _subscriptions.add(sub);
      _activeSubscriptionId = id;
      _nodes
        ..clear()
        ..addAll(parsed.proxies);
      _selectedNode = nextSelected;
      _proxyNowMap = _defaultSelectNowMapFor(sub);
    });
    SubscriptionStore.saveSubscriptions(List.of(_subscriptions));
    SubscriptionStore.saveActiveId(id);

    // Show DNS mode selection sheet for user-imported subscriptions.
    // Builtin and silently-imported (bundled) subscriptions skip this prompt.
    if (!isBuiltIn && !silent) _showDnsModeAfterImport();
  }

  void _activateSubscription(Subscription sub) {
    final previousSelected = _selectedNode?.name;
    ProxyNode? nextSelected;
    if (previousSelected != null) {
      for (final item in sub.nodes) {
        if (item.name == previousSelected) {
          nextSelected = item;
          break;
        }
      }
    }
    nextSelected ??= sub.nodes.isEmpty ? null : sub.nodes.first;

    setState(() {
      _activeSubscriptionId = sub.id;
      _nodes
        ..clear()
        ..addAll(sub.nodes);
      _selectedNode = nextSelected;
      _proxyNowMap = _defaultSelectNowMapFor(sub);
    });
    SubscriptionStore.saveActiveId(sub.id);
    unawaited(_applyNodeSelectionIfRunning(triggerProbe: false));
  }

  void _deleteSubscription(Subscription sub) {
    final wasActive = _activeSubscriptionId == sub.id;
    setState(() {
      _subscriptions.removeWhere((s) => s.id == sub.id);
    });
    SubscriptionStore.saveSubscriptions(List.of(_subscriptions));
    if (wasActive) {
      if (_subscriptions.isNotEmpty) {
        _activateSubscription(_subscriptions.first);
      } else {
        setState(() {
          _activeSubscriptionId = null;
          _nodes.clear();
          _selectedNode = null;
        });
        SubscriptionStore.saveActiveId('');
      }
    }
  }

  bool _isClashForgeStandardSubscription(Subscription sub) {
    if (sub.isBuiltIn) return false;
    if (sub.url.isNotEmpty) return false;
    if (sub.customRules.isNotEmpty) return false;
    if (sub.customProxyGroups.isNotEmpty) return false;
    return true;
  }

  ({List<ProxyNode> nodes, int added, int replaced}) _mergeNodesByName(
    List<ProxyNode> base,
    List<ProxyNode> incoming,
  ) {
    final merged = List<ProxyNode>.from(base);
    final nameIndex = <String, int>{};
    for (var i = 0; i < merged.length; i++) {
      final name = merged[i].name.trim();
      if (name.isEmpty) continue;
      nameIndex[name] = i;
    }

    var added = 0;
    var replaced = 0;
    for (final node in incoming) {
      final name = node.name.trim();
      if (name.isEmpty) continue;
      final idx = nameIndex[name];
      if (idx == null) {
        nameIndex[name] = merged.length;
        merged.add(node);
        added++;
      } else {
        merged[idx] = node;
        replaced++;
      }
    }
    return (nodes: merged, added: added, replaced: replaced);
  }

  Future<_NodeImportActionResult> _restartVpnAfterSubscriptionChange() async {
    if (!_isConnected) {
      return const _NodeImportActionResult(
        success: true,
        message: '当前未连接，已保存改动（连接后自动生效）',
      );
    }
    final l10n = AppLocalizations.of(context);
    final activeSub = _activeSubscription();
    if (_selectedNode == null || activeSub == null) {
      return const _NodeImportActionResult(
        success: false,
        message: '重启失败：当前无可用节点',
      );
    }

    final logger = AppLogger.instance;
    var stopped = false;
    setState(() => _isConnecting = true);
    try {
      final stopRes = await VpnManager.stopVpn();
      logger.info('vpn', 'Restart (stop) result: $stopRes');
      if (stopRes.toLowerCase().startsWith('error')) throw StateError(stopRes);
      stopped = true;
      setState(() {
        _isConnected = false;
        _connectionStatus = '';
        _connectivitySnapshot = null;
        _browserDnsSnapshot = null;
        _probeMessage = null;
        _browserDnsMessage = null;
      });

      final filesDir = await VpnManager.getFilesDir();
      final configMap = ConfigGenerator.generate(
        nodes: _nodes,
        geodataPath: filesDir,
        selectedNodeName: _selectedNode!.name,
        customRules: activeSub.customRules,
        customProxyGroups: activeSub.customProxyGroups,
        customRuleProviders: activeSub.customRuleProviders,
        dnsStrategy: _dnsStrategy,
        dnsMode: _dnsMode,
        powerProfile: _powerProfile,
      );
      final writeResult = await VpnManager.writeConfig(_mapToYaml(configMap));
      logger.debug('vpn', 'Restart config write result: $writeResult');
      if (writeResult.toLowerCase().startsWith('error')) {
        throw Exception(writeResult);
      }

      final startRes = await VpnManager.startVpn();
      logger.info('vpn', 'Restart (start) result: $startRes');
      if (startRes == 'permission_needed') {
        setState(() => _connectionStatus = l10n.connGrantPermission);
        return const _NodeImportActionResult(
          success: false,
          message: '重启失败：需要系统授权',
        );
      }
      if (startRes.toLowerCase().startsWith('error')) {
        throw Exception(startRes);
      }

      if (!mounted) {
        return const _NodeImportActionResult(
          success: true,
          message: '服务已重启',
        );
      }
      setState(() {
        _isConnected = true;
        _connectionStatus = l10n.connConnected;
      });
      unawaited(_bootstrapAfterConnect());
      return const _NodeImportActionResult(
        success: true,
        message: '服务重启成功',
      );
    } catch (e) {
      logger.error('vpn', 'Restart failed: $e');
      if (mounted) {
        setState(() {
          if (stopped) _isConnected = false;
          _connectionStatus =
              AppLocalizations.of(context).connError(e.toString());
        });
      }
      return _NodeImportActionResult(
        success: false,
        message: '服务重启失败：$e',
      );
    } finally {
      if (mounted) setState(() => _isConnecting = false);
    }
  }

  // Regenerates config.yaml from [sub]'s stored nodes/rules right now,
  // regardless of whether the VPN is connected — unlike every other
  // subscription-change path in this app, which only writes a fresh config
  // as a side effect of the next VPN connect. This exists specifically so a
  // generator-side fix (DNS defaults, rule ordering, etc.) can be applied to
  // an already-imported subscription without re-importing it or needing to
  // fully disconnect/reconnect to "discover" the file was stale.
  Future<_NodeImportActionResult> _regenerateSubscriptionConfig(
      Subscription sub) async {
    if (sub.id != _activeSubscriptionId) {
      _activateSubscription(sub);
    }
    if (_nodes.isEmpty || _selectedNode == null) {
      return const _NodeImportActionResult(
        success: false,
        message: '该订阅没有可用节点，无法生成配置',
      );
    }

    if (_isConnected) {
      // Same generate+write+restart sequence used when DNS settings change
      // while connected — the running tunnel picks up the fresh config
      // immediately instead of waiting for the next manual reconnect.
      final result = await _restartVpnAfterSubscriptionChange();
      return _NodeImportActionResult(
        success: result.success,
        message: result.success ? '配置已重新生成并应用 ✓' : result.message,
      );
    }

    final logger = AppLogger.instance;
    try {
      final filesDir = await VpnManager.getFilesDir();
      final configMap = ConfigGenerator.generate(
        nodes: _nodes,
        geodataPath: filesDir,
        selectedNodeName: _selectedNode!.name,
        customRules: sub.customRules,
        customProxyGroups: sub.customProxyGroups,
        customRuleProviders: sub.customRuleProviders,
        dnsStrategy: _dnsStrategy,
        dnsMode: _dnsMode,
        powerProfile: _powerProfile,
      );
      final writeResult = await VpnManager.writeConfig(_mapToYaml(configMap));
      logger.info('subscription',
          'Regenerated config for ${sub.nickname}: $writeResult');
      if (writeResult.toLowerCase().startsWith('error')) {
        throw Exception(writeResult);
      }
      return const _NodeImportActionResult(success: true, message: '配置已重新生成 ✓');
    } catch (e) {
      logger.error('subscription', 'Regenerate config failed: $e');
      return _NodeImportActionResult(success: false, message: '生成失败：$e');
    }
  }

  Future<_NodeImportActionResult> _mergeParsedNodesIntoSubscription(
    ParsedSubscription parsed, {
    required String targetSubscriptionId,
  }) async {
    final targetIdx =
        _subscriptions.indexWhere((s) => s.id == targetSubscriptionId);
    if (targetIdx < 0) {
      return const _NodeImportActionResult(
        success: false,
        message: '未找到目标订阅',
      );
    }
    final target = _subscriptions[targetIdx];
    if (!_isClashForgeStandardSubscription(target)) {
      return const _NodeImportActionResult(
        success: false,
        message: '目标订阅不是 ClashForge 本地标准订阅',
      );
    }

    final merged = _mergeNodesByName(target.nodes, parsed.proxies);
    if (merged.added == 0 && merged.replaced == 0) {
      return const _NodeImportActionResult(
        success: true,
        message: '未发现可新增节点（可能全部重名且内容相同）',
      );
    }

    final updated = Subscription(
      id: target.id,
      nickname: target.nickname,
      url: target.url,
      nodes: merged.nodes,
      customRules: target.customRules,
      customProxyGroups: target.customProxyGroups,
      customRuleProviders: target.customRuleProviders,
      isBuiltIn: target.isBuiltIn,
      isBundled: target.isBundled,
      importedAt: target.importedAt,
    );

    final previousSelectedName = _selectedNode?.name;
    ProxyNode? nextSelected;
    if (previousSelectedName != null) {
      for (final node in updated.nodes) {
        if (node.name == previousSelectedName) {
          nextSelected = node;
          break;
        }
      }
    }
    nextSelected ??= updated.nodes.isEmpty ? null : updated.nodes.first;

    setState(() {
      _subscriptions[targetIdx] = updated;
      _activeSubscriptionId = updated.id;
      _nodes
        ..clear()
        ..addAll(updated.nodes);
      _selectedNode = nextSelected;
      _proxyNowMap = _defaultSelectNowMapFor(updated);
    });
    await SubscriptionStore.saveSubscriptions(List.of(_subscriptions));
    await SubscriptionStore.saveActiveId(updated.id);

    final restartResult = await _restartVpnAfterSubscriptionChange();
    final changedSummary = '新增 ${merged.added} / 覆盖 ${merged.replaced}';
    return _NodeImportActionResult(
      success: restartResult.success,
      message: '$changedSummary，${restartResult.message}',
    );
  }

  Future<_NodeImportActionResult> _createStandardSubFromParsedNodes(
    ParsedSubscription parsed, {
    required String nickname,
  }) async {
    if (parsed.proxies.isEmpty) {
      return const _NodeImportActionResult(
        success: false,
        message: '未识别到可用节点',
      );
    }
    final name =
        nickname.trim().isEmpty ? 'Local Subscription' : nickname.trim();
    final id = '${DateTime.now().millisecondsSinceEpoch}';
    final sub = Subscription(
      id: id,
      nickname: name,
      url: '',
      nodes: parsed.proxies,
    );

    setState(() {
      _subscriptions.add(sub);
      _activeSubscriptionId = sub.id;
      _nodes
        ..clear()
        ..addAll(sub.nodes);
      _selectedNode = sub.nodes.isEmpty ? null : sub.nodes.first;
      _proxyNowMap = _defaultSelectNowMapFor(sub);
    });
    await SubscriptionStore.saveSubscriptions(List.of(_subscriptions));
    await SubscriptionStore.saveActiveId(sub.id);

    final restartResult = await _restartVpnAfterSubscriptionChange();
    return _NodeImportActionResult(
      success: restartResult.success,
      message:
          '已创建 "$name"（${parsed.proxies.length} 节点），${restartResult.message}',
    );
  }

  Future<void> _onNodeSelected(ProxyNode node) async {
    setState(() {
      _selectedNode = node;
      _tabIndex = 0;
    });
    await _applyNodeSelectionIfRunning(triggerProbe: true);
  }

  Future<void> _toggleVpn() async {
    if (_isConnecting) return;
    setState(() => _isConnecting = true);
    final logger = AppLogger.instance;
    try {
      if (_isConnected) {
        logger.info('vpn', 'Stopping VPN');
        await VpnManager.stopVpn();
        logger.info('vpn', 'VPN stopped');
        setState(() {
          _isConnected = false;
          _connectionStatus = '';
          _connectivitySnapshot = null;
          _browserDnsSnapshot = null;
          _probeMessage = null;
          _browserDnsMessage = null;
          _privateDnsWarning = null;
        });
      } else {
        if (_selectedNode == null) {
          logger.warn('vpn', 'No node selected');
          setState(() => _connectionStatus = 'Select a node first');
          return;
        }
        Subscription? activeSub;
        for (final s in _subscriptions) {
          if (s.id == _activeSubscriptionId) {
            activeSub = s;
            break;
          }
        }
        // Never log server/port/type for built-in nodes — they must stay hidden.
        logger.info('vpn', 'Starting VPN', fields: {
          'node': _selectedNode!.name,
          if (!(activeSub?.isBuiltIn ?? false)) ...{
            'type': _selectedNode!.type,
            'server': _selectedNode!.server,
            'port': _selectedNode!.port,
          },
        });
        final filesDir = await VpnManager.getFilesDir();
        final configMap = ConfigGenerator.generate(
          nodes: _nodes,
          geodataPath: filesDir,
          selectedNodeName: _selectedNode!.name,
          customRules: activeSub?.customRules ?? const [],
          customProxyGroups: activeSub?.customProxyGroups ?? const [],
          customRuleProviders: activeSub?.customRuleProviders ?? const {},
          dnsStrategy: _dnsStrategy,
          dnsMode: _dnsMode,
          powerProfile: _powerProfile,
        );
        final writeResult = await VpnManager.writeConfig(_mapToYaml(configMap));
        logger.debug('vpn', 'Config write result: $writeResult');

        final res = await VpnManager.startVpn();
        logger.info('vpn', 'VPN start result: $res');
        if (res == 'permission_needed') {
          if (!mounted) return;
          final l10n = AppLocalizations.of(context);
          setState(() => _connectionStatus = l10n.connGrantPermission);
        } else {
          if (!mounted) return;
          final l10n = AppLocalizations.of(context);
          setState(() {
            _isConnected = true;
            _connectionStatus = l10n.connConnected;
            _probeMessage = null;
          });
          unawaited(_bootstrapAfterConnect());
        }
      }
    } catch (e, st) {
      logger.error('vpn', 'Toggle failed: $e',
          fields: {'stack': st.toString().split('\n').first});
      if (!mounted) return;
      final l10n = AppLocalizations.of(context);
      setState(() {
        _isConnected = false;
        _connectionStatus = l10n.connError(e.toString());
      });
    } finally {
      setState(() => _isConnecting = false);
    }
  }

  // Discover which Selector group contains [nodeName].
  // Tries well-known group names first, then falls back to scanning all Selectors.
  Future<String?> _resolveProxyGroup(String nodeName) async {
    try {
      final res = await http
          .get(Uri.parse(
              'http://$_kClashControllerHost:$_kClashControllerPort/proxies'))
          .timeout(const Duration(seconds: 3));
      if (res.statusCode != 200) return null;
      final proxies = ((jsonDecode(res.body) as Map<String, dynamic>)['proxies']
              as Map<String, dynamic>?) ??
          {};
      const preferred = ['🚀 Proxy', '🚀 节点选择', 'Proxy', 'GLOBAL'];
      for (final name in preferred) {
        final g = proxies[name] as Map<String, dynamic>?;
        if (g == null || g['type'] != 'Selector') continue;
        final all = (g['all'] as List?)?.cast<String>() ?? [];
        if (all.contains(nodeName)) return name;
      }
      for (final entry in proxies.entries) {
        final g = entry.value as Map<String, dynamic>? ?? {};
        if (g['type'] != 'Selector') continue;
        final all = (g['all'] as List?)?.cast<String>() ?? [];
        if (all.contains(nodeName)) return entry.key;
      }
    } catch (_) {}
    return null;
  }

  Future<void> _refreshProxyNow() async {
    try {
      final res = await http
          .get(Uri.parse(
              'http://$_kClashControllerHost:$_kClashControllerPort/proxies'))
          .timeout(const Duration(seconds: 3));
      if (res.statusCode != 200 || !mounted) return;
      final data = ((jsonDecode(res.body) as Map<String, dynamic>)['proxies']
              as Map<String, dynamic>?) ??
          {};
      final map = <String, String>{};
      for (final e in data.entries) {
        final now = (e.value as Map<String, dynamic>?)?['now'] as String?;
        if (now != null && now.isNotEmpty) map[e.key] = now;
      }
      final merged = {
        ..._defaultSelectNowMapFor(_activeSubscription()),
        ...map,
      };
      final selectedName = _deriveSelectedNodeNameFromNowMap(merged);
      final selectedNode =
          selectedName == null ? null : _nodeByName(selectedName);
      if (!mounted) return;
      setState(() {
        _proxyNowMap = merged;
        if (selectedNode != null) _selectedNode = selectedNode;
      });
    } catch (_) {}
  }

  Future<void> _switchGroupMember(String group, String member) async {
    final nextMap = {..._proxyNowMap, group: member};
    final selectedName = _deriveSelectedNodeNameFromNowMap(nextMap);
    final selectedNode =
        selectedName == null ? null : _nodeByName(selectedName);
    setState(() {
      _proxyNowMap = nextMap;
      if (selectedNode != null) _selectedNode = selectedNode;
    });
    if (!_isConnected) return;
    final uri = Uri.parse(
      'http://$_kClashControllerHost:$_kClashControllerPort/proxies/'
      '${Uri.encodeComponent(group)}',
    );
    try {
      await http
          .put(uri,
              headers: {'Content-Type': 'application/json'},
              body: jsonEncode({'name': member}))
          .timeout(const Duration(seconds: 2));
    } catch (_) {}
    await _refreshProxyNow();
  }

  Future<void> _bootstrapAfterConnect() async {
    await _refreshPrivateDnsWarning();

    // Retry applying node selection until mihomo's controller is ready.
    // The controller typically starts within 1–2 s; 8 × 500 ms = up to 4 s.
    for (var attempt = 0; attempt < 8; attempt++) {
      await Future.delayed(const Duration(milliseconds: 500));
      if (!_isConnected || !mounted) return;
      try {
        await _applyDefaultSelectChoices();
        final nodeName = _selectedNode?.name ?? '';
        final group = nodeName.isNotEmpty
            ? await _resolveProxyGroup(nodeName) ?? _kMainProxyGroup
            : _kMainProxyGroup;
        final uri = Uri.parse(
          'http://$_kClashControllerHost:$_kClashControllerPort/proxies/'
          '${Uri.encodeComponent(group)}',
        );
        await http
            .put(
              uri,
              headers: {'Content-Type': 'application/json'},
              body: jsonEncode({'name': nodeName}),
            )
            .timeout(const Duration(seconds: 2));
        if (mounted) {
          setState(() =>
              _connectionStatus = AppLocalizations.of(context).connConnected);
        }
        break; // controller responded — stop retrying
      } catch (_) {
        // controller not ready yet — keep retrying
      }
    }
    await _runConnectivityChecks();
    await _runBrowserDnsDiagnostics();
    await _refreshProxyNow();
  }

  Future<void> _refreshPrivateDnsWarning() async {
    final info = await VpnManager.getSystemInfo();
    final mode =
        (info['private_dns_mode'] ?? '').toString().trim().toLowerCase();
    final specifier = (info['private_dns_specifier'] ?? '').toString().trim();

    String? nextWarning;
    if (mode == 'hostname' || mode == 'opportunistic') {
      if (!mounted) return;
      final l10n = AppLocalizations.of(context);
      nextWarning = mode == 'hostname' && specifier.isNotEmpty
          ? l10n.privateDnsWarningHostname(specifier)
          : l10n.privateDnsWarningAuto;
    }

    if (!mounted) return;
    if (_privateDnsWarning == nextWarning) return;
    setState(() => _privateDnsWarning = nextWarning);
  }

  Future<void> _applyNodeSelectionIfRunning(
      {required bool triggerProbe}) async {
    if (!_isConnected || _selectedNode == null) return;

    final logger = AppLogger.instance;
    final nodeName = _selectedNode!.name;
    final group = await _resolveProxyGroup(nodeName) ?? _kMainProxyGroup;
    try {
      final uri = Uri.parse(
        'http://$_kClashControllerHost:$_kClashControllerPort/proxies/'
        '${Uri.encodeComponent(group)}',
      );
      final res = await http
          .put(
            uri,
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({'name': nodeName}),
          )
          .timeout(const Duration(seconds: 5));

      if (res.statusCode != 200 && res.statusCode != 204) {
        throw Exception('HTTP ${res.statusCode}');
      }
      if (mounted) {
        setState(() => _proxyNowMap = {..._proxyNowMap, group: nodeName});
      }
      logger.info('proxy', 'Applied node selection',
          fields: {'group': group, 'node': nodeName});
      if (triggerProbe) {
        await _runConnectivityChecks();
      }
    } catch (e) {
      logger.warn('proxy', 'Apply node selection failed: $e',
          fields: {'group': group, 'node': nodeName});
      if (mounted) {
        setState(() => _connectionStatus =
            AppLocalizations.of(context).connNodeSwitchPending);
      }
    }
  }

  Future<void> _switchNodeFromHome(ProxyNode node) async {
    if (_switchingNode) return;
    final mainGroupName = _preferredGroupForNodeName(node.name);
    setState(() {
      _selectedNode = node;
      if (mainGroupName != null) {
        _proxyNowMap = {..._proxyNowMap, mainGroupName: node.name};
      }
      _switchingNode = _isConnected;
    });

    if (!_isConnected) {
      setState(() => _connectionStatus =
          AppLocalizations.of(context).connNodeSelectedTapConnect);
      return;
    }

    try {
      await _applyNodeSelectionIfRunning(triggerProbe: false);
      if (mounted) {
        setState(() => _connectionStatus =
            AppLocalizations.of(context).connSwitchedTo(node.name));
      }
      await _refreshProxyNow();
      await _runConnectivityChecks();
      await _runBrowserDnsDiagnostics();
    } finally {
      if (mounted) {
        setState(() => _switchingNode = false);
      }
    }
  }

  Future<void> _runConnectivityChecks() async {
    if (_probeLoading) return;
    setState(() {
      _probeLoading = true;
      _probeMessage = null;
    });

    if (!mounted) return;
    final l10n = AppLocalizations.of(context);

    final directClient = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8);
    final proxyClient = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8)
      ..findProxy = (_) => 'PROXY $_kClashControllerHost:$_kHttpProxyPort;';

    try {
      // Start all probes concurrently
      final directIpFut = _fetchAllIpInfos(directClient, _directIpCandidates);
      final proxyIpFut = _fetchAllIpInfos(proxyClient, _proxyIpCandidates);
      final domesticFut = _checkSites(directClient, _domesticSites(l10n));
      final foreignFut = _checkSites(proxyClient, _foreignSites(l10n));
      final playFut = _checkSites(proxyClient, _googlePlaySites(l10n));
      final aiFut = _checkSites(proxyClient, _aiSites(l10n));

      final directIps = await directIpFut;
      final proxyIps = await proxyIpFut;
      final domestic = await domesticFut;
      final foreign = await foreignFut;
      final play = await playFut;
      final ai = await aiFut;

      for (final result in play) {
        AppLogger.instance.info(
          'probe',
          'Google Play connectivity probe: ${result.name}',
          fields: {
            'ok': result.ok,
            if (result.latencyMs != null) 'latency_ms': result.latencyMs,
            if (result.dnsLabel != null) 'dns': result.dnsLabel,
            if (result.error != null) 'error': result.error,
          },
        );
      }

      if (!mounted) return;
      setState(() {
        _connectivitySnapshot = _ConnectivitySnapshot(
          checkedAt: DateTime.now(),
          directIpResults: directIps,
          proxyIpResults: proxyIps,
          domesticResults: domestic,
          foreignResults: foreign,
          playResults: play,
          aiResults: ai,
        );
      });
    } catch (e) {
      AppLogger.instance.error('probe', 'Connectivity probe failed: $e');
      if (!mounted) return;
      setState(() => _probeMessage =
          AppLocalizations.of(context).browserDnsFailed(e.toString()));
    } finally {
      directClient.close(force: true);
      proxyClient.close(force: true);
      if (mounted) setState(() => _probeLoading = false);
    }
  }

  // Fetch all candidates concurrently; returns only the ones that succeed.
  Future<List<_IpInfo>> _fetchAllIpInfos(
    HttpClient client,
    List<(String, String, String)> candidates,
  ) async {
    final futures = candidates.map((c) => _fetchSingleIpInfo(client, c));
    final results = await Future.wait(futures);
    return results.whereType<_IpInfo>().toList();
  }

  Future<_IpInfo?> _fetchSingleIpInfo(
    HttpClient client,
    (String, String, String) candidate,
  ) async {
    final (url, source, parse) = candidate;
    try {
      final req = await client
          .getUrl(Uri.parse(url))
          .timeout(const Duration(seconds: 8));
      req.headers.set(HttpHeaders.userAgentHeader, 'ClashForgeMobile/1.0');
      final res = await req.close().timeout(const Duration(seconds: 8));
      final body =
          await utf8.decodeStream(res).timeout(const Duration(seconds: 6));
      if (res.statusCode != 200) return null;
      final data = json.decode(body) as Map<String, dynamic>;

      String ip;
      String location;

      if (parse == 'upaiyun') {
        // {"remote_addr":"114.x.x.x","remote_addr_location":{"country":"中国","province":"江苏省","city":"苏州","isp":"电信"}}
        ip = (data['remote_addr'] ?? '').toString().trim();
        final loc = data['remote_addr_location'] as Map<String, dynamic>?;
        location = loc == null
            ? ''
            : [loc['country'], loc['province'], loc['city'], loc['isp']]
                .whereType<String>()
                .where((s) => s.isNotEmpty)
                .join(' · ');
      } else if (parse == 'ipsb') {
        // {"ip":"...","country":"China","city":"Suzhou","organization":"AS4134 CHINANET-BACKBONE"}
        ip = (data['ip'] ?? '').toString().trim();
        final city = (data['city'] ?? '').toString();
        final country = (data['country'] ?? '').toString();
        final org = (data['organization'] ?? '').toString();
        final orgClean =
            org.contains(' ') ? org.substring(org.indexOf(' ') + 1) : org;
        location =
            [city, country, orgClean].where((s) => s.isNotEmpty).join(' · ');
      } else {
        // ipinfo.io: {"ip":"...","city":"Tokyo","country":"JP","org":"AS8075 Microsoft Corporation"}
        ip = (data['ip'] ?? '').toString().trim();
        final city = (data['city'] ?? '').toString();
        final country = (data['country'] ?? '').toString();
        final org = (data['org'] ?? '').toString();
        location = [city, country, org].where((s) => s.isNotEmpty).join(' · ');
      }

      if (ip.isEmpty) return null;
      return _IpInfo(ip: ip, location: location, source: source);
    } catch (_) {
      return null;
    }
  }

  Future<List<_SiteCheckResult>> _checkSites(
    HttpClient client,
    List<(String, String, String, String)> sites,
  ) async {
    final results = <_SiteCheckResult>[];
    for (final (name, desc, url, domain) in sites) {
      final watch = Stopwatch()..start();
      try {
        final req = await client
            .getUrl(Uri.parse(url))
            .timeout(const Duration(seconds: 8));
        req.headers.set(HttpHeaders.userAgentHeader, 'ClashForgeMobile/1.0');
        final res = await req.close().timeout(const Duration(seconds: 10));
        await res.drain<void>().timeout(const Duration(seconds: 5));
        watch.stop();
        final ok = res.statusCode >= 200 && res.statusCode < 400;

        final dnsIps = await _queryMihomoDnsA(domain);
        String? dnsLabel;
        if (dnsIps.isNotEmpty) {
          final ip = dnsIps.first;
          final isFake = _isFakeIp(ip);
          dnsLabel = isFake ? '$ip (fake-ip)' : ip;
        }

        results.add(_SiteCheckResult(
          name: name,
          description: desc,
          ok: ok,
          latencyMs: watch.elapsedMilliseconds,
          dnsLabel: dnsLabel,
          error: ok ? null : 'HTTP ${res.statusCode}',
        ));
      } on TimeoutException {
        watch.stop();
        results.add(_SiteCheckResult(
            name: name, description: desc, ok: false, error: 'timeout'));
      } catch (e) {
        watch.stop();
        results.add(_SiteCheckResult(
          name: name,
          description: desc,
          ok: false,
          error: e.toString().split('\n').first,
        ));
      }
    }
    return results;
  }

  Future<void> _runBrowserDnsDiagnostics() async {
    if (_browserDnsLoading) return;
    final logger = AppLogger.instance;

    setState(() {
      _browserDnsLoading = true;
      _browserDnsMessage = null;
    });

    if (!mounted) return;
    final l10n = AppLocalizations.of(context);

    try {
      // 1. Private DNS check
      final info = await VpnManager.getSystemInfo();
      final modeRaw =
          (info['private_dns_mode'] ?? '').toString().trim().toLowerCase();
      final specifier = (info['private_dns_specifier'] ?? '').toString().trim();
      final privateDnsOn = modeRaw == 'hostname' || modeRaw == 'opportunistic';
      final privateDnsDetail = privateDnsOn
          ? (modeRaw == 'hostname' && specifier.isNotEmpty
              ? l10n.privateDnsOnHostname(specifier)
              : l10n.privateDnsOn(modeRaw))
          : l10n.privateDnsOff;

      // 2. Per-domain DNS probe via Mihomo port 1053 (fake-ip layer)
      Future<_DnsGroupResult> probeGroup(
        List<(String, String)> urls,
        String label,
        bool expectFakeIp,
      ) async {
        final domains = await Future.wait(
          urls.map((e) async {
            final ips = await _queryDnsPort1053(e.$2);
            return _DnsDomainResult(domain: e.$2, ips: ips);
          }),
        );
        return _DnsGroupResult(
            label: label, expectFakeIp: expectFakeIp, domains: domains);
      }

      // In redir-host mode mihomo returns real upstream IPs for all domains,
      // so a real (non-fake) IP is the correct result for every group.
      final isFakeIpMode = _dnsMode == 'fake-ip';
      final dnsGroups = await Future.wait([
        probeGroup(_domesticSiteUrls, l10n.dnsGroupDomestic, false),
        probeGroup(
          _foreignSiteUrls,
          isFakeIpMode ? l10n.dnsGroupForeign : l10n.dnsGroupForeignRealIp,
          isFakeIpMode,
        ),
        probeGroup(
          _aiSiteUrls,
          isFakeIpMode ? l10n.dnsGroupAI : l10n.dnsGroupAIRealIp,
          isFakeIpMode,
        ),
      ]);

      // 3. Proxy chain smoke test
      bool proxySmokeOk = false;
      String proxySmokeDetail = '';
      final proxyClient = HttpClient()
        ..connectionTimeout = const Duration(seconds: 6)
        ..findProxy = (_) => 'PROXY $_kClashControllerHost:$_kHttpProxyPort;';
      try {
        final watch = Stopwatch()..start();
        final req = await proxyClient
            .getUrl(Uri.parse('https://www.gstatic.com/generate_204'))
            .timeout(const Duration(seconds: 6));
        req.headers.set(HttpHeaders.userAgentHeader, 'ClashForgeMobile/1.0');
        final res = await req.close().timeout(const Duration(seconds: 8));
        await res.drain<void>();
        watch.stop();
        proxySmokeOk = res.statusCode >= 200 && res.statusCode < 400;
        proxySmokeDetail = proxySmokeOk
            ? l10n.proxyChainSuccess(watch.elapsedMilliseconds)
            : 'HTTP ${res.statusCode}';
      } on TimeoutException {
        proxySmokeDetail = 'timeout';
      } catch (e) {
        proxySmokeDetail = e.toString().split('\n').first;
      } finally {
        proxyClient.close(force: true);
      }

      final String summary;
      if (privateDnsOn) {
        summary = l10n.summaryPrivateDnsOn;
      } else if (!dnsGroups.every((g) => g.ok)) {
        summary = l10n.summaryDnsFailed;
      } else if (!proxySmokeOk) {
        summary = l10n.summaryProxyChainFailed;
      } else {
        summary = l10n.summaryAllOk;
      }

      if (!mounted) return;
      setState(() {
        _browserDnsSnapshot = _BrowserDnsSnapshot(
          checkedAt: DateTime.now(),
          privateDnsOk: !privateDnsOn,
          privateDnsDetail: privateDnsDetail,
          dnsGroups: dnsGroups,
          proxyChainOk: proxySmokeOk,
          proxyChainDetail: proxySmokeDetail,
          summary: summary,
        );
      });
    } catch (e) {
      logger.error('browser-dns', 'Browser DNS diagnostics failed: $e');
      if (!mounted) return;
      setState(() => _browserDnsMessage =
          AppLocalizations.of(context).browserDnsFailed(e.toString()));
    } finally {
      if (mounted) setState(() => _browserDnsLoading = false);
    }
  }

  Future<List<String>> _queryMihomoDnsA(String host) async {
    try {
      final uri = Uri.parse(
        'http://$_kClashControllerHost:$_kClashControllerPort/dns/query?name='
        '${Uri.encodeQueryComponent(host)}&type=A',
      );
      final res = await http.get(uri).timeout(const Duration(seconds: 6));
      if (res.statusCode < 200 || res.statusCode >= 300) {
        return const [];
      }

      final body = json.decode(res.body);
      if (body is! Map<String, dynamic>) return const [];
      final answersRaw = body['Answer'];
      if (answersRaw is! List) return const [];

      final out = <String>[];
      for (final item in answersRaw) {
        if (item is! Map) continue;
        final data = (item['data'] ?? '').toString().trim();
        if (data.isEmpty) continue;
        out.add(data);
      }
      return out.toSet().toList();
    } catch (_) {
      return const [];
    }
  }

  @override
  Widget build(BuildContext context) {
    Subscription? activeSub;
    for (final s in _subscriptions) {
      if (s.id == _activeSubscriptionId) {
        activeSub = s;
        break;
      }
    }
    final activeIsBuiltIn = activeSub?.isBuiltIn ?? false;
    final standardLocalSubs =
        _subscriptions.where(_isClashForgeStandardSubscription).toList();

    final tabs = <Widget>[
      _HomeTab(
        isConnected: _isConnected,
        isConnecting: _isConnecting,
        connectionStatus: _connectionStatus,
        selectedNode: _selectedNode,
        nodes: _nodes,
        isSwitchingNode: _switchingNode,
        probeLoading: _probeLoading,
        probeMessage: _probeMessage,
        browserDnsLoading: _browserDnsLoading,
        browserDnsMessage: _browserDnsMessage,
        privateDnsWarning: _privateDnsWarning,
        snapshot: _connectivitySnapshot,
        browserDnsSnapshot: _browserDnsSnapshot,
        onToggle: _toggleVpn,
        onRecheckProbe: _runConnectivityChecks,
        onRecheckBrowserDns: _runBrowserDnsDiagnostics,
        onSwitchNode: _switchNodeFromHome,
        onTapNode: () => setState(() => _tabIndex = 1),
      ),
      _ProxiesTab(
        customProxyGroups: activeSub?.customProxyGroups ?? const [],
        nodes: _nodes,
        selectedNode: _selectedNode,
        proxyNowMap: _proxyNowMap,
        vpnRunning: _isConnected,
        hideNodeDetails: activeIsBuiltIn,
        onGroupSwitch: _switchGroupMember,
        onRefresh: _refreshProxyNow,
        onSelect: (node) {
          unawaited(_onNodeSelected(node));
        },
      ),
      _SubscriptionsTab(
        onImported: _onNodesImported,
        subscriptions: _subscriptions,
        standardLocalSubscriptions: standardLocalSubs,
        activeSubId: _activeSubscriptionId,
        onActivate: _activateSubscription,
        onDelete: _deleteSubscription,
        onRegenerate: _regenerateSubscriptionConfig,
        onMergeParsedNodes: _mergeParsedNodesIntoSubscription,
        onCreateStandardFromParsed: _createStandardSubFromParsedNodes,
      ),
      _SettingsTab(
        nodeCount: _nodes.length,
        onLocaleChanged: widget.onLocaleChanged,
        dnsStrategy: _dnsStrategy,
        onDnsStrategyChanged: _setDnsStrategy,
        dnsMode: _dnsMode,
        onDnsModeChanged: _setDnsMode,
        powerProfile: _powerProfile,
        onPowerProfileChanged: _setPowerProfile,
        vpnRoutingMode: _vpnRoutingMode,
        vpnRoutingPackages: _vpnRoutingPackages,
        onAppRoutingChanged: _setAppRouting,
      ),
    ];

    final l10n = AppLocalizations.of(context);
    return Scaffold(
      body: tabs[_tabIndex],
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tabIndex,
        onDestinationSelected: (i) => setState(() => _tabIndex = i),
        destinations: [
          NavigationDestination(
            icon: const Icon(Icons.shield_outlined),
            selectedIcon: const Icon(Icons.shield),
            label: l10n.navHome,
          ),
          NavigationDestination(
            icon: const Icon(Icons.language_outlined),
            selectedIcon: const Icon(Icons.language),
            label: l10n.navProxies,
          ),
          NavigationDestination(
            icon: const Icon(Icons.cloud_download_outlined),
            selectedIcon: const Icon(Icons.cloud_download),
            label: l10n.navSubscriptions,
          ),
          NavigationDestination(
            icon: const Icon(Icons.settings_outlined),
            selectedIcon: const Icon(Icons.settings),
            label: l10n.navSettings,
          ),
        ],
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────
// Tab 1 — Home
// ─────────────────────────────────────────────────────────────
class _HomeTab extends StatelessWidget {
  const _HomeTab({
    required this.isConnected,
    required this.isConnecting,
    required this.connectionStatus,
    required this.selectedNode,
    required this.nodes,
    required this.isSwitchingNode,
    required this.probeLoading,
    required this.probeMessage,
    required this.browserDnsLoading,
    required this.browserDnsMessage,
    required this.privateDnsWarning,
    required this.snapshot,
    required this.browserDnsSnapshot,
    required this.onToggle,
    required this.onRecheckProbe,
    required this.onRecheckBrowserDns,
    required this.onSwitchNode,
    required this.onTapNode,
  });

  final bool isConnected;
  final bool isConnecting;
  final String connectionStatus;
  final ProxyNode? selectedNode;
  final List<ProxyNode> nodes;
  final bool isSwitchingNode;
  final bool probeLoading;
  final String? probeMessage;
  final bool browserDnsLoading;
  final String? browserDnsMessage;
  final String? privateDnsWarning;
  final _ConnectivitySnapshot? snapshot;
  final _BrowserDnsSnapshot? browserDnsSnapshot;
  final VoidCallback onToggle;
  final Future<void> Function() onRecheckProbe;
  final Future<void> Function() onRecheckBrowserDns;
  final Future<void> Function(ProxyNode) onSwitchNode;
  final VoidCallback onTapNode;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final accent = isConnected ? _kConnected : _kBrand;
    String formatTime(DateTime dt) => '${dt.hour.toString().padLeft(2, '0')}:'
        '${dt.minute.toString().padLeft(2, '0')}:'
        '${dt.second.toString().padLeft(2, '0')}';
    final checkedAt = snapshot == null ? '--' : formatTime(snapshot!.checkedAt);
    final browserDnsCheckedAt = browserDnsSnapshot == null
        ? '--'
        : formatTime(browserDnsSnapshot!.checkedAt);

    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            Color(0xFF110F26),
            _kBg,
          ],
        ),
      ),
      child: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 18, 20, 22),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    width: 36,
                    height: 36,
                    decoration: BoxDecoration(
                      color: _kBrand.withAlpha(24),
                      borderRadius: BorderRadius.circular(11),
                      border: Border.all(color: _kBrand.withAlpha(80)),
                    ),
                    child: const Icon(Icons.bolt, color: _kBrand, size: 20),
                  ),
                  const SizedBox(width: 10),
                  const Text(
                    'ClashForge',
                    style: TextStyle(
                      color: _kTextHi,
                      fontSize: 21,
                      fontWeight: FontWeight.w700,
                      letterSpacing: -0.3,
                    ),
                  ),
                  const Spacer(),
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    decoration: BoxDecoration(
                      color: (isConnected ? _kConnected : _kTextFaint)
                          .withAlpha(16),
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(
                        color: (isConnected ? _kConnected : _kTextFaint)
                            .withAlpha(90),
                      ),
                    ),
                    child: Text(
                      isConnected ? l10n.statusActive : l10n.statusIdle,
                      style: TextStyle(
                        color: isConnected ? _kConnected : _kTextMuted,
                        fontSize: 10,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 1.15,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 18),
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  gradient: const LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [_kCardGrad, _kCard],
                  ),
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(color: _kBorder),
                ),
                child: Row(
                  children: [
                    GestureDetector(
                      key: const Key('vpn_toggle'),
                      onTap: onToggle,
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 250),
                        width: 88,
                        height: 88,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: accent.withAlpha(16),
                          border: Border.all(color: accent, width: 1.4),
                          boxShadow: [
                            BoxShadow(
                                color: accent.withAlpha(70),
                                blurRadius: 20,
                                spreadRadius: 1),
                          ],
                        ),
                        child: isConnecting
                            ? Center(
                                child: SizedBox(
                                  width: 26,
                                  height: 26,
                                  child: CircularProgressIndicator(
                                    color: accent,
                                    strokeWidth: 2,
                                    backgroundColor: accent.withAlpha(35),
                                  ),
                                ),
                              )
                            : Icon(Icons.power_settings_new,
                                color: accent, size: 34),
                      ),
                    ),
                    const SizedBox(width: 16),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            isConnected ? l10n.vpnRunning : l10n.vpnIdle,
                            style: TextStyle(
                              color: accent,
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            connectionStatus.isEmpty
                                ? l10n.connTapToConnect
                                : connectionStatus,
                            style: const TextStyle(
                                color: _kTextMuted, fontSize: 13, height: 1.4),
                          ),
                          const SizedBox(height: 10),
                          Row(
                            children: [
                              Expanded(
                                child: FilledButton(
                                  onPressed: onToggle,
                                  style: FilledButton.styleFrom(
                                    backgroundColor: accent.withAlpha(36),
                                    foregroundColor: accent,
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(10),
                                      side: BorderSide(
                                          color: accent.withAlpha(120)),
                                    ),
                                  ),
                                  child: Text(isConnected
                                      ? l10n.btnDisconnect
                                      : l10n.btnConnect),
                                ),
                              ),
                              const SizedBox(width: 8),
                              OutlinedButton(
                                onPressed: onTapNode,
                                style: OutlinedButton.styleFrom(
                                  foregroundColor: _kTextMuted,
                                  side: BorderSide(
                                      color: _kBorder.withAlpha(180)),
                                ),
                                child: Text(l10n.btnMoreNodes),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              if (privateDnsWarning != null) ...[
                const SizedBox(height: 14),
                Container(
                  width: double.infinity,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  decoration: BoxDecoration(
                    color: _kError.withAlpha(16),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: _kError.withAlpha(100)),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Padding(
                        padding: EdgeInsets.only(top: 1),
                        child: Icon(Icons.warning_amber_rounded,
                            size: 16, color: _kError),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          privateDnsWarning!,
                          style: const TextStyle(
                              color: _kTextHi, fontSize: 12, height: 1.4),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 16),
              _HomeBlockCard(
                title: l10n.connectivityTitle,
                subtitle: l10n.connectivitySubtitle,
                trailing: TextButton.icon(
                  onPressed:
                      probeLoading ? null : () => unawaited(onRecheckProbe()),
                  style: TextButton.styleFrom(
                    foregroundColor: _kBrand,
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  ),
                  icon: probeLoading
                      ? const SizedBox(
                          width: 12,
                          height: 12,
                          child: CircularProgressIndicator(
                              strokeWidth: 2, color: _kBrand),
                        )
                      : const Icon(Icons.refresh, size: 14),
                  label: Text(l10n.btnRecheck,
                      style: const TextStyle(fontSize: 12)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(
                          l10n.lastChecked(checkedAt),
                          style:
                              const TextStyle(color: _kTextFaint, fontSize: 11),
                        ),
                        const Spacer(),
                        if (probeMessage != null)
                          Flexible(
                            child: Text(
                              probeMessage!,
                              overflow: TextOverflow.ellipsis,
                              style:
                                  const TextStyle(color: _kError, fontSize: 11),
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    if (snapshot == null && !probeLoading)
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 14),
                        decoration: BoxDecoration(
                          color: _kBg,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: _kBorder),
                        ),
                        child: Text(
                          l10n.hintClickRecheck,
                          style:
                              const TextStyle(color: _kTextMuted, fontSize: 13),
                        ),
                      ),
                    if (snapshot != null)
                      _ConnectivityPane(snapshot: snapshot!),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              _HomeBlockCard(
                title: l10n.browserDnsTitle,
                subtitle: l10n.browserDnsSubtitle,
                trailing: TextButton.icon(
                  onPressed: browserDnsLoading
                      ? null
                      : () => unawaited(onRecheckBrowserDns()),
                  style: TextButton.styleFrom(
                    foregroundColor: _kBrand,
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  ),
                  icon: browserDnsLoading
                      ? const SizedBox(
                          width: 12,
                          height: 12,
                          child: CircularProgressIndicator(
                              strokeWidth: 2, color: _kBrand),
                        )
                      : const Icon(Icons.refresh, size: 14),
                  label: Text(l10n.btnRecheck,
                      style: const TextStyle(fontSize: 12)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(
                          l10n.lastChecked(browserDnsCheckedAt),
                          style:
                              const TextStyle(color: _kTextFaint, fontSize: 11),
                        ),
                        const Spacer(),
                        if (browserDnsMessage != null)
                          Flexible(
                            child: Text(
                              browserDnsMessage!,
                              overflow: TextOverflow.ellipsis,
                              style:
                                  const TextStyle(color: _kError, fontSize: 11),
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    if (browserDnsSnapshot == null && !browserDnsLoading)
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 14),
                        decoration: BoxDecoration(
                          color: _kBg,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: _kBorder),
                        ),
                        child: Text(
                          l10n.hintClickRecheckBrowserDns,
                          style:
                              const TextStyle(color: _kTextMuted, fontSize: 13),
                        ),
                      ),
                    if (browserDnsSnapshot != null)
                      _BrowserDnsPane(snapshot: browserDnsSnapshot!),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              _HomeBlockCard(
                title: l10n.nodeSwitchTitle,
                subtitle: l10n.nodeSwitchSubtitle(_kMainProxyGroup),
                trailing: isSwitchingNode
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                            strokeWidth: 2, color: _kBrand),
                      )
                    : null,
                child: nodes.isEmpty
                    ? Text(
                        l10n.hintNoNodes,
                        style:
                            const TextStyle(color: _kTextMuted, fontSize: 13),
                      )
                    : Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: nodes.take(12).map((node) {
                              final active = selectedNode?.name == node.name;
                              return InkWell(
                                borderRadius: BorderRadius.circular(999),
                                onTap: isSwitchingNode
                                    ? null
                                    : () => unawaited(onSwitchNode(node)),
                                child: AnimatedContainer(
                                  duration: const Duration(milliseconds: 180),
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 12, vertical: 8),
                                  decoration: BoxDecoration(
                                    color:
                                        active ? _kBrand.withAlpha(30) : _kBg,
                                    borderRadius: BorderRadius.circular(999),
                                    border: Border.all(
                                      color: active
                                          ? _kBrand.withAlpha(140)
                                          : _kBorder,
                                    ),
                                  ),
                                  child: Text(
                                    node.name,
                                    style: TextStyle(
                                      color: active ? _kBrand : _kTextMuted,
                                      fontSize: 12,
                                      fontWeight: active
                                          ? FontWeight.w700
                                          : FontWeight.w500,
                                    ),
                                  ),
                                ),
                              );
                            }).toList(),
                          ),
                          const SizedBox(height: 10),
                          TextButton(
                            onPressed: onTapNode,
                            style: TextButton.styleFrom(
                              foregroundColor: _kTextMuted,
                              padding: EdgeInsets.zero,
                            ),
                            child: Text(l10n.linkViewAllNodes),
                          ),
                        ],
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _HomeBlockCard extends StatelessWidget {
  const _HomeBlockCard({
    required this.title,
    required this.subtitle,
    required this.child,
    this.trailing,
  });

  final String title;
  final String subtitle;
  final Widget child;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [_kCardGrad, _kCard],
        ),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: _kBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: const TextStyle(
                        color: _kTextHi,
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      style: const TextStyle(color: _kTextFaint, fontSize: 11),
                    ),
                  ],
                ),
              ),
              if (trailing != null) trailing!,
            ],
          ),
          const SizedBox(height: 12),
          child,
        ],
      ),
    );
  }
}

// ── Connectivity probe widgets ──────────────────────────────────────────────

class _ConnectivityPane extends StatelessWidget {
  const _ConnectivityPane({required this.snapshot});
  final _ConnectivitySnapshot snapshot;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _SectionLabel(label: l10n.sectionExitIp),
        const SizedBox(height: 8),
        _IpGroup(
          categoryTag: l10n.categoryDirect,
          tagColor: _kBrand,
          subtitle: l10n.directSubtitle,
          results: snapshot.directIpResults,
        ),
        const SizedBox(height: 6),
        _IpGroup(
          categoryTag: l10n.categoryVpnExit,
          tagColor: const Color(0xFF64B5F6),
          subtitle: l10n.vpnExitSubtitle,
          results: snapshot.proxyIpResults,
        ),
        const SizedBox(height: 14),
        _SectionLabel(label: l10n.sectionAccessCheck),
        const SizedBox(height: 8),
        if (snapshot.domesticResults.isNotEmpty) ...[
          _CategoryTag(label: l10n.categoryDirectPath, color: _kBrand),
          const SizedBox(height: 6),
          ...snapshot.domesticResults.map((r) => _SiteCheckRow(result: r)),
          const SizedBox(height: 8),
        ],
        if (snapshot.foreignResults.isNotEmpty) ...[
          _CategoryTag(
              label: l10n.categoryVpnProxy, color: const Color(0xFF64B5F6)),
          const SizedBox(height: 6),
          ...snapshot.foreignResults.map((r) => _SiteCheckRow(result: r)),
          const SizedBox(height: 8),
        ],
        if (snapshot.playResults.isNotEmpty) ...[
          _CategoryTag(
              label: l10n.categoryGooglePlay, color: const Color(0xFF00A884)),
          const SizedBox(height: 6),
          ...snapshot.playResults.map((r) => _SiteCheckRow(result: r)),
          const SizedBox(height: 8),
        ],
        if (snapshot.aiResults.isNotEmpty) ...[
          _CategoryTag(
              label: l10n.categoryAiVpnProxy, color: const Color(0xFF9C6DFF)),
          const SizedBox(height: 6),
          ...snapshot.aiResults.map((r) => _SiteCheckRow(result: r)),
        ],
      ],
    );
  }
}

class _SectionLabel extends StatelessWidget {
  const _SectionLabel({required this.label});
  final String label;

  @override
  Widget build(BuildContext context) {
    return Text(
      label,
      style: const TextStyle(
          color: _kTextMuted, fontSize: 12, fontWeight: FontWeight.w600),
    );
  }
}

class _CategoryTag extends StatelessWidget {
  const _CategoryTag({required this.label, required this.color});
  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
      decoration: BoxDecoration(
        color: color.withAlpha(36),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style:
            TextStyle(color: color, fontSize: 11, fontWeight: FontWeight.w700),
      ),
    );
  }
}

// Wraps a labelled row of one or two _IpCard tiles for a given direction.
class _IpGroup extends StatelessWidget {
  const _IpGroup({
    required this.categoryTag,
    required this.tagColor,
    required this.subtitle,
    required this.results,
  });
  final String categoryTag;
  final Color tagColor;
  final String subtitle;
  final List<_IpInfo> results;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            _CategoryTag(label: categoryTag, color: tagColor),
            const SizedBox(width: 8),
            Text(subtitle,
                style: const TextStyle(color: _kTextFaint, fontSize: 10)),
          ],
        ),
        const SizedBox(height: 6),
        if (results.isEmpty)
          const _IpCard(info: null)
        else
          Column(
            children: [
              for (int i = 0; i < results.length; i++) ...[
                if (i > 0) const SizedBox(height: 6),
                _IpCard(info: results[i]),
              ],
            ],
          ),
      ],
    );
  }
}

class _IpCard extends StatelessWidget {
  const _IpCard({this.info});
  final _IpInfo? info;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final resolved = info != null;
    final badgeColor = resolved ? _kConnected : _kTextFaint;
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: _kBg,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: _kBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  info?.source ?? '—',
                  style: const TextStyle(
                      color: _kTextFaint,
                      fontSize: 10,
                      fontWeight: FontWeight.w500),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: badgeColor.withAlpha(20),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: badgeColor.withAlpha(100)),
                ),
                child: Text(
                  resolved ? l10n.ipResolved : l10n.ipFailed,
                  style: TextStyle(
                      color: badgeColor,
                      fontSize: 9,
                      fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
          if (resolved) ...[
            const SizedBox(height: 6),
            Text(
              info!.ip,
              style: const TextStyle(
                  color: _kTextHi,
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.3),
            ),
            const SizedBox(height: 2),
            Text(
              info!.location,
              style: const TextStyle(color: _kTextMuted, fontSize: 11),
            ),
          ],
        ],
      ),
    );
  }
}

class _SiteCheckRow extends StatelessWidget {
  const _SiteCheckRow({required this.result});
  final _SiteCheckResult result;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final tone = result.ok ? _kConnected : _kError;
    return Padding(
      padding: const EdgeInsets.only(bottom: 7),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
        decoration: BoxDecoration(
          color: _kBg,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: _kBorder),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    result.name,
                    style: const TextStyle(
                        color: _kTextHi,
                        fontSize: 13,
                        fontWeight: FontWeight.w600),
                  ),
                ),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                    color: tone.withAlpha(20),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: tone.withAlpha(100)),
                  ),
                  child: Text(
                    result.ok ? l10n.siteStatusOk : l10n.siteStatusError,
                    style: TextStyle(
                        color: tone, fontSize: 10, fontWeight: FontWeight.w600),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 2),
            Text(
              result.description,
              style: const TextStyle(color: _kTextFaint, fontSize: 11),
            ),
            if (result.ok) ...[
              const SizedBox(height: 5),
              Row(
                children: [
                  if (result.latencyMs != null) ...[
                    Text(
                      '${result.latencyMs} ms',
                      style: const TextStyle(
                          color: _kTextMuted,
                          fontSize: 12,
                          fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(width: 10),
                  ],
                  if (result.dnsLabel != null)
                    Expanded(
                      child: Text(
                        'DNS → ${result.dnsLabel}',
                        style:
                            const TextStyle(color: _kTextFaint, fontSize: 11),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
              ),
            ],
            if (!result.ok && result.error != null) ...[
              const SizedBox(height: 4),
              Text(
                result.error!,
                style:
                    const TextStyle(color: _kError, fontSize: 11, height: 1.3),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _BrowserDnsPane extends StatelessWidget {
  const _BrowserDnsPane({required this.snapshot});

  final _BrowserDnsSnapshot snapshot;

  Widget _dot(bool ok) => Container(
        width: 6,
        height: 6,
        margin: const EdgeInsets.only(top: 3),
        decoration: BoxDecoration(
          color: ok ? _kConnected : _kError,
          shape: BoxShape.circle,
        ),
      );

  Widget _checkRow(
      {required bool ok, required String label, required String detail}) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        _dot(ok),
        const SizedBox(width: 8),
        Expanded(
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(label,
                style: const TextStyle(
                    color: _kTextHi,
                    fontSize: 12,
                    fontWeight: FontWeight.w600)),
            const SizedBox(height: 1),
            Text(detail,
                style: const TextStyle(color: _kTextMuted, fontSize: 11)),
          ]),
        ),
      ]),
    );
  }

  Widget _domainRow(BuildContext context, _DnsDomainResult d, bool expectFakeIp,
      AppLocalizations l10n) {
    final hasFakeIp = d.ips.any(_isFakeIp);
    final hasRealIp = d.ips.any((ip) => !_isFakeIp(ip));

    final bool ok;
    final String ipText;
    final String? tag;

    if (d.ips.isEmpty) {
      ok = false;
      ipText = l10n.dnsFailed;
      tag = null;
    } else if (expectFakeIp) {
      ok = hasFakeIp;
      ipText = d.ips.first;
      tag = hasFakeIp ? l10n.dnsFakeIpActive : null;
    } else {
      ok = hasRealIp;
      ipText =
          d.ips.firstWhere((ip) => !_isFakeIp(ip), orElse: () => d.ips.first);
      tag = hasRealIp ? l10n.dnsRealIp : null;
    }

    final tagColor = ok ? _kConnected : _kError;

    return Padding(
      padding: const EdgeInsets.only(bottom: 5),
      child: Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
        _dot(ok),
        const SizedBox(width: 8),
        Expanded(
          child: Row(children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(d.domain,
                      style: const TextStyle(
                          color: _kTextHi,
                          fontSize: 11,
                          fontWeight: FontWeight.w500)),
                  Text(ipText,
                      style: const TextStyle(color: _kTextMuted, fontSize: 10)),
                ],
              ),
            ),
            if (tag != null)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                decoration: BoxDecoration(
                  color: tagColor.withAlpha(20),
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: tagColor.withAlpha(100)),
                ),
                child: Text(tag,
                    style: TextStyle(
                        color: tagColor,
                        fontSize: 9,
                        fontWeight: FontWeight.w600)),
              ),
          ]),
        ),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final tone = snapshot.healthy ? _kConnected : _kError;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: _kBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: _kBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // ── Header ──────────────────────────────────────────
          Row(children: [
            Expanded(
              child: Text(l10n.browserDnsPathLabel,
                  style: const TextStyle(
                      color: _kTextHi,
                      fontSize: 14,
                      fontWeight: FontWeight.w600)),
            ),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
              decoration: BoxDecoration(
                color: tone.withAlpha(16),
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: tone.withAlpha(120)),
              ),
              child: Text(
                snapshot.healthy ? l10n.statusHealthy : l10n.statusRisk,
                style: TextStyle(
                    color: tone, fontSize: 11, fontWeight: FontWeight.w600),
              ),
            ),
          ]),
          const SizedBox(height: 10),

          // ── Private DNS ──────────────────────────────────────
          _checkRow(
            ok: snapshot.privateDnsOk,
            label: l10n.checkPrivateDns,
            detail: snapshot.privateDnsDetail,
          ),
          const SizedBox(height: 4),

          // ── Per-domain DNS groups ────────────────────────────
          ...snapshot.dnsGroups.map((group) => Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 8, bottom: 5),
                    child: Text(group.label,
                        style: const TextStyle(
                            color: _kTextMuted,
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                            letterSpacing: 0.3)),
                  ),
                  ...group.domains.map(
                      (d) => _domainRow(context, d, group.expectFakeIp, l10n)),
                ],
              )),

          const SizedBox(height: 6),

          // ── Proxy chain ──────────────────────────────────────
          _checkRow(
            ok: snapshot.proxyChainOk,
            label: l10n.checkProxyChain,
            detail: snapshot.proxyChainDetail,
          ),
          const SizedBox(height: 6),

          // ── Summary box ──────────────────────────────────────
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
            decoration: BoxDecoration(
              color: tone.withAlpha(12),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: tone.withAlpha(80)),
            ),
            child: Text(snapshot.summary,
                style: const TextStyle(
                    color: _kTextHi, fontSize: 12, height: 1.4)),
          ),
        ],
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────
// Tab 2 — Routes (proxy groups)
// ─────────────────────────────────────────────────────────────
class _ProxiesTab extends StatefulWidget {
  const _ProxiesTab({
    required this.customProxyGroups,
    required this.nodes,
    required this.selectedNode,
    required this.proxyNowMap,
    required this.vpnRunning,
    required this.onGroupSwitch,
    required this.onRefresh,
    required this.onSelect,
    this.hideNodeDetails = false,
  });

  final List<Map<String, dynamic>> customProxyGroups;
  final List<ProxyNode> nodes;
  final ProxyNode? selectedNode;
  final Map<String, String> proxyNowMap;
  final bool vpnRunning;
  final Future<void> Function(String group, String member) onGroupSwitch;
  final Future<void> Function() onRefresh;
  final ValueChanged<ProxyNode> onSelect;
  final bool hideNodeDetails;

  @override
  State<_ProxiesTab> createState() => _ProxiesTabState();
}

class _ProxiesTabState extends State<_ProxiesTab> {
  @override
  void initState() {
    super.initState();
    if (widget.vpnRunning) {
      WidgetsBinding.instance.addPostFrameCallback((_) => widget.onRefresh());
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final groups = widget.customProxyGroups;

    return SafeArea(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 20, 24, 16),
            child: Row(
              children: [
                Text(l10n.proxiesTitle,
                    style: const TextStyle(
                        color: _kTextHi,
                        fontSize: 24,
                        fontWeight: FontWeight.bold,
                        letterSpacing: -0.5)),
                const Spacer(),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  decoration: BoxDecoration(
                    color: _kBrand.withAlpha(18),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: _kBrand.withAlpha(55)),
                  ),
                  child: Text(
                    groups.isNotEmpty
                        ? '${groups.length} groups'
                        : l10n.nodesCount(widget.nodes.length),
                    style: const TextStyle(
                        color: _kBrand,
                        fontSize: 12,
                        fontWeight: FontWeight.w600),
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: groups.isEmpty
                ? _buildFlatNodeList(l10n)
                : RefreshIndicator(
                    onRefresh: widget.onRefresh,
                    color: _kBrand,
                    child: ListView.separated(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                      itemCount: groups.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 10),
                      itemBuilder: (context, i) {
                        final g = groups[i];
                        final name = (g['name'] as String?) ?? '';
                        final type =
                            ((g['type'] as String?) ?? '').toLowerCase();
                        final members =
                            (g['proxies'] as List?)?.cast<String>() ?? [];
                        return _ProxyGroupCard(
                          name: name,
                          type: type,
                          members: members,
                          currentNow: widget.proxyNowMap[name],
                          vpnRunning: widget.vpnRunning,
                          initiallyExpanded: i == 0,
                          onMemberTap: type == 'select'
                              ? (member) =>
                                  unawaited(widget.onGroupSwitch(name, member))
                              : null,
                        );
                      },
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildFlatNodeList(AppLocalizations l10n) {
    final nodes = widget.nodes;
    final selectedNode = widget.selectedNode;
    if (nodes.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 72,
              height: 72,
              decoration: BoxDecoration(
                color: _kBrand.withAlpha(15),
                shape: BoxShape.circle,
                border: Border.all(color: _kBrand.withAlpha(40)),
              ),
              child: const Icon(Icons.cloud_off_outlined,
                  size: 34, color: _kBrand),
            ),
            const SizedBox(height: 16),
            Text(l10n.noNodesYet,
                style: const TextStyle(
                    color: _kTextHi,
                    fontSize: 16,
                    fontWeight: FontWeight.w600)),
            const SizedBox(height: 6),
            Text(l10n.noNodesHint,
                textAlign: TextAlign.center,
                style: const TextStyle(
                    color: _kTextMuted, height: 1.5, fontSize: 13)),
          ],
        ),
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      itemCount: nodes.length,
      separatorBuilder: (_, __) => const SizedBox(height: 6),
      itemBuilder: (context, i) {
        final node = nodes[i];
        final selected = node == selectedNode;
        return InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: () => widget.onSelect(node),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 200),
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            decoration: BoxDecoration(
              gradient: selected
                  ? LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [_kBrand.withAlpha(28), _kCard],
                    )
                  : null,
              color: selected ? null : _kCard,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(
                color: selected ? _kBrand.withAlpha(120) : _kBorder,
                width: selected ? 1.5 : 1,
              ),
              boxShadow: selected
                  ? [
                      BoxShadow(
                          color: _kBrand.withAlpha(30),
                          blurRadius: 12,
                          spreadRadius: 0)
                    ]
                  : null,
            ),
            child: Row(
              children: [
                Container(
                  width: 36,
                  height: 36,
                  decoration: BoxDecoration(
                    color: _kBrand.withAlpha(selected ? 30 : 18),
                    borderRadius: BorderRadius.circular(9),
                    border: Border.all(
                        color: _kBrand.withAlpha(selected ? 80 : 40)),
                  ),
                  child: Icon(Icons.language,
                      color: selected ? _kBrand : _kTextMuted, size: 18),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(node.name,
                          style: const TextStyle(
                              color: _kTextHi,
                              fontWeight: FontWeight.w600,
                              fontSize: 14)),
                      if (!widget.hideNodeDetails) ...[
                        const SizedBox(height: 2),
                        Text(
                            '${node.type.toUpperCase()} · ${node.server}:${node.port}',
                            style: const TextStyle(
                                color: _kTextMuted, fontSize: 12)),
                      ],
                    ],
                  ),
                ),
                if (selected)
                  Container(
                    width: 22,
                    height: 22,
                    decoration: BoxDecoration(
                      color: _kBrand.withAlpha(30),
                      shape: BoxShape.circle,
                      border: Border.all(color: _kBrand.withAlpha(100)),
                    ),
                    child: const Icon(Icons.check, color: _kBrand, size: 13),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}

// ─────────────────────────────────────────────────────────────
// Proxy group card (one per group in the Routes tab)
// ─────────────────────────────────────────────────────────────
class _ProxyGroupCard extends StatelessWidget {
  const _ProxyGroupCard({
    required this.name,
    required this.type,
    required this.members,
    required this.vpnRunning,
    this.currentNow,
    this.initiallyExpanded = false,
    this.onMemberTap,
  });

  final String name;
  final String type;
  final List<String> members;
  final String? currentNow;
  final bool vpnRunning;
  final bool initiallyExpanded;
  final void Function(String member)? onMemberTap;

  @override
  Widget build(BuildContext context) {
    final isAuto = type == 'url-test' || type == 'fallback';
    final typeLabel = isAuto ? 'AUTO' : 'SELECT';
    final typeColor = isAuto ? const Color(0xFF64B5F6) : _kBrand;
    final nowText = currentNow ?? (vpnRunning ? '…' : '—');
    final cardShape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(16),
      side: const BorderSide(color: _kBorder),
    );

    return Material(
      color: _kCard,
      shape: cardShape,
      clipBehavior: Clip.antiAlias,
      child: Theme(
        data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
        child: ExpansionTile(
          initiallyExpanded: initiallyExpanded,
          shape: cardShape,
          collapsedShape: cardShape,
          clipBehavior: Clip.antiAlias,
          tilePadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
          childrenPadding: EdgeInsets.zero,
          title: Row(
            children: [
              Expanded(
                child: Text(name,
                    style: const TextStyle(
                        color: _kTextHi,
                        fontWeight: FontWeight.w600,
                        fontSize: 15)),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: typeColor.withAlpha(22),
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: typeColor.withAlpha(70)),
                ),
                child: Text(typeLabel,
                    style: TextStyle(
                        color: typeColor,
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.5)),
              ),
            ],
          ),
          subtitle: Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Text(nowText,
                style: TextStyle(
                    color: currentNow != null ? _kBrand : _kTextMuted,
                    fontSize: 12,
                    fontWeight: FontWeight.w500)),
          ),
          children: [
            const Divider(height: 1, thickness: 1, color: _kBorder),
            ...members.map((member) => _GroupMemberTile(
                  member: member,
                  isCurrent: member == currentNow,
                  canTap: onMemberTap != null,
                  onTap:
                      onMemberTap != null ? () => onMemberTap!(member) : null,
                )),
          ],
        ),
      ),
    );
  }
}

class _GroupMemberTile extends StatelessWidget {
  const _GroupMemberTile({
    required this.member,
    required this.isCurrent,
    required this.canTap,
    this.onTap,
  });

  final String member;
  final bool isCurrent;
  final bool canTap;
  final VoidCallback? onTap;

  static IconData _icon(String name) {
    if (name == 'DIRECT') return Icons.swap_horiz;
    if (name == 'REJECT') return Icons.block_outlined;
    if (name.contains('自动') || name.toLowerCase().contains('auto')) {
      return Icons.auto_awesome_outlined;
    }
    return Icons.language_outlined;
  }

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
        decoration: BoxDecoration(
          color: isCurrent ? _kBrand.withAlpha(10) : Colors.transparent,
          border: const Border(top: BorderSide(color: _kBorder, width: 0.5)),
        ),
        child: Row(
          children: [
            Container(
              width: 30,
              height: 30,
              decoration: BoxDecoration(
                color: isCurrent ? _kBrand.withAlpha(25) : _kBg,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                    color: isCurrent ? _kBrand.withAlpha(90) : _kBorder),
              ),
              child: Icon(_icon(member),
                  size: 15, color: isCurrent ? _kBrand : _kTextMuted),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(member,
                  style: TextStyle(
                      color: isCurrent ? _kTextHi : _kTextMuted,
                      fontWeight:
                          isCurrent ? FontWeight.w600 : FontWeight.normal,
                      fontSize: 14)),
            ),
            if (isCurrent)
              const Icon(Icons.check_circle_outline, color: _kBrand, size: 18)
            else if (canTap)
              Icon(Icons.chevron_right,
                  color: _kBorder.withAlpha(180), size: 18),
          ],
        ),
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────
// Tab 3 — Subscriptions
// ─────────────────────────────────────────────────────────────
typedef _OnImported = void Function(ParsedSubscription parsed,
    {String url, String nickname});
typedef _OnSubActivated = void Function(Subscription sub);
typedef _OnSubDeleted = void Function(Subscription sub);
typedef _OnSubRegenerate = Future<_NodeImportActionResult> Function(
    Subscription sub);
typedef _OnMergeParsedNodes = Future<_NodeImportActionResult>
    Function(ParsedSubscription parsed, {required String targetSubscriptionId});
typedef _OnCreateStandardSubFromParsed = Future<_NodeImportActionResult>
    Function(ParsedSubscription parsed, {required String nickname});

class _NodeImportActionResult {
  const _NodeImportActionResult({
    required this.success,
    required this.message,
  });

  final bool success;
  final String message;
}

enum _SubscriptionPanel {
  mySubscriptions,
  importUrl,
  importNodes,
}

class _SubscriptionsTab extends StatefulWidget {
  const _SubscriptionsTab({
    required this.onImported,
    required this.subscriptions,
    required this.standardLocalSubscriptions,
    required this.activeSubId,
    required this.onActivate,
    required this.onDelete,
    required this.onRegenerate,
    required this.onMergeParsedNodes,
    required this.onCreateStandardFromParsed,
  });
  final _OnImported onImported;
  final List<Subscription> subscriptions;
  final List<Subscription> standardLocalSubscriptions;
  final String? activeSubId;
  final _OnSubActivated onActivate;
  final _OnSubDeleted onDelete;
  final _OnSubRegenerate onRegenerate;
  final _OnMergeParsedNodes onMergeParsedNodes;
  final _OnCreateStandardSubFromParsed onCreateStandardFromParsed;

  @override
  State<_SubscriptionsTab> createState() => _SubscriptionsTabState();
}

class _SubscriptionsTabState extends State<_SubscriptionsTab> {
  final _urlController = TextEditingController();
  final _pasteController = TextEditingController();
  final _newSubNameController = TextEditingController();
  _SubscriptionPanel _panel = _SubscriptionPanel.importUrl;
  String? _targetStandardSubId;
  bool _loading = false;
  bool _pasteLoading = false;
  String? _message;
  String? _pasteMessage;
  bool _success = false;
  bool _pasteSuccess = false;

  @override
  void initState() {
    super.initState();
    SubscriptionStore.loadUrl().then((url) {
      if (url.isNotEmpty && mounted) setState(() => _urlController.text = url);
    });
  }

  @override
  void dispose() {
    _urlController.dispose();
    _pasteController.dispose();
    _newSubNameController.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant _SubscriptionsTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    final exists = widget.standardLocalSubscriptions
        .any((s) => s.id == _targetStandardSubId);
    if (!exists) {
      _targetStandardSubId = null;
    }
  }

  static const _httpChannel = MethodChannel('com.clashforge.mobile/http');

  // Uses the platform networking stack (Android: Cronet for a Chrome JA3
  // fingerprint; iOS: URLSession for a Safari fingerprint) to improve
  // compatibility with subscription endpoints that reject non-browser TLS.
  Future<(int, String)> _fetchUrlNative(String url) async {
    final result = await _httpChannel.invokeMapMethod<String, dynamic>(
        'fetchUrl', {'url': url, 'timeoutMs': 15000});
    return (result!['status'] as int, result['body'] as String);
  }

  Future<(int, String)> _fetchUrlDart(String url) async {
    final response =
        await http.get(Uri.parse(url)).timeout(const Duration(seconds: 15));
    return (response.statusCode, response.body);
  }

  Future<(int, String)> _fetchUrlWithFallback(String url) async {
    if (!Platform.isAndroid && !Platform.isIOS) {
      return _fetchUrlDart(url);
    }
    try {
      return await _fetchUrlNative(url);
    } on PlatformException catch (e) {
      AppLogger.instance.warn(
        'subscription',
        'Native fetch failed, fallback to Dart',
        fields: {'code': e.code, 'message': e.message ?? ''},
      );
      return _fetchUrlDart(url);
    }
  }

  Future<void> _import() async {
    final input = _urlController.text.trim();
    if (input.isEmpty) return;
    final logger = AppLogger.instance;
    setState(() {
      _loading = true;
      _message = null;
    });
    try {
      String content = input;

      if (input.startsWith('http://') || input.startsWith('https://')) {
        logger.info('subscription', 'Fetching URL',
            fields: {'url': _redactSubscriptionUrl(input)});
        final (statusCode, body) = await _fetchUrlWithFallback(input);
        logger.info('subscription', 'Fetch response',
            fields: {'status': statusCode, 'bytes': body.length});
        if (statusCode != 200) {
          if (!mounted) return;
          setState(() {
            _loading = false;
            _success = false;
            _message = AppLocalizations.of(context).fetchFailed(statusCode);
          });
          return;
        }
        content = body;
      }

      final parsed = SubscriptionParser.parse(content);
      logger.info('subscription', 'Parsed nodes', fields: {
        'count': parsed.proxies.length,
        'has_custom_rules': parsed.hasCustomRules
      });
      if (parsed.proxies.isEmpty) {
        logger.warn('subscription', 'No nodes parsed');
      }

      final existingNames = widget.subscriptions.map((s) => s.nickname).toSet();
      final defaultName = input.startsWith('http')
          ? _HomeScreenState.nicknameForUrl(input, existingNames)
          : await SubscriptionStore.generateDefaultNickname();
      if (!mounted) return;
      final nickname = await _showNicknameDialog(defaultName);
      if (!mounted) return;
      if (nickname == null) {
        setState(() {
          _loading = false;
          _success = false;
          _message = null;
        });
        return;
      }

      widget.onImported(parsed,
          url: input.startsWith('http') ? input : '', nickname: nickname);
      if (!mounted) return;
      setState(() {
        _loading = false;
        _success = true;
        _message = AppLocalizations.of(context)
            .importedNodes(parsed.proxies.length, nickname);
      });
    } catch (e) {
      logger.error('subscription', 'Import error: $e');
      if (!mounted) return;
      setState(() {
        _loading = false;
        _success = false;
        _message = AppLocalizations.of(context).connError(e.toString());
      });
    }
  }

  Future<void> _importFromPaste() async {
    final rawContent = _pasteController.text;
    final cleanedContent = SubscriptionParser.sanitizeInput(rawContent);
    final content = cleanedContent.trim();
    if (content.isEmpty) return;
    if (cleanedContent != rawContent) {
      _pasteController.value = TextEditingValue(
        text: cleanedContent,
        selection: TextSelection.collapsed(offset: cleanedContent.length),
      );
    }
    final logger = AppLogger.instance;
    setState(() {
      _pasteLoading = true;
      _pasteMessage = null;
    });
    try {
      final parsed = SubscriptionParser.parse(content);
      logger.info('subscription', 'Parsed pasted nodes', fields: {
        'count': parsed.proxies.length,
        'has_custom_rules': parsed.hasCustomRules
      });
      if (parsed.proxies.isEmpty) {
        if (!mounted) return;
        setState(() {
          _pasteLoading = false;
          _pasteSuccess = false;
          _pasteMessage = AppLocalizations.of(context).noValidNodes;
        });
        return;
      }

      final targetExists = _targetStandardSubId != null &&
          widget.standardLocalSubscriptions
              .any((s) => s.id == _targetStandardSubId);
      _NodeImportActionResult result;
      if (targetExists) {
        result = await widget.onMergeParsedNodes(
          parsed,
          targetSubscriptionId: _targetStandardSubId!,
        );
      } else {
        var nickname = _newSubNameController.text.trim();
        if (nickname.isEmpty) {
          nickname = await SubscriptionStore.generateDefaultNickname();
        }
        result = await widget.onCreateStandardFromParsed(
          parsed,
          nickname: nickname,
        );
      }

      if (!mounted) return;
      setState(() {
        _pasteLoading = false;
        _pasteSuccess = result.success;
        _pasteMessage = result.message;
        if (result.success) {
          _pasteController.clear();
          if (_targetStandardSubId == null) {
            _newSubNameController.clear();
          }
        }
      });
    } catch (e) {
      logger.error('subscription', 'Paste import error: $e');
      if (!mounted) return;
      setState(() {
        _pasteLoading = false;
        _pasteSuccess = false;
        _pasteMessage = AppLocalizations.of(context).parseFailedMsg(e);
      });
    }
  }

  void _clearPastedNodeInput() {
    if (_pasteLoading || _pasteController.text.isEmpty) return;
    setState(() {
      _pasteController.clear();
      _pasteMessage = null;
    });
  }

  void _sanitizePastedNodeInput({bool showFeedback = true}) {
    if (_pasteLoading) return;
    final raw = _pasteController.text;
    if (raw.trim().isEmpty) return;
    final cleaned = SubscriptionParser.sanitizeInput(raw);
    final changed = cleaned != raw;
    if (changed) {
      _pasteController.value = TextEditingValue(
        text: cleaned,
        selection: TextSelection.collapsed(offset: cleaned.length),
      );
    }
    if (!showFeedback) {
      if (changed) setState(() {});
      return;
    }
    setState(() {
      _pasteSuccess = true;
      _pasteMessage = changed ? '已完成格式化清理' : '内容已是规范格式';
    });
  }

  String _redactSubscriptionUrl(String raw) {
    try {
      final uri = Uri.parse(raw);
      if (!uri.hasQuery) return raw;
      final redactedQuery = <String, String>{};
      for (final entry in uri.queryParameters.entries) {
        final key = entry.key.toLowerCase();
        if (key.contains('token') ||
            key.contains('key') ||
            key.contains('secret')) {
          redactedQuery[entry.key] = '***';
        } else {
          redactedQuery[entry.key] = entry.value;
        }
      }
      return uri.replace(queryParameters: redactedQuery).toString();
    } catch (_) {
      return raw;
    }
  }

  Future<String?> _showNicknameDialog(String defaultName) {
    final controller = TextEditingController(text: defaultName);
    final l10n = AppLocalizations.of(context);
    return showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.subNameDialogTitle),
        content: TextField(
          controller: controller,
          autofocus: false,
          style: const TextStyle(color: _kTextHi, fontSize: 14),
          decoration: InputDecoration(
            hintText: l10n.subNameHint,
            hintStyle: const TextStyle(color: _kTextFaint),
            filled: true,
            fillColor: _kBg,
            contentPadding:
                const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
                borderSide: const BorderSide(color: _kBorder)),
            enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
                borderSide: const BorderSide(color: _kBorder)),
            focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
                borderSide: const BorderSide(color: _kBrand)),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(l10n.btnCancel,
                style: const TextStyle(color: _kTextMuted)),
          ),
          FilledButton(
            key: const Key('save_nickname'),
            style: FilledButton.styleFrom(
              backgroundColor: _kBrand,
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8)),
            ),
            onPressed: () {
              final name = controller.text.trim();
              Navigator.pop(ctx, name.isEmpty ? defaultName : name);
            },
            child: Text(l10n.btnSave),
          ),
        ],
      ),
    );
  }

  String _domainLabel(String url) {
    if (url.isEmpty) return '';
    try {
      final host = Uri.parse(url).host;
      return host.isEmpty ? '' : ' · $host';
    } catch (_) {
      return '';
    }
  }

  static String _fmtDate(DateTime dt) {
    const months = [
      'Jan',
      'Feb',
      'Mar',
      'Apr',
      'May',
      'Jun',
      'Jul',
      'Aug',
      'Sep',
      'Oct',
      'Nov',
      'Dec',
    ];
    return '${months[dt.month - 1]} ${dt.day}';
  }

  Future<void> _confirmDelete(Subscription sub) async {
    final l10n = AppLocalizations.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.deleteSubTitle),
        content: Text(l10n.deleteSubContent(sub.nickname)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(l10n.btnCancel,
                style: const TextStyle(color: _kTextMuted)),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: _kError,
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8)),
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(l10n.btnDelete),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) widget.onDelete(sub);
  }

  bool _regenerating = false;

  Future<void> _regenerateConfig(Subscription sub) async {
    if (_regenerating) return;
    setState(() => _regenerating = true);
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(const SnackBar(
        content: Text('正在重新生成配置…'),
        duration: Duration(seconds: 10),
      ));
    final result = await widget.onRegenerate(sub);
    if (!mounted) return;
    setState(() => _regenerating = false);
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(
        content: Text(result.message),
        duration: const Duration(seconds: 3),
      ));
  }

  Widget _buildSubCard(Subscription sub) {
    final isActive = sub.id == widget.activeSubId;
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      decoration: BoxDecoration(
        color: _kCard,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: isActive ? _kBrand.withAlpha(200) : _kBorder,
          width: isActive ? 1.5 : 1,
        ),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: isActive ? null : () => widget.onActivate(sub),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        if (isActive)
                          Container(
                            width: 7,
                            height: 7,
                            margin: const EdgeInsets.only(right: 6),
                            decoration: const BoxDecoration(
                              color: _kBrand,
                              shape: BoxShape.circle,
                            ),
                          ),
                        Flexible(
                          child: Text(
                            sub.nickname,
                            style: const TextStyle(
                                color: _kTextHi,
                                fontWeight: FontWeight.w600,
                                fontSize: 14),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        if (isActive) ...[
                          const SizedBox(width: 8),
                          Builder(builder: (ctx) {
                            final l10n = AppLocalizations.of(ctx);
                            return Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 7, vertical: 2),
                              decoration: BoxDecoration(
                                color: _kBrand.withAlpha(30),
                                borderRadius: BorderRadius.circular(4),
                                border:
                                    Border.all(color: _kBrand.withAlpha(80)),
                              ),
                              child: Text(l10n.activeLabel,
                                  style: const TextStyle(
                                      color: _kBrand,
                                      fontSize: 10,
                                      fontWeight: FontWeight.w600)),
                            );
                          }),
                        ],
                      ],
                    ),
                    const SizedBox(height: 4),
                    Builder(builder: (ctx) {
                      final l10n = AppLocalizations.of(ctx);
                      return Text(
                        () {
                          final nodes = l10n.nodesCountSub(sub.nodes.length);
                          final domain = (sub.isBuiltIn || sub.isBundled)
                              ? ''
                              : _domainLabel(sub.url);
                          final date = _fmtDate(sub.importedAt);
                          final dateLabel = sub.isBundled
                              ? l10n.bundledAtLabel(date)
                              : l10n.importedAtLabel(date);
                          return '$nodes$domain · $dateLabel';
                        }(),
                        style:
                            const TextStyle(color: _kTextFaint, fontSize: 12),
                      );
                    }),
                  ],
                ),
              ),
              if (!isActive) ...[
                const SizedBox(width: 8),
                Builder(builder: (ctx) {
                  final l10n = AppLocalizations.of(ctx);
                  return TextButton(
                    onPressed: () => widget.onActivate(sub),
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 6),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      foregroundColor: _kBrand,
                    ),
                    child: Text(l10n.btnSwitch,
                        style: const TextStyle(
                            fontSize: 13, fontWeight: FontWeight.w600)),
                  );
                }),
              ],
              IconButton(
                icon: _regenerating
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                            strokeWidth: 2, color: _kTextFaint),
                      )
                    : const Icon(Icons.refresh, color: _kTextFaint, size: 18),
                tooltip: '重新生成配置',
                onPressed: _regenerating ? null : () => _regenerateConfig(sub),
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
              ),
              IconButton(
                icon: const Icon(Icons.delete_outline,
                    color: _kTextFaint, size: 18),
                onPressed: () => _confirmDelete(sub),
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildPanelSwitcher() {
    Widget item({
      required _SubscriptionPanel panel,
      required IconData icon,
      required String label,
    }) {
      final selected = _panel == panel;
      return Expanded(
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: () => setState(() => _panel = panel),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOut,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
            decoration: BoxDecoration(
              color: selected ? _kBrand.withAlpha(26) : Colors.transparent,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: selected ? _kBrand.withAlpha(120) : Colors.transparent,
              ),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 14, color: selected ? _kBrand : _kTextMuted),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    label,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: selected ? _kTextHi : _kTextMuted,
                      fontSize: 12,
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(6),
      decoration: BoxDecoration(
        color: _kCard,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: _kBorder),
      ),
      child: Row(
        children: [
          item(
            panel: _SubscriptionPanel.mySubscriptions,
            icon: Icons.folder_copy_outlined,
            label: '我的订阅',
          ),
          const SizedBox(width: 6),
          item(
            panel: _SubscriptionPanel.importUrl,
            icon: Icons.cloud_download_outlined,
            label: '导入机场订阅',
          ),
          const SizedBox(width: 6),
          item(
            panel: _SubscriptionPanel.importNodes,
            icon: Icons.merge_type_outlined,
            label: '导入节点',
          ),
        ],
      ),
    );
  }

  Widget _buildSectionIntro({
    required IconData icon,
    required Color accent,
    required String eyebrow,
    required String title,
    required String description,
  }) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: _kCard,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: _kBorder),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 30,
            height: 30,
            decoration: BoxDecoration(
              color: accent.withAlpha(22),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: accent.withAlpha(70)),
            ),
            child: Icon(icon, size: 16, color: accent),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  eyebrow,
                  style: const TextStyle(
                    color: _kTextFaint,
                    fontSize: 11,
                    letterSpacing: 0.9,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  title,
                  style: const TextStyle(
                    color: _kTextHi,
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  description,
                  style: const TextStyle(
                      color: _kTextMuted, fontSize: 12, height: 1.45),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildResultBanner({
    required bool success,
    required String message,
    double fontSize = 13,
    Key? bannerKey,
  }) {
    return AnimatedContainer(
      key: bannerKey,
      duration: const Duration(milliseconds: 250),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: (success ? _kConnected : _kError).withAlpha(15),
        borderRadius: BorderRadius.circular(12),
        border:
            Border.all(color: (success ? _kConnected : _kError).withAlpha(70)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            success ? Icons.check_circle_outline : Icons.error_outline,
            color: success ? _kConnected : _kError,
            size: 18,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              message,
              style: TextStyle(
                color: success ? _kConnected : _kError,
                fontSize: fontSize,
                height: 1.4,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMySubscriptionsPanel(AppLocalizations l10n) {
    Subscription? activeSub;
    for (final sub in widget.subscriptions) {
      if (sub.id == widget.activeSubId) {
        activeSub = sub;
        break;
      }
    }

    return Column(
      key: const ValueKey('panel_my_subscriptions'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _buildSectionIntro(
          icon: Icons.folder_copy_outlined,
          accent: _kBrand,
          eyebrow: '订阅管理',
          title: '统一管理本地订阅与生效配置',
          description: '在这里切换当前生效订阅、删除历史订阅，并查看标准订阅数量。',
        ),
        const SizedBox(height: 14),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            color: _kCard,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: _kBorder),
          ),
          child: Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              _StatBadge(
                icon: Icons.inventory_2_outlined,
                label: '总订阅',
                value: '${widget.subscriptions.length}',
              ),
              _StatBadge(
                icon: Icons.verified_outlined,
                label: '标准订阅',
                value: '${widget.standardLocalSubscriptions.length}',
              ),
              _StatBadge(
                icon: Icons.flash_on_outlined,
                label: '当前生效',
                value: activeSub?.nickname ?? '未选择',
                maxWidth: 170,
              ),
            ],
          ),
        ),
        if (widget.subscriptions.isEmpty) ...[
          const SizedBox(height: 14),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: _kCard,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: _kBorder),
            ),
            child: const Text(
              '暂无本地订阅，请切换到“导入机场订阅”或“导入节点”创建。',
              style: TextStyle(color: _kTextMuted, fontSize: 13, height: 1.45),
            ),
          ),
        ] else ...[
          const SizedBox(height: 18),
          Text(
            l10n.savedSubscriptions,
            style: const TextStyle(
              color: _kTextMuted,
              fontSize: 12,
              letterSpacing: 0.8,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 12),
          ...widget.subscriptions.map(_buildSubCard),
        ],
      ],
    );
  }

  Widget _buildUrlImportPanel(AppLocalizations l10n) {
    return Column(
      key: const ValueKey('panel_import_url'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _buildSectionIntro(
          icon: Icons.cloud_download_outlined,
          accent: _kBrand,
          eyebrow: '机场订阅',
          title: '导入第三方机场提供的订阅链接',
          description: '保持原有导入流程不变，适用于常见的一键订阅地址。',
        ),
        const SizedBox(height: 14),
        Container(
          padding: const EdgeInsets.all(20),
          decoration: BoxDecoration(
            gradient: const LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [_kCardGrad, _kCard],
            ),
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: _kBorder),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    width: 32,
                    height: 32,
                    decoration: BoxDecoration(
                      color: _kBrand.withAlpha(22),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: _kBrand.withAlpha(60)),
                    ),
                    child: const Icon(Icons.link, color: _kBrand, size: 17),
                  ),
                  const SizedBox(width: 10),
                  Text(
                    l10n.subscriptionUrlLabel,
                    style: const TextStyle(
                      color: _kTextFaint,
                      fontSize: 11,
                      letterSpacing: 1.2,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              TextField(
                key: const Key('subscription_url_field'),
                controller: _urlController,
                style: const TextStyle(color: _kTextHi, fontSize: 14),
                decoration: InputDecoration(
                  hintText: 'https://',
                  hintStyle: const TextStyle(color: _kTextFaint),
                  filled: true,
                  fillColor: _kBg,
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                    borderSide: const BorderSide(color: _kBorder),
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                    borderSide: const BorderSide(color: _kBorder),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                    borderSide: const BorderSide(color: _kBrand, width: 1.5),
                  ),
                  suffixIcon: _urlController.text.isNotEmpty
                      ? IconButton(
                          icon: const Icon(Icons.clear,
                              color: _kTextFaint, size: 18),
                          onPressed: () {
                            _urlController.clear();
                            setState(() {});
                          },
                        )
                      : null,
                ),
                onChanged: (_) => setState(() {}),
              ),
              const SizedBox(height: 14),
              SizedBox(
                width: double.infinity,
                height: 46,
                child: FilledButton.icon(
                  key: const Key('subscription_import_button'),
                  onPressed: _loading ? null : _import,
                  style: FilledButton.styleFrom(
                    backgroundColor: _kBrand,
                    foregroundColor: Colors.white,
                    disabledBackgroundColor: _kBrand.withAlpha(80),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(11)),
                  ),
                  icon: _loading
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.white54,
                          ),
                        )
                      : const Icon(Icons.cloud_download, size: 18),
                  label: Text(
                    _loading ? l10n.btnFetching : l10n.btnImport,
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                ),
              ),
            ],
          ),
        ),
        if (_message != null) ...[
          const SizedBox(height: 14),
          _buildResultBanner(
            success: _success,
            message: _message!,
            bannerKey: const Key('subscription_import_result_banner'),
          ),
        ],
      ],
    );
  }

  Widget _buildNodeImportPanel(AppLocalizations l10n) {
    return Column(
      key: const ValueKey('panel_import_nodes'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _buildSectionIntro(
          icon: Icons.merge_type_outlined,
          accent: _kConnected,
          eyebrow: '节点导入',
          title: '粘贴节点并合并到订阅，或直接生成新订阅',
          description: '可选“合并到已有标准订阅”，也可不选择目标并直接创建新标准订阅。',
        ),
        const SizedBox(height: 14),
        _buildNodeInjectionCard(l10n),
      ],
    );
  }

  Widget _buildNodeInjectionCard(AppLocalizations l10n) {
    final standardSubs = widget.standardLocalSubscriptions;
    final hasPasteText = _pasteController.text.trim().isNotEmpty;
    final canSubmit = !_pasteLoading && _pasteController.text.trim().isNotEmpty;
    final targetExists = _targetStandardSubId != null &&
        standardSubs.any((s) => s.id == _targetStandardSubId);

    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [_kCardGrad, _kCard],
        ),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: _kBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            '粘贴节点配置',
            style: TextStyle(
              color: _kTextFaint,
              fontSize: 11,
              letterSpacing: 1.2,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 8),
          const Text(
            '支持链接与 YAML 节点，导入后会自动写入并根据当前运行状态尝试重启服务。',
            style: TextStyle(color: _kTextMuted, fontSize: 12, height: 1.4),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: hasPasteText && !_pasteLoading
                      ? _sanitizePastedNodeInput
                      : null,
                  style: OutlinedButton.styleFrom(
                    foregroundColor: _kConnected,
                    side: BorderSide(color: _kConnected.withAlpha(120)),
                    padding: const EdgeInsets.symmetric(vertical: 11),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                  icon: const Icon(Icons.auto_fix_high_outlined, size: 16),
                  label: const Text(
                    '格式化清理',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: hasPasteText && !_pasteLoading
                      ? _clearPastedNodeInput
                      : null,
                  style: OutlinedButton.styleFrom(
                    foregroundColor: _kTextMuted,
                    side: BorderSide(color: _kBorder.withAlpha(220)),
                    padding: const EdgeInsets.symmetric(vertical: 11),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                  icon: const Icon(Icons.backspace_outlined, size: 16),
                  label: const Text(
                    '快速清空',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _pasteController,
            maxLines: 6,
            minLines: 4,
            style: const TextStyle(
              color: _kTextHi,
              fontSize: 12,
              fontFamily: 'monospace',
            ),
            decoration: InputDecoration(
              hintText:
                  'ss://...\nvmess://...\n- name: node-a\n  type: trojan\n  ...',
              hintStyle: const TextStyle(color: _kTextFaint, fontSize: 12),
              filled: true,
              fillColor: _kBg,
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
                borderSide: const BorderSide(color: _kBorder),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
                borderSide: const BorderSide(color: _kBorder),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
                borderSide: const BorderSide(color: _kConnected, width: 1.5),
              ),
            ),
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 12),
          DropdownButtonFormField<String?>(
            key: ValueKey(
                'target_sub_${targetExists ? _targetStandardSubId : 'new'}'),
            initialValue: targetExists ? _targetStandardSubId : null,
            dropdownColor: _kCard,
            borderRadius: BorderRadius.circular(12),
            menuMaxHeight: 320,
            isExpanded: true,
            iconEnabledColor: _kTextMuted,
            decoration: InputDecoration(
              labelText: '目标标准订阅（可选）',
              labelStyle: const TextStyle(color: _kTextMuted, fontSize: 12),
              filled: true,
              fillColor: _kBg,
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
                borderSide: const BorderSide(color: _kBorder),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
                borderSide: const BorderSide(color: _kBorder),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
                borderSide: const BorderSide(color: _kBrand, width: 1.3),
              ),
            ),
            items: [
              const DropdownMenuItem<String?>(
                value: null,
                child: Text(
                  '不选择，创建全新标准订阅',
                  style: TextStyle(color: _kTextHi, fontSize: 13),
                ),
              ),
              ...standardSubs.map(
                (sub) => DropdownMenuItem<String?>(
                  value: sub.id,
                  child: Text(
                    '${sub.nickname}  (${sub.nodes.length})',
                    style: const TextStyle(color: _kTextHi, fontSize: 13),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
            ],
            onChanged: (value) => setState(() => _targetStandardSubId = value),
          ),
          const SizedBox(height: 10),
          if (_targetStandardSubId == null)
            TextField(
              controller: _newSubNameController,
              style: const TextStyle(color: _kTextHi, fontSize: 13),
              decoration: InputDecoration(
                labelText: '新订阅名称（可留空自动生成）',
                labelStyle: const TextStyle(color: _kTextMuted, fontSize: 12),
                hintText: '例如：我的节点池',
                hintStyle: const TextStyle(color: _kTextFaint, fontSize: 12),
                filled: true,
                fillColor: _kBg,
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: const BorderSide(color: _kBorder),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: const BorderSide(color: _kBorder),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: const BorderSide(color: _kConnected, width: 1.3),
                ),
              ),
            )
          else
            const Text(
              '将把同名节点替换、不同名节点追加到所选标准订阅，并更新节点选择与自动选择分组。',
              style: TextStyle(color: _kTextMuted, fontSize: 12, height: 1.4),
            ),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            height: 46,
            child: FilledButton.icon(
              onPressed: canSubmit ? _importFromPaste : null,
              style: FilledButton.styleFrom(
                backgroundColor: _kConnected,
                foregroundColor: Colors.black87,
                disabledBackgroundColor: _kConnected.withAlpha(60),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(11)),
              ),
              icon: _pasteLoading
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.black54,
                      ),
                    )
                  : const Icon(Icons.bolt, size: 18),
              label: Text(
                _pasteLoading ? l10n.btnParsing : '导入并应用',
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
          ),
          if (_pasteMessage != null) ...[
            const SizedBox(height: 12),
            _buildResultBanner(
              success: _pasteSuccess,
              message: _pasteMessage!,
              fontSize: 12,
              bannerKey: const Key('subscription_node_import_result_banner'),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildPanelBody(AppLocalizations l10n) {
    switch (_panel) {
      case _SubscriptionPanel.mySubscriptions:
        return _buildMySubscriptionsPanel(l10n);
      case _SubscriptionPanel.importUrl:
        return _buildUrlImportPanel(l10n);
      case _SubscriptionPanel.importNodes:
        return _buildNodeImportPanel(l10n);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return SafeArea(
      child: ListView(
        padding: const EdgeInsets.symmetric(horizontal: 24),
        children: [
          const SizedBox(height: 20),
          Text(
            l10n.subscriptionsTitle,
            style: const TextStyle(
              color: _kTextHi,
              fontSize: 24,
              fontWeight: FontWeight.bold,
              letterSpacing: -0.5,
            ),
          ),
          const SizedBox(height: 8),
          const Text(
            '将订阅管理、机场导入、节点导入拆分为独立区域，避免操作混淆。',
            style: TextStyle(color: _kTextMuted, fontSize: 13, height: 1.35),
          ),
          const SizedBox(height: 16),
          _buildPanelSwitcher(),
          const SizedBox(height: 16),
          AnimatedSwitcher(
            duration: const Duration(milliseconds: 220),
            switchInCurve: Curves.easeOut,
            switchOutCurve: Curves.easeIn,
            child: _buildPanelBody(l10n),
          ),
          const SizedBox(height: 20),
        ],
      ),
    );
  }
}

class _StatBadge extends StatelessWidget {
  const _StatBadge({
    required this.icon,
    required this.label,
    required this.value,
    this.maxWidth,
  });

  final IconData icon;
  final String label;
  final String value;
  final double? maxWidth;

  @override
  Widget build(BuildContext context) {
    return Container(
      constraints: maxWidth == null
          ? null
          : BoxConstraints(
              maxWidth: maxWidth!,
            ),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: _kBg,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: _kBorder),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: _kTextMuted),
          const SizedBox(width: 6),
          Text(
            '$label: ',
            style: const TextStyle(
              color: _kTextMuted,
              fontSize: 11,
              fontWeight: FontWeight.w600,
            ),
          ),
          Flexible(
            child: Text(
              value,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: _kTextHi,
                fontSize: 11,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────
// Tab 4 — Settings
// ─────────────────────────────────────────────────────────────
class _SettingsTab extends StatelessWidget {
  const _SettingsTab({
    required this.nodeCount,
    required this.onLocaleChanged,
    required this.dnsStrategy,
    required this.onDnsStrategyChanged,
    required this.dnsMode,
    required this.onDnsModeChanged,
    required this.powerProfile,
    required this.onPowerProfileChanged,
    required this.vpnRoutingMode,
    required this.vpnRoutingPackages,
    required this.onAppRoutingChanged,
  });
  final int nodeCount;
  final void Function(Locale) onLocaleChanged;
  final String dnsStrategy;
  final void Function(String) onDnsStrategyChanged;
  final String dnsMode;
  final void Function(String) onDnsModeChanged;
  final PowerProfile powerProfile;
  final void Function(PowerProfile) onPowerProfileChanged;
  final String vpnRoutingMode;
  final Set<String> vpnRoutingPackages;
  final Future<AppRoutingResult> Function(String, Set<String>) onAppRoutingChanged;

  void _showLanguagePicker(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final current = Localizations.localeOf(context).languageCode;
    showModalBottomSheet(
      context: context,
      backgroundColor: _kCard,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => Padding(
        padding: const EdgeInsets.fromLTRB(24, 16, 24, 40),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Center(
              child: Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                    color: _kBorder, borderRadius: BorderRadius.circular(2)),
              ),
            ),
            const SizedBox(height: 20),
            Text(l10n.tileLanguageTitle,
                style: const TextStyle(
                    color: _kTextHi,
                    fontSize: 18,
                    fontWeight: FontWeight.bold)),
            const SizedBox(height: 16),
            _LanguageOption(
              label: l10n.langEnglish,
              selected: current == 'en',
              onTap: () {
                Navigator.pop(context);
                onLocaleChanged(const Locale('en'));
              },
            ),
            const SizedBox(height: 8),
            _LanguageOption(
              label: l10n.langChinese,
              selected: current == 'zh',
              onTap: () {
                Navigator.pop(context);
                onLocaleChanged(const Locale('zh'));
              },
            ),
          ],
        ),
      ),
    );
  }

  void _showDnsStrategyPicker(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    showModalBottomSheet(
      context: context,
      backgroundColor: _kCard,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 40),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Center(
              child: Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                    color: _kBorder, borderRadius: BorderRadius.circular(2)),
              ),
            ),
            const SizedBox(height: 20),
            Row(
              children: [
                const Icon(Icons.dns_outlined, color: _kBrand, size: 20),
                const SizedBox(width: 8),
                Text(l10n.dnsStrategySheetTitle,
                    style: const TextStyle(
                        color: _kTextHi,
                        fontSize: 18,
                        fontWeight: FontWeight.bold)),
              ],
            ),
            const SizedBox(height: 16),
            _DnsStrategyCard(
              value: 'split',
              selected: dnsStrategy == 'split',
              label: l10n.dnsStrategySplitLabel,
              badge: l10n.dnsStrategySplitBadge,
              badgeColor: _kBrand,
              description: l10n.dnsStrategySplitDesc,
              onTap: () {
                Navigator.pop(context);
                onDnsStrategyChanged('split');
              },
            ),
            const SizedBox(height: 10),
            _DnsStrategyCard(
              value: 'privacy',
              selected: dnsStrategy == 'privacy',
              label: l10n.dnsStrategyPrivacyLabel,
              badge: l10n.dnsStrategyPrivacyBadge,
              badgeColor: const Color(0xFF8B5CF6),
              description: l10n.dnsStrategyPrivacyDesc,
              onTap: () {
                Navigator.pop(context);
                onDnsStrategyChanged('privacy');
              },
            ),
            const SizedBox(height: 10),
            _DnsStrategyCard(
              value: 'legacy',
              selected: dnsStrategy == 'legacy',
              label: l10n.dnsStrategyLegacyLabel,
              badge: l10n.dnsStrategyLegacyBadge,
              badgeColor: const Color(0xFF6B7280),
              description: l10n.dnsStrategyLegacyDesc,
              onTap: () {
                Navigator.pop(context);
                onDnsStrategyChanged('legacy');
              },
            ),
          ],
        ),
      ),
    );
  }

  void _showDnsModePicker(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    showModalBottomSheet(
      context: context,
      backgroundColor: _kCard,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 40),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Center(
              child: Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                    color: _kBorder, borderRadius: BorderRadius.circular(2)),
              ),
            ),
            const SizedBox(height: 20),
            Row(children: [
              const Icon(Icons.tune_outlined, color: _kBrand, size: 20),
              const SizedBox(width: 8),
              Text(l10n.dnsModeSheetTitle,
                  style: const TextStyle(
                      color: _kTextHi,
                      fontSize: 18,
                      fontWeight: FontWeight.bold)),
            ]),
            const SizedBox(height: 16),
            _DnsModeCard(
              value: 'fake-ip',
              selected: dnsMode == 'fake-ip',
              label: l10n.dnsModeFakeIpLabel,
              badge: l10n.dnsModeFakeIpBadge,
              badgeColor: _kBrand,
              description: l10n.dnsModeFakeIpDesc,
              onTap: () {
                Navigator.pop(context);
                onDnsModeChanged('fake-ip');
              },
            ),
            const SizedBox(height: 10),
            _DnsModeCard(
              value: 'redir-host',
              selected: dnsMode == 'redir-host',
              label: l10n.dnsModeRedirHostLabel,
              badge: l10n.dnsModeRedirHostBadge,
              badgeColor: const Color(0xFF22D3EE),
              description: l10n.dnsModeRedirHostDesc,
              onTap: () {
                Navigator.pop(context);
                onDnsModeChanged('redir-host');
              },
            ),
          ],
        ),
      ),
    );
  }

  void _showPowerProfilePicker(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    showModalBottomSheet(
      context: context,
      backgroundColor: _kCard,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 40),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Center(
              child: Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: _kBorder,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const SizedBox(height: 20),
            Row(children: [
              const Icon(Icons.battery_saver_outlined,
                  color: _kConnected, size: 20),
              const SizedBox(width: 8),
              Text(l10n.powerProfileSheetTitle,
                  style: const TextStyle(
                      color: _kTextHi,
                      fontSize: 18,
                      fontWeight: FontWeight.bold)),
            ]),
            const SizedBox(height: 16),
            _DnsStrategyCard(
              value: 'battery',
              selected: powerProfile == PowerProfile.battery,
              label: l10n.powerProfileBatteryLabel,
              badge: 'Eco',
              badgeColor: _kConnected,
              description: l10n.powerProfileBatteryDesc,
              onTap: () {
                Navigator.pop(context);
                onPowerProfileChanged(PowerProfile.battery);
              },
            ),
            const SizedBox(height: 10),
            _DnsStrategyCard(
              value: 'balanced',
              selected: powerProfile == PowerProfile.balanced,
              label: l10n.powerProfileBalancedLabel,
              badge: 'Default',
              badgeColor: _kBrand,
              description: l10n.powerProfileBalancedDesc,
              onTap: () {
                Navigator.pop(context);
                onPowerProfileChanged(PowerProfile.balanced);
              },
            ),
            const SizedBox(height: 10),
            _DnsStrategyCard(
              value: 'performance',
              selected: powerProfile == PowerProfile.performance,
              label: l10n.powerProfilePerformanceLabel,
              badge: 'Fast',
              badgeColor: const Color(0xFFFFB74D),
              description: l10n.powerProfilePerformanceDesc,
              onTap: () {
                Navigator.pop(context);
                onPowerProfileChanged(PowerProfile.performance);
              },
            ),
          ],
        ),
      ),
    );
  }

  void _showAppRoutingPicker(BuildContext context) {
    showModalBottomSheet(
      context: context,
      backgroundColor: _kCard,
      isScrollControlled: true,
      useSafeArea: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => AppRoutingSheet(
        initialMode: vpnRoutingMode,
        initialPackages: vpnRoutingPackages,
        onSave: onAppRoutingChanged,
      ),
    );
  }

  String _powerProfileLabel(PowerProfile profile, AppLocalizations l10n) {
    return switch (profile) {
      PowerProfile.battery => l10n.powerProfileBatteryLabel,
      PowerProfile.performance => l10n.powerProfilePerformanceLabel,
      PowerProfile.balanced => l10n.powerProfileBalancedLabel,
    };
  }

  String _strategyLabel(String strategy, AppLocalizations l10n) {
    switch (strategy) {
      case 'privacy':
        return l10n.dnsStrategyPrivacyLabel;
      case 'legacy':
        return l10n.dnsStrategyLegacyLabel;
      default:
        return l10n.dnsStrategySplitLabel;
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return SafeArea(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 20, 24, 24),
            child: Text(l10n.settingsTitle,
                style: const TextStyle(
                    color: _kTextHi,
                    fontSize: 24,
                    fontWeight: FontWeight.bold,
                    letterSpacing: -0.5)),
          ),
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Column(
                children: [
                  _SettingsTile(
                    iconColor: _kBrand,
                    icon: Icons.dns_outlined,
                    title: l10n.tileDnsStrategyTitle,
                    subtitle: l10n
                        .tileDnsStrategySub(_strategyLabel(dnsStrategy, l10n)),
                    onTap: () => _showDnsStrategyPicker(context),
                  ),
                  const SizedBox(height: 8),
                  _SettingsTile(
                    iconColor: const Color(0xFF8B5CF6),
                    icon: Icons.tune_outlined,
                    title: l10n.tileDnsModeTitle,
                    subtitle: l10n.tileDnsModeSub(dnsMode),
                    onTap: () => _showDnsModePicker(context),
                  ),
                  const SizedBox(height: 8),
                  _SettingsTile(
                    iconColor: _kConnected,
                    icon: Icons.battery_saver_outlined,
                    title: l10n.tilePowerProfileTitle,
                    subtitle: l10n.tilePowerProfileSub(
                      _powerProfileLabel(powerProfile, l10n),
                    ),
                    onTap: () => _showPowerProfilePicker(context),
                  ),
                  if (Theme.of(context).platform == TargetPlatform.android) ...[
                    const SizedBox(height: 8),
                    _SettingsTile(
                      iconColor: const Color(0xFF60A5FA),
                      icon: Icons.apps_outlined,
                      title: l10n.tileAppRoutingTitle,
                      subtitle: l10n.tileAppRoutingSub(
                        vpnRoutingMode,
                        vpnRoutingPackages.length,
                      ),
                      onTap: () => _showAppRoutingPicker(context),
                    ),
                  ],
                  const SizedBox(height: 8),
                  _SettingsTile(
                    iconColor: const Color(0xFF22D3EE),
                    icon: Icons.terminal_outlined,
                    title: l10n.tileLogsTitle,
                    subtitle: l10n.tileLogsSubtitle,
                    onTap: () => Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) => const Scaffold(
                            backgroundColor: _kBg,
                            body: _LogsTab(),
                          ),
                        )),
                  ),
                  const SizedBox(height: 8),
                  _SettingsTile(
                    iconColor: const Color(0xFF34D399),
                    icon: Icons.system_update_alt_outlined,
                    title: l10n.tileUpdatesTitle,
                    subtitle: l10n.tileUpdatesSubtitle,
                    onTap: () => showModalBottomSheet(
                      context: context,
                      backgroundColor: _kCard,
                      shape: const RoundedRectangleBorder(
                        borderRadius:
                            BorderRadius.vertical(top: Radius.circular(20)),
                      ),
                      builder: (_) => const _UpdateSheet(),
                    ),
                  ),
                  const SizedBox(height: 8),
                  _SettingsTile(
                    iconColor: const Color(0xFFBEBEBE),
                    icon: Icons.info_outline,
                    title: l10n.tileAboutTitle,
                    subtitle: l10n.tileAboutSubtitle,
                    onTap: () => Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) => Scaffold(
                            backgroundColor: _kBg,
                            body: _AboutTab(nodeCount: nodeCount),
                          ),
                        )),
                  ),
                  const SizedBox(height: 8),
                  _SettingsTile(
                    iconColor: const Color(0xFFFFB74D),
                    icon: Icons.language_outlined,
                    title: l10n.tileLanguageTitle,
                    subtitle: l10n.tileLanguageSubtitle,
                    onTap: () => _showLanguagePicker(context),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class AppRoutingSheet extends StatefulWidget {
  const AppRoutingSheet({
    super.key,
    required this.initialMode,
    required this.initialPackages,
    required this.onSave,
  });

  final String initialMode;
  final Set<String> initialPackages;
  final Future<AppRoutingResult> Function(String, Set<String>) onSave;

  @override
  State<AppRoutingSheet> createState() => _AppRoutingSheetState();
}

class _AppRoutingSheetState extends State<AppRoutingSheet> {
  final TextEditingController _searchController = TextEditingController();
  late String _mode;
  late Set<String> _selected;
  List<VpnAppInfo> _apps = const [];
  bool _loading = true;
  bool _saving = false;
  String? _saveError;
  String _query = '';

  @override
  void initState() {
    super.initState();
    _mode = widget.initialMode;
    _selected = Set<String>.from(widget.initialPackages);
    _loadApps();
  }

  Future<void> _loadApps() async {
    final apps = await VpnManager.listInstalledApps();
    if (!mounted) return;
    setState(() {
      _apps = apps;
      _loading = false;
    });
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final l10n = AppLocalizations.of(context);
    if (_mode == 'allowlist' && _selected.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(l10n.appRoutingSelectionRequired)),
      );
      return;
    }
    if (_saving) return;
    setState(() { _saving = true; _saveError = null; });
    try {
      final result = await widget.onSave(_mode, Set.from(_selected));
      if (!mounted) return;
      if (result.success) {
        Navigator.pop(context);
      } else {
        setState(() => _saveError = result.message);
      }
    } catch (error) {
      if (mounted) setState(() => _saveError = '应用失败：$error');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final query = _query.trim().toLowerCase();
    final visibleApps = query.isEmpty
        ? _apps
        : _apps
            .where((app) =>
                app.label.toLowerCase().contains(query) ||
                app.packageName.toLowerCase().contains(query))
            .toList(growable: false);

    return FractionallySizedBox(
      heightFactor: 0.9,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Center(
              child: Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: _kBorder,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const SizedBox(height: 16),
            if (_saveError != null)
              Text(_saveError!, style: const TextStyle(color: _kError)),
            Text(l10n.appRoutingSheetTitle,
                style: const TextStyle(
                    color: _kTextHi,
                    fontSize: 20,
                    fontWeight: FontWeight.bold)),
            const SizedBox(height: 12),
            SegmentedButton<String>(
              segments: [
                ButtonSegment(
                    value: 'all', label: Text(l10n.appRoutingAllLabel)),
                ButtonSegment(
                    value: 'allowlist',
                    label: Text(l10n.appRoutingAllowlistLabel)),
                ButtonSegment(
                    value: 'bypass', label: Text(l10n.appRoutingBypassLabel)),
              ],
              selected: {_mode},
              onSelectionChanged: (value) =>
                  setState(() => _mode = value.first),
              showSelectedIcon: false,
            ),
            const SizedBox(height: 8),
            Text(
              switch (_mode) {
                'allowlist' => l10n.appRoutingAllowlistDesc,
                'bypass' => l10n.appRoutingBypassDesc,
                _ => l10n.appRoutingAllDesc,
              },
              style: const TextStyle(color: _kTextMuted, fontSize: 12),
            ),
            if (_mode != 'all') ...[
              const SizedBox(height: 14),
              TextField(
                controller: _searchController,
                onChanged: (value) => setState(() => _query = value),
                style: const TextStyle(color: _kTextHi),
                decoration: InputDecoration(
                  hintText: l10n.appRoutingSearchHint,
                  hintStyle: const TextStyle(color: _kTextMuted),
                  prefixIcon: const Icon(Icons.search, color: _kTextMuted),
                  filled: true,
                  fillColor: _kSurface,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
            ],
            const SizedBox(height: 8),
            Expanded(
              child: _mode == 'all'
                  ? const SizedBox.shrink()
                  : _loading
                      ? const Center(child: CircularProgressIndicator())
                      : visibleApps.isEmpty
                          ? Center(
                              child: Text(l10n.appRoutingNoApps,
                                  style: const TextStyle(color: _kTextMuted)))
                          : ListView.builder(
                              itemCount: visibleApps.length,
                              itemBuilder: (context, index) {
                                final app = visibleApps[index];
                                final selected =
                                    _selected.contains(app.packageName);
                                return CheckboxListTile(
                                  value: selected,
                                  activeColor: _kBrand,
                                  checkColor: Colors.white,
                                  contentPadding: EdgeInsets.zero,
                                  title: Text(app.label,
                                      style: const TextStyle(color: _kTextHi)),
                                  subtitle: Text(app.packageName,
                                      style: const TextStyle(
                                          color: _kTextMuted, fontSize: 11)),
                                  onChanged: (checked) {
                                    setState(() {
                                      if (checked == true) {
                                        _selected.add(app.packageName);
                                      } else {
                                        _selected.remove(app.packageName);
                                      }
                                    });
                                  },
                                );
                              },
                            ),
            ),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: _saving ? null : _save,
                icon: _saving
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.save_outlined),
                label: Text(l10n.btnSave),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _DnsStrategyCard extends StatelessWidget {
  const _DnsStrategyCard({
    required this.value,
    required this.selected,
    required this.label,
    required this.badge,
    required this.badgeColor,
    required this.description,
    required this.onTap,
  });

  final String value;
  final bool selected;
  final String label;
  final String badge;
  final Color badgeColor;
  final String description;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(14),
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        width: double.infinity,
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: selected ? _kBrand.withAlpha(16) : _kBg,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: selected ? _kBrand.withAlpha(160) : _kBorder,
            width: selected ? 1.4 : 1,
          ),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text(
                        label,
                        style: TextStyle(
                          color: selected ? _kBrand : _kTextHi,
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 7, vertical: 2),
                        decoration: BoxDecoration(
                          color: badgeColor.withAlpha(40),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          badge,
                          style: TextStyle(
                            color: badgeColor,
                            fontSize: 10,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 5),
                  Text(
                    description,
                    style: const TextStyle(
                        color: _kTextMuted, fontSize: 12, height: 1.45),
                  ),
                ],
              ),
            ),
            if (selected) ...[
              const SizedBox(width: 10),
              const Icon(Icons.check_circle, color: _kBrand, size: 18),
            ],
          ],
        ),
      ),
    );
  }
}

// _DnsModeCard reuses the exact same visual design as _DnsStrategyCard.
// Extracted as a separate class so _DnsStrategyCard can remain unchanged.
class _DnsModeCard extends StatelessWidget {
  const _DnsModeCard({
    super.key,
    required this.value,
    required this.selected,
    required this.label,
    required this.badge,
    required this.badgeColor,
    required this.description,
    required this.onTap,
  });

  final String value;
  final bool selected;
  final String label;
  final String badge;
  final Color badgeColor;
  final String description;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(14),
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        width: double.infinity,
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: selected ? _kBrand.withAlpha(16) : _kBg,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: selected ? _kBrand.withAlpha(160) : _kBorder,
            width: selected ? 1.4 : 1,
          ),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(children: [
                    Text(label,
                        style: TextStyle(
                          color: selected ? _kBrand : _kTextHi,
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                        )),
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 7, vertical: 2),
                      decoration: BoxDecoration(
                        color: badgeColor.withAlpha(40),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(badge,
                          style: TextStyle(
                            color: badgeColor,
                            fontSize: 10,
                            fontWeight: FontWeight.w700,
                          )),
                    ),
                  ]),
                  const SizedBox(height: 5),
                  Text(description,
                      style: const TextStyle(
                          color: _kTextMuted, fontSize: 12, height: 1.45)),
                ],
              ),
            ),
            if (selected) ...[
              const SizedBox(width: 10),
              const Icon(Icons.check_circle, color: _kBrand, size: 18),
            ],
          ],
        ),
      ),
    );
  }
}

class _LanguageOption extends StatelessWidget {
  const _LanguageOption({
    required this.label,
    required this.selected,
    required this.onTap,
  });
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        decoration: BoxDecoration(
          color: selected ? _kBrand.withAlpha(20) : _kBg,
          borderRadius: BorderRadius.circular(12),
          border:
              Border.all(color: selected ? _kBrand.withAlpha(160) : _kBorder),
        ),
        child: Row(
          children: [
            Text(label,
                style: TextStyle(
                    color: selected ? _kBrand : _kTextHi,
                    fontSize: 15,
                    fontWeight:
                        selected ? FontWeight.w600 : FontWeight.normal)),
            const Spacer(),
            if (selected)
              const Icon(Icons.check_circle, color: _kBrand, size: 18),
          ],
        ),
      ),
    );
  }
}

class _SettingsTile extends StatelessWidget {
  const _SettingsTile({
    required this.iconColor,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  final Color iconColor;
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(14),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        decoration: BoxDecoration(
          gradient: const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [_kCardGrad, _kCard],
          ),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: _kBorder),
        ),
        child: Row(
          children: [
            Container(
              width: 42,
              height: 42,
              decoration: BoxDecoration(
                color: iconColor.withAlpha(22),
                borderRadius: BorderRadius.circular(11),
                border: Border.all(color: iconColor.withAlpha(60)),
              ),
              child: Icon(icon, color: iconColor, size: 20),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title,
                      style: const TextStyle(
                          color: _kTextHi,
                          fontWeight: FontWeight.w600,
                          fontSize: 15)),
                  const SizedBox(height: 2),
                  Text(subtitle,
                      style: const TextStyle(color: _kTextMuted, fontSize: 13)),
                ],
              ),
            ),
            const Icon(Icons.chevron_right, color: _kTextFaint, size: 20),
          ],
        ),
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────
// Logs screen (also reachable from Settings)
// ─────────────────────────────────────────────────────────────
class _LogsTab extends StatefulWidget {
  const _LogsTab();

  @override
  State<_LogsTab> createState() => _LogsTabState();
}

class _LogsTabState extends State<_LogsTab> {
  static const _logChannel = EventChannel('com.clashforge.mobile/logs');
  final ScrollController _scroll = ScrollController();
  StreamSubscription<dynamic>? _nativeLogSubscription;
  final _nativeHistory = NativeLogHistory();
  int _historyEpoch = 0;
  String _filter = 'all';
  bool _autoScroll = true;
  bool _refreshScheduled = false;

  static const _levels = ['all', 'debug', 'info', 'warn', 'error'];
  static const _levelColors = {
    'debug': Color(0xFF9B8CC4),
    'info': _kBrand,
    'warn': Color(0xFFFFB74D),
    'error': _kError,
  };

  @override
  void initState() {
    super.initState();
    AppLogger.instance.addListener(_onLog);
    _nativeLogSubscription =
        _logChannel.receiveBroadcastStream().listen(_onNativeLog, onError: (e) {
      AppLogger.instance.error('native', 'EventChannel error: $e');
    });
    _loadNativeHistory();
  }

  Future<void> _loadNativeHistory() async {
    // iOS currently exposes only its live log stream, not readNativeLogs.
    if (Platform.isIOS) return;
    final epoch = _historyEpoch;
    final history = await VpnManager.readNativeLogs();
    if (!mounted || epoch != _historyEpoch) return;
    _nativeHistory.addHistory(history);
    setState(() {});
  }

  @override
  void dispose() {
    _nativeLogSubscription?.cancel();
    AppLogger.instance.removeListener(_onLog);
    _scroll.dispose();
    super.dispose();
  }

  void _onLog() {
    if (_refreshScheduled) return;
    _refreshScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _refreshScheduled = false;
      if (!mounted) return;
      setState(() {});
      if (_autoScroll && _scroll.hasClients) {
        if (_scroll.hasClients) {
          _scroll.animateTo(_scroll.position.maxScrollExtent,
              duration: const Duration(milliseconds: 150),
              curve: Curves.easeOut);
        }
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _onNativeLog(dynamic event) {
    _nativeHistory.addLive(event);
    _onLog();
  }

  List<LogEntry> get _visible {
    final all = [...AppLogger.instance.entries, ..._nativeHistory.entries]
      ..sort((a, b) => a.time.compareTo(b.time));
    if (_filter == 'all') return all;
    return all.where((e) => e.level == _filter).toList();
  }

  Future<void> _copyAll() async {
    final flutterLogs = AppLogger.instance.export();
    final nativeLogs = await VpnManager.readNativeLogs();
    final combined = [
      '=== Flutter in-memory logs ===',
      flutterLogs.isEmpty ? '(empty)' : flutterLogs,
      '',
      '=== Android native persisted logs ===',
      nativeLogs.trim().isEmpty ? '(empty)' : nativeLogs.trimRight(),
    ].join('\n');
    await Clipboard.setData(ClipboardData(text: combined));
    if (mounted) {
      final l10n = AppLocalizations.of(context);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
            content: Text(l10n.logsCopied),
            duration: const Duration(seconds: 2)),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final entries = _visible;

    final l10n = AppLocalizations.of(context);
    return SafeArea(
      child: Column(
        children: [
          // Header
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 14, 8, 8),
            child: Row(
              children: [
                if (Navigator.canPop(context))
                  IconButton(
                    icon: const Icon(Icons.arrow_back, color: _kTextMuted),
                    onPressed: () => Navigator.pop(context),
                    padding: EdgeInsets.zero,
                  ),
                Text(l10n.logsTitle,
                    style: const TextStyle(
                        color: _kTextHi,
                        fontSize: 22,
                        fontWeight: FontWeight.bold,
                        letterSpacing: -0.5)),
                const Spacer(),
                IconButton(
                  tooltip: l10n.tooltipCopyAll,
                  icon: const Icon(Icons.copy_outlined,
                      size: 19, color: _kTextMuted),
                  onPressed: _copyAll,
                ),
                IconButton(
                  tooltip: _autoScroll
                      ? l10n.tooltipAutoScrollOn
                      : l10n.tooltipAutoScrollOff,
                  icon: Icon(Icons.vertical_align_bottom,
                      size: 19, color: _autoScroll ? _kBrand : _kTextFaint),
                  onPressed: () => setState(() => _autoScroll = !_autoScroll),
                ),
                IconButton(
                  tooltip: l10n.tooltipClear,
                  icon: const Icon(Icons.delete_outline,
                      size: 19, color: _kTextMuted),
                  onPressed: () async {
                    _historyEpoch++;
                    _nativeHistory.clear();
                    AppLogger.instance.clear();
                    await VpnManager.clearNativeLogs();
                    if (mounted) setState(() {});
                  },
                ),
              ],
            ),
          ),

          // Level filter chips
          SizedBox(
            height: 32,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              children: _levels.map((lvl) {
                final active = _filter == lvl;
                final color =
                    lvl == 'all' ? _kBrand : (_levelColors[lvl] ?? _kTextMuted);
                return Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: GestureDetector(
                    onTap: () => setState(() => _filter = lvl),
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 150),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 4),
                      decoration: BoxDecoration(
                        color:
                            active ? color.withAlpha(28) : Colors.transparent,
                        borderRadius: BorderRadius.circular(20),
                        border: Border.all(color: active ? color : _kBorder),
                      ),
                      child: Text(
                        lvl.toUpperCase(),
                        style: TextStyle(
                          color: active ? color : _kTextFaint,
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 0.8,
                        ),
                      ),
                    ),
                  ),
                );
              }).toList(),
            ),
          ),
          const SizedBox(height: 8),

          Expanded(
            child: entries.isEmpty
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.terminal,
                            size: 40, color: _kTextFaint),
                        const SizedBox(height: 12),
                        Text(
                          _filter == 'all'
                              ? l10n.noLogsYet
                              : l10n.noFilterLogs(_filter),
                          style: const TextStyle(color: _kTextMuted),
                        ),
                      ],
                    ),
                  )
                : ListView.builder(
                    controller: _scroll,
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                    itemCount: entries.length,
                    itemBuilder: (context, i) => _LogRow(entry: entries[i]),
                  ),
          ),
        ],
      ),
    );
  }
}

class _LogRow extends StatelessWidget {
  const _LogRow({required this.entry});
  final LogEntry entry;

  static const _bg = {
    'debug': Color(0xFF9B8CC4),
    'info': _kBrand,
    'warn': Color(0xFFFFB74D),
    'error': _kError,
  };

  @override
  Widget build(BuildContext context) {
    final color = _bg[entry.level] ?? const Color(0xFF9B8CC4);

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(entry.timeLabel,
              style: const TextStyle(
                  color: _kTextFaint, fontSize: 10, fontFamily: 'monospace')),
          const SizedBox(width: 6),
          Container(
            width: 38,
            padding: const EdgeInsets.symmetric(vertical: 1),
            decoration: BoxDecoration(
              color: color.withAlpha(22),
              borderRadius: BorderRadius.circular(4),
              border: Border.all(color: color.withAlpha(70), width: 0.5),
            ),
            child: Text(
              entry.level.toUpperCase(),
              textAlign: TextAlign.center,
              style: TextStyle(
                  color: color,
                  fontSize: 9,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 0.5),
            ),
          ),
          const SizedBox(width: 6),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
            decoration: BoxDecoration(
              color: _kBorder.withAlpha(100),
              borderRadius: BorderRadius.circular(4),
            ),
            child: Text(entry.component,
                style: const TextStyle(
                    color: _kTextMuted, fontSize: 10, fontFamily: 'monospace')),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(entry.message,
                    style: const TextStyle(
                        color: _kTextHi,
                        fontSize: 12,
                        fontFamily: 'monospace')),
                if (entry.fields.isNotEmpty) ...[
                  const SizedBox(height: 3),
                  Wrap(
                    spacing: 4,
                    runSpacing: 3,
                    children: entry.fields.entries
                        .map((kv) => Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 5, vertical: 1),
                              decoration: BoxDecoration(
                                color: const Color(0xFF1E1C3A),
                                borderRadius: BorderRadius.circular(3),
                              ),
                              child: Text('${kv.key}=${kv.value}',
                                  style: const TextStyle(
                                      color: _kTextMuted,
                                      fontSize: 10,
                                      fontFamily: 'monospace')),
                            ))
                        .toList(),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────
// About screen (reachable from Settings)
// ─────────────────────────────────────────────────────────────
class _AboutTab extends StatefulWidget {
  const _AboutTab({required this.nodeCount});
  final int nodeCount;

  @override
  State<_AboutTab> createState() => _AboutTabState();
}

class _AboutTabState extends State<_AboutTab> {
  Map<String, dynamic> _info = {};
  bool _loading = false;

  UpdateInfo? _updateInfo;
  bool _updateChecking = false;
  bool _updateChecked = false;

  @override
  void initState() {
    super.initState();
    _refresh();
    _checkUpdate();
  }

  Future<void> _refresh() async {
    setState(() => _loading = true);
    final info = await VpnManager.getSystemInfo();
    if (mounted) {
      setState(() {
        _info = info;
        _loading = false;
      });
    }
  }

  Future<void> _checkUpdate() async {
    if (_updateChecking) return;
    setState(() {
      _updateChecking = true;
      _updateChecked = false;
    });
    final info = await fetchLatestRelease();
    if (mounted) {
      setState(() {
        _updateInfo = info;
        _updateChecking = false;
        _updateChecked = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);

    Widget row(String label, String value, {Color? valueColor}) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 10),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(label,
                  style: const TextStyle(color: _kTextMuted, fontSize: 14)),
              Text(value,
                  style: TextStyle(
                      color: valueColor ?? _kTextHi,
                      fontSize: 14,
                      fontWeight: FontWeight.w600)),
            ],
          ),
        );

    final mihomoRunning = _info['mihomo_running'] as bool? ?? false;
    final vpnRunning = _info['vpn_running'] as bool? ?? false;
    final pid = _info['mihomo_pid'] as int? ?? -1;
    final appVersion = _info['app_version'] as String? ?? '—';
    final buildNum = _info['build_number'];
    final appPss = _info['memory_app_pss_mb'] as double? ?? 0.0;
    final avail = _info['memory_available_mb'] as double? ?? 0.0;
    final abi = _info['device_abi'] as String? ?? '—';

    Widget section(String title, List<Widget> rows) => Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          decoration: BoxDecoration(
            gradient: const LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [_kCardGrad, _kCard],
            ),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: _kBorder),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 8, bottom: 4),
                child: Text(title,
                    style: const TextStyle(
                        color: _kTextFaint,
                        fontSize: 11,
                        letterSpacing: 1.2,
                        fontWeight: FontWeight.w600)),
              ),
              const Divider(color: _kBorder, height: 1),
              ...rows,
            ],
          ),
        );

    return SafeArea(
      child: RefreshIndicator(
        onRefresh: _refresh,
        color: _kBrand,
        child: ListView(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          children: [
            const SizedBox(height: 20),
            Row(children: [
              if (Navigator.canPop(context))
                IconButton(
                  icon: const Icon(Icons.arrow_back, color: _kTextMuted),
                  onPressed: () => Navigator.pop(context),
                  padding: EdgeInsets.zero,
                ),
              Text(l10n.aboutTitle,
                  style: const TextStyle(
                      color: _kTextHi,
                      fontSize: 24,
                      fontWeight: FontWeight.bold,
                      letterSpacing: -0.5)),
              const Spacer(),
              if (_loading)
                const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                        strokeWidth: 2, color: _kBrand))
              else
                IconButton(
                    icon:
                        const Icon(Icons.refresh, color: _kTextMuted, size: 20),
                    onPressed: _refresh,
                    padding: EdgeInsets.zero),
            ]),
            const SizedBox(height: 20),
            section(l10n.sectionApplication, [
              row(l10n.rowVersion, '$appVersion ($buildNum)'),
              row(l10n.rowNodesLoaded, '${widget.nodeCount}'),
              row(l10n.rowDeviceAbi, abi),
              TextButton(
                onPressed: () => showLicensePage(context: context, applicationName: 'ClashForge'),
                child: Text(MaterialLocalizations.of(context).licensesPageTitle),
              ),
            ]),
            const SizedBox(height: 14),
            section(l10n.sectionUpdate, [
              if (_updateChecking)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  child: Row(children: [
                    const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                            strokeWidth: 2, color: _kBrand)),
                    const SizedBox(width: 12),
                    Text(l10n.checkingUpdates,
                        style:
                            const TextStyle(color: _kTextMuted, fontSize: 14)),
                  ]),
                )
              else if (!_updateChecked)
                row(l10n.updateStatus, '—')
              else if (_updateInfo == null)
                row(l10n.updateStatus, l10n.updateCouldNotCheck,
                    valueColor: _kError)
              else if (!_updateInfo!.isNewerThan(appVersion))
                row(l10n.updateStatus, l10n.updateUpToDate,
                    valueColor: _kConnected)
              else ...[
                row(l10n.rowLatest, _updateInfo!.tag, valueColor: _kBrand),
                Padding(
                  padding: const EdgeInsets.only(bottom: 10, top: 4),
                  child: SizedBox(
                    width: double.infinity,
                    child: ElevatedButton.icon(
                      icon: const Icon(Icons.download_rounded, size: 18),
                      label: Text(l10n.downloadVersion(_updateInfo!.tag)),
                      onPressed: () => _launchUrl(_updateInfo!.htmlUrl),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: _kBrand,
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10)),
                      ),
                    ),
                  ),
                ),
              ],
              if (_updateChecked && _updateInfo != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: TextButton(
                    onPressed: _checkUpdate,
                    style: TextButton.styleFrom(padding: EdgeInsets.zero),
                    child: Text(l10n.btnRecheck2,
                        style:
                            const TextStyle(color: _kTextFaint, fontSize: 12)),
                  ),
                ),
            ]),
            const SizedBox(height: 14),
            section(l10n.sectionRuntime, [
              row(l10n.rowVpn, vpnRunning ? l10n.rowRunning : l10n.rowStopped,
                  valueColor: vpnRunning ? _kConnected : _kTextMuted),
              row(l10n.rowMihomo,
                  mihomoRunning ? l10n.rowMihomoRunning(pid) : l10n.rowStopped,
                  valueColor: mihomoRunning ? _kConnected : _kTextMuted),
            ]),
            const SizedBox(height: 14),
            section(l10n.sectionMemory, [
              row(l10n.rowAppPss, '${appPss.toStringAsFixed(1)} MB'),
              row(l10n.rowAvailable, '${avail.toStringAsFixed(0)} MB'),
            ]),
            const SizedBox(height: 20),
            Center(
                child: Text(l10n.pullDownToRefresh,
                    style: const TextStyle(color: _kTextFaint, fontSize: 12))),
          ],
        ),
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────
// Update check bottom sheet (from Settings → Check for Updates)
// ─────────────────────────────────────────────────────────────
class _UpdateSheet extends StatefulWidget {
  const _UpdateSheet();

  @override
  State<_UpdateSheet> createState() => _UpdateSheetState();
}

class _UpdateSheetState extends State<_UpdateSheet> {
  UpdateInfo? _info;
  bool _loading = true;
  String _currentVersion = '';

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final sysInfo = await VpnManager.getSystemInfo();
    final cv = sysInfo['app_version'] as String? ?? '';
    final info = await fetchLatestRelease();
    if (mounted) {
      setState(() {
        _currentVersion = cv;
        _info = info;
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final isNewer = _info != null && _info!.isNewerThan(_currentVersion);

    return Padding(
      padding: EdgeInsets.fromLTRB(
          24, 16, 24, MediaQuery.of(context).viewInsets.bottom + 32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Center(
            child: Container(
              width: 36,
              height: 4,
              decoration: BoxDecoration(
                  color: _kBorder, borderRadius: BorderRadius.circular(2)),
            ),
          ),
          const SizedBox(height: 20),
          Row(children: [
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: const Color(0xFF34D399).withAlpha(22),
                borderRadius: BorderRadius.circular(10),
                border:
                    Border.all(color: const Color(0xFF34D399).withAlpha(60)),
              ),
              child: const Icon(Icons.system_update_alt_outlined,
                  color: Color(0xFF34D399), size: 20),
            ),
            const SizedBox(width: 12),
            Text(l10n.updateSheetTitle,
                style: const TextStyle(
                    color: _kTextHi,
                    fontSize: 18,
                    fontWeight: FontWeight.bold)),
          ]),
          const SizedBox(height: 24),
          if (_loading) ...[
            const Center(child: CircularProgressIndicator(color: _kBrand)),
            const SizedBox(height: 12),
            Center(
                child: Text(l10n.updateChecking,
                    style: const TextStyle(color: _kTextMuted, fontSize: 13))),
          ] else if (_info == null) ...[
            Row(children: [
              const Icon(Icons.warning_amber_rounded, color: _kError, size: 22),
              const SizedBox(width: 10),
              Expanded(
                child: Text(l10n.updateCouldNotCheckLong,
                    style: const TextStyle(color: _kTextMuted, fontSize: 14)),
              ),
            ]),
          ] else if (!isNewer) ...[
            Row(children: [
              const Icon(Icons.check_circle_outline,
                  color: _kConnected, size: 22),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(l10n.updateUpToDateTitle,
                        style: const TextStyle(
                            color: _kConnected,
                            fontSize: 15,
                            fontWeight: FontWeight.w600)),
                    Text(l10n.updateVersionLabel(_info!.tag),
                        style:
                            const TextStyle(color: _kTextMuted, fontSize: 13)),
                  ],
                ),
              ),
            ]),
          ] else ...[
            Row(children: [
              const Icon(Icons.new_releases_outlined, color: _kBrand, size: 22),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(l10n.updateAvailableTitle,
                        style: const TextStyle(
                            color: _kBrand,
                            fontSize: 15,
                            fontWeight: FontWeight.w600)),
                    if (_currentVersion.isNotEmpty)
                      Text('$_currentVersion  →  ${_info!.tag}',
                          style: const TextStyle(
                              color: _kTextMuted, fontSize: 13)),
                  ],
                ),
              ),
            ]),
            const SizedBox(height: 16),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                icon: const Icon(Icons.download_rounded, size: 18),
                label: Text(l10n.downloadBtn(_info!.tag)),
                onPressed: () => _launchUrl(_info!.htmlUrl),
                style: ElevatedButton.styleFrom(
                  backgroundColor: _kBrand,
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12)),
                ),
              ),
            ),
          ],
          const SizedBox(height: 8),
          if (!_loading)
            Center(
              child: TextButton(
                onPressed: () => _launchUrl(
                    'https://github.com/wujun4code/clashforge/releases'),
                child: Text(l10n.allReleases,
                    style: const TextStyle(color: _kTextMuted, fontSize: 13)),
              ),
            ),
        ],
      ),
    );
  }
}

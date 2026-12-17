import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:yaml/yaml.dart';
import 'package:yaml_writer/yaml_writer.dart';

import 'edge_candidates.dart';

/// 客户端本机优选：用用户自己的网络给每个 edge 节点挑「同国家、延迟最低」的 CF 入口，
/// 只替换节点的 server/port，其余字段（密码、host、path 等）保持不变。
/// 任何一步失败都原样返回订阅内容，不会影响正常使用。

const bool kEdgeOptimizeEnabled = true;

/// 只在出口为中国大陆直连时优选（开着代理/TUN 时测出来的延迟没有意义）。
const bool _onlyWhenCnDirect = true;

const String _domainPoolUrl = 'https://bestcf.fxxk.dedyn.io/cf_domains.txt';
const String _locationsUrl = 'https://speed.cloudflare.com/locations';
/// Cloudflare 支持的 HTTPS 端口；候选没有写端口时每次随机取一个。
const List<int> _cfPorts = [443, 2053, 2083, 2087, 2096, 8443];
const int _concurrency = 32;
const int _maxCandidates = 200;
const int _samples = 3;
const int _topPerCountry = 5;
const Duration _probeTimeout = Duration(milliseconds: 800);
const Duration _totalBudget = Duration(seconds: 12);

const Map<String, String> _fallbackColoCountries = {
  'HKG': 'HK', 'SJC': 'US', 'LAX': 'US', 'SEA': 'US', 'SFO': 'US',
  'ORD': 'US', 'DFW': 'US', 'IAD': 'US', 'EWR': 'US', 'ATL': 'US',
  'MIA': 'US', 'NRT': 'JP', 'KIX': 'JP', 'ICN': 'KR', 'SIN': 'SG',
  'TPE': 'TW', 'FRA': 'DE', 'LHR': 'GB', 'AMS': 'NL', 'CDG': 'FR',
  'MAD': 'ES', 'MXP': 'IT', 'SYD': 'AU', 'BOM': 'IN', 'DEL': 'IN',
  'YYZ': 'CA', 'GRU': 'BR',
};

class EdgeOptimizeResult {
  const EdgeOptimizeResult({
    required this.content,
    this.replaced = 0,
    this.logs = const [],
  });

  final String content;
  final int replaced;
  final List<String> logs;
}

class _Target {
  const _Target(this.host, this.port);

  final String host;
  final int port;
}

class _Probe {
  const _Probe({
    required this.host,
    required this.port,
    required this.colo,
    required this.country,
    required this.loc,
    required this.latency,
  });

  final String host;
  final int port;
  final String colo;
  final String country;
  final String loc;
  final int latency;
}

Future<EdgeOptimizeResult> optimizeEdgeProfile(String content) async {
  final logs = <String>[];
  if (!kEdgeOptimizeEnabled) {
    return EdgeOptimizeResult(content: content);
  }
  try {
    final decoded = loadYaml(content);
    if (decoded is! YamlMap) {
      return EdgeOptimizeResult(content: content);
    }
    final config = _toPlain(decoded) as Map<String, Object?>;
    final proxies = config['proxies'];
    if (proxies is! List || proxies.isEmpty) {
      return EdgeOptimizeResult(content: content);
    }

    final wanted = <String>{};
    for (final proxy in proxies) {
      if (proxy is Map<String, Object?>) {
        wanted.addAll(_countriesFromName('${proxy['name'] ?? ''}'));
      }
    }
    if (wanted.isEmpty) {
      logs.add('edge optimize: no country code in node names, skipped');
      return EdgeOptimizeResult(content: content, logs: logs);
    }

    final colos = await _loadColoCountries();
    final hosts = await _loadCandidates();
    final probes = await _probeAll(hosts, colos);
    logs.add('edge optimize: ${probes.length}/${hosts.length} candidates usable');
    if (probes.isEmpty) {
      return EdgeOptimizeResult(content: content, logs: logs);
    }
    if (_onlyWhenCnDirect && !probes.any((p) => p.loc == 'CN')) {
      logs.add('edge optimize: egress is not CN direct, skipped');
      return EdgeOptimizeResult(content: content, logs: logs);
    }

    final byCountry = <String, List<_Probe>>{};
    for (final p in probes) {
      byCountry.putIfAbsent(p.country, () => []).add(p);
    }
    for (final list in byCountry.values) {
      list.sort((a, b) => a.latency.compareTo(b.latency));
    }

    final used = <String, int>{};
    var replaced = 0;
    for (final proxy in proxies) {
      if (proxy is! Map<String, Object?>) continue;
      if (!_hasExplicitHost(proxy)) continue;
      final countries = _countriesFromName('${proxy['name'] ?? ''}');
      String? pick;
      for (final c in countries) {
        final list = byCountry[c];
        if (list == null || list.isEmpty) continue;
        if (pick == null ||
            list.first.latency < byCountry[pick]!.first.latency) {
          pick = c;
        }
      }
      if (pick == null) continue;
      final list = byCountry[pick]!;
      final k = used[pick] ?? 0;
      used[pick] = k + 1;
      final top = list.length < _topPerCountry ? list.length : _topPerCountry;
      final chosen = list[k % top];
      proxy['server'] = chosen.host;
      proxy['port'] = chosen.port;
      replaced++;
      logs.add(
        'edge optimize: ${proxy['name']} -> ${chosen.host}:${chosen.port} '
        '(${chosen.colo}/${chosen.country} ${chosen.latency}ms)',
      );
    }
    if (replaced == 0) {
      return EdgeOptimizeResult(content: content, logs: logs);
    }
    return EdgeOptimizeResult(
      content: YamlWriter().convert(config),
      replaced: replaced,
      logs: logs,
    );
  } catch (e) {
    logs.add('edge optimize failed, using original profile: $e');
    return EdgeOptimizeResult(content: content, logs: logs);
  }
}

/// 节点名里的两位大写字母视为国家代码（如 US-xxx、HK 02、US/HK）。
Set<String> _countriesFromName(String name) {
  final out = <String>{};
  for (final m in RegExp(r'(?<![A-Za-z])([A-Z]{2})(?![A-Za-z])').allMatches(name)) {
    out.add(m.group(1)!);
  }
  return out;
}

/// 只改 server 会改变默认 SNI 的节点类型不处理：必须显式写了 host/sni。
bool _hasExplicitHost(Map<String, Object?> proxy) {
  bool nonEmpty(Object? v) => v != null && '$v'.trim().isNotEmpty;
  final plugin = proxy['plugin-opts'];
  if (plugin is Map && nonEmpty(plugin['host'])) return true;
  if (nonEmpty(proxy['servername']) || nonEmpty(proxy['sni'])) return true;
  final ws = proxy['ws-opts'];
  if (ws is Map) {
    final headers = ws['headers'];
    if (headers is Map && (nonEmpty(headers['Host']) || nonEmpty(headers['host']))) {
      return true;
    }
  }
  return false;
}

HttpClient _directClient() {
  return HttpClient()
    ..findProxy = ((_) => 'DIRECT')
    ..connectionTimeout = _probeTimeout
    ..idleTimeout = const Duration(seconds: 5);
}

Future<String> _getText(
  HttpClient client,
  Uri uri, {
  Duration timeout = const Duration(seconds: 6),
  Map<String, String> headers = const {},
}) async {
  final req = await client.getUrl(uri).timeout(timeout);
  req.headers.set('User-Agent', 'Mozilla/5.0');
  headers.forEach(req.headers.set);
  final res = await req.close().timeout(timeout);
  if (res.statusCode != 200) {
    await res.drain<void>();
    throw 'HTTP ${res.statusCode}';
  }
  return await utf8.decoder.bind(res).join().timeout(timeout);
}

Future<Map<String, String>> _loadColoCountries() async {
  final map = <String, String>{..._fallbackColoCountries};
  final client = _directClient();
  try {
    final text = await _getText(
      client,
      Uri.parse(_locationsUrl),
      headers: {'Referer': 'https://speed.cloudflare.com/'},
    );
    final data = jsonDecode(text);
    if (data is List) {
      for (final item in data) {
        if (item is Map && item['iata'] != null && item['cca2'] != null) {
          map['${item['iata']}'.toUpperCase()] = '${item['cca2']}'.toUpperCase();
        }
      }
    }
  } catch (_) {
    // use fallback table
  } finally {
    client.close(force: true);
  }
  return map;
}

final Random _rng = Random();

_Target? _parseTarget(String line) {
  final text = line.trim();
  if (text.isEmpty || text.startsWith('#')) return null;
  final m = RegExp(r'^([A-Za-z0-9][A-Za-z0-9.-]*)(?::(\d{1,5}))?').firstMatch(text);
  if (m == null) return null;
  final host = m.group(1)!.toLowerCase();
  if (!host.contains('.') || RegExp(r'^[\d.]+$').hasMatch(host)) return null;
  final port =
      int.tryParse(m.group(2) ?? '') ?? _cfPorts[_rng.nextInt(_cfPorts.length)];
  if (port < 1 || port > 65535) return null;
  return _Target(host, port);
}

Future<List<_Target>> _loadCandidates() async {
  final seen = <String>{};
  final targets = <_Target>[];
  void addAll(Iterable<String> lines) {
    for (final line in lines) {
      final t = _parseTarget(line);
      if (t != null && seen.add('${t.host}:${t.port}')) targets.add(t);
    }
  }

  // 内置名单（兜底）+ 在线名单（有则合并，没写端口的候选随机取端口）
  addAll(kEdgeCandidateText.split(RegExp(r'[\r\n]+')));
  final client = _directClient();
  try {
    final text = await _getText(client, Uri.parse(_domainPoolUrl));
    addAll(text.split(RegExp(r'[\r\n]+')));
  } catch (_) {
    // 在线名单不可用时只用内置名单
  } finally {
    client.close(force: true);
  }
  targets.shuffle();
  return targets.length > _maxCandidates
      ? targets.sublist(0, _maxCandidates)
      : targets;
}

Future<List<_Probe>> _probeAll(
  List<_Target> hosts,
  Map<String, String> colos,
) async {
  final deadline = DateTime.now().add(_totalBudget);
  final results = <_Probe>[];
  var next = 0;
  Future<void> worker() async {
    while (DateTime.now().isBefore(deadline)) {
      final i = next++;
      if (i >= hosts.length) return;
      try {
        final p = await _probe(hosts[i], colos);
        if (p != null) results.add(p);
      } catch (_) {}
    }
  }

  await Future.wait(List.generate(_concurrency, (_) => worker()));
  return results;
}

Future<_Probe?> _probe(_Target target, Map<String, String> colos) async {
  final client = _directClient();
  try {
    final uri = Uri(scheme: 'https', host: target.host, port: target.port, path: '/cdn-cgi/trace');
    Future<Map<String, String>> once() async {
      final text = await _getText(client, uri, timeout: _probeTimeout);
      final trace = <String, String>{};
      for (final line in text.split('\n')) {
        final idx = line.indexOf('=');
        if (idx > 0) trace[line.substring(0, idx).trim()] = line.substring(idx + 1).trim();
      }
      return trace;
    }

    final trace = await once(); // 预热：DNS + TLS 建连，不计入延迟
    final colo = (trace['colo'] ?? '').toUpperCase();
    if (colo.isEmpty || (trace['ip'] ?? '').isEmpty) return null;
    final country = colos[colo];
    if (country == null) return null;

    var best = 1 << 30;
    final sw = Stopwatch();
    for (var i = 0; i < _samples; i++) {
      sw
        ..reset()
        ..start();
      try {
        await once();
      } catch (_) {
        continue;
      }
      sw.stop();
      final ms = sw.elapsedMilliseconds < 1 ? 1 : sw.elapsedMilliseconds;
      if (ms < best) best = ms;
    }
    if (best == 1 << 30) return null;
    return _Probe(
      host: target.host,
      port: target.port,
      colo: colo,
      country: country,
      loc: (trace['loc'] ?? '').toUpperCase(),
      latency: best,
    );
  } finally {
    client.close(force: true);
  }
}

Object? _toPlain(Object? v) {
  if (v is YamlMap || v is Map) {
    return <String, Object?>{
      for (final e in (v as Map).entries) e.key.toString(): _toPlain(e.value),
    };
  }
  if (v is YamlList || v is List) {
    return (v as List).map(_toPlain).toList();
  }
  return v;
}

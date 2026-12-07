import 'dart:async';
import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/controller.dart';

const _ipv4LookupTimeout = Duration(seconds: 10);
const _ipv4ConnectTimeout = Duration(seconds: 10);
const _ipv4SourceCacheDuration = Duration(seconds: 15);

const _ignoredInterfaceKeywords = <String>[
  'loopback',
  'tun',
  'utun',
  'tap',
  'wireguard',
  'vpn',
  'clash',
  'mihomo',
  'meta',
  'tailscale',
  'zerotier',
  'vmware',
  'virtualbox',
  'vbox',
  'hyper-v',
  'vethernet',
  'virtual',
  'wi-fi direct',
  'wifi direct',
  'docker',
  'bridge',
  'dummy',
  'ip6tnl',
  'teredo',
  'isatap',
  'p2p',
];

InternetAddress? _preferredIpv4Source;
Future<List<InternetAddress>>? _ipv4SourcesFuture;
DateTime? _ipv4SourcesCachedAt;

bool _isIgnoredInterface(String name) {
  final lower = name.toLowerCase();
  return _ignoredInterfaceKeywords.any(lower.contains);
}

int _interfacePriority(String name) {
  final lower = name.toLowerCase();
  if (lower.contains('wi-fi') ||
      lower.contains('wifi') ||
      lower.contains('wlan') ||
      lower.contains('ethernet') ||
      lower.contains('无线') ||
      lower.contains('以太网')) {
    return 0;
  }
  if (lower.contains('rmnet') || lower.contains('eth')) {
    return 1;
  }
  return 2;
}

Future<List<InternetAddress>> _loadIpv4Sources() async {
  final interfaces = await NetworkInterface.list(
    type: InternetAddressType.IPv4,
    includeLoopback: false,
    includeLinkLocal: false,
  );
  final ranked = <MapEntry<int, InternetAddress>>[];
  for (final interface in interfaces) {
    if (_isIgnoredInterface(interface.name)) {
      continue;
    }
    final priority = _interfacePriority(interface.name);
    for (final address in interface.addresses) {
      if (address.type != InternetAddressType.IPv4 || address.isLoopback) {
        continue;
      }
      ranked.add(MapEntry(priority, address));
    }
  }
  ranked.sort((a, b) => a.key.compareTo(b.key));
  final result = <InternetAddress>[];
  final seen = <String>{};
  for (final entry in ranked) {
    if (seen.add(entry.value.address)) {
      result.add(entry.value);
    }
  }
  return result;
}

Future<List<InternetAddress>> _getIpv4Sources({bool refresh = false}) {
  final cachedAt = _ipv4SourcesCachedAt;
  final cachedFuture = _ipv4SourcesFuture;
  if (!refresh &&
      cachedFuture != null &&
      cachedAt != null &&
      DateTime.now().difference(cachedAt) < _ipv4SourceCacheDuration) {
    return cachedFuture;
  }
  _ipv4SourcesCachedAt = DateTime.now();
  final future = _loadIpv4Sources();
  _ipv4SourcesFuture = future;
  return future;
}

List<InternetAddress> _deduplicateAddresses(
  Iterable<InternetAddress> addresses,
) {
  final result = <InternetAddress>[];
  final seen = <String>{};
  for (final address in addresses) {
    if (seen.add('${address.type.name}:${address.address}')) {
      result.add(address);
    }
  }
  return result;
}

Future<ConnectionTask<Socket>> startIpv4Connection(
  Uri uri,
  String? proxyHost,
  int? proxyPort, {
  SecurityContext? context,
}) {
  final targetHost = proxyHost ?? uri.host;
  final targetPort = proxyPort ?? uri.port;
  final secureDirect = proxyHost == null && uri.isScheme('https');
  var cancelled = false;
  Socket? activeSocket;

  Future<Socket> connect() async {
    final remoteAddresses = await InternetAddress.lookup(
      targetHost,
      type: InternetAddressType.IPv4,
    ).timeout(_ipv4LookupTimeout);
    if (remoteAddresses.isEmpty) {
      throw SocketException('No IPv4 address found for $targetHost');
    }

    final useLoopbackSource = remoteAddresses.every(
      (address) => address.isLoopback,
    );
    final localAddresses = useLoopbackSource
        ? <InternetAddress>[InternetAddress.loopbackIPv4]
        : await _getIpv4Sources();

    var sources = _deduplicateAddresses(<InternetAddress>[
      if (!useLoopbackSource && _preferredIpv4Source != null)
        _preferredIpv4Source!,
      ...localAddresses,
    ]);
    if (sources.isEmpty) {
      sources = <InternetAddress>[InternetAddress.anyIPv4];
    }

    Object? lastError;
    for (var attempt = 0; attempt < 2; attempt++) {
      for (final source in sources) {
        for (final remote in remoteAddresses) {
          Socket? rawSocket;
          try {
            if (cancelled) {
              throw const SocketException('Connection cancelled');
            }
            rawSocket = await Socket.connect(
              remote,
              targetPort,
              sourceAddress: source,
              timeout: _ipv4ConnectTimeout,
            );
            if (cancelled) {
              rawSocket.destroy();
              throw const SocketException('Connection cancelled');
            }
            if (!useLoopbackSource) {
              _preferredIpv4Source = source;
            }
            activeSocket = rawSocket;
            if (!secureDirect) {
              return rawSocket;
            }

            // HttpClient bypasses its own TLS connector when a
            // connectionFactory is provided, so direct HTTPS has to be
            // secured on top of the IPv4 source-bound socket.
            final secureSocket = await SecureSocket.secure(
              rawSocket,
              host: uri.host,
              context: context,
              onBadCertificate: (_) => true,
            );
            if (cancelled) {
              secureSocket.destroy();
              throw const SocketException('Connection cancelled');
            }
            activeSocket = secureSocket;
            return secureSocket;
          } catch (error) {
            rawSocket?.destroy();
            lastError = error;
          }
        }
      }

      if (useLoopbackSource || attempt > 0) {
        break;
      }
      final refreshedSources = await _getIpv4Sources(refresh: true);
      sources = _deduplicateAddresses(<InternetAddress>[
        if (_preferredIpv4Source != null) _preferredIpv4Source!,
        ...refreshedSources,
      ]);
      if (sources.isEmpty) {
        sources = <InternetAddress>[InternetAddress.anyIPv4];
      }
    }

    throw lastError ?? SocketException('Unable to connect to $targetHost');
  }

  return Future.value(
    ConnectionTask.fromSocket(
      connect(),
      () {
        cancelled = true;
        activeSocket?.destroy();
      },
    ),
  );
}

class FlClashHttpOverrides extends HttpOverrides {
  static String handleFindProxy(Uri url) {
    if ([localhost].contains(url.host)) {
      return 'DIRECT';
    }
    final port = appController.config.patchClashConfig.mixedPort;
    final isStart = appController.isStart;
    commonPrint.log('find $url proxy:$isStart');
    if (!isStart) return 'DIRECT';
    return 'PROXY localhost:$port';
  }

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = super.createHttpClient(context);
    client.badCertificateCallback = (_, _, _) => true;
    client.findProxy = handleFindProxy;
    client.connectionFactory = (uri, proxyHost, proxyPort) =>
        startIpv4Connection(uri, proxyHost, proxyPort, context: context);
    return client;
  }
}

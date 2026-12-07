import 'dart:async';
import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/controller.dart';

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
    final addresses = await InternetAddress.lookup(
      targetHost,
      type: InternetAddressType.IPv4,
    ).timeout(const Duration(seconds: 15));
    if (addresses.isEmpty) {
      throw SocketException('No IPv4 address found for $targetHost');
    }

    Object? lastError;
    for (final address in addresses) {
      Socket? rawSocket;
      try {
        if (cancelled) {
          throw const SocketException('Connection cancelled');
        }
        rawSocket = await Socket.connect(
          address,
          targetPort,
          timeout: const Duration(seconds: 15),
        );
        if (cancelled) {
          rawSocket.destroy();
          throw const SocketException('Connection cancelled');
        }
        activeSocket = rawSocket;
        if (!secureDirect) return rawSocket;

        // HttpClient bypasses its own TLS connector when a connectionFactory
        // is provided, so a direct HTTPS connection has to be secured here.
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

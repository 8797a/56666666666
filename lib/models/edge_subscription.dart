import 'dart:convert';

import 'package:fl_clash/common/edge_manifest_crypto.dart';

class EdgeSubscriptionException implements Exception {
  const EdgeSubscriptionException(this.message);

  final String message;

  @override
  String toString() => message;
}

class EdgeSubscriptionEndpoint {
  const EdgeSubscriptionEndpoint({
    required this.edgeId,
    required this.name,
    required this.region,
    required this.priority,
    required this.url,
    required this.ticket,
    required this.expiresAt,
  });

  final String edgeId;
  final String name;
  final String region;
  final int priority;
  final String url;
  final String ticket;
  final int expiresAt;

  String get label => _firstNonEmpty([name, region, edgeId]);
}

class EdgeSubscriptionManifest {
  const EdgeSubscriptionManifest({
    required this.profileTitle,
    required this.issuedAt,
    required this.expiresAt,
    required this.leaseSeconds,
    required this.profileUpdateIntervalHours,
    required this.planName,
    required this.planExpireAt,
    required this.dailyTrafficBytes,
    required this.totalTrafficBytes,
    required this.edges,
  });

  final String profileTitle;
  final int issuedAt;
  final int expiresAt;
  final int leaseSeconds;
  final int profileUpdateIntervalHours;
  final String planName;
  final int planExpireAt;
  final int dailyTrafficBytes;
  final int totalTrafficBytes;
  final List<EdgeSubscriptionEndpoint> edges;

  static bool looksLikeJson(String body, String? contentType) {
    if (contentType?.toLowerCase().contains('json') ?? false) {
      return true;
    }
    var text = body.trimLeft();
    if (text.startsWith('\uFEFF')) {
      text = text.substring(1).trimLeft();
    }
    return text.startsWith('{');
  }

  factory EdgeSubscriptionManifest.fromResponseText(
    String body, {
    String? token,
  }) {
    var text = body.trimLeft();
    if (text.startsWith('\uFEFF')) {
      text = text.substring(1);
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException {
      throw const EdgeSubscriptionException(
        'Subscription server returned invalid JSON.',
      );
    }
    final response = _asMap(decoded);
    if (response == null) {
      throw const EdgeSubscriptionException(
        'Subscription server returned an invalid response.',
      );
    }
    if (response['success'] == false) {
      throw EdgeSubscriptionException(
        _firstNonEmpty([
          _asString(response['message']),
          'Subscription request failed.',
        ]),
      );
    }

    var data =
        _asMap(response['data']) ??
        (response['mode'] != null ? response : null);
    if (data == null) {
      throw const EdgeSubscriptionException(
        'Subscription response is missing edge ticket data.',
      );
    }
    if (looksLikeEdgeManifestEnvelope(data)) {
      if (token == null || token.isEmpty) {
        throw const EdgeSubscriptionException(
          'Subscription response is encrypted. Update the client and use the original subscription link.',
        );
      }
      try {
        data = decryptEdgeManifestEnvelope(data, token);
      } on EdgeManifestCryptoException catch (e) {
        throw EdgeSubscriptionException(e.message);
      }
    }
    if (_asString(data['mode']) != 'edge-tickets') {
      throw const EdgeSubscriptionException(
        'Subscription server did not return an edge ticket manifest.',
      );
    }

    final plan = _asMap(data['plan']);
    final edgesRaw = data['edges'];
    if (edgesRaw is! List) {
      throw const EdgeSubscriptionException(
        'Subscription response is missing edge endpoints.',
      );
    }

    final edges = <EdgeSubscriptionEndpoint>[];
    for (final item in edgesRaw) {
      final edge = _asMap(item);
      if (edge == null) continue;
      final url = _asString(edge['url']);
      final uri = Uri.tryParse(url);
      if (uri == null ||
          !uri.hasAuthority ||
          (uri.scheme != 'http' && uri.scheme != 'https')) {
        throw const EdgeSubscriptionException(
          'Subscription response contains an invalid edge URL.',
        );
      }
      edges.add(
        EdgeSubscriptionEndpoint(
          edgeId: _asString(edge['edge_id']),
          name: _asString(edge['name']),
          region: _asString(edge['region']),
          priority: _asInt(edge['priority']),
          url: url,
          ticket: _asString(edge['ticket']),
          expiresAt: _asInt(edge['expires_at']),
        ),
      );
    }
    if (edges.isEmpty) {
      throw const EdgeSubscriptionException('No edge endpoints are available.');
    }
    edges.sort((a, b) => a.priority.compareTo(b.priority));

    return EdgeSubscriptionManifest(
      profileTitle: _asString(data['profile_title']),
      issuedAt: _asInt(data['issued_at']),
      expiresAt: _asInt(data['expires_at']),
      leaseSeconds: _asInt(data['lease_seconds']),
      profileUpdateIntervalHours: _asInt(data['profile_update_interval']),
      planName: _asString(plan?['name']),
      planExpireAt: _asInt(plan?['expire_at']),
      dailyTrafficBytes: _asInt(plan?['daily_traffic_bytes']),
      totalTrafficBytes: _asInt(plan?['total_traffic_bytes']),
      edges: edges,
    );
  }
}

Map<String, Object?>? _asMap(Object? value) {
  if (value is! Map) return null;
  return value.map<String, Object?>(
    (key, value) => MapEntry(key.toString(), value),
  );
}

String _asString(Object? value) => value?.toString().trim() ?? '';

int _asInt(Object? value) {
  if (value is num) return value.toInt();
  return int.tryParse(value?.toString() ?? '') ?? 0;
}

String _firstNonEmpty(List<String> values) {
  for (final value in values) {
    if (value.trim().isNotEmpty) {
      return value.trim();
    }
  }
  return '';
}

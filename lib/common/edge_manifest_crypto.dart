import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// 订阅票据下发信封的解密失败。
class EdgeManifestCryptoException implements Exception {
  const EdgeManifestCryptoException(this.message);

  final String message;

  @override
  String toString() => message;
}

const _envelopeVersion = 1;
const _envelopeKid = 'm1';
const _envelopeAlg = 'HMAC-CTR-SHA256';
const _kdfInfo = 'hd-edge-manifest-v1';

// 与 hd/api/includes/manifest_crypto.php 保持一致，四段异或还原 32 字节密钥盐。
const _pepperParts = [
  '870978568239eda84d30049350342771718023aea7a09de42545252ef6de9227',
  '8b1170db4590f1566a38b6ae23d170887c88bc5007589ed5777bb7236b23b677',
  '24af9a4432b8804d654196bd4231f32fdca222a40b700bd641107790a63656db',
  'b677fa84152ab043ccfcba99740a35d4538a72aef7e73c7a6d2d331b17fb7beb',
];

final Uint8List _pepperBytes = _buildPepper();

bool looksLikeEdgeManifestEnvelope(Map<String, Object?> data) {
  return _asInt(data['v']) == _envelopeVersion &&
      data['n'] is String &&
      data['c'] is String &&
      data['t'] is String;
}

Map<String, Object?> decryptEdgeManifestEnvelope(
  Map<String, Object?> envelope,
  String token,
) {
  if (_asInt(envelope['v']) != _envelopeVersion) {
    throw const EdgeManifestCryptoException('Unsupported subscription format.');
  }
  if ((envelope['kid'] ?? '').toString() != _envelopeKid) {
    throw const EdgeManifestCryptoException(
      'Subscription key version is not supported. Update the client.',
    );
  }
  if ((envelope['alg'] ?? '').toString() != _envelopeAlg) {
    throw const EdgeManifestCryptoException('Unsupported subscription cipher.');
  }

  final nonce = _b64UrlDecode(_asString(envelope['n']));
  final cipher = _b64UrlDecode(_asString(envelope['c']));
  final tag = _b64UrlDecode(_asString(envelope['t']));
  if (nonce.length != 16 || tag.length != 32 || cipher.isEmpty) {
    throw const EdgeManifestCryptoException(
      'Subscription payload is corrupted.',
    );
  }

  final keys = _deriveKeys(token);
  final expectedTag = Hmac(
    sha256,
    keys[1],
  ).convert([...utf8.encode('$_kdfInfo|'), ...nonce, ...cipher]).bytes;
  if (!_constantTimeEqual(tag, expectedTag)) {
    throw const EdgeManifestCryptoException(
      'Subscription payload could not be verified.',
    );
  }

  final plain = _xorWithStream(cipher, nonce, keys[0]);
  final Object? decoded;
  try {
    decoded = jsonDecode(utf8.decode(plain));
  } on FormatException {
    throw const EdgeManifestCryptoException(
      'Subscription payload is corrupted.',
    );
  }
  if (decoded is! Map) {
    throw const EdgeManifestCryptoException(
      'Subscription payload is corrupted.',
    );
  }
  return decoded.map<String, Object?>(
    (key, value) => MapEntry(key.toString(), value),
  );
}

List<Uint8List> _deriveKeys(String token) {
  final prk = Hmac(
    sha256,
    _pepperBytes,
  ).convert(utf8.encode('$_kdfInfo|$token')).bytes;
  final encKey = Hmac(sha256, prk).convert(utf8.encode('enc')).bytes;
  final macKey = Hmac(sha256, prk).convert(utf8.encode('mac')).bytes;
  return [Uint8List.fromList(encKey), Uint8List.fromList(macKey)];
}

Uint8List _xorWithStream(Uint8List input, List<int> nonce, List<int> key) {
  final output = Uint8List(input.length);
  final hmac = Hmac(sha256, key);
  var counter = 0;
  for (var offset = 0; offset < input.length; offset += 32) {
    final counterBytes = ByteData(8)..setUint64(0, counter);
    final block = hmac.convert([
      ...nonce,
      ...counterBytes.buffer.asUint8List(),
    ]).bytes;
    final end = offset + 32 < input.length ? offset + 32 : input.length;
    for (var i = offset; i < end; i++) {
      output[i] = input[i] ^ block[i - offset];
    }
    counter++;
  }
  return output;
}

Uint8List _buildPepper() {
  final pepper = _hexToBytes(_pepperParts.first);
  for (final part in _pepperParts.skip(1)) {
    final bytes = _hexToBytes(part);
    for (var i = 0; i < pepper.length; i++) {
      pepper[i] ^= bytes[i];
    }
  }
  return pepper;
}

Uint8List _hexToBytes(String hex) {
  final out = Uint8List(hex.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

Uint8List _b64UrlDecode(String value) {
  if (value.isEmpty) {
    throw const EdgeManifestCryptoException(
      'Subscription payload is corrupted.',
    );
  }
  try {
    return Uint8List.fromList(base64Url.decode(base64Url.normalize(value)));
  } on FormatException {
    throw const EdgeManifestCryptoException(
      'Subscription payload is corrupted.',
    );
  }
}

bool _constantTimeEqual(List<int> a, List<int> b) {
  if (a.length != b.length) {
    return false;
  }
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

String _asString(Object? value) => value?.toString().trim() ?? '';

int _asInt(Object? value) {
  if (value is num) return value.toInt();
  return int.tryParse(value?.toString() ?? '') ?? 0;
}

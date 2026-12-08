import 'dart:convert';

/// Parsed payload from `rawtty pair` QR code (`rawtty://pair?d=<base64url JSON>`).
class QrPairingPayload {
  const QrPairingPayload({
    required this.version,
    required this.hostName,
    required this.username,
    required this.routes,
    required this.hostKeyPins,
    required this.nonce,
    required this.pairSecretB64,
    required this.bootstrapKeyPem,
    required this.expiresAtEpochSec,
  });

  final int version;
  final String hostName;
  final String username;
  final List<String> routes;
  final List<String> hostKeyPins;
  final String nonce;
  final String pairSecretB64;
  final String bootstrapKeyPem;
  final int expiresAtEpochSec;

  bool get isExpired {
    final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    return expiresAtEpochSec <= 0 || nowSec > expiresAtEpochSec;
  }

  static QrPairingPayload parse(String rawInput) {
    final trimmed = rawInput.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('Empty pairing payload');
    }

    String b64Data;
    if (trimmed.startsWith('rawtty://')) {
      final uri = Uri.tryParse(trimmed);
      if (uri == null || uri.host.toLowerCase() != 'pair') {
        throw const FormatException('Expected rawtty://pair?d=... URI');
      }
      final d = uri.queryParameters['d'];
      if (d == null || d.isEmpty) {
        throw const FormatException('Missing ?d= payload parameter');
      }
      b64Data = d;
    } else {
      b64Data = trimmed;
    }

    final jsonBytes = _decodeBase64Url(b64Data);
    final decoded = jsonDecode(utf8.decode(jsonBytes));
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Pairing payload is not a JSON object');
    }

    final version = (decoded['v'] as num?)?.toInt() ?? 0;
    if (version != 1) {
      throw FormatException('Unsupported pairing QR version: $version');
    }
    final hostName = ((decoded['host'] as String?) ?? '').trim();
    final username = ((decoded['user'] as String?) ?? '').trim();
    final routes = ((decoded['routes'] as List?) ?? const [])
        .whereType<String>()
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    final fpRaw = ((decoded['fp'] as String?) ?? '').trim();
    final hostKeyPins = fpRaw
        .split(',')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    final nonce = ((decoded['nonce'] as String?) ?? '').trim();
    final secret = ((decoded['secret'] as String?) ?? '').trim();
    final bkeyB64 = ((decoded['bkey'] as String?) ?? '').trim();
    final exp = (decoded['exp'] as num?)?.toInt() ?? 0;

    if (username.isEmpty ||
        routes.isEmpty ||
        hostKeyPins.isEmpty ||
        nonce.isEmpty ||
        secret.isEmpty ||
        bkeyB64.isEmpty ||
        exp <= 0) {
      throw const FormatException('Pairing QR is missing required fields');
    }

    final bootstrapPem = utf8.decode(_decodeBase64Url(bkeyB64));
    if (!bootstrapPem.contains('BEGIN OPENSSH PRIVATE KEY')) {
      throw const FormatException('Invalid bootstrap key in pairing QR');
    }

    return QrPairingPayload(
      version: version,
      hostName: hostName.isEmpty ? routes.first : hostName,
      username: username,
      routes: routes,
      hostKeyPins: hostKeyPins,
      nonce: nonce,
      pairSecretB64: secret,
      bootstrapKeyPem: bootstrapPem,
      expiresAtEpochSec: exp,
    );
  }

  static List<int> _decodeBase64Url(String input) {
    var s = input.trim().replaceAll('-', '+').replaceAll('_', '/');
    final rem = s.length % 4;
    if (rem == 2) {
      s += '==';
    } else if (rem == 3) {
      s += '=';
    } else if (rem == 1) {
      throw const FormatException('Invalid base64url length');
    }
    return base64Decode(s);
  }
}

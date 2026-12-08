import 'dart:convert';

/// Parsed payload from `rawtty pair` QR code:
/// - Compact v1 query format (~230 chars -> 28-row terminal QR):
///   `rawtty://pair?v=1&h=<host>&u=<user>&r=<r1,r2>&f=<urlsafe_sha256>&n=<nonce>&s=<secret>&k=<32B_ed25519_seed_b64url>&e=<exp>`
/// - Legacy JSON format (`rawtty://pair?d=<base64url JSON>`).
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

  /// Either an OpenSSH PEM private key or `"seed:<base64url-32-byte-ed25519-seed>"`.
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

    if (trimmed.startsWith('rawtty://')) {
      final uri = Uri.tryParse(trimmed);
      if (uri == null || uri.host.toLowerCase() != 'pair') {
        throw const FormatException('Expected rawtty://pair?... URI');
      }
      final q = uri.queryParameters;
      if (q.containsKey('k')) {
        return _parseCompactQuery(q);
      }
      final d = q['d'];
      if (d == null || d.isEmpty) {
        throw const FormatException('Missing pairing payload parameters');
      }
      return _parseLegacyBase64Json(d);
    }

    return _parseLegacyBase64Json(trimmed);
  }

  static QrPairingPayload _parseCompactQuery(Map<String, String> q) {
    final version = int.tryParse((q['v'] ?? '').trim()) ?? 0;
    if (version != 1) {
      throw FormatException('Unsupported pairing QR version: $version');
    }
    final hostName = (q['h'] ?? '').trim();
    final username = (q['u'] ?? '').trim();
    final routes = (q['r'] ?? '')
        .split(',')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    final hostKeyPins = (q['f'] ?? '')
        .split(',')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .map(_normalizeSha256Pin)
        .toList();
    final nonce = (q['n'] ?? '').trim();
    final secret = (q['s'] ?? '').trim();
    final seedB64 = (q['k'] ?? '').trim();
    final exp = int.tryParse((q['e'] ?? '').trim()) ?? 0;

    if (username.isEmpty ||
        routes.isEmpty ||
        hostKeyPins.isEmpty ||
        nonce.isEmpty ||
        secret.isEmpty ||
        seedB64.isEmpty ||
        exp <= 0) {
      throw const FormatException('Pairing QR is missing required fields');
    }

    final seedBytes = _decodeBase64Url(seedB64);
    if (seedBytes.length != 32) {
      throw const FormatException('Invalid bootstrap Ed25519 seed length');
    }

    return QrPairingPayload(
      version: version,
      hostName: hostName.isEmpty ? routes.first : hostName,
      username: username,
      routes: routes,
      hostKeyPins: hostKeyPins,
      nonce: nonce,
      pairSecretB64: secret,
      bootstrapKeyPem: 'seed:$seedB64',
      expiresAtEpochSec: exp,
    );
  }

  static String _normalizeSha256Pin(String raw) {
    if (raw.startsWith('SHA256:')) return raw;
    // Restore standard base64 characters from compact URL-safe encoding.
    final std = raw.replaceAll('-', '+').replaceAll('_', '/');
    return 'SHA256:$std';
  }

  static QrPairingPayload _parseLegacyBase64Json(String b64Data) {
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

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import '../core/deep_link_router.dart';

/// Runtime-configurable Spike B relay defaults injected only via `--dart-define`
/// or the in-app debug drawer (never hardcoded in the public repository).
const String kDefaultRelayUrl = String.fromEnvironment(
  'RAWTTY_RELAY_URL',
  defaultValue: '',
);
const String kDefaultSealToken = String.fromEnvironment(
  'RAWTTY_SEAL_TOKEN',
  defaultValue: '',
);

/// Coordinates native X25519 identity + APNs/FCM push token + `/v1/seal` handle exchange,
/// and forwards notification taps into [DeepLinkRouter].
class PushService extends ChangeNotifier {
  PushService({required this.deepLinkRouter});

  final DeepLinkRouter deepLinkRouter;

  String platform = '';
  String deviceId = '';
  String publicKeyB64 = '';
  String pushToken = '';
  String sealedHandle = '';
  String relayUrl = kDefaultRelayUrl;
  String sealToken = kDefaultSealToken;
  String lastStatus = 'Not initialized';
  bool busy = false;
  bool _initialized = false;

  Future<void> init() async {
    if (_initialized) return;
    _initialized = true;

    kRawttyPushChannel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'onPushToken':
          final token = call.arguments as String? ?? '';
          if (token.isNotEmpty) {
            pushToken = token;
            lastStatus = 'Push token received (${token.length} chars)';
            notifyListeners();
          }
        case 'onPushError':
          lastStatus = 'Push registration error: ${call.arguments}';
          notifyListeners();
        case 'onTerminalDeepLink':
          final tid = call.arguments as String? ?? '';
          if (tid.isNotEmpty) {
            deepLinkRouter.emitTerminalId(tid);
          }
      }
    });

    await refreshIdentity();
    await deepLinkRouter.pullColdStartTerminalId();
  }

  Future<void> refreshIdentity() async {
    try {
      final raw = await kRawttyPushChannel.invokeMapMethod<String, dynamic>(
        'ensurePushIdentity',
      );
      if (raw != null) {
        platform = (raw['platform'] as String?) ?? platform;
        deviceId = (raw['device_id'] as String?) ?? deviceId;
        publicKeyB64 = (raw['public_key_b64'] as String?) ?? publicKeyB64;
        final token = raw['push_token'] as String?;
        if (token != null && token.isNotEmpty) {
          pushToken = token;
        }
        lastStatus = pushToken.isEmpty
            ? 'Device identity ready; request permission for push token'
            : 'Identity + push token ready';
        notifyListeners();
      }
    } on MissingPluginException {
      lastStatus = 'Native push channel unavailable on this platform';
      notifyListeners();
    } catch (e) {
      lastStatus = 'Identity error: $e';
      notifyListeners();
    }
  }

  Future<void> requestPermissionAndToken() async {
    try {
      await kRawttyPushChannel.invokeMethod<bool>('requestPushPermission');
      await refreshIdentity();
    } on MissingPluginException {
      lastStatus = 'Native push permission unavailable on this platform';
      notifyListeners();
    } catch (e) {
      lastStatus = 'Permission error: $e';
      notifyListeners();
    }
  }

  Future<void> sealWithRelay({
    required String url,
    required String bearerToken,
  }) async {
    relayUrl = url.trim().replaceAll(RegExp(r'/+$'), '');
    sealToken = bearerToken.trim();

    final parsedUri = Uri.tryParse(relayUrl);
    if (parsedUri == null || parsedUri.scheme.toLowerCase() != 'https') {
      lastStatus = 'Relay URL must use https://';
      notifyListeners();
      return;
    }
    if (sealToken.isEmpty) {
      lastStatus = 'Seal bearer token is required';
      notifyListeners();
      return;
    }
    if (pushToken.isEmpty || deviceId.isEmpty || platform.isEmpty) {
      lastStatus = 'Missing push token or device identity';
      notifyListeners();
      return;
    }

    busy = true;
    lastStatus = 'Calling POST $relayUrl/v1/seal...';
    notifyListeners();

    try {
      final resp = await http
          .post(
            Uri.parse('$relayUrl/v1/seal'),
            headers: {
              'Content-Type': 'application/json',
              'Authorization': 'Bearer $sealToken',
            },
            body: jsonEncode({
              'platform': platform,
              'push_token': pushToken,
              'device_id': deviceId,
            }),
          )
          .timeout(const Duration(seconds: 10));

      if (resp.statusCode == 200) {
        final decoded = jsonDecode(resp.body) as Map<String, dynamic>;
        sealedHandle = (decoded['handle'] as String?) ?? '';
        lastStatus = sealedHandle.isNotEmpty
            ? 'Sealed handle ready (${sealedHandle.length} chars)'
            : 'Relay returned empty handle';
      } else {
        lastStatus = 'Seal failed: HTTP ${resp.statusCode} ${resp.body}';
      }
    } catch (e) {
      lastStatus = 'Seal request failed: $e';
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  String buildSpikeSendCommand({String terminalId = 't7'}) {
    final url = relayUrl.isEmpty ? '<RELAY_URL>' : relayUrl;
    final h = sealedHandle.isEmpty ? '<SEALED_HANDLE>' : sealedHandle;
    final pk = publicKeyB64.isEmpty ? '<DEVICE_PUBKEY_B64>' : publicKeyB64;
    final did = deviceId.isEmpty ? '<DEVICE_ID>' : deviceId;
    return './scripts/spike-b-send.sh '
        '--relay "$url" '
        '--handle "$h" '
        '--pubkey "$pk" '
        '--device-id "$did" '
        '--terminal-id "$terminalId" '
        '--body "Claude Code is Blocked"';
  }
}

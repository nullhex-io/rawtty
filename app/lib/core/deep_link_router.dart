import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Shared native channel used by iOS AppDelegate and Android MainActivity for push & deep links.
const MethodChannel kRawttyPushChannel = MethodChannel('io.nullhex.rawtty/push');

/// Decoupled deep-link router established in Phase 1 so Phase 2 (terminal attach)
/// and Phase 3 (push notification tap) stay independent until Phase 3.5 integration.
class DeepLinkRouter extends ChangeNotifier {
  String? _pendingTerminalId;

  String? get pendingTerminalId => _pendingTerminalId;

  void emitTerminalId(String terminalId) {
    final trimmed = terminalId.trim();
    if (trimmed.isEmpty) return;
    _pendingTerminalId = trimmed;
    notifyListeners();
  }

  String? consumeTerminalId() {
    final id = _pendingTerminalId;
    _pendingTerminalId = null;
    return id;
  }

  /// Parses `rawtty://terminal/<id>` URIs into a terminal ID.
  static String? parseUri(Uri uri) {
    if (uri.scheme.toLowerCase() != 'rawtty' ||
        uri.host.toLowerCase() != 'terminal') {
      return null;
    }
    final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    if (segments.isEmpty) return null;
    return segments.join('/');
  }

  Future<void> pullColdStartTerminalId() async {
    try {
      final tid = await kRawttyPushChannel.invokeMethod<String>(
        'getInitialTerminalId',
      );
      if (tid != null && tid.isNotEmpty) {
        emitTerminalId(tid);
      }
    } on MissingPluginException {
      // Desktop/widget tests without native push platform channel.
    } on PlatformException {
      // Non-fatal on cold start.
    }
  }
}

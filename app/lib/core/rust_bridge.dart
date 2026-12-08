import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';

import 'frb/api.dart' as frb;
import 'frb/frb_generated.dart';
import 'frb/session.dart';
import 'frb/ssh.dart';

export 'frb/session.dart';
export 'frb/ssh.dart';
export 'frb/vt.dart';

/// Platform-aware initialization and thin wrapper around `rawtty-core` FRB bindings.
class RawttyBridge {
  RawttyBridge._();

  static Future<void>? _initFuture;

  static Future<void> ensureInitialized() {
    final existing = _initFuture;
    if (existing != null) return existing;
    final fut = _doInit().catchError((Object err) {
      _initFuture = null;
      throw err;
    });
    _initFuture = fut;
    return fut;
  }

  static Future<void> _doInit() async {
    final ExternalLibrary lib;
    if (Platform.isIOS || Platform.isMacOS) {
      // Static librawtty_core.a + libghostty-vt-fat.a are -force_load'd into Runner.
      lib = ExternalLibrary.process(iKnowHowToUseIt: true);
    } else if (Platform.isAndroid) {
      lib = ExternalLibrary.open('librawtty_core.so');
    } else if (Platform.isLinux) {
      lib = _openLinuxLibrary();
    } else {
      throw UnsupportedError('Unsupported platform: ${Platform.operatingSystem}');
    }
    await RustLib.init(externalLibrary: lib);
  }

  static ExternalLibrary _openLinuxLibrary() {
    const candidates = [
      'librawtty_core.so',
      '../rust/target/release/librawtty_core.so',
      '../rust/target/debug/librawtty_core.so',
    ];
    for (final path in candidates) {
      if (path == 'librawtty_core.so' || File(path).existsSync()) {
        try {
          return ExternalLibrary.open(path);
        } catch (_) {
          // Try next candidate.
        }
      }
    }
    return ExternalLibrary.open('librawtty_core.so');
  }

  static Future<String> vtSmokeCheck() async {
    await ensureInitialized();
    return frb.vtSmokeCheck();
  }

  static Future<List<RemoteTerminalInfo>> listRemoteTerminals(
    HostConfig config,
  ) async {
    await ensureInitialized();
    return frb.listRemoteTerminals(config: config);
  }

  static Stream<TerminalEvent> connectTerminal({
    required String sessionId,
    required HostConfig config,
    required String terminalId,
    required int cols,
    required int rows,
  }) async* {
    await ensureInitialized();
    yield* frb.connectTerminal(
      sessionId: sessionId,
      config: config,
      terminalId: terminalId,
      cols: cols,
      rows: rows,
    );
  }

  static Future<void> sendInput(String sessionId, List<int> data) async {
    await ensureInitialized();
    return frb.sendInput(sessionId: sessionId, data: data);
  }

  static Future<void> sendResize(String sessionId, int cols, int rows) async {
    await ensureInitialized();
    return frb.sendResize(sessionId: sessionId, cols: cols, rows: rows);
  }

  static Future<void> sendInterrupt(String sessionId) async {
    await ensureInitialized();
    return frb.sendInterrupt(sessionId: sessionId);
  }

  static Future<void> scrollTerminal(String sessionId, int deltaLines) async {
    await ensureInitialized();
    return frb.scrollTerminal(sessionId: sessionId, deltaLines: deltaLines);
  }

  static Future<void> reconnectTerminal(String sessionId) async {
    await ensureInitialized();
    return frb.reconnectTerminal(sessionId: sessionId);
  }

  static Future<void> disconnectTerminal(String sessionId) async {
    await ensureInitialized();
    return frb.disconnectTerminal(sessionId: sessionId);
  }
}

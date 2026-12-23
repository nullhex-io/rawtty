import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';

import 'frb/api.dart' as frb;
import 'frb/frb_generated.dart';
import 'frb/host.dart';
import 'frb/session.dart';
import 'frb/ssh.dart';

export 'frb/host.dart';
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

  // ===========================================================================
  // Milestone 1: Multiplexed Host Connection, Spaces/Events & QR Pairing
  // ===========================================================================

  static Stream<HostEvent> connectHost({
    required String hostId,
    required HostConfig config,
  }) async* {
    await ensureInitialized();
    yield* frb.connectHost(hostId: hostId, config: config);
  }

  static Future<void> disconnectHost(String hostId) async {
    await ensureInitialized();
    return frb.disconnectHost(hostId: hostId);
  }

  static Future<void> pingHost(String hostId) async {
    await ensureInitialized();
    return frb.pingHost(hostId: hostId);
  }

  static Future<void> reconnectHost(String hostId) async {
    await ensureInitialized();
    return frb.reconnectHost(hostId: hostId);
  }

  static Future<void> attachHostTerminal({
    required String hostId,
    required String terminalId,
    required int cols,
    required int rows,
    bool resumed = false,
    bool observe = false,
  }) async {
    await ensureInitialized();
    return frb.attachHostTerminal(
      hostId: hostId,
      terminalId: terminalId,
      cols: cols,
      rows: rows,
      resumed: resumed,
      observe: observe,
    );
  }

  static Future<void> detachHostTerminal(String hostId) async {
    await ensureInitialized();
    return frb.detachHostTerminal(hostId: hostId);
  }

  static Future<void> hostSendInput({
    required String hostId,
    required String terminalId,
    required BigInt attachGen,
    required List<int> data,
  }) async {
    await ensureInitialized();
    return frb.hostSendInput(
      hostId: hostId,
      terminalId: terminalId,
      attachGen: attachGen,
      data: data,
    );
  }

  static Future<void> hostSendResize({
    required String hostId,
    required String terminalId,
    required BigInt attachGen,
    required int cols,
    required int rows,
  }) async {
    await ensureInitialized();
    return frb.hostSendResize(
      hostId: hostId,
      terminalId: terminalId,
      attachGen: attachGen,
      cols: cols,
      rows: rows,
    );
  }

  static Future<void> hostScrollTerminal(String hostId, int deltaLines) async {
    await ensureInitialized();
    return frb.hostScrollTerminal(hostId: hostId, deltaLines: deltaLines);
  }

  static Future<void> hostScrollHistory(String hostId, int deltaLines) async {
    await ensureInitialized();
    return frb.hostScrollHistory(hostId: hostId, deltaLines: deltaLines);
  }

  static Future<String> hostSelectionText({
    required String hostId,
    required int epoch,
    required int startRow,
    required int startCol,
    required int endRow,
    required int endCol,
  }) async {
    await ensureInitialized();
    return frb.hostSelectionText(
      hostId: hostId,
      epoch: epoch,
      startRow: startRow,
      startCol: startCol,
      endRow: endRow,
      endCol: endCol,
    );
  }

  static Future<PromptSendOutcome> hostSendPrompt({
    required String hostId,
    required String terminalId,
    required String text,
  }) async {
    await ensureInitialized();
    return frb.hostSendPrompt(
      hostId: hostId,
      terminalId: terminalId,
      text: text,
    );
  }

  static Future<String> hostInterruptTerminal({
    required String hostId,
    required String terminalId,
  }) async {
    await ensureInitialized();
    return frb.hostInterruptTerminal(hostId: hostId, terminalId: terminalId);
  }

  static Future<void> hostMarkSeen({
    required String hostId,
    required String terminalId,
    required BigInt turn,
  }) async {
    await ensureInitialized();
    return frb.hostMarkSeen(hostId: hostId, terminalId: terminalId, turn: turn);
  }

  static Future<String> hostReadTerminalText({
    required String hostId,
    required String terminalId,
    int lines = 120,
  }) async {
    await ensureInitialized();
    return frb.hostReadTerminalText(
      hostId: hostId,
      terminalId: terminalId,
      lines: lines,
    );
  }

  static Future<HostGitChanges> hostGitChanges({
    required String hostId,
    required String cwd,
  }) async {
    await ensureInitialized();
    return frb.hostGitChanges(hostId: hostId, cwd: cwd);
  }

  static Future<HostFile> hostReadFile({
    required String hostId,
    required String cwd,
    required String path,
  }) async {
    await ensureInitialized();
    return frb.hostReadFile(hostId: hostId, cwd: cwd, path: path);
  }

  static Future<List<RemoteTemplateInfo>> hostListTemplates(
    String hostId,
  ) async {
    await ensureInitialized();
    return frb.hostListTemplates(hostId: hostId);
  }

  static Future<String> hostCreateTerminal({
    required String hostId,
    required String commandOrTemplate,
    String? cwd,
    String? name,
    String? spaceId,
  }) async {
    await ensureInitialized();
    return frb.hostCreateTerminal(
      hostId: hostId,
      commandOrTemplate: commandOrTemplate,
      cwd: cwd,
      name: name,
      spaceId: spaceId,
    );
  }

  static Future<void> hostKillTerminal({
    required String hostId,
    required String terminalId,
  }) async {
    await ensureInitialized();
    return frb.hostKillTerminal(hostId: hostId, terminalId: terminalId);
  }

  static Future<PutFileOutcome> hostPutFile({
    required String hostId,
    required String terminalId,
    required String name,
    required List<int> data,
  }) async {
    await ensureInitialized();
    return frb.hostPutFile(
      hostId: hostId,
      terminalId: terminalId,
      name: name,
      data: data,
    );
  }

  static Future<String> hostGetUsage({
    required String hostId,
    bool forceRefresh = false,
  }) async {
    await ensureInitialized();
    return frb.hostGetUsage(hostId: hostId, forceRefresh: forceRefresh);
  }

  static Future<GeneratedSshKeypair> generateSshKeypair(String comment) async {
    await ensureInitialized();
    return frb.generateSshKeypair(comment: comment);
  }

  static Future<List<ProbedRouteKey>> probeSshHostKeys(
    List<String> routes,
  ) async {
    await ensureInitialized();
    return frb.probeSshHostKeys(routes: routes);
  }

  static Future<String> computePairingSas({
    required String pairSecretB64,
    required String nonce,
    required String sshPubkey,
  }) async {
    await ensureInitialized();
    return frb.computePairingSas(
      pairSecretB64: pairSecretB64,
      nonce: nonce,
      sshPubkey: sshPubkey,
    );
  }

  static Future<String> enrollViaQrSsh({
    required List<String> routes,
    required String username,
    required String bootstrapKeyPem,
    required String expectedHostKeySha256,
    required String nonce,
    required String enrollJson,
  }) async {
    await ensureInitialized();
    return frb.enrollViaQrSsh(
      routes: routes,
      username: username,
      bootstrapKeyPem: bootstrapKeyPem,
      expectedHostKeySha256: expectedHostKeySha256,
      nonce: nonce,
      enrollJson: enrollJson,
    );
  }

  static Future<String> updatePushOverSsh({
    required HostConfig config,
    required String updateJson,
  }) async {
    await ensureInitialized();
    return frb.updatePushOverSsh(config: config, updateJson: updateJson);
  }

  static Future<void> openHostTunnel({
    required HostConfig config,
    required int port,
  }) async {
    await ensureInitialized();
    return frb.openHostTunnel(config: config, port: port);
  }

  static Future<void> closeHostTunnel() async {
    await ensureInitialized();
    return frb.closeHostTunnel();
  }

  // ===========================================================================
  // Legacy M0 Single-Session Helpers
  // ===========================================================================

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

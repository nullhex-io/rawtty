import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:rawtty/core/deep_link_router.dart';
import 'package:rawtty/core/rust_bridge.dart';
import 'package:rawtty/push/push_service.dart';
import 'package:rawtty/state/host_controller.dart';
import 'package:rawtty/storage/app_state_store.dart';
import 'package:rawtty/storage/native_vault.dart';
import 'package:rawtty/ui/rawtty_shell.dart';

const _host = SavedHost(
  id: 'h1',
  name: 'host',
  routes: ['192.0.2.10:22'],
  username: 'user',
  hostKeyPins: ['SHA256:abc'],
  remoteCommand: 'connect',
  sshKeyRef: 'k1',
  deviceId: 'd1',
);

HostTerminalInfo _term(String address) => HostTerminalInfo(
  address: address,
  name: address,
  title: '',
  cwd: '/home/user',
  state: 'live',
  cols: 80,
  rows: 24,
  createdMs: BigInt.from(1000),
  reported: false,
  turn: BigInt.zero,
  seenTurn: BigInt.zero,
  keep: false,
  tasks: const [],
);

/// Records what the shell asks for instead of opening a connection.
class _RecordingController extends HostController {
  _RecordingController({required super.store, required super.pushService});

  final List<String?> opened = [];
  final List<String> pushSyncs = [];

  @override
  Future<void> selectHost(SavedHost host, {String? initialTerminalId}) async =>
      opened.add(initialTerminalId);

  @override
  Future<bool> syncPushTokenToActiveHost() async {
    pushSyncs.add(activeHost!.id);
    return true;
  }
}

/// A phone looks up each host's key while the hosts load, which takes a moment.
class _SlowVault extends InMemoryNativeVault {
  _SlowVault(super.dirPath);

  final Completer<void> ready = Completer<void>();

  @override
  Future<bool> hasSecret(String keyRef) => ready.future.then((_) => true);
}

void main() {
  late Directory tmp;
  late AppStateStore store;
  late DeepLinkRouter router;
  late PushService push;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('rawtty_safety_test_');
    store = AppStateStore(vault: InMemoryNativeVault(tmp.path));
    router = DeepLinkRouter();
    push = PushService(deepLinkRouter: router);
  });
  tearDown(() async {
    await store.flushNow();
    tmp.deleteSync(recursive: true);
  });

  Widget shell(HostController controller) => MaterialApp(
    home: MediaQuery(
      data: const MediaQueryData(size: Size(951, 669)),
      child: RawttyShell(
        store: store,
        controller: controller,
        pushService: push,
        deepLinkRouter: router,
      ),
    ),
  );

  test('Choosing the open host again attaches its session again', () async {
    await store.load();
    await store.upsertHost(_host, sshPrivateKeyPem: 'TEST-PEM');
    final controller = HostController(store: store, pushService: push);
    final attaches = <String?>[];
    controller.attachOverride = attaches.add;
    controller.debugSeedSession(
      connectionState: 'connected',
      activeHost: _host,
      selectedTerminalId: 't1',
      activeAttachGen: BigInt.from(5),
      terminals: [_term('t1')],
    );
    // There is no native core in a test, so the connection itself fails.
    try {
      await controller.selectHost(_host);
    } catch (_) {}
    for (final kind in ['connection_state', 'state_sync']) {
      controller.debugHostEvent(
        HostEvent(
          kind: kind,
          state: 'connected',
          terminals: [_term('t1')],
          spaces: const [],
          attachGen: BigInt.zero,
          turn: BigInt.zero,
        ),
      );
    }
    expect(attaches, ['t1']);
  });

  testWidgets('Ctrl armed in one session does not reach the next', (tester) async {
    await tester.runAsync(() async {
      await store.load();
      await store.upsertHost(_host, sshPrivateKeyPem: 'TEST-PEM');
    });
    final controller = HostController(store: store, pushService: push);
    final sent = <int>[];
    controller.sendRawBytesOverride = sent.addAll;
    void open(String id) => controller.debugSeedSession(
      connectionState: 'connected',
      activeHost: _host,
      selectedTerminalId: id,
      terminals: [_term('t1'), _term('t2')],
    );
    open('t1');
    tester.view.physicalSize = const Size(951, 669);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(shell(controller));
    await tester.pump(const Duration(milliseconds: 300));

    await tester.tap(find.text('Ctrl'));
    await tester.pump();
    open('t2');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC, character: 'c');
    expect(utf8.decode(sent), 'c');
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('A notification tapped before the hosts are loaded opens its session', (
    tester,
  ) async {
    await tester.runAsync(() async {
      await store.load();
      await store.upsertHost(_host, sshPrivateKeyPem: 'TEST-PEM');
    });
    final vault = _SlowVault(tmp.path);
    store = AppStateStore(vault: vault);
    final controller = _RecordingController(store: store, pushService: push);
    await tester.pumpWidget(shell(controller));
    router.emitTerminalId('t7');
    vault.ready.complete();
    await tester.pump();
    expect(controller.opened, ['t7']);
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('Each host gets the push token once it is connected', (tester) async {
    await tester.runAsync(() => store.load());
    push.pushToken = 'token';
    final controller = _RecordingController(store: store, pushService: push);
    await tester.pumpWidget(shell(controller));
    for (final id in ['h1', 'h1', 'h2', 'h1']) {
      controller.debugSeedSession(
        connectionState: 'connected',
        activeHost: SavedHost.fromJson({..._host.toJson(), 'id': id}),
      );
      await tester.pump();
    }
    expect(controller.pushSyncs, ['h1', 'h2']);
    await tester.pump(const Duration(seconds: 5));
  });

  test('A host that could not be saved is not listed', () async {
    await store.load();
    // The write goes to this path first; a folder there makes it fail as a full disk would.
    Directory('${tmp.path}/hosts.json.tmp').createSync();
    await expectLater(
      store.upsertHost(_host, sshPrivateKeyPem: 'TEST-PEM'),
      throwsA(isA<FileSystemException>()),
    );
    expect(store.hosts, isEmpty);
  });
}

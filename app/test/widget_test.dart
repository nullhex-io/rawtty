import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:rawtty/core/deep_link_router.dart';
import 'package:rawtty/core/rust_bridge.dart';
import 'package:rawtty/core/terminal_input_adapter.dart';
import 'package:rawtty/main.dart';
import 'package:rawtty/pairing/qr_pairing_payload.dart';
import 'package:rawtty/push/push_service.dart';
import 'package:rawtty/state/host_controller.dart';
import 'package:rawtty/storage/app_state_store.dart';
import 'package:rawtty/storage/native_vault.dart';
import 'package:rawtty/terminal/terminal_view_model.dart';
import 'package:rawtty/ui/chat_view.dart';
import 'package:rawtty/ui/layout_traits.dart';

HostTerminalInfo _term({
  required String address,
  String? name,
  String title = '',
  String state = 'live',
  bool reported = false,
  String? statusState,
  String? statusKind,
  String? statusMsg,
  int turn = 0,
  int seenTurn = 0,
  int createdMs = 1000,
  int? statusMs,
  String? spaceId,
  String? foregroundName,
}) {
  return HostTerminalInfo(
    address: address,
    name: name,
    title: title,
    cwd: '/home/matt',
    state: state,
    cols: 80,
    rows: 24,
    createdMs: BigInt.from(createdMs),
    reported: reported,
    statusState: statusState,
    statusKind: statusKind,
    statusMsg: statusMsg,
    statusMs: statusMs != null ? BigInt.from(statusMs) : null,
    turn: BigInt.from(turn),
    seenTurn: BigInt.from(seenTurn),
    spaceId: spaceId,
    foregroundName: foregroundName,
    keep: false,
  );
}

void main() {
  test(
    'FlutterTextInputAdapter handles empty-buffer backspace, sticky Ctrl, and bracketed paste',
    () {
      final received = <List<int>>[];
      var bracketed = true;
      final adapter = FlutterTextInputAdapter();
      adapter.attach(
        onBytes: received.add,
        onStateChanged: () {},
        isBracketedPaste: () => bracketed,
        isAppCursorKeys: () => false,
      );

      // Deleting sentinel emits DEL (0x7f).
      adapter.updateEditingValue(const TextEditingValue(text: ''));
      expect(received.last, equals(const [0x7f]));

      // Sticky Ctrl + 'c' emits ETX (0x03) and clears Ctrl.
      adapter.toggleStickyCtrl();
      expect(adapter.ctrlActive, isTrue);
      adapter.updateEditingValue(const TextEditingValue(text: '\u200Bc'));
      expect(received.last, equals(const [0x03]));
      expect(adapter.ctrlActive, isFalse);

      // Bracketed paste wraps payload with CSI 200~ ... CSI 201~ and strips embedded end markers.
      adapter.sendPasteText('echo hi\x1b[201~evil\n');
      expect(
        String.fromCharCodes(received.last),
        equals('\x1b[200~echo hievil\r\x1b[201~'),
      );

      // Raw paste when bracketed paste mode is off.
      bracketed = false;
      adapter.sendPasteText('ok');
      expect(String.fromCharCodes(received.last), equals('ok'));

      adapter.detach();
    },
  );

  test(
    'DeepLinkRouter parses rawtty://terminal/<id> and emits pending target',
    () {
      expect(
        DeepLinkRouter.parseUri(Uri.parse('rawtty://terminal/t7')),
        equals('t7'),
      );
      expect(
        DeepLinkRouter.parseUri(Uri.parse('rawtty://terminal/dex%2Ft12')),
        equals('dex/t12'),
      );
      expect(DeepLinkRouter.parseUri(Uri.parse('https://example.com')), isNull);

      final router = DeepLinkRouter();
      router.emitTerminalId('t9');
      expect(router.pendingTerminalId, equals('t9'));
      expect(router.consumeTerminalId(), equals('t9'));
      expect(router.pendingTerminalId, isNull);
    },
  );

  test(
    'TerminalViewModel applies incremental dirty-row updates without clearing clean rows',
    () {
      final vm = TerminalViewModel();
      vm.applySnapshot(
        const TerminalSnapshot(
          fullRedraw: true,
          cols: 80,
          rows: 4,
          defaultFgArgb: 0xFFE6EAF0,
          defaultBgArgb: 0xFF0C0E12,
          cursor: CursorSnapshot(x: 0, y: 0, visible: true, style: 1),
          dirtyRows: [
            DirtyRow(
              y: 0,
              runs: [
                TerminalRun(
                  startCol: 0,
                  colSpan: 9,
                  text: 'rawtty ok',
                  fgArgb: 0xFFE6EAF0,
                  bgArgb: 0xFF0C0E12,
                  flags: 0,
                  isWide: false,
                ),
              ],
            ),
          ],
          title: 'hc',
          programStatus: null,
          altScreen: false,
          bracketedPaste: false,
          appCursorKeys: false,
        ),
      );
      expect(vm.gridRows[0].first.text, equals('rawtty ok'));

      // Partial update to row 1 preserves row 0.
      vm.applySnapshot(
        const TerminalSnapshot(
          fullRedraw: false,
          cols: 80,
          rows: 4,
          defaultFgArgb: 0xFFE6EAF0,
          defaultBgArgb: 0xFF0C0E12,
          cursor: CursorSnapshot(x: 3, y: 1, visible: true, style: 1),
          dirtyRows: [
            DirtyRow(
              y: 1,
              runs: [
                TerminalRun(
                  startCol: 0,
                  colSpan: 3,
                  text: 'row',
                  fgArgb: 0xFFE6EAF0,
                  bgArgb: 0xFF0C0E12,
                  flags: 0,
                  isWide: false,
                ),
              ],
            ),
          ],
          title: 'hc',
          programStatus: null,
          altScreen: false,
          bracketedPaste: false,
          appCursorKeys: false,
        ),
      );
      expect(vm.gridRows[0].first.text, equals('rawtty ok'));
      expect(vm.gridRows[1].first.text, equals('row'));

      // Reset clears grid and altScreen state cleanly for terminal switches.
      vm.reset();
      expect(vm.gridRows[0], isEmpty);
      expect(vm.altScreen, isFalse);
    },
  );

  test(
    'AppStateStore purges orphan secrets on fresh install, recovers from .bak, and flags missing vault keys',
    () async {
      final tmp = Directory.systemTemp.createTempSync('rawtty_store_test_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });

      final vault = InMemoryNativeVault(tmp.path);
      await vault.putSecret('orphan_key', 'stale_pem');

      // First launch with no hosts.json should purge orphaned Keychain items.
      final store1 = AppStateStore(vault: vault);
      await store1.load();
      expect(await vault.hasSecret('orphan_key'), isFalse);

      // Save a host with a vault secret, then save again so hosts.json.bak exists.
      const host = SavedHost(
        id: 'host-1',
        name: 'dex',
        routes: ['192.168.50.10:22', '100.64.0.1:22'],
        username: 'matt',
        hostKeyPins: ['SHA256:abc123'],
        remoteCommand: '~/.local/bin/herdr-core connect',
        sshKeyRef: 'host_key_1',
      );
      await store1.upsertHost(host, sshPrivateKeyPem: 'PEM-DATA');
      await store1.upsertHost(host.copyWith(name: 'dex-updated'));
      store1.dispose();

      // Corrupt primary hosts.json -> loader must recover from hosts.json.bak.
      File('${tmp.path}/hosts.json').writeAsStringSync('{corrupt json');
      final store2 = AppStateStore(vault: vault);
      await store2.load();
      expect(store2.hosts.length, equals(1));
      expect(store2.hosts.first.id, equals('host-1'));
      expect(store2.hosts.first.needsRepair, isFalse);
      store2.dispose();

      // Delete secret from vault -> reload must flag needsRepair = true.
      await vault.deleteSecret('host_key_1');
      final store3 = AppStateStore(vault: vault);
      await store3.load();
      expect(store3.hosts.length, equals(1));
      expect(store3.hosts.first.needsRepair, isTrue);
      store3.dispose();

      // Restart after corrupt hosts.json quarantine (no primary or .bak) must NOT purge secrets.
      await vault.putSecret('keep_me', 'VALUABLE_PEM');
      for (final f in [File('${tmp.path}/hosts.json'), File('${tmp.path}/hosts.json.bak')]) {
        if (f.existsSync()) f.deleteSync();
      }
      final store4 = AppStateStore(vault: vault);
      await store4.load();
      expect(await vault.hasSecret('keep_me'), isTrue);
      expect(store4.loadWarning, isNotNull);
      store4.dispose();
    },
  );

  test('QrPairingPayload parses valid rawtty://pair payload and rejects malformed input', () {
    final bkeyB64 = base64Url
        .encode(
          utf8.encode(
            '-----BEGIN OPENSSH PRIVATE KEY-----\ntest\n-----END OPENSSH PRIVATE KEY-----\n',
          ),
        )
        .replaceAll('=', '');
    final jsonPayload = jsonEncode({
      'v': 1,
      'host': 'dex',
      'user': 'matt',
      'routes': ['192.168.50.10:22', '100.64.0.1:22'],
      'fp': 'SHA256:pin1,SHA256:pin2',
      'nonce': 'nonce-abc',
      'secret': 'secret-xyz',
      'bkey': bkeyB64,
      'exp': 4102444800,
    });
    final uri =
        'rawtty://pair?d=${base64Url.encode(utf8.encode(jsonPayload)).replaceAll('=', '')}';

    final parsed = QrPairingPayload.parse(uri);
    expect(parsed.hostName, equals('dex'));
    expect(parsed.username, equals('matt'));
    expect(parsed.routes, equals(['192.168.50.10:22', '100.64.0.1:22']));
    expect(parsed.hostKeyPins, equals(['SHA256:pin1', 'SHA256:pin2']));
    expect(parsed.isExpired, isFalse);

    expect(
      () => QrPairingPayload.parse('rawtty://terminal/t1'),
      throwsFormatException,
    );
    expect(() => QrPairingPayload.parse(''), throwsFormatException);

    // Compact v1 query format (~230 chars -> 28-row terminal QR) with 32-byte raw Ed25519 seed.
    final seedB64 = base64Url.encode(List<int>.filled(32, 7)).replaceAll('=', '');
    final compactUri =
        'rawtty://pair?v=1&h=dex&u=matt&r=192.168.1.10:22,100.64.0.10:22'
        '&f=A5HozGqT4SPo7YejKlPtbdI-OOsCAF0DbUIXX0qLEm4'
        '&n=p123456789012&s=secret12345678901234567890123456&k=$seedB64&e=4102444800';
    final compact = QrPairingPayload.parse(compactUri);
    expect(compact.hostName, equals('dex'));
    expect(compact.username, equals('matt'));
    expect(compact.routes, equals(['192.168.1.10:22', '100.64.0.10:22']));
    expect(
      compact.hostKeyPins,
      equals(['SHA256:A5HozGqT4SPo7YejKlPtbdI+OOsCAF0DbUIXX0qLEm4']),
    );
    expect(compact.bootstrapKeyPem, equals('seed:$seedB64'));
    expect(compact.isExpired, isFalse);
  });

  test('SessionClassifier filters agents vs terminals, sorts attention-first, and groups Spaces', () {
    final items = [
      _term(
        address: 't1',
        name: 'bash',
        reported: false,
        foregroundName: 'zsh',
        createdMs: 2000,
        spaceId: 'sp-rawtty',
      ),
      _term(
        address: 't2',
        name: 'done-read',
        reported: true,
        statusState: 'done',
        turn: 2,
        seenTurn: 2,
        statusMs: 4000,
        spaceId: 'sp-rawtty',
      ),
      _term(
        address: 't3',
        name: 'working-agent',
        reported: true,
        statusState: 'working',
        turn: 3,
        seenTurn: 2,
        statusMs: 3000,
        spaceId: 'sp-infra',
      ),
      _term(
        address: 't4',
        name: 'blocked-agent',
        reported: true,
        statusState: 'blocked',
        statusKind: 'permission',
        turn: 4,
        seenTurn: 3,
        statusMs: 1500,
        spaceId: 'sp-rawtty',
      ),
      _term(
        address: 't5',
        name: 'unread-done',
        reported: true,
        statusState: 'done',
        turn: 5,
        seenTurn: 2,
        statusMs: 5000,
      ),
      // Historical reported=true shell with null status and python3 foreground -> Terminal, NOT Agent.
      _term(
        address: 't6',
        name: 'stones-world',
        reported: true,
        statusState: null,
        foregroundName: 'python3',
        turn: 2,
        seenTurn: 0,
        createdMs: 1200,
      ),
      // Finished exited agent -> excluded from live Agents/Terms/All counts.
      _term(
        address: 't7',
        name: 'old-agent',
        state: 'finished',
        reported: true,
        statusState: 'done',
        foregroundName: 'claude',
        createdMs: 500,
      ),
    ];

    final agents = SessionClassifier.filterAndSort(
      items,
      filter: SessionFilterMode.agents,
      sort: SessionSortMode.attention,
    );
    expect(agents.map((t) => t.address).toList(), equals(['t4', 't3', 't5', 't2']));

    final shells = SessionClassifier.filterAndSort(
      items,
      filter: SessionFilterMode.terminals,
      sort: SessionSortMode.attention,
    );
    expect(shells.map((t) => t.address).toList(), equals(['t1', 't6']));
    expect(SessionClassifier.isUnread(items[5]), isFalse); // t6 python3 shell never fires unread badge

    final allLive = SessionClassifier.filterAndSort(
      items,
      filter: SessionFilterMode.all,
      sort: SessionSortMode.attention,
    );
    expect(allLive.any((t) => t.address == 't7'), isFalse);

    final groups = SessionClassifier.groupBySpaces(agents, const [
      HostSpaceInfo(id: 'sp-rawtty', name: 'rawtty', folder: '/dev/rawtty'),
      HostSpaceInfo(id: 'sp-infra', name: 'infra', folder: '/dev/infra'),
    ]);
    expect(groups.map((g) => g.name).toList(), equals(['rawtty', 'infra', 'Other']));
    expect(groups.first.attentionCount, equals(1)); // t4 blocked+unread
  });

  test('LayoutTraits enforces split hysteresis, hinge clearance, and iPhone Duo rail geometry', () {
    // Hysteresis around 620pt: stays compact if previously compact, stays wide if previously wide.
    final compact = LayoutTraits.compute(
      windowSize: const Size(620, 900),
      viewPadding: EdgeInsets.zero,
      viewInsets: EdgeInsets.zero,
      displayFeatures: const [],
      wasWideSplit: false,
    );
    expect(compact.isWideSplit, isFalse);

    final stayedWide = LayoutTraits.compute(
      windowSize: const Size(620, 900),
      viewPadding: EdgeInsets.zero,
      viewInsets: EdgeInsets.zero,
      displayFeatures: const [],
      wasWideSplit: true,
    );
    expect(stayedWide.isWideSplit, isTrue);

    // Hinge clearance: vertical fold at x=300..312 snaps sidebar clear to <= 288.
    final unfolded = LayoutTraits.compute(
      windowSize: const Size(950, 700),
      viewPadding: EdgeInsets.zero,
      viewInsets: EdgeInsets.zero,
      displayFeatures: const [
        DisplayFeature(
          bounds: Rect.fromLTWH(300, 0, 12, 700),
          type: DisplayFeatureType.hinge,
          state: DisplayFeatureState.postureFlat,
        ),
      ],
      wasWideSplit: false,
    );
    expect(unfolded.isWideSplit, isTrue);
    expect(unfolded.clampSidebarWidth(305), lessThanOrEqualTo(288.0));

    // iPhone Duo cover screen: right padding 68pt, top 0pt -> rail starts at y=236pt and shrinks with keyboard.
    final duoClosedKb = LayoutTraits.compute(
      windowSize: const Size(466, 678),
      viewPadding: const EdgeInsets.only(right: 68, bottom: 20),
      viewInsets: EdgeInsets.zero,
      displayFeatures: const [],
      wasWideSplit: false,
    );
    expect(duoClosedKb.hasDuoRail, isTrue);
    expect(duoClosedKb.duoRailAxis, equals(DuoRailAxis.verticalRight));
    expect(duoClosedKb.duoRailRect!.top, equals(236.0));
    expect(duoClosedKb.duoRailMaxSlots, equals(5));

    final duoOpenKb = LayoutTraits.compute(
      windowSize: const Size(430, 560),
      viewPadding: const EdgeInsets.only(right: 68, bottom: 20),
      viewInsets: const EdgeInsets.only(bottom: 300),
      displayFeatures: const [],
      wasWideSplit: false,
    );
    expect(duoOpenKb.hasDuoRail, isFalse);

    // Unfolded horizontal Duo (2853x2007 = 951x669pt): wide split + vertical right rail!
    final duoUnfoldedH = LayoutTraits.compute(
      windowSize: const Size(951, 669),
      viewPadding: const EdgeInsets.only(right: 80, bottom: 20),
      viewInsets: EdgeInsets.zero,
      displayFeatures: const [],
      wasWideSplit: false,
    );
    expect(duoUnfoldedH.isWideSplit, isTrue);
    expect(duoUnfoldedH.hasDuoRail, isTrue);
    expect(duoUnfoldedH.duoRailAxis, equals(DuoRailAxis.verticalRight));
    expect(duoUnfoldedH.duoRailMaxSlots, equals(5));

    // Unfolded vertical Duo (2007x2853 = 669x951pt): wide split EVEN when opened straight into vertical,
    // plus horizontal top-left rail beside top-right clock/Island!
    final duoUnfoldedV = LayoutTraits.compute(
      windowSize: const Size(669, 951),
      viewPadding: const EdgeInsets.only(top: 82, bottom: 20),
      viewInsets: EdgeInsets.zero,
      displayFeatures: const [],
      wasWideSplit: false,
    );
    expect(duoUnfoldedV.isWideSplit, isTrue);
    expect(duoUnfoldedV.hasDuoRail, isTrue);
    expect(duoUnfoldedV.duoRailAxis, equals(DuoRailAxis.horizontalTop));
    expect(duoUnfoldedV.duoRailRect!.right, equals(445.0));
    expect(duoUnfoldedV.duoRailMaxSlots, equals(5));

    // Landscape regular iPhone Pro (852x393pt, symmetric left/right safe areas): MUST NOT get Duo rail!
    final iphoneLandscape = LayoutTraits.compute(
      windowSize: const Size(852, 393),
      viewPadding: const EdgeInsets.only(left: 62, right: 62, bottom: 21),
      viewInsets: EdgeInsets.zero,
      displayFeatures: const [],
      wasWideSplit: false,
    );
    expect(iphoneLandscape.hasDuoRail, isFalse);

    // Narrow horizontal strip (362pt < 368pt needed for 5x68+4x6) caps at 4 slots without overflowing.
    final narrowTop = LayoutTraits.compute(
      windowSize: const Size(596, 900),
      viewPadding: const EdgeInsets.only(top: 82, bottom: 20),
      viewInsets: EdgeInsets.zero,
      displayFeatures: const [],
      wasWideSplit: false,
    );
    expect(narrowTop.duoRailMaxSlots, equals(4));
  });

  testWidgets('RawttyApp shows welcome pairing actions when no hosts are saved', (
    tester,
  ) async {
    final tmp = Directory.systemTemp.createTempSync('rawtty_app_test_');
    addTearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });
    final store = AppStateStore(vault: InMemoryNativeVault(tmp.path));
    await tester.runAsync(() => store.load());

    await tester.pumpWidget(RawttyApp(stateStore: store));
    await tester.pumpAndSettle();

    expect(find.text('Pair Host via QR'), findsOneWidget);
    expect(find.text('Add Host Manually (TOFU)'), findsOneWidget);
    store.dispose();
  });

  testWidgets(
    'ChatActivityView disables free-text composer and shows safe key controls when blocked or alt-screen',
    (tester) async {
      final tmp = Directory.systemTemp.createTempSync('rawtty_chat_test_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      final store = AppStateStore(vault: InMemoryNativeVault(tmp.path));
      await tester.runAsync(() => store.load());
      final router = DeepLinkRouter();
      final push = PushService(deepLinkRouter: router);
      final controller = HostController(store: store, pushService: push);

      // 1) Normal live idle agent -> free-text composer is visible.
      controller.debugSeedSession(
        connectionState: 'connected',
        selectedTerminalId: 't1',
        terminals: [
          _term(
            address: 't1',
            name: 'claude',
            reported: true,
            statusState: 'idle',
            statusMsg: 'Ready',
            turn: 2,
          ),
        ],
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ChatActivityView(
              store: store,
              controller: controller,
              onSwitchToVt: () {},
              onBackToSessions: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsOneWidget);
      expect(find.text('Open Raw VT'), findsNothing);

      // 2) Agent transitions to blocked permission prompt -> free-text composer hidden, safe raw-key bar shown!
      controller.debugSeedSession(
        connectionState: 'connected',
        selectedTerminalId: 't1',
        terminals: [
          _term(
            address: 't1',
            name: 'claude',
            reported: true,
            statusState: 'blocked',
            statusKind: 'permission',
            statusMsg: 'Allow Bash command?',
            turn: 3,
          ),
        ],
      );
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsNothing);
      expect(find.text('AGENT PROMPT - ACTION REQUIRED'), findsOneWidget);
      expect(find.text('Open Raw VT'), findsOneWidget);
      expect(find.text('Enter'), findsOneWidget);
      expect(find.text('Esc'), findsOneWidget);

      controller.dispose();
      push.dispose();
      router.dispose();
      store.dispose();
    },
  );

  testWidgets(
    'HostController image paste formats shell paths safely and inserts uploaded image path in ChatActivityView',
    (tester) async {
      expect(
        HostController.formatShellPathForPaste('/tmp/hc-1/paste.png'),
        equals('/tmp/hc-1/paste.png'),
      );
      expect(
        HostController.formatShellPathForPaste("/tmp/my pics/a'b.png"),
        equals(r"'/tmp/my pics/a'\''b.png'"),
      );

      final tmp = Directory.systemTemp.createTempSync('rawtty_img_test_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      final vault = InMemoryNativeVault(tmp.path)
        ..nextClipboardImage = NativeImagePayload(
          name: 'clip.png',
          bytes: Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 1, 2, 3]),
        );
      final store = AppStateStore(vault: vault);
      await tester.runAsync(() => store.load());
      final router = DeepLinkRouter();
      final push = PushService(deepLinkRouter: router);
      final controller = HostController(store: store, pushService: push);

      String? uploadedName;
      int? uploadedBytes;
      controller.putFileOverride = (hostId, tid, name, bytes) async {
        uploadedName = name;
        uploadedBytes = bytes.length;
        return '/tmp/hc-t1/clip.png';
      };

      controller.debugSeedSession(
        connectionState: 'connected',
        activeHost: const SavedHost(
          id: 'h1',
          name: 'dex',
          routes: ['192.0.2.10:22'],
          username: 'dev',
          hostKeyPins: ['SHA256:abc'],
          remoteCommand: 'herdr-core connect',
          sshKeyRef: 'k1',
        ),
        selectedTerminalId: 't1',
        terminals: [
          _term(
            address: 't1',
            name: 'claude',
            reported: true,
            statusState: 'idle',
            statusMsg: 'Ready',
            turn: 2,
          ),
        ],
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ChatActivityView(
              store: store,
              controller: controller,
              onSwitchToVt: () {},
              onBackToSessions: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(Icons.add_photo_alternate_outlined));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Paste clipboard image'));
      await tester.pumpAndSettle();

      expect(uploadedName, equals('clip.png'));
      expect(uploadedBytes, equals(7));
      final tf = tester.widget<TextField>(find.byType(TextField));
      expect(tf.controller?.text, contains('/tmp/hc-t1/clip.png '));

      controller.dispose();
      push.dispose();
      router.dispose();
      store.dispose();
    },
  );
}

import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:rawtty/core/deep_link_router.dart';
import 'package:rawtty/core/rust_bridge.dart';
import 'package:rawtty/core/terminal_input_adapter.dart';
import 'package:rawtty/main.dart';
import 'package:rawtty/pairing/qr_pairing_payload.dart';
import 'package:rawtty/push/live_activity_service.dart';
import 'package:rawtty/push/push_service.dart';
import 'package:rawtty/state/host_controller.dart';
import 'package:rawtty/storage/app_state_store.dart';
import 'package:rawtty/storage/native_vault.dart';
import 'package:rawtty/terminal/terminal_view_model.dart';
import 'package:rawtty/theme/rawtty_theme.dart';
import 'package:rawtty/ui/chat_transcript_parser.dart';
import 'package:rawtty/ui/chat_view.dart';
import 'package:rawtty/ui/layout_traits.dart';
import 'package:rawtty/ui/rawtty_shell.dart';
import 'package:rawtty/ui/settings_sheet.dart';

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

      // iOS Spacebar floating-cursor trackpad drag emits arrow keys cleanly.
      received.clear();
      adapter.updateFloatingCursor(
        RawFloatingCursorPoint(
          offset: const Offset(100, 100),
          state: FloatingCursorDragState.Start,
        ),
      );
      adapter.updateFloatingCursor(
        RawFloatingCursorPoint(
          offset: const Offset(126, 100),
          state: FloatingCursorDragState.Update,
        ),
      );
      adapter.updateFloatingCursor(
        RawFloatingCursorPoint(
          offset: const Offset(112, 122),
          state: FloatingCursorDragState.Update,
        ),
      );
      adapter.updateFloatingCursor(
        RawFloatingCursorPoint(state: FloatingCursorDragState.End),
      );
      expect(
        received.map(String.fromCharCodes).toList(),
        equals(['\x1b[C', '\x1b[C', '\x1b[D', '\x1b[B']),
      );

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

  testWidgets(
    'SettingsScreen updates font, theme, custom background photo, and persists preferences safely',
    (tester) async {
      // Path-traversal guard on customBackgroundFile in prefs JSON.
      final sanitized = AppPreferences.fromJson({
        'custom_background_file': '../secret.png',
        'theme_id': 'oled',
        'font_id': 'jetbrains',
        'line_height': 1.25,
        'cursor_style': 'bar',
        'show_keybar': false,
        'show_duo_rail': false,
        'haptics_enabled': false,
        'agent_default_view': 'chat',
      });
      expect(sanitized.customBackgroundFile, isNull);
      expect(sanitized.themeId, equals('oled'));
      expect(sanitized.fontId, equals('jetbrains'));
      expect(sanitized.lineHeight, equals(1.25));
      expect(sanitized.cursorStyle, equals('bar'));
      expect(sanitized.showKeybar, isFalse);
      expect(sanitized.showDuoRail, isFalse);
      expect(sanitized.hapticsEnabled, isFalse);
      expect(sanitized.agentDefaultView, equals('chat'));

      expect(RawttyFontPreset.all.length, greaterThanOrEqualTo(6));
      expect(RawttyThemePreset.all.length, greaterThanOrEqualTo(9));

      final tmp = Directory.systemTemp.createTempSync('rawtty_settings_test_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      final vault = InMemoryNativeVault(tmp.path)
        ..nextPickedImage = NativeImagePayload(
          name: 'bg.png',
          bytes: Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 1, 2, 3, 4]),
        );
      final store = AppStateStore(vault: vault);
      await tester.runAsync(() => store.load());

      await tester.pumpWidget(
        MaterialApp(home: SettingsScreen(store: store)),
      );
      await tester.pumpAndSettle();

      // Switch font to JetBrains Mono
      await tester.tap(find.text('JetBrains Mono'));
      await tester.pumpAndSettle();
      expect(store.prefs.fontId, equals('jetbrains'));

      // Switch theme to OLED Black
      await tester.scrollUntilVisible(find.text('OLED Black'), 200);
      await tester.tap(find.text('OLED Black'));
      await tester.pumpAndSettle();
      expect(store.prefs.themeId, equals('oled'));

      // Pick a custom background photo -> saved to appSupportDir + excluded from backup
      await tester.scrollUntilVisible(find.text('Choose Background Photo'), 250);
      await tester.runAsync(() async {
        await store.saveCustomBackground(vault.nextPickedImage!.bytes, ext: 'png');
      });
      await tester.pumpAndSettle();
      expect(store.prefs.backdropId, equals('image'));
      expect(store.prefs.customBackgroundFile, isNotNull);
      expect(File(store.customBackgroundPath!).existsSync(), isTrue);
      expect(vault.excludedPaths, contains(store.customBackgroundPath));

      // Reload from disk -> all visual preferences persist cleanly!
      await tester.runAsync(() => store.flushNow());
      final reloaded = AppStateStore(vault: vault);
      await tester.runAsync(() => reloaded.load());
      expect(reloaded.prefs.fontId, equals('jetbrains'));
      expect(reloaded.prefs.themeId, equals('oled'));
      expect(reloaded.prefs.backdropId, equals('image'));
      expect(reloaded.prefs.customBackgroundFile, equals(store.prefs.customBackgroundFile));

      // Reset clears custom wallpaper file on disk too.
      final oldBg = store.customBackgroundPath!;
      await tester.runAsync(() => store.resetAppearanceDefaults());
      expect(store.prefs.themeId, equals('midnight'));
      expect(store.prefs.fontId, equals('system'));
      expect(store.prefs.backdropId, equals('solid'));
      expect(File(oldBg).existsSync(), isFalse);

      reloaded.dispose();
      store.dispose();
    },
  );

  test(
    'ChatTranscriptParser strips TUI chrome, merges history + live output, and reflows agent prose',
    () {
      const backfill = '''
> fix the failing tests in parser
● Ran (cargo test --workspace)
  all 17 tests passed

All patched and live in Release 60 with the
duplicate Telegram loop completely stopped.
''';
      final live = [
        'All patched and live in Release 60 with the',
        'duplicate Telegram loop completely stopped.',
        '',
        '```dart',
        'final x = 1;',
        '```',
        '──────────────────────────────',
        '> ',
        '? for shortcuts   Gemini 4 Neon · high',
      ];

      final merged = ChatTranscriptParser.mergeHistoryAndLive(
        backfillText: backfill,
        liveLines: live,
      );
      expect(merged.any((l) => l.contains('for shortcuts')), isFalse);

      final blocks = ChatTranscriptParser.parse(merged, terminalCols: 54);
      expect(blocks.length, equals(3));
      expect(blocks[0].kind, equals(ChatBlockKind.user));
      expect(blocks[0].text, equals('fix the failing tests in parser'));
      expect(blocks[1].kind, equals(ChatBlockKind.tool));
      expect(blocks[1].summary, contains('Ran (cargo test'));
      expect(blocks[2].kind, equals(ChatBlockKind.agent));
      // Wrapped prose lines joined cleanly while fenced code block preserved verbatim!
      expect(
        blocks[2].text,
        contains('All patched and live in Release 60 with the duplicate Telegram loop completely stopped.'),
      );
      expect(blocks[2].text, contains('```dart\nfinal x = 1;\n```'));

      // Regression checks from independent review:
      // 1) Claude Code 2-space continuation indent reflows cleanly;
      // 2) User prompt & prose mentioning "gpt-4" / "claude sonnet" are NEVER stripped;
      // 3) Short separate file paths are NOT glued together.
      final regBlocks = ChatTranscriptParser.parse([
        '> compare gpt-4 and claude sonnet on this diff',
        '⏺ Both gpt-4 and claude sonnet flagged the same',
        '  two-space wrapped continuation line cleanly.',
        '',
        'app/lib/a.dart',
        'app/lib/b.dart',
      ], terminalCols: 54);
      expect(regBlocks.length, equals(2));
      expect(regBlocks[0].kind, equals(ChatBlockKind.user));
      expect(regBlocks[0].text, contains('gpt-4 and claude sonnet'));
      expect(
        regBlocks[1].text,
        contains('Both gpt-4 and claude sonnet flagged the same two-space wrapped continuation line cleanly.'),
      );
      expect(regBlocks[1].text, contains('app/lib/a.dart\napp/lib/b.dart'));

      // 4) Pipe tables (Markdown, short 2-col, Unicode box, AND multi-line wrapped CLI tables)
      //    parse into structured ChatBlockKind.table while wrapped dash rules and shell pipes stay clean.
      final tableBlocks = ChatTranscriptParser.parse([
        'Setting | Resolution | Notes',
        '--------+------------+------',
        'Current | 3456x1440  | Best',
      ], terminalCols: 60);
      expect(tableBlocks.length, equals(1));
      expect(tableBlocks[0].kind, equals(ChatBlockKind.table));
      expect(tableBlocks[0].table!.headers, equals(['Setting', 'Resolution', 'Notes']));
      expect(tableBlocks[0].table!.rows, equals([['Current', '3456x1440', 'Best']]));

      final shortTable = ChatTranscriptParser.parse([
        'a | b',
        '--|--',
        '1 | 2',
      ], terminalCols: 60);
      expect(shortTable.length, equals(1));
      expect(shortTable[0].kind, equals(ChatBlockKind.table));
      expect(shortTable[0].table!.headers, equals(['a', 'b']));
      expect(shortTable[0].table!.rows, equals([['1', '2']]));

      // Multi-line wrapped CLI table (like agy / rich narrow-terminal output) merges wrapped headers & cells!
      final wrappedCliTable = ChatTranscriptParser.parse([
        'Here is the tradeoff:',
        '',
        'Setting    | Resolution | ~Size /  | Notes',
        '           | (exact     | 1 hr     |',
        '           | 2.4:1)     | (active) |',
        '───────────┼────────────┼──────────┼─────────────────────',
        '----------',
        'Current    | 3456x1440  | ~9 to 14 | Best YouTube quality',
        '           |            | GB       | (1440p HEVC)',
        '1440p AV1  | 3456x1440  | ~6 to 9  | Same quality tier',
        '(RTX       |            | GB       | ~30% smaller',
        '5090)      |            |          | natively supported',
        '',
        '----------------------------------------------------------------------------------',
        '----------',
        'Which way do you want to go?',
      ], terminalCols: 60);
      expect(wrappedCliTable.length, equals(3));
      expect(wrappedCliTable[0].kind, equals(ChatBlockKind.agent));
      expect(wrappedCliTable[1].kind, equals(ChatBlockKind.table));
      expect(
        wrappedCliTable[1].table!.headers,
        equals(['Setting', 'Resolution (exact 2.4:1)', '~Size / 1 hr (active)', 'Notes']),
      );
      expect(wrappedCliTable[1].table!.rows.length, equals(2));
      expect(
        wrappedCliTable[1].table!.rows[0],
        equals(['Current', '3456x1440', '~9 to 14 GB', 'Best YouTube quality (1440p HEVC)']),
      );
      expect(
        wrappedCliTable[1].table!.rows[1],
        equals(['1440p AV1 (RTX 5090)', '3456x1440', '~6 to 9 GB', 'Same quality tier ~30% smaller natively supported']),
      );
      expect(wrappedCliTable[2].kind, equals(ChatBlockKind.agent));
      expect(wrappedCliTable[2].text, equals('Which way do you want to go?'));
      expect(wrappedCliTable[2].text, isNot(contains('---')));

      final boxTable = ChatTranscriptParser.parse([
        '┌────────┬─────────┐',
        '│ Model  │ Latency │',
        '├────────┼─────────┤',
        '│ Neon   │ 120ms   │',
        '└────────┴─────────┘',
      ], terminalCols: 60);
      expect(boxTable.length, equals(1));
      expect(boxTable[0].kind, equals(ChatBlockKind.table));
      expect(boxTable[0].table!.headers, equals(['Model', 'Latency']));
      expect(boxTable[0].table!.rows, equals([['Neon', '120ms']]));

      final shellPipeBlocks = ChatTranscriptParser.parse([
        r'$ cat foo.log | grep error',
        '---',
        r'$ echo ok | wc -l',
      ], terminalCols: 60);
      expect(shellPipeBlocks.every((b) => b.kind != ChatBlockKind.table), isTrue);

      // Grouped Markdown table with blank first cell & single-dash n/a row keeps every row intact!
      final mdGrouped = ChatTranscriptParser.parse([
        '| Env | Key | Value |',
        '|-----|-----|-------|',
        '| prod | A | 1 |',
        '|      | B | 2 |',
        '| - | - | - |',
      ], terminalCols: 60);
      expect(mdGrouped.length, equals(1));
      expect(mdGrouped[0].kind, equals(ChatBlockKind.table));
      expect(mdGrouped[0].table!.rows.length, equals(3));
      expect(mdGrouped[0].table!.rows[1], equals(['', 'B', '2']));
      expect(mdGrouped[0].table!.rows[2], equals(['-', '-', '-']));

      // Diff hunk line `+---` is never stripped as a horizontal rule.
      final diffBlock = ChatTranscriptParser.parse([
        '+---',
        'kept line',
      ], terminalCols: 60);
      expect(diffBlock.length, equals(1));
      expect(diffBlock[0].text, contains('+---'));
    },
  );

  test('HostUsageSnapshot parses multi-provider quota JSON cleanly', () {
    const raw = '''
    {
      "schema_version": 1,
      "updated_at_ms": 1796770972418,
      "providers": [
        {
          "id": "gemini",
          "name": "Gemini",
          "windows": [
            {"label": "5h", "used_percent": 10, "reset_at": "2026-12-09T00:16:23Z"},
            {"label": "7d", "used_percent": 32}
          ]
        },
        {
          "id": "claude",
          "name": "Claude",
          "windows": [{"label": "7d", "used_percent": 83}]
        }
      ]
    }
    ''';
    final snap = HostUsageSnapshot.tryParse(raw);
    expect(snap, isNotNull);
    expect(snap!.providers.length, equals(2));
    expect(snap.providers[0].maxUsedPercent, equals(32));
    expect(snap.providers[0].windows[0].resetAt, isNotNull);
    expect(snap.providers[1].name, equals('Claude'));
    expect(snap.providers[1].windows[0].usedPercent, equals(83));
    expect(snap.peakUsedPercent, equals(83));
  });

  testWidgets(
    'Unfolded Duo rail shows zero-duplicate shortcuts, resolves Next/Last targets, and opens Usage sheet without overflow',
    (tester) async {
      final tmp = Directory.systemTemp.createTempSync('rawtty_rail_test_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      final vault = InMemoryNativeVault(tmp.path);
      final store = AppStateStore(vault: vault);
      await tester.runAsync(() async {
        await store.load();
        await store.upsertHost(
          const SavedHost(
            id: 'h1',
            name: 'dex',
            routes: ['192.0.2.10:22'],
            username: 'matt',
            hostKeyPins: ['SHA256:abc'],
            remoteCommand: 'herdr-core connect',
            sshKeyRef: 'k1',
          ),
          sshPrivateKeyPem: 'TEST-PEM',
        );
      });

      final router = DeepLinkRouter();
      final push = PushService(deepLinkRouter: router);
      final controller = HostController(store: store, pushService: push);

      final snap = HostUsageSnapshot.tryParse('''
      {
        "schema_version": 1,
        "updated_at_ms": 1796770972418,
        "providers": [
          {
            "id": "claude",
            "name": "Claude",
            "windows": [
              {"label": "7d", "used_percent": 83, "reset_label": "Monday 14:30 UTC very long reset label"}
            ]
          }
        ]
      }
      ''');

      controller.debugSeedSession(
        connectionState: 'connected',
        activeHost: store.hosts.first,
        selectedTerminalId: 't1',
        previousTerminalId: 't2',
        usageSnapshot: snap,
        terminals: [
          _term(
            address: 't1',
            name: 'agent-1',
            reported: true,
            statusState: 'idle',
            turn: 2,
            seenTurn: 2,
          ),
          _term(
            address: 't2',
            name: 'agent-2',
            reported: true,
            statusState: 'done',
            turn: 3,
            seenTurn: 3,
          ),
          _term(
            address: 't3',
            name: 'agent-blocked',
            reported: true,
            statusState: 'blocked',
            statusKind: 'permission',
            turn: 4,
            seenTurn: 3,
          ),
        ],
      );

      // Next jumps to other blocked/unread session t3; Last resolves previous live session t2.
      expect(controller.otherAttentionCount, equals(1));
      expect(controller.resolveNextTargetTerminalId(), equals('t3'));
      expect(controller.previousLiveTerminalId, equals('t2'));

      // Render unfolded horizontal iPhone Duo (951x669pt with 80pt right status strip).
      tester.view.physicalSize = const Size(951, 669);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(951, 669),
              viewPadding: EdgeInsets.only(right: 80, bottom: 20),
            ),
            child: RawttyShell(
              store: store,
              controller: controller,
              pushService: push,
              deepLinkRouter: router,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Unfolded Duo rail renders the 5 non-duplicate controls (no Hold ^C / Esc / Tab duplicates).
      expect(find.text('Hide'), findsOneWidget);
      expect(find.text('Next !'), findsOneWidget);
      expect(find.text('Last'), findsOneWidget);
      expect(find.text('New +'), findsOneWidget);
      expect(find.text('83%'), findsWidgets);
      expect(find.text('Hold ^C'), findsNothing);

      // Tapping Hide collapses the sidebar and flips label to List.
      await tester.tap(find.text('Hide'));
      await tester.pumpAndSettle();
      expect(find.text('List'), findsOneWidget);

      // Tapping the peak usage pill opens the AI Provider Usage sheet without overflow.
      await tester.tap(find.text('83%').last);
      await tester.pumpAndSettle();
      expect(find.text('AI Provider Usage'), findsOneWidget);
      expect(find.text('Claude'), findsOneWidget);
      Navigator.of(tester.element(find.text('AI Provider Usage'))).pop();
      await tester.pumpAndSettle();

      // Folded Duo cover posture (466x678pt, 68pt right strip) also removes duplicate Chat/Esc/Tab/Hold ^C.
      tester.view.physicalSize = const Size(466, 678);
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(466, 678),
              viewPadding: EdgeInsets.only(right: 68, bottom: 20),
            ),
            child: RawttyShell(
              store: store,
              controller: controller,
              pushService: push,
              deepLinkRouter: router,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Tabs'), findsOneWidget);
      expect(find.text('Next !'), findsOneWidget);
      expect(find.text('Last'), findsOneWidget);
      expect(find.text('83%'), findsWidgets);
      expect(find.text('New +'), findsOneWidget);
      expect(find.text('Hold ^C'), findsNothing);
      expect(find.text('A-'), findsNothing);
      expect(find.text('A+'), findsNothing);

      controller.dispose();
      push.dispose();
      router.dispose();
      store.dispose();
    },
  );

  testWidgets(
    'Session pinning persists per host, sorts pinned first into PINNED group, and toggles live from header',
    (tester) async {
      final tmp = Directory.systemTemp.createTempSync('rawtty_pin_test_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      final vault = InMemoryNativeVault(tmp.path);
      final store = AppStateStore(vault: vault);
      const host = SavedHost(
        id: 'h1',
        name: 'dex',
        routes: ['192.0.2.10:22'],
        username: 'matt',
        hostKeyPins: ['SHA256:abc'],
        remoteCommand: 'herdr-core connect',
        sshKeyRef: 'k1',
      );
      await tester.runAsync(() async {
        await store.load();
        await store.upsertHost(host, sshPrivateKeyPem: 'TEST-PEM');
      });

      final router = DeepLinkRouter();
      final push = PushService(deepLinkRouter: router);
      final controller = HostController(store: store, pushService: push);
      controller.debugSeedSession(
        connectionState: 'connected',
        activeHost: host,
        selectedTerminalId: 't2',
        spaces: const [
          HostSpaceInfo(id: 'sp-1', name: 'rawtty', folder: '/dev/rawtty'),
        ],
        terminals: [
          _term(
            address: 't1',
            name: 'blocked-agent',
            reported: true,
            statusState: 'blocked',
            spaceId: 'sp-1',
            statusMs: 5000,
          ),
          _term(
            address: 't2',
            name: 'quiet-shell',
            foregroundName: 'bash',
            spaceId: 'sp-1',
            createdMs: 1000,
          ),
        ],
      );

      // Before pinning: t1 (blocked) sorts before t2 (quiet-shell).
      expect(controller.visibleTerminals.map((t) => t.address).toList(), equals(['t1', 't2']));

      tester.view.physicalSize = const Size(951, 669);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(size: Size(951, 669)),
            child: RawttyShell(
              store: store,
              controller: controller,
              pushService: push,
              deepLinkRouter: router,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Tap Pin button in SessionPane header to pin t2.
      expect(find.text('PINNED'), findsNothing);
      await tester.tap(find.byTooltip('Pin session'));
      await tester.pumpAndSettle();

      expect(controller.isTerminalPinned('t2'), isTrue);
      expect(controller.visibleTerminals.map((t) => t.address).toList(), equals(['t2', 't1']));
      expect(controller.visibleSpaceGroups.first.id, equals('__pinned__'));
      expect(controller.visibleSpaceGroups.first.terminals.map((t) => t.address).toList(), equals(['t2']));
      // t2 must not be duplicated in its original Space group.
      expect(controller.visibleSpaceGroups[1].terminals.map((t) => t.address).toList(), equals(['t1']));
      expect(find.text('PINNED'), findsOneWidget);

      // Flush and reload from disk -> pin persists cleanly!
      await tester.runAsync(() => store.flushNow());
      final reloaded = AppStateStore(vault: vault);
      await tester.runAsync(() => reloaded.load());
      expect(reloaded.prefs.pinnedTerminals, contains('h1::t2'));

      // Deleting the host prunes its pins.
      await tester.runAsync(() => reloaded.deleteHost('h1'));
      expect(reloaded.prefs.pinnedTerminals, isEmpty);

      reloaded.dispose();
      controller.dispose();
      push.dispose();
      router.dispose();
      store.dispose();
    },
  );

  testWidgets(
    'Raw VT keybar Enter and floating D-pad overlay emit arrows, Enter, and Space without opening keyboard',
    (tester) async {
      final tmp = Directory.systemTemp.createTempSync('rawtty_nav_test_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      final store = AppStateStore(vault: InMemoryNativeVault(tmp.path));
      const host = SavedHost(
        id: 'h1',
        name: 'dex',
        routes: ['192.0.2.10:22'],
        username: 'matt',
        hostKeyPins: ['SHA256:abc'],
        remoteCommand: 'herdr-core connect',
        sshKeyRef: 'k1',
      );
      await tester.runAsync(() async {
        await store.load();
        await store.upsertHost(host, sshPrivateKeyPem: 'TEST-PEM');
      });

      final router = DeepLinkRouter();
      final push = PushService(deepLinkRouter: router);
      final controller = HostController(store: store, pushService: push);
      final sent = <List<int>>[];
      controller.sendRawBytesOverride = sent.add;

      controller.debugSeedSession(
        connectionState: 'connected',
        activeHost: host,
        selectedTerminalId: 't1',
        terminals: [
          _term(
            address: 't1',
            name: 'claude',
            reported: true,
            statusState: 'blocked',
            statusKind: 'permission',
          ),
        ],
      );

      tester.view.physicalSize = const Size(951, 669);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(size: Size(951, 669)),
            child: RawttyShell(
              store: store,
              controller: controller,
              pushService: push,
              deepLinkRouter: router,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1-tap Enter right on the keybar emits CR (0x0d).
      await tester.tap(find.byTooltip('Enter'));
      await tester.pumpAndSettle();
      expect(sent.last, equals(const [0x0d]));

      // Toggle floating D-pad overlay via ✥ chip.
      expect(find.byTooltip('Close nav pad'), findsNothing);
      await tester.tap(find.byTooltip('Arrows & Enter pad'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('Close nav pad'), findsOneWidget);

      // Tap Down arrow, Space, and center Enter on the overlay.
      await tester.tap(find.text('↓'));
      await tester.tap(find.text('␣'));
      await tester.tap(find.byTooltip('Enter').first);
      await tester.pumpAndSettle();
      expect(sent[sent.length - 3], equals(utf8.encode('\x1b[B')));
      expect(sent[sent.length - 2], equals(const [0x20]));
      expect(sent.last, equals(const [0x0d]));

      // Close overlay cleanly via ×.
      await tester.tap(find.byTooltip('Close nav pad'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('Close nav pad'), findsNothing);

      controller.dispose();
      push.dispose();
      router.dispose();
      store.dispose();
    },
  );

  test(
    'LiveActivitySummary prioritizes blocked > working > unread > pinned, caps chip <= 7 chars, and deactivates when idle or disabled',
    () {
      final tBlocked = _term(
        address: 't1',
        name: 'claude-auth',
        reported: true,
        statusState: 'blocked',
        statusKind: 'permission',
        statusMsg: 'Allow Bash command?',
        turn: 4,
        seenTurn: 3,
        statusMs: 4000,
      );
      final tWorking = _term(
        address: 't2',
        name: 'codex-build',
        reported: true,
        statusState: 'working',
        statusMsg: 'Running cargo test',
        turn: 3,
        seenTurn: 3,
        statusMs: 5000,
      );
      final tIdle = _term(
        address: 't3',
        name: 'bash',
        foregroundName: 'bash',
        createdMs: 1000,
      );

      final tDone = _term(
        address: 't4',
        name: 'codex-done',
        reported: true,
        statusState: 'done',
        statusMsg: 'Tests passed',
        turn: 5,
        seenTurn: 4,
        statusMs: 6000,
      );

      // Default scope = 'needs_input': ignores working/done/pinned-idle and activates ONLY when blocked/error!
      expect(const AppPreferences().liveActivityScope, equals('needs_input'));
      final needsInputQuiet = LiveActivitySummary.fromHost(
        enabled: true,
        connectionState: 'connected',
        hostId: 'h1',
        hostName: 'dex',
        terminals: [tWorking, tDone, tIdle],
        pinnedIds: const {'t3'},
      );
      expect(needsInputQuiet.active, isFalse);

      final needsInputBlocked = LiveActivitySummary.fromHost(
        enabled: true,
        connectionState: 'connected',
        hostId: 'h1',
        hostName: 'dex',
        terminals: [tBlocked, tWorking, tDone],
        pinnedIds: const {},
      );
      expect(needsInputBlocked.active, isTrue);
      expect(needsInputBlocked.headlineTitle, equals('claude-auth'));
      expect(needsInputBlocked.workingCount, equals(0));
      expect(needsInputBlocked.unreadCount, equals(0));
      expect(needsInputBlocked.blockedCount, equals(1));
      expect(needsInputBlocked.shortChipText, equals('Action'));

      // Scope = 'all': blocked beats working even with older statusMs, and preserves working count.
      final blockedSummary = LiveActivitySummary.fromHost(
        enabled: true,
        connectionState: 'connected',
        hostId: 'h1',
        hostName: 'dex',
        terminals: [tBlocked, tWorking, tIdle],
        pinnedIds: const {},
        scope: 'all',
      );
      expect(blockedSummary.active, isTrue);
      expect(blockedSummary.headlineTitle, equals('claude-auth'));
      expect(blockedSummary.headlineStatus, equals('blocked'));
      expect(blockedSummary.targetTerminalId, equals('t1'));
      expect(blockedSummary.blockedCount, equals(1));
      expect(blockedSummary.workingCount, equals(1));
      expect(blockedSummary.shortChipText, equals('Action'));
      expect(blockedSummary.shortChipText.length, lessThanOrEqualTo(7));

      // Disabled toggle always returns inactive.
      final disabledSummary = LiveActivitySummary.fromHost(
        enabled: false,
        connectionState: 'connected',
        hostId: 'h1',
        hostName: 'dex',
        terminals: [tBlocked],
        pinnedIds: const {'t1'},
        scope: 'all',
      );
      expect(disabledSummary.active, isFalse);

      // Only idle unpinned sessions -> inactive (no zombie island/capsule).
      final idleSummary = LiveActivitySummary.fromHost(
        enabled: true,
        connectionState: 'connected',
        hostId: 'h1',
        hostName: 'dex',
        terminals: [tIdle],
        pinnedIds: const {},
        scope: 'all',
      );
      expect(idleSummary.active, isFalse);

      // Pinned idle session keeps Live Activity active under 'all' or 'pinned' with Pinned chip.
      final pinnedSummary = LiveActivitySummary.fromHost(
        enabled: true,
        connectionState: 'connected',
        hostId: 'h1',
        hostName: 'dex',
        terminals: [tIdle],
        pinnedIds: const {'t3'},
        scope: 'all',
      );
      expect(pinnedSummary.active, isTrue);
      expect(pinnedSummary.targetTerminalId, equals('t3'));
      expect(pinnedSummary.shortChipText, equals('Pinned'));

      // Scope = 'alerts' ignores working-only agents and activates on blocked/unread.
      final alertsWorking = LiveActivitySummary.fromHost(
        enabled: true,
        connectionState: 'connected',
        hostId: 'h1',
        hostName: 'dex',
        terminals: [tWorking],
        pinnedIds: const {},
        scope: 'alerts',
      );
      expect(alertsWorking.active, isFalse);

      final alertsBlocked = LiveActivitySummary.fromHost(
        enabled: true,
        connectionState: 'connected',
        hostId: 'h1',
        hostName: 'dex',
        terminals: [tBlocked, tWorking],
        pinnedIds: const {},
        scope: 'alerts',
      );
      expect(alertsBlocked.active, isTrue);
      expect(alertsBlocked.workingCount, equals(0));
      expect(alertsBlocked.shortChipText, equals('Action'));

      // Scope = 'pinned' ignores unpinned blocked agents.
      final pinnedOnly = LiveActivitySummary.fromHost(
        enabled: true,
        connectionState: 'connected',
        hostId: 'h1',
        hostName: 'dex',
        terminals: [tBlocked, tIdle],
        pinnedIds: const {'t3'},
        scope: 'pinned',
      );
      expect(pinnedOnly.active, isTrue);
      expect(pinnedOnly.targetTerminalId, equals('t3'));

      // Privacy toggle (`showDetails: false`) redacts host name, session title, and prompt text.
      final privateSummary = LiveActivitySummary.fromHost(
        enabled: true,
        connectionState: 'connected',
        hostId: 'h1',
        hostName: 'secret-host',
        terminals: [tBlocked],
        pinnedIds: const {},
        showDetails: false,
      );
      expect(privateSummary.active, isTrue);
      expect(privateSummary.hostName, equals('rawtty'));
      expect(privateSummary.headlineTitle, equals('Active Agents'));
      expect(privateSummary.headlineDetail, isNot(contains('Bash')));
    },
  );

  testWidgets(
    'LiveActivityService clears stale native activity on first inactive sync and retries after false return',
    (tester) async {
      const ch = MethodChannel('io.nullhex.rawtty/test_live_activity');
      final calls = <String>[];
      final callArgs = <Map<Object?, Object?>>[];
      var updateShouldSucceed = false;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(ch, (call) async {
        calls.add(call.method);
        if (call.arguments is Map) {
          callArgs.add(Map<Object?, Object?>.from(call.arguments as Map));
        }
        if (call.method == 'updateLiveActivity') return updateShouldSucceed;
        return true;
      });
      addTearDown(() {
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(ch, null);
      });

      final svc = LiveActivityService(channel: ch);

      // First inactive sync in a fresh process still calls endLiveActivity once (clears orphan push).
      await svc.sync(LiveActivitySummary.inactive);
      expect(calls, equals(['endLiveActivity']));
      // Second identical inactive sync is deduplicated.
      await svc.sync(LiveActivitySummary.inactive);
      expect(calls.length, equals(1));

      const active = LiveActivitySummary(
        active: true,
        hostId: 'h1',
        hostName: 'dex',
        workingCount: 1,
        blockedCount: 0,
        unreadCount: 0,
        headlineTitle: 'claude',
        headlineStatus: 'working',
        headlineDetail: 'Running tests',
        targetTerminalId: 't1',
        shortChipText: 'Active',
        scope: 'all',
        showDetails: false,
      );

      // Failed native start (returns false) must NOT be cached -> next sync retries cleanly.
      await svc.sync(active);
      expect(calls, equals(['endLiveActivity', 'updateLiveActivity']));
      updateShouldSucceed = true;
      await svc.sync(active);
      expect(calls, equals(['endLiveActivity', 'updateLiveActivity', 'updateLiveActivity']));
      // Now cached -> identical sync is deduplicated.
      await svc.sync(active);
      expect(calls.length, equals(3));

      // Calling end() without scope/showDetails omits them so disconnect never overwrites privacy/scope prefs.
      await svc.end();
      expect(calls.last, equals('endLiveActivity'));
      expect(callArgs.last.containsKey('scope'), isFalse);
      expect(callArgs.last.containsKey('show_details'), isFalse);
    },
  );

  test(
    'TerminalViewModel bumps rowVersions only for dirty rows and advances monotonically on reset',
    () {
      final vm = TerminalViewModel();
      const cursor = CursorSnapshot(x: 0, y: 0, visible: true, style: 1);
      const runA = TerminalRun(
        startCol: 0,
        colSpan: 5,
        text: 'hello',
        fgArgb: 0xFFE6EAF0,
        bgArgb: 0xFF0C0E12,
        flags: 0,
        isWide: false,
      );

      vm.applySnapshot(
        const TerminalSnapshot(
          cols: 80,
          rows: 4,
          defaultFgArgb: 0xFFE6EAF0,
          defaultBgArgb: 0xFF0C0E12,
          cursor: cursor,
          dirtyRows: [DirtyRow(y: 0, runs: [runA])],
          fullRedraw: true,
          title: '',
          altScreen: false,
          bracketedPaste: false,
          appCursorKeys: false,
        ),
      );
      final vAfterFull = List<int>.from(vm.rowVersions);
      expect(vAfterFull, equals([1, 1, 1, 1]));

      // Single dirty row update touches ONLY row 2; clean rows keep their previous versions.
      vm.applySnapshot(
        const TerminalSnapshot(
          cols: 80,
          rows: 4,
          defaultFgArgb: 0xFFE6EAF0,
          defaultBgArgb: 0xFF0C0E12,
          cursor: cursor,
          dirtyRows: [DirtyRow(y: 2, runs: [runA])],
          fullRedraw: false,
          title: '',
          altScreen: false,
          bracketedPaste: false,
          appCursorKeys: false,
        ),
      );
      expect(vm.rowVersions, equals([1, 1, 2, 1]));
      final contentVerBeforeCursor = vm.contentVersion;

      // Cursor-only blink (empty dirtyRows) bumps paintVersion but NOT contentVersion!
      vm.applySnapshot(
        const TerminalSnapshot(
          cols: 80,
          rows: 4,
          defaultFgArgb: 0xFFE6EAF0,
          defaultBgArgb: 0xFF0C0E12,
          cursor: CursorSnapshot(x: 1, y: 2, visible: false, style: 1),
          dirtyRows: [],
          fullRedraw: false,
          title: '',
          altScreen: false,
          bracketedPaste: false,
          appCursorKeys: false,
        ),
      );
      expect(vm.contentVersion, equals(contentVerBeforeCursor));
      expect(vm.rowVersions, equals([1, 1, 2, 1]));

      // Reset advances versions monotonically so persistent row caches never reuse stale rows.
      vm.reset();
      expect(vm.rowVersions, equals([4, 4, 4, 4]));
      expect(vm.contentVersion, greaterThan(contentVerBeforeCursor));
      vm.dispose();
    },
  );
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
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
import 'package:rawtty/terminal/terminal_canvas.dart';
import 'package:rawtty/terminal/terminal_view_model.dart';
import 'package:rawtty/theme/rawtty_theme.dart';
import 'package:rawtty/ui/keybar_keys.dart';
import 'package:rawtty/ui/chat_transcript_parser.dart';
import 'package:rawtty/ui/chat_view.dart';
import 'package:rawtty/ui/duo_rail.dart';
import 'package:rawtty/ui/layout_traits.dart';
import 'package:rawtty/ui/open_link.dart';
import 'package:rawtty/ui/session_sidebar.dart';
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
  String? statusApp,
  int turn = 0,
  int seenTurn = 0,
  int createdMs = 1000,
  int? statusMs,
  String? spaceId,
  String? foregroundName,
  List<HostTaskInfo> tasks = const [],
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
    statusApp: statusApp,
    statusMs: statusMs != null ? BigInt.from(statusMs) : null,
    turn: BigInt.from(turn),
    seenTurn: BigInt.from(seenTurn),
    spaceId: spaceId,
    foregroundName: foregroundName,
    keep: false,
    tasks: tasks,
  );
}

/// Autocorrect-mode IME buffer: 16 leading ASCII spaces, then [body], then 16 trailing spaces
/// on Android (none on iOS), with the caret at the end of [body] unless [caret] is given.
TextEditingValue _acv(String body, {bool ios = false, int? caret}) {
  final pad = ' ' * 16;
  return TextEditingValue(
    text: '$pad$body${ios ? '' : pad}',
    selection: TextSelection.collapsed(offset: caret ?? 16 + body.length),
  );
}

/// The store saves in the background, and a file written during the delete makes it fail.
void deleteTemp(Directory dir) {
  for (var tries = 1; dir.existsSync(); tries++) {
    try {
      dir.deleteSync(recursive: true);
    } on FileSystemException {
      if (tries == 20) rethrow;
      sleep(const Duration(milliseconds: 10));
    }
  }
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

      // Taking one marker out must not leave another behind.
      adapter.sendPasteText('a\x1b[20\x1b[201~1~b\x1b[2\x1b[200~01~c');
      expect(String.fromCharCodes(received.last), equals('\x1b[200~abc\x1b[201~'));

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
        deleteTemp(tmp);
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

  test('LayoutTraits.sideKeyStrip is the cutout column of a tall landscape window only', () {
    // Honor Magic V unfolded landscape: 784x724dp, 37.7dp cutout column on the left with the
    // camera hole at y 534..554, keyboard 285dp tall.
    const cutout = DisplayFeature(
      bounds: Rect.fromLTRB(0, 534, 37.7, 554),
      type: DisplayFeatureType.cutout,
      state: DisplayFeatureState.unknown,
    );
    Rect? strip({
      Size size = const Size(784, 724),
      EdgeInsets padding = const EdgeInsets.only(left: 37.7, top: 33, bottom: 16),
      double keyboard = 0,
      List<DisplayFeature> features = const [cutout],
    }) =>
        LayoutTraits.compute(
          windowSize: size,
          viewPadding: padding,
          viewInsets: EdgeInsets.only(bottom: keyboard),
          displayFeatures: features,
          wasWideSplit: false,
        ).sideKeyStrip;
    // The run below this hole is not offered: buttons there would sit under the keys.
    expect(
      LayoutTraits.compute(
        windowSize: const Size(784, 724),
        viewPadding: const EdgeInsets.only(left: 37.7, top: 33, bottom: 16),
        viewInsets: EdgeInsets.zero,
        displayFeatures: const [cutout],
        wasWideSplit: false,
      ).sideKeySpare,
      isNull,
    );

    // Keyboard closed: the column stops above the camera hole. Open: above the keyboard.
    expect(strip(), const Rect.fromLTRB(0, 37, 37.7, 530));
    expect(strip(keyboard: 285), const Rect.fromLTRB(0, 37, 37.7, 435));
    // No cutout reported (a side navigation bar, an iPhone Duo strip): no column.
    expect(strip(features: const []), isNull);
    // Turned the other way up the hole is near the top (as the phone reports it in that
    // rotation): the keys go below it, and the shorter run above it is offered too.
    final holeHigh = LayoutTraits.compute(
      windowSize: const Size(784, 724),
      viewPadding: const EdgeInsets.only(left: 37.7, top: 33, bottom: 16),
      viewInsets: EdgeInsets.zero,
      displayFeatures: const [
        DisplayFeature(
          bounds: Rect.fromLTRB(0, 169.3, 37.7, 194.7),
          type: DisplayFeatureType.cutout,
          state: DisplayFeatureState.unknown,
        ),
      ],
      wasWideSplit: false,
    );
    expect(holeHigh.sideKeyStrip, const Rect.fromLTRB(0, 198.7, 37.7, 704));
    expect(holeHigh.sideKeySpare, const Rect.fromLTRB(0, 37, 37.7, 165.3));
    // An ordinary phone in landscape is too short for a column of keys.
    expect(
      strip(
        size: const Size(873, 393),
        padding: const EdgeInsets.only(left: 37.7),
        features: const [
          DisplayFeature(
            bounds: Rect.fromLTRB(0, 180, 37.7, 200),
            type: DisplayFeatureType.cutout,
            state: DisplayFeatureState.unknown,
          ),
        ],
      ),
      isNull,
    );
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

    // iPhone Duo cover screen: right padding 68pt, top 0pt -> rail starts at y=232pt, below the
    // status cluster as a Live Activity pushes it down, and keeps four buttons above the keyboard.
    final duoClosedKb = LayoutTraits.compute(
      windowSize: const Size(466, 678),
      viewPadding: const EdgeInsets.only(right: 68, bottom: 20),
      viewInsets: EdgeInsets.zero,
      displayFeatures: const [],
      wasWideSplit: false,
    );
    expect(duoClosedKb.hasDuoRail, isTrue);
    expect(duoClosedKb.duoRailAxis, equals(DuoRailAxis.verticalRight));
    expect(duoClosedKb.duoRailRect!.top, equals(232.0));
    expect(duoClosedKb.duoRailMaxSlots, equals(5));

    // Keyboard open on the cover screen (304pt, measured on the device).
    final duoOpenKb = LayoutTraits.compute(
      windowSize: const Size(466, 678),
      viewPadding: const EdgeInsets.only(right: 84, bottom: 20),
      viewInsets: const EdgeInsets.only(bottom: 304),
      displayFeatures: const [],
      wasWideSplit: false,
    );
    expect(duoOpenKb.duoRailRect!.height, equals(140.0));
    expect(duoOpenKb.duoRailMaxSlots, equals(4));
    // No rail when not even one button fits.
    expect(
      LayoutTraits.compute(
        windowSize: const Size(466, 678),
        viewPadding: const EdgeInsets.only(right: 84, bottom: 20),
        viewInsets: const EdgeInsets.only(bottom: 440),
        displayFeatures: const [],
        wasWideSplit: false,
      ).hasDuoRail,
      isFalse,
    );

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
    // Unfolded, the status cluster is shorter, so the rail starts higher. Five buttons would
    // fit above a 330pt keyboard, but Last is left out while the keyboard is open.
    final duoUnfoldedKb = LayoutTraits.compute(
      windowSize: const Size(951, 669),
      viewPadding: const EdgeInsets.only(right: 84, bottom: 20),
      viewInsets: const EdgeInsets.only(bottom: 330),
      displayFeatures: const [],
      wasWideSplit: false,
    );
    expect(duoUnfoldedKb.duoRailRect!.top, equals(179.0));
    expect(duoUnfoldedKb.duoRailMaxSlots, equals(4));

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
      deleteTemp(tmp);
    });
    final store = AppStateStore(vault: InMemoryNativeVault(tmp.path));
    await tester.runAsync(() => store.load());

    await tester.pumpWidget(RawttyApp(stateStore: store));
    await tester.pumpAndSettle();

    expect(find.text('Pair Host via QR'), findsOneWidget);
    expect(find.text('Add Host Manually (TOFU)'), findsOneWidget);
    store.dispose();
  });

  test('The chosen key bar keys are saved in order, and unknown ones are not shown', () {
    const chosen = ['kb', 'ctrl-r', 'run:/compact', 'from-a-newer-version', 'esc'];
    final prefs = AppPreferences.fromJson(
      const AppPreferences(keybarKeys: chosen).toJson(),
    );
    expect(prefs.keybarKeys, chosen);
    expect(
      [for (final k in KeybarKey.resolve(prefs.keybarKeys)) k.label],
      ['KB▲', '^R', '/compact', 'Esc'],
    );
    final untouched = AppPreferences.fromJson(const AppPreferences().toJson());
    expect(KeybarKey.resolve(untouched.keybarKeys), hasLength(KeybarKey.defaults.length));
  });

  testWidgets('The Keep Screen On setting is saved and passed to the platform', (
    tester,
  ) async {
    final tmp = Directory.systemTemp.createTempSync('rawtty_app_test_');
    addTearDown(() {
      deleteTemp(tmp);
    });
    final calls = <Object?>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      kRawttyVaultChannel,
      (call) async {
        if (call.method == 'setKeepScreenOn') calls.add(call.arguments);
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        kRawttyVaultChannel,
        null,
      ),
    );
    final store = AppStateStore(vault: InMemoryNativeVault(tmp.path));
    await tester.runAsync(() => store.load());

    await tester.pumpWidget(RawttyApp(stateStore: store));
    await tester.pumpAndSettle();
    expect(calls, isEmpty);

    store.updatePrefs((p) => p.copyWith(keepScreenOn: true));
    await tester.pump();
    expect(calls, [
      {'on': true},
    ]);
    expect(AppPreferences.fromJson(store.prefs.toJson()).keepScreenOn, isTrue);

    store.updatePrefs((p) => p.copyWith(keepScreenOn: false));
    await tester.pump();
    expect(calls.last, {'on': false});
    store.dispose();
  });

  testWidgets(
    'ChatActivityView disables free-text composer and shows safe key controls when blocked or alt-screen',
    (tester) async {
      final tmp = Directory.systemTemp.createTempSync('rawtty_chat_test_');
      addTearDown(() {
        deleteTemp(tmp);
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
        deleteTemp(tmp);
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

      await tester.tap(find.byIcon(Icons.attach_file));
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
        deleteTemp(tmp);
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
      store.updatePrefs((p) => p.copyWith(liveActivityShowDetails: false));
      await tester.runAsync(() => store.resetAppearanceDefaults());
      expect(store.prefs.themeId, equals('midnight'));
      expect(store.prefs.fontId, equals('system'));
      expect(store.prefs.backdropId, equals('solid'));
      expect(File(oldBg).existsSync(), isFalse);
      // Names hidden on the lock screen stay hidden.
      expect(store.prefs.liveActivityShowDetails, isFalse);

      reloaded.dispose();
      store.dispose();
    },
  );

  test('A hidden app gives up its terminal and takes it back when shown', () async {
    final tmp = Directory.systemTemp.createTempSync('rawtty_hidden_release_test_');
    addTearDown(() {
      deleteTemp(tmp);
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
    await store.load();
    final controller = HostController(
      store: store,
      pushService: PushService(deepLinkRouter: DeepLinkRouter()),
    );
    final terminals = [_term(address: 't1', name: 'claude', statusState: 'idle')];
    controller.debugSeedSession(
      connectionState: 'connected',
      activeHost: host,
      selectedTerminalId: 't1',
      activeAttachGen: BigInt.one,
      terminals: terminals,
    );
    final calls = <String?>[];
    controller.attachOverride = calls.add;

    // Losing focus while still on screen, as in split screen, keeps the terminal.
    controller.onAppLifecycleChanged(foreground: false);
    expect(calls, isEmpty);
    controller.onAppLifecycleChanged(foreground: false, hidden: true);
    expect(calls, equals([null]));

    // A push wakes the hidden app and it reconnects: that must not attach.
    controller.debugHostEvent(
      HostEvent(
        kind: 'state_sync',
        terminals: terminals,
        spaces: const [],
        attachGen: BigInt.zero,
        turn: BigInt.zero,
      ),
    );
    expect(calls, equals([null]));

    // Shown again without focus, as when returning to a split screen: attach once.
    controller.onAppLifecycleChanged(foreground: false);
    expect(calls, equals([null, 't1']));
    controller.onAppLifecycleChanged(foreground: true);
    expect(calls, equals([null, 't1']));
  });

  test('A key pressed while watching takes the session over and is not typed', () async {
    final tmp = Directory.systemTemp.createTempSync('rawtty_watch_test_');
    addTearDown(() {
      deleteTemp(tmp);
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
    await store.load();
    store.updatePrefs((p) => p.copyWith(watchFirst: true));
    expect(AppPreferences.fromJson(store.prefs.toJson()).watchFirst, isTrue);
    final controller = HostController(
      store: store,
      pushService: PushService(deepLinkRouter: DeepLinkRouter()),
    );
    final terminals = [_term(address: 't1', name: 'claude', statusState: 'idle')];
    controller.debugSeedSession(
      connectionState: 'connected',
      activeHost: host,
      selectedTerminalId: 't1',
      activeAttachGen: BigInt.one,
      terminals: terminals,
    );
    final attaches = <String?>[];
    controller.attachOverride = attaches.add;
    final typed = <String>[];
    controller.hostSendInputOverride = (bytes) async => typed.add(utf8.decode(bytes));
    HostEvent ready(int gen, {bool observe = false}) => HostEvent(
      kind: 'attach_ready',
      terminals: const [],
      spaces: const [],
      terminalAddress: 't1',
      attachGen: BigInt.from(gen),
      turn: BigInt.zero,
      detail: observe ? 'observe' : null,
    );

    // Back from hidden, as after a notification: the session is watched, not taken.
    controller.onAppLifecycleChanged(foreground: false, hidden: true);
    controller.onAppLifecycleChanged(foreground: true);
    controller.debugHostEvent(ready(2, observe: true));
    expect(controller.watching, isTrue);
    expect(controller.canSendInput, isFalse);
    expect(attaches, equals([null, 't1']));

    // The first key takes over with a second attach. It is not typed, then or later.
    controller.sendRawBytes(utf8.encode('y'));
    await Future<void>.delayed(Duration.zero);
    expect(controller.watching, isFalse);
    expect(attaches, equals([null, 't1', 't1']));
    // A watch-only attach still on its way is not mistaken for the one that types.
    controller.debugHostEvent(ready(3, observe: true));
    expect(controller.canSendInput, isFalse);
    controller.debugHostEvent(ready(4));
    await Future<void>.delayed(Duration.zero);
    expect(typed, isEmpty);

    controller.sendRawBytes(utf8.encode('y'));
    await Future<void>.delayed(Duration.zero);
    expect(typed, equals(['y']));
  });

  test('A copy from the host is applied only right after typing in the session on screen', () async {
    final tmp = Directory.systemTemp.createTempSync('rawtty_host_copy_test_');
    addTearDown(() {
      deleteTemp(tmp);
    });
    final store = AppStateStore(vault: InMemoryNativeVault(tmp.path));
    await store.load();
    final controller = HostController(
      store: store,
      pushService: PushService(deepLinkRouter: DeepLinkRouter()),
    );
    controller.debugSeedSession(
      connectionState: 'connected',
      activeHost: const SavedHost(
        id: 'h1',
        name: 'dex',
        routes: ['192.0.2.10:22'],
        username: 'matt',
        hostKeyPins: ['SHA256:abc'],
        remoteCommand: 'herdr-core connect',
        sshKeyRef: 'k1',
      ),
      selectedTerminalId: 't1',
      activeAttachGen: BigInt.one,
      terminals: [_term(address: 't1', name: 'claude', statusState: 'idle')],
    );
    controller.hostSendInputOverride = (_) async {};
    final copies = <(String?, bool)>[];
    controller.onHostCopy = (text, {required apply}) => copies.add((text, apply));
    void copy(String text, {String terminal = 't1'}) => controller.debugHostEvent(
      HostEvent(
        kind: 'clipboard',
        terminals: const [],
        spaces: const [],
        terminalAddress: terminal,
        attachGen: BigInt.one,
        turn: BigInt.zero,
        detail: text,
      ),
    );

    copy('from a log');
    controller.sendRawBytes(utf8.encode('y'));
    copy('asked for');
    copy('asked for');
    copy('straight after');
    copy('other session', terminal: 't2');
    controller.onAppLifecycleChanged(foreground: false);
    copy('in the background');
    expect(copies, [('from a log', false), ('asked for', true), ('straight after', false)]);
  });

  test('HostController keeps input order and keeps a refused chat prompt', () async {
    final tmp = Directory.systemTemp.createTempSync('rawtty_input_order_test_');
    addTearDown(() {
      deleteTemp(tmp);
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
    await store.load();
    final controller = HostController(
      store: store,
      pushService: PushService(deepLinkRouter: DeepLinkRouter()),
    );
    controller.debugSeedSession(
      connectionState: 'connected',
      activeHost: host,
      selectedTerminalId: 't1',
      activeAttachGen: BigInt.one,
      terminals: [_term(address: 't1', name: 'claude', statusState: 'idle')],
    );

    // The second send must not reach the bridge until the first one has completed.
    final started = <String>[];
    final gates = <Completer<void>>[];
    controller.hostSendInputOverride = (bytes) {
      started.add(utf8.decode(bytes));
      gates.add(Completer<void>());
      return gates.last.future;
    };
    controller.sendRawBytes(utf8.encode('word'));
    controller.sendRawBytes(const [0x0d]);
    await Future<void>.delayed(Duration.zero);
    expect(started, equals(['word']));
    gates[0].complete();
    await Future<void>.delayed(Duration.zero);
    expect(started, equals(['word', '\r']));
    gates[1].complete();

    // A send the host refuses leaves the prompt with the user instead of dropping it.
    controller.sendPromptOverride = (tid, text) async => PromptSendOutcome(
          delivered: false,
          status: 'rejected',
          turn: BigInt.zero,
          detail: 'rejected',
        );
    expect(await controller.sendChatPrompt('run the tests'), isFalse);
    expect(controller.draftFor('t1'), equals('run the tests'));

    controller.sendPromptOverride = (tid, text) async => PromptSendOutcome(
          delivered: true,
          status: 'sent',
          turn: BigInt.one,
          detail: 'sent',
        );
    expect(await controller.sendChatPrompt('run the tests'), isTrue);
    expect(controller.draftFor('t1'), isEmpty);

    controller.dispose();
    store.dispose();
  });

  test('ChatTranscriptParser never anchors the history merge on a divider rule', () {
    const rule = '──────────────────────────────';
    final merged = ChatTranscriptParser.mergeHistoryAndLive(
      backfillText: [
        'older output line one',
        rule,
        'section B first line',
        'section B second line',
        rule,
        'section C first line',
        'partial strea',
      ].join('\n'),
      liveLines: const [
        rule,
        'section B first line',
        'section B second line',
        rule,
        'section C first line',
        'partial streaming done',
      ],
    );
    expect(merged.where((l) => l == 'section B first line').length, equals(1));
    expect(merged.where((l) => l == 'section C first line').length, equals(1));
    expect(merged.last, equals('partial streaming done'));
  });

  test('ChatTranscriptParser treats Claude Code Update(...) calls as tool chips', () {
    final blocks = ChatTranscriptParser.parse([
      '⏺ I will edit the file now.',
      '',
      '⏺ Update(lib/foo.dart)',
      '  ⎿  Updated lib/foo.dart with 2 additions and 1 removal',
      '',
      '⏺ Done (all green).',
    ]);
    expect(blocks.map((b) => b.kind).toList(), [
      ChatBlockKind.agent,
      ChatBlockKind.tool,
      ChatBlockKind.agent,
    ]);
    expect(blocks[1].summary, contains('Update(lib/foo.dart)'));
    expect(blocks[2].text, contains('Done (all green).'));
  });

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

  test('ChatTranscriptParser keeps prompts and history apart from agent output', () {
    String shape(List<String> lines) => ChatTranscriptParser.parse(lines)
        .map((b) => '${b.kind.name}: ${b.text.split('\n').first}')
        .join(' / ');

    // Indented quotes and tool output are not the user speaking.
    expect(
      shape(['⏺ The docs say:', '', '  > quoted text', '', '⏺ Bash(npx vitest)', '     ❯ a.test.ts']),
      'agent: The docs say: / tool: ⏺ Bash(npx vitest)',
    );
    // Footer words in a sentence do not make it a footer.
    expect(
      shape(['Press esc to interrupt if it hangs', '', '> what does bypass permissions do']),
      'agent: Press esc to interrupt if it hangs / user: what does bypass permissions do',
    );
    for (final footer in ['esc to interrupt', '(12s · esc to interrupt)', '⏎ send   97% context left']) {
      expect(shape(['Done.', '', footer]), 'agent: Done.', reason: footer);
    }

    // A last line edited in place replaces its stale copy.
    expect(
      ChatTranscriptParser.mergeHistoryAndLive(
        backfillText: '\$ make\ncompiling\nlink',
        liveLines: ['\$ make', 'compiling', 'linking...'],
      ),
      ['\$ make', 'compiling', 'linking...'],
    );
    expect(
      ChatTranscriptParser.mergeHistoryAndLive(
        backfillText: '\$ make\ncompiling\n[ 40%] Building',
        liveLines: ['\$ make', 'compiling', '[ 80%] Building'],
      ),
      ['\$ make', 'compiling', '[ 80%] Building'],
    );
    // A repeated line anchors where the following lines match, not at its last copy.
    const call = '⏺ Bash(cargo test --workspace)';
    final screen = [call, '  ⎿  first run', 'middle text', call, '  ⎿  second run'];
    expect(
      ChatTranscriptParser.mergeHistoryAndLive(
        backfillText: [...screen, 'old spinner'].join('\n'),
        liveLines: [...screen, 'new spinner'],
      ),
      [...screen, 'new spinner'],
    );
  });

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
        deleteTemp(tmp);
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

      // Opening Settings folds the Raw VT keyboard, and one tap on KB reopens it afterwards.
      await tester.tap(find.text('KB▲'));
      await tester.pumpAndSettle();
      expect(tester.testTextInput.isVisible, isTrue);
      await tester.tap(find.byTooltip('Settings').first);
      await tester.pumpAndSettle();
      expect(find.byType(SettingsScreen), findsOneWidget);
      expect(tester.testTextInput.isVisible, isFalse);
      Navigator.of(tester.element(find.byType(SettingsScreen))).pop();
      await tester.pumpAndSettle();
      await tester.tap(find.text('KB▲'));
      await tester.pumpAndSettle();
      expect(tester.testTextInput.isVisible, isTrue);
      await tester.tap(find.text('KB▼'));
      await tester.pumpAndSettle();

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

      // Keyboard open on the cover screen (304pt): the rail moves up, gives up Last and keeps
      // the other four buttons above the keyboard, below the status cluster.
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(466, 678),
              viewPadding: EdgeInsets.only(right: 84, bottom: 20),
              viewInsets: EdgeInsets.only(bottom: 304),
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
      expect(find.text('Last'), findsNothing);
      for (final label in ['Tabs', 'Next !', '83%', 'New +']) {
        final box = tester.getRect(find.ancestor(
          of: find.text(label).last,
          matching: find.byType(DuoRailButton),
        ));
        // A Live Activity in the Dynamic Island pushes the status cluster down to 222pt.
        expect(box.top, greaterThanOrEqualTo(232.0), reason: label);
        expect(box.height, greaterThanOrEqualTo(28.0), reason: label);
        expect(box.bottom, lessThanOrEqualTo(678.0 - 304.0), reason: label);
      }

      controller.dispose();
      push.dispose();
      router.dispose();
      store.dispose();
    },
  );

  testWidgets(
    'Usage sheet keeps four providers above an open keyboard on the Duo cover screen',
    (tester) async {
      final tmp = Directory.systemTemp.createTempSync('rawtty_usage_sheet_test_');
      addTearDown(() {
        deleteTemp(tmp);
      });
      final store = AppStateStore(vault: InMemoryNativeVault(tmp.path));
      await tester.runAsync(store.load);
      final router = DeepLinkRouter();
      final push = PushService(deepLinkRouter: router);
      final controller = HostController(store: store, pushService: push);
      String provider(String name) =>
          '{"id": "$name", "name": "$name", "windows": ['
          '{"label": "5h", "used_percent": 40}, {"label": "7d", "used_percent": 60}]}';
      controller.debugSeedSession(
        connectionState: 'connected',
        usageSnapshot: HostUsageSnapshot.tryParse(
          '{"schema_version": 1, "updated_at_ms": 1796770972418, "providers": ['
          '${['Gemini', 'Claude', 'Codex', 'Muse'].map(provider).join(',')}]}',
        ),
      );

      // Folded Duo cover (466x678pt, 84pt status strip on the right) with the 304pt keyboard open.
      tester.view.physicalSize = const Size(466, 678);
      tester.view.devicePixelRatio = 1.0;
      tester.view.viewInsets = const FakeViewPadding(bottom: 304);
      tester.view.viewPadding = const FakeViewPadding(right: 84, bottom: 20);
      tester.view.padding = const FakeViewPadding(right: 84);
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => unawaited(showUsageDetailsSheet(context, store, controller)),
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      const keyboardTop = 678.0 - 304.0;
      expect(tester.getRect(find.text('AI Provider Usage')).top, greaterThanOrEqualTo(0));
      // The sheet now reaches the top of the screen, so it must stay out of the status strip.
      expect(tester.getRect(find.text('Refresh')).right, lessThanOrEqualTo(466.0 - 84.0));
      expect(
        tester.getRect(find.byType(SingleChildScrollView)).bottom,
        lessThanOrEqualTo(keyboardTop),
      );
      // The last provider is reached by scrolling, still above the keyboard.
      await tester.ensureVisible(find.text('Muse'));
      await tester.pumpAndSettle();
      expect(tester.getRect(find.text('Muse')).bottom, lessThanOrEqualTo(keyboardTop));

      controller.dispose();
      push.dispose();
      router.dispose();
      store.dispose();
    },
  );

  testWidgets('Opening the keyboard does not resize the session and keeps the cursor in view', (
    tester,
  ) async {
    final tmp = Directory.systemTemp.createTempSync('rawtty_kb_size_');
    addTearDown(() {
      deleteTemp(tmp);
    });
    final store = AppStateStore(vault: InMemoryNativeVault(tmp.path));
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
    final controller = _SizeLogController(store: store, pushService: push);
    controller.debugSeedSession(
      connectionState: 'connected',
      activeHost: store.hosts.first,
      selectedTerminalId: 't1',
      terminals: [_term(address: 't1', name: 'agent-1', reported: true, statusState: 'idle')],
    );

    Future<void> pump(double keyboard) async {
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: MediaQueryData(
              size: const Size(800, 600),
              viewPadding: const EdgeInsets.only(top: 40, bottom: 34),
              viewInsets: EdgeInsets.only(bottom: keyboard),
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
    }

    for (final keybar in [true, false]) {
      store.updatePrefs((p) => p.copyWith(viewMode: SessionViewMode.vt, showKeybar: keybar));
      await pump(0);
      expect(controller.sizes, hasLength(1));
      // Partly open as well: the size must hold through the keyboard's animation.
      for (final keyboard in [20.0, 120.0, 300.0, 0.0]) {
        await pump(keyboard);
      }
      expect(controller.sizes, hasLength(1));
      controller.sizes.clear();
    }

    // An editor with its cursor on row 3 and text down to row 39, 12 rows visible.
    final vm = TerminalViewModel()
      ..applySnapshot(
        TerminalSnapshot(
          cols: 60,
          rows: 40,
          defaultFgArgb: 0xFFE6EAF0,
          defaultBgArgb: 0xFF0C0E12,
          cursor: const CursorSnapshot(x: 0, y: 3, visible: true, style: 1),
          dirtyRows: [
            for (var r = 0; r < 40; r++)
              DirtyRow(
                y: r,
                runs: [
                  TerminalRun(
                    startCol: 0,
                    colSpan: 7,
                    text: 'line $r',
                    fgArgb: 0xFFE6EAF0,
                    bgArgb: 0xFF0C0E12,
                    flags: 0,
                    isWide: false,
                  ),
                ],
              ),
          ],
          fullRedraw: true,
          title: '',
          altScreen: true,
          bracketedPaste: false,
          appCursorKeys: false,
        ),
      );
    expect(
      TerminalPainter.computeVisibleRowOffset(
        viewModel: vm,
        cellHeight: 16,
        viewportHeight: 192,
        anchorBottomOnOverflow: true,
      ),
      3,
    );

    controller.dispose();
    push.dispose();
    router.dispose();
    store.dispose();
  });

  testWidgets('Opening the session list or picking a session closes the keyboard', (tester) async {
    final tmp = Directory.systemTemp.createTempSync('rawtty_tabs_kb_');
    addTearDown(() {
      deleteTemp(tmp);
    });
    final store = AppStateStore(vault: InMemoryNativeVault(tmp.path));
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
    void seed(String connectionState) => controller.debugSeedSession(
      connectionState: connectionState,
      activeHost: store.hosts.first,
      selectedTerminalId: 't1',
      terminals: [
        _term(address: 't1', name: 'agent-1', reported: true, statusState: 'idle'),
        _term(address: 't2', name: 'agent-2', reported: true, statusState: 'idle'),
      ],
    );
    seed('connected');
    addTearDown(tester.view.reset);

    Future<void> pumpShell(Size size) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1.0;
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: MediaQueryData(
              size: size,
              viewPadding: const EdgeInsets.only(right: 84, bottom: 20),
              viewInsets: const EdgeInsets.only(bottom: 304),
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
    }

    Future<void> openAndCloseTabs() async {
      expect(tester.testTextInput.isVisible, isTrue);
      await tester.tap(find.text('Tabs'));
      await tester.pumpAndSettle();
      expect(find.byType(Drawer), findsOneWidget);
      expect(tester.testTextInput.isVisible, isFalse);
      await tester.tap(find.text('Tabs'));
      await tester.pumpAndSettle();
      expect(find.byType(Drawer), findsNothing);
      expect(tester.testTextInput.isVisible, isFalse);
    }

    // Folded cover, Raw VT.
    store.updatePrefs((p) => p.copyWith(viewMode: SessionViewMode.vt));
    await pumpShell(const Size(466, 678));
    await tester.ensureVisible(find.text('KB▲'));
    await tester.tap(find.text('KB▲'));
    await tester.pumpAndSettle();
    await openAndCloseTabs();

    // Folded cover, Chat: the message field must not take the keyboard back either.
    store.updatePrefs((p) => p.copyWith(viewMode: SessionViewMode.chat));
    await tester.pumpAndSettle();
    await tester.showKeyboard(find.byType(TextField).last);
    await tester.pumpAndSettle();
    await openAndCloseTabs();

    // Unfolded, with the list beside the pane.
    store.updatePrefs((p) => p.copyWith(viewMode: SessionViewMode.vt));
    await pumpShell(const Size(951, 669));
    await tester.ensureVisible(find.text('KB▲'));
    await tester.tap(find.text('KB▲'));
    await tester.pumpAndSettle();
    expect(tester.testTextInput.isVisible, isTrue);
    // Offline, so that picking a session does not reach for the native core.
    seed('disconnected');
    await tester.pumpAndSettle();
    expect(tester.testTextInput.isVisible, isTrue);
    await tester.tap(find.text('agent-2').first);
    await tester.pumpAndSettle();
    expect(controller.selectedTerminalId, 't2');
    expect(tester.testTextInput.isVisible, isFalse);

    controller.dispose();
    push.dispose();
    router.dispose();
    store.dispose();
  });

  testWidgets('Swiping a session row to the right pins it and leaves the row in place', (
    tester,
  ) async {
    final tmp = Directory.systemTemp.createTempSync('rawtty_swipe_test_');
    addTearDown(() {
      deleteTemp(tmp);
    });
    final store = AppStateStore(vault: InMemoryNativeVault(tmp.path));
    await tester.runAsync(store.load);
    final router = DeepLinkRouter();
    final push = PushService(deepLinkRouter: router);
    final controller = HostController(store: store, pushService: push);
    const host = SavedHost(
      id: 'h1',
      name: 'dex',
      routes: ['192.0.2.10:22'],
      username: 'matt',
      hostKeyPins: ['SHA256:abc'],
      remoteCommand: 'herdr-core connect',
      sshKeyRef: 'k1',
    );
    controller.debugSeedSession(
      connectionState: 'connected',
      activeHost: host,
      terminals: [_term(address: 't1', name: 'claude', statusState: 'idle')],
    );
    await tester.runAsync(() => store.upsertHost(host));
    final opened = <String>[];

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SessionSidebar(
            store: store,
            controller: controller,
            onSelectTerminal: opened.add,
            onOpenQrPair: () {},
            onOpenManualHost: ([_]) {},
            onOpenPushDrawer: () {},
            onOpenSettings: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(controller.isTerminalPinned('t1'), isFalse);

    await tester.drag(find.text('claude'), const Offset(400, 0));
    await tester.pumpAndSettle();

    expect(controller.isTerminalPinned('t1'), isTrue);
    expect(find.text('claude'), findsOneWidget);
    expect(opened, isEmpty);

    // Inside the drawer a swipe to the left on a row still closes the drawer.
    final scaffold = GlobalKey<ScaffoldState>();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          key: scaffold,
          drawer: Drawer(
            child: SessionSidebar(
              store: store,
              controller: controller,
              isInDrawer: true,
              onSelectTerminal: opened.add,
              onOpenQrPair: () {},
              onOpenManualHost: ([_]) {},
              onOpenPushDrawer: () {},
              onOpenSettings: () {},
            ),
          ),
          body: const SizedBox.expand(),
        ),
      ),
    );
    scaffold.currentState!.openDrawer();
    await tester.pumpAndSettle();
    await tester.drag(find.text('claude'), const Offset(-250, 0));
    await tester.pumpAndSettle();
    expect(scaffold.currentState!.isDrawerOpen, isFalse);

    controller.dispose();
    push.dispose();
    router.dispose();
    store.dispose();
  });

  testWidgets(
    'Sidebar usage row leaves out a provider hidden from its expanded panel',
    (tester) async {
      final tmp = Directory.systemTemp.createTempSync('rawtty_usage_pick_test_');
      addTearDown(() {
        deleteTemp(tmp);
      });
      final store = AppStateStore(vault: InMemoryNativeVault(tmp.path));
      await tester.runAsync(store.load);
      final router = DeepLinkRouter();
      final push = PushService(deepLinkRouter: router);
      final controller = HostController(store: store, pushService: push);
      final snap = HostUsageSnapshot.tryParse(
        '{"schema_version": 1, "updated_at_ms": 1796770972418, "providers": ['
        '{"id": "gemini", "name": "Gemini", "windows": [{"label": "7d", "used_percent": 32}]},'
        '{"id": "codex", "name": "Codex", "windows": [{"label": "30d", "used_percent": 100}]}]}',
      )!;
      controller.debugSeedSession(connectionState: 'connected', usageSnapshot: snap);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SessionSidebar(
              store: store,
              controller: controller,
              onSelectTerminal: (_) {},
              onOpenQrPair: () {},
              onOpenManualHost: ([_]) {},
              onOpenPushDrawer: () {},
              onOpenSettings: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Codex'), findsOneWidget);
      expect(snap.peakUsedPercentShown(store.prefs.hiddenUsageProviders), equals(100));

      // Open the panel (pill and heading now both name Codex), then hide Codex by its eye.
      await tester.tap(find.text('Gemini'));
      await tester.pumpAndSettle();
      expect(find.text('Codex'), findsNWidgets(2));
      await tester.tap(find.byIcon(Icons.visibility_outlined).last);
      await tester.pumpAndSettle();

      expect(find.text('Codex'), findsOneWidget);
      expect(find.text('100%'), findsNothing);
      expect(find.text('Gemini'), findsNWidgets(2));
      expect(snap.peakUsedPercentShown(store.prefs.hiddenUsageProviders), equals(32));
      expect(
        AppPreferences.fromJson(store.prefs.toJson()).hiddenUsageProviders,
        equals({'codex'}),
      );

      // The full sheet still shows the hidden provider's figures.
      unawaited(
        showUsageDetailsSheet(tester.element(find.byType(SessionSidebar)), store, controller),
      );
      await tester.pumpAndSettle();
      expect(find.text('100%'), findsOneWidget);
      Navigator.of(tester.element(find.text('AI Provider Usage'))).pop();
      await tester.pumpAndSettle();

      // The same eye brings it back.
      await tester.tap(find.byIcon(Icons.visibility_off_outlined));
      await tester.pumpAndSettle();
      expect(find.text('Codex'), findsNWidgets(2));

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
        deleteTemp(tmp);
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
    'A swipe that starts just inside Android\'s back gesture zone opens the sessions drawer',
    (tester) async {
      final tmp = Directory.systemTemp.createTempSync('rawtty_edge_test_');
      addTearDown(() {
        deleteTemp(tmp);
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
      controller.debugSeedSession(
        connectionState: 'connected',
        activeHost: host,
        selectedTerminalId: 't1',
        terminals: [_term(address: 't1', name: 'shell', foregroundName: 'bash')],
      );

      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(400, 800),
              systemGestureInsets: EdgeInsets.symmetric(horizontal: 32),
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

      final scaffold = tester.state<ScaffoldState>(find.byType(Scaffold).first);
      expect(scaffold.isDrawerOpen, isFalse);
      // x = 40 is past the 32pt the system keeps for back, and past Flutter's default 20pt strip.
      // The same distance in from the right must not bring out the push drawer.
      await tester.dragFrom(const Offset(360, 400), const Offset(-250, 0));
      await tester.pumpAndSettle();
      expect(scaffold.isEndDrawerOpen, isFalse);
      await tester.dragFrom(const Offset(40, 400), const Offset(250, 0));
      await tester.pumpAndSettle();
      expect(scaffold.isDrawerOpen, isTrue);

      // A swipe from the bezel is Android's back: it closes the drawer, then opens it again.
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(scaffold.isDrawerOpen, isFalse);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(scaffold.isDrawerOpen, isTrue);

      controller.dispose();
      push.dispose();
      router.dispose();
      store.dispose();
    },
  );

  testWidgets(
    'Beside a camera cutout the header moves into the key column and the status bar',
    (tester) async {
      final tmp = Directory.systemTemp.createTempSync('rawtty_strip_header_test_');
      addTearDown(() {
        deleteTemp(tmp);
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
      final term = _term(address: 't1', name: 'shell', foregroundName: 'bash');
      controller.debugSeedSession(
        connectionState: 'connected',
        activeHost: host,
        selectedTerminalId: 't1',
        terminals: [term],
      );

      // Honor Magic V unfolded: 33dp status bar, 37.7dp cutout column on the left with the
      // camera hole near its top.
      tester.view.physicalSize = const Size(784, 724);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      Widget shell({double keyboard = 0}) => MaterialApp(
            home: MediaQuery(
              data: MediaQueryData(
                size: const Size(784, 724),
                viewPadding: const EdgeInsets.only(left: 37.7, top: 33, bottom: 16),
                viewInsets: EdgeInsets.only(bottom: keyboard),
                displayFeatures: const [
                  DisplayFeature(
                    bounds: Rect.fromLTRB(0, 169.3, 37.7, 194.7),
                    type: DisplayFeatureType.cutout,
                    state: DisplayFeatureState.unknown,
                  ),
                ],
              ),
              child: RawttyShell(
                store: store,
                controller: controller,
                pushService: push,
                deepLinkRouter: router,
              ),
            ),
          );
      await tester.pumpWidget(shell());
      await tester.pumpAndSettle();

      // No header row: the terminal starts right under the status bar.
      expect(tester.getTopLeft(find.byType(TerminalCanvasWidget)).dy, 33);
      // The name is in the status bar, right of the window handle and left of the icons.
      final names = find
          .text(SessionClassifier.displayTitle(term))
          .evaluate()
          .map((e) => tester.getRect(find.byWidget(e.widget)))
          .where((r) => r.bottom <= 33);
      expect(names, hasLength(1));
      expect(names.single.left, greaterThan(784 * 0.53));
      expect(names.single.right, lessThan(784 * 0.79));
      // The view switch is in the cutout column above the camera hole. The other buttons
      // are below the hole, above the keys, and none of them is scrolled out of reach.
      expect(tester.getRect(find.text('Chat')).right, lessThanOrEqualTo(37.7));
      expect(tester.getRect(find.text('Chat')).bottom, lessThanOrEqualTo(165.3));
      expect(
        tester.getRect(find.byTooltip('Reconnect')).bottom,
        lessThan(tester.getRect(find.text('KB▲')).top),
      );
      await tester.tap(find.byTooltip('Pin session'));
      await tester.pumpAndSettle();
      expect(controller.isTerminalPinned('t1'), isTrue);

      // With the keyboard open the column is short: the keys keep their place and the
      // view switch stays in reach above them.
      await tester.pumpWidget(shell(keyboard: 285));
      await tester.pumpAndSettle();
      expect(tester.getRect(find.text('Esc')).bottom, lessThanOrEqualTo(435));
      await tester.tap(find.text('Chat'));
      await tester.pumpAndSettle();
      expect(store.prefs.viewMode, SessionViewMode.chat);
      // Chat has no keys, but the way back to Raw VT is still there.
      expect(find.text('Esc'), findsNothing);
      await tester.tap(find.text('VT'));
      await tester.pumpAndSettle();
      expect(store.prefs.viewMode, SessionViewMode.vt);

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
        deleteTemp(tmp);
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

  testWidgets(
    'The Raw VT message field sends nothing to a session that waits for an answer',
    (tester) async {
      final tmp = Directory.systemTemp.createTempSync('rawtty_nav_test_');
      addTearDown(() {
        deleteTemp(tmp);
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
      final sent = <int>[];
      controller.sendRawBytesOverride = sent.addAll;
      void seed(String state, String? kind) => controller.debugSeedSession(
            connectionState: 'connected',
            activeHost: host,
            selectedTerminalId: 't1',
            terminals: [
              _term(
                address: 't1',
                name: 'claude',
                reported: true,
                statusState: state,
                statusKind: kind,
              ),
            ],
          );
      seed('blocked', 'permission');

      await tester.pumpWidget(
        MaterialApp(
          home: RawttyShell(
            store: store,
            controller: controller,
            pushService: push,
            deepLinkRouter: router,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Write a message'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'carry on');
      await tester.pump();
      await tester.tap(find.byIcon(Icons.arrow_upward));
      await tester.pumpAndSettle();
      expect(sent, isEmpty);
      expect(find.text('carry on'), findsOneWidget);

      seed('idle', null);
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.arrow_upward));
      await tester.pumpAndSettle();
      expect(utf8.decode(sent), 'carry on\r');
      expect(find.text('carry on'), findsNothing);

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
      expect(alertsBlocked.toChannelMap()['blocked_ids'], ['t1']);

      // An unseen turn of an agent that is working again is not a finished one.
      final alertsBusyAgain = LiveActivitySummary.fromHost(
        enabled: true,
        connectionState: 'connected',
        hostId: 'h1',
        hostName: 'dex',
        terminals: [
          _term(
            address: 't5',
            reported: true,
            statusState: 'working',
            turn: 5,
            seenTurn: 4,
          ),
        ],
        pinnedIds: const {},
        scope: 'alerts',
      );
      expect(alertsBusyAgain.active, isFalse);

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

  testWidgets('A watched session offers to take over before it answers a prompt', (tester) async {
    final tmp = Directory.systemTemp.createTempSync('rawtty_watch_ui_test_');
    addTearDown(() {
      deleteTemp(tmp);
    });
    final store = AppStateStore(vault: InMemoryNativeVault(tmp.path));
    const host = SavedHost(
      id: 'h1',
      name: 'dex',
      routes: ['192.0.2.10:22'],
      username: 'user',
      hostKeyPins: ['SHA256:abc'],
      remoteCommand: 'herdr-core connect',
      sshKeyRef: 'k1',
    );
    await tester.runAsync(() async {
      await store.load();
      await store.upsertHost(host, sshPrivateKeyPem: 'TEST-PEM');
    });
    store.updatePrefs(
      (p) => p.copyWith(
        watchFirst: true,
        viewMode: SessionViewMode.chat,
        keyboardAutocorrect: 'all',
      ),
    );
    final router = DeepLinkRouter();
    final push = PushService(deepLinkRouter: router);
    final controller = HostController(store: store, pushService: push);
    controller.attachOverride = (_) {};
    final typed = <String>[];
    controller.hostSendInputOverride = (bytes) async => typed.add(utf8.decode(bytes));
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
          statusApp: 'claude-code',
        ),
      ],
    );
    void ready(int gen, {required bool observe}) => controller.debugHostEvent(
      HostEvent(
        kind: 'attach_ready',
        terminals: const [],
        spaces: const [],
        terminalAddress: 't1',
        attachGen: BigInt.from(gen),
        turn: BigInt.zero,
        detail: observe ? 'observe' : null,
      ),
    );
    void watchAgain(int gen) {
      controller.onAppLifecycleChanged(foreground: false, hidden: true);
      controller.onAppLifecycleChanged(foreground: true);
      ready(gen, observe: true);
    }

    tester.view.physicalSize = const Size(951, 669);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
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
    watchAgain(1);
    await tester.pump(const Duration(milliseconds: 300));

    void showScreen({required bool altScreen}) => controller.terminalViewModel.applySnapshot(
      TerminalSnapshot(
        fullRedraw: true,
        cols: 80,
        rows: 24,
        defaultFgArgb: 0xFFE6EAF0,
        defaultBgArgb: 0xFF0C0E12,
        cursor: const CursorSnapshot(x: 0, y: 0, visible: false, style: 1),
        dirtyRows: const [],
        title: '',
        altScreen: altScreen,
        bracketedPaste: false,
        appCursorKeys: false,
      ),
    );

    // Chat: no answer or scroll keys until this device has taken over.
    expect(controller.watching, isTrue);
    showScreen(altScreen: true);
    await tester.pump();
    expect(find.textContaining('Full-screen TUI'), findsOneWidget);
    expect(find.text('y'), findsNothing);
    expect(find.text('PgDn'), findsNothing);
    showScreen(altScreen: false);
    await tester.pump();
    await tester.tap(find.text('Take over to answer'));
    ready(2, observe: false);
    await tester.pump(const Duration(milliseconds: 300));
    expect(controller.watching, isFalse);
    await tester.tap(find.text('y'));
    await tester.pump();
    expect(typed, ['y']);
    typed.clear();

    // Raw VT: the same offer, and what was typed while watching is forgotten.
    store.updatePrefs((p) => p.copyWith(viewMode: SessionViewMode.vt));
    watchAgain(3);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Take over to answer'), findsOneWidget);
    await tester.tap(find.text('KB▲'));
    await tester.pump();
    Future<void> type(String word) async {
      final text = '${' ' * 16}$word';
      tester.testTextInput.updateEditingValue(
        TextEditingValue(text: text, selection: TextSelection.collapsed(offset: text.length)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }

    await type('teh');
    ready(4, observe: false);
    await tester.pump(const Duration(milliseconds: 100));
    await type('the');
    expect(typed.join(), 'the');

    await tester.pump(const Duration(seconds: 5));
    controller.dispose();
    push.dispose();
    router.dispose();
    store.dispose();
  });

  testWidgets(
    'Prompt bar answers a recognised Claude Code dialog once and only on the live screen',
    (tester) async {
      final tmp = Directory.systemTemp.createTempSync('rawtty_prompt_test_');
      addTearDown(() {
        deleteTemp(tmp);
      });
      final store = AppStateStore(vault: InMemoryNativeVault(tmp.path));
      const host = SavedHost(
        id: 'h1',
        name: 'dex',
        routes: ['192.0.2.10:22'],
        username: 'user',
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

      void show(String fixture, String kind, {int turn = 1}) {
        final rows = File('test/fixtures/prompts/$fixture.txt').readAsLinesSync();
        controller.debugSeedSession(
          connectionState: 'connected',
          activeHost: host,
          selectedTerminalId: 't1',
          terminals: [
            _term(
              address: 't1',
              name: 'claude',
              reported: true,
              statusState: kind == 'working' ? 'working' : 'blocked',
              statusKind: kind == 'working' ? null : kind,
              statusApp: 'claude-code',
              turn: turn,
            ),
          ],
        );
        controller.terminalViewModel.applySnapshot(
          TerminalSnapshot(
            fullRedraw: true,
            cols: 200,
            rows: rows.length,
            defaultFgArgb: 0xFFE6EAF0,
            defaultBgArgb: 0xFF0C0E12,
            cursor: const CursorSnapshot(x: 0, y: 0, visible: false, style: 1),
            dirtyRows: [
              for (var y = 0; y < rows.length; y++)
                DirtyRow(
                  y: y,
                  runs: [
                    for (var x = 0; x < rows[y].length; x++)
                      TerminalRun(
                        startCol: x,
                        colSpan: 1,
                        text: rows[y][x],
                        fgArgb: 0xFFE6EAF0,
                        bgArgb: 0xFF0C0E12,
                        flags: 0,
                        isWide: false,
                      ),
                  ],
                ),
            ],
            title: '',
            altScreen: false,
            bracketedPaste: false,
            appCursorKeys: false,
          ),
        );
      }

      show('cc-bash-narrow', 'permission');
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

      // Deny presses the dialog's own "4. No", then the keys are gone: one answer per prompt.
      await tester.tap(find.text('Deny'));
      await tester.pump();
      expect(sent, [
        [0x34],
      ]);
      const sentLabel = 'Sent. If nothing changes, answer in the terminal.';
      expect(find.text(sentLabel), findsOneWidget);
      expect(find.text('Approve'), findsNothing);
      // The lock is the controller's, so it survives the bar being rebuilt from scratch.
      expect(controller.permissionAnswered('t1'), isTrue);
      // The turn counter moving while still blocked is the next prompt: its keys come back.
      show('cc-write', 'permission', turn: 2);
      await tester.pump();
      expect(find.text('Approve'), findsOneWidget);
      await tester.tap(find.text('Approve'));
      await tester.pump();
      expect(sent.last, [0x31]);

      // A dialog too tall for the screen has "↑ N more lines" where the blank line was.
      show('cc-bash-clipped', 'permission', turn: 3);
      await tester.pump();
      await tester.tap(find.text('Deny'));
      await tester.pump();
      expect(sent.last, [0x33]);

      // The screen decides the keys: a status still saying "question" over a permission
      // dialog must not turn its "don't ask again" options into number keys.
      // The same turn under a redrawn screen is still the answered prompt.
      show('cc-bash', 'question', turn: 3);
      await tester.pump();
      expect(find.text(sentLabel), findsOneWidget);
      show('cc-ask', 'working');
      await tester.pump();
      show('cc-bash', 'question');
      await tester.pump();
      expect(find.text('Approve'), findsOneWidget);
      expect(find.text('2'), findsNothing);

      // A question gets its option numbers and Enter.
      show('cc-ask', 'question');
      await tester.pump();
      expect(find.text('Approve'), findsNothing);
      await tester.tap(find.text('2'));
      await tester.pump();
      expect(sent.last, [0x32]);

      // Scrolled back, the grid is not the live screen: no keys.
      show('cc-bash', 'permission');
      await tester.pump();
      expect(find.text('Approve'), findsOneWidget);
      controller.scrollTerminal(5);
      await tester.pump();
      expect(find.text('Approve'), findsNothing);
      expect(find.text('Scrolled back. Answer with the keyboard.'), findsOneWidget);

      await tester.pump(const Duration(seconds: 5));
      controller.dispose();
      push.dispose();
      router.dispose();
      store.dispose();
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

  testWidgets('A notification tap opens its session on the host that sent it', (tester) async {
    final tmp = Directory.systemTemp.createTempSync('rawtty_host_link_test_');
    addTearDown(() {
      deleteTemp(tmp);
    });
    final store = AppStateStore(vault: InMemoryNativeVault(tmp.path));
    await tester.runAsync(() async {
      await store.load();
      // Without keys, selecting a host stops before it dials.
      for (final id in ['h1', 'h2']) {
        await store.upsertHost(
          SavedHost(
            id: id,
            name: id,
            routes: const ['192.0.2.10:22'],
            username: 'user',
            hostKeyPins: const ['SHA256:abc'],
            remoteCommand: 'connect',
            sshKeyRef: id,
          ),
        );
      }
    });
    final router = DeepLinkRouter();
    final push = PushService(deepLinkRouter: router);
    final controller = HostController(store: store, pushService: push);
    await tester.pumpWidget(
      MaterialApp(
        home: RawttyShell(
          store: store,
          controller: controller,
          pushService: push,
          deepLinkRouter: router,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(controller.activeHost?.id, 'h1');

    router.emitNativeLink({'terminal_id': 't7', 'host_id': 'h2'});
    await tester.pumpAndSettle();
    expect(controller.activeHost?.id, 'h2');

    controller.dispose();
    push.dispose();
    router.dispose();
    store.dispose();
  });

  testWidgets('LiveActivityService ends an activity whose start is still in flight', (tester) async {
    const ch = MethodChannel('io.nullhex.rawtty/test_live_activity_order');
    final calls = <String>[];
    final started = Completer<bool>();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(ch, (call) async {
      calls.add(call.method);
      return call.method == 'updateLiveActivity' ? await started.future : true;
    });
    addTearDown(() {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(ch, null);
    });
    final svc = LiveActivityService(channel: ch);
    await svc.sync(LiveActivitySummary.inactive);

    final update = svc.sync(
      const LiveActivitySummary(
        active: true,
        hostId: 'h1',
        hostName: 'dex',
        workingCount: 0,
        blockedCount: 1,
        unreadCount: 0,
        headlineTitle: 'claude',
        headlineStatus: 'blocked',
        headlineDetail: 'Allow Bash command?',
        targetTerminalId: 't1',
        shortChipText: 'Action',
      ),
    );
    // The prompt was answered elsewhere before the native side replied.
    final end = svc.sync(LiveActivitySummary.inactive);
    await tester.pump();
    started.complete(true);
    await update;
    await end;

    expect(calls, ['endLiveActivity', 'updateLiveActivity', 'endLiveActivity']);
  });

  test('Raw VT draws box-drawing characters on the cell grid, not as text', () {
    TerminalRun run(String text) => TerminalRun(
          startCol: 0,
          colSpan: text.length,
          text: text,
          fgArgb: 0xFFE6EAF0,
          bgArgb: 0xFF0C0E12,
          flags: 0,
          isWide: false,
        );
    final vm = TerminalViewModel()
      ..applySnapshot(
        TerminalSnapshot(
          cols: 10,
          rows: 2,
          defaultFgArgb: 0xFFE6EAF0,
          defaultBgArgb: 0xFF0C0E12,
          cursor: const CursorSnapshot(x: 0, y: 0, visible: false, style: 1),
          // A table's text row and the border under it: both cross column 2.
          dirtyRows: [
            DirtyRow(y: 0, runs: [run('ab│c')]),
            DirtyRow(y: 1, runs: [run('──┼─')]),
          ],
          fullRedraw: true,
          title: '',
          altScreen: false,
          bracketedPaste: false,
          appCursorKeys: false,
        ),
      );
    final metrics = TerminalCellMetrics.measure(fontSize: 14, devicePixelRatio: 1);
    final w = metrics.cellWidth;
    final h = metrics.cellHeight;
    final painter = TerminalPainter(
      viewModel: vm,
      metrics: metrics,
      theme: RawttyThemePreset.all.first,
    );
    final lineX = (2 * w + w / 2 - 0.5).roundToDouble();
    bool rect(Symbol method, List<dynamic> args, bool Function(Rect r) test) =>
        method == #drawRect && test(args[0] as Rect);
    expect(
      (Canvas canvas) => painter.paint(canvas, Size(10 * w, 2 * h)),
      paints
        // The bar in the text row runs the height of its cell, in column 2.
        ..something((m, a) => rect(m, a, (r) => r.left == lineX && r.top == 0))
        ..something((m, a) => rect(m, a, (r) => r.left == lineX && r.bottom == h))
        // The rule under it fills column 0 from edge to edge, leaving no gap between cells.
        ..something((m, a) => rect(m, a, (r) => r.left == 0 && r.top > h))
        ..something((m, a) => rect(m, a, (r) => r.right == w && r.top > h))
        // The joint continues the bar's line to the bottom of its row.
        ..something((m, a) => rect(m, a, (r) => r.left == lineX && r.bottom == 2 * h)),
    );
  });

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

  testWidgets(
    'Raw VT long-press selects word and copies selected text or full line to clipboard on iOS',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      String? copiedText;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copiedText = (call.arguments as Map)['text'] as String?;
          }
          return null;
        },
      );
      addTearDown(() {
        tester.binding.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null);
      });

      final vm = TerminalViewModel();
      vm.applySnapshot(
        const TerminalSnapshot(
          cols: 40,
          rows: 6,
          defaultFgArgb: 0xFFE6EAF0,
          defaultBgArgb: 0xFF0C0E12,
          cursor: CursorSnapshot(x: 0, y: 0, visible: true, style: 1),
          dirtyRows: [
            DirtyRow(
              y: 0,
              runs: [
                TerminalRun(
                  startCol: 0,
                  colSpan: 24,
                  text: 'curl https://rawtty.dev',
                  fgArgb: 0xFFE6EAF0,
                  bgArgb: 0xFF0C0E12,
                  flags: 0,
                  isWide: false,
                ),
              ],
            ),
            DirtyRow(
              y: 1,
              runs: [
                TerminalRun(
                  startCol: 0,
                  colSpan: 11,
                  text: 'second line',
                  fgArgb: 0xFFE6EAF0,
                  bgArgb: 0xFF0C0E12,
                  flags: 0,
                  isWide: false,
                ),
              ],
            ),
          ],
          fullRedraw: true,
          title: '',
          altScreen: false,
          bracketedPaste: false,
          appCursorKeys: false,
        ),
      );

      // Pure wordBoundsAt & multi-line extractText checks.
      expect(vm.wordBoundsAt(0, 7), equals((5, 22)));
      expect(
        vm.extractText(
          const TerminalSelection(
            anchor: TerminalCellPos(0, 5),
            extent: TerminalCellPos(1, 5),
          ),
        ),
        equals('https://rawtty.dev\nsecond'),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 360,
              height: 240,
              child: TerminalCanvasWidget(
                viewModel: vm,
                fontSize: 12,
                onGridSizeChanged: (_, _) {},
                onTap: () {},
                onScrollLines: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Long-press on row 0 around "https://rawtty.dev" -> floating Copy / Line / Screen bar appears.
      final origin = tester.getTopLeft(find.byType(TerminalCanvasWidget));
      await tester.longPressAt(origin + const Offset(80, 6));
      await tester.pumpAndSettle();
      expect(find.text('Copy'), findsOneWidget);
      expect(find.text('Line'), findsOneWidget);
      expect(find.text('Screen'), findsOneWidget);

      await tester.tap(find.text('Copy'));
      await tester.pumpAndSettle();
      expect(copiedText, equals('https://rawtty.dev'));

      // Long-press again and copy the full line.
      await tester.longPressAt(origin + const Offset(80, 6));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Line'));
      await tester.pumpAndSettle();
      expect(copiedText, equals('curl https://rawtty.dev'));

      // Long-press and drag down to row 1 in a single continuous gesture (verifies GestureDetector stays mounted!).
      copiedText = null;
      final drag = await tester.startGesture(origin + const Offset(80, 6));
      await tester.pump(const Duration(milliseconds: 600));
      await drag.moveTo(origin + const Offset(48, 22));
      await tester.pump();
      await drag.up();
      await tester.pumpAndSettle();
      expect(find.text('Copy'), findsOneWidget);
      await tester.tap(find.text('Copy'));
      await tester.pumpAndSettle();
      expect(copiedText, contains('\n'));

      vm.dispose();
    },
  );

  test('FlutterTextInputAdapter keeps the word in the keyboard buffer after a Backspace key press', () {
    final sent = <List<int>>[];
    final adapter = FlutterTextInputAdapter(isIOS: false);
    adapter.attach(
      onBytes: sent.add,
      onStateChanged: () {},
      isBracketedPaste: () => false,
      isAppCursorKeys: () => false,
    );
    adapter.setAutocorrect(true);
    adapter.updateEditingValue(_acv('n'));
    adapter.updateEditingValue(_acv('nothint'));
    // Gboard sends Backspace as a key press, then goes on with the word it still sees.
    adapter.handleHardwareKey(
      const KeyDownEvent(
        physicalKey: PhysicalKeyboardKey.backspace,
        logicalKey: LogicalKeyboardKey.backspace,
        timeStamp: Duration.zero,
      ),
    );
    adapter.updateEditingValue(_acv('nothing'));
    adapter.updateEditingValue(_acv('nothing '));
    expect(sent.expand((b) => b).toList(), [...utf8.encode('nothint'), 0x7f, ...utf8.encode('g ')]);

    // Going back over the space into a finished word: the keyboard is shown that word again,
    // so its next update carries the whole word and only the new letter is sent.
    sent.clear();
    adapter.updateEditingValue(_acv('on'));
    adapter.updateEditingValue(_acv('on '));
    const backspace = KeyDownEvent(
      physicalKey: PhysicalKeyboardKey.backspace,
      logicalKey: LogicalKeyboardKey.backspace,
      timeStamp: Duration.zero,
    );
    adapter.handleHardwareKey(backspace); // the space
    adapter.handleHardwareKey(backspace); // "n"
    adapter.updateEditingValue(_acv('of'));
    expect(sent.expand((b) => b).toList(), [...utf8.encode('on '), 0x7f, 0x7f, ...utf8.encode('f')]);
  });

  test('FlutterTextInputAdapter keeps the buffer while iOS dictation streams a long sentence', () {
    final sent = <List<int>>[];
    final adapter = FlutterTextInputAdapter(isIOS: true);
    adapter.attach(
      onBytes: sent.add,
      onStateChanged: () {},
      isBracketedPaste: () => false,
      isAppCursorKeys: () => false,
    );
    adapter.setAutocorrect(true);
    // As traced on an iPhone: the sentence grows in one buffer, with no composing range.
    const phrase = 'now I do need you for about two minutes, and the keyboard';
    adapter.updateEditingValue(_acv('Now', ios: true));
    adapter.updateEditingValue(_acv(phrase, ios: true));
    // A reset here would end dictation, and the next update would send the sentence again.
    adapter.updateEditingValue(_acv('$phrase stays', ios: true));
    expect(
      utf8.decode(sent.expand((b) => b).toList()),
      'Now\x7f\x7f\x7f$phrase stays',
    );
  });

  test('FlutterTextInputAdapter shows iOS the finished word again after Backspace over its space', () {
    final sent = <List<int>>[];
    final adapter = FlutterTextInputAdapter(isIOS: true);
    adapter.attach(
      onBytes: sent.add,
      onStateChanged: () {},
      isBracketedPaste: () => false,
      isAppCursorKeys: () => false,
    );
    adapter.setAutocorrect(true);
    adapter.updateEditingValue(_acv('somethimf', ios: true));
    adapter.updateEditingValue(_acv('somethimf ', ios: true));
    // iOS sends Backspace as a text update: here it eats one pad space of the empty buffer.
    adapter.updateEditingValue(
      TextEditingValue(text: ' ' * 15, selection: const TextSelection.collapsed(offset: 15)),
    );
    // The keyboard was shown "somethimf" again, so the next updates edit that word.
    adapter.updateEditingValue(_acv('somethi', ios: true));
    adapter.updateEditingValue(_acv('something', ios: true));
    expect(
      sent.expand((b) => b).toList(),
      [...utf8.encode('somethimf '), 0x7f, 0x7f, 0x7f, ...utf8.encode('ng')],
    );
  });

  test(
    'FlutterTextInputAdapter autocorrect mode echoes live chars and emits minimal backspace diff on iOS autocorrect',
    () {
      final sent = <List<int>>[];
      final adapter = FlutterTextInputAdapter(isIOS: false);
      adapter.attach(
        onBytes: sent.add,
        onStateChanged: () {},
        isBracketedPaste: () => false,
        isAppCursorKeys: () => false,
      );
      adapter.setAutocorrect(true);

      // Type "suto" live -> echoes "s", "u", "t", "o" immediately without waiting for Space.
      adapter.updateEditingValue(_acv('s'));
      adapter.updateEditingValue(_acv('su'));
      adapter.updateEditingValue(_acv('sut'));
      adapter.updateEditingValue(_acv('suto'));
      expect(
        utf8.decode(sent.expand((b) => b).toList()),
        equals('suto'),
      );

      // iOS autocorrects "suto" -> "auto " on Space -> emits 4x DEL (0x7f) + "auto "!
      sent.clear();
      adapter.updateEditingValue(_acv('auto '));
      expect(
        sent.single,
        equals([0x7f, 0x7f, 0x7f, 0x7f, ...utf8.encode('auto ')]),
      );

      // Next word starts from fresh sentinel buffer.
      sent.clear();
      adapter.updateEditingValue(_acv('test'));
      expect(utf8.decode(sent.single), equals('test'));
      adapter.detach();
    },
  );

  testWidgets(
    'ChatActivityView supports iOS touch selection copy and 1-tap code block copy',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      String? copiedText;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copiedText = (call.arguments as Map)['text'] as String?;
          }
          return null;
        },
      );
      addTearDown(() {
        tester.binding.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null);
      });

      final tmp = Directory.systemTemp.createTempSync('rawtty_chat_copy_');
      addTearDown(() {
        deleteTemp(tmp);
      });
      final store = AppStateStore(vault: InMemoryNativeVault(tmp.path));
      await tester.runAsync(() => store.load());
      final router = DeepLinkRouter();
      final push = PushService(deepLinkRouter: router);
      final controller = HostController(store: store, pushService: push);

      controller.debugSeedSession(
        connectionState: 'connected',
        selectedTerminalId: 't1',
        terminals: [
          _term(
            address: 't1',
            name: 'claude',
            reported: true,
            statusState: 'done',
            turn: 2,
          ),
        ],
      );
      controller.terminalViewModel.applySnapshot(
        const TerminalSnapshot(
          cols: 60,
          rows: 6,
          defaultFgArgb: 0xFFE6EAF0,
          defaultBgArgb: 0xFF0C0E12,
          cursor: CursorSnapshot(x: 0, y: 0, visible: true, style: 1),
          dirtyRows: [
            DirtyRow(
              y: 0,
              runs: [
                TerminalRun(
                  startCol: 0,
                  colSpan: 24,
                  text: 'Copyable agent prose line',
                  fgArgb: 0xFFE6EAF0,
                  bgArgb: 0xFF0C0E12,
                  flags: 0,
                  isWide: false,
                ),
              ],
            ),
            DirtyRow(
              y: 1,
              runs: [
                TerminalRun(
                  startCol: 0,
                  colSpan: 3,
                  text: '```',
                  fgArgb: 0xFFE6EAF0,
                  bgArgb: 0xFF0C0E12,
                  flags: 0,
                  isWide: false,
                ),
              ],
            ),
            DirtyRow(
              y: 2,
              runs: [
                TerminalRun(
                  startCol: 0,
                  colSpan: 11,
                  text: 'rawtty pair',
                  fgArgb: 0xFFE6EAF0,
                  bgArgb: 0xFF0C0E12,
                  flags: 0,
                  isWide: false,
                ),
              ],
            ),
            DirtyRow(
              y: 3,
              runs: [
                TerminalRun(
                  startCol: 0,
                  colSpan: 3,
                  text: '```',
                  fgArgb: 0xFFE6EAF0,
                  bgArgb: 0xFF0C0E12,
                  flags: 0,
                  isWide: false,
                ),
              ],
            ),
          ],
          fullRedraw: true,
          title: '',
          altScreen: false,
          bracketedPaste: false,
          appCursorKeys: false,
        ),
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

      // 1) 1-tap Copy code icon copies the fenced snippet immediately.
      await tester.tap(find.byTooltip('Copy code'));
      await tester.pumpAndSettle();
      expect(copiedText, equals('rawtty pair'));

      // 2) Long-press on prose in iOS mode brings up the native Copy toolbar and copies selected word!
      copiedText = null;
      await tester.longPress(find.textContaining('Copyable agent prose line'));
      await tester.pumpAndSettle();
      expect(find.text('Copy'), findsOneWidget);
      await tester.tap(find.text('Copy'));
      await tester.pumpAndSettle();
      expect(copiedText, isNotNull);
      expect(copiedText!.trim(), isNotEmpty);

      controller.dispose();
      push.dispose();
      router.dispose();
      store.dispose();
    },
  );

  test(
    'FlutterTextInputAdapter autocorrect emits Enter cleanly (not paste) and resets word on Tab/Paste',
    () {
      final adapter = FlutterTextInputAdapter(isIOS: false);
      final sent = <List<int>>[];
      adapter.attach(
        onBytes: sent.add,
        onStateChanged: () {},
        isBracketedPaste: () => true,
        isAppCursorKeys: () => false,
      );
      adapter.setAutocorrect(true);

      // Typing "ls" then pressing Return must emit CR (0x0d), NOT bracketed paste!
      adapter.updateEditingValue(_acv('ls'));
      expect(sent.last, equals(utf8.encode('ls')));

      sent.clear();
      adapter.updateEditingValue(_acv('ls\n'));
      expect(sent, equals([[0x0d]]));

      // Simultaneous autocorrect + Return ("teh" -> "the\n") emits minimal diff + CR!
      sent.clear();
      adapter.updateEditingValue(_acv('teh'));
      sent.clear();
      adapter.updateEditingValue(_acv('the\n'));
      expect(sent, equals([[0x7f, 0x7f, 0x68, 0x65, 0x0d]]));

      // Genuine multi-char paste containing newline on empty buffer STILL uses bracketed paste!
      sent.clear();
      adapter.updateEditingValue(_acv('echo hi\n'));
      expect(
        utf8.decode(sent.expand((e) => e).toList()),
        equals('\x1b[200~echo hi\r\x1b[201~'),
      );

      // Pressing Tab or Paste mid-word resets _committedWord so next char never backspaces past Tab!
      sent.clear();
      adapter.updateEditingValue(_acv('git'));
      sent.clear();
      adapter.sendSpecialKey(TerminalSpecialKey.tab);
      expect(sent, equals([[0x09]]));
      sent.clear();
      adapter.updateEditingValue(_acv('s'));
      expect(sent, equals([utf8.encode('s')]));

      adapter.detach();
    },
  );

  test(
    'TerminalViewModel detects clickable HTTP(S) URLs with balanced parens and wide glyph alignment',
    () {
      final vm = TerminalViewModel();
      vm.applySnapshot(
        const TerminalSnapshot(
          cols: 70,
          rows: 3,
          defaultFgArgb: 0xFFE6EAF0,
          defaultBgArgb: 0xFF0C0E12,
          cursor: CursorSnapshot(x: 0, y: 0, visible: true, style: 1),
          dirtyRows: [
            DirtyRow(
              y: 0,
              runs: [
                TerminalRun(
                  startCol: 0,
                  colSpan: 2,
                  text: '🔥',
                  fgArgb: 0xFFE6EAF0,
                  bgArgb: 0xFF0C0E12,
                  flags: 0,
                  isWide: true,
                ),
                TerminalRun(
                  startCol: 2,
                  colSpan: 48,
                  text: ' see (https://en.wikipedia.org/wiki/Rust_(lang)).',
                  fgArgb: 0xFFE6EAF0,
                  bgArgb: 0xFF0C0E12,
                  flags: 0,
                  isWide: false,
                ),
              ],
            ),
            DirtyRow(
              y: 1,
              runs: [
                TerminalRun(
                  startCol: 0,
                  colSpan: 34,
                  text: 'javascript:alert(1) file:///passwd',
                  fgArgb: 0xFFE6EAF0,
                  bgArgb: 0xFF0C0E12,
                  flags: 0,
                  isWide: false,
                ),
              ],
            ),
            DirtyRow(
              y: 2,
              runs: [
                TerminalRun(
                  startCol: 0,
                  colSpan: 19,
                  text: 'https://ja.example/',
                  fgArgb: 0xFFE6EAF0,
                  bgArgb: 0xFF0C0E12,
                  flags: 0,
                  isWide: false,
                ),
                TerminalRun(
                  startCol: 19,
                  colSpan: 2,
                  text: '本',
                  fgArgb: 0xFFE6EAF0,
                  bgArgb: 0xFF0C0E12,
                  flags: 0,
                  isWide: true,
                ),
              ],
            ),
          ],
          fullRedraw: true,
          title: '',
          altScreen: false,
          bracketedPaste: false,
          appCursorKeys: false,
        ),
      );

      final matches = vm.urlsInRow(0);
      expect(matches.length, equals(1));
      expect(matches.first.url, equals('https://en.wikipedia.org/wiki/Rust_(lang)'));
      // Starts right after '🔥 see (' -> col 2 + 6 = 8
      expect(matches.first.startCol, equals(8));
      expect(vm.urlAt(0, 12)?.url, equals('https://en.wikipedia.org/wiki/Rust_(lang)'));
      expect(vm.urlAt(0, 3), isNull);
      // Non-HTTP schemes strictly rejected.
      expect(vm.urlsInRow(1), isEmpty);
      // A wide last character is part of the link on both its cells.
      expect(vm.urlAt(2, 20)?.url, equals('https://ja.example/本'));
    },
  );

  test('Selected text that looks like a file path, and a long press that picks one out', () {
    for (final path in [
      'app/lib/ui/x.dart:12:5', '~/dev/a-b_c.md', '/etc/hosts', 'main.rs:7', '.gitignore',
      'my notes/to do.txt', 'app/(group)/page.tsx', 'song.mp3', 'docs/überblick',
    ]) {
      expect(looksLikeFilePath(path), isTrue, reason: path);
    }
    for (final other in [
      '', 'word', ' a/b', 'a/b ', 'a/b\nc/d', 'https://example.com/a.html', 'www.example.com/a',
      'v1.2.3', '12:30', '//', 'done.', 'main.rs:7:',
    ]) {
      expect(looksLikeFilePath(other), isFalse, reason: other);
    }

    // What a long press on the marked cell takes in: a path without what surrounds it, and
    // any other word whole, as before.
    for (final (line, at, selected) in [
      ('see app/lib/ui/x.dart:12:5 now', 10, 'app/lib/ui/x.dart:12:5'),
      ('⏺ Update(lib/a.dart)', 12, 'lib/a.dart'),
      ('⏺ Update(lib/a.dart)', 4, 'Update(lib/a.dart)'),
      ('(in ~/dev/a-b_c.md:3).', 8, '~/dev/a-b_c.md:3'),
      ('open "app/(group)/page.tsx",', 8, 'app/(group)/page.tsx'),
      ('see (`src/parse.rs`).', 8, 'src/parse.rs'),
      ('(group)/page.tsx', 9, '(group)/page.tsx'),
      ('print(self.name),', 8, 'print(self.name),'),
      ('</div>', 3, '</div>'),
    ]) {
      final vm = TerminalViewModel()
        ..gridRows = [
          [
            TerminalRun(
              startCol: 0,
              colSpan: line.length,
              text: line,
              fgArgb: 0,
              bgArgb: 0,
              flags: 0,
              isWide: false,
            ),
          ],
        ];
      final (from, to) = vm.wordBoundsAt(0, at);
      expect(line.substring(from, to + 1), selected);
      vm.dispose();
    }
  });

  testWidgets(
    'TerminalCanvasWidget supports inertial fling scroll, tap-to-stop, and tap-to-open hyperlinks',
    (tester) async {
      final vm = TerminalViewModel();
      vm.applySnapshot(
        const TerminalSnapshot(
          cols: 60,
          rows: 8,
          defaultFgArgb: 0xFFE6EAF0,
          defaultBgArgb: 0xFF0C0E12,
          cursor: CursorSnapshot(x: 0, y: 0, visible: true, style: 1),
          dirtyRows: [
            DirtyRow(
              y: 0,
              runs: [
                TerminalRun(
                  startCol: 0,
                  colSpan: 38,
                  text: 'open https://nullhex-io.github.io/rawtty/ ok',
                  fgArgb: 0xFFE6EAF0,
                  bgArgb: 0xFF0C0E12,
                  flags: 0,
                  isWide: false,
                ),
              ],
            ),
          ],
          fullRedraw: true,
          title: '',
          altScreen: false,
          bracketedPaste: false,
          appCursorKeys: false,
        ),
      );

      final scrolls = <int>[];
      final openedUrls = <String>[];
      var plainTaps = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 480,
              height: 320,
              child: TerminalCanvasWidget(
                viewModel: vm,
                fontSize: 13.0,
                onGridSizeChanged: (_, _) {},
                onTap: () => plainTaps++,
                onScrollLines: scrolls.add,
                onOpenUrl: openedUrls.add,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1) Tapping directly on the highlighted URL opens it without calling plain onTap.
      final metrics = TerminalCellMetrics.measure(
        fontSize: 13.0,
        devicePixelRatio: tester.view.devicePixelRatio,
      );
      final origin = tester.getTopLeft(find.byType(TerminalCanvasWidget));
      await tester.tapAt(
        origin + Offset(metrics.cellWidth * 10, metrics.cellHeight * 0.5),
      );
      await tester.pump();
      expect(openedUrls, equals(['https://nullhex-io.github.io/rawtty/']));
      expect(plainTaps, equals(0));

      // 2) Tapping non-URL text calls plain onTap.
      await tester.tapAt(
        origin + Offset(metrics.cellWidth * 1, metrics.cellHeight * 0.5),
      );
      await tester.pump();
      expect(plainTaps, equals(1));

      // 3) Fast vertical fling continues coasting lines across frames after finger lift!
      scrolls.clear();
      await tester.fling(
        find.byType(TerminalCanvasWidget),
        const Offset(0, 140),
        2200,
      );
      final countAtLift = scrolls.length;
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pump(const Duration(milliseconds: 120));
      expect(scrolls.length, greaterThan(countAtLift));

      // 4) Tapping mid-fling halts inertial coasting without triggering onTap!
      final tapsBeforeStop = plainTaps;
      await tester.tapAt(origin + const Offset(200, 160));
      await tester.pump();
      final countAfterStop = scrolls.length;
      await tester.pump(const Duration(milliseconds: 150));
      expect(scrolls.length, equals(countAfterStop));
      expect(plainTaps, equals(tapsBeforeStop));
    },
  );

  testWidgets(
    'ChatActivityView highlights and opens Markdown and bare HTTP(S) hyperlinks',
    (tester) async {
      final tmp = Directory.systemTemp.createTempSync('rawtty_chat_links_');
      addTearDown(() {
        deleteTemp(tmp);
      });
      final vault = InMemoryNativeVault(tmp.path);
      final store = AppStateStore(vault: vault);
      await tester.runAsync(() => store.load());
      final router = DeepLinkRouter();
      final push = PushService(deepLinkRouter: router);
      final controller = HostController(store: store, pushService: push);

      controller.debugSeedSession(
        connectionState: 'connected',
        selectedTerminalId: 't1',
        terminals: [
          _term(
            address: 't1',
            name: 'claude',
            reported: true,
            statusState: 'done',
            turn: 1,
          ),
        ],
      );
      controller.terminalViewModel.applySnapshot(
        const TerminalSnapshot(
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
                  colSpan: 48,
                  text: 'Docs: [rawtty docs](https://nullhex.io/rawtty)',
                  fgArgb: 0xFFE6EAF0,
                  bgArgb: 0xFF0C0E12,
                  flags: 0,
                  isWide: false,
                ),
              ],
            ),
            DirtyRow(
              y: 1,
              runs: [
                TerminalRun(
                  startCol: 0,
                  colSpan: 42,
                  text: 'Repo: https://github.com/nullhex-io/rawtty.',
                  fgArgb: 0xFFE6EAF0,
                  bgArgb: 0xFF0C0E12,
                  flags: 0,
                  isWide: false,
                ),
              ],
            ),
          ],
          fullRedraw: true,
          title: '',
          altScreen: false,
          bracketedPaste: false,
          appCursorKeys: false,
        ),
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

      // Verify rendered TextSpan contains clickable link recognizers for both Markdown and bare URL.
      final richTexts = tester.widgetList<RichText>(find.byType(RichText));
      final linkSpans = <TextSpan>[];
      void collect(InlineSpan span) {
        if (span is TextSpan) {
          if (span.recognizer is TapGestureRecognizer) {
            linkSpans.add(span);
          }
          span.children?.forEach(collect);
        }
      }
      for (final rt in richTexts) {
        collect(rt.text);
      }
      expect(linkSpans.map((s) => s.text).toList(), containsAll([
        'rawtty docs',
        'https://github.com/nullhex-io/rawtty',
      ]));

      // Trigger both link tap recognizers and confirm vault opens the exact cleaned URLs.
      for (final s in linkSpans) {
        (s.recognizer! as TapGestureRecognizer).onTap?.call();
      }
      await tester.pumpAndSettle();
      // A label hides where it goes: its address is shown and nothing opens before Open.
      expect(vault.openedUrls, ['https://github.com/nullhex-io/rawtty']);
      expect(find.text('https://nullhex.io/rawtty'), findsOneWidget);
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(
        vault.openedUrls,
        containsAll([
          'https://nullhex.io/rawtty',
          'https://github.com/nullhex-io/rawtty',
        ]),
      );

      controller.dispose();
      push.dispose();
      router.dispose();
      store.dispose();
    },
  );

  test(
    'FlutterTextInputAdapter translates Android Spacebar selection swipes and centered-sentinel Backspace/Delete without double-emitting during iOS floating cursor',
    () {
      final adapter = FlutterTextInputAdapter();
      final sent = <List<int>>[];
      adapter.attach(
        onBytes: sent.add,
        onStateChanged: () {},
        isBracketedPaste: () => false,
        isAppCursorKeys: () => false,
      );

      final base32 = '\u200B' * 32;
      // 1) Android Spacebar slide left by 2 chars (offset 16 -> 14) emits 2x Left Arrow.
      adapter.updateEditingValue(
        TextEditingValue(
          text: base32,
          selection: const TextSelection.collapsed(offset: 14),
        ),
      );
      expect(sent, equals([utf8.encode('\x1b[D'), utf8.encode('\x1b[D')]));

      // 2) Android Spacebar slide right by 3 chars (offset 14 -> 17) emits 3x Right Arrow.
      sent.clear();
      adapter.updateEditingValue(
        TextEditingValue(
          text: base32,
          selection: const TextSelection.collapsed(offset: 17),
        ),
      );
      expect(
        sent,
        equals([utf8.encode('\x1b[C'), utf8.encode('\x1b[C'), utf8.encode('\x1b[C')]),
      );

      // 3) Backspace on centered 32-char sentinel (31 chars, offset 16) emits DEL (0x7f).
      sent.clear();
      adapter.updateEditingValue(
        TextEditingValue(
          text: '\u200B' * 31,
          selection: const TextSelection.collapsed(offset: 16),
        ),
      );
      expect(sent, equals([[0x7f]]));

      // 4) During active iOS floating cursor drag, selection noise does NOT double-emit arrows.
      sent.clear();
      adapter.updateFloatingCursor(
        RawFloatingCursorPoint(state: FloatingCursorDragState.Start, offset: Offset.zero),
      );
      adapter.updateEditingValue(
        TextEditingValue(
          text: base32,
          selection: const TextSelection.collapsed(offset: 12),
        ),
      );
      expect(sent, isEmpty);
      adapter.updateFloatingCursor(
        RawFloatingCursorPoint(state: FloatingCursorDragState.Update, offset: const Offset(-24, 0)),
      );
      expect(sent, equals([utf8.encode('\x1b[D'), utf8.encode('\x1b[D')]));
      adapter.updateFloatingCursor(
        RawFloatingCursorPoint(state: FloatingCursorDragState.End),
      );

      adapter.detach();
    },
  );

  testWidgets("A session row's menu shows the changes in its folder", (tester) async {
    final tmp = Directory.systemTemp.createTempSync('rawtty_changes_');
    addTearDown(() {
      deleteTemp(tmp);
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
    controller.debugSeedSession(
      connectionState: 'connected',
      activeHost: host,
      selectedTerminalId: 't1',
      terminals: [_term(address: 't1', name: 'alpha', reported: true)],
    );
    final asked = <String>[];
    controller.gitChangesOverride = (cwd) async {
      asked.add(cwd);
      if (asked.length == 1) throw 'fatal: not a git repository';
      return const HostGitChanges(
        status: ' M lib/a.dart\n?? notes.txt\n',
        diff: 'diff --git a/lib/a.dart b/lib/a.dart\n--- a/lib/a.dart\n@@ -1 +1 @@\n--- old\n+new line\n',
        truncated: true,
      );
    };

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 320,
            child: SessionSidebar(
              store: store,
              controller: controller,
              onSelectTerminal: (_) {},
              onOpenQrPair: () {},
              onOpenManualHost: ([_]) {},
              onOpenPushDrawer: () {},
              onOpenSettings: () {},
            ),
          ),
        ),
      ),
    );
    await tester.longPress(find.text('alpha'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Changes'));
    await tester.pumpAndSettle();
    // The host's own words when git fails, for the session's folder.
    expect(asked, equals([controller.terminals.single.cwd]));
    expect(find.text('fatal: not a git repository'), findsOneWidget);

    await tester.tap(find.byTooltip('Reload changes'));
    await tester.pumpAndSettle();
    expect(find.text('?? notes.txt'), findsOneWidget);
    expect(find.text('+new line'), findsOneWidget);
    // A removed line that starts with dashes is red; the file line above it is not.
    Color? colorOf(String line) => tester.widget<Text>(find.text(line)).style?.color;
    expect(colorOf('--- old'), equals(const Color(0xFFF87171)));
    expect(colorOf('--- a/lib/a.dart'), isNot(equals(const Color(0xFFF87171))));
    expect(find.text('… there is more than is shown here'), findsOneWidget);

    controller.dispose();
    push.dispose();
    router.dispose();
    store.dispose();
  });

  testWidgets('Search finds a session by its text and opens it', (tester) async {
    final tmp = Directory.systemTemp.createTempSync('rawtty_search_');
    addTearDown(() {
      deleteTemp(tmp);
    });
    final store = AppStateStore(vault: InMemoryNativeVault(tmp.path));
    await tester.runAsync(() => store.load());
    final router = DeepLinkRouter();
    final push = PushService(deepLinkRouter: router);
    final controller = HostController(store: store, pushService: push);
    controller.debugSeedSession(
      connectionState: 'connected',
      selectedTerminalId: 't1',
      terminals: [
        _term(address: 't1', name: 'alpha', reported: true),
        _term(address: 't2', name: 'beta', reported: true),
        _term(address: 't3', name: 'gamma', reported: true),
      ],
    );
    controller.readTerminalTextOverride = (tid) async => switch (tid) {
      't1' => 'cargo build\nall fine',
      't2' => 'first line\n  error: Migration FAILED at step 3\nlast line',
      _ => throw StateError('gone'),
    };
    String? opened;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 320,
            child: SessionSidebar(
              store: store,
              controller: controller,
              onSelectTerminal: (tid) => opened = tid,
              onOpenQrPair: () {},
              onOpenManualHost: ([_]) {},
              onOpenPushDrawer: () {},
              onOpenSettings: () {},
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byTooltip('Search all sessions'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'migration failed');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();

    // Case is ignored, the line is shown trimmed, and the unreadable session is reported.
    expect(find.text('error: Migration FAILED at step 3'), findsOneWidget);
    expect(find.text('1 session could not be read.'), findsOneWidget);
    expect(find.text('all fine'), findsNothing);

    await tester.tap(find.text('error: Migration FAILED at step 3'));
    await tester.pumpAndSettle();
    expect(opened, equals('t2'));
    expect(find.byType(TextField), findsNothing);

    // Without a host to read from, names still match and every text counts as unread.
    controller.readTerminalTextOverride = null;
    final offline = await controller.searchSessions('alpha');
    expect(offline.hits.single.terminal.address, equals('t1'));
    expect(offline.unread, equals(3));

    controller.dispose();
    push.dispose();
    router.dispose();
    store.dispose();
  });

  testWidgets('The header lists the subagents and background tasks a session reports', (
    tester,
  ) async {
    final tmp = Directory.systemTemp.createTempSync('rawtty_tasks_');
    addTearDown(() {
      deleteTemp(tmp);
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
    void seed(List<HostTaskInfo> tasks) => controller.debugSeedSession(
      connectionState: 'connected',
      activeHost: host,
      selectedTerminalId: 't1',
      terminals: [
        _term(
          address: 't1',
          name: 'claude',
          reported: true,
          statusState: 'working',
          tasks: tasks,
        ),
      ],
    );
    seed(const []);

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
    await tester.pump();
    // No button for a session that reports no tasks.
    expect(find.byTooltip('Subagents and background tasks'), findsNothing);

    seed(const [
      HostTaskInfo(id: 'a1', state: 'working', title: 'Explore the parser', msg: 'Reading'),
      HostTaskInfo(id: 'b2', state: 'done', title: '', msg: ''),
    ]);
    await tester.pump();
    await tester.tap(find.byTooltip('Subagents and background tasks'));
    await tester.pumpAndSettle();
    expect(find.text('Explore the parser'), findsOneWidget);
    expect(find.text('Reading'), findsOneWidget);
    // A task without a title is listed by its id.
    expect(find.text('b2'), findsOneWidget);

    // The open list follows the host.
    seed(const []);
    await tester.pump();
    expect(find.text('Explore the parser'), findsNothing);
    expect(find.text('None running now.'), findsOneWidget);

    controller.dispose();
    push.dispose();
    router.dispose();
    store.dispose();
  });

  testWidgets('Chat lists the prompts and jumps to the one picked', (tester) async {
    final tmp = Directory.systemTemp.createTempSync('rawtty_chat_jump_');
    addTearDown(() {
      deleteTemp(tmp);
    });
    final store = AppStateStore(vault: InMemoryNativeVault(tmp.path));
    await tester.runAsync(() => store.load());
    final router = DeepLinkRouter();
    final push = PushService(deepLinkRouter: router);
    final controller = HostController(store: store, pushService: push);
    controller.debugSeedSession(
      connectionState: 'connected',
      selectedTerminalId: 't1',
      terminals: [
        _term(address: 't1', name: 'claude', reported: true, statusState: 'done', turn: 5),
      ],
    );
    controller.terminalViewModel.applySnapshot(
      TerminalSnapshot(
        cols: 60,
        rows: 60,
        defaultFgArgb: 0xFFE6EAF0,
        defaultBgArgb: 0xFF0C0E12,
        cursor: const CursorSnapshot(x: 0, y: 59, visible: true, style: 1),
        dirtyRows: [
          for (var i = 0; i < 60; i++)
            DirtyRow(
              y: i,
              runs: [
                TerminalRun(
                  startCol: 0,
                  colSpan: 24,
                  // A prompt starts after a blank line.
                  text: i % 3 == 0
                      ? ''
                      : (i % 3 == 1 ? '> prompt number $i' : 'response line number $i'),
                  fgArgb: 0xFFE6EAF0,
                  bgArgb: 0xFF0C0E12,
                  flags: 0,
                  isWide: false,
                ),
              ],
            ),
        ],
        fullRedraw: true,
        title: '',
        altScreen: false,
        bracketedPaste: false,
        appCursorKeys: false,
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 390,
            height: 400,
            child: ChatActivityView(
              store: store,
              controller: controller,
              onSwitchToVt: () {},
              onBackToSessions: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.textContaining(RegExp(r'prompt number 1$')), findsNothing);

    await tester.tap(find.byTooltip('Jump to a prompt'));
    await tester.pumpAndSettle();
    // The oldest prompt is last in the list and far above what is built.
    await tester.scrollUntilVisible(
      find.text('prompt number 1'),
      200,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.tap(find.text('prompt number 1'));
    await tester.pumpAndSettle();

    expect(find.textContaining(RegExp(r'prompt number 1$')).hitTestable(), findsOneWidget);
    expect(find.textContaining('response line number 59'), findsNothing);

    controller.dispose();
    push.dispose();
    router.dispose();
    store.dispose();
  });

  testWidgets('Chat keeps an unconfirmed prompt in view and never reads scrollback as live', (
    tester,
  ) async {
    final tmp = Directory.systemTemp.createTempSync('rawtty_chat_pending_');
    addTearDown(() {
      deleteTemp(tmp);
    });
    final store = AppStateStore(vault: InMemoryNativeVault(tmp.path));
    await tester.runAsync(() => store.load());
    final router = DeepLinkRouter();
    final push = PushService(deepLinkRouter: router);
    final controller = HostController(store: store, pushService: push);
    controller.debugSeedSession(
      connectionState: 'connected',
      activeHost: const SavedHost(
        id: 'h1',
        name: 'devbox',
        routes: ['192.0.2.10:22'],
        username: 'dev',
        hostKeyPins: ['SHA256:abc'],
        remoteCommand: 'herdr-core connect',
        sshKeyRef: 'k1',
      ),
      selectedTerminalId: 't1',
      terminals: [_term(address: 't1', name: 'claude', statusState: 'idle')],
    );
    void screen(List<String> lines) => controller.terminalViewModel.applySnapshot(
      TerminalSnapshot(
        cols: 60,
        rows: 12,
        defaultFgArgb: 0xFFE6EAF0,
        defaultBgArgb: 0xFF0C0E12,
        cursor: const CursorSnapshot(x: 0, y: 0, visible: true, style: 1),
        dirtyRows: [
          for (var i = 0; i < lines.length; i++)
            DirtyRow(
              y: i,
              runs: [
                TerminalRun(
                  startCol: 0,
                  colSpan: lines[i].length,
                  text: lines[i],
                  fgArgb: 0xFFE6EAF0,
                  bgArgb: 0xFF0C0E12,
                  flags: 0,
                  isWide: false,
                ),
              ],
            ),
        ],
        fullRedraw: true,
        title: '',
        altScreen: false,
        bracketedPaste: false,
        appCursorKeys: false,
      ),
    );
    final older = ['> continue', '', 'short reply'];
    screen(older);
    controller.scrollHistory(-5);
    expect(controller.viewScrolled, isTrue);
    final reply = Completer<PromptSendOutcome>();
    controller.sendPromptOverride = (tid, text) => reply.future;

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
    expect(controller.viewScrolled, isFalse);
    expect(controller.viewIsLive, isFalse, reason: 'not repainted yet');

    // The same words as an earlier prompt are still a new send.
    unawaited(controller.sendChatPrompt('continue'));
    await tester.pump();
    expect(find.text('Sending…'), findsOneWidget);
    reply.complete(
      PromptSendOutcome(
        delivered: false,
        status: 'delivery_unknown',
        turn: BigInt.zero,
        detail: '',
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Check Raw VT'), findsOneWidget);

    screen([...older, '', '> continue']);
    await tester.pumpAndSettle();
    expect(find.text('Check Raw VT'), findsNothing);
    // Seen once, it stays gone, also after the echo has left the screen.
    screen(['much later output']);
    await tester.pumpAndSettle();
    expect(find.text('Check Raw VT'), findsNothing);

    controller.dispose();
    push.dispose();
    router.dispose();
    store.dispose();
  });

  testWidgets(
    'ChatActivityView opens anchored immediately at latest bottom message without scrolling from top',
    (tester) async {
      final tmp = Directory.systemTemp.createTempSync('rawtty_chat_bottom_');
      addTearDown(() {
        deleteTemp(tmp);
      });
      final store = AppStateStore(vault: InMemoryNativeVault(tmp.path));
      await tester.runAsync(() => store.load());
      final router = DeepLinkRouter();
      final push = PushService(deepLinkRouter: router);
      final controller = HostController(store: store, pushService: push);

      controller.debugSeedSession(
        connectionState: 'connected',
        selectedTerminalId: 't1',
        terminals: [
          _term(
            address: 't1',
            name: 'claude',
            reported: true,
            statusState: 'done',
            turn: 5,
          ),
        ],
      );
      // Seed 30 distinct blocks so the feed overflows the viewport vertically.
      final rows = <DirtyRow>[
        for (var i = 0; i < 30; i++)
          DirtyRow(
            y: i,
            runs: [
              TerminalRun(
                startCol: 0,
                colSpan: 24,
                text: i.isEven ? '> prompt number $i' : 'response line number $i',
                fgArgb: 0xFFE6EAF0,
                bgArgb: 0xFF0C0E12,
                flags: 0,
                isWide: false,
              ),
            ],
          ),
      ];
      controller.terminalViewModel.applySnapshot(
        TerminalSnapshot(
          cols: 60,
          rows: 30,
          defaultFgArgb: 0xFFE6EAF0,
          defaultBgArgb: 0xFF0C0E12,
          cursor: const CursorSnapshot(x: 0, y: 29, visible: true, style: 1),
          dirtyRows: rows,
          fullRedraw: true,
          title: '',
          altScreen: false,
          bracketedPaste: false,
          appCursorKeys: false,
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 390,
              height: 400,
              child: ChatActivityView(
                store: store,
                controller: controller,
                onSwitchToVt: () {},
                onBackToSessions: () {},
              ),
            ),
          ),
        ),
      );
      // Even on the very first settled frame, the latest bottom message is visible and
      // the oldest top message is scrolled off-screen above!
      await tester.pump();
      expect(find.textContaining('response line number 29'), findsOneWidget);
      expect(find.textContaining('prompt number 0'), findsNothing);

      controller.dispose();
      push.dispose();
      router.dispose();
      store.dispose();
    },
  );

  test(
    'Only the prompt box and the rows by the cursor count as the typing space',
    () {
      DirtyRow row(int y, String text) => DirtyRow(
            y: y,
            runs: [
              TerminalRun(
                startCol: 0,
                colSpan: text.length,
                text: text,
                fgArgb: 0xFFE6EAF0,
                bgArgb: 0xFF0C0E12,
                flags: 0,
                isWide: false,
              ),
            ],
          );
      TerminalSnapshot snap(List<String> lines, int cursorY, {bool visible = true}) =>
          TerminalSnapshot(
            cols: 30,
            rows: lines.length,
            defaultFgArgb: 0xFFE6EAF0,
            defaultBgArgb: 0xFF0C0E12,
            cursor: CursorSnapshot(x: 2, y: cursorY, visible: visible, style: 1),
            dirtyRows: [for (var i = 0; i < lines.length; i++) row(i, lines[i])],
            fullRedraw: true,
            title: '',
            altScreen: false,
            bracketedPaste: false,
            appCursorKeys: false,
          );
      final rule = '─' * 30;
      // An agent's prompt box: three lines of typed text between two rules, cursor on the last.
      final agent = TerminalViewModel()
        ..applySnapshot(
          snap(['answer text', 'more answer', '', rule, '> one', '  two', '  three', rule, 'status'], 6),
        );
      expect(agent.isTypingRow(1), isFalse);
      expect(agent.isTypingRow(3), isTrue);
      expect(agent.isTypingRow(4), isTrue);
      expect(agent.isTypingRow(7), isTrue);
      expect(agent.isTypingRow(8), isFalse);
      // A shell: the prompt line and two rows either side.
      final shell = TerminalViewModel()
        ..applySnapshot(snap(['a', 'b', 'c', 'd', 'e', r'$ ', '', ''], 5));
      expect(shell.isTypingRow(2), isFalse);
      expect(shell.isTypingRow(3), isTrue);
      expect(shell.isTypingRow(7), isTrue);
      // A divider in the output above a shell prompt does not stretch the typing space.
      final divided = TerminalViewModel()
        ..applySnapshot(snap(['a', rule, 'b', 'c', 'd', 'e', r'$ ', ''], 6));
      expect(divided.isTypingRow(2), isFalse);
      expect(divided.isTypingRow(5), isTrue);
      // No cursor on screen (hidden, or scrolled back): no typing space.
      final hidden = TerminalViewModel()..applySnapshot(snap(['a', 'b', 'c'], 0, visible: false));
      expect(hidden.isTypingRow(0), isFalse);
    },
  );

  testWidgets(
    'A tap on the prompt text presses the arrow keys that take the cursor there',
    (tester) async {
      DirtyRow row(int y, String text) => DirtyRow(
            y: y,
            runs: [
              TerminalRun(
                startCol: 0,
                colSpan: text.length,
                text: text,
                fgArgb: 0xFFE6EAF0,
                bgArgb: 0xFF0C0E12,
                flags: 0,
                isWide: false,
              ),
            ],
          );
      TerminalSnapshot snap(List<String> lines, int x, int y) => TerminalSnapshot(
            cols: 30,
            rows: lines.length,
            defaultFgArgb: 0xFFE6EAF0,
            defaultBgArgb: 0xFF0C0E12,
            cursor: CursorSnapshot(x: x, y: y, visible: true, style: 1),
            dirtyRows: [for (var i = 0; i < lines.length; i++) row(i, lines[i])],
            fullRedraw: true,
            title: '',
            altScreen: false,
            bracketedPaste: false,
            appCursorKeys: false,
          );
      final rule = '─' * 30;
      final box = ['answer', rule, '> one two', '  three', rule, 'status'];
      final vm = TerminalViewModel()..applySnapshot(snap(box, 7, 3));
      final keys = <(int, int)>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 480,
              height: 320,
              child: TerminalCanvasWidget(
                viewModel: vm,
                fontSize: 13.0,
                onGridSizeChanged: (_, _) {},
                onTap: () {},
                onScrollLines: (_) {},
                onArrowKeys: (right, down) => keys.add((right, down)),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final metrics = TerminalCellMetrics.measure(
        fontSize: 13.0,
        devicePixelRatio: tester.view.devicePixelRatio,
      );
      final origin = tester.getTopLeft(find.byType(TerminalCanvasWidget));
      Future<void> tapCell(int r, int c) async {
        await tester.tapAt(
          origin + Offset(metrics.cellWidth * (c + 0.5), metrics.cellHeight * (r + 0.5)),
        );
        await tester.pump();
      }

      // Same row: straight there. Past the end of the text: nowhere, the cursor is at its end.
      await tapCell(3, 4);
      expect(keys, [(-3, 0)]);
      await tapCell(3, 20);
      expect(keys, hasLength(1));
      // Another row of the box: up first, then sideways from where the program put the cursor.
      keys.clear();
      await tapCell(2, 8);
      expect(keys, [(0, -1)]);
      // The keyboard opening redraws the box lower down: the row is counted from its rule.
      vm.applySnapshot(snap(['', '', ...box], 6, 4));
      expect(keys, [(0, -1), (2, 0)]);
      vm.applySnapshot(snap(box, 7, 3));
      // The indent of a wrapped line is not text: one step more would leave the line.
      keys.clear();
      await tapCell(3, 0);
      expect(keys, [(-5, 0)]);
      // A second tap replaces the first: its sideways keys are not sent late.
      keys.clear();
      await tapCell(2, 8);
      await tapCell(3, 4);
      vm.applySnapshot(snap(box, 6, 2));
      expect(keys, [(0, -1), (-3, 0)]);
      vm.applySnapshot(snap(box, 7, 3));
      // Outside the box an up key would recall history, so a tap there presses nothing.
      keys.clear();
      await tapCell(0, 2);
      await tapCell(5, 2);
      expect(keys, isEmpty);
      // Faint text after the cursor is a suggestion, and a right key into it would accept it.
      TerminalRun run(int col, String text, int flags) => TerminalRun(
            startCol: col,
            colSpan: text.length,
            text: text,
            fgArgb: 0xFFE6EAF0,
            bgArgb: 0xFF0C0E12,
            flags: flags,
            isWide: false,
          );
      vm.applySnapshot(snap(['answer', rule, '> one', '', rule, 'status'], 5, 2));
      vm.gridRows[2] = [run(0, '> one', 0), run(5, ' and two', kRunFlagFaint)];
      vm.gridRows[3] = [run(2, 'three', kRunFlagFaint)];
      await tapCell(2, 9);
      await tapCell(2, 20);
      await tapCell(3, 4);
      expect(keys, isEmpty);
      await tapCell(2, 3);
      expect(keys, [(-2, 0)]);
      // Nor does a tap on the mark of an empty prompt press a left key.
      keys.clear();
      vm.applySnapshot(snap(['answer', rule, '❯ ', rule, 'status'], 2, 2));
      await tapCell(2, 0);
      expect(keys, isEmpty);
      // An empty first line is still a line of the text.
      vm.applySnapshot(snap(['answer', rule, '❯ ', '  two', rule, 'status'], 5, 3));
      await tapCell(2, 4);
      expect(keys, [(0, -1)]);
    },
  );

  test(
    'A link attached to a label is tappable and asks to show its address first',
    () {
      DirtyRow row(int y, String text, List<RowLink> links) => DirtyRow(
            y: y,
            runs: [
              TerminalRun(
                startCol: 0,
                colSpan: text.length,
                text: text,
                fgArgb: 0xFFE6EAF0,
                bgArgb: 0xFF0C0E12,
                flags: 0,
                isWide: false,
              ),
            ],
            links: links,
          );
      final vm = TerminalViewModel();
      vm.applySnapshot(
        TerminalSnapshot(
          cols: 40,
          rows: 4,
          defaultFgArgb: 0xFFE6EAF0,
          defaultBgArgb: 0xFF0C0E12,
          cursor: const CursorSnapshot(x: 0, y: 0, visible: true, style: 1),
          dirtyRows: [
            row(0, 'go docs now', const [
              RowLink(startCol: 3, endCol: 6, uri: 'https://example.com/x'),
            ]),
            // The text is the address itself: opens directly, as before.
            row(1, 'see https://nullhex.io/a', const [
              RowLink(startCol: 4, endCol: 23, uri: 'https://nullhex.io/a'),
            ]),
            // A label that looks like another address: the real target wins and is shown.
            row(2, 'https://good.example/', const [
              RowLink(startCol: 0, endCol: 20, uri: 'https://evil.example/'),
            ]),
            // Not a web address: not a link on a phone.
            row(3, 'README.md', const [
              RowLink(startCol: 0, endCol: 8, uri: 'file:///home/x/README.md'),
            ]),
          ],
          fullRedraw: true,
          title: '',
          altScreen: false,
          bracketedPaste: false,
          appCursorKeys: false,
        ),
      );
      expect(vm.urlAt(0, 4)?.url, equals('https://example.com/x'));
      expect(vm.urlAt(0, 4)?.showAddress, isTrue);
      expect(vm.urlAt(0, 1), isNull);
      expect(vm.urlAt(1, 10)?.showAddress, isFalse);
      expect(vm.urlAt(2, 5)?.url, equals('https://evil.example/'));
      expect(vm.urlAt(2, 5)?.showAddress, isTrue);
      expect(vm.urlAt(3, 2), isNull);
    },
  );

  test(
    'A link an agent TUI wrapped onto an indented row opens whole from either row',
    () {
      DirtyRow row(int y, String text) => DirtyRow(
            y: y,
            runs: [
              TerminalRun(
                startCol: 0,
                colSpan: text.length,
                text: text,
                fgArgb: 0xFFE6EAF0,
                bgArgb: 0xFF0C0E12,
                flags: 0,
                isWide: false,
              ),
            ],
          );
      final vm = TerminalViewModel();
      vm.applySnapshot(
        TerminalSnapshot(
          cols: 28,
          rows: 4,
          defaultFgArgb: 0xFFE6EAF0,
          defaultBgArgb: 0xFF0C0E12,
          cursor: const CursorSnapshot(x: 0, y: 0, visible: true, style: 1),
          dirtyRows: [
            row(0, '● see https://example.com/aa'),
            row(1, '  bb/cc?x=1 then text       '),
            // Text that merely reaches the edge is not joined to an indented next row.
            row(2, '  plain words reach the edge'),
            row(3, '  https://nullhex.io/x      '),
          ],
          fullRedraw: true,
          title: '',
          altScreen: false,
          bracketedPaste: false,
          appCursorKeys: false,
        ),
      );
      expect(vm.urlAt(0, 10)?.url, equals('https://example.com/aabb/cc?x=1'));
      expect(vm.urlAt(1, 4)?.url, equals('https://example.com/aabb/cc?x=1'));
      expect(vm.urlAt(1, 14), isNull);
      expect(vm.urlAt(3, 6)?.url, equals('https://nullhex.io/x'));
    },
  );

  test(
    'TerminalViewModel handles wrapped multi-row URLs, box-border stripping, IPv6 literals, and grapheme-aligned combining marks',
    () {
      final vm = TerminalViewModel();
      vm.applySnapshot(
        const TerminalSnapshot(
          cols: 24,
          rows: 6,
          defaultFgArgb: 0xFFE6EAF0,
          defaultBgArgb: 0xFF0C0E12,
          cursor: CursorSnapshot(x: 0, y: 0, visible: true, style: 1),
          dirtyRows: [
            // Soft-wrapped URL crossing row 0 col 23 -> row 1 col 0
            DirtyRow(
              y: 0,
              runs: [
                TerminalRun(
                  startCol: 0,
                  colSpan: 24,
                  text: 'go https://nullhex.io/ab',
                  fgArgb: 0xFFE6EAF0,
                  bgArgb: 0xFF0C0E12,
                  flags: 0,
                  isWide: false,
                ),
              ],
            ),
            DirtyRow(
              y: 1,
              runs: [
                TerminalRun(
                  startCol: 0,
                  colSpan: 12,
                  text: 'cdef/login ok',
                  fgArgb: 0xFFE6EAF0,
                  bgArgb: 0xFF0C0E12,
                  flags: 0,
                  isWide: false,
                ),
              ],
            ),
            // Box border around URL must not be included in detected URL
            DirtyRow(
              y: 2,
              runs: [
                TerminalRun(
                  startCol: 0,
                  colSpan: 22,
                  text: '│http://[::1]:8080/ok│',
                  fgArgb: 0xFFE6EAF0,
                  bgArgb: 0xFF0C0E12,
                  flags: 0,
                  isWide: false,
                ),
              ],
            ),
            // Multi-codepoint narrow grapheme '⚠️' (U+26A0 + U+FE0F) must occupy 1 cell, not 2
            DirtyRow(
              y: 3,
              runs: [
                TerminalRun(
                  startCol: 0,
                  colSpan: 22,
                  text: '⚠️ https://a.co/x',
                  fgArgb: 0xFFE6EAF0,
                  bgArgb: 0xFF0C0E12,
                  flags: 0,
                  isWide: false,
                ),
              ],
            ),
            // A list of links: the first ends exactly in the last column
            DirtyRow(
              y: 4,
              runs: [
                TerminalRun(
                  startCol: 0,
                  colSpan: 24,
                  text: 'https://a.example/aaaaaa',
                  fgArgb: 0xFFE6EAF0,
                  bgArgb: 0xFF0C0E12,
                  flags: 0,
                  isWide: false,
                ),
              ],
            ),
            DirtyRow(
              y: 5,
              runs: [
                TerminalRun(
                  startCol: 0,
                  colSpan: 19,
                  text: 'https://b.example/b',
                  fgArgb: 0xFFE6EAF0,
                  bgArgb: 0xFF0C0E12,
                  flags: 0,
                  isWide: false,
                ),
              ],
            ),
          ],
          fullRedraw: true,
          title: '',
          altScreen: false,
          bracketedPaste: false,
          appCursorKeys: false,
        ),
      );

      // Tapping EITHER row 0 or row 1 of the wrapped URL returns the complete un-truncated URL!
      expect(vm.urlAt(0, 6)?.url, equals('https://nullhex.io/abcdef/login'));
      expect(vm.urlAt(1, 4)?.url, equals('https://nullhex.io/abcdef/login'));
      // Box border stripped and IPv6 literal preserved!
      expect(vm.urlAt(2, 5)?.url, equals('http://[::1]:8080/ok'));
      // Combining mark '⚠️' occupies col 0, space at col 1, URL starts at col 2!
      final row3 = vm.urlsInRow(3);
      expect(row3.length, equals(1));
      expect(row3.first.startCol, equals(2));
      expect(row3.first.url, equals('https://a.co/x'));
      expect(vm.urlAt(4, 3)?.url, equals('https://a.example/aaaaaa'));
      expect(vm.urlAt(5, 3)?.url, equals('https://b.example/b'));
    },
  );

  test(
    'FlutterTextInputAdapter autocorrect handles space-introducing Return and mid-word cursor move without duplication',
    () {
      final adapter = FlutterTextInputAdapter(isIOS: false);
      final sent = <List<int>>[];
      adapter.attach(
        onBytes: sent.add,
        onStateChanged: () {},
        isBracketedPaste: () => true,
        isAppCursorKeys: () => false,
      );
      adapter.setAutocorrect(true);

      // 1) "alot" -> iOS autocorrects to "a lot\n" on Return: emits minimal diff + CR (NOT bracketed paste!)
      adapter.updateEditingValue(_acv('alot'));
      sent.clear();
      adapter.updateEditingValue(_acv('a lot\n'));
      expect(
        sent,
        equals([[0x7f, 0x7f, 0x7f, 0x20, 0x6c, 0x6f, 0x74, 0x0d]]),
      );

      // 2) Typing "abc", moving cursor left via Spacebar swipe, then typing "x" must NOT re-send "abc"!
      sent.clear();
      adapter.updateEditingValue(_acv('abc'));
      sent.clear();
      // Cursor moves 1 left (offset 19 -> 18) while text stays unchanged
      adapter.updateEditingValue(_acv('abc', caret: 18));
      expect(sent, equals([utf8.encode('\x1b[D')]));
      // Next keystroke arrives on reset buffer -> emits ONLY 'x', never 'abc'!
      sent.clear();
      adapter.updateEditingValue(_acv('x'));
      expect(sent, equals([utf8.encode('x')]));

      adapter.detach();
    },
  );

  testWidgets(
    'Keyboard open keeps bottom output visible in Raw VT/Chat and keeps session Pin menu above keyboard',
    (tester) async {
      // 1) Raw VT: 40-row grid inside a 192px viewport (12 rows visible):
      //    - keyboard closed -> stays top-aligned (0) so TUI headers are never hidden
      //    - keyboard open   -> anchors to bottom row 35 (offset 24) above keyboard!
      final vm = TerminalViewModel();
      vm.applySnapshot(
        TerminalSnapshot(
          cols: 60,
          rows: 40,
          defaultFgArgb: 0xFFE6EAF0,
          defaultBgArgb: 0xFF0C0E12,
          cursor: const CursorSnapshot(x: 4, y: 35, visible: false, style: 1),
          dirtyRows: [
            for (var r = 0; r <= 35; r++)
              DirtyRow(
                y: r,
                runs: [
                  TerminalRun(
                    startCol: 0,
                    colSpan: 12,
                    text: 'line $r prompt',
                    fgArgb: 0xFFE6EAF0,
                    bgArgb: 0xFF0C0E12,
                    flags: 0,
                    isWide: false,
                  ),
                ],
              ),
          ],
          fullRedraw: true,
          title: '',
          altScreen: false,
          bracketedPaste: false,
          appCursorKeys: false,
        ),
      );
      expect(
        TerminalPainter.computeVisibleRowOffset(
          viewModel: vm,
          cellHeight: 16.0,
          viewportHeight: 192.0,
          anchorBottomOnOverflow: false,
        ),
        equals(0),
      );
      expect(
        TerminalPainter.computeVisibleRowOffset(
          viewModel: vm,
          cellHeight: 16.0,
          viewportHeight: 192.0,
          anchorBottomOnOverflow: true,
        ),
        equals(24),
      );

      // 2) Chat View: scroll up into history, then open keyboard (viewInsets.bottom rises) -> auto-scrolls to 0.0!
      final tmp = Directory.systemTemp.createTempSync('rawtty_kb_scroll_');
      addTearDown(() {
        deleteTemp(tmp);
      });
      final store = AppStateStore(vault: InMemoryNativeVault(tmp.path));
      await tester.runAsync(() => store.load());
      final router = DeepLinkRouter();
      final push = PushService(deepLinkRouter: router);
      final controller = HostController(store: store, pushService: push);

      controller.debugSeedSession(
        connectionState: 'connected',
        selectedTerminalId: 't1',
        terminals: [
          _term(
            address: 't1',
            name: 'claude',
            reported: true,
            statusState: 'done',
            turn: 3,
          ),
        ],
      );
      controller.terminalViewModel.applySnapshot(
        TerminalSnapshot(
          cols: 60,
          rows: 45,
          defaultFgArgb: 0xFFE6EAF0,
          defaultBgArgb: 0xFF0C0E12,
          cursor: const CursorSnapshot(x: 0, y: 44, visible: true, style: 1),
          dirtyRows: [
            for (var i = 0; i < 45; i++)
              DirtyRow(
                y: i,
                runs: [
                  TerminalRun(
                    startCol: 0,
                    colSpan: 24,
                    text: i % 3 == 0
                        ? ''
                        : (i % 3 == 1 ? '> prompt number $i' : 'response line number $i'),
                    fgArgb: 0xFFE6EAF0,
                    bgArgb: 0xFF0C0E12,
                    flags: 0,
                    isWide: false,
                  ),
                ],
              ),
          ],
          fullRedraw: true,
          title: '',
          altScreen: false,
          bracketedPaste: false,
          appCursorKeys: false,
        ),
      );

      final kbInset = ValueNotifier<double>(0.0);
      addTearDown(kbInset.dispose);

      await tester.pumpWidget(
        ValueListenableBuilder<double>(
          valueListenable: kbInset,
          builder: (context, inset, _) => MaterialApp(
            home: MediaQuery(
              data: MediaQueryData(
                size: const Size(390, 640),
                viewInsets: EdgeInsets.only(bottom: inset),
              ),
              child: Scaffold(
                body: ChatActivityView(
                  store: store,
                  controller: controller,
                  onSwitchToVt: () {},
                  onBackToSessions: () {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Scroll up into history so ScrollPosition moves well away from 0.0 (bottom).
      final listFinder = find.byType(ListView).first;
      final scrollableState = tester.state<ScrollableState>(
        find.descendant(of: listFinder, matching: find.byType(Scrollable)),
      );
      expect(scrollableState.position.pixels, equals(0.0));
      await tester.drag(listFinder, const Offset(0, 320));
      await tester.pumpAndSettle();
      expect(scrollableState.position.pixels, greaterThan(100.0));

      // Soft keyboard comes out (viewInsets.bottom rises to 260, a few dp a frame) ->
      // auto-scrolls to 0.0 (bottom)!
      for (var inset = 20.0; inset <= 260.0; inset += 20.0) {
        kbInset.value = inset;
        await tester.pump(const Duration(milliseconds: 16));
      }
      await tester.pumpAndSettle();
      expect(scrollableState.position.pixels, equals(0.0));
      expect(find.textContaining('response line number 44'), findsOneWidget);

      // 3) Long-holding a session tile while keyboard is open (viewInsets.bottom = 260)
      //    positions Pin Session menu strictly ABOVE the keyboard!
      await tester.runAsync(() async {
        await store.upsertHost(
          const SavedHost(
            id: 'h1',
            name: 'devbox',
            routes: ['192.0.2.10:22'],
            username: 'dev',
            hostKeyPins: ['SHA256:abc'],
            remoteCommand: 'herdr-core connect',
            sshKeyRef: 'k1',
            deviceId: 'd1',
          ),
        );
      });
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(390, 800),
              viewInsets: EdgeInsets.only(bottom: 260),
            ),
            child: Scaffold(
              body: SessionSidebar(
                store: store,
                controller: controller,
                onSelectTerminal: (_) {},
                onOpenQrPair: () {},
                onOpenManualHost: ([_]) {},
                onOpenPushDrawer: () {},
                onOpenSettings: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.longPress(find.text('claude'));
      await tester.pumpAndSettle();
      expect(find.text('Pin Session'), findsOneWidget);
      final pinRect = tester.getRect(find.text('Pin Session'));
      // Must be strictly above the 260px keyboard area (800 - 260 = 540)!
      expect(pinRect.bottom, lessThanOrEqualTo(540.0));

      controller.dispose();
      push.dispose();
      router.dispose();
      store.dispose();
    },
  );

  testWidgets(
    'TerminalCanvasWidget slow drag lift does not fling and fast swipes retain deep scrollback reach',
    (tester) async {
      final scrolls = <int>[];
      await _pumpScrollCanvas(tester, scrolls);

      // ~180 px/s lift is below the 220 px/s deadzone: scrolling stops with the finger.
      await tester.timedDrag(
        find.byType(TerminalCanvasWidget),
        const Offset(0, 180),
        const Duration(seconds: 1),
      );
      final atLift = scrolls.length;
      expect(atLift, greaterThan(0));
      await tester.pump(const Duration(milliseconds: 400));
      expect(scrolls.length, equals(atLift));

      // Fast flick (4500 px/s) still reaches deep scrollback smoothly.
      scrolls.clear();
      await tester.fling(find.byType(TerminalCanvasWidget), const Offset(0, 140), 4500);
      final fastLift = _absSum(scrolls);
      await tester.pumpAndSettle();
      final fastGlide = _absSum(scrolls) - fastLift;
      expect(fastGlide, greaterThan(30));
    },
  );

  testWidgets(
    'TerminalCanvasWidget medium swipe glides smoothly and pointer down stops it',
    (tester) async {
      final scrolls = <int>[];
      await _pumpScrollCanvas(tester, scrolls);
      final canvas = find.byType(TerminalCanvasWidget);

      await tester.fling(canvas, const Offset(0, 140), 1200);
      final atLift = _absSum(scrolls);
      await tester.pumpAndSettle();
      final glide = _absSum(scrolls) - atLift;
      expect(glide, inInclusiveRange(4, 24));

      await tester.fling(canvas, const Offset(0, 140), 1200);
      await tester.pump(const Duration(milliseconds: 100));
      final gesture = await tester.startGesture(tester.getCenter(canvas));
      final stopped = _absSum(scrolls);
      await tester.pump(const Duration(milliseconds: 200));
      expect(_absSum(scrolls), equals(stopped));
      await gesture.up();
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'FlutterTextInputAdapter keeps a dictated phrase when iOS swaps in its final form before Return',
    (tester) async {
      final calls = <MethodCall>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.textInput,
        (call) async {
          calls.add(call);
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.textInput, null),
      );
      final sent = <int>[];
      final adapter = FlutterTextInputAdapter(isIOS: true);
      adapter.attach(
        onBytes: sent.addAll,
        onStateChanged: () {},
        isBracketedPaste: () => false,
        isAppCursorKeys: () => false,
      );
      adapter.setAutocorrect(true);
      adapter.showKeyboard();

      // As traced on an iPhone when Return ends dictation: the phrase is taken out, put back
      // 1 ms later, and the newline follows.
      const phrase = "okay, so I am here just dictating. I don't know if that's";
      adapter.updateEditingValue(_acv(phrase, ios: true));
      calls.clear();
      adapter.updateEditingValue(_acv('', ios: true));
      // A state sent now would reach iOS after the phrase is back and wipe it there.
      expect(calls.where((c) => c.method == 'TextInput.setEditingState'), isEmpty);
      adapter.updateEditingValue(_acv(phrase, ios: true));
      // The unchanged phrase is not deleted and typed again in the terminal.
      expect(utf8.decode(sent), equals(phrase));
      adapter.performAction(TextInputAction.newline);
      adapter.updateEditingValue(_acv('$phrase\n', ios: true));
      expect(utf8.decode(sent), equals('$phrase\r'));

      // A word that stays deleted leaves the terminal after the 50 ms hold...
      sent.clear();
      adapter.updateEditingValue(_acv('hello', ios: true));
      adapter.updateEditingValue(_acv('', ios: true));
      expect(utf8.decode(sent), equals('hello'));
      await tester.pump(const Duration(milliseconds: 50));
      expect(sent.sublist(5), equals(List.filled(5, 0x7f)));

      // ...or at once, ahead of any other key.
      sent.clear();
      adapter.updateEditingValue(_acv('hello', ios: true));
      adapter.updateEditingValue(_acv('', ios: true));
      adapter.sendSpecialKey(TerminalSpecialKey.tab);
      expect(sent.sublist(5), equals([...List.filled(5, 0x7f), 0x09]));
      adapter.detach();
    },
  );

  testWidgets(
    'FlutterTextInputAdapter publishes in-screen iOS selection rects, refreshes raw-mode rects, and safely toggles autocorrect',
    (tester) async {
      final calls = <MethodCall>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.textInput,
        (call) async {
          calls.add(call);
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.textInput, null),
      );
      List<List<num>> lastRects() {
        final c = calls.lastWhere((c) => c.method == 'TextInput.setSelectionRects');
        return (c.arguments as List)
            .map((r) => (r as List).cast<num>())
            .toList();
      }

      final adapter = FlutterTextInputAdapter(isIOS: true);
      adapter.attach(
        onBytes: (_) {},
        onStateChanged: () {},
        isBracketedPaste: () => false,
        isAppCursorKeys: () => false,
      );
      adapter.showKeyboard();

      // Raw mode: 32 sentinel units inside iPhone screen bounds, caret at x = 180, y = 160.
      var rects = lastRects();
      expect(rects.length, equals(32));
      expect(rects[15].sublist(0, 4), equals([172, 160, 8, 20]));
      expect(rects[16][0], equals(180));
      expect(rects[16][1], equals(160));

      // Raw-mode keystroke resets sentinel and busts TextInputConnection's listEquals cache
      // so native FlutterTextInputView._selectionRects never leaks past 32 entries.
      calls.clear();
      final pre = '\u200B' * 16;
      adapter.updateEditingValue(
        TextEditingValue(
          text: '${pre}a$pre',
          selection: const TextSelection.collapsed(offset: 17),
        ),
      );
      expect(
        calls.where((c) => c.method == 'TextInput.setSelectionRects').length,
        equals(1),
      );
      expect(lastRects().length, equals(32));

      // iOS ignores updateConfig: close stale connection WITHOUT popping keyboard over Settings.
      calls.clear();
      adapter.setAutocorrect(true);
      final closeMethods = calls.map((c) => c.method).toList();
      expect(closeMethods, contains('TextInput.clearClient'));
      expect(closeMethods, isNot(contains('TextInput.updateConfig')));
      expect(closeMethods, isNot(contains('TextInput.show')));
      expect(adapter.isAttached, isFalse);

      // Next tap on VT attaches fresh with autocorrect enabled and inline prediction off.
      calls.clear();
      adapter.showKeyboard();
      final cfg =
          (calls.firstWhere((c) => c.method == 'TextInput.setClient').arguments
                  as List)[1]
              as Map;
      expect(cfg['autocorrect'], isTrue);
      expect(cfg['enableSuggestions'], isTrue);
      expect(cfg['enableInlinePrediction'], isNot(isTrue));
      expect(adapter.isAttached, isTrue);

      // iOS autocorrect buffer: 16 leading ASCII spaces, no trailing pad, caret at end (180, 160).
      final edit =
          calls.lastWhere((c) => c.method == 'TextInput.setEditingState').arguments
              as Map;
      expect(edit['text'], equals(' ' * 16));
      expect(edit['selectionBase'], equals(16));
      rects = lastRects();
      expect(rects.length, equals(16));
      expect(rects[15][0], equals(172));
      expect(rects[15][2], equals(8));
      expect(rects[15][3], equals(20));

      // Long 40-char word in iOS autocorrect mode still centers caret at x = 180 (inside 360 pt box).
      final longWord = 'a' * 40;
      adapter.updateEditingValue(
        TextEditingValue(
          text: '${' ' * 16}$longWord',
          selection: const TextSelection.collapsed(offset: 56),
        ),
      );
      rects = lastRects();
      expect(rects.length, equals(56));
      final lastRectRight = rects.last[0] + rects.last[2];
      expect(lastRectRight, closeTo(180.0, 0.5));
      expect(rects.first[0], closeTo(8.0, 0.5));

      // Android updates config in-place via TextInput.updateConfig without closing/reopening.
      adapter.detach();
      final androidAdapter = FlutterTextInputAdapter(isIOS: false);
      androidAdapter.attach(
        onBytes: (_) {},
        onStateChanged: () {},
        isBracketedPaste: () => false,
        isAppCursorKeys: () => false,
      );
      androidAdapter.showKeyboard();
      calls.clear();
      androidAdapter.setAutocorrect(true);
      final androidMethods = calls.map((c) => c.method).toList();
      expect(androidMethods, contains('TextInput.updateConfig'));
      expect(androidMethods, isNot(contains('TextInput.clearClient')));
      expect(androidAdapter.isAttached, isTrue);
      androidAdapter.detach();
    },
  );

  test(
    'FlutterTextInputAdapter iOS autocorrect handles autocorrect, deletes, paste, double-space and floating cursor safely',
    () {
      final sent = <List<int>>[];
      final adapter = FlutterTextInputAdapter(isIOS: true);
      adapter.attach(
        onBytes: sent.add,
        onStateChanged: () {},
        isBracketedPaste: () => true,
        isAppCursorKeys: () => false,
      );
      adapter.setAutocorrect(true);
      TextEditingValue v(String body) => _acv(body, ios: true);

      // "teh" -> iOS autocorrects to "the " on Space.
      adapter.updateEditingValue(v('teh'));
      expect(sent.last, equals(utf8.encode('teh')));
      sent.clear();
      adapter.updateEditingValue(v('the '));
      expect(sent, equals([[0x7f, 0x7f, 0x68, 0x65, 0x20]]));

      // Literal Space on the empty buffer.
      sent.clear();
      adapter.updateEditingValue(
        TextEditingValue(
          text: ' ' * 17,
          selection: const TextSelection.collapsed(offset: 17),
        ),
      );
      expect(sent, equals([[0x20]]));

      // Backspace on the empty buffer emits ONE DEL, never 16 phantom ones.
      sent.clear();
      adapter.updateEditingValue(
        TextEditingValue(
          text: ' ' * 15,
          selection: const TextSelection.collapsed(offset: 15),
        ),
      );
      expect(sent, equals([[0x7f]]));
      sent.clear();
      adapter.updateEditingValue(const TextEditingValue(text: ''));
      expect(sent, equals([[0x7f]]));

      // Select-All + Delete only undoes the echoed word (0 phantom DELs).
      adapter.updateEditingValue(v('abc'));
      sent.clear();
      adapter.updateEditingValue(const TextEditingValue(text: ''));
      expect(sent, equals([[0x7f, 0x7f, 0x7f]]));

      // Held Backspace deleting buffered "a" + 2 pad spaces emits 1 + 2 = 3 DELs.
      adapter.updateEditingValue(v('a'));
      sent.clear();
      adapter.updateEditingValue(
        TextEditingValue(
          text: ' ' * 14,
          selection: const TextSelection.collapsed(offset: 14),
        ),
      );
      expect(sent.expand((e) => e).toList(), equals([0x7f, 0x7f, 0x7f]));

      // Double-space-to-period rewrites the last pad space into ". ".
      sent.clear();
      adapter.updateEditingValue(
        TextEditingValue(
          text: '${' ' * 15}. ',
          selection: const TextSelection.collapsed(offset: 17),
        ),
      );
      expect(sent, equals([[0x7f], utf8.encode('. ')]));

      // Full-buffer replacement / Select-All + Paste sends 0 phantom DELs and uses bracketed paste.
      sent.clear();
      adapter.updateEditingValue(
        const TextEditingValue(
          text: 'echo 1\necho 2',
          selection: TextSelection.collapsed(offset: 13),
        ),
      );
      expect(
        utf8.decode(sent.expand((e) => e).toList()),
        equals('\x1b[200~echo 1\recho 2\x1b[201~'),
      );

      // Floating cursor ignores mid-drag selection updates (no duplicate "hello") and emits arrows.
      sent.clear();
      adapter.updateEditingValue(v('hello'));
      sent.clear();
      adapter.updateFloatingCursor(
        RawFloatingCursorPoint(
          state: FloatingCursorDragState.Start,
          offset: Offset.zero,
        ),
      );
      // Simulated iOS 2-finger selection update while drag is active must NOT re-emit "hello"!
      adapter.updateEditingValue(
        TextEditingValue(
          text: '${' ' * 16}hello',
          selection: const TextSelection(baseOffset: 18, extentOffset: 21),
        ),
      );
      adapter.updateFloatingCursor(
        RawFloatingCursorPoint(
          state: FloatingCursorDragState.Update,
          offset: const Offset(-25, 0),
        ),
      );
      adapter.updateFloatingCursor(
        RawFloatingCursorPoint(state: FloatingCursorDragState.End),
      );
      expect(sent, equals([utf8.encode('\x1b[D'), utf8.encode('\x1b[D')]));
      sent.clear();
      adapter.updateEditingValue(v('x'));
      expect(sent, equals([utf8.encode('x')]));

      // Switching autocorrect flushes any active composing text instead of silently dropping it.
      adapter.setAutocorrect(false);
      sent.clear();
      adapter.updateEditingValue(
        TextEditingValue(
          text: '${'\u200B' * 16}ni${'\u200B' * 16}',
          selection: const TextSelection.collapsed(offset: 18),
          composing: const TextRange(start: 16, end: 18),
        ),
      );
      expect(sent, isEmpty);
      adapter.setAutocorrect(true);
      expect(sent, equals([utf8.encode('ni')]));
      adapter.detach();
    },
  );

  test(
    'FlutterTextInputAdapter Android autocorrect uses 16+16 spaces for autocorrect, backspace and spacebar swipe',
    () {
      final sent = <List<int>>[];
      final adapter = FlutterTextInputAdapter(isIOS: false);
      adapter.attach(
        onBytes: sent.add,
        onStateChanged: () {},
        isBracketedPaste: () => false,
        isAppCursorKeys: () => false,
      );
      adapter.setAutocorrect(true);

      // Backspace on the empty 32-space buffer emits ONE DEL.
      adapter.updateEditingValue(
        TextEditingValue(
          text: ' ' * 31,
          selection: const TextSelection.collapsed(offset: 15),
        ),
      );
      expect(sent, equals([[0x7f]]));

      // Literal Space on the empty buffer.
      sent.clear();
      adapter.updateEditingValue(
        TextEditingValue(
          text: ' ' * 33,
          selection: const TextSelection.collapsed(offset: 17),
        ),
      );
      expect(sent, equals([[0x20]]));

      // Spacebar swipe left to offset 14, then typing 'x' at offset 14 must emit ONLY 'x'
      // (no phantom DEL and no stray trailing space!).
      sent.clear();
      adapter.updateEditingValue(
        TextEditingValue(
          text: ' ' * 32,
          selection: const TextSelection.collapsed(offset: 14),
        ),
      );
      expect(sent, equals([utf8.encode('\x1b[D'), utf8.encode('\x1b[D')]));
      sent.clear();
      adapter.updateEditingValue(
        TextEditingValue(
          text: '${' ' * 14}x${' ' * 18}',
          selection: const TextSelection.collapsed(offset: 15),
        ),
      );
      expect(sent, equals([utf8.encode('x')]));
      adapter.updateEditingValue(
        TextEditingValue(
          text: '${' ' * 14}x ${' ' * 18}',
          selection: const TextSelection.collapsed(offset: 16),
        ),
      );

      // Spacebar swipe right to offset 18, then typing 'y' at offset 18 emits ONLY 'y' (no stray leading space!).
      sent.clear();
      adapter.updateEditingValue(
        TextEditingValue(
          text: ' ' * 32,
          selection: const TextSelection.collapsed(offset: 18),
        ),
      );
      expect(sent, equals([utf8.encode('\x1b[C'), utf8.encode('\x1b[C')]));
      sent.clear();
      adapter.updateEditingValue(
        TextEditingValue(
          text: '${' ' * 18}y${' ' * 14}',
          selection: const TextSelection.collapsed(offset: 19),
        ),
      );
      expect(sent, equals([utf8.encode('y')]));
      adapter.updateEditingValue(
        TextEditingValue(
          text: '${' ' * 18}y ${' ' * 14}',
          selection: const TextSelection.collapsed(offset: 20),
        ),
      );

      // "teh" -> "the " even when IME swallowed a trailing pad space and selection is non-collapsed.
      sent.clear();
      adapter.updateEditingValue(_acv('teh'));
      sent.clear();
      adapter.updateEditingValue(
        TextEditingValue(
          text: '${' ' * 16}the ${' ' * 15}',
          selection: const TextSelection(baseOffset: 16, extentOffset: 20),
        ),
      );
      expect(sent, equals([[0x7f, 0x7f, 0x68, 0x65, 0x20]]));
      adapter.detach();
    },
  );

  test(
    'FlutterTextInputAdapter iOS Return does not duplicate Enter or re-paste the last buffered word',
    () {
      // Exact UIKit sequence on iOS when inputAction == TextInputAction.newline:
      // shouldChangeTextInRange: fires performAction(newline) AND returns YES,
      // so UIKit immediately calls insertText:@"\n" -> updateEditingValue(text + "\n").
      final sent = <List<int>>[];
      final ios = FlutterTextInputAdapter(isIOS: true);
      ios.attach(
        onBytes: sent.add,
        onStateChanged: () {},
        isBracketedPaste: () => true,
        isAppCursorKeys: () => false,
      );
      ios.setAutocorrect(true);

      ios.updateEditingValue(_acv('terminal', ios: true));
      expect(sent, equals([utf8.encode('terminal')]));
      sent.clear();

      ios.performAction(TextInputAction.newline);
      ios.updateEditingValue(_acv('terminal\n', ios: true));
      // Must emit a single CR (0x0d) and NEVER bracketed-paste "terminal" back into the prompt.
      expect(sent, equals([[0x0d]]));
      expect(ios.currentTextEditingValue.text, equals(' ' * 16));

      // iOS autocorrect on Return ("termnal" -> "terminal\n") emits minimal diff + CR.
      sent.clear();
      ios.updateEditingValue(_acv('termnal', ios: true));
      sent.clear();
      ios.performAction(TextInputAction.newline);
      ios.updateEditingValue(_acv('terminal\n', ios: true));
      expect(sent, equals([[0x7f, 0x7f, 0x7f, 0x69, 0x6e, 0x61, 0x6c, 0x0d]]));
      expect(ios.currentTextEditingValue.text, equals(' ' * 16));

      // iOS raw mode Return also emits a single CR (not double Enter).
      sent.clear();
      ios.setAutocorrect(false);
      final pre = '\u200B' * 16;
      ios.performAction(TextInputAction.newline);
      ios.updateEditingValue(
        TextEditingValue(
          text: '$pre\n$pre',
          selection: const TextSelection.collapsed(offset: 17),
        ),
      );
      expect(sent, equals([[0x0d]]));
      ios.detach();

      // Android single-line IME fires performAction(newline) without insertText("\n").
      final androidSent = <List<int>>[];
      final android = FlutterTextInputAdapter(isIOS: false);
      android.attach(
        onBytes: androidSent.add,
        onStateChanged: () {},
        isBracketedPaste: () => true,
        isAppCursorKeys: () => false,
      );
      android.setAutocorrect(true);
      android.updateEditingValue(_acv('terminal'));
      androidSent.clear();
      android.performAction(TextInputAction.newline);
      expect(androidSent, equals([[0x0d]]));
      expect(android.currentTextEditingValue.text, equals(' ' * 32));
      android.detach();
    },
  );

  testWidgets(
    'Settings on the Duo cover screen puts Back and section jumps in the status strip',
    (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(466, 678);
      tester.view.viewPadding = const FakeViewPadding(right: 84, bottom: 20);
      tester.view.padding = const FakeViewPadding(right: 84, bottom: 20);
      addTearDown(tester.view.reset);
      final tmp = Directory.systemTemp.createTempSync('rawtty_settings_rail');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final store = AppStateStore(vault: InMemoryNativeVault(tmp.path));
      await tester.runAsync(store.load);

      await tester.pumpWidget(MaterialApp(home: SettingsScreen(store: store)));
      await tester.pumpAndSettle();

      // The top bar's Back gives way to the rail, which sits inside the 84 pt strip.
      expect(find.byTooltip('Back'), findsNothing);
      expect(tester.getTopLeft(find.text('Back')).dx, greaterThanOrEqualTo(382));
      expect(tester.getTopLeft(find.text('Keys')).dx, greaterThanOrEqualTo(382));

      await tester.tap(find.text('Keys'));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(find.text('TERMINAL & CONTROLS')).dy, lessThan(120));
    },
  );

  testWidgets(
    'iOS input view follows the terminal cursor so the autocorrect highlight sits on the word',
    (tester) async {
      final ios = FlutterTextInputAdapter(isIOS: true);
      ios.attach(
        onBytes: (_) {},
        onStateChanged: () {},
        isBracketedPaste: () => false,
        isAppCursorKeys: () => false,
      );
      ios.setAutocorrect(true);
      ios.showKeyboard();
      tester.testTextInput.log.clear();
      // Cursor cell at (100, 500), 7 x 13: the virtual caret at (180, 160) moves onto it.
      ios.setCursorRect(const Rect.fromLTWH(100, 500, 7, 13));
      final call = tester.testTextInput.log.singleWhere(
        (c) => c.method == 'TextInput.setEditableSizeAndTransform',
      );
      final m = ((call.arguments as Map)['transform'] as List).cast<double>();
      expect(m[12], -80.0);
      expect(m[13], 340.0);

      // A typed word gets one cell per character, ending at the caret, so the highlight iOS
      // draws from these rects covers the word and no more. The padding before it gives way.
      ios.updateEditingValue(
        TextEditingValue(
          text: '${' ' * 16}notification',
          selection: const TextSelection.collapsed(offset: 28),
        ),
      );
      final rects = (tester.testTextInput.log
              .lastWhere((c) => c.method == 'TextInput.setSelectionRects')
              .arguments as List)
          .map((r) => (r as List).cast<num>())
          .toList();
      expect(rects.length, 28);
      expect(rects[16].sublist(0, 4), [closeTo(96, 0.02), closeTo(160, 0.02), 7.0, 13.0]);
      expect(rects[27].sublist(0, 4), [closeTo(173, 0.02), closeTo(160, 0.02), 7.0, 13.0]);
      expect(rects[0][0], closeTo(8, 0.02));

      // During a space-bar drag iOS moves the selection; a cursor report then moves the view
      // only, and the rects stay as iOS has them.
      ios.updateFloatingCursor(
        RawFloatingCursorPoint(state: FloatingCursorDragState.Start, offset: Offset.zero),
      );
      ios.updateEditingValue(
        TextEditingValue(
          text: '${' ' * 16}notification',
          selection: const TextSelection.collapsed(offset: 20),
        ),
      );
      tester.testTextInput.log.clear();
      ios.setCursorRect(const Rect.fromLTWH(93, 500, 7, 13));
      expect(
        tester.testTextInput.log.map((c) => c.method),
        ['TextInput.setEditableSizeAndTransform'],
      );
      ios.detach();
    },
  );

  group('selection past the edge of the screen', () {
    // A view of 20 rows onto a history of 100 numbered lines.
    TerminalSnapshot at(int top, {int epoch = 7, String Function(int)? text}) => TerminalSnapshot(
          cols: 40,
          rows: 20,
          defaultFgArgb: 0xFFE6EAF0,
          defaultBgArgb: 0xFF0C0E12,
          cursor: const CursorSnapshot(x: 0, y: 0, visible: false, style: 1),
          dirtyRows: [
            for (var y = 0; y < 20; y++)
              DirtyRow(
                y: y,
                runs: [
                  TerminalRun(
                    startCol: 0,
                    colSpan: 8,
                    text: text?.call(top + y) ?? 'line ${100 + top + y}',
                    fgArgb: 0xFFE6EAF0,
                    bgArgb: 0xFF0C0E12,
                    flags: 0,
                    isWide: false,
                  ),
                ],
              ),
          ],
          fullRedraw: true,
          title: '',
          altScreen: false,
          bracketedPaste: false,
          appCursorKeys: false,
          historyTop: top,
          historyEpoch: epoch,
        );

    Future<(Offset, double)> pumpCanvas(
      WidgetTester tester,
      TerminalViewModel vm, {
      required void Function(int) onScrollHistory,
      List<List<int>>? copies,
      double height = 400,
    }) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 360,
                height: height,
                child: TerminalCanvasWidget(
                  viewModel: vm,
                  fontSize: 12,
                  onGridSizeChanged: (_, _) {},
                  onTap: () {},
                  onScrollLines: (_) {},
                  onScrollHistory: onScrollHistory,
                  onSelectionText: copies == null
                      ? null
                      : (epoch, startRow, startCol, endRow, endCol) async {
                          copies.add([epoch, startRow, startCol, endRow, endCol]);
                          throw 'too long';
                        },
                ),
              ),
            ),
          ),
        ),
      );
      final dpr = tester.view.devicePixelRatio;
      final cell = TerminalCellMetrics.measure(fontSize: 12, devicePixelRatio: dpr);
      return (tester.getTopLeft(find.byType(TerminalCanvasWidget)), cell.cellHeight);
    }

    testWidgets('dragging to the edge scrolls and extends until the finger lifts', (tester) async {
      final vm = TerminalViewModel()..applySnapshot(at(50));
      final scrolls = <int>[];
      final copies = <List<int>>[];
      // Shorter than the 20 rows, as with the keyboard open: rows 10 to 19 show.
      final cellH = TerminalCellMetrics.measure(
        fontSize: 12,
        devicePixelRatio: tester.view.devicePixelRatio,
      ).cellHeight;
      final (origin, _) = await pumpCanvas(
        tester,
        vm,
        height: cellH * 10,
        copies: copies,
        onScrollHistory: (n) {
          scrolls.add(n);
          vm.applySnapshot(at((vm.historyTop + n).clamp(0, 80)));
        },
      );

      // From "line" of number 65 (view row 5) up into the top row.
      final drag = await tester.startGesture(origin + Offset(4, cellH * 5.5));
      await tester.pump(const Duration(milliseconds: 600));
      await drag.moveTo(origin + Offset(4, cellH * 0.9));
      await tester.pump(const Duration(milliseconds: 800));
      expect(scrolls, isNotEmpty);
      expect(scrolls.every((n) => n == -1), isTrue);
      // Deeper is faster.
      await drag.moveTo(origin + Offset(4, -cellH * 2));
      await tester.pump(const Duration(milliseconds: 80));
      expect(scrolls.last, lessThan(-1));

      await drag.up();
      final steps = scrolls.length;
      final top = vm.historyTop;
      await tester.pump(const Duration(seconds: 1));
      expect(scrolls, hasLength(steps));

      // The start is under the finger, the end is where the drag began, now off screen.
      await tester.tap(find.text('Copy'));
      await tester.pump();
      expect(copies, [
        [7, top + 10, 0, 65, 0],
      ]);
      expect(find.text('too long'), findsOneWidget);
      vm.dispose();
    });

    testWidgets('a selection follows its text and goes when the text does', (tester) async {
      final vm = TerminalViewModel()..applySnapshot(at(50));
      final copies = <List<int>>[];
      final (origin, cellH) =
          await pumpCanvas(tester, vm, copies: copies, onScrollHistory: (_) {});

      await tester.longPressAt(origin + Offset(4, cellH * 5.5));
      await tester.pump();
      vm.applySnapshot(at(53));
      await tester.pump();
      vm.applySnapshot(at(70));
      await tester.pump();
      await tester.tap(find.text('Copy'));
      await tester.pump();
      expect(copies, [
        [7, 55, 0, 55, 3],
      ]);

      vm.applySnapshot(at(50));
      await tester.pump();
      expect(find.text('Copy'), findsOneWidget);
      vm.applySnapshot(at(50, text: (n) => n == 55 ? 'other' : 'line ${100 + n}'));
      await tester.pump();
      expect(find.text('Copy'), findsNothing);

      await tester.longPressAt(origin + Offset(4, cellH * 7.5));
      await tester.pump();
      expect(find.text('Copy'), findsOneWidget);
      vm.applySnapshot(at(50, epoch: 8));
      await tester.pump();
      expect(find.text('Copy'), findsNothing);

      // Where only the lines in view can be copied, it does not follow them out of it.
      await pumpCanvas(tester, vm, onScrollHistory: (_) {});
      await tester.longPressAt(origin + Offset(4, cellH * 5.5));
      await tester.pump();
      expect(find.text('Copy'), findsOneWidget);
      vm.applySnapshot(at(53, epoch: 8));
      await tester.pump();
      expect(find.text('Copy'), findsNothing);
      vm.dispose();
    });
  });

  test('Only http links to a port on the host itself open through the tunnel', () {
    for (final url in [
      'http://localhost:3000',
      'http://localhost:5173/a/b?q=1#top',
      'HTTP://LOCALHOST:3000/',
      'http://127.0.0.1:1024/',
      'http://[::1]:65535/',
    ]) {
      expect(hostPageUri(url), isNotNull, reason: url);
    }
    for (final url in [
      'http://localhost.example.com:3000/',
      'http://localhost.:3000/',
      'http://127.0.0.1.example.com:3000/',
      'http://127.0.0.10:3000/',
      'http://0.0.0.0:3000/',
      'http://user@localhost:3000/',
      'http://localhost:3000@example.com/',
      'http://example.com:3000/localhost:3000',
      'http://localhost/',
      'http://localhost:80/',
      'http://localhost:1023/',
      'http://localhost:65536/',
      'https://localhost:3000/',
      'localhost:3000',
    ]) {
      expect(hostPageUri(url), isNull, reason: url);
    }
  });
}

int _absSum(List<int> lines) => lines.fold(0, (a, b) => a + b.abs());

Future<void> _pumpScrollCanvas(
  WidgetTester tester,
  List<int> scrolls, {
  double fontSize = 13.0,
}) async {
  final vm = TerminalViewModel();
  vm.applySnapshot(
    const TerminalSnapshot(
      cols: 60,
      rows: 8,
      defaultFgArgb: 0xFFE6EAF0,
      defaultBgArgb: 0xFF0C0E12,
      cursor: CursorSnapshot(x: 0, y: 0, visible: true, style: 1),
      dirtyRows: [],
      fullRedraw: true,
      title: '',
      altScreen: false,
      bracketedPaste: false,
      appCursorKeys: false,
    ),
  );
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 480,
          height: 320,
          child: TerminalCanvasWidget(
            key: ValueKey(fontSize),
            viewModel: vm,
            fontSize: fontSize,
            onGridSizeChanged: (_, _) {},
            onTap: () {},
            onScrollLines: scrolls.add,
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

class _SizeLogController extends HostController {
  _SizeLogController({required super.store, required super.pushService});
  final List<(int, int)> sizes = [];
  @override
  void updateViewportGrid(int cols, int rows) => sizes.add((cols, rows));
}

// Renders the frames behind the interactive demo on the website from the
// app's own widgets, at the iPhone Duo's folded and unfolded geometry, with
// demo data. It is a tool, not a test: nothing here asserts app behaviour.
//
//   cd app && flutter test tool/site_demo_shots.dart
//   python3 tool/site_demo_webp.py
//
// The first step writes PNG frames and `layout.json` (the tappable regions,
// read from the widget tree) to `build/site_demo/`; the second converts the
// frames to WebP in `../site/demo/` and copies the layout file there.
//
// Fonts: Roboto and Material Icons come from the Flutter SDK cache. The
// terminal uses the platform monospace face, which a test run does not have,
// so DejaVu Sans Mono is loaded from RAWTTY_DEMO_MONO_DIR
// (default /usr/share/fonts/truetype/dejavu).
// ignore_for_file: invalid_use_of_visible_for_testing_member
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:rawtty/core/deep_link_router.dart';
import 'package:rawtty/core/rust_bridge.dart';
import 'package:rawtty/push/push_service.dart';
import 'package:rawtty/state/host_controller.dart';
import 'package:rawtty/storage/app_state_store.dart';
import 'package:rawtty/storage/native_vault.dart';
import 'package:rawtty/theme/rawtty_theme.dart';
import 'package:rawtty/ui/rawtty_shell.dart';

const _fg = 0xFFE6EAF0;
const _bg = 0xFF0C0E12;
const _dim = 0xFF8B95A7;
const _green = 0xFF4ADE80;
const _cyan = 0xFF38BDF8;
const _amber = 0xFFF59E0B;

typedef _Line = List<(String, int)>;

Future<void> _font(String family, List<String> paths) async {
  final loader = FontLoader(family);
  for (final p in paths) {
    final bytes = File(p).readAsBytesSync();
    loader.addFont(Future.value(ByteData.view(bytes.buffer)));
  }
  await loader.load();
}

/// One demo session: its row in the session list and what its screen shows.
class _Session {
  const _Session(
    this.id,
    this.name,
    this.space, {
    this.state,
    this.kind,
    this.msg,
    this.turn = 1,
    this.seen = 1,
    required this.screen,
  });

  final String id;
  final String name;
  final String space;
  final String? state;
  final String? kind;
  final String? msg;
  final int turn;
  final int seen;
  final List<_Line> Function(int cols) screen;

  HostTerminalInfo info(int cols, int rows) => HostTerminalInfo(
    address: id,
    name: name,
    title: '',
    cwd: '/home/dev/rawtty',
    state: 'live',
    cols: cols,
    rows: rows,
    createdMs: BigInt.from(1000),
    reported: state != null,
    statusState: state,
    statusKind: kind,
    statusMsg: msg,
    statusMs: null,
    turn: BigInt.from(turn),
    seenTurn: BigInt.from(seen),
    spaceId: space,
    foregroundName: null,
    keep: false,
    tasks: const [],
  );
}

List<String> _wrap(String text, int width) {
  final out = <String>[];
  var line = '';
  for (final word in text.split(' ')) {
    if (line.isEmpty) {
      line = word;
    } else if (line.length + 1 + word.length <= width) {
      line = '$line $word';
    } else {
      out.add(line);
      line = word;
    }
  }
  if (line.isNotEmpty) out.add(line);
  return out;
}

_Line _l(String s, [int c = _fg]) => [(s, c)];

List<_Line> _user(String text, int cols) {
  final rows = _wrap(text, cols - 2);
  return [
    for (var i = 0; i < rows.length; i++)
      [(i == 0 ? '> ' : '  ', _dim), (rows[i], _fg)],
    const [],
  ];
}

List<_Line> _tool(String call, [String? result]) => [
  [('● ', _green), (call, _fg)],
  if (result != null) _l('  └ $result', _dim),
  const [],
];

/// Claude Code marks its prose with `⏺` on macOS and `●` on Linux. The chat
/// parser strips `⏺`; the monospace face loaded here only has `●`. So frames
/// that go through the parser are built with the first, and frames that draw
/// the screen as it is (Raw VT, and Chat while a session is blocked) with
/// the second.
var _proseMark = '●';

List<_Line> _say(String text, int cols) {
  final rows = _wrap(text, cols - 2);
  return [
    for (var i = 0; i < rows.length; i++)
      [(i == 0 ? '$_proseMark ' : '  ', _fg), (rows[i], _fg)],
    const [],
  ];
}

/// The agent's input box and footer, as the agent CLIs draw them.
List<_Line> _inputBox(int cols) => [
  _l('─' * (cols - 1), _dim),
  [('> ', _dim)],
  _l('─' * (cols - 1), _dim),
  _l('  ? for shortcuts', _dim),
];

_Line _prompt(String cmd) => [
  ('dev@devbox', _green),
  (':', _fg),
  ('~/rawtty', _cyan),
  ('\$ $cmd', _fg),
];

final _sessions = <_Session>[
  _Session(
    't1',
    'claude-core',
    'core',
    state: 'done',
    msg: 'Reconnect test fixed, CI green',
    turn: 3,
    seen: 3,
    screen: (cols) => [
      ..._user('the reconnect test is flaky on CI, find out why', cols),
      ..._tool('Read(rust/rawtty-core/src/host.rs)'),
      ..._tool(
        'Bash(cargo test -p rawtty-core reconnect)',
        'test result: ok. 1 passed; 0 failed',
      ),
      ..._say(
        'It only fails under load. The test asserts before the first '
        'frame is flushed, so it passes when the 8 ms timer happens to '
        'fire first and fails when it does not. Waiting for '
        '`attach_ready` before the assert fixes it in three lines. '
        'Want me to go with that?',
        cols,
      ),
      ..._user('yes. run the whole suite, then push', cols),
      ..._tool('Edit(rust/rawtty-core/src/lib.rs)'),
      ..._tool(
        'Bash(cargo test --workspace && git push)',
        '22 passed; 0 failed',
      ),
      ..._say('Pushed to `fix/reconnect-test`. CI is green.', cols),
      ..._inputBox(cols),
    ],
  ),
  _Session(
    't2',
    'agy-vt',
    'core',
    state: 'blocked',
    kind: 'permission',
    msg: 'Allow cargo build --release?',
    turn: 4,
    seen: 3,
    screen: (cols) => [
      ..._user('profile the scroll path and fix the slow start', cols),
      ..._tool('Read(rust/rawtty-core/src/vt.rs)'),
      ..._say(
        'The first wheel event after a pause is sent at the slowest '
        'step, so a scroll always starts slowly. I have changed the '
        'ramp to start from the last speed if the pause was under '
        '150 ms. I need a release build to measure it.',
        cols,
      ),
      ..._tool('Bash(cargo build --release)'),
      _l('Allow this command?', _amber),
      [('> ', _cyan), ('1. Yes', _fg)],
      _l('  2. Yes, and do not ask again for cargo build'),
      _l('  3. No, and tell the agent what to do instead'),
    ],
  ),
  _Session(
    't3',
    'codex-push',
    'core',
    state: 'working',
    msg: 'Running push-v1 AEAD vectors',
    screen: (cols) => [
      ..._user('run the push-v1 AEAD vectors against the relay worker', cols),
      ..._tool('Read(relay/src/push.ts)'),
      ..._say(
        'The worker and the app must derive the same key from the '
        'pairing secret. I am running the shared vectors on both '
        'sides and comparing the sealed bytes.',
        cols,
      ),
      ..._tool('Bash(cargo test -p rawtty-core push_v1)', '5 passed; 0 failed'),
      ..._tool('Bash(npm test -- push)'),
      _l('✻ Running tests… (14s · esc to interrupt)', _amber),
    ],
  ),
  _Session(
    't4',
    'relay-worker',
    'infra',
    state: 'done',
    msg: 'Cloudflare Worker deployed',
    turn: 2,
    seen: 1,
    screen: (cols) => [
      ..._user('deploy the relay worker to production', cols),
      ..._tool('Bash(npx wrangler deploy)', 'Deployed rawtty-relay (1.42 sec)'),
      ..._tool('Bash(curl -s https://relay.example.net/health)', '{"ok":true}'),
      ..._say(
        'The relay worker is deployed and its health check passes. '
        'It stores no message text: push payloads stay sealed with '
        'the key from the pairing.',
        cols,
      ),
      ..._inputBox(cols),
    ],
  ),
  _Session(
    't5',
    'zsh',
    'infra',
    screen: (cols) => [
      _prompt('cargo test --workspace'),
      [('   Compiling', _green), (' rawtty-core v0.1.0', _fg)],
      [('    Finished', _green), (' `test` profile in 1.38s', _fg)],
      [('     Running', _green), (' unittests src/lib.rs', _fg)],
      [
        ('test tests::vt_scroll_forwards_sgr_mouse_wheel ... ', _fg),
        ('ok', _green),
      ],
      [
        ('test tests::vt_mode_2026_and_metadata_updates  ... ', _fg),
        ('ok', _green),
      ],
      [
        ('test tests::mux_credit_flow_control            ... ', _fg),
        ('ok', _green),
      ],
      [
        ('test tests::attach_input_gate_blocks_stale     ... ', _fg),
        ('ok', _green),
      ],
      [
        ('test tests::push_v1_aead_roundtrip_vectors     ... ', _fg),
        ('ok', _green),
      ],
      const [],
      [('test result: ', _fg), ('ok', _green), ('. 22 passed; 0 failed', _fg)],
      const [],
      _prompt('git push origin HEAD'),
      _l('Enumerating objects: 9, done.', _dim),
      _l('To github.com:nullhex-io/rawtty.git'),
      [('   ebc5d88..1a84899  ', _amber), ('fix/reconnect-test', _fg)],
      const [],
      _prompt(''),
    ],
  ),
];

TerminalSnapshot _snap(
  List<_Line> all, {
  required int cols,
  required int rows,
}) {
  // A screen shows the newest lines when the content is taller than it is.
  final lines = all.length > rows ? all.sublist(all.length - rows) : all;
  final dirty = <DirtyRow>[];
  var cursorX = 0;
  var cursorY = 0;
  var cursorShown = false;
  for (var y = 0; y < lines.length; y++) {
    var x = 0;
    final runs = <TerminalRun>[];
    for (final (text, colour) in lines[y]) {
      final w = text.runes.length;
      runs.add(
        TerminalRun(
          startCol: x,
          colSpan: w,
          text: text,
          fgArgb: colour,
          bgArgb: _bg,
          flags: 0,
          isWide: false,
        ),
      );
      x += w;
    }
    assert(x <= cols, 'line $y is $x wide on a $cols column screen');
    if (runs.isNotEmpty) dirty.add(DirtyRow(y: y, runs: runs));
    // The cursor sits in the agent's empty input box or after the last
    // shell prompt. A screen with neither (a busy agent, a permission
    // picker) hides it, as those programs do.
    final first = lines[y].isEmpty ? '' : lines[y].first.$1;
    if ((first == '> ' && lines[y].length == 1) || first == 'dev@devbox') {
      cursorX = x;
      cursorY = y;
      cursorShown = true;
    }
  }
  return TerminalSnapshot(
    cols: cols,
    rows: rows,
    defaultFgArgb: _fg,
    defaultBgArgb: _bg,
    cursor: CursorSnapshot(
      x: cursorX,
      y: cursorY,
      visible: cursorShown,
      style: 1,
    ),
    dirtyRows: dirty,
    fullRedraw: true,
    title: '',
    altScreen: false,
    bracketedPaste: false,
    appCursorKeys: false,
  );
}

class _Device {
  const _Device(this.name, this.size, this.strip, this.clockTop, this.layouts);

  final String name;
  final Size size;

  /// Width of the strip beside the camera island (`viewPadding.right`).
  final double strip;

  /// Where iOS draws the clock in that strip.
  final double clockTop;

  /// First is the layout the app starts in; the second is reached by the
  /// rail's first button.
  final List<String> layouts;
}

const _devices = [
  _Device('unfolded', Size(951, 669), 84, 41, ['panel', 'full']),
  _Device('folded', Size(466, 678), 84, 95, ['pane', 'drawer']),
];

void main() {
  testWidgets('render the website demo frames', (tester) async {
    final sdk =
        '${Platform.environment['FLUTTER_ROOT']}'
        '/bin/cache/artifacts/material_fonts';
    final mono =
        Platform.environment['RAWTTY_DEMO_MONO_DIR'] ??
        '/usr/share/fonts/truetype/dejavu';
    await tester.runAsync(() async {
      await _font('Roboto', [
        '$sdk/Roboto-Regular.ttf',
        '$sdk/Roboto-Medium.ttf',
        '$sdk/Roboto-Bold.ttf',
      ]);
      await _font('MaterialIcons', ['$sdk/MaterialIcons-Regular.otf']);
      await _font('JetBrainsMono', [
        'assets/fonts/JetBrainsMono-Regular.ttf',
        'assets/fonts/JetBrainsMono-Bold.ttf',
      ]);
      await _font('monospace', [
        '$mono/DejaVuSansMono.ttf',
        '$mono/DejaVuSansMono-Bold.ttf',
      ]);
    });

    final out = Directory('build/site_demo')..createSync(recursive: true);
    final tmp = Directory.systemTemp.createTempSync('rawtty_demo_');
    final store = AppStateStore(vault: InMemoryNativeVault(tmp.path));
    await tester.runAsync(() async {
      await store.load();
      await store.upsertHost(
        const SavedHost(
          id: 'h1',
          name: 'devbox',
          routes: ['192.0.2.10:22'],
          username: 'dev',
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
    final usage = HostUsageSnapshot.tryParse('''
      {"schema_version": 1, "updated_at_ms": 1796770972418, "providers": [
        {"id": "gemini", "name": "Gemini", "windows": [
          {"label": "5h", "used_percent": 4, "reset_label": "in 3h"},
          {"label": "7d", "used_percent": 31, "reset_label": "Monday"}]},
        {"id": "claude", "name": "Claude", "windows": [
          {"label": "7d", "used_percent": 68, "reset_label": "Monday"}]}
      ]}''');
    const spaces = [
      HostSpaceInfo(id: 'core', name: 'core', folder: '/home/dev/rawtty'),
      HostSpaceInfo(id: 'infra', name: 'infra', folder: '/home/dev/infra'),
    ];

    void seed(_Session selected, int cols, int rows, {int? wrapCols}) {
      controller.debugSeedSession(
        connectionState: 'connected',
        activeHost: store.hosts.first,
        selectedTerminalId: selected.id,
        // Any other session, so the rail's Last button is live.
        previousTerminalId: selected.id == 't3' ? 't1' : 't3',
        usageSnapshot: usage,
        spaces: spaces,
        terminals: [for (final s in _sessions) s.info(cols, rows)],
      );
      controller.terminalViewModel.applySnapshot(
        _snap(selected.screen(wrapCols ?? cols), cols: cols, rows: rows),
      );
    }

    final key = GlobalKey();
    Future<void> settle() async {
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 300));
      }
    }

    Future<void> mount(_Device d) async {
      tester.view.physicalSize = d.size * 2;
      tester.view.devicePixelRatio = 2.0;
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(
        RepaintBoundary(
          key: key,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: RawttyThemePreset.byId(store.prefs.themeId)
                .toMaterialTheme(),
            home: Stack(
              children: [
                MediaQuery(
                  data: MediaQueryData(
                    size: d.size,
                    devicePixelRatio: 2.0,
                    viewPadding: EdgeInsets.only(right: d.strip, bottom: 20),
                    padding: EdgeInsets.only(right: d.strip, bottom: 20),
                  ),
                  child: RawttyShell(
                    store: store,
                    controller: controller,
                    pushService: push,
                    deepLinkRouter: router,
                  ),
                ),
                // What iOS draws in the strip beside the camera island.
                Positioned(
                  right: 0,
                  top: d.clockTop,
                  width: d.strip,
                  child: const Text(
                    '9:41',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: Color(0xFFFFFFFF),
                      fontFamily: 'Roboto',
                      fontSize: 17,
                      fontWeight: FontWeight.w700,
                      decoration: TextDecoration.none,
                    ),
                  ),
                ),
                // The home indicator.
                Positioned(
                  left: (d.size.width - 140) / 2,
                  bottom: 7,
                  child: Container(
                    width: 140,
                    height: 5,
                    decoration: BoxDecoration(
                      color: const Color(0xCCFFFFFF),
                      borderRadius: BorderRadius.circular(3),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await settle();
    }

    final tiles = find.byWidgetPredicate(
      (w) => w.runtimeType.toString() == '_SessionTile',
    );
    Finder railButton(String label) => find.ancestor(
      of: find.text(label),
      matching: find.byWidgetPredicate(
        (w) => w.runtimeType.toString() == '_DuoRailButton',
      ),
    );

    /// Puts the mounted shell into [layout] with the rail's first button.
    Future<void> enter(String layout) async {
      final wantList = layout == 'panel' || layout == 'drawer';
      if (wantList == tiles.evaluate().isNotEmpty) return;
      for (final label in ['Hide', 'List', 'Tabs']) {
        if (find.text(label).evaluate().isNotEmpty) {
          await tester.tap(find.text(label).first);
          break;
        }
      }
      await settle();
    }

    final layoutJson = <String, Object>{
      'sessions': [
        for (final s in _sessions)
          {
            'id': s.id,
            'name': s.name,
            // Selecting a plain shell switches to Raw VT, as in the app.
            'agent': SessionClassifier.isAgent(s.info(80, 24)),
          },
      ],
    };
    final nextOf = <String, String?>{};

    for (final d in _devices) {
      // The terminal reports its grid once it is laid out; measure it with
      // the first session so every screen is built for the real pane.
      store.updatePrefs((p) => p.copyWith(viewMode: SessionViewMode.vt));
      final grids = <String, (int, int)>{};
      final regions = <String, List<Map<String, Object>>>{};
      for (final layout in d.layouts) {
        seed(_sessions.first, 80, 24);
        await mount(d);
        await enter(layout);
        grids[layout] = (controller.cols, controller.rows);

        Map<String, Object> region(String act, String label, Rect raw) {
          final r = raw.intersect(Offset.zero & d.size);
          double frac(double v, double of) =>
              double.parse((v / of).toStringAsFixed(4));
          return {
            'act': act,
            'label': label,
            'x': frac(r.left, d.size.width),
            'y': frac(r.top, d.size.height),
            'w': frac(r.width, d.size.width),
            'h': frac(r.height, d.size.height),
          };
        }

        final found = <Map<String, Object>>[];
        for (final e in tiles.hitTestable().evaluate()) {
          final term = (e.widget as dynamic).term as HostTerminalInfo;
          found.add(
            region(
              'session:${term.address}',
              'Open session ${term.name}',
              tester.getRect(find.byElementPredicate((x) => x == e)),
            ),
          );
        }
        for (final (text, act, label) in [
          ('VT', 'view:vt', 'Raw VT view'),
          ('Chat', 'view:chat', 'Chat view'),
        ]) {
          if (find.text(text).hitTestable().evaluate().isNotEmpty) {
            found.add(
              region(
                act,
                label,
                tester.getRect(find.text(text).hitTestable().first).inflate(9),
              ),
            );
          }
        }
        for (final (text, act, label) in [
          ('Hide', 'list', 'Hide the session list'),
          ('List', 'list', 'Show the session list'),
          ('Tabs', 'list', 'Open or close the session list'),
          ('Next !', 'next', 'Jump to the next session that needs attention'),
          ('Next', 'next', 'Jump to the next session'),
          ('Last', 'last', 'Jump back to the previous session'),
        ]) {
          if (railButton(text).hitTestable().evaluate().isNotEmpty) {
            found.add(
              region(act, label, tester.getRect(railButton(text).first)),
            );
          }
        }
        // The header buttons that do the same as the rail's first button.
        for (final icon in [
          Icons.menu,
          Icons.keyboard_double_arrow_left,
          Icons.view_sidebar_outlined,
        ]) {
          for (final e in find.byIcon(icon).hitTestable().evaluate()) {
            final r = tester.getRect(find.byElementPredicate((x) => x == e));
            final c = r.center;
            final covered = found.any((f) {
              final x = (f['x']! as double) * d.size.width;
              final y = (f['y']! as double) * d.size.height;
              return Rect.fromLTWH(
                x,
                y,
                (f['w']! as double) * d.size.width,
                (f['h']! as double) * d.size.height,
              ).contains(c);
            });
            if (!covered) {
              found.add(
                region('list', 'Show or hide the session list', r.inflate(10)),
              );
            }
          }
        }
        if (layout == 'drawer') {
          // Tapping the pane beside the open drawer closes it.
          final right = tiles
              .evaluate()
              .map(
                (e) => tester
                    .getRect(find.byElementPredicate((x) => x == e))
                    .right,
              )
              .reduce((a, b) => a > b ? a : b);
          found.add(
            region(
              'close',
              'Close the session list',
              Rect.fromLTRB(
                right + 12,
                0,
                d.size.width - d.strip,
                d.size.height,
              ),
            ),
          );
        }
        regions[layout] = found;
      }
      layoutJson[d.name] = {
        'w': d.size.width,
        'h': d.size.height,
        'layouts': regions,
      };

      for (final layout in d.layouts) {
        final (cols, rows) = grids[layout]!;
        for (final s in _sessions) {
          for (final view in SessionViewMode.values) {
            store.updatePrefs((p) => p.copyWith(viewMode: view));
            final rawChat =
                view == SessionViewMode.chat && s.state == 'blocked';
            _proseMark = view == SessionViewMode.chat && !rawChat ? '⏺' : '●';
            // Chat draws a blocked session's screen with wider margins.
            seed(s, cols, rows, wrapCols: rawChat ? cols - 6 : cols);
            nextOf[s.id] = controller.resolveNextTargetTerminalId();
            await mount(d);
            await enter(layout);
            await tester.runAsync(() async {
              final boundary = tester.renderObject<RenderRepaintBoundary>(
                find.byKey(key),
              );
              final image = await boundary.toImage(pixelRatio: 2.0);
              final png = await image.toByteData(
                format: ui.ImageByteFormat.png,
              );
              File('${out.path}/${d.name}-$layout-${s.id}-${view.name}.png')
                  .writeAsBytesSync(png!.buffer.asUint8List());
            });
          }
        }
      }
      // ignore: avoid_print
      print('${d.name}: grids $grids');
    }
    layoutJson['next'] = nextOf;
    File(
      '${out.path}/layout.json',
    ).writeAsStringSync(const JsonEncoder.withIndent(' ').convert(layoutJson));

    // Leave the tree before the test binding checks for pending timers.
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 30));
  });
}

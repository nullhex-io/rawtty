import 'package:flutter_test/flutter_test.dart';

import 'package:rawtty/core/deep_link_router.dart';
import 'package:rawtty/core/rust_bridge.dart';
import 'package:rawtty/core/terminal_input_adapter.dart';
import 'package:rawtty/main.dart';
import 'package:rawtty/terminal/terminal_view_model.dart';

void main() {
  test('FlutterTextInputAdapter handles empty-buffer backspace, sticky Ctrl, and bracketed paste', () {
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
    expect(String.fromCharCodes(received.last), equals('\x1b[200~echo hievil\r\x1b[201~'));

    // Raw paste when bracketed paste mode is off.
    bracketed = false;
    adapter.sendPasteText('ok');
    expect(String.fromCharCodes(received.last), equals('ok'));

    adapter.detach();
  });

  test('DeepLinkRouter parses rawtty://terminal/<id> and emits pending target', () {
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
  });

  test('TerminalViewModel applies incremental dirty-row updates without clearing clean rows', () {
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
  });

  testWidgets('ConnectScreen renders VT smoke check result and deep-link banner', (tester) async {
    final router = DeepLinkRouter();
    router.emitTerminalId('t7');

    await tester.pumpWidget(
      RawttyApp(
        deepLinkRouter: router,
        smokeCheckFn: () async => 'rawtty ok',
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('rawtty ok'), findsOneWidget);
    expect(find.text('Deep-link target: t7'), findsOneWidget);
  });
}

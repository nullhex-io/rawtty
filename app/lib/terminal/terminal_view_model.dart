import 'package:flutter/foundation.dart';

import '../core/rust_bridge.dart';

/// Incremental dirty-row view model fed by `rawtty-core` FRB snapshots.
class TerminalViewModel extends ChangeNotifier {
  int cols = 80;
  int rows = 24;
  int defaultFgArgb = 0xFFE6EAF0;
  int defaultBgArgb = 0xFF0C0E12;
  CursorSnapshot cursor = const CursorSnapshot(
    x: 0,
    y: 0,
    visible: true,
    style: 1,
  );

  List<List<TerminalRun>> gridRows = List<List<TerminalRun>>.generate(
    24,
    (_) => const [],
  );
  List<int> rowVersions = List<int>.filled(24, 0);

  String connectionState = 'connecting';
  String connectionRoute = '';
  String connectionDetail = '';
  String title = '';
  ProgramStatusSnapshot? programStatus;
  bool altScreen = false;
  bool bracketedPaste = false;
  bool appCursorKeys = false;
  int paintVersion = 0;
  int contentVersion = 0;

  void reset() {
    final nextVer = paintVersion + 1;
    gridRows = List<List<TerminalRun>>.generate(rows, (_) => const []);
    rowVersions = List<int>.filled(rows, nextVer);
    cursor = const CursorSnapshot(x: 0, y: 0, visible: true, style: 1);
    title = '';
    programStatus = null;
    altScreen = false;
    bracketedPaste = false;
    appCursorKeys = false;
    paintVersion = nextVer;
    contentVersion++;
    notifyListeners();
  }

  void applyEvent(TerminalEvent event) {
    switch (event.kind) {
      case 'snapshot':
        final snap = event.snapshot;
        if (snap != null) {
          applySnapshot(snap);
        }
      case 'connection_status':
        connectionState = event.state ?? connectionState;
        if ((event.route ?? '').isNotEmpty) {
          connectionRoute = event.route!;
        }
        connectionDetail = event.detail ?? '';
        notifyListeners();
      case 'error':
        connectionState = 'error';
        connectionDetail = event.detail ?? 'Unknown error';
        notifyListeners();
      case 'closed':
        connectionState = 'closed';
        connectionDetail = event.detail ?? 'Session closed';
        notifyListeners();
    }
  }

  void applySnapshot(TerminalSnapshot snap) {
    final resized = snap.cols != cols || snap.rows != rows;
    cols = snap.cols;
    rows = snap.rows;
    defaultFgArgb = snap.defaultFgArgb;
    defaultBgArgb = snap.defaultBgArgb;
    cursor = snap.cursor;
    title = snap.title;
    programStatus = snap.programStatus;
    altScreen = snap.altScreen;
    bracketedPaste = snap.bracketedPaste;
    appCursorKeys = snap.appCursorKeys;

    final gridReplaced = resized || snap.fullRedraw || gridRows.length != rows;
    if (gridReplaced) {
      gridRows = List<List<TerminalRun>>.generate(rows, (_) => const []);
      rowVersions = List<int>.filled(rows, paintVersion + 1);
    }

    final nextVer = paintVersion + 1;
    var anyRowChanged = gridReplaced;
    for (final dirtyRow in snap.dirtyRows) {
      if (dirtyRow.y >= 0 && dirtyRow.y < gridRows.length) {
        gridRows[dirtyRow.y] = dirtyRow.runs;
        rowVersions[dirtyRow.y] = nextVer;
        anyRowChanged = true;
      }
    }

    paintVersion = nextVer;
    if (anyRowChanged) {
      contentVersion++;
    }
    notifyListeners();
  }
}

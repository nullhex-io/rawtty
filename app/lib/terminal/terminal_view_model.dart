import 'dart:math' as math;

import 'package:flutter/widgets.dart' show ChangeNotifier, StringCharacters;

import '../core/rust_bridge.dart';

/// Immutable `(row, col)` cell coordinate, counted from the top of the visible terminal grid.
/// The end of a selection may lie outside it: a negative row is above the view.
class TerminalCellPos {
  const TerminalCellPos(this.row, this.col);

  final int row;
  final int col;

  bool operator <=(TerminalCellPos other) =>
      row < other.row || (row == other.row && col <= other.col);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is TerminalCellPos && other.row == row && other.col == col);

  @override
  int get hashCode => Object.hash(row, col);
}

/// Inclusive cell selection range (`start`..`end`).
class TerminalSelection {
  const TerminalSelection({required this.anchor, required this.extent});

  final TerminalCellPos anchor;
  final TerminalCellPos extent;

  TerminalCellPos get start => anchor <= extent ? anchor : extent;
  TerminalCellPos get end => anchor <= extent ? extent : anchor;

  /// The same cells once their text has moved [rows] down the view (up when negative).
  TerminalSelection movedBy(int rows) => rows == 0
      ? this
      : TerminalSelection(
          anchor: TerminalCellPos(anchor.row + rows, anchor.col),
          extent: TerminalCellPos(extent.row + rows, extent.col),
        );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is TerminalSelection &&
          other.anchor == anchor &&
          other.extent == extent);

  @override
  int get hashCode => Object.hash(anchor, extent);
}

/// Detected HTTP(S) hyperlink spanning inclusive columns `[startCol..endCol]` on a terminal row.
class TerminalUrlMatch {
  const TerminalUrlMatch({
    required this.row,
    required this.startCol,
    required this.endCol,
    required this.url,
    this.showAddress = false,
  });

  final int row;
  final int startCol;
  final int endCol;
  final String url;

  /// True for a link the program attached to other text (OSC 8): what is on screen is not the
  /// address, so the address is shown before it opens.
  final bool showAddress;

  bool containsCol(int col) => col >= startCol && col <= endCol;
}

/// Detected HTTP(S) hyperlink range `[start..end)` inside a plain string.
class DetectedTextUrl {
  const DetectedTextUrl({
    required this.start,
    required this.end,
    required this.url,
  });

  final int start;
  final int end;
  final String url;
}

/// Shared strict HTTP(S) URL detector for both Raw VT rows and Chat prose.
class RawttyUrlDetector {
  // Exclude whitespace, quotes, braces, angle brackets, and Unicode box/block drawing glyphs
  // (`U+2500..U+259F`) while allowing IPv6 literal brackets (`http://[::1]:8080`).
  static final RegExp _urlPattern = RegExp(
    r'https?://[^\s<>"`{}\\\^\u2500-\u259F]+',
    caseSensitive: false,
  );

  static String trimTrailingPunctuation(String raw) {
    var s = raw;
    while (s.isNotEmpty) {
      final last = s[s.length - 1];
      if (const {'.', ',', ';', ':', '!', '?', "'", '"', '`', '…', '—', '–'}
          .contains(last)) {
        s = s.substring(0, s.length - 1);
        continue;
      }
      if (last == ')') {
        final opens = '('.allMatches(s).length;
        final closes = ')'.allMatches(s).length;
        if (closes > opens) {
          s = s.substring(0, s.length - 1);
          continue;
        }
      }
      if (last == ']') {
        final opens = '['.allMatches(s).length;
        final closes = ']'.allMatches(s).length;
        if (closes > opens) {
          s = s.substring(0, s.length - 1);
          continue;
        }
      }
      break;
    }
    return s;
  }

  static List<DetectedTextUrl> detectAll(String text) {
    if (!text.contains('://')) return const [];
    final out = <DetectedTextUrl>[];
    for (final m in _urlPattern.allMatches(text)) {
      final raw = m.group(0)!;
      final trimmed = trimTrailingPunctuation(raw);
      if (trimmed.isEmpty) continue;
      final uri = Uri.tryParse(trimmed);
      if (uri == null) continue;
      final scheme = uri.scheme.toLowerCase();
      if ((scheme != 'http' && scheme != 'https') || uri.host.isEmpty) {
        continue;
      }
      out.add(
        DetectedTextUrl(
          start: m.start,
          end: m.start + trimmed.length,
          url: trimmed,
        ),
      );
    }
    return out;
  }
}

final _fileExtension = RegExp(r'\.(?=\d*[A-Za-z])[A-Za-z0-9]{1,12}(:\d+){0,2}$');
final _letterOrDigit = RegExp(r'[\p{L}\p{N}]', unicode: true);

/// Whether selected [text] could be the path of a file on the host, perhaps with `:line` or
/// `:line:column` after it. Only the host can say whether there is such a file.
bool looksLikeFilePath(String text) {
  return text == text.trim() &&
      !text.contains(RegExp(r'[\x00-\x1f\x7f]')) &&
      !text.contains('://') &&
      !text.startsWith('www.') &&
      text.contains(_letterOrDigit) &&
      (text.contains('/') || _fileExtension.hasMatch(text));
}

/// What can stand right before a path: quotes, brackets, or a call as in `Update(lib/a.dart)`.
final _pathOpener = RegExp(r"""^(\w*\(|["'`])+""");

/// [TerminalRun.flags] bit of faint text.
const int kRunFlagFaint = 1 << 2;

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

  /// See [TerminalSnapshot.historyTop] and [TerminalSnapshot.historyEpoch].
  int historyTop = 0;
  int historyEpoch = 0;
  int paintVersion = 0;
  int contentVersion = 0;
  int _cachedUrlVersion = -1;
  Map<int, List<TerminalUrlMatch>> _cachedUrlsByRow = const {};

  /// Hyperlinks the program attached to cells (OSC 8), by row.
  final Map<int, List<RowLink>> _rowLinks = {};

  void reset() {
    final nextVer = paintVersion + 1;
    gridRows = List<List<TerminalRun>>.generate(rows, (_) => const []);
    _rowLinks.clear();
    rowVersions = List<int>.filled(rows, nextVer);
    cursor = const CursorSnapshot(x: 0, y: 0, visible: true, style: 1);
    title = '';
    programStatus = null;
    altScreen = false;
    bracketedPaste = false;
    appCursorKeys = false;
    historyTop = 0;
    historyEpoch = 0;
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
    historyTop = snap.historyTop;
    historyEpoch = snap.historyEpoch;

    final gridReplaced = resized || snap.fullRedraw || gridRows.length != rows;
    if (gridReplaced) {
      gridRows = List<List<TerminalRun>>.generate(rows, (_) => const []);
      _rowLinks.clear();
      rowVersions = List<int>.filled(rows, paintVersion + 1);
    }

    final nextVer = paintVersion + 1;
    var anyRowChanged = gridReplaced;
    for (final dirtyRow in snap.dirtyRows) {
      if (dirtyRow.y >= 0 && dirtyRow.y < gridRows.length) {
        gridRows[dirtyRow.y] = dirtyRow.runs;
        final links = dirtyRow.links;
        if (links == null || links.isEmpty) {
          _rowLinks.remove(dirtyRow.y);
        } else {
          _rowLinks[dirtyRow.y] = links;
        }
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

  /// Reconstructs column-indexed cells (`List<String>` of length `cols`) for a visible row.
  /// Wide glyphs occupy their starting column while their trailing continuation cell is empty.
  List<String> _rowCells(int row, {bool skipFaint = false}) {
    final width = cols > 0 ? cols : 80;
    final cells = List<String>.filled(width, ' ');
    if (row < 0 || row >= gridRows.length) return cells;

    for (final run in gridRows[row]) {
      final start = run.startCol;
      if (start >= width || run.text.isEmpty) continue;
      if (skipFaint && (run.flags & kRunFlagFaint) != 0) continue;
      if (run.isWide) {
        if (start >= 0 && start < width) {
          cells[start] = run.text;
          final span = run.colSpan > 1 ? run.colSpan : 2;
          for (var k = 1; k < span && start + k < width; k++) {
            cells[start + k] = '';
          }
        }
        continue;
      }
      var col = start;
      // Split by grapheme clusters so multi-codepoint narrow glyphs (e.g. `⚠️`, `é`)
      // occupy 1 terminal cell instead of shifting later columns right.
      for (final grapheme in run.text.characters) {
        if (col >= width) break;
        if (col >= 0) {
          cells[col] = grapheme;
        }
        col++;
      }
    }
    return cells;
  }

  /// Plain-text representation of a single visible row (trailing spaces trimmed).
  String extractLine(int row) {
    if (row < 0 || row >= gridRows.length) return '';
    return _rowCells(row).join().trimRight();
  }

  /// Finds the contiguous non-whitespace token covering `(row, col)` so a single
  /// long-press selects a URL, path, command, or word cleanly. Quotes, brackets and
  /// punctuation around a path with a folder in it are left out.
  (int startCol, int endCol) wordBoundsAt(int row, int col) {
    final cells = _rowCells(row);
    if (cells.isEmpty) return (0, 0);
    final c = col.clamp(0, cells.length - 1);
    bool isWord(int idx) {
      final ch = cells[idx];
      if (ch.isEmpty) return idx > 0 && cells[idx - 1].trim().isNotEmpty;
      return ch.trim().isNotEmpty;
    }
    if (!isWord(c)) return (c, c);
    var start = c;
    while (start > 0 && isWord(start - 1)) {
      start--;
    }
    var end = c;
    while (end + 1 < cells.length && isWord(end + 1)) {
      end++;
    }
    final token = cells.sublist(start, end + 1).join();
    var from = _pathOpener.stringMatch(token)?.length ?? 0;
    var path = RawttyUrlDetector.trimTrailingPunctuation(token.substring(from));
    if (')'.allMatches(path).length > '('.allMatches(path).length) {
      // The bracket belongs to the path, as in `(app)/page.tsx`.
      from = 0;
      path = RawttyUrlDetector.trimTrailingPunctuation(token);
    }
    // Everything left out takes one cell a character.
    final to = end - (token.length - from - path.length);
    from += start;
    if (path.contains('/') && looksLikeFilePath(path) && c >= from && c <= to) {
      return (from, to);
    }
    return (start, end);
  }

  /// The selected text of each row of the view that [sel] covers, by row.
  Map<int, String> selectedRows(TerminalSelection sel) {
    final out = <int, String>{};
    final last = math.min(sel.end.row, gridRows.length - 1);
    for (var r = math.max(sel.start.row, 0); r <= last; r++) {
      final cells = _rowCells(r);
      final fromCol =
          (r == sel.start.row ? sel.start.col : 0).clamp(0, cells.length - 1);
      final toCol = (r == sel.end.row ? sel.end.col : cells.length - 1)
          .clamp(fromCol, cells.length - 1);
      // If selection starts on the trailing half of a wide glyph, include the glyph itself.
      final adjFrom =
          (cells[fromCol].isEmpty && fromCol > 0) ? fromCol - 1 : fromCol;
      final buf = StringBuffer();
      for (var c = adjFrom; c <= toCol; c++) {
        buf.write(cells[c]);
      }
      out[r] = buf.toString().trimRight();
    }
    return out;
  }

  /// Extracts the selected text in view across `[sel.start..sel.end]` inclusive.
  String extractText(TerminalSelection sel) => selectedRows(sel).values.join('\n');

  /// Extracts all visible screen lines cleanly (trimming trailing blank rows).
  String extractVisibleScreen() {
    final lines = <String>[
      for (var r = 0; r < gridRows.length; r++) extractLine(r),
    ];
    while (lines.isNotEmpty && lines.last.isEmpty) {
      lines.removeLast();
    }
    return lines.join('\n');
  }

  static bool _isBoxDrawingGlyph(String cell) {
    if (cell.isEmpty) return false;
    final cp = cell.runes.first;
    return cp >= 0x2500 && cp <= 0x259F;
  }

  /// Whether [row] is part of the place the user types, so a tap there should bring up the
  /// keyboard and a tap on other text should not. Where an agent draws rules above and below
  /// its prompt box, that place is everything from one rule to the other; otherwise it is the
  /// cursor's row and two rows either side (one row is too thin a target for a finger). With no cursor on
  /// screen (the program hid it, or the view is scrolled back) no row counts.
  bool isTypingRow(int row) {
    if (!cursor.visible || cursor.y < 0 || cursor.y >= gridRows.length) return false;
    final box = _promptBoxRules();
    if (box != null) return row >= box.$1 && row <= box.$2;
    return (row - cursor.y).abs() <= 2;
  }

  /// The rows of the rules an agent draws above and below its prompt box, if it draws both.
  (int, int)? _promptBoxRules() {
    int? ruleFrom(int step) {
      for (var r = cursor.y + step, n = 1; r >= 0 && r < gridRows.length && n <= 20; r += step, n++) {
        if (_rowCells(r).where(_isBoxDrawingGlyph).length >= 10) return r;
      }
      return null;
    }

    final above = ruleFrom(-1);
    final below = ruleFrom(1);
    return above != null && below != null ? (above, below) : null;
  }

  // A gutter, an indent, a box's side border or the prompt's mark is not text the cursor can
  // stand in. In Claude Code a left key at the start of an empty prompt opens another screen.
  static bool _isTypedText(String c) =>
      c.trim().isNotEmpty && c != '❯' && !_isBoxDrawingGlyph(c);

  /// Rows the cursor has to go down (up when negative) to reach [row] after a tap there, or
  /// null where a tap must not move it. Another row counts only inside an agent's ruled prompt
  /// box: anywhere else an up or down key would recall history, not move through the text.
  int? cursorRowsTo(int row) {
    if (!cursor.visible || cursor.y < 0 || cursor.y >= gridRows.length) return null;
    if (row == cursor.y) return 0;
    final box = _promptBoxRules();
    if (box == null || row <= box.$1 || row >= box.$2) return null;
    // The rest of a suggestion that wrapped, see [cursorStepsTo].
    if (_rowCells(row).any(_isTypedText) &&
        !_rowCells(row, skipFaint: true).any(_isTypedText)) {
      return null;
    }
    return row - cursor.y;
  }

  /// The cursor's row counted from the prompt box's top rule, or null outside such a box.
  /// Unlike a screen row it stays the same when the box is redrawn higher or lower.
  int? get cursorRowInPromptBox {
    if (!cursor.visible || cursor.y < 0 || cursor.y >= gridRows.length) return null;
    final box = _promptBoxRules();
    return box == null ? null : cursor.y - box.$1;
  }

  /// Characters the cursor has to go right (left when negative) to reach [col] on its own
  /// row. A tap beside the text goes to its nearer end; a wide character is one step.
  ///
  /// Faint text is not the user's yet: it is a suggestion, and in Claude Code a right key
  /// into it accepts all of it.
  int cursorStepsTo(int col) {
    final cells = _rowCells(cursor.y);
    final typed = _rowCells(cursor.y, skipFaint: true);
    final first = typed.indexWhere(_isTypedText);
    final end = typed.lastIndexWhere(_isTypedText) + 1;
    final from = cursor.x.clamp(0, cells.length);
    // The cursor may already sit outside the text (after a typed space): never pull it in.
    final lowest = first < 0 || first > from ? from : first;
    final highest = end > from ? end : from;
    final to = col.clamp(lowest, highest);
    final lo = from < to ? from : to;
    final hi = from < to ? to : from;
    final steps = cells.sublist(lo, hi).where((c) => c.isNotEmpty).length;
    return to < from ? -steps : steps;
  }

  /// Widest gutter an agent TUI indents a wrapped line under (Claude Code's tool output is 5).
  static const int _maxWrapIndent = 8;
  static final RegExp _startsAddress = RegExp(r'^https?://', caseSensitive: false);

  /// Scans all visible rows (joining wrapped URLs that reach the last column and continue on
  /// the next row, at col 0 or under a short indent) and caches row-indexed matches per
  /// `contentVersion`.
  Map<int, List<TerminalUrlMatch>> _urlsByRowCached() {
    if (_cachedUrlVersion == contentVersion) {
      return _cachedUrlsByRow;
    }
    _cachedUrlVersion = contentVersion;
    if (gridRows.isEmpty || cols <= 0) {
      _cachedUrlsByRow = const {};
      return _cachedUrlsByRow;
    }

    final rowCount = gridRows.length;
    final allCells = List<List<String>>.generate(rowCount, _rowCells);
    final byRow = <int, List<TerminalUrlMatch>>{};

    var r = 0;
    while (r < rowCount) {
      final buf = StringBuffer();
      final unitRow = <int>[];
      final unitCol = <int>[];

      void appendRow(int rowIdx, {int fromCol = 0}) {
        final cells = allCells[rowIdx];
        for (var c = fromCol; c < cells.length; c++) {
          final s = cells[c];
          if (s.isEmpty) continue;
          buf.write(s);
          for (var u = 0; u < s.length; u++) {
            unitRow.add(rowIdx);
            unitCol.add(c);
          }
        }
      }

      appendRow(r);
      var endR = r;
      while (endR + 1 < rowCount) {
        final curCells = allCells[endR];
        final lastCell = curCells.isNotEmpty ? curCells.last : '';
        final reachesEdge = lastCell.trim().isNotEmpty && !_isBoxDrawingGlyph(lastCell);
        final nextCells = allCells[endR + 1];
        // Agent TUIs break a long link at the edge and indent the rest under their gutter:
        // skip that indent, but only while the text at the edge is a link in progress.
        final indent = nextCells.indexWhere((c) => c.trim().isNotEmpty);
        if (!reachesEdge || indent < 0 || _isBoxDrawingGlyph(nextCells[indent])) break;
        // A row that starts an address of its own is the next link of a list.
        if (_startsAddress.hasMatch(nextCells.sublist(indent).join())) break;
        if (indent > 0) {
          final soFar = buf.toString();
          final tail = soFar.substring(soFar.lastIndexOf(RegExp(r'\s')) + 1);
          if (indent > _maxWrapIndent || !tail.contains('://')) break;
        }
        endR++;
        appendRow(endR, fromCol: indent);
      }

      // A wide glyph's second cell has no text of its own but belongs to the link.
      int wholeGlyph(int row, int col) {
        while (col + 1 < allCells[row].length && allCells[row][col + 1].isEmpty) {
          col++;
        }
        return col;
      }

      final logicalLine = buf.toString();
      if (logicalLine.contains('://')) {
        for (final d in RawttyUrlDetector.detectAll(logicalLine)) {
          if (d.start >= unitRow.length || d.end - 1 >= unitRow.length) continue;
          // Emit one segment per covered row, all pointing to the full unwrapped URL!
          var segRow = unitRow[d.start];
          var segStartCol = unitCol[d.start];
          var segEndCol = segStartCol;
          for (var i = d.start + 1; i < d.end; i++) {
            final ir = unitRow[i];
            final ic = unitCol[i];
            if (ir == segRow) {
              if (ic > segEndCol) segEndCol = ic;
            } else {
              byRow.putIfAbsent(segRow, () => <TerminalUrlMatch>[]).add(
                TerminalUrlMatch(
                  row: segRow,
                  startCol: segStartCol,
                  endCol: wholeGlyph(segRow, segEndCol),
                  url: d.url,
                ),
              );
              segRow = ir;
              segStartCol = ic;
              segEndCol = ic;
            }
          }
          byRow.putIfAbsent(segRow, () => <TerminalUrlMatch>[]).add(
            TerminalUrlMatch(
              row: segRow,
              startCol: segStartCol,
              endCol: wholeGlyph(segRow, segEndCol),
              url: d.url,
            ),
          );
        }
      }

      r = endR + 1;
    }

    // Links attached to other text. One whose cells all read as that same address is left to
    // the match above and opens directly. Any other replaces the text matches it overlaps, so
    // a label that looks like a different address cannot stand in for the real one.
    for (final entry in _rowLinks.entries) {
      if (entry.key >= rowCount) continue;
      for (final link in entry.value) {
        final uri = Uri.tryParse(link.uri);
        if (uri == null || !(uri.isScheme('http') || uri.isScheme('https')) || uri.host.isEmpty) {
          continue;
        }
        final shown = byRow.putIfAbsent(entry.key, () => <TerminalUrlMatch>[]);
        if (shown.any(
          (m) => m.url == link.uri && m.startCol <= link.startCol && m.endCol >= link.endCol,
        )) {
          continue;
        }
        shown.removeWhere(
          (m) => !m.showAddress && m.startCol <= link.endCol && m.endCol >= link.startCol,
        );
        shown.insert(
          0,
          TerminalUrlMatch(
            row: entry.key,
            startCol: link.startCol,
            endCol: link.endCol,
            url: link.uri,
            showAddress: true,
          ),
        );
      }
    }

    _cachedUrlsByRow = byRow;
    return _cachedUrlsByRow;
  }

  /// Detects all clickable `http://` and `https://` links on visible [row],
  /// including multi-row soft-wrapped URLs and wide/combining glyph alignment.
  List<TerminalUrlMatch> urlsInRow(int row) {
    if (row < 0 || row >= gridRows.length) return const [];
    return _urlsByRowCached()[row] ?? const [];
  }

  /// Returns the clickable hyperlink covering `(row, col)`, or `null`.
  TerminalUrlMatch? urlAt(int row, int col) {
    for (final m in urlsInRow(row)) {
      if (m.containsCol(col)) return m;
    }
    return null;
  }
}

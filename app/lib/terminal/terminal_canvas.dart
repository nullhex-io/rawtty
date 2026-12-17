import 'dart:async';
import 'dart:io';

import 'package:flutter/physics.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/rust_bridge.dart';
import '../theme/rawtty_theme.dart';
import 'terminal_view_model.dart';

const int _kRunFlagBold = 1 << 0;
const int _kRunFlagItalic = 1 << 1;
const int _kRunFlagFaint = 1 << 2;
const int _kRunFlagUnderline = 1 << 3;
const int _kRunFlagStrikethrough = 1 << 4;

/// Exact monospace cell metrics aligned to device pixel ratio.
class TerminalCellMetrics {
  const TerminalCellMetrics({
    required this.fontSize,
    required this.lineHeight,
    required this.rawCellWidth,
    required this.cellWidth,
    required this.cellHeight,
    required this.fontFamily,
  });

  final double fontSize;
  final double lineHeight;
  final double rawCellWidth;
  final double cellWidth;
  final double cellHeight;
  final String fontFamily;

  static TerminalCellMetrics measure({
    required double fontSize,
    required double devicePixelRatio,
    String? fontFamily,
    double lineHeight = 1.15,
  }) {
    final resolvedFamily = (fontFamily != null && fontFamily.isNotEmpty)
        ? fontFamily
        : (Platform.isIOS || Platform.isMacOS ? 'Menlo' : 'monospace');
    final clampedLineHeight = lineHeight.clamp(1.0, 1.45);
    final probe = TextPainter(
      text: TextSpan(
        text: 'MMMMMMMMMM',
        style: TextStyle(
          fontFamily: resolvedFamily,
          fontSize: fontSize,
          height: clampedLineHeight,
        ),
      ),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();

    final dpr = devicePixelRatio <= 0 ? 1.0 : devicePixelRatio;
    final rawW = probe.width / 10.0;
    final rawH = probe.height;
    probe.dispose();

    // Snap cell metrics to physical pixel grid; letterSpacing compensates exact advance per cell.
    final cellW = (rawW * dpr).ceilToDouble() / dpr;
    final cellH = (rawH * dpr).ceilToDouble() / dpr;

    return TerminalCellMetrics(
      fontSize: fontSize,
      lineHeight: clampedLineHeight,
      rawCellWidth: rawW.clamp(4.0, 48.0),
      cellWidth: cellW.clamp(4.0, 48.0),
      cellHeight: cellH.clamp(8.0, 64.0),
      fontFamily: resolvedFamily,
    );
  }
}

class _CachedBgRect {
  const _CachedBgRect({
    required this.left,
    required this.width,
    required this.color,
  });

  final double left;
  final double width;
  final Color color;
}

class _CachedTextRun {
  const _CachedTextRun({
    required this.painter,
    required this.x,
    required this.boxWidth,
    required this.isWide,
  });

  final TextPainter painter;
  final double x;
  final double boxWidth;
  final bool isWide;
}

class _CachedRowEntry {
  const _CachedRowEntry({
    required this.version,
    required this.bgs,
    required this.runs,
  });

  final int version;
  final List<_CachedBgRect> bgs;
  final List<_CachedTextRun> runs;

  void dispose() {
    for (final r in runs) {
      r.painter.dispose();
    }
  }
}

/// Persistent per-row shaped `TextPainter` cache so typing or cursor blinks only
/// shape the 1 dirty row instead of re-shaping 200+ runs across the entire terminal grid.
class TerminalRowRenderCache {
  TerminalViewModel? _viewModel;
  double _fontSize = -1;
  double _lineHeight = -1;
  String _fontFamily = '';
  double _cellWidth = -1;
  double _cellHeight = -1;
  String _themeId = '';
  bool _transparentDefaultBg = false;
  int _defaultFgArgb = 0;
  int _defaultBgArgb = 0;
  final Map<int, _CachedRowEntry> _rows = <int, _CachedRowEntry>{};

  void ensureStyle({
    required TerminalViewModel viewModel,
    required TerminalCellMetrics metrics,
    required RawttyThemePreset theme,
    required bool transparentDefaultBg,
    required int defaultFgArgb,
    required int defaultBgArgb,
    required int rowCount,
  }) {
    final styleChanged = !identical(_viewModel, viewModel) ||
        _fontSize != metrics.fontSize ||
        _lineHeight != metrics.lineHeight ||
        _fontFamily != metrics.fontFamily ||
        _cellWidth != metrics.cellWidth ||
        _cellHeight != metrics.cellHeight ||
        _themeId != theme.id ||
        _transparentDefaultBg != transparentDefaultBg ||
        _defaultFgArgb != defaultFgArgb ||
        _defaultBgArgb != defaultBgArgb;
    if (styleChanged) {
      dispose();
      _viewModel = viewModel;
      _fontSize = metrics.fontSize;
      _lineHeight = metrics.lineHeight;
      _fontFamily = metrics.fontFamily;
      _cellWidth = metrics.cellWidth;
      _cellHeight = metrics.cellHeight;
      _themeId = theme.id;
      _transparentDefaultBg = transparentDefaultBg;
      _defaultFgArgb = defaultFgArgb;
      _defaultBgArgb = defaultBgArgb;
    } else if (_rows.length > rowCount) {
      final staleKeys = _rows.keys.where((k) => k >= rowCount).toList();
      for (final k in staleKeys) {
        _rows.remove(k)?.dispose();
      }
    }
  }

  void clearRow(int y) {
    _rows.remove(y)?.dispose();
  }

  _CachedRowEntry _rowFor({
    required int y,
    required int version,
    required List<TerminalRun> runs,
    required TerminalViewModel viewModel,
    required TerminalCellMetrics metrics,
    required RawttyThemePreset theme,
    required bool transparentDefaultBg,
  }) {
    final existing = _rows[y];
    if (existing != null && existing.version == version) {
      return existing;
    }
    existing?.dispose();

    final cellW = metrics.cellWidth;
    final letterGap = metrics.cellWidth - metrics.rawCellWidth;
    final bgs = <_CachedBgRect>[];
    final cachedRuns = <_CachedTextRun>[];

    for (final run in runs) {
      if (run.bgArgb != viewModel.defaultBgArgb) {
        final bg = Color(run.bgArgb);
        bgs.add(
          _CachedBgRect(
            left: run.startCol * cellW,
            width: run.colSpan * cellW,
            color: transparentDefaultBg ? bg.withValues(alpha: 0.88) : bg,
          ),
        );
      }
    }

    for (final run in runs) {
      if (run.text.trim().isEmpty &&
          (run.flags & (_kRunFlagUnderline | _kRunFlagStrikethrough)) == 0) {
        continue;
      }
      Color baseFg;
      if (run.fgArgb == viewModel.defaultFgArgb) {
        if (run.bgArgb != viewModel.defaultBgArgb) {
          final cellBgLum = Color(run.bgArgb).computeLuminance();
          baseFg = cellBgLum < 0.35
              ? const Color(0xFFF1F5F9)
              : const Color(0xFF0F172A);
        } else {
          baseFg = theme.terminalFg;
        }
      } else {
        baseFg = Color(run.fgArgb);
        if (theme.isLight && run.bgArgb == viewModel.defaultBgArgb) {
          baseFg = TerminalPainter._adaptLightFg(baseFg);
        }
      }
      final fgColor = (run.flags & _kRunFlagFaint) != 0
          ? baseFg.withValues(alpha: 0.6)
          : baseFg;

      final TextDecoration decoration;
      final hasUl = (run.flags & _kRunFlagUnderline) != 0;
      final hasSt = (run.flags & _kRunFlagStrikethrough) != 0;
      if (hasUl && hasSt) {
        decoration = TextDecoration.combine(const [
          TextDecoration.underline,
          TextDecoration.lineThrough,
        ]);
      } else if (hasUl) {
        decoration = TextDecoration.underline;
      } else if (hasSt) {
        decoration = TextDecoration.lineThrough;
      } else {
        decoration = TextDecoration.none;
      }

      final tp = TextPainter(
        text: TextSpan(
          text: run.text,
          style: TextStyle(
            fontFamily: metrics.fontFamily,
            fontFamilyFallback: const ['Noto Sans Mono', 'Courier', 'sans-serif'],
            fontSize: metrics.fontSize,
            height: metrics.lineHeight,
            letterSpacing: run.isWide ? 0.0 : letterGap,
            color: fgColor,
            fontWeight: (run.flags & _kRunFlagBold) != 0
                ? FontWeight.w700
                : FontWeight.w400,
            fontStyle: (run.flags & _kRunFlagItalic) != 0
                ? FontStyle.italic
                : FontStyle.normal,
            decoration: decoration,
          ),
        ),
        textDirection: TextDirection.ltr,
        maxLines: 1,
      )..layout();

      cachedRuns.add(
        _CachedTextRun(
          painter: tp,
          x: run.startCol * cellW,
          boxWidth: run.colSpan * cellW,
          isWide: run.isWide,
        ),
      );
    }

    final entry = _CachedRowEntry(
      version: version,
      bgs: bgs,
      runs: cachedRuns,
    );
    _rows[y] = entry;
    return entry;
  }

  void dispose() {
    for (final entry in _rows.values) {
      entry.dispose();
    }
    _rows.clear();
  }
}

/// Row-cached Impeller `CustomPainter` rendering contiguous styled runs directly on Canvas.
/// Reuses shaped `TextPainter`s for every clean row so 120Hz typing & cursor blinks stay instant.
class TerminalPainter extends CustomPainter {
  TerminalPainter({
    required this.viewModel,
    required this.metrics,
    required this.theme,
    this.rowCache,
    this.selection,
    this.cursorStyleOverride = 'auto',
    this.transparentDefaultBg = false,
    this.anchorBottomOnOverflow = false,
  }) : _version = viewModel.paintVersion;

  final TerminalViewModel viewModel;
  final TerminalCellMetrics metrics;
  final RawttyThemePreset theme;
  final TerminalRowRenderCache? rowCache;
  final TerminalSelection? selection;
  final String cursorStyleOverride;
  final bool transparentDefaultBg;
  final bool anchorBottomOnOverflow;
  final int _version;

  static Color _adaptLightFg(Color c) {
    // Darken bright ANSI text (white/light-gray/bright-yellow) on light daylight backgrounds
    // so terminal output stays high-contrast even when remote TUIs assume a dark canvas.
    if (c.computeLuminance() <= 0.62) return c;
    final hsl = HSLColor.fromColor(c);
    return hsl.withLightness((hsl.lightness * 0.42).clamp(0.12, 0.40)).toColor();
  }

  /// Computes the top row index to paint while the soft keyboard is open and the virtual
  /// grid temporarily has more rows than fit in [viewportHeight], keeping the cursor and
  /// latest bottom output visible right above the keyboard.
  static int computeVisibleRowOffset({
    required TerminalViewModel viewModel,
    required double cellHeight,
    required double viewportHeight,
    required bool anchorBottomOnOverflow,
  }) {
    if (!anchorBottomOnOverflow) return 0;
    final rowCount = viewModel.gridRows.length;
    if (rowCount <= 0 || cellHeight <= 0 || viewportHeight <= 0) return 0;
    final visibleRows = (viewportHeight / cellHeight).floor().clamp(1, rowCount);
    if (rowCount <= visibleRows) return 0;
    var anchorRow = viewModel.cursor.visible
        ? viewModel.cursor.y.clamp(0, rowCount - 1)
        : 0;
    for (var r = rowCount - 1; r >= anchorRow; r--) {
      final runs = viewModel.gridRows[r];
      if (runs.any((run) => run.text.trim().isNotEmpty)) {
        anchorRow = r;
        break;
      }
    }
    if (anchorRow < visibleRows) return 0;
    return (anchorRow - visibleRows + 1).clamp(0, rowCount - visibleRows);
  }

  @override
  void paint(Canvas canvas, Size size) {
    // The grid is wider than the view while another device owns the terminal's size.
    canvas.clipRect(Offset.zero & size);
    if (!transparentDefaultBg) {
      final bgPaint = Paint()..color = theme.terminalBg;
      canvas.drawRect(Offset.zero & size, bgPaint);
    }

    final cellW = metrics.cellWidth;
    final cellH = metrics.cellHeight;
    final rowCount = viewModel.gridRows.length;
    final rowOffset = computeVisibleRowOffset(
      viewModel: viewModel,
      cellHeight: cellH,
      viewportHeight: size.height,
      anchorBottomOnOverflow: anchorBottomOnOverflow,
    );
    final rectPaint = Paint();
    final urlUnderlinePaint = Paint()
      ..color = theme.accentColor.withValues(alpha: 0.82)
      ..strokeWidth = 1.1;

    final cache = rowCache ?? TerminalRowRenderCache();
    final ownsCache = rowCache == null;
    cache.ensureStyle(
      viewModel: viewModel,
      metrics: metrics,
      theme: theme,
      transparentDefaultBg: transparentDefaultBg,
      defaultFgArgb: viewModel.defaultFgArgb,
      defaultBgArgb: viewModel.defaultBgArgb,
      rowCount: rowCount,
    );

    try {
      for (var y = rowOffset; y < rowCount; y++) {
        final top = (y - rowOffset) * cellH;
        if (top >= size.height) break;

        final runs = viewModel.gridRows[y];
        if (runs.isEmpty) {
          cache.clearRow(y);
          continue;
        }

        final rowVer = y < viewModel.rowVersions.length
            ? viewModel.rowVersions[y]
            : _version;
        final cached = cache._rowFor(
          y: y,
          version: rowVer,
          runs: runs,
          viewModel: viewModel,
          metrics: metrics,
          theme: theme,
          transparentDefaultBg: transparentDefaultBg,
        );

        // Pass 1: Non-default backgrounds
        for (final bg in cached.bgs) {
          rectPaint.color = bg.color;
          canvas.drawRect(
            Rect.fromLTWH(bg.left, top, bg.width, cellH),
            rectPaint,
          );
        }

        // Pass 2: Pre-shaped cached text runs
        for (final r in cached.runs) {
          if (r.isWide) {
            canvas.save();
            canvas.clipRect(Rect.fromLTWH(r.x, top, r.boxWidth, cellH));
            final dx = r.painter.width < r.boxWidth
                ? (r.boxWidth - r.painter.width) / 2.0
                : 0.0;
            r.painter.paint(canvas, Offset(r.x + dx, top));
            canvas.restore();
          } else {
            r.painter.paint(canvas, Offset(r.x, top));
          }
        }

        // Pass 2.2: Highlighted hyperlink underlines (O(1) cached by contentVersion, supports wrapped URLs)
        final rowUrls = viewModel.urlsInRow(y);
        if (rowUrls.isNotEmpty) {
          final ulY = top + cellH - 1.5;
          for (final u in rowUrls) {
            canvas.drawLine(
              Offset(u.startCol * cellW, ulY),
              Offset((u.endCol + 1) * cellW, ulY),
              urlUnderlinePaint,
            );
          }
        }
      }
    } finally {
      if (ownsCache) {
        cache.dispose();
      }
    }

    // Pass 2.5: Touch selection highlight overlay (zero TextPainter cache invalidation)
    final sel = selection;
    if (sel != null && viewModel.rows > 0 && viewModel.cols > 0) {
      final sRow = sel.start.row.clamp(0, viewModel.rows - 1);
      final eRow = sel.end.row.clamp(0, viewModel.rows - 1);
      final selPaint = Paint()
        ..color = theme.accentColor.withValues(alpha: 0.32);
      for (var r = sRow; r <= eRow; r++) {
        if (r < rowOffset) continue;
        final top = (r - rowOffset) * cellH;
        if (top >= size.height) break;
        final c0 = (r == sRow ? sel.start.col : 0).clamp(0, viewModel.cols - 1);
        final c1 = (r == eRow ? sel.end.col : viewModel.cols - 1)
            .clamp(c0, viewModel.cols - 1);
        canvas.drawRect(
          Rect.fromLTWH(c0 * cellW, top, (c1 - c0 + 1) * cellW, cellH),
          selPaint,
        );
      }
    }

    // Pass 3: Cursor overlay
    final cur = viewModel.cursor;
    if (cur.visible &&
        cur.y >= rowOffset &&
        cur.y < viewModel.rows &&
        cur.x < viewModel.cols) {
      final cx = cur.x * cellW;
      final cy = (cur.y - rowOffset) * cellH;
      final cursorPaint = Paint()
        ..color = theme.cursorColor.withValues(alpha: 0.88);

      final int effectiveStyle;
      switch (cursorStyleOverride) {
        case 'bar':
          effectiveStyle = 0;
        case 'block':
          effectiveStyle = 1;
        case 'underline':
          effectiveStyle = 2;
        default:
          effectiveStyle = cur.style;
      }

      switch (effectiveStyle) {
        case 0: // bar
          canvas.drawRect(Rect.fromLTWH(cx, cy, 2.0, cellH), cursorPaint);
        case 2: // underline
          canvas.drawRect(
            Rect.fromLTWH(cx, cy + cellH - 2.0, cellW, 2.0),
            cursorPaint,
          );
        case 3: // hollow block
          cursorPaint
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.5;
          canvas.drawRect(
            Rect.fromLTWH(cx + 0.75, cy + 0.75, cellW - 1.5, cellH - 1.5),
            cursorPaint,
          );
        default: // block
          cursorPaint.color = theme.cursorColor.withValues(alpha: 0.45);
          canvas.drawRect(Rect.fromLTWH(cx, cy, cellW, cellH), cursorPaint);
      }
    }
  }

  @override
  bool shouldRepaint(covariant TerminalPainter oldDelegate) {
    return !identical(oldDelegate.viewModel, viewModel) ||
        oldDelegate._version != _version ||
        oldDelegate.selection != selection ||
        oldDelegate.metrics.fontSize != metrics.fontSize ||
        oldDelegate.metrics.lineHeight != metrics.lineHeight ||
        oldDelegate.metrics.fontFamily != metrics.fontFamily ||
        oldDelegate.metrics.cellWidth != metrics.cellWidth ||
        oldDelegate.metrics.cellHeight != metrics.cellHeight ||
        oldDelegate.theme.id != theme.id ||
        oldDelegate.cursorStyleOverride != cursorStyleOverride ||
        oldDelegate.transparentDefaultBg != transparentDefaultBg ||
        oldDelegate.anchorBottomOnOverflow != anchorBottomOnOverflow;
  }
}

/// Interactive terminal viewport that tracks exact cell dimensions, resizes Rust/herdr-core
/// on orientation/keyboard inset changes, and supports vertical scrollback dragging.
class TerminalCanvasWidget extends StatefulWidget {
  const TerminalCanvasWidget({
    super.key,
    required this.viewModel,
    required this.fontSize,
    required this.onGridSizeChanged,
    required this.onTap,
    required this.onScrollLines,
    this.onCursorRect,
    this.onOpenLabelLink,
    this.tapOpensWithoutCursor = true,
    this.onArrowKeys,
    this.onOpenUrl,
    this.fontFamily,
    this.lineHeight = 1.15,
    this.theme,
    this.cursorStyleOverride = 'auto',
    this.transparentDefaultBg = false,
    this.hapticsEnabled = true,
    this.sessionKey,
  });

  final TerminalViewModel viewModel;
  final double fontSize;
  final String? fontFamily;
  final double lineHeight;
  final RawttyThemePreset? theme;
  final String cursorStyleOverride;
  final bool transparentDefaultBg;
  final bool hapticsEnabled;
  final String? sessionKey;
  final void Function(int cols, int rows) onGridSizeChanged;
  final VoidCallback onTap;
  final void Function(int deltaLines) onScrollLines;
  final void Function(String url)? onOpenUrl;

  /// Whether any tap calls [onTap] while no cursor is on screen. Pass false when the keyboard
  /// can be opened another way, so a tap on scrolled-back text does not bring it up.
  final bool tapOpensWithoutCursor;

  /// Presses arrow keys to take the cursor to a tapped place in the typing space: [right]
  /// columns (left when negative) and [down] rows (up when negative).
  final void Function(int right, int down)? onArrowKeys;

  /// A tap on a link whose visible text is not its address ([TerminalUrlMatch.showAddress]).
  final void Function(String url)? onOpenLabelLink;

  /// The cursor cell's rect in global logical pixels, or null while it is hidden or off screen.
  final ValueChanged<Rect?>? onCursorRect;

  @override
  State<TerminalCanvasWidget> createState() => _TerminalCanvasWidgetState();
}

class _TerminalCanvasWidgetState extends State<TerminalCanvasWidget>
    with SingleTickerProviderStateMixin {
  final TerminalRowRenderCache _rowCache = TerminalRowRenderCache();
  late final AnimationController _flingCtrl;
  TerminalCellMetrics? _cachedMetrics;
  double _cachedDpr = -1;
  double _cachedFontSize = -1;
  double _cachedLineHeight = -1;
  String? _cachedFontFamily;

  int _lastCols = 0;
  int _lastRows = 0;
  double _dragAccumPx = 0;
  double _lastFlingPx = 0;
  double _flingCellHeight = 16.0;
  bool _suppressedTapByFlingStop = false;
  TerminalSelection? _selection;
  String? _selectionExpectedText;
  TerminalCellPos? _handleDragAnchor;

  @override
  void initState() {
    super.initState();
    _flingCtrl = AnimationController.unbounded(vsync: this)
      ..addListener(_onFlingTick);
    widget.viewModel.addListener(_onViewModelChanged);
  }

  TerminalCellMetrics? _layoutMetrics;
  double _layoutHeight = 0;

  void _reportCursorRect() {
    final report = widget.onCursorRect;
    final metrics = _layoutMetrics;
    if (report == null || metrics == null || !mounted) return;
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return;
    final vm = widget.viewModel;
    final rowOffset = TerminalPainter.computeVisibleRowOffset(
      viewModel: vm,
      cellHeight: metrics.cellHeight,
      viewportHeight: _layoutHeight,
      anchorBottomOnOverflow: true,
    );
    final cur = vm.cursor;
    final top = (cur.y - rowOffset) * metrics.cellHeight;
    // A hidden cursor is parked wherever the program left it, not where the user types.
    if (!cur.visible ||
        cur.y < rowOffset ||
        top + metrics.cellHeight > box.size.height + 0.5) {
      report(null);
      return;
    }
    report(
      box.localToGlobal(Offset(cur.x * metrics.cellWidth, top)) &
          Size(metrics.cellWidth, metrics.cellHeight),
    );
  }

  /// A tap on another row of the prompt box: the column it aims for once the cursor is on
  /// that row, counted from the box's top rule because opening the keyboard moves the box.
  ({int boxRow, int col, DateTime until})? _pendingCursorTap;

  void _moveCursorTo(TerminalCellPos cell) {
    _pendingCursorTap = null;
    final press = widget.onArrowKeys;
    final vm = widget.viewModel;
    final down = vm.cursorRowsTo(cell.row);
    if (press == null || down == null) return;
    if (down == 0) {
      final right = vm.cursorStepsTo(cell.col);
      if (right != 0) press(right, 0);
      return;
    }
    // Which column the program puts the cursor in on the new row is its own choice, so the
    // sideways keys wait until the screen shows where it landed.
    final boxRow = vm.cursorRowInPromptBox;
    press(0, down);
    if (boxRow == null) return;
    _pendingCursorTap = (
      boxRow: boxRow + down,
      col: cell.col,
      until: DateTime.now().add(const Duration(seconds: 2)),
    );
  }

  void _onViewModelChanged() {
    _reportCursorRect();
    final pending = _pendingCursorTap;
    if (pending != null) {
      final vm = widget.viewModel;
      if (DateTime.now().isAfter(pending.until)) {
        _pendingCursorTap = null;
      } else if (vm.cursorRowInPromptBox == pending.boxRow) {
        _pendingCursorTap = null;
        final right = vm.cursorStepsTo(pending.col);
        if (right != 0) widget.onArrowKeys?.call(right, 0);
      }
    }
    final sel = _selection;
    if (sel == null || !mounted) return;
    final currentText = widget.viewModel.extractText(sel);
    if (_selectionExpectedText != null && currentText != _selectionExpectedText) {
      // Output shifted under the selected cells -> dismiss stale selection rather than copying wrong text.
      setState(() {
        _selection = null;
        _selectionExpectedText = null;
        _handleDragAnchor = null;
      });
    }
  }

  void _setSelection(TerminalSelection? next) {
    setState(() {
      _selection = next;
      _selectionExpectedText =
          next == null ? null : widget.viewModel.extractText(next);
    });
  }

  void _stopFling() {
    if (_flingCtrl.isAnimating) {
      _flingCtrl.stop();
    }
    _lastFlingPx = 0;
  }

  void _onFlingTick() {
    if (!mounted || _selection != null) {
      _stopFling();
      return;
    }
    final pos = _flingCtrl.value;
    final deltaPx = pos - _lastFlingPx;
    _lastFlingPx = pos;
    _dragAccumPx += deltaPx;
    final step = _flingCellHeight > 0 ? _flingCellHeight : 16.0;
    final lines = (_dragAccumPx / step).truncate();
    if (lines != 0) {
      _dragAccumPx -= lines * step;
      widget.onScrollLines(-lines);
    }
  }

  @override
  void didUpdateWidget(covariant TerminalCanvasWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.viewModel, widget.viewModel)) {
      oldWidget.viewModel.removeListener(_onViewModelChanged);
      widget.viewModel.addListener(_onViewModelChanged);
    }
    if (!identical(oldWidget.viewModel, widget.viewModel) ||
        oldWidget.sessionKey != widget.sessionKey) {
      _stopFling();
      _dragAccumPx = 0;
      _selection = null;
      _selectionExpectedText = null;
      _handleDragAnchor = null;
      _pendingCursorTap = null;
    }
  }

  @override
  void dispose() {
    widget.viewModel.removeListener(_onViewModelChanged);
    _flingCtrl.removeListener(_onFlingTick);
    _flingCtrl.dispose();
    _rowCache.dispose();
    super.dispose();
  }

  TerminalCellPos _cellFromLocal(
    Offset local,
    TerminalCellMetrics metrics,
    double viewportHeight,
    bool anchorBottom,
  ) {
    final maxRow = widget.viewModel.rows > 0 ? widget.viewModel.rows - 1 : 0;
    final maxCol = widget.viewModel.cols > 0 ? widget.viewModel.cols - 1 : 0;
    final rowOffset = TerminalPainter.computeVisibleRowOffset(
      viewModel: widget.viewModel,
      cellHeight: metrics.cellHeight,
      viewportHeight: viewportHeight,
      anchorBottomOnOverflow: anchorBottom,
    );
    final row =
        ((local.dy / metrics.cellHeight).floor() + rowOffset).clamp(0, maxRow);
    final col = (local.dx / metrics.cellWidth).floor().clamp(0, maxCol);
    return TerminalCellPos(row, col);
  }

  Future<void> _copyText(String text, {required String label}) async {
    if (text.isEmpty) {
      if (mounted) _setSelection(null);
      return;
    }
    await Clipboard.setData(ClipboardData(text: text));
    if (widget.hapticsEnabled) {
      unawaited(HapticFeedback.lightImpact());
    }
    if (!mounted) return;
    _setSelection(null);
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          duration: const Duration(milliseconds: 1400),
          content: Text(label),
        ),
      );
  }

  TerminalCellMetrics _resolveMetrics(double dpr) {
    if (_cachedMetrics != null &&
        _cachedDpr == dpr &&
        _cachedFontSize == widget.fontSize &&
        _cachedLineHeight == widget.lineHeight &&
        _cachedFontFamily == widget.fontFamily) {
      return _cachedMetrics!;
    }
    _cachedDpr = dpr;
    _cachedFontSize = widget.fontSize;
    _cachedLineHeight = widget.lineHeight;
    _cachedFontFamily = widget.fontFamily;
    _cachedMetrics = TerminalCellMetrics.measure(
      fontSize: widget.fontSize,
      devicePixelRatio: dpr,
      fontFamily: widget.fontFamily,
      lineHeight: widget.lineHeight,
    );
    return _cachedMetrics!;
  }

  @override
  Widget build(BuildContext context) {
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final resolvedTheme = widget.theme ?? RawttyThemePreset.all.first;
    final metrics = _resolveMetrics(dpr);

    return LayoutBuilder(
      builder: (context, constraints) {
        final cols = (constraints.maxWidth / metrics.cellWidth)
            .floor()
            .clamp(20, 400);
        final rows = (constraints.maxHeight / metrics.cellHeight)
            .floor()
            .clamp(4, 200);
        // The grid has more rows than fit while the keyboard opens, and for as long as another
        // device owns the terminal's size: show the bottom rows then.
        const anchorBottom = true;

        if (widget.onCursorRect != null) {
          _layoutMetrics = metrics;
          _layoutHeight = constraints.maxHeight;
          // After layout: the canvas moves when the keyboard opens or the pane resizes.
          WidgetsBinding.instance.addPostFrameCallback((_) => _reportCursorRect());
        }

        if (cols != _lastCols || rows != _lastRows) {
          _lastCols = cols;
          _lastRows = rows;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) {
              widget.onGridSizeChanged(cols, rows);
            }
          });
        }

        final sel = _selection;
        final canvasCore = Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: (_) {
            if (_flingCtrl.isAnimating) {
              _stopFling();
              _dragAccumPx = 0;
              _suppressedTapByFlingStop = true;
            } else {
              _suppressedTapByFlingStop = false;
            }
          },
          child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapUp: (details) {
            if (_suppressedTapByFlingStop) {
              _suppressedTapByFlingStop = false;
              return;
            }
            if (_selection != null) {
              _setSelection(null);
              return;
            }
            final cell = _cellFromLocal(
              details.localPosition,
              metrics,
              constraints.maxHeight,
              anchorBottom,
            );
            if (widget.onOpenUrl != null || widget.onOpenLabelLink != null) {
              final urlMatch = widget.viewModel.urlAt(cell.row, cell.col);
              final open = urlMatch == null
                  ? null
                  : (urlMatch.showAddress ? widget.onOpenLabelLink : widget.onOpenUrl);
              if (urlMatch != null && open != null) {
                if (widget.hapticsEnabled) {
                  unawaited(HapticFeedback.selectionClick());
                }
                open(urlMatch.url);
                return;
              }
            }
            // A tap brings up the keyboard only where the user types, not on other text.
            final vm = widget.viewModel;
            if (vm.isTypingRow(cell.row) ||
                (!vm.cursor.visible && widget.tapOpensWithoutCursor)) {
              widget.onTap();
            }
            _moveCursorTo(cell);
          },
          onTapCancel: () => _suppressedTapByFlingStop = false,
          onLongPressStart: (details) {
            _stopFling();
            _dragAccumPx = 0;
            final cell = _cellFromLocal(
              details.localPosition,
              metrics,
              constraints.maxHeight,
              anchorBottom,
            );
            final bounds = widget.viewModel.wordBoundsAt(cell.row, cell.col);
            if (widget.hapticsEnabled) {
              unawaited(HapticFeedback.selectionClick());
            }
            _setSelection(
              TerminalSelection(
                anchor: TerminalCellPos(cell.row, bounds.$1),
                extent: TerminalCellPos(cell.row, bounds.$2),
              ),
            );
          },
          onLongPressMoveUpdate: (details) {
            if (_selection == null) return;
            final cell = _cellFromLocal(
              details.localPosition,
              metrics,
              constraints.maxHeight,
              anchorBottom,
            );
            if (cell != _selection!.extent) {
              _setSelection(
                TerminalSelection(
                  anchor: _selection!.anchor,
                  extent: cell,
                ),
              );
            }
          },
          onVerticalDragStart: (_) {
            _stopFling();
            _dragAccumPx = 0;
            _suppressedTapByFlingStop = false;
          },
          onVerticalDragUpdate: (details) {
            if (_selection != null) return;
            _dragAccumPx += details.delta.dy;
            final lines = (_dragAccumPx / metrics.cellHeight).truncate();
            if (lines != 0) {
              _dragAccumPx -= lines * metrics.cellHeight;
              // Dragging down scrolls back into history (negative delta in Ghostty).
              widget.onScrollLines(-lines);
            }
          },
          onVerticalDragEnd: (details) {
            if (_selection != null) {
              _dragAccumPx = 0;
              return;
            }
            final vy = details.velocity.pixelsPerSecond.dy;
            if (vy.abs() < 220.0) {
              // Deliberate slow positioning drags stop cleanly when the finger lifts.
              _dragAccumPx = 0;
              return;
            }
            // Progressive ramp from 0 above the deadzone: gentle flicks stay slow and controllable
            // at the start, while hard fast swipes still reach deep scrollback cleanly.
            final excess = vy.abs() - 220.0;
            final factor = (0.45 + (excess / 3000.0) * 0.45).clamp(0.45, 0.90);
            final scaledVy = (vy.sign * excess * factor).clamp(-5500.0, 5500.0);
            final minVel = metrics.cellHeight * 2.5;
            if (scaledVy.abs() <= minVel) {
              _dragAccumPx = 0;
              return;
            }
            _flingCellHeight = metrics.cellHeight;
            _lastFlingPx = 0.0;
            // Stop cleanly as soon as velocity drops below ~2.5 lines/s so there is zero dead tail
            // swallowing taps after visible scrolling stops!
            final sim = FrictionSimulation(
              0.04,
              0.0,
              scaledVy,
              tolerance: Tolerance(velocity: minVel),
            );
            _flingCtrl.animateWith(sim);
          },
          onVerticalDragCancel: () {
            _stopFling();
            _dragAccumPx = 0;
          },
          child: ListenableBuilder(
            listenable: widget.viewModel,
            builder: (context, _) {
              return RepaintBoundary(
                child: CustomPaint(
                  size: Size(constraints.maxWidth, constraints.maxHeight),
                  painter: TerminalPainter(
                    viewModel: widget.viewModel,
                    metrics: metrics,
                    theme: resolvedTheme,
                    rowCache: _rowCache,
                    selection: _selection,
                    cursorStyleOverride: widget.cursorStyleOverride,
                    transparentDefaultBg: widget.transparentDefaultBg,
                    anchorBottomOnOverflow: anchorBottom,
                  ),
                ),
              );
            },
          ),
          ),
        );

        // Always return Stack with canvasCore as child 0 so toggling `_selection` in
        // `onLongPressStart` never unmounts/recreates the GestureDetector mid-drag!
        final rowOffset = TerminalPainter.computeVisibleRowOffset(
          viewModel: widget.viewModel,
          cellHeight: metrics.cellHeight,
          viewportHeight: constraints.maxHeight,
          anchorBottomOnOverflow: anchorBottom,
        );
        final List<Widget> overlayWidgets;
        if (sel == null || sel.end.row < rowOffset) {
          overlayWidgets = const [];
        } else {
          final startX = (sel.start.col * metrics.cellWidth)
              .clamp(0.0, constraints.maxWidth);
          final startY = ((sel.start.row - rowOffset) * metrics.cellHeight)
              .clamp(0.0, constraints.maxHeight);
          final endX = ((sel.end.col + 1) * metrics.cellWidth)
              .clamp(0.0, constraints.maxWidth);
          final endY = ((sel.end.row - rowOffset + 1) * metrics.cellHeight)
              .clamp(0.0, constraints.maxHeight);

          const barHeight = 36.0;
          final preferAbove = startY >= barHeight + 12.0;
          final barTop = preferAbove
              ? (startY - barHeight - 8.0)
              : (endY + 10.0).clamp(
                  6.0,
                  (constraints.maxHeight - barHeight - 6.0)
                      .clamp(6.0, double.infinity),
                );
          final midX = (startX + endX) / 2.0;
          const barEstWidth = 228.0;
          final barLeft = (midX - barEstWidth / 2.0).clamp(
            8.0,
            (constraints.maxWidth - barEstWidth - 8.0)
                .clamp(8.0, double.infinity),
          );

          final maxHandleLeft =
              (constraints.maxWidth - 26.0).clamp(-10.0, double.infinity);
          final maxHandleTop =
              (constraints.maxHeight - 26.0).clamp(-10.0, double.infinity);

          overlayWidgets = [
            // Start handle (top-left of selection)
            Positioned(
              left: (startX - 18.0).clamp(-10.0, maxHandleLeft),
              top: (startY - 18.0).clamp(-10.0, maxHandleTop),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onPanStart: (_) => _handleDragAnchor = sel.end,
                onPanUpdate: (d) {
                  final box = context.findRenderObject() as RenderBox?;
                  if (box == null) return;
                  final local = box.globalToLocal(d.globalPosition);
                  final cell = _cellFromLocal(local, metrics, constraints.maxHeight, anchorBottom);
                  _setSelection(
                    TerminalSelection(
                      anchor: _handleDragAnchor ?? sel.end,
                      extent: cell,
                    ),
                  );
                },
                onPanEnd: (_) => _handleDragAnchor = null,
                onPanCancel: () => _handleDragAnchor = null,
                child: SizedBox(
                  width: 36,
                  height: 36,
                  child: Center(
                    child: Container(
                      width: 14,
                      height: 14,
                      decoration: BoxDecoration(
                        color: resolvedTheme.accentColor,
                        shape: BoxShape.circle,
                        border: Border.all(color: Colors.white, width: 2),
                        boxShadow: const [
                          BoxShadow(color: Color(0x66000000), blurRadius: 4),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
            // End handle (bottom-right of selection)
            Positioned(
              left: (endX - 18.0).clamp(-10.0, maxHandleLeft),
              top: (endY - 18.0).clamp(-10.0, maxHandleTop),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onPanStart: (_) => _handleDragAnchor = sel.start,
                onPanUpdate: (d) {
                  final box = context.findRenderObject() as RenderBox?;
                  if (box == null) return;
                  final local = box.globalToLocal(d.globalPosition);
                  final cell = _cellFromLocal(local, metrics, constraints.maxHeight, anchorBottom);
                  _setSelection(
                    TerminalSelection(
                      anchor: _handleDragAnchor ?? sel.start,
                      extent: cell,
                    ),
                  );
                },
                onPanEnd: (_) => _handleDragAnchor = null,
                onPanCancel: () => _handleDragAnchor = null,
                child: SizedBox(
                  width: 36,
                  height: 36,
                  child: Center(
                    child: Container(
                      width: 14,
                      height: 14,
                      decoration: BoxDecoration(
                        color: resolvedTheme.accentColor,
                        shape: BoxShape.circle,
                        border: Border.all(color: Colors.white, width: 2),
                        boxShadow: const [
                          BoxShadow(color: Color(0x66000000), blurRadius: 4),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
            // Floating Copy / Line / Screen toolbar
            Positioned(
              left: barLeft,
              top: barTop,
              child: Material(
                elevation: 8,
                borderRadius: BorderRadius.circular(10),
                color: resolvedTheme.surfaceBg,
                child: Container(
                  height: barHeight,
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: resolvedTheme.accentColor.withValues(alpha: 0.55),
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _SelActionBtn(
                        label: 'Copy',
                        accent: resolvedTheme.accentColor,
                        primary: true,
                        onTap: () => _copyText(
                          widget.viewModel.extractText(sel),
                          label: 'Copied selection',
                        ),
                      ),
                      _SelActionBtn(
                        label: 'Line',
                        accent: resolvedTheme.textPrimary,
                        onTap: () => _copyText(
                          widget.viewModel.extractLine(sel.start.row),
                          label: 'Copied line',
                        ),
                      ),
                      _SelActionBtn(
                        label: 'Screen',
                        accent: resolvedTheme.textPrimary,
                        onTap: () => _copyText(
                          widget.viewModel.extractVisibleScreen(),
                          label: 'Copied visible screen',
                        ),
                      ),
                      IconButton(
                        tooltip: 'Dismiss selection',
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(
                          minWidth: 28,
                          minHeight: 28,
                        ),
                        icon: Icon(
                          Icons.close,
                          size: 16,
                          color: resolvedTheme.textMuted,
                        ),
                        onPressed: () => _setSelection(null),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ];
        }

        return Stack(
          clipBehavior: Clip.none,
          children: [
            canvasCore,
            ...overlayWidgets,
          ],
        );
      },
    );
  }
}

class _SelActionBtn extends StatelessWidget {
  const _SelActionBtn({
    required this.label,
    required this.accent,
    required this.onTap,
    this.primary = false,
  });

  final String label;
  final Color accent;
  final VoidCallback onTap;
  final bool primary;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        margin: const EdgeInsets.symmetric(horizontal: 2),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: primary ? accent.withValues(alpha: 0.2) : Colors.transparent,
          borderRadius: BorderRadius.circular(7),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12,
            fontWeight: primary ? FontWeight.w700 : FontWeight.w600,
            color: accent,
          ),
        ),
      ),
    );
  }
}

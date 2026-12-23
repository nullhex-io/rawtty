import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/gestures.dart' show kTouchSlop;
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

/// How each box-drawing character U+2500..U+257F is drawn, as hex digits `MMMFNURDL`:
/// the weight of the up, right, down and left arm (1 light, 2 heavy, 3 double), N dashes
/// per cell, F = 1 for a rounded corner or 2 for diagonals (L = 1 rising, 2 falling), and
/// for a character with a double line MMM, which of the nine squares where its lines
/// meet are filled (bit 0 top left, row by row).
///
/// These are drawn on the cell grid, not as text: a font that lacks them hands them to a
/// fallback font of another width, which pushes a table's borders out of line with its
/// text, and glyphs leave gaps between cells and rows.
const List<int> _kBoxSpecs = [
  0x0101, 0x0202, 0x1010, 0x2020, 0x30101, 0x30202, 0x31010, 0x32020, // ─━│┃┄┅┆┇
  0x40101, 0x40202, 0x41010, 0x42020, 0x0110, 0x0210, 0x0120, 0x0220, // ┈┉┊┋┌┍┎┏
  0x0011, 0x0012, 0x0021, 0x0022, 0x1100, 0x1200, 0x2100, 0x2200, // ┐┑┒┓└┕┖┗
  0x1001, 0x1002, 0x2001, 0x2002, 0x1110, 0x1210, 0x2110, 0x1120, // ┘┙┚┛├┝┞┟
  0x2120, 0x2210, 0x1220, 0x2220, 0x1011, 0x1012, 0x2011, 0x1021, // ┠┡┢┣┤┥┦┧
  0x2021, 0x2012, 0x1022, 0x2022, 0x0111, 0x0112, 0x0211, 0x0212, // ┨┩┪┫┬┭┮┯
  0x0121, 0x0122, 0x0221, 0x0222, 0x1101, 0x1102, 0x1201, 0x1202, // ┰┱┲┳┴┵┶┷
  0x2101, 0x2102, 0x2201, 0x2202, 0x1111, 0x1112, 0x1211, 0x1212, // ┸┹┺┻┼┽┾┿
  0x2111, 0x1121, 0x2121, 0x2112, 0x2211, 0x1122, 0x1221, 0x2212, // ╀╁╂╃╄╅╆╇
  0x1222, 0x2122, 0x2221, 0x2222, 0x20101, 0x20202, 0x21010, 0x22020, // ╈╉╊╋╌╍╎╏
  0x1C7000303, 0x16D003030, 0x196000310, 0x178000130, 0x14F000330, 0x0D3000013, // ═║╒╓╔╕
  0x178000031, 0x167000033, 0x196001300, 0x03D003100, 0x1CD003300, 0x0D3001003, // ╖╗╘╙╚╛
  0x03D003001, 0x1E5003003, 0x196001310, 0x16D003130, 0x14D003330, 0x0D3001013, // ╜╝╞╟╠╡
  0x16D003031, 0x165003033, 0x1C7000313, 0x178000131, 0x147000333, 0x1C7001303, // ╢╣╤╥╦╧
  0x03D003101, 0x1C5003303, 0x1D7001313, 0x17D003131, 0x145003333, // ╨╩╪╫╬
  0x100110, 0x100011, 0x101001, 0x101100, 0x200001, 0x200002, 0x200003, // ╭╮╯╰╱╲╳
  0x0001, 0x1000, 0x0100, 0x0010, 0x0002, 0x2000, 0x0200, 0x0020, // ╴╵╶╷╸╹╺╻
  0x0201, 0x1020, 0x0102, 0x2010, // ╼╽╾╿
];

int _boxSpec(int codeUnit) =>
    codeUnit >= 0x2500 && codeUnit <= 0x257F ? _kBoxSpecs[codeUnit - 0x2500] : 0;

class _CachedBox {
  const _CachedBox(this.col, this.spec, this.color);

  final int col;
  final int spec;
  final Color color;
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
    required this.boxes,
  });

  final int version;
  final List<_CachedBgRect> bgs;
  final List<_CachedTextRun> runs;
  final List<_CachedBox> boxes;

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
    final boxes = <_CachedBox>[];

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

      // Box-drawing characters leave the text, a space holding their cell.
      var text = run.text;
      if (!run.isWide && text.codeUnits.any((u) => _boxSpec(u) != 0)) {
        final kept = StringBuffer();
        var col = run.startCol;
        for (final cell in text.characters) {
          final spec = cell.length == 1 ? _boxSpec(cell.codeUnitAt(0)) : 0;
          if (spec != 0) {
            boxes.add(_CachedBox(col, spec, fgColor));
            kept.write(' ');
          } else {
            kept.write(cell);
          }
          col++;
        }
        text = kept.toString();
        if (text.trim().isEmpty &&
            (run.flags & (_kRunFlagUnderline | _kRunFlagStrikethrough)) == 0) {
          continue;
        }
      }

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
          text: text,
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
      boxes: boxes,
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

  /// Draws one box-drawing character ([_kBoxSpecs]) so that its lines meet the edges of
  /// its cell, where the next cell's lines start.
  static void _paintBox(
    Canvas canvas,
    int spec,
    double x,
    double top,
    double w,
    double h,
    Paint paint,
  ) {
    final light = math.max(1.0, (h / 14).roundToDouble());
    double thick(int weight) => weight == 2 ? light * 2 : light;
    final up = spec >> 12 & 0xF;
    final right = spec >> 8 & 0xF;
    final down = spec >> 4 & 0xF;
    final left = spec & 0xF;
    final dashes = spec >> 16 & 0xF;
    // Whole pixels, so every cell of a column or row draws its line in the same place.
    double lineX(int weight) => (x + w / 2 - thick(weight) / 2).roundToDouble();
    double lineY(int weight) => (top + h / 2 - thick(weight) / 2).roundToDouble();
    final vWeight = math.max(up, down);
    final hWeight = math.max(left, right);

    Paint stroke() => Paint()
      ..color = paint.color
      ..style = PaintingStyle.stroke
      ..strokeWidth = light;
    if (spec & 0x200000 != 0) {
      if (left & 1 != 0) {
        canvas.drawLine(Offset(x, top + h), Offset(x + w, top), stroke());
      }
      if (left & 2 != 0) {
        canvas.drawLine(Offset(x, top), Offset(x + w, top + h), stroke());
      }
      return;
    }
    if (spec >> 24 != 0) {
      // Double lines are two light lines a light line apart. Where the character's lines
      // meet, three squares by three, the table says which squares belong to them.
      double colX(int i) => lineX(1) + i * light;
      double rowY(int j) => lineY(1) + j * light;
      for (var j = -1; j <= 1; j++) {
        for (var i = -1; i <= 1; i++) {
          if (spec >> (24 + (j + 1) * 3 + i + 1) & 1 != 0) {
            canvas.drawRect(Rect.fromLTWH(colX(i), rowY(j), light, light), paint);
          }
        }
      }
      void arm(int weight, Rect Function(int offset) line) {
        if (weight == 1) {
          canvas.drawRect(line(0), paint);
        } else if (weight == 3) {
          canvas.drawRect(line(-1), paint);
          canvas.drawRect(line(1), paint);
        }
      }

      arm(up, (o) => Rect.fromLTRB(colX(o), top, colX(o) + light, rowY(-1)));
      arm(down, (o) => Rect.fromLTRB(colX(o), rowY(1) + light, colX(o) + light, top + h));
      arm(left, (o) => Rect.fromLTRB(x, rowY(o), colX(-1), rowY(o) + light));
      arm(right, (o) => Rect.fromLTRB(colX(1) + light, rowY(o), x + w, rowY(o) + light));
      return;
    }
    if (spec & 0x100000 != 0) {
      // A rounded corner: one vertical and one horizontal arm joined by a curve.
      final cx = lineX(1) + light / 2;
      final cy = lineY(1) + light / 2;
      final ySign = down != 0 ? 1.0 : -1.0;
      final xSign = right != 0 ? 1.0 : -1.0;
      // No further than the nearer edge the curve heads for.
      final r = math.min(
        right != 0 ? x + w - cx : cx - x,
        down != 0 ? top + h - cy : cy - top,
      );
      final path = Path()
        ..moveTo(cx, down != 0 ? top + h : top)
        ..lineTo(cx, cy + ySign * r)
        ..quadraticBezierTo(cx, cy, cx + xSign * r, cy)
        ..lineTo(right != 0 ? x + w : x, cy);
      canvas.drawPath(path, stroke());
      return;
    }
    if (dashes != 0) {
      final gap = (hWeight != 0 ? w : h) / dashes / 5;
      for (var i = 0; i < dashes; i++) {
        canvas.drawRect(
          hWeight != 0
              ? Rect.fromLTRB(
                  x + w * i / dashes + gap,
                  lineY(hWeight),
                  x + w * (i + 1) / dashes - gap,
                  lineY(hWeight) + thick(hWeight),
                )
              : Rect.fromLTRB(
                  lineX(vWeight),
                  top + h * i / dashes + gap,
                  lineX(vWeight) + thick(vWeight),
                  top + h * (i + 1) / dashes - gap,
                ),
          paint,
        );
      }
      return;
    }
    // The middle, where the arms meet, is drawn once and each arm stops at it: nothing
    // overlaps, so a faint line keeps one shade along its length.
    final midLeft = lineX(math.max(vWeight, 1));
    final midRight = midLeft + thick(math.max(vWeight, 1));
    final midTop = lineY(math.max(hWeight, 1));
    final midBottom = midTop + thick(math.max(hWeight, 1));
    canvas.drawRect(Rect.fromLTRB(midLeft, midTop, midRight, midBottom), paint);
    if (up != 0) {
      canvas.drawRect(
        Rect.fromLTRB(lineX(up), top, lineX(up) + thick(up), midTop),
        paint,
      );
    }
    if (down != 0) {
      canvas.drawRect(
        Rect.fromLTRB(lineX(down), midBottom, lineX(down) + thick(down), top + h),
        paint,
      );
    }
    if (left != 0) {
      canvas.drawRect(
        Rect.fromLTRB(x, lineY(left), midLeft, lineY(left) + thick(left)),
        paint,
      );
    }
    if (right != 0) {
      canvas.drawRect(
        Rect.fromLTRB(midRight, lineY(right), x + w, lineY(right) + thick(right)),
        paint,
      );
    }
  }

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
    final offset = (anchorRow - visibleRows + 1).clamp(0, rowCount - visibleRows);
    // Where the user types stays on screen, even with rows below it (an editor, a menu).
    final cursor = viewModel.cursor;
    return cursor.visible && cursor.y < offset ? cursor.y : offset;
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
    // Not anti-aliased: on a screen with a fractional pixel ratio the rectangles of a
    // box-drawing character meet between pixels, and smoothed edges would leave seams.
    final boxPaint = Paint()..isAntiAlias = false;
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

        for (final b in cached.boxes) {
          boxPaint.color = b.color;
          _paintBox(canvas, b.spec, b.col * cellW, top, cellW, cellH, boxPaint);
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
      final firstRow = math.max(sel.start.row, rowOffset);
      final lastRow = math.min(sel.end.row, viewModel.rows - 1);
      final selPaint = Paint()
        ..color = theme.accentColor.withValues(alpha: 0.32);
      for (var r = firstRow; r <= lastRow; r++) {
        final top = (r - rowOffset) * cellH;
        if (top >= size.height) break;
        final c0 = (r == sel.start.row ? sel.start.col : 0).clamp(0, viewModel.cols - 1);
        final c1 = (r == sel.end.row ? sel.end.col : viewModel.cols - 1)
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
    this.onScrollHistory,
    this.onSelectionText,
    this.onCursorRect,
    this.onOpenLabelLink,
    this.tapOpensWithoutCursor = true,
    this.onArrowKeys,
    this.onOpenUrl,
    this.onOpenPath,
    this.fontFamily,
    this.lineHeight = 1.15,
    this.theme,
    this.cursorStyleOverride = 'auto',
    this.transparentDefaultBg = false,
    this.hapticsEnabled = true,
    this.sessionKey,
    this.fitWidth = false,
    this.keyboardCover = 0,
  });

  /// How much taller this view is with the keyboard closed. The size asked of the host is that
  /// of the closed-keyboard view, so opening the keyboard never resizes a shared session.
  final double keyboardCover;

  /// Shrinks the cells until a grid wider than this view fits its width, as far as the
  /// smallest cell allows. For a terminal watched at another device's size.
  final bool fitWidth;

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

  /// Scrolls the local history only, while a selection is dragged at the edge of the view.
  /// Null where a selection cannot go past the edge.
  final void Function(int deltaLines)? onScrollHistory;

  /// Reads the text between two cells, both included, with the rows numbered as in
  /// [TerminalSnapshot.historyTop]. What it throws is shown to the user. Without it a copy
  /// takes only the text in view.
  final Future<String> Function(
    int epoch,
    int startRow,
    int startCol,
    int endRow,
    int endCol,
  )? onSelectionText;
  final void Function(String url)? onOpenUrl;

  /// `Open` on a selection that looks like the path of a file.
  final void Function(String path)? onOpenPath;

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
  // What the view showed when the selection was last set or moved.
  Map<int, String> _selectionRows = const {};
  int _selectionTop = 0;
  int _selectionEpoch = 0;

  // A selection being dragged: where the drag began, and the finger, both in this view.
  Offset _dragFrom = Offset.zero;
  Offset? _finger;
  Timer? _edgeTimer;
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    _flingCtrl = AnimationController.unbounded(vsync: this)
      ..addListener(_onFlingTick);
    widget.viewModel.addListener(_onViewModelChanged);
    _lifecycle = AppLifecycleListener(onInactive: _stopEdgeScroll);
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
    final rowOffset = _rowOffset();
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

  int _fitCols = 0;

  void _onViewModelChanged() {
    if (widget.fitWidth && widget.viewModel.cols != _fitCols && mounted) {
      // The cell size follows the grid's width here, so lay out again.
      setState(() {});
    }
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
    final vm = widget.viewModel;
    if (vm.historyEpoch != _selectionEpoch) {
      _setSelection(null);
      return;
    }
    final down = _selectionTop - vm.historyTop;
    if (down != 0 && widget.onSelectionText == null) {
      // Nothing here can read the lines that leave the view: a copy would miss them.
      _setSelection(null);
      return;
    }
    final moved = sel.movedBy(down);
    final rows = vm.selectedRows(moved);
    // Selected text that changed in place: drop the selection rather than copy other text.
    if (_selectionRows.entries.any((e) => (rows[e.key + down] ?? e.value) != e.value)) {
      _setSelection(null);
      return;
    }
    _setSelection(
      _edgeTimer == null
          ? moved
          : TerminalSelection(anchor: moved.anchor, extent: _cellFromLocal(_finger!)),
    );
  }

  void _setSelection(TerminalSelection? next) {
    final vm = widget.viewModel;
    if (next == null) _stopEdgeScroll();
    setState(() {
      _selection = next;
      _selectionRows = next == null ? const {} : vm.selectedRows(next);
      _selectionTop = vm.historyTop;
      _selectionEpoch = vm.historyEpoch;
    });
  }

  void _dragTo(Offset local) {
    final sel = _selection;
    if (sel == null) return;
    _finger = local;
    final cell = _cellFromLocal(local);
    if (cell != sel.extent) {
      _setSelection(TerminalSelection(anchor: sel.anchor, extent: cell));
    }
    if (_edgeLines() == 0) {
      _edgeTimer?.cancel();
      _edgeTimer = null;
    } else {
      _edgeTimer ??= Timer.periodic(const Duration(milliseconds: 80), (_) {
        // The selection grows when the scrolled view arrives (_onViewModelChanged).
        final lines = _edgeLines();
        if (lines != 0) widget.onScrollHistory?.call(lines);
      });
    }
  }

  /// Lines to scroll per step for the finger's place in the top or bottom edge zone, more the
  /// deeper it is (up when negative), or 0 outside both.
  int _edgeLines() {
    final finger = _finger;
    final metrics = _layoutMetrics;
    final vm = widget.viewModel;
    if (finger == null ||
        metrics == null ||
        widget.onScrollHistory == null ||
        vm.altScreen ||
        // A press on a word that is itself in the zone must not scroll it away.
        (finger - _dragFrom).distance < kTouchSlop) {
      return 0;
    }
    final height = math.min(_layoutHeight, (vm.rows - _rowOffset()) * metrics.cellHeight);
    final zone = math.min(metrics.cellHeight * 1.5, height / 3);
    int lines(double depth) => (1 + depth ~/ metrics.cellHeight).clamp(1, 6);
    if (finger.dy < zone) return -lines(zone - finger.dy);
    if (finger.dy > height - zone) return lines(finger.dy - (height - zone));
    return 0;
  }

  void _stopEdgeScroll() {
    _edgeTimer?.cancel();
    _edgeTimer = null;
    _finger = null;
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
      _stopEdgeScroll();
      _selection = null;
      _pendingCursorTap = null;
    }
  }

  @override
  void dispose() {
    widget.viewModel.removeListener(_onViewModelChanged);
    _stopEdgeScroll();
    _lifecycle.dispose();
    _flingCtrl.removeListener(_onFlingTick);
    _flingCtrl.dispose();
    _rowCache.dispose();
    super.dispose();
  }

  /// The grid row at the top of the view.
  int _rowOffset() => TerminalPainter.computeVisibleRowOffset(
        viewModel: widget.viewModel,
        cellHeight: _layoutMetrics!.cellHeight,
        viewportHeight: _layoutHeight,
        anchorBottomOnOverflow: true,
      );

  /// The visible cell under [local], or the nearest one to it.
  TerminalCellPos _cellFromLocal(Offset local) {
    final metrics = _layoutMetrics!;
    final maxRow = widget.viewModel.rows > 0 ? widget.viewModel.rows - 1 : 0;
    final maxCol = widget.viewModel.cols > 0 ? widget.viewModel.cols - 1 : 0;
    final dy = local.dy.clamp(0.0, math.max(0.0, _layoutHeight - 1));
    final row = ((dy / metrics.cellHeight).floor() + _rowOffset()).clamp(0, maxRow);
    final col = (local.dx / metrics.cellWidth).floor().clamp(0, maxCol);
    return TerminalCellPos(row, col);
  }

  /// Copies the text of [sel], from the core where lines can be off screen or wrapped.
  Future<void> _copyRange(TerminalSelection sel, {required String label}) async {
    final vm = widget.viewModel;
    final read = widget.onSelectionText;
    if (vm.altScreen || read == null) {
      return _copyText(vm.extractText(sel), label: label);
    }
    final String text;
    try {
      text = await read(
        vm.historyEpoch,
        vm.historyTop + sel.start.row,
        sel.start.col,
        vm.historyTop + sel.end.row,
        sel.end.col,
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)
        ?..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text('$e')));
      return;
    }
    return _copyText(text, label: label);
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
    final ownMetrics = _resolveMetrics(dpr);

    return LayoutBuilder(
      builder: (context, constraints) {
        // The size this view asks the host for is always that of its own font.
        final cols = (constraints.maxWidth / ownMetrics.cellWidth)
            .floor()
            .clamp(20, 400);
        final rows = ((constraints.maxHeight + widget.keyboardCover) / ownMetrics.cellHeight)
            .floor()
            .clamp(4, 200);
        var metrics = ownMetrics;
        _fitCols = widget.viewModel.cols;
        if (widget.fitWidth && _fitCols * ownMetrics.cellWidth > constraints.maxWidth) {
          final cellW = math.max(4.0, (constraints.maxWidth / _fitCols * dpr).floorToDouble() / dpr);
          final k = cellW / ownMetrics.cellWidth;
          metrics = TerminalCellMetrics(
            fontSize: ownMetrics.fontSize * k,
            lineHeight: ownMetrics.lineHeight,
            rawCellWidth: ownMetrics.rawCellWidth * k,
            cellWidth: cellW,
            cellHeight: (ownMetrics.cellHeight * k * dpr).ceilToDouble() / dpr,
            fontFamily: ownMetrics.fontFamily,
          );
        }
        // The grid has more rows than fit while the keyboard is open, and for as long as another
        // device owns the terminal's size: show the bottom rows then.
        const anchorBottom = true;

        _layoutMetrics = metrics;
        _layoutHeight = constraints.maxHeight;
        if (widget.onCursorRect != null) {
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
            final cell = _cellFromLocal(details.localPosition);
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
            _dragFrom = details.localPosition;
            final cell = _cellFromLocal(details.localPosition);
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
          onLongPressMoveUpdate: (details) => _dragTo(details.localPosition),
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
        final rowOffset = _rowOffset();
        final List<Widget> overlayWidgets;
        if (sel == null) {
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
          final lowestTop =
              (constraints.maxHeight - barHeight - 6.0).clamp(6.0, double.infinity);
          // With no room above the start or below the end, inside the selection: over the end
          // the bar would cover the handle there.
          final barTop = preferAbove
              ? (startY - barHeight - 8.0)
              : endY + 10.0 <= lowestTop
                  ? endY + 10.0
                  : (endY - metrics.cellHeight - barHeight - 18.0).clamp(6.0, lowestTop);
          final midX = (startX + endX) / 2.0;
          final path = widget.viewModel.extractText(sel).trim();
          // Only a path that is all in view: the text of the rest is not known here.
          final canOpen = widget.onOpenPath != null &&
              sel.start.row >= 0 &&
              sel.end.row < widget.viewModel.rows &&
              looksLikeFilePath(path);
          final barEstWidth = canOpen ? 282.0 : 228.0;
          final barLeft = (midX - barEstWidth / 2.0).clamp(
            8.0,
            (constraints.maxWidth - barEstWidth - 8.0)
                .clamp(8.0, double.infinity),
          );

          final maxHandleLeft =
              (constraints.maxWidth - 26.0).clamp(-10.0, double.infinity);
          final maxHandleTop =
              (constraints.maxHeight - 26.0).clamp(-10.0, double.infinity);

          // A handle whose end is off screen is hidden, not removed: removing the one under
          // the finger would end the drag.
          // The callbacks below read `_selection`, not `sel`: the text may have moved since
          // this build.
          Widget handle({required bool isStart}) {
            final end = isStart ? sel.start : sel.end;
            final top = (end.row - rowOffset) * metrics.cellHeight;
            final visible = end.row < widget.viewModel.rows &&
                top >= 0 &&
                top < constraints.maxHeight;
            Offset local(Offset global) =>
                (context.findRenderObject()! as RenderBox).globalToLocal(global);
            return IgnorePointer(
              ignoring: !visible,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onPanStart: (d) {
                  final now = _selection;
                  if (now == null) return;
                  _dragFrom = local(d.globalPosition);
                  _setSelection(
                    isStart
                        ? TerminalSelection(anchor: now.end, extent: now.start)
                        : TerminalSelection(anchor: now.start, extent: now.end),
                  );
                },
                onPanUpdate: (d) => _dragTo(local(d.globalPosition)),
                child: SizedBox(
                  width: 36,
                  height: 36,
                  child: !visible
                      ? null
                      : Center(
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
            );
          }

          overlayWidgets = [
            // Start handle (top-left of selection)
            Positioned(
              left: (startX - 18.0).clamp(-10.0, maxHandleLeft),
              top: (startY - 18.0).clamp(-10.0, maxHandleTop),
              child: handle(isStart: true),
            ),
            // End handle (bottom-right of selection)
            Positioned(
              left: (endX - 18.0).clamp(-10.0, maxHandleLeft),
              top: (endY - 18.0).clamp(-10.0, maxHandleTop),
              child: handle(isStart: false),
            ),
            // Floating Copy / Open / Line / Screen toolbar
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
                        onTap: () {
                          final now = _selection;
                          if (now != null) _copyRange(now, label: 'Copied selection');
                        },
                      ),
                      if (canOpen)
                        _SelActionBtn(
                          label: 'Open',
                          accent: resolvedTheme.accentColor,
                          primary: true,
                          onTap: () {
                            _setSelection(null);
                            widget.onOpenPath!(path);
                          },
                        ),
                      _SelActionBtn(
                        label: 'Line',
                        accent: resolvedTheme.textPrimary,
                        onTap: () {
                          final vm = widget.viewModel;
                          final row = _selection?.start.row;
                          if (row == null) return;
                          if (row >= 0 && row < vm.rows) {
                            _copyText(vm.extractLine(row), label: 'Copied line');
                          } else {
                            _copyRange(
                              TerminalSelection(
                                anchor: TerminalCellPos(row, 0),
                                extent: TerminalCellPos(row, vm.cols - 1),
                              ),
                              label: 'Copied line',
                            );
                          }
                        },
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

        // Around the handles too, and for any finger: a recognizer is not told of every way a
        // drag can end.
        return Listener(
          onPointerUp: (_) => _stopEdgeScroll(),
          onPointerCancel: (_) => _stopEdgeScroll(),
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              canvasCore,
              ...overlayWidgets,
            ],
          ),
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

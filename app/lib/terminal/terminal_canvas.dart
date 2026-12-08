import 'dart:io';

import 'package:material_ui/material_ui.dart';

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
    required this.rawCellWidth,
    required this.cellWidth,
    required this.cellHeight,
    required this.fontFamily,
  });

  final double fontSize;
  final double rawCellWidth;
  final double cellWidth;
  final double cellHeight;
  final String fontFamily;

  static TerminalCellMetrics measure({
    required double fontSize,
    required double devicePixelRatio,
  }) {
    final fontFamily = Platform.isIOS || Platform.isMacOS
        ? 'Menlo'
        : 'monospace';
    final probe = TextPainter(
      text: TextSpan(
        text: 'MMMMMMMMMM',
        style: TextStyle(
          fontFamily: fontFamily,
          fontSize: fontSize,
          height: 1.15,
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
      rawCellWidth: rawW.clamp(4.0, 48.0),
      cellWidth: cellW.clamp(4.0, 48.0),
      cellHeight: cellH.clamp(8.0, 64.0),
      fontFamily: fontFamily,
    );
  }
}

/// Row-batched Impeller `CustomPainter` rendering contiguous styled runs directly on Canvas.
/// Never allocates a `TextPainter` per cell.
class TerminalPainter extends CustomPainter {
  TerminalPainter({
    required this.viewModel,
    required this.metrics,
  }) : _version = viewModel.paintVersion;

  final TerminalViewModel viewModel;
  final TerminalCellMetrics metrics;
  final int _version;

  @override
  void paint(Canvas canvas, Size size) {
    final defaultBg = Color(viewModel.defaultBgArgb);
    final bgPaint = Paint()..color = defaultBg;
    canvas.drawRect(Offset.zero & size, bgPaint);

    final cellW = metrics.cellWidth;
    final cellH = metrics.cellHeight;
    final rowCount = viewModel.gridRows.length;

    final rectPaint = Paint();

    for (var y = 0; y < rowCount; y++) {
      final top = y * cellH;
      if (top >= size.height) break;

      final runs = viewModel.gridRows[y];
      if (runs.isEmpty) continue;

      // Pass 1: Draw non-default cell run backgrounds in single rects.
      for (final run in runs) {
        if (run.bgArgb != viewModel.defaultBgArgb) {
          rectPaint.color = Color(run.bgArgb);
          canvas.drawRect(
            Rect.fromLTWH(
              run.startCol * cellW,
              top,
              run.colSpan * cellW,
              cellH,
            ),
            rectPaint,
          );
        }
      }

      // Pass 2: Draw one TextPainter per contiguous styled run (never per-cell).
      for (final run in runs) {
        if (run.text.trim().isEmpty &&
            (run.flags & (_kRunFlagUnderline | _kRunFlagStrikethrough)) == 0) {
          continue;
        }
        final fgColor = (run.flags & _kRunFlagFaint) != 0
            ? Color(run.fgArgb).withValues(alpha: 0.6)
            : Color(run.fgArgb);

        final decorations = <TextDecoration>[];
        if ((run.flags & _kRunFlagUnderline) != 0) {
          decorations.add(TextDecoration.underline);
        }
        if ((run.flags & _kRunFlagStrikethrough) != 0) {
          decorations.add(TextDecoration.lineThrough);
        }

        final tp = TextPainter(
          text: TextSpan(
            text: run.text,
            style: TextStyle(
              fontFamily: metrics.fontFamily,
              fontFamilyFallback: const ['Noto Sans Mono', 'Courier', 'sans-serif'],
              fontSize: metrics.fontSize,
              height: 1.15,
              // Keep narrow multi-cell runs pixel-locked to exact cellWidth across all columns.
              letterSpacing: run.isWide ? 0.0 : (metrics.cellWidth - metrics.rawCellWidth),
              color: fgColor,
              fontWeight: (run.flags & _kRunFlagBold) != 0
                  ? FontWeight.w700
                  : FontWeight.w400,
              fontStyle: (run.flags & _kRunFlagItalic) != 0
                  ? FontStyle.italic
                  : FontStyle.normal,
              decoration: decorations.isEmpty
                  ? TextDecoration.none
                  : TextDecoration.combine(decorations),
            ),
          ),
          textDirection: TextDirection.ltr,
          maxLines: 1,
        )..layout();

        if (run.isWide) {
          // Anchor wide CJK/emoji graphemes cleanly inside their exact 2-cell box so
          // trailing ASCII / box-drawing columns never drift visually.
          final boxW = run.colSpan * cellW;
          final x = run.startCol * cellW;
          canvas.save();
          canvas.clipRect(Rect.fromLTWH(x, top, boxW, cellH));
          final dx = tp.width < boxW ? (boxW - tp.width) / 2.0 : 0.0;
          tp.paint(canvas, Offset(x + dx, top));
          canvas.restore();
        } else {
          tp.paint(canvas, Offset(run.startCol * cellW, top));
        }
        tp.dispose();
      }
    }

    // Pass 3: Cursor overlay
    final cur = viewModel.cursor;
    if (cur.visible && cur.y < viewModel.rows && cur.x < viewModel.cols) {
      final cx = cur.x * cellW;
      final cy = cur.y * cellH;
      final cursorPaint = Paint()
        ..color = Color(viewModel.defaultFgArgb).withValues(alpha: 0.8);

      switch (cur.style) {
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
          cursorPaint.color =
              Color(viewModel.defaultFgArgb).withValues(alpha: 0.45);
          canvas.drawRect(Rect.fromLTWH(cx, cy, cellW, cellH), cursorPaint);
      }
    }
  }

  @override
  bool shouldRepaint(covariant TerminalPainter oldDelegate) {
    return oldDelegate._version != _version ||
        oldDelegate.metrics.fontSize != metrics.fontSize ||
        oldDelegate.metrics.cellWidth != metrics.cellWidth ||
        oldDelegate.metrics.cellHeight != metrics.cellHeight;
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
  });

  final TerminalViewModel viewModel;
  final double fontSize;
  final void Function(int cols, int rows) onGridSizeChanged;
  final VoidCallback onTap;
  final void Function(int deltaLines) onScrollLines;

  @override
  State<TerminalCanvasWidget> createState() => _TerminalCanvasWidgetState();
}

class _TerminalCanvasWidgetState extends State<TerminalCanvasWidget> {
  int _lastCols = 0;
  int _lastRows = 0;
  double _dragAccumPx = 0;

  @override
  Widget build(BuildContext context) {
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final metrics = TerminalCellMetrics.measure(
      fontSize: widget.fontSize,
      devicePixelRatio: dpr,
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final cols = (constraints.maxWidth / metrics.cellWidth)
            .floor()
            .clamp(20, 400);
        final rows = (constraints.maxHeight / metrics.cellHeight)
            .floor()
            .clamp(4, 200);

        if (cols != _lastCols || rows != _lastRows) {
          _lastCols = cols;
          _lastRows = rows;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) {
              widget.onGridSizeChanged(cols, rows);
            }
          });
        }

        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          onVerticalDragUpdate: (details) {
            _dragAccumPx += details.delta.dy;
            final lines = (_dragAccumPx / metrics.cellHeight).truncate();
            if (lines != 0) {
              _dragAccumPx -= lines * metrics.cellHeight;
              // Dragging down scrolls back into history (negative delta in Ghostty).
              widget.onScrollLines(-lines);
            }
          },
          onVerticalDragEnd: (_) => _dragAccumPx = 0,
          child: ListenableBuilder(
            listenable: widget.viewModel,
            builder: (context, _) {
              return RepaintBoundary(
                child: CustomPaint(
                  size: Size(constraints.maxWidth, constraints.maxHeight),
                  painter: TerminalPainter(
                    viewModel: widget.viewModel,
                    metrics: metrics,
                  ),
                ),
              );
            },
          ),
        );
      },
    );
  }
}

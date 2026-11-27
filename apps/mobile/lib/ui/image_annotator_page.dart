import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';

enum AnnotationTool {
  pen,
  arrow,
  rect,
}

@immutable
class AnnotationStroke {
  const AnnotationStroke({
    required this.tool,
    required this.color,
    required this.strokeWidth,
    required this.points,
  });

  final AnnotationTool tool;
  final Color color;
  final double strokeWidth;
  final List<Offset> points;

  AnnotationStroke appendPoint(Offset point) {
    if (tool == AnnotationTool.pen) {
      return AnnotationStroke(
        tool: tool,
        color: color,
        strokeWidth: strokeWidth,
        points: [...points, point],
      );
    }
    return AnnotationStroke(
      tool: tool,
      color: color,
      strokeWidth: strokeWidth,
      points: points.isEmpty ? [point] : [points.first, point],
    );
  }
}

/// Lightweight, pure-Flutter on-device screenshot & image annotator.
///
/// Supports freehand pen, arrows, and highlight rectangles with undo/clear and
/// bounded PNG export (zero extra native dependencies).
class ImageAnnotatorPage extends StatefulWidget {
  const ImageAnnotatorPage({
    super.key,
    required this.imageBytes,
    required this.strings,
  });

  final Uint8List imageBytes;
  final KiteonStrings strings;

  @override
  State<ImageAnnotatorPage> createState() => _ImageAnnotatorPageState();
}

class _ImageAnnotatorPageState extends State<ImageAnnotatorPage> {
  static const List<Color> _palette = [
    Color(0xFFE53935), // High-contrast red
    Color(0xFF134CFF), // Kiteon brand accent blue
    Color(0xFFF59E0B), // High-visibility amber
    Color(0xFFFFFFFF), // White for dark screenshots
  ];

  final GlobalKey _repaintKey = GlobalKey();
  final List<AnnotationStroke> _strokes = [];
  AnnotationStroke? _activeStroke;
  AnnotationTool _tool = AnnotationTool.pen;
  Color _color = _palette.first;
  bool _exporting = false;
  double _imageAspectRatio = 1.0;

  @override
  void initState() {
    super.initState();
    unawaited(_probeImageAspectRatio());
  }

  Future<void> _probeImageAspectRatio() async {
    try {
      final codec = await ui.instantiateImageCodec(widget.imageBytes);
      try {
        final frame = await codec.getNextFrame();
        try {
          final w = frame.image.width;
          final h = frame.image.height;
          if (mounted && w > 0 && h > 0) {
            setState(() => _imageAspectRatio = (w / h).clamp(0.25, 4.0));
          }
        } finally {
          frame.image.dispose();
        }
      } finally {
        codec.dispose();
      }
    } catch (_) {
      // Keep default 1.0 ratio on decode failure
    }
  }

  void _onPanStart(DragStartDetails details) {
    setState(() {
      _activeStroke = AnnotationStroke(
        tool: _tool,
        color: _color,
        strokeWidth: _tool == AnnotationTool.pen ? 3.5 : 3.0,
        points: [details.localPosition],
      );
    });
  }

  void _onPanUpdate(DragUpdateDetails details) {
    final cur = _activeStroke;
    if (cur == null) return;
    setState(() {
      _activeStroke = cur.appendPoint(details.localPosition);
    });
  }

  void _onPanEnd(DragEndDetails _) {
    final cur = _activeStroke;
    if (cur == null) return;
    setState(() {
      if (cur.points.isNotEmpty) {
        _strokes.add(cur);
      }
      _activeStroke = null;
    });
  }

  Future<void> _exportAndReturn() async {
    if (_exporting) return;
    // Fast path: if user made zero annotations, return original bytes untouched.
    if (_strokes.isEmpty) {
      if (mounted) Navigator.of(context).pop<Uint8List>(widget.imageBytes);
      return;
    }
    setState(() => _exporting = true);
    try {
      final boundary = _repaintKey.currentContext?.findRenderObject() as RenderRepaintBoundary?;
      if (boundary == null) {
        if (mounted) Navigator.of(context).pop<Uint8List>(widget.imageBytes);
        return;
      }
      final size = boundary.size;
      final longest = math.max(size.width, size.height);
      final initialRatio = longest > 0 ? (1280.0 / longest).clamp(0.75, 2.0) : 1.25;
      final candidateRatios = <double>[
        initialRatio,
        math.max(0.5, initialRatio * 0.72),
        math.max(0.4, initialRatio * 0.5),
        0.35,
      ];

      Uint8List? exported;
      for (final ratio in candidateRatios) {
        final image = await boundary.toImage(pixelRatio: ratio);
        ByteData? byteData;
        try {
          byteData = await image.toByteData(format: ui.ImageByteFormat.png);
        } finally {
          image.dispose();
        }
        if (byteData == null) continue;
        final bytes = byteData.buffer.asUint8List();
        exported = bytes;
        final b64Len = ((bytes.length + 2) ~/ 3) * 4;
        if (b64Len <= maxAttachmentBase64Chars) {
          break;
        }
      }
      if (!mounted) return;
      Navigator.of(context).pop<Uint8List>(exported ?? widget.imageBytes);
    } catch (_) {
      if (mounted) {
        Navigator.of(context).pop<Uint8List>(widget.imageBytes);
      }
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = widget.strings;
    final allStrokes = [
      ..._strokes,
      if (_activeStroke != null) _activeStroke!,
    ];

    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: c.header,
        title: Text(s.annotatorTitle),
        actions: [
          IconButton(
            key: const Key('annotator_undo_btn'),
            tooltip: s.annotatorUndo,
            onPressed: _strokes.isEmpty ? null : () => setState(() => _strokes.removeLast()),
            icon: const Icon(Icons.undo, size: 20),
          ),
          IconButton(
            key: const Key('annotator_clear_btn'),
            tooltip: s.annotatorClear,
            onPressed: _strokes.isEmpty ? null : () => setState(() => _strokes.clear()),
            icon: const Icon(Icons.delete_sweep_outlined, size: 20),
          ),
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: FilledButton(
              key: const Key('annotator_done_btn'),
              onPressed: _exporting ? null : _exportAndReturn,
              child: Text(s.annotatorDone),
            ),
          ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: AspectRatio(
                  aspectRatio: _imageAspectRatio,
                  child: RepaintBoundary(
                    key: _repaintKey,
                    child: ClipRect(
                      child: GestureDetector(
                        key: const Key('annotator_canvas'),
                        behavior: HitTestBehavior.opaque,
                        onPanStart: _onPanStart,
                        onPanUpdate: _onPanUpdate,
                        onPanEnd: _onPanEnd,
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            Image.memory(
                              widget.imageBytes,
                              fit: BoxFit.fill,
                              gaplessPlayback: true,
                            ),
                            CustomPaint(
                              painter: AnnotationCanvasPainter(allStrokes),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          Container(
            color: c.header,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: SafeArea(
              top: false,
              child: Row(
                children: [
                  _ToolButton(
                    key: const Key('annotator_tool_pen'),
                    icon: Icons.edit_outlined,
                    label: s.annotatorPen,
                    selected: _tool == AnnotationTool.pen,
                    onTap: () => setState(() => _tool = AnnotationTool.pen),
                  ),
                  const SizedBox(width: 6),
                  _ToolButton(
                    key: const Key('annotator_tool_arrow'),
                    icon: Icons.north_east,
                    label: s.annotatorArrow,
                    selected: _tool == AnnotationTool.arrow,
                    onTap: () => setState(() => _tool = AnnotationTool.arrow),
                  ),
                  const SizedBox(width: 6),
                  _ToolButton(
                    key: const Key('annotator_tool_rect'),
                    icon: Icons.crop_square_outlined,
                    label: s.annotatorRect,
                    selected: _tool == AnnotationTool.rect,
                    onTap: () => setState(() => _tool = AnnotationTool.rect),
                  ),
                  const Spacer(),
                  for (final swatch in _palette)
                    Padding(
                      padding: const EdgeInsets.only(left: 8),
                      child: GestureDetector(
                        onTap: () => setState(() => _color = swatch),
                        child: Container(
                          width: 24,
                          height: 24,
                          decoration: BoxDecoration(
                            color: swatch,
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: _color == swatch ? c.brandAccent : c.border,
                              width: _color == swatch ? 2.5 : 1.0,
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ToolButton extends StatelessWidget {
  const _ToolButton({
    super.key,
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return InkWell(
      borderRadius: BorderRadius.circular(AppRadius.sm),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: selected ? c.brand : c.surface,
          borderRadius: BorderRadius.circular(AppRadius.sm),
          border: Border.all(color: selected ? c.brand : c.border),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 16, color: selected ? c.onBrand : c.foreground),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(
                fontSize: AppType.uiXs,
                fontWeight: FontWeight.w600,
                color: selected ? c.onBrand : c.foreground,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class AnnotationCanvasPainter extends CustomPainter {
  const AnnotationCanvasPainter(this.strokes);

  final List<AnnotationStroke> strokes;

  @override
  void paint(Canvas canvas, Size size) {
    for (final stroke in strokes) {
      if (stroke.points.isEmpty) continue;
      final paint = Paint()
        ..color = stroke.color
        ..strokeWidth = stroke.strokeWidth
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round;

      switch (stroke.tool) {
        case AnnotationTool.pen:
          if (stroke.points.length == 1) {
            canvas.drawCircle(stroke.points.first, stroke.strokeWidth * 0.5, paint..style = PaintingStyle.fill);
          } else {
            final path = Path()..moveTo(stroke.points.first.dx, stroke.points.first.dy);
            for (var i = 1; i < stroke.points.length; i++) {
              path.lineTo(stroke.points[i].dx, stroke.points[i].dy);
            }
            canvas.drawPath(path, paint);
          }
          break;

        case AnnotationTool.rect:
          if (stroke.points.length >= 2) {
            final rect = Rect.fromPoints(stroke.points.first, stroke.points.last);
            canvas.drawRRect(RRect.fromRectAndRadius(rect, const Radius.circular(4)), paint);
          }
          break;

        case AnnotationTool.arrow:
          if (stroke.points.length >= 2) {
            final start = stroke.points.first;
            final end = stroke.points.last;
            canvas.drawLine(start, end, paint);
            final angle = math.atan2(end.dy - start.dy, end.dx - start.dx);
            const headLen = 14.0;
            const headAngle = 0.48;
            final p1 = Offset(
              end.dx - headLen * math.cos(angle - headAngle),
              end.dy - headLen * math.sin(angle - headAngle),
            );
            final p2 = Offset(
              end.dx - headLen * math.cos(angle + headAngle),
              end.dy - headLen * math.sin(angle + headAngle),
            );
            canvas.drawLine(end, p1, paint);
            canvas.drawLine(end, p2, paint);
          }
          break;
      }
    }
  }

  @override
  bool shouldRepaint(covariant AnnotationCanvasPainter oldDelegate) =>
      oldDelegate.strokes.length != strokes.length || oldDelegate.strokes != strokes;
}

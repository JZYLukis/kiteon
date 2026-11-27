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

/// Immutable annotation stroke storing coordinates normalized to `[0.0, 1.0]`
/// relative to the image bounds so strokes never drift on rotation, window
/// resize, or asynchronous image dimension resolution.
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
  final List<Offset> points; // normalized [0..1] x [0..1]

  AnnotationStroke appendPoint(Offset normalizedPoint) {
    final clamped = Offset(
      normalizedPoint.dx.clamp(0.0, 1.0),
      normalizedPoint.dy.clamp(0.0, 1.0),
    );
    if (tool == AnnotationTool.pen) {
      return AnnotationStroke(
        tool: tool,
        color: color,
        strokeWidth: strokeWidth,
        points: [...points, clamped],
      );
    }
    return AnnotationStroke(
      tool: tool,
      color: color,
      strokeWidth: strokeWidth,
      points: points.isEmpty ? [clamped] : [points.first, clamped],
    );
  }
}

/// Lightweight, pure-Flutter on-device screenshot & image annotator.
///
/// Supports freehand pen, arrows, and highlight rectangles with normalized
/// coordinates, exact source aspect-ratio preservation, undo/clear, and
/// iteratively bounded PNG export (zero extra native dependencies).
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
  static const List<({Color color, String nameEn, String nameZh})> _palette = [
    (color: Color(0xFFE53935), nameEn: 'Red', nameZh: '红色'),
    (color: Color(0xFF134CFF), nameEn: 'Blue', nameZh: '蓝色'),
    (color: Color(0xFFF59E0B), nameEn: 'Amber', nameZh: '琥珀黄'),
    (color: Color(0xFFFFFFFF), nameEn: 'White', nameZh: '白色'),
  ];

  final GlobalKey _repaintKey = GlobalKey();
  final List<AnnotationStroke> _strokes = [];
  AnnotationStroke? _activeStroke;
  AnnotationTool _tool = AnnotationTool.pen;
  Color _color = _palette.first.color;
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
            setState(() => _imageAspectRatio = w / h);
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

  Offset _normalize(Offset local, Size canvasSize) {
    if (canvasSize.width <= 0 || canvasSize.height <= 0) return Offset.zero;
    return Offset(
      (local.dx / canvasSize.width).clamp(0.0, 1.0),
      (local.dy / canvasSize.height).clamp(0.0, 1.0),
    );
  }

  void _onPanStart(DragStartDetails details, Size canvasSize) {
    final norm = _normalize(details.localPosition, canvasSize);
    setState(() {
      _activeStroke = AnnotationStroke(
        tool: _tool,
        color: _color,
        strokeWidth: _tool == AnnotationTool.pen ? 3.5 : 3.0,
        points: [norm],
      );
    });
  }

  void _onPanUpdate(DragUpdateDetails details, Size canvasSize) {
    final cur = _activeStroke;
    if (cur == null) return;
    setState(() {
      _activeStroke = cur.appendPoint(_normalize(details.localPosition, canvasSize));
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
                      child: LayoutBuilder(
                        builder: (context, constraints) {
                          final canvasSize = Size(constraints.maxWidth, constraints.maxHeight);
                          return GestureDetector(
                            key: const Key('annotator_canvas'),
                            behavior: HitTestBehavior.opaque,
                            onPanStart: (d) => _onPanStart(d, canvasSize),
                            onPanUpdate: (d) => _onPanUpdate(d, canvasSize),
                            onPanEnd: _onPanEnd,
                            child: Stack(
                              fit: StackFit.expand,
                              children: [
                                Image.memory(
                                  widget.imageBytes,
                                  fit: BoxFit.contain,
                                  gaplessPlayback: true,
                                  errorBuilder: (_, __, ___) => Center(
                                    child: Icon(
                                      Icons.broken_image_outlined,
                                      size: 40,
                                      color: c.foregroundSubtlest,
                                    ),
                                  ),
                                ),
                                CustomPaint(
                                  painter: AnnotationCanvasPainter(allStrokes),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          Container(
            width: double.infinity,
            color: c.header,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: SafeArea(
              top: false,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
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
                    const SizedBox(width: 12),
                    for (final swatch in _palette)
                      Semantics(
                        button: true,
                        selected: _color == swatch.color,
                        label: s.isZh ? swatch.nameZh : swatch.nameEn,
                        child: Tooltip(
                          message: s.isZh ? swatch.nameZh : swatch.nameEn,
                          child: InkWell(
                            borderRadius: BorderRadius.circular(20),
                            onTap: () => setState(() => _color = swatch.color),
                            child: SizedBox(
                              width: 40,
                              height: 40,
                              child: Center(
                                child: Container(
                                  width: 24,
                                  height: 24,
                                  decoration: BoxDecoration(
                                    color: swatch.color,
                                    shape: BoxShape.circle,
                                    border: Border.all(
                                      color: _color == swatch.color ? c.brandAccent : c.border,
                                      width: _color == swatch.color ? 2.5 : 1.0,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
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
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      child: InkWell(
        borderRadius: BorderRadius.circular(AppRadius.sm),
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minHeight: 36),
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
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
      ),
    );
  }
}

class AnnotationCanvasPainter extends CustomPainter {
  const AnnotationCanvasPainter(this.strokes);

  final List<AnnotationStroke> strokes;

  Offset _denormalize(Offset norm, Size size) => Offset(norm.dx * size.width, norm.dy * size.height);

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;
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
            canvas.drawCircle(
              _denormalize(stroke.points.first, size),
              stroke.strokeWidth * 0.5,
              paint..style = PaintingStyle.fill,
            );
          } else {
            final first = _denormalize(stroke.points.first, size);
            final path = Path()..moveTo(first.dx, first.dy);
            for (var i = 1; i < stroke.points.length; i++) {
              final pt = _denormalize(stroke.points[i], size);
              path.lineTo(pt.dx, pt.dy);
            }
            canvas.drawPath(path, paint);
          }
          break;

        case AnnotationTool.rect:
          if (stroke.points.length >= 2) {
            final rect = Rect.fromPoints(
              _denormalize(stroke.points.first, size),
              _denormalize(stroke.points.last, size),
            );
            canvas.drawRRect(RRect.fromRectAndRadius(rect, const Radius.circular(4)), paint);
          }
          break;

        case AnnotationTool.arrow:
          if (stroke.points.length >= 2) {
            final start = _denormalize(stroke.points.first, size);
            final end = _denormalize(stroke.points.last, size);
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

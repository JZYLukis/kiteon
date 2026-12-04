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

class AnnotationRepaintNotifier extends ChangeNotifier {
  final List<AnnotationStroke> committedStrokes = [];
  AnnotationTool? activeTool;
  Color? activeColor;
  double activeStrokeWidth = 3.5;
  final List<Offset> activePoints = [];

  bool get hasActiveStroke => activeTool != null && activePoints.isNotEmpty;
  bool get hasCommittedStrokes => committedStrokes.isNotEmpty;

  void startStroke(
    AnnotationTool tool,
    Color color,
    double width,
    Offset normalizedPoint,
  ) {
    activeTool = tool;
    activeColor = color;
    activeStrokeWidth = width;
    activePoints
      ..clear()
      ..add(Offset(
        normalizedPoint.dx.clamp(0.0, 1.0),
        normalizedPoint.dy.clamp(0.0, 1.0),
      ));
    notifyListeners();
  }

  void appendPoint(Offset normalizedPoint) {
    final tool = activeTool;
    if (tool == null) return;
    final clamped = Offset(
      normalizedPoint.dx.clamp(0.0, 1.0),
      normalizedPoint.dy.clamp(0.0, 1.0),
    );
    if (tool == AnnotationTool.pen) {
      activePoints.add(clamped);
    } else if (activePoints.isEmpty) {
      activePoints.add(clamped);
    } else if (activePoints.length == 1) {
      activePoints.add(clamped);
    } else {
      activePoints[1] = clamped;
    }
    notifyListeners();
  }

  bool commitStroke() {
    final tool = activeTool;
    final color = activeColor;
    if (tool == null || color == null || activePoints.isEmpty) {
      activeTool = null;
      activeColor = null;
      activePoints.clear();
      notifyListeners();
      return false;
    }
    committedStrokes.add(AnnotationStroke(
      tool: tool,
      color: color,
      strokeWidth: activeStrokeWidth,
      points: List<Offset>.unmodifiable(activePoints),
    ));
    activeTool = null;
    activeColor = null;
    activePoints.clear();
    notifyListeners();
    return true;
  }

  bool undo() {
    if (committedStrokes.isEmpty) return false;
    committedStrokes.removeLast();
    notifyListeners();
    return true;
  }

  bool clear() {
    if (committedStrokes.isEmpty && activePoints.isEmpty) return false;
    committedStrokes.clear();
    activeTool = null;
    activeColor = null;
    activePoints.clear();
    notifyListeners();
    return true;
  }
}

class _ImageAnnotatorPageState extends State<ImageAnnotatorPage> {
  static const List<({Color color, String nameEn, String nameZh})> _palette = [
    (color: Color(0xFFE53935), nameEn: 'Red', nameZh: '红色'),
    (color: Color(0xFF134CFF), nameEn: 'Blue', nameZh: '蓝色'),
    (color: Color(0xFFF59E0B), nameEn: 'Amber', nameZh: '琥珀黄'),
    (color: Color(0xFFFFFFFF), nameEn: 'White', nameZh: '白色'),
  ];

  final GlobalKey _repaintKey = GlobalKey();
  final AnnotationRepaintNotifier _strokeNotifier =
      AnnotationRepaintNotifier();
  AnnotationTool _tool = AnnotationTool.pen;
  Color _color = _palette.first.color;
  bool _exporting = false;
  double _imageAspectRatio = 1.0;

  @override
  void initState() {
    super.initState();
    unawaited(_probeImageAspectRatio());
  }

  @override
  void dispose() {
    _strokeNotifier.dispose();
    super.dispose();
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
    _strokeNotifier.startStroke(
      _tool,
      _color,
      _tool == AnnotationTool.pen ? 3.5 : 3.0,
      norm,
    );
  }

  void _onPanUpdate(DragUpdateDetails details, Size canvasSize) {
    if (!_strokeNotifier.hasActiveStroke) return;
    _strokeNotifier.appendPoint(_normalize(details.localPosition, canvasSize));
  }

  void _onPanEnd(DragEndDetails _) {
    final wasEmpty = !_strokeNotifier.hasCommittedStrokes;
    if (_strokeNotifier.commitStroke() && wasEmpty && mounted) {
      setState(() {});
    }
  }

  Future<Uint8List?> _renderPngAtRatio(
    RenderRepaintBoundary boundary,
    double pixelRatio,
  ) async {
    final image = await boundary.toImage(pixelRatio: pixelRatio);
    try {
      final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
      return byteData?.buffer.asUint8List();
    } finally {
      image.dispose();
    }
  }

  Future<void> _exportAndReturn() async {
    if (_exporting) return;
    // Fast path: if user made zero annotations, return original bytes untouched.
    if (!_strokeNotifier.hasCommittedStrokes) {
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
      var exported = await _renderPngAtRatio(boundary, initialRatio);
      if (exported != null) {
        final b64Len = ((exported.length + 2) ~/ 3) * 4;
        if (b64Len > maxAttachmentBase64Chars) {
          final maxRawBytes = (maxAttachmentBase64Chars * 3) ~/ 4;
          final fallbackRatio = (initialRatio *
                  math.sqrt(maxRawBytes / exported.length) *
                  0.85)
              .clamp(0.35, initialRatio * 0.75);
          exported = await _renderPngAtRatio(boundary, fallbackRatio) ?? exported;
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
    final hasStrokes = _strokeNotifier.hasCommittedStrokes;

    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: c.header,
        title: Text(s.annotatorTitle),
        actions: [
          IconButton(
            key: const Key('annotator_undo_btn'),
            tooltip: s.annotatorUndo,
            onPressed: !hasStrokes
                ? null
                : () {
                    if (_strokeNotifier.undo()) setState(() {});
                  },
            icon: const Icon(Icons.undo, size: 20),
          ),
          IconButton(
            key: const Key('annotator_clear_btn'),
            tooltip: s.annotatorClear,
            onPressed: !hasStrokes
                ? null
                : () {
                    if (_strokeNotifier.clear()) setState(() {});
                  },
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
                                  painter: AnnotationCanvasPainter(
                                    _strokeNotifier.committedStrokes,
                                    notifier: _strokeNotifier,
                                  ),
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
  AnnotationCanvasPainter(
    this.strokes, {
    AnnotationRepaintNotifier? notifier,
  })  : _notifier = notifier,
        super(repaint: notifier);

  final List<AnnotationStroke> strokes;
  final AnnotationRepaintNotifier? _notifier;

  Offset _denormalize(Offset norm, Size size) => Offset(norm.dx * size.width, norm.dy * size.height);

  void _paintStroke(
    Canvas canvas,
    Size size, {
    required AnnotationTool tool,
    required Color color,
    required double strokeWidth,
    required List<Offset> points,
  }) {
    if (points.isEmpty) return;
    final paint = Paint()
      ..color = color
      ..strokeWidth = strokeWidth
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    switch (tool) {
      case AnnotationTool.pen:
        if (points.length == 1) {
          canvas.drawCircle(
            _denormalize(points.first, size),
            strokeWidth * 0.5,
            paint..style = PaintingStyle.fill,
          );
        } else {
          final first = _denormalize(points.first, size);
          final path = Path()..moveTo(first.dx, first.dy);
          for (var i = 1; i < points.length; i++) {
            final pt = _denormalize(points[i], size);
            path.lineTo(pt.dx, pt.dy);
          }
          canvas.drawPath(path, paint);
        }
        break;

      case AnnotationTool.rect:
        if (points.length >= 2) {
          final rect = Rect.fromPoints(
            _denormalize(points.first, size),
            _denormalize(points.last, size),
          );
          canvas.drawRRect(RRect.fromRectAndRadius(rect, const Radius.circular(4)), paint);
        }
        break;

      case AnnotationTool.arrow:
        if (points.length >= 2) {
          final start = _denormalize(points.first, size);
          final end = _denormalize(points.last, size);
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

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;
    final list = _notifier?.committedStrokes ?? strokes;
    for (final stroke in list) {
      _paintStroke(
        canvas,
        size,
        tool: stroke.tool,
        color: stroke.color,
        strokeWidth: stroke.strokeWidth,
        points: stroke.points,
      );
    }
    final active = _notifier;
    if (active != null && active.hasActiveStroke) {
      _paintStroke(
        canvas,
        size,
        tool: active.activeTool!,
        color: active.activeColor ?? Colors.red,
        strokeWidth: active.activeStrokeWidth,
        points: active.activePoints,
      );
    }
  }

  @override
  bool shouldRepaint(covariant AnnotationCanvasPainter oldDelegate) =>
      oldDelegate._notifier != _notifier ||
      oldDelegate.strokes.length != strokes.length ||
      oldDelegate.strokes != strokes;
}

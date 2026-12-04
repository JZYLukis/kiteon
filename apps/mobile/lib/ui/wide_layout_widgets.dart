import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../core/breakpoints.dart';
import '../core/theme.dart';

/// Returns expanded modal bottom sheet constraints on wide/foldable viewports
/// while leaving narrow (< 600dp) viewports untouched (ADR 0009).
BoxConstraints? wideSheetConstraints(
  BuildContext context, {
  double maxWidth = 760.0,
}) {
  final screenWidth = MediaQuery.sizeOf(context).width;
  if (!isWideLayout(screenWidth)) return null;
  final target = math.min(screenWidth - 24.0, maxWidth);
  return BoxConstraints(
    maxWidth: math.max(kiteonTwoColumnSheetBreakpoint, target),
  );
}

/// Renders [children] as a single vertical column on narrow widths and as a
/// balanced two-column guttered grid on wide widths (`>= minTwoColumnWidth`).
///
/// The center gutter widens automatically when a physical vertical fold/hinge
/// runs through the center so individual cards never straddle the fold crease.
class WideTwoColumnGrid extends StatelessWidget {
  const WideTwoColumnGrid({
    super.key,
    required this.children,
    this.minTwoColumnWidth = kiteonTwoColumnSheetBreakpoint,
    this.columnSpacing = 12.0,
    this.rowSpacing = 8.0,
    this.alignToHinge = true,
  });

  final List<Widget> children;
  final double minTwoColumnWidth;
  final double columnSpacing;
  final double rowSpacing;
  final bool alignToHinge;

  @override
  Widget build(BuildContext context) {
    if (children.isEmpty) return const SizedBox.shrink();
    final hinge = alignToHinge ? resolveVerticalHinge(context) : null;
    final effectiveGutter = hinge != null
        ? math.max(columnSpacing, hinge.gapWidth + 12.0)
        : columnSpacing;

    return LayoutBuilder(
      builder: (context, constraints) {
        final availW = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : MediaQuery.sizeOf(context).width;
        final useTwoCols =
            availW >= minTwoColumnWidth && children.length >= 2;
        if (!useTwoCols) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var i = 0; i < children.length; i++) ...[
                if (i > 0 && rowSpacing > 0) SizedBox(height: rowSpacing),
                children[i],
              ],
            ],
          );
        }

        final rowCount = (children.length + 1) ~/ 2;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var r = 0; r < rowCount; r++) ...[
              if (r > 0 && rowSpacing > 0) SizedBox(height: rowSpacing),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(child: children[r * 2]),
                  SizedBox(width: effectiveGutter),
                  Expanded(
                    child: (r * 2 + 1) < children.length
                        ? children[r * 2 + 1]
                        : const SizedBox.shrink(),
                  ),
                ],
              ),
            ],
          ],
        );
      },
    );
  }
}

/// Wraps a horizontally scrollable block (such as a wide Markdown table or code
/// block) with a subtle fading edge hint whenever content actually overflows
/// horizontally, without interfering with nested touch scrolling.
class WideHorizontalScrollHint extends StatefulWidget {
  const WideHorizontalScrollHint({
    super.key,
    required this.child,
    this.padding = EdgeInsets.zero,
    this.fadeColor,
  });

  final Widget child;
  final EdgeInsets padding;
  final Color? fadeColor;

  @override
  State<WideHorizontalScrollHint> createState() =>
      _WideHorizontalScrollHintState();
}

class _WideHorizontalScrollHintState extends State<WideHorizontalScrollHint> {
  final ScrollController _controller = ScrollController();
  bool _canScrollLeft = false;
  bool _canScrollRight = false;
  bool _edgeSyncScheduled = false;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_scheduleEdgeSync);
    _scheduleEdgeSync();
  }

  @override
  void didUpdateWidget(covariant WideHorizontalScrollHint oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.child != widget.child || oldWidget.padding != widget.padding) {
      _scheduleEdgeSync();
    }
  }

  @override
  void dispose() {
    _controller.removeListener(_scheduleEdgeSync);
    _controller.dispose();
    super.dispose();
  }

  void _scheduleEdgeSync() {
    if (_edgeSyncScheduled) return;
    _edgeSyncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _edgeSyncScheduled = false;
      _syncEdges();
    });
  }

  void _syncEdges() {
    if (!mounted || !_controller.hasClients) return;
    final pos = _controller.position;
    final left = pos.pixels > 2.0;
    final right = pos.maxScrollExtent - pos.pixels > 2.0;
    if (left != _canScrollLeft || right != _canScrollRight) {
      setState(() {
        _canScrollLeft = left;
        _canScrollRight = right;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    // Composite translucent tokens (such as light-mode c.surface = 0x080D0D0D)
    // onto opaque c.card BEFORE adjusting alpha so scroll-edge fades match the
    // light/dark surface rather than turning into an opaque black smudge.
    final rawFade = widget.fadeColor ?? c.background;
    final fadeBase =
        rawFade.a < 0.99 ? Color.alphaBlend(rawFade, c.card) : rawFade;
    return NotificationListener<ScrollMetricsNotification>(
      onNotification: (n) {
        if (n.metrics.axis == Axis.horizontal) {
          _scheduleEdgeSync();
        }
        return false;
      },
      child: Stack(
        children: [
          Scrollbar(
            controller: _controller,
            child: SingleChildScrollView(
              controller: _controller,
              scrollDirection: Axis.horizontal,
              physics: const AlwaysScrollableScrollPhysics(
                parent: ClampingScrollPhysics(),
              ),
              padding: widget.padding,
              child: widget.child,
            ),
          ),
          if (_canScrollLeft)
            Positioned(
              left: 0,
              top: 0,
              bottom: 0,
              width: 18,
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.centerLeft,
                      end: Alignment.centerRight,
                      colors: [
                        fadeBase.withValues(alpha: 0.92),
                        fadeBase.withValues(alpha: 0.0),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          if (_canScrollRight)
            Positioned(
              right: 0,
              top: 0,
              bottom: 0,
              width: 22,
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.centerRight,
                      end: Alignment.centerLeft,
                      colors: [
                        fadeBase.withValues(alpha: 0.92),
                        fadeBase.withValues(alpha: 0.0),
                      ],
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

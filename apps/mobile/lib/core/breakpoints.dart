import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

/// Responsive breakpoint separating narrow single-pane (< 600dp)
/// from wide dual-pane (>= 600dp) layouts (Rule 5).
const double kiteonWideBreakpoint = 600.0;

/// Ultra-wide breakpoint (> 820dp) above which prose paragraphs and the
/// composer center to a comfortable reading measure while Markdown tables,
/// code blocks, and diffs continue using 100% of available pane width (ADR 0009).
const double kiteonUltraWideBreakpoint = 820.0;

/// Comfortable centered prose/composer cap applied only above
/// [kiteonUltraWideBreakpoint].
const double kiteonReadingProseMaxWidth = 760.0;

/// Minimum width for two-column guttered grids inside bottom/top sheets.
/// Aligns with 600dp unfolded screens (576dp sheet width minus 32dp padding = 544dp).
const double kiteonTwoColumnSheetBreakpoint = 520.0;

/// Minimum conversation pane width to display inline Workspace Tab chips
/// directly on Row 2 of the conversation header.
const double kiteonInlineTabStripMinWidth = 520.0;

/// Resizable left sidebar bounds and snap-collapse threshold on wide layouts.
const double kiteonSidebarMinWidth = 220.0;
const double kiteonSidebarMaxWidth = 380.0;
const double kiteonSidebarSnapCollapseThreshold = 184.0;
const double kiteonConversationMinWidth = 320.0;

bool isWideLayout(double width) => width >= kiteonWideBreakpoint;

bool isUltraWideLayout(double width) => width > kiteonUltraWideBreakpoint;

double defaultWideSidebarWidth(double totalWidth) => totalWidth >= 680.0
    ? (totalWidth * 0.39).clamp(272.0, 320.0)
    : (totalWidth * 0.34).clamp(232.0, 320.0);

/// Resolves an effective left sidebar width bounded by both user bounds and a
/// guaranteed minimum width for the right conversation pane.
double resolveWideSidebarWidth(double totalWidth, double? savedWidth) {
  final maxAllowed = math.max(
    kiteonSidebarMinWidth,
    math.min(kiteonSidebarMaxWidth, totalWidth - kiteonConversationMinWidth),
  );
  final raw = savedWidth ?? defaultWideSidebarWidth(totalWidth);
  return raw.clamp(kiteonSidebarMinWidth, maxAllowed);
}

/// Geometry of a detected vertical physical fold/hinge spanning the viewport.
@immutable
class DisplayHingeGeometry {
  const DisplayHingeGeometry({
    required this.bounds,
    required this.leftPaneWidth,
    required this.rightPaneStart,
    required this.gapWidth,
  });

  final Rect bounds;
  final double leftPaneWidth;
  final double rightPaneStart;
  final double gapWidth;

  double get centerX => (bounds.left + bounds.right) / 2.0;
}

/// Pure resolver extracting a vertical fold/hinge from [features] relative to
/// [viewportSize], returning `null` when no vertical fold splits the viewport.
DisplayHingeGeometry? resolveVerticalHingeFromFeatures(
  List<ui.DisplayFeature> features,
  Size viewportSize,
) {
  if (features.isEmpty || viewportSize.width <= 0 || viewportSize.height <= 0) {
    return null;
  }
  for (final feature in features) {
    final isFoldType = feature.type == ui.DisplayFeatureType.fold ||
        feature.type == ui.DisplayFeatureType.hinge;
    if (!isFoldType) continue;
    final b = feature.bounds;
    final isVertical =
        b.height >= viewportSize.height * 0.5 && b.height > b.width;
    if (!isVertical) continue;
    final left = b.left.clamp(0.0, viewportSize.width);
    final right = b.right.clamp(left, viewportSize.width);
    // Ignore edge-aligned features that do not meaningfully split the screen.
    if (left < viewportSize.width * 0.25 ||
        right > viewportSize.width * 0.75) {
      continue;
    }
    return DisplayHingeGeometry(
      bounds: Rect.fromLTRB(left, b.top, right, b.bottom),
      leftPaneWidth: left,
      rightPaneStart: right,
      gapWidth: math.max(0.0, right - left),
    );
  }
  return null;
}

/// Reads [MediaQuery.displayFeaturesOf] and resolves any vertical physical
/// fold/hinge splitting the current viewport.
DisplayHingeGeometry? resolveVerticalHinge(BuildContext context) {
  final features = MediaQuery.maybeDisplayFeaturesOf(context);
  if (features == null || features.isEmpty) return null;
  final size = MediaQuery.maybeSizeOf(context) ?? Size.zero;
  return resolveVerticalHingeFromFeatures(features, size);
}

import 'dart:math' as math;

import 'package:flutter/material.dart';

/// Pure-vector Kiteon brand mark ("V1-Pure" Spark-Cut Kite).
///
/// Renders synchronously via [CustomPainter] so onboarding, headers, settings,
/// and license dialogs never flash or wait on async asset decoding.
class KiteonLogo extends StatelessWidget {
  const KiteonLogo({
    super.key,
    this.size = 24,
    this.primaryColor,
    this.secondaryColor,
    this.semanticsLabel,
  }) : _asAppIcon = false;

  /// Renders the full `#0F766E` rounded-square app icon badge with a crisp
  /// two-facet white kite mark inside.
  const KiteonLogo.appIcon({
    super.key,
    this.size = 40,
    this.semanticsLabel,
  })  : primaryColor = null,
        secondaryColor = null,
        _asAppIcon = true;

  final double size;
  final Color? primaryColor;
  final Color? secondaryColor;
  final String? semanticsLabel;
  final bool _asAppIcon;

  static const Color lightPrimary = Color(0xFF0F766E);
  static const Color lightSecondary = Color(0xFF50A9A1);
  static const Color darkPrimary = Color(0xFF2DD4BF);
  static const Color darkSecondary = Color(0xFF199486);
  static const Color iconGradientTop = Color(0xFF148C82);
  static const Color iconGradientBottom = Color(0xFF0F766E);

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final Widget mark;
    if (_asAppIcon) {
      mark = Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(size * 0.24),
          gradient: const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [iconGradientTop, iconGradientBottom],
          ),
        ),
        alignment: Alignment.center,
        child: CustomPaint(
          size: Size.square(size * 0.72),
          painter: const _KiteonMarkPainter(
            primary: Color(0xFFFFFFFF),
            secondary: Color(0x9EFFFFFF),
          ),
        ),
      );
    } else {
      final p = primaryColor ?? (isDark ? darkPrimary : lightPrimary);
      final s = secondaryColor ??
          (primaryColor != null
              ? primaryColor!.withValues(alpha: 0.58)
              : (isDark ? darkSecondary : lightSecondary));
      mark = CustomPaint(
        size: Size.square(size),
        painter: _KiteonMarkPainter(primary: p, secondary: s),
      );
    }

    if (semanticsLabel == null) {
      return ExcludeSemantics(child: mark);
    }
    return Semantics(label: semanticsLabel, image: true, child: mark);
  }
}

class _KiteonMarkPainter extends CustomPainter {
  const _KiteonMarkPainter({
    required this.primary,
    required this.secondary,
  });

  final Color primary;
  final Color secondary;

  static const double _rotationRad = 22.0 * math.pi / 180.0;

  @override
  void paint(Canvas canvas, Size size) {
    final scale = math.min(size.width, size.height) / 64.0;
    final dx = (size.width - 64.0 * scale) / 2.0;
    final dy = (size.height - 64.0 * scale) / 2.0;

    canvas.save();
    canvas.translate(dx + 32.5 * scale, dy + 27.0 * scale);
    canvas.scale(scale, scale);
    canvas.rotate(_rotationRad);

    final primaryPaint = Paint()
      ..color = primary
      ..style = PaintingStyle.fill
      ..isAntiAlias = true;
    final secondaryPaint = Paint()
      ..color = secondary
      ..style = PaintingStyle.fill
      ..isAntiAlias = true;

    // Top-left facet (primary)
    final tl = Path()
      ..moveTo(-1.35, -20.2)
      ..lineTo(-19.2, -1.35)
      ..lineTo(-11.6, -1.35)
      ..cubicTo(-5.7, -1.8, -1.8, -5.7, -1.35, -11.6)
      ..close();

    // Top-right facet (secondary)
    final tr = Path()
      ..moveTo(1.35, -20.2)
      ..lineTo(19.2, -1.35)
      ..lineTo(11.6, -1.35)
      ..cubicTo(5.7, -1.8, 1.8, -5.7, 1.35, -11.6)
      ..close();

    // Bottom-left facet (secondary)
    final bl = Path()
      ..moveTo(-1.35, 31.2)
      ..lineTo(-19.4, 1.35)
      ..lineTo(-11.6, 1.35)
      ..cubicTo(-5.7, 1.8, -1.8, 5.7, -1.35, 11.6)
      ..close();

    // Bottom-right facet (primary)
    final br = Path()
      ..moveTo(1.35, 31.2)
      ..lineTo(19.4, 1.35)
      ..lineTo(11.6, 1.35)
      ..cubicTo(5.7, 1.8, 1.8, 5.7, 1.35, 11.6)
      ..close();

    canvas.drawPath(tl, primaryPaint);
    canvas.drawPath(tr, secondaryPaint);
    canvas.drawPath(bl, secondaryPaint);
    canvas.drawPath(br, primaryPaint);
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _KiteonMarkPainter oldDelegate) =>
      oldDelegate.primary != primary || oldDelegate.secondary != secondary;
}

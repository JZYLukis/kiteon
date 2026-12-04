import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/theme.dart';
import 'package:kiteon_mobile/ui/kiteon_logo.dart';
import 'package:kiteon_mobile/ui/motion.dart';
import 'package:kiteon_mobile/ui/status_badge.dart';

/// Alpha-composites [fg] over opaque [bg] for accurate WCAG contrast calculation.
Color _composite(Color fg, Color bg) {
  final a = fg.a;
  final inv = 1.0 - a;
  return Color.from(
    alpha: 1.0,
    red: fg.r * a + bg.r * inv,
    green: fg.g * a + bg.g * inv,
    blue: fg.b * a + bg.b * inv,
  );
}

double _relativeLuminance(Color c) {
  double lin(double v) => v <= 0.03928 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
  return 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.0722 * lin(c.b);
}

double _contrastRatio(Color fg, Color bg) {
  final blended = _composite(fg, bg);
  final l1 = _relativeLuminance(blended);
  final l2 = _relativeLuminance(bg);
  final hi = math.max(l1, l2);
  final lo = math.min(l1, l2);
  return (hi + 0.05) / (lo + 0.05);
}

void main() {
  test('Light baseline tokens remain frozen and meet WCAG AA contrast across all text tiers', () {
    final c = AppThemeSpec.light.colors;
    expect(c.background, equals(const Color(0xFFF8F8F8)));
    expect(c.header, equals(const Color(0xFFFFFFFF)));
    expect(c.card, equals(const Color(0xFFFFFFFF)));
    expect(c.foreground, equals(const Color(0xFF262626)));
    expect(c.brand, equals(const Color(0xFF000000)));
    expect(c.brandAccent, equals(const Color(0xFF0F766E)));
    expect(c.brandAccentBright, equals(const Color(0xFF0F766E)));
    expect(c.accent, equals(const Color(0xFFE9F8F5)));
    expect(c.interactionAskForeground, isNot(equals(c.brandAccent)));

    for (final surface in [c.background, c.sidebar, c.card]) {
      expect(_contrastRatio(c.foreground, surface), greaterThanOrEqualTo(4.5));
      expect(_contrastRatio(c.foregroundSubtle, surface), greaterThanOrEqualTo(4.5));
      expect(_contrastRatio(c.foregroundSubtlest, surface), greaterThanOrEqualTo(4.5));
    }
    expect(_contrastRatio(c.onBrandAccent, c.brandAccent), greaterThanOrEqualTo(4.5));
    expect(_contrastRatio(c.brandAccent, c.accent), greaterThanOrEqualTo(4.5));
    expect(_contrastRatio(c.destructive, c.card), greaterThanOrEqualTo(4.5));
    expect(_contrastRatio(c.success, c.card), greaterThanOrEqualTo(4.5));
  });

  test('Dark theme attaches AppThemeSpec.dark split-tone teal tokens and meets WCAG AA contrast', () {
    final lightTheme = KiteonTheme.light();
    final darkTheme = KiteonTheme.dark();

    expect(lightTheme.extension<AppThemeSpec>(), same(AppThemeSpec.light));
    expect(darkTheme.extension<AppThemeSpec>(), same(AppThemeSpec.dark));
    expect(
      lightTheme.appBarTheme.titleTextStyle?.fontFamily,
      equals(lightTheme.textTheme.titleLarge?.fontFamily),
    );
    expect(
      darkTheme.appBarTheme.titleTextStyle?.fontFamily,
      equals(darkTheme.textTheme.titleLarge?.fontFamily),
    );

    final dc = AppThemeSpec.dark.colors;
    expect(dc.brandAccent, equals(const Color(0xFF14B8A6)));
    expect(dc.brandAccentBright, equals(const Color(0xFF2DD4BF)));
    expect(dc.onBrandAccent, equals(const Color(0xFF032220)));
    expect(dc.accent, equals(const Color(0xFF0A2E2B)));
    expect(dc.interactionAskForeground, isNot(equals(dc.brandAccentBright)));

    for (final surface in [dc.background, dc.sidebar, dc.card]) {
      expect(_contrastRatio(dc.foreground, surface), greaterThanOrEqualTo(4.5));
      expect(_contrastRatio(dc.foregroundSubtle, surface), greaterThanOrEqualTo(4.5));
      expect(_contrastRatio(dc.foregroundSubtlest, surface), greaterThanOrEqualTo(4.5));
    }
    expect(_contrastRatio(dc.onBrandAccent, dc.brandAccent), greaterThanOrEqualTo(4.5));
    expect(_contrastRatio(dc.brandAccentBright, dc.card), greaterThanOrEqualTo(7.0));
    expect(_contrastRatio(dc.brandAccentBright, dc.accent), greaterThanOrEqualTo(7.0));
    expect(_contrastRatio(dc.destructive, dc.card), greaterThanOrEqualTo(4.5));
  });

  test('Status badge pills meet WCAG AA (>= 4.5:1) alpha-composited on card and sidebar in light and dark themes', () {
    const strings = KiteonStrings(false);
    const statuses = [
      'running',
      'waiting_permission',
      'error',
      'completed_unread',
      'completed',
      'idle',
    ];
    for (final spec in [AppThemeSpec.light, AppThemeSpec.dark]) {
      final c = spec.colors;
      for (final backdrop in [c.card, c.sidebar]) {
        for (final status in statuses) {
          final badge = threadStatusBadge(c, strings, status);
          final compositedBg = _composite(badge.surface, backdrop);
          final ratio = _contrastRatio(badge.color, compositedBg);
          expect(
            ratio,
            greaterThanOrEqualTo(4.5),
            reason: 'Status "$status" contrast on ${backdrop == c.card ? "card" : "sidebar"} '
                '(${spec == AppThemeSpec.light ? "light" : "dark"}) was ${ratio.toStringAsFixed(2)}',
          );
        }
      }
    }
  });

  testWidgets('KiteonLogo renders mark and appIcon cleanly in both light and dark themes', (tester) async {
    for (final theme in [KiteonTheme.light(), KiteonTheme.dark()]) {
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          home: const Scaffold(
            body: Row(
              children: [
                KiteonLogo(size: 16),
                KiteonLogo(size: 24, semanticsLabel: 'Kiteon'),
                KiteonLogo.appIcon(size: 48, semanticsLabel: 'Kiteon App Icon'),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(KiteonLogo), findsNWidgets(3));
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('Motion primitives degrade cleanly when disableAnimations is enabled', (tester) async {
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(disableAnimations: true),
        child: MaterialApp(
          theme: KiteonTheme.light(),
          home: const Scaffold(
            body: Column(
              children: [
                RunningPulseDot(color: Colors.amber),
                ShimmerText(text: 'Thinking...', style: TextStyle(fontSize: 13), minLines: 2, maxLines: 2),
                FixedLinesText(text: 'Done', lines: 2, style: TextStyle(fontSize: 13)),
                EntryFadeSlide(child: Text('Entry')),
                PressScale(child: Text('Press')),
                SlideIn(child: Text('Banner')),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Thinking...'), findsOneWidget);
    expect(find.text('Done'), findsOneWidget);
    expect(find.text('Banner'), findsOneWidget);
  });

  testWidgets('P0-2: ShimmerText handles empty text / zero-width bounds with animations enabled without shader errors',
      (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: KiteonTheme.light(),
        home: const Scaffold(
          body: Column(
            children: [
              ShimmerText(text: '', style: TextStyle(fontSize: 13)),
              SizedBox(
                width: 0,
                child: ShimmerText(text: 'Constrained', style: TextStyle(fontSize: 13)),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500));
    expect(tester.takeException(), isNull);
  });
}

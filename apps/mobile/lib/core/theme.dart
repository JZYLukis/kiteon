import 'package:flutter/material.dart';

/// Semantic color palette for one brightness mode.
///
/// Light mode is the primary design baseline: crisp monochrome surfaces,
/// restrained physical borders/elevation, and a single brand accent color.
/// Dark mode follows the system brightness by default with calibrated
/// contrast across cards, inputs, and status badges.
@immutable
class AppColors {
  const AppColors({
    required this.background,
    required this.header,
    required this.sidebar,
    required this.card,
    required this.inputSurface,
    required this.surface,
    required this.surfaceHover,
    required this.selected,
    required this.border,
    required this.borderFaint,
    required this.borderHover,
    required this.brand,
    required this.onBrand,
    required this.brandAccent,
    required this.brandAccentBright,
    required this.onBrandAccent,
    required this.secondary,
    required this.accent,
    required this.foreground,
    required this.foregroundSubtle,
    required this.foregroundSubtlest,
    required this.success,
    required this.destructive,
    required this.warning,
    required this.running,
    required this.linkBlue,
    required this.quotaShort,
    required this.quotaMonthly,
    required this.idleTask,
    required this.idleTaskSurface,
    required this.interactionAskSurface,
    required this.interactionAskForeground,
    required this.interactionConfirmSurface,
    required this.interactionConfirmForeground,
    required this.diffAdded,
    required this.diffRemoved,
    required this.shadowXs,
    required this.shadowMd,
  });

  final Color background;
  final Color header;
  final Color sidebar;
  final Color card;
  final Color inputSurface;
  final Color surface;
  final Color surfaceHover;
  final Color selected;
  final Color border;
  final Color borderFaint;
  final Color borderHover;
  final Color brand;
  final Color onBrand;
  final Color brandAccent;
  final Color brandAccentBright;
  final Color onBrandAccent;
  final Color secondary;
  final Color accent;
  final Color foreground;
  final Color foregroundSubtle;
  final Color foregroundSubtlest;
  final Color success;
  final Color destructive;
  final Color warning;
  final Color running;
  final Color linkBlue;

  /// Quota bar category colors by window length (5h-class / monthly-class);
  /// weekly-class bars reuse [success]. Low remaining still overrides both.
  final Color quotaShort;
  final Color quotaMonthly;
  final Color idleTask;
  final Color idleTaskSurface;
  final Color interactionAskSurface;
  final Color interactionAskForeground;
  final Color interactionConfirmSurface;
  final Color interactionConfirmForeground;
  final Color diffAdded;
  final Color diffRemoved;
  final Color shadowXs;
  final Color shadowMd;
}

@immutable
class AppShadows {
  const AppShadows({required this.xs, required this.md});

  final List<BoxShadow> xs;
  final List<BoxShadow> md;
}

/// ThemeExtension carrying the active semantic color palette and shadow tokens.
/// Transitions step cleanly at `t = 0.5` so intermediate uncalibrated colors
/// are never rendered during theme switches.
@immutable
class AppThemeSpec extends ThemeExtension<AppThemeSpec> {
  const AppThemeSpec({required this.colors});

  final AppColors colors;

  AppShadows get shadows => AppShadows(
        xs: [BoxShadow(color: colors.shadowXs, blurRadius: 6, offset: const Offset(0, 2))],
        md: [BoxShadow(color: colors.shadowMd, blurRadius: 12, offset: const Offset(0, 4))],
      );

  /// Frozen light-mode baseline palette.
  static const AppThemeSpec light = AppThemeSpec(
    colors: AppColors(
      background: Color(0xFFF8F8F8),
      header: Color(0xFFFFFFFF),
      sidebar: Color(0xFFF0F0F0),
      card: Color(0xFFFFFFFF),
      inputSurface: Color(0xFFFFFFFF),
      surface: Color(0x080D0D0D),
      surfaceHover: Color(0x0D0D0D0D),
      selected: Color(0x0D0D0D0D),
      border: Color(0x1A0D0D0D),
      borderFaint: Color(0x140D0D0D),
      borderHover: Color(0x260D0D0D),
      brand: Color(0xFF000000),
      onBrand: Color(0xFFFFFFFF),
      brandAccent: Color(0xFF0F766E),
      brandAccentBright: Color(0xFF0F766E),
      onBrandAccent: Color(0xFFFFFFFF),
      secondary: Color(0xFFE6E6E6),
      accent: Color(0xFFE9F8F5),
      foreground: Color(0xFF262626),
      foregroundSubtle: Color(0xC7262626),
      foregroundSubtlest: Color(0xAB262626),
      success: Color(0xFF15803D),
      destructive: Color(0xFFC62828),
      warning: Color(0xFF9A4305),
      running: Color(0xFF9A4305),
      linkBlue: Color(0xFF0B7FFF),
      quotaShort: Color(0xFF0369D5),
      quotaMonthly: Color(0xFF6D28D9),
      idleTask: Color(0xFF59606D),
      idleTaskSurface: Color(0x0D0D0D0D),
      interactionAskSurface: Color(0xFFEBF4FF),
      interactionAskForeground: Color(0xFF0066DD),
      interactionConfirmSurface: Color(0xFFEAF7EE),
      interactionConfirmForeground: Color(0xFF166B32),
      diffAdded: Color(0xFF157A33),
      diffRemoved: Color(0xFFC62828),
      shadowXs: Color(0x080D0D0D),
      shadowMd: Color(0x14000000),
    ),
  );

  /// Calibrated dark-mode counterpart palette.
  static const AppThemeSpec dark = AppThemeSpec(
    colors: AppColors(
      background: Color(0xFF161616),
      header: Color(0xFF202020),
      sidebar: Color(0xFF161616),
      card: Color(0xFF2B2B2B),
      inputSurface: Color(0xFF232322),
      surface: Color(0x0DFFFFFF),
      surfaceHover: Color(0x1AFFFFFF),
      selected: Color(0x1AFFFFFF),
      border: Color(0x1AFFFFFF),
      borderFaint: Color(0x14FFFFFF),
      borderHover: Color(0x26FFFFFF),
      brand: Color(0xFFFFFFFF),
      onBrand: Color(0xFF000000),
      brandAccent: Color(0xFF14B8A6),
      brandAccentBright: Color(0xFF2DD4BF),
      onBrandAccent: Color(0xFF032220),
      secondary: Color(0xFF363636),
      accent: Color(0xFF0A2E2B),
      foreground: Color(0xFFD4D4D4),
      foregroundSubtle: Color(0xC7D4D4D4),
      foregroundSubtlest: Color(0xBFD4D4D4),
      success: Color(0xFF46BF72),
      destructive: Color(0xFFFF8080),
      warning: Color(0xFFFF8A30),
      running: Color(0xFFFF8A30),
      linkBlue: Color(0xFF4099FF),
      quotaShort: Color(0xFF4099FF),
      quotaMonthly: Color(0xFFA78BFA),
      idleTask: Color(0xFFB0B7C3),
      idleTaskSurface: Color(0x14FFFFFF),
      interactionAskSurface: Color(0xFF0F2542),
      interactionAskForeground: Color(0xFF80BEEF),
      interactionConfirmSurface: Color(0x2946BF72),
      interactionConfirmForeground: Color(0xFF87D9A4),
      diffAdded: Color(0xFF46BF72),
      diffRemoved: Color(0xFFFF8080),
      shadowXs: Color(0x59000000),
      shadowMd: Color(0x80000000),
    ),
  );

  @override
  AppThemeSpec copyWith({AppColors? colors}) => AppThemeSpec(colors: colors ?? this.colors);

  @override
  AppThemeSpec lerp(AppThemeSpec? other, double t) => t < 0.5 ? this : (other ?? this);
}

extension AppThemeSpecX on BuildContext {
  AppThemeSpec get _spec => Theme.of(this).extension<AppThemeSpec>() ?? AppThemeSpec.light;
  AppColors get colors => _spec.colors;
  AppShadows get shadows => _spec.shadows;
}

abstract final class AppType {
  static const double uiXl = 18.0;
  static const double uiLg = 16.0;
  static const double uiBase = 14.0;
  static const double uiCaption = 13.0;
  static const double uiSm = 12.0;
  static const double uiXs = 11.0;
  static const double mobileInputSafe = 16.0;
}

abstract final class AppRadius {
  static const double sm = 8.0;
  static const double bubble = 12.0;
  static const double block = 12.0;
  static const double bubbleTail = 2.0;
  static const double card = 16.0;
  static const double pill = 999.0;
}

abstract final class AppAlpha {
  static const double faint = 0.08;
  static const double light = 0.10;
  static const double mid = 0.35;
  static const double strong = 0.45;
  static const double heavy = 0.60;
}

final ThemeData _lightBaseTheme = ThemeData.light(useMaterial3: true);
final ThemeData _darkBaseTheme = ThemeData.dark(useMaterial3: true);

ThemeData buildKiteonTheme([Brightness brightness = Brightness.light]) {
  final isDark = brightness == Brightness.dark;
  final spec = isDark ? AppThemeSpec.dark : AppThemeSpec.light;
  final c = spec.colors;
  final base = isDark ? _darkBaseTheme : _lightBaseTheme;

  return base.copyWith(
    scaffoldBackgroundColor: c.background,
    pageTransitionsTheme: const PageTransitionsTheme(
      builders: {
        TargetPlatform.android: ZoomPageTransitionsBuilder(),
      },
    ),
    colorScheme: base.colorScheme.copyWith(
      brightness: brightness,
      primary: c.brand,
      onPrimary: c.onBrand,
      secondary: c.secondary,
      surface: c.card,
      onSurface: c.foreground,
      onSurfaceVariant: c.foregroundSubtle,
      error: c.destructive,
      outline: c.border,
      outlineVariant: c.borderFaint,
      surfaceDim: isDark ? c.background : null,
      surfaceBright: isDark ? c.card : null,
      surfaceContainerLowest: isDark ? c.background : const Color(0xFFFFFFFF),
      surfaceContainerLow: isDark ? c.header : const Color(0xFFF6F7F7),
      surfaceContainer: isDark ? c.card : const Color(0xFFF2F4F4),
      surfaceContainerHigh: isDark ? c.card : const Color(0xFFECEFEF),
      surfaceContainerHighest: isDark ? c.selected : const Color(0xFFE7ECEB),
      surfaceTint: Colors.transparent,
      secondaryContainer: c.accent,
      onSecondaryContainer: isDark ? c.brandAccentBright : c.brandAccent,
      inverseSurface: isDark ? c.card : const Color(0xFF262B2B),
      onInverseSurface: isDark ? c.foreground : const Color(0xFFFFFFFF),
      inversePrimary: isDark ? c.brandAccent : const Color(0xFF5EEAD4),
    ),
    canvasColor: c.card,
    textTheme: base.textTheme.apply(bodyColor: c.foreground, displayColor: c.foreground),
    primaryTextTheme: base.primaryTextTheme.apply(bodyColor: c.onBrand, displayColor: c.onBrand),
    dialogTheme: DialogThemeData(
      backgroundColor: c.card,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(AppRadius.card)),
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: isDark ? c.card : const Color(0xFFFAFAFA),
      dragHandleColor: c.foregroundSubtle,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(AppRadius.card)),
      ),
    ),
    popupMenuTheme: PopupMenuThemeData(color: c.card),
    textSelectionTheme: TextSelectionThemeData(
      selectionColor: c.brandAccent.withValues(alpha: 0.24),
      cursorColor: c.brandAccent,
    ),
    appBarTheme: AppBarTheme(
      backgroundColor: c.header,
      foregroundColor: c.foreground,
      elevation: 0,
      scrolledUnderElevation: 0,
      surfaceTintColor: Colors.transparent,
      centerTitle: false,
      titleTextStyle: (base.textTheme.titleLarge ?? const TextStyle()).copyWith(
        color: c.foreground,
        fontSize: AppType.uiLg,
        fontWeight: FontWeight.w600,
      ),
    ),
    cardTheme: CardThemeData(
      color: c.card,
      elevation: 0,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.all(Radius.circular(AppRadius.sm)),
        side: BorderSide(color: c.borderFaint),
      ),
    ),
    dividerTheme: DividerThemeData(color: c.border, thickness: 1, space: 1),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(foregroundColor: c.foreground),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: c.brand,
        foregroundColor: c.onBrand,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(AppRadius.sm)),
        ),
      ),
    ),
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: ButtonStyle(
        side: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return BorderSide(color: c.borderFaint);
          }
          return BorderSide(color: c.border);
        }),
        backgroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return Colors.transparent;
          }
          if (states.contains(WidgetState.selected)) {
            return c.accent;
          }
          return Colors.transparent;
        }),
        foregroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return c.foreground.withValues(alpha: 0.38);
          }
          if (states.contains(WidgetState.selected)) {
            return isDark ? c.brandAccentBright : c.brandAccent;
          }
          return c.foreground;
        }),
      ),
    ),
    chipTheme: base.chipTheme.copyWith(
      selectedColor: c.accent,
      checkmarkColor: isDark ? c.brandAccentBright : c.brandAccent,
      side: BorderSide(color: c.border),
      labelStyle: TextStyle(
        fontSize: base.textTheme.labelLarge?.fontSize ?? AppType.uiBase,
        fontWeight: base.textTheme.labelLarge?.fontWeight ?? FontWeight.w500,
        color: c.foreground,
      ),
      secondaryLabelStyle: TextStyle(
        fontSize: base.textTheme.labelLarge?.fontSize ?? AppType.uiBase,
        fontWeight: FontWeight.w600,
        color: isDark ? c.brandAccentBright : c.brandAccent,
      ),
    ),
    floatingActionButtonTheme: FloatingActionButtonThemeData(
      backgroundColor: c.brandAccent,
      foregroundColor: c.onBrandAccent,
      elevation: 2,
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: c.inputSurface,
      isDense: true,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppRadius.sm),
        borderSide: BorderSide(color: c.border),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppRadius.sm),
        borderSide: BorderSide(color: c.border),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppRadius.sm),
        borderSide: BorderSide(
          color: isDark ? c.brandAccent.withValues(alpha: 0.65) : c.brandAccent,
          width: 1.5,
        ),
      ),
    ),
    extensions: [spec],
  );
}

class KiteonTheme {
  static ThemeData light() => buildKiteonTheme(Brightness.light);
  static ThemeData dark() => buildKiteonTheme(Brightness.dark);
}

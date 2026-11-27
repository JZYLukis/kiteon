import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/session_controller.dart';
import 'pairing_page.dart';
import 'qr_scan_page.dart';
import 'task_home_shell.dart';

/// Root Kiteon Mobile application widget.
///
/// Navigation follows the local-first Task Home model:
/// - Zero paired hosts & not in Demo Mode -> full-screen [PairingPage].
/// - At least one paired host or Demo Mode -> directly into [TaskHomeShell]
///   with a top-bar host switcher and background reconnect.
class KiteonApp extends StatefulWidget {
  const KiteonApp({
    super.key,
    required this.controller,
    this.initialLocale = const Locale('en'),
    this.initialThemeMode = ThemeMode.system,
    this.autoConnectOnStart = false,
    this.qrScannerSurfaceBuilder,
  });

  final SessionController controller;
  final Locale initialLocale;
  final ThemeMode initialThemeMode;
  final bool autoConnectOnStart;
  final QrScannerSurfaceBuilder? qrScannerSurfaceBuilder;

  @override
  State<KiteonApp> createState() => _KiteonAppState();
}

class _KiteonAppState extends State<KiteonApp> {
  late Locale _locale;
  late ThemeMode _themeMode;

  @override
  void initState() {
    super.initState();
    _locale = widget.initialLocale;
    _themeMode = widget.initialThemeMode;
    unawaited(widget.controller.initialize(autoConnect: widget.autoConnectOnStart));
  }

  void _toggleLocale() {
    setState(() {
      _locale = _locale.languageCode == 'zh' ? const Locale('en') : const Locale('zh', 'CN');
    });
  }

  void _toggleThemeMode() {
    setState(() {
      final platformDark = WidgetsBinding.instance.platformDispatcher.platformBrightness == Brightness.dark;
      final currentlyDark =
          _themeMode == ThemeMode.dark || (_themeMode == ThemeMode.system && platformDark);
      _themeMode = currentlyDark ? ThemeMode.light : ThemeMode.dark;
    });
  }

  @override
  Widget build(BuildContext context) {
    final strings = KiteonStrings.of(_locale);
    return MaterialApp(
      title: 'Kiteon',
      debugShowCheckedModeBanner: false,
      theme: KiteonTheme.light(),
      darkTheme: KiteonTheme.dark(),
      themeMode: _themeMode,
      locale: _locale,
      supportedLocales: const [Locale('en'), Locale('zh', 'CN')],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      home: ListenableBuilder(
        listenable: widget.controller,
        builder: (context, _) {
          final ctrl = widget.controller;
          if (!ctrl.isInitialized) {
            return const Scaffold(
              body: Center(child: CircularProgressIndicator(strokeWidth: 2)),
            );
          }
          if (!ctrl.shouldShowTaskHome) {
            return PairingPage(
              controller: ctrl,
              strings: strings,
              onToggleLocale: _toggleLocale,
              onToggleTheme: _toggleThemeMode,
              qrScannerSurfaceBuilder: widget.qrScannerSurfaceBuilder,
            );
          }
          return TaskHomeShell(
            controller: ctrl,
            strings: strings,
            onToggleLocale: _toggleLocale,
            onToggleTheme: _toggleThemeMode,
            qrScannerSurfaceBuilder: widget.qrScannerSurfaceBuilder,
          );
        },
      ),
    );
  }
}

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/app_lock.dart';
import '../core/l10n.dart';
import '../core/theme.dart';

/// Full-screen PIN lock gate placed in [MaterialApp.builder] so it covers the
/// ENTIRE root [Navigator] route stack (including `DiffViewerPage`,
/// `SettingsPage`, `ImageAnnotatorPage`, dialogs, and bottom sheets) whenever
/// [AppLockController.isLocked] is true.
class AppLockGate extends StatefulWidget {
  const AppLockGate({
    super.key,
    required this.appLock,
    required this.strings,
    required this.child,
  });

  final AppLockController appLock;
  final KiteonStrings strings;
  final Widget child;

  @override
  State<AppLockGate> createState() => _AppLockGateState();
}

class _AppLockGateState extends State<AppLockGate> {
  final TextEditingController _pinController = TextEditingController();
  String? _error;
  Timer? _cooldownTick;

  @override
  void initState() {
    super.initState();
    widget.appLock.addListener(_onLockChanged);
    if (widget.appLock.isInCooldown) {
      _ensureCooldownTicker();
    }
  }

  @override
  void didUpdateWidget(covariant AppLockGate oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.appLock != widget.appLock) {
      oldWidget.appLock.removeListener(_onLockChanged);
      widget.appLock.addListener(_onLockChanged);
      if (widget.appLock.isInCooldown) {
        _ensureCooldownTicker();
      }
    }
  }

  @override
  void dispose() {
    widget.appLock.removeListener(_onLockChanged);
    _cooldownTick?.cancel();
    _pinController.dispose();
    super.dispose();
  }

  void _onLockChanged() {
    if (!mounted) return;
    if (widget.appLock.isInCooldown && _cooldownTick == null) {
      _ensureCooldownTicker();
    } else if (!widget.appLock.isLocked) {
      _cooldownTick?.cancel();
      _cooldownTick = null;
      _error = null;
      _pinController.clear();
    }
  }

  void _ensureCooldownTicker() {
    _cooldownTick?.cancel();
    if (!widget.appLock.isInCooldown) {
      _cooldownTick = null;
      return;
    }
    _cooldownTick = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        _cooldownTick = null;
        return;
      }
      if (!widget.appLock.isInCooldown) {
        timer.cancel();
        _cooldownTick = null;
        setState(() => _error = null);
      } else {
        setState(() {});
      }
    });
  }

  void _attemptUnlock() {
    final s = widget.strings;
    final status = widget.appLock.verifyAndUnlock(_pinController.text);
    _pinController.clear();
    switch (status) {
      case PinUnlockStatus.unlocked:
      case PinUnlockStatus.notConfigured:
        _cooldownTick?.cancel();
        _cooldownTick = null;
        setState(() => _error = null);
        break;
      case PinUnlockStatus.invalidPin:
        setState(() => _error = s.pinIncorrect);
        break;
      case PinUnlockStatus.cooldownActive:
        _ensureCooldownTicker();
        final secs = widget.appLock.remainingCooldown.inSeconds.clamp(1, 999);
        setState(() => _error = s.pinCooldownText(secs));
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.appLock,
      builder: (context, _) {
        final locked = widget.appLock.isLocked;
        if (!locked) return widget.child;

        final c = context.colors;
        final s = widget.strings;
        final inCooldown = widget.appLock.isInCooldown;
        final cooldownSecs = widget.appLock.remainingCooldown.inSeconds.clamp(1, 999);
        final statusError = inCooldown ? s.pinCooldownText(cooldownSecs) : _error;

        final lockScaffold = Scaffold(
          key: const Key('app_lock_screen'),
          backgroundColor: c.background,
          body: SafeArea(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(24),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 340),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 52,
                        height: 52,
                        decoration: BoxDecoration(
                          color: c.surface,
                          borderRadius: BorderRadius.circular(AppRadius.block),
                          border: Border.all(color: c.border),
                        ),
                        child: Icon(Icons.lock_outline, size: 26, color: c.foreground),
                      ),
                      const SizedBox(height: 16),
                      Text(
                        s.appLockedHeading,
                        style: const TextStyle(fontSize: AppType.uiXl, fontWeight: FontWeight.w700),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        s.appLockedSubtitle,
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: AppType.uiCaption, color: c.foregroundSubtle),
                      ),
                      const SizedBox(height: 20),
                      TextField(
                        key: const Key('app_lock_pin_field'),
                        controller: _pinController,
                        enabled: !inCooldown,
                        obscureText: true,
                        enableSuggestions: false,
                        autocorrect: false,
                        enableIMEPersonalizedLearning: false,
                        keyboardType: TextInputType.number,
                        inputFormatters: [
                          FilteringTextInputFormatter.digitsOnly,
                          LengthLimitingTextInputFormatter(8),
                        ],
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          fontSize: AppType.uiXl,
                          letterSpacing: 6,
                          fontWeight: FontWeight.w600,
                        ),
                        decoration: InputDecoration(
                          hintText: '••••',
                          errorText: statusError,
                        ),
                        onSubmitted: (_) => _attemptUnlock(),
                      ),
                      const SizedBox(height: 14),
                      SizedBox(
                        width: double.infinity,
                        child: FilledButton(
                          key: const Key('app_lock_unlock_btn'),
                          onPressed: inCooldown ? null : _attemptUnlock,
                          child: Text(s.unlockAction),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );

        return Stack(
          children: [
            // Completely hide underlying Navigator routes from painting, input, and semantics
            Offstage(offstage: true, child: ExcludeSemantics(child: widget.child)),
            // Dedicated HeroControllerScope.none + Navigator supplies an Overlay
            // for TextField handles without sharing MaterialApp's HeroController.
            HeroControllerScope.none(
              child: Navigator(
                pages: [
                  MaterialPage<void>(
                    key: const ValueKey('app_lock_page'),
                    child: lockScaffold,
                  ),
                ],
                onDidRemovePage: (_) {},
              ),
            ),
          ],
        );
      },
    );
  }
}

import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/error_format.dart';
import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/session_controller.dart';
import 'motion.dart';
import 'qr_scan_page.dart';

/// Pairing & onboarding page.
///
/// Used both as the root onboarding screen (when zero hosts are paired) and as
/// a pushed modal route (`isModal: true`) when adding another host from the
/// Task Home host switcher.
class PairingPage extends StatefulWidget {
  const PairingPage({
    super.key,
    required this.controller,
    required this.strings,
    this.isModal = false,
    this.onToggleLocale,
    this.onToggleTheme,
    this.qrScannerSurfaceBuilder,
  });

  final SessionController controller;
  final KiteonStrings strings;
  final bool isModal;
  final VoidCallback? onToggleLocale;
  final VoidCallback? onToggleTheme;
  final QrScannerSurfaceBuilder? qrScannerSurfaceBuilder;

  @override
  State<PairingPage> createState() => _PairingPageState();
}

class _PairingPageState extends State<PairingPage> {
  final TextEditingController _uriController = TextEditingController();
  bool _openingScanner = false;
  String? _modalError;

  @override
  void dispose() {
    _uriController.dispose();
    super.dispose();
  }

  Future<void> _scanQr() async {
    if (_openingScanner || widget.controller.isBusy) return;
    _openingScanner = true;
    String? scanned;
    try {
      scanned = await Navigator.of(context).push<String>(
        MaterialPageRoute<String>(
          builder: (_) => QrScanPage(
            strings: widget.strings,
            scannerSurfaceBuilder: widget.qrScannerSurfaceBuilder,
          ),
        ),
      );
    } finally {
      _openingScanner = false;
    }
    if (!mounted || scanned == null || scanned.isEmpty) return;
    // Pass scanned URI directly without copying the one-time token into the visible TextField.
    await _pairUri(scanned, clearFieldOnSuccess: false);
  }

  Future<void> _pairUri(String rawUri, {required bool clearFieldOnSuccess}) async {
    if (widget.isModal) {
      setState(() => _modalError = null);
    }
    final ok = await widget.controller.pairAndConnect(rawUri);
    if (!mounted) return;
    if (ok) {
      if (clearFieldOnSuccess) {
        _uriController.clear();
      }
      if (widget.isModal && Navigator.of(context).canPop()) {
        Navigator.of(context).pop(true);
      }
    } else if (widget.isModal) {
      final err = widget.controller.lastError;
      // Keep pairing failure scoped locally to modal so TaskHomeShell isn't polluted on Back.
      widget.controller.clearError();
      setState(() => _modalError = err);
    }
  }

  Future<void> _enterDemo() async {
    final ok = await widget.controller.enterDemoMode();
    if (!mounted) return;
    if (ok && widget.isModal && Navigator.of(context).canPop()) {
      Navigator.of(context).pop(true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.strings;
    final c = context.colors;

    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final ctrl = widget.controller;
        final displayedError = widget.isModal ? _modalError : ctrl.lastError;
        return Scaffold(
          appBar: AppBar(
            title: Text(widget.isModal ? s.addHost : s.appTitle, style: const TextStyle(fontWeight: FontWeight.w700)),
            actions: [
              if (widget.onToggleTheme != null)
                IconButton(
                  key: const Key('theme_toggle_btn'),
                  visualDensity: VisualDensity.compact,
                  tooltip: s.toggleTheme,
                  onPressed: widget.onToggleTheme,
                  icon: Icon(
                    Theme.of(context).brightness == Brightness.dark
                        ? Icons.light_mode_outlined
                        : Icons.dark_mode_outlined,
                    size: 19,
                  ),
                ),
              if (widget.onToggleLocale != null)
                TextButton(
                  key: const Key('locale_toggle_btn'),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    minimumSize: const Size(36, 36),
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                  ),
                  onPressed: widget.onToggleLocale,
                  child: Text(s.isZh ? 'EN' : '中文'),
                ),
            ],
            bottom: const PreferredSize(preferredSize: Size.fromHeight(1), child: Divider(height: 1)),
          ),
          body: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 500),
              child: ListView(
                padding: const EdgeInsets.all(20),
                children: [
                  Container(
                    padding: const EdgeInsets.all(20),
                    decoration: BoxDecoration(
                      color: c.card,
                      borderRadius: BorderRadius.circular(AppRadius.card),
                      border: Border.all(color: c.borderFaint),
                      boxShadow: context.shadows.xs,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            Container(
                              width: 36,
                              height: 36,
                              decoration: BoxDecoration(
                                color: c.brandAccent.withValues(alpha: AppAlpha.light),
                                borderRadius: BorderRadius.circular(AppRadius.sm),
                              ),
                              child: Icon(Icons.lock_outline, color: c.brandAccentBright, size: 20),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Text(
                                s.pairHeading,
                                style: const TextStyle(fontSize: AppType.uiLg, fontWeight: FontWeight.w700),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        Text(
                          s.pairSubtitle,
                          style: TextStyle(fontSize: AppType.uiCaption, color: c.foregroundSubtle, height: 1.5),
                        ),
                        const SizedBox(height: 16),
                        PressScale(
                          child: FilledButton.icon(
                            key: const Key('scan_qr_btn'),
                            style: FilledButton.styleFrom(
                              backgroundColor: c.brandAccent,
                              foregroundColor: c.onBrandAccent,
                              padding: const EdgeInsets.symmetric(vertical: 13),
                            ),
                            onPressed: ctrl.isBusy ? null : _scanQr,
                            icon: const Icon(Icons.qr_code_scanner, size: 19),
                            label: Text(s.scanQr, style: const TextStyle(fontWeight: FontWeight.w600)),
                          ),
                        ),
                        const SizedBox(height: 18),
                        Row(
                          children: [
                            const Expanded(child: Divider()),
                            ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 240),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 10),
                                child: Text(
                                  s.pasteUriLabel,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  textAlign: TextAlign.center,
                                  style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtlest),
                                ),
                              ),
                            ),
                            const Expanded(child: Divider()),
                          ],
                        ),
                        const SizedBox(height: 12),
                        Semantics(
                          container: true,
                          textField: true,
                          child: TextField(
                            key: const Key('pairing_uri_field'),
                            controller: _uriController,
                            autocorrect: false,
                            enableSuggestions: false,
                            enableIMEPersonalizedLearning: false,
                            maxLength: kiteonMaxPairingUriLength,
                            buildCounter: (_, {required currentLength, required isFocused, required maxLength}) => null,
                            maxLines: 2,
                            style: const TextStyle(fontSize: AppType.uiCaption, fontFamily: 'monospace'),
                            decoration: InputDecoration(hintText: s.pairUriHint),
                          ),
                        ),
                        if (displayedError != null) ...[
                          const SizedBox(height: 10),
                          Text(
                            formatUserFriendlyError(displayedError, s),
                            key: const Key('pairing_error_text'),
                            maxLines: 4,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: c.destructive, fontSize: AppType.uiSm),
                          ),
                        ],
                        const SizedBox(height: 14),
                        PressScale(
                          child: FilledButton(
                            key: const Key('pair_connect_btn'),
                            style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 12)),
                            onPressed: ctrl.isBusy
                                ? null
                                : () => _pairUri(_uriController.text, clearFieldOnSuccess: true),
                            child: ctrl.isBusy
                                ? SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CircularProgressIndicator(strokeWidth: 2, color: c.onBrand),
                                  )
                                : Text(s.pairAndConnect),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (!widget.isModal) ...[
                    const SizedBox(height: 14),
                    OutlinedButton.icon(
                      key: const Key('enter_demo_btn'),
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        side: BorderSide(color: c.border),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(AppRadius.sm)),
                      ),
                      onPressed: ctrl.isBusy ? null : _enterDemo,
                      icon: Icon(Icons.play_circle_outline, size: 18, color: c.foregroundSubtle),
                      label: Text(s.tryOfflineDemo, style: TextStyle(color: c.foreground)),
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

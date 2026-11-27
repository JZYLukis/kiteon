import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';

const MethodChannel _kQrScannerChannel = MethodChannel('dev.kiteon/qr_scanner');

typedef QrScannerSurfaceBuilder = Widget Function(
  BuildContext context,
  void Function(String rawValue) onRawScanned,
);

/// Pure Apache-2.0, zero-telemetry camera QR scanner for `kiteon://pair` URIs.
///
/// On Android, launches the native CameraX + ZXing `QrScanActivity` via
/// `dev.kiteon/qr_scanner` (zero proprietary ML Kit / Clearcut dependencies).
/// Validates scanned codes with [parsePairingUri] before popping and guards
/// route currency so an in-flight camera frame can never double-pop an
/// underlying route during dismissal.
class QrScanPage extends StatefulWidget {
  const QrScanPage({
    super.key,
    required this.strings,
    this.scannerSurfaceBuilder,
  });

  final KiteonStrings strings;

  /// Optional builder for injecting a custom or deterministic scanner surface.
  final QrScannerSurfaceBuilder? scannerSurfaceBuilder;

  @override
  State<QrScanPage> createState() => _QrScanPageState();
}

class _QrScanPageState extends State<QrScanPage> {
  bool _handled = false;
  bool _nativeLaunching = false;
  bool _cameraUnavailable = false;
  String? _invalidHint;

  @override
  void initState() {
    super.initState();
    if (widget.scannerSurfaceBuilder == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_handled) {
          unawaited(_launchNativeScanner());
        }
      });
    }
  }

  Future<void> _launchNativeScanner() async {
    if (_nativeLaunching || _handled || !mounted) return;
    setState(() {
      _nativeLaunching = true;
      _cameraUnavailable = false;
      _invalidHint = null;
    });
    final s = widget.strings;
    try {
      final raw = await _kQrScannerChannel.invokeMethod<String>('scanQr', {
        'title': s.qrScanTitle,
        'hint': s.qrScanHint,
        'invalidHint': s.qrInvalidUri,
        'cancelLabel': s.usePasteInstead,
      });
      if (!mounted || _handled) return;
      if (raw == null || raw.trim().isEmpty) {
        _cancelScan();
        return;
      }
      _handleRawCode(raw);
      if (mounted && !_handled) {
        setState(() => _nativeLaunching = false);
      }
    } on PlatformException {
      if (!mounted || _handled) return;
      setState(() {
        _nativeLaunching = false;
        _cameraUnavailable = true;
      });
    } on MissingPluginException {
      if (!mounted || _handled) return;
      setState(() {
        _nativeLaunching = false;
        _cameraUnavailable = true;
      });
    }
  }

  void _handleRawCode(String raw) {
    final route = ModalRoute.of(context);
    if (_handled || !mounted || (route != null && !route.isCurrent)) return;
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return;
    if (trimmed.length > kiteonMaxPairingUriLength) {
      if (_invalidHint != widget.strings.qrInvalidUri) {
        setState(() => _invalidHint = widget.strings.qrInvalidUri);
      }
      return;
    }
    try {
      parsePairingUri(trimmed);
    } catch (_) {
      if (_invalidHint != widget.strings.qrInvalidUri) {
        setState(() => _invalidHint = widget.strings.qrInvalidUri);
      }
      return;
    }
    _handled = true;
    Navigator.of(context).pop<String>(trimmed);
  }

  void _cancelScan() {
    final route = ModalRoute.of(context);
    if (_handled || !mounted || (route != null && !route.isCurrent)) return;
    _handled = true;
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.strings;
    final c = context.colors;

    return PopScope(
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) _handled = true;
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(s.qrScanTitle),
          bottom: const PreferredSize(preferredSize: Size.fromHeight(1), child: Divider(height: 1)),
        ),
        body: Column(
          children: [
            Expanded(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  if (widget.scannerSurfaceBuilder != null)
                    widget.scannerSurfaceBuilder!(context, _handleRawCode)
                  else if (_cameraUnavailable)
                    _CameraFallback(
                      strings: s,
                      onRetry: () => unawaited(_launchNativeScanner()),
                    )
                  else if (_invalidHint != null)
                    Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.qr_code_2_outlined, size: 42, color: c.destructive),
                            const SizedBox(height: 12),
                            TextButton.icon(
                              onPressed: () => unawaited(_launchNativeScanner()),
                              icon: const Icon(Icons.refresh, size: 17),
                              label: Text(s.retry),
                            ),
                          ],
                        ),
                      ),
                    )
                  else
                    Center(
                      child: _nativeLaunching
                          ? const CircularProgressIndicator(strokeWidth: 2)
                          : _CameraFallback(
                              strings: s,
                              onRetry: () => unawaited(_launchNativeScanner()),
                            ),
                    ),
                  if (widget.scannerSurfaceBuilder != null)
                    IgnorePointer(
                      child: Center(
                        child: Container(
                          width: 240,
                          height: 240,
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(AppRadius.card),
                            border: Border.all(color: c.brandAccent, width: 2.5),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
            Container(
              width: double.infinity,
              color: c.header,
              padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
              child: SafeArea(
                top: false,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      s.qrScanHint,
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: AppType.uiCaption, color: c.foregroundSubtle),
                    ),
                    if (_invalidHint != null) ...[
                      const SizedBox(height: 8),
                      Text(
                        _invalidHint!,
                        key: const Key('qr_invalid_hint'),
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: AppType.uiSm, color: c.destructive, fontWeight: FontWeight.w500),
                      ),
                    ],
                    const SizedBox(height: 10),
                    OutlinedButton(
                      key: const Key('qr_paste_fallback_btn'),
                      onPressed: _cancelScan,
                      child: Text(s.usePasteInstead),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _CameraFallback extends StatelessWidget {
  const _CameraFallback({required this.strings, required this.onRetry});

  final KiteonStrings strings;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.videocam_off_outlined, size: 42, color: c.foregroundSubtlest),
            const SizedBox(height: 12),
            Text(
              strings.qrCameraUnavailable,
              textAlign: TextAlign.center,
              style: TextStyle(color: c.foregroundSubtle, fontSize: AppType.uiBase),
            ),
            const SizedBox(height: 12),
            TextButton.icon(
              onPressed: onRetry,
              icon: const Icon(Icons.refresh, size: 17),
              label: Text(strings.retry),
            ),
          ],
        ),
      ),
    );
  }
}

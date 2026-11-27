import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../core/l10n.dart';
import '../core/theme.dart';

typedef QrScannerSurfaceBuilder = Widget Function(
  BuildContext context,
  void Function(String rawValue) onRawScanned,
);

/// Camera QR scanner for `kiteon://pair` URIs.
///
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
  String? _invalidHint;
  int _scannerRetrySeed = 0;

  void _handleRawCode(String raw) {
    final route = ModalRoute.of(context);
    if (_handled || !mounted || (route != null && !route.isCurrent)) return;
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return;
    try {
      parsePairingUri(trimmed);
    } catch (_) {
      setState(() => _invalidHint = widget.strings.qrInvalidUri);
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
                  else
                    // Omit external controller so MobileScanner manages app
                    // pause/resume camera lifecycle automatically.
                    MobileScanner(
                      key: ValueKey<int>(_scannerRetrySeed),
                      onDetect: (capture) {
                        for (final barcode in capture.barcodes) {
                          final raw = barcode.rawValue;
                          if (raw != null && raw.isNotEmpty) {
                            _handleRawCode(raw);
                            if (_handled) break;
                          }
                        }
                      },
                      errorBuilder: (context, error) => _CameraFallback(
                        strings: s,
                        onRetry: () => setState(() => _scannerRetrySeed += 1),
                      ),
                    ),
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

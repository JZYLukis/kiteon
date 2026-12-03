import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';

const MethodChannel _kQrScannerChannel = MethodChannel('dev.kiteon/qr_scanner');

/// Result of picking a QR code image from the OS photo library.
class GalleryQrResult {
  const GalleryQrResult({this.uri, this.errorMessage});
  final String? uri;
  final String? errorMessage;
}

/// Invokes the pure Apache-2.0 Android ZXing photo-picker QR decoder directly.
Future<GalleryQrResult> scanQrFromPhotoGallery(KiteonStrings strings) async {
  try {
    final raw = await _kQrScannerChannel.invokeMethod<String>('scanQrFromGallery', {
      'title': strings.qrScanTitle,
      'hint': strings.qrScanHint,
      'invalidHint': strings.qrInvalidUri,
      'cancelLabel': strings.usePasteInstead,
      'galleryLabel': strings.pickQrFromGallery,
      'galleryNotFound': strings.qrGalleryNotFound,
    });
    if (raw == null || raw.trim().isEmpty) {
      return const GalleryQrResult();
    }
    final trimmed = raw.trim();
    if (trimmed.length > kiteonMaxPairingUriLength) {
      return GalleryQrResult(errorMessage: strings.qrInvalidUri);
    }
    try {
      parsePairingUri(trimmed);
    } catch (_) {
      return GalleryQrResult(errorMessage: strings.qrInvalidUri);
    }
    return GalleryQrResult(uri: trimmed);
  } on PlatformException catch (e) {
    if (e.code == 'INVALID_QR_IN_IMAGE') {
      return GalleryQrResult(errorMessage: strings.qrInvalidUri);
    }
    if (e.code == 'NO_QR_IN_IMAGE') {
      return GalleryQrResult(errorMessage: strings.qrGalleryNotFound);
    }
    return GalleryQrResult(errorMessage: strings.qrGalleryUnavailable);
  } on MissingPluginException {
    return GalleryQrResult(errorMessage: strings.qrGalleryUnavailable);
  }
}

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
  late bool _nativeLaunching = widget.scannerSurfaceBuilder == null;
  bool _nativeCallActive = false;
  bool _galleryPicking = false;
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
    if (_nativeCallActive || _galleryPicking || _handled || !mounted) return;
    _nativeCallActive = true;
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
        'galleryLabel': s.pickQrFromGallery,
        'galleryNotFound': s.qrGalleryNotFound,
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
    } finally {
      _nativeCallActive = false;
    }
  }

  Future<void> _pickFromGalleryFallback() async {
    if (_galleryPicking || _nativeCallActive || _handled || !mounted) return;
    setState(() => _galleryPicking = true);
    try {
      final res = await scanQrFromPhotoGallery(widget.strings);
      if (!mounted || _handled) return;
      if (res.uri != null) {
        _handleRawCode(res.uri!);
      } else if (res.errorMessage != null) {
        setState(() => _invalidHint = res.errorMessage);
      }
    } finally {
      if (mounted) setState(() => _galleryPicking = false);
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
                      busy: _galleryPicking || _nativeCallActive,
                      onRetry: () => unawaited(_launchNativeScanner()),
                      onPickGallery: _pickFromGalleryFallback,
                    )
                  else if (_invalidHint != null)
                    Center(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.all(20),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.qr_code_2_outlined, size: 40, color: c.destructive),
                            const SizedBox(height: 10),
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
                              busy: _galleryPicking || _nativeCallActive,
                              onRetry: () => unawaited(_launchNativeScanner()),
                              onPickGallery: _pickFromGalleryFallback,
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
  const _CameraFallback({
    required this.strings,
    required this.onRetry,
    this.onPickGallery,
    this.busy = false,
  });

  final KiteonStrings strings;
  final VoidCallback onRetry;
  final VoidCallback? onPickGallery;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.videocam_off_outlined, size: 40, color: c.foregroundSubtlest),
            const SizedBox(height: 10),
            Text(
              strings.qrCameraUnavailable,
              textAlign: TextAlign.center,
              style: TextStyle(color: c.foregroundSubtle, fontSize: AppType.uiBase),
            ),
            const SizedBox(height: 14),
            Wrap(
              spacing: 10,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: [
                if (onPickGallery != null)
                  FilledButton.icon(
                    key: const Key('qr_gallery_fallback_btn'),
                    onPressed: busy ? null : onPickGallery,
                    icon: const Icon(Icons.photo_library_outlined, size: 17),
                    label: Text(strings.pickQrFromGallery),
                  ),
                TextButton.icon(
                  onPressed: busy ? null : onRetry,
                  icon: const Icon(Icons.refresh, size: 17),
                  label: Text(strings.retry),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

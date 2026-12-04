import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/error_format.dart';
import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/session_controller.dart';
import 'kiteon_logo.dart';
import 'motion.dart';
import 'qr_scan_page.dart';

/// Pairing & onboarding page.
///
/// Minimalist single-CTA flow: scan QR or pick QR from Photos, with safe
/// clipboard pairing-link auto-detection (never echoing one-time tokens) and
/// collapsible manual URI entry.
class PairingPage extends StatefulWidget {
  const PairingPage({
    super.key,
    required this.controller,
    required this.strings,
    this.isModal = false,
    this.onToggleLocale,
    this.onToggleTheme,
    this.qrScannerSurfaceBuilder,
    this.galleryQrPicker,
    this.clipboardReader,
  });

  final SessionController controller;
  final KiteonStrings strings;
  final bool isModal;
  final VoidCallback? onToggleLocale;
  final VoidCallback? onToggleTheme;
  final QrScannerSurfaceBuilder? qrScannerSurfaceBuilder;
  final Future<GalleryQrResult> Function(KiteonStrings strings)? galleryQrPicker;
  final Future<String?> Function()? clipboardReader;

  @override
  State<PairingPage> createState() => _PairingPageState();
}

class _PairingPageState extends State<PairingPage> with WidgetsBindingObserver {
  final TextEditingController _uriController = TextEditingController();
  bool _openingScanner = false;
  bool _showManualEntry = false;
  String? _localError;
  // Kept strictly in-memory (never echoed into visible TextField or labels) so users can
  // retry a scanned QR or connect from clipboard without leaking the one-time token.
  String? _lastFailedScannedUri;
  String? _clipboardPairingUri;
  String? _clipboardHostUrl;
  String? _clipboardRelayHost;
  String? _clipboardPubFingerprint;
  bool _clipboardHasRelay = false;
  String? _dismissedClipboardUri;

  static String _shortPubFingerprint(String pub) {
    final trimmed = pub.trim();
    if (trimmed.length <= 14) return trimmed;
    return '${trimmed.substring(0, 8)}…${trimmed.substring(trimmed.length - 4)}';
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_checkClipboardForPairingUri());
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted && !_openingScanner) {
      unawaited(_checkClipboardForPairingUri());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _lastFailedScannedUri = null;
    _clipboardPairingUri = null;
    _dismissedClipboardUri = null;
    _uriController.dispose();
    super.dispose();
  }

  Future<void> _checkClipboardForPairingUri() async {
    if (_openingScanner) return;
    String? raw;
    try {
      if (widget.clipboardReader != null) {
        raw = await widget.clipboardReader!();
      } else {
        // Avoid invoking getPrimaryClip() (and Android 12+ paste toast) when clipboard has no text.
        if (!await Clipboard.hasStrings()) return;
        final data = await Clipboard.getData(Clipboard.kTextPlain);
        raw = data?.text;
      }
    } catch (_) {
      return;
    }
    if (!mounted) return;
    final trimmed = raw?.trim() ?? '';
    if (trimmed.isEmpty ||
        trimmed.length > kiteonMaxPairingUriLength ||
        !trimmed.startsWith('kiteon://pair')) {
      if (_clipboardPairingUri != null) {
        setState(() {
          _clipboardPairingUri = null;
          _clipboardHostUrl = null;
          _clipboardRelayHost = null;
          _clipboardPubFingerprint = null;
          _clipboardHasRelay = false;
        });
      }
      return;
    }
    if (trimmed == _dismissedClipboardUri) return;
    try {
      final parsed = parsePairingUri(trimmed);
      if (!mounted) return;
      final hasRelay = parsed.relayUrl != null && parsed.relayUrl!.isNotEmpty;
      final relayHost =
          hasRelay ? (Uri.tryParse(parsed.relayUrl!)?.host ?? '') : '';
      final hostUrl = parsed.url;
      final pubFp = _shortPubFingerprint(parsed.daemonIdentityPub);
      if (_clipboardPairingUri != trimmed ||
          _clipboardHasRelay != hasRelay ||
          _clipboardHostUrl != hostUrl ||
          _clipboardRelayHost != relayHost ||
          _clipboardPubFingerprint != pubFp) {
        setState(() {
          _clipboardPairingUri = trimmed;
          _clipboardHostUrl = hostUrl;
          _clipboardRelayHost = relayHost.isNotEmpty ? relayHost : null;
          _clipboardPubFingerprint = pubFp;
          _clipboardHasRelay = hasRelay;
        });
      }
    } catch (_) {
      if (_clipboardPairingUri != null) {
        setState(() {
          _clipboardPairingUri = null;
          _clipboardHostUrl = null;
          _clipboardRelayHost = null;
          _clipboardPubFingerprint = null;
          _clipboardHasRelay = false;
        });
      }
    }
  }

  static bool _isRetryableQrError(String? err) {
    if (err == null || err.isEmpty) return false;
    final upper = err.toUpperCase();
    const nonRetryableMarkers = [
      'INVALID_PAIRING_TOKEN',
      'MITM_KEY_MISMATCH',
      'INVALID_SIGNATURE',
      'UNAUTHORIZED',
      'UNSUPPORTED_VERSION',
      'INVALID_URL',
      'FORMATEXCEPTION',
      'KITEONCRYPTOEXCEPTION',
      'INVALID PAIRING',
      'INVALID WEBSOCKET URL',
    ];
    for (final marker in nonRetryableMarkers) {
      if (upper.contains(marker)) return false;
    }
    return true;
  }

  Future<void> _scanQr() async {
    if (_openingScanner || widget.controller.isBusy) return;
    _openingScanner = true;
    if (_lastFailedScannedUri != null || _localError != null) {
      setState(() {
        _lastFailedScannedUri = null;
        _localError = null;
      });
    }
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
    await _pairUri(scanned, clearFieldOnSuccess: false, fromQrScan: true);
  }

  Future<void> _pickQrFromGallery() async {
    if (_openingScanner || widget.controller.isBusy) return;
    _openingScanner = true;
    if (_lastFailedScannedUri != null || _localError != null) {
      setState(() {
        _lastFailedScannedUri = null;
        _localError = null;
      });
    }
    GalleryQrResult res;
    try {
      final picker = widget.galleryQrPicker ?? scanQrFromPhotoGallery;
      res = await picker(widget.strings);
    } finally {
      _openingScanner = false;
    }
    if (!mounted) return;
    if (res.uri != null && res.uri!.isNotEmpty) {
      await _pairUri(res.uri!, clearFieldOnSuccess: false, fromQrScan: true);
    } else if (res.errorMessage != null && res.errorMessage!.isNotEmpty) {
      setState(() => _localError = res.errorMessage);
    }
  }

  Future<void> _pairUri(
    String rawUri, {
    required bool clearFieldOnSuccess,
    bool fromQrScan = false,
  }) async {
    setState(() {
      _localError = null;
      if (!fromQrScan) _lastFailedScannedUri = null;
    });
    final ok = await widget.controller.pairAndConnect(rawUri);
    if (!mounted) return;
    if (ok) {
      _lastFailedScannedUri = null;
      _clipboardPairingUri = null;
      _clipboardHostUrl = null;
      _clipboardRelayHost = null;
      _clipboardPubFingerprint = null;
      if (clearFieldOnSuccess) {
        _uriController.clear();
      }
      if (widget.isModal && Navigator.of(context).canPop()) {
        Navigator.of(context).pop(true);
      }
    } else {
      final err = widget.controller.lastError;
      if (widget.isModal) {
        // Keep pairing failure scoped locally to modal so TaskHomeShell isn't polluted on Back.
        widget.controller.clearError();
      }
      final isRetryable = _isRetryableQrError(err);
      final retainForRetry =
          fromQrScan && (!widget.controller.isConnected || widget.controller.isDemoMode) && isRetryable;
      setState(() {
        if (widget.isModal) _localError = err;
        _lastFailedScannedUri = retainForRetry ? rawUri : null;
        if (!isRetryable && rawUri == _clipboardPairingUri) {
          _dismissedClipboardUri = _clipboardPairingUri;
          _clipboardPairingUri = null;
          _clipboardHostUrl = null;
          _clipboardRelayHost = null;
          _clipboardPubFingerprint = null;
          _clipboardHasRelay = false;
        }
      });
    }
  }

  Future<void> _enterDemo() async {
    if (_lastFailedScannedUri != null) {
      setState(() => _lastFailedScannedUri = null);
    }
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
        final displayedError = _localError ?? (widget.isModal ? null : ctrl.lastError);
        return Scaffold(
          appBar: AppBar(
            title: widget.isModal
                ? Text(
                    s.pairHeading,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  )
                : Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const KiteonLogo(key: Key('pairing_appbar_logo'), size: 22),
                      const SizedBox(width: 8),
                      Text(s.appTitle, style: const TextStyle(fontWeight: FontWeight.w700)),
                    ],
                  ),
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
              constraints: const BoxConstraints(maxWidth: 460),
              child: ListView(
                padding: const EdgeInsets.fromLTRB(20, 28, 20, 24),
                children: [
                  Container(
                    padding: const EdgeInsets.all(22),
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
                              width: 40,
                              height: 40,
                              decoration: BoxDecoration(
                                color: c.accent,
                                borderRadius: BorderRadius.circular(AppRadius.sm),
                              ),
                              alignment: Alignment.center,
                              child: const KiteonLogo(key: Key('pairing_card_logo'), size: 22),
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
                        if (_clipboardPairingUri != null) ...[
                          const SizedBox(height: 14),
                          Container(
                            key: const Key('clipboard_pair_banner'),
                            padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
                            decoration: BoxDecoration(
                              color: c.brandAccent.withValues(alpha: AppAlpha.light),
                              borderRadius: BorderRadius.circular(AppRadius.sm),
                              border: Border.all(color: c.brandAccent.withValues(alpha: AppAlpha.mid)),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Padding(
                                      padding: const EdgeInsets.only(top: 2),
                                      child: Icon(Icons.content_paste_go, size: 18, color: c.brandAccentBright),
                                    ),
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            s.clipboardPairingDetected,
                                            style: const TextStyle(fontSize: AppType.uiSm, fontWeight: FontWeight.w600),
                                          ),
                                          Text(
                                            _clipboardHasRelay
                                                ? s.clipboardPairingRelayHint
                                                : s.clipboardPairingLanHint,
                                            style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle),
                                          ),
                                          if (_clipboardHostUrl != null &&
                                              _clipboardHostUrl!.isNotEmpty) ...[
                                            const SizedBox(height: 3),
                                            Text(
                                              [
                                                _clipboardHostUrl!,
                                                if (_clipboardRelayHost != null &&
                                                    _clipboardRelayHost!.isNotEmpty)
                                                  s.clipboardPairingRelayHost(_clipboardRelayHost!),
                                                if (_clipboardPubFingerprint != null &&
                                                    _clipboardPubFingerprint!.isNotEmpty)
                                                  s.clipboardPairingFingerprint(_clipboardPubFingerprint!),
                                              ].join(' · '),
                                              key: const Key('clipboard_pair_preview'),
                                              maxLines: 3,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: AppType.uiXs,
                                                fontFamily: 'monospace',
                                                color: c.foregroundSubtle,
                                              ),
                                            ),
                                          ],
                                        ],
                                      ),
                                    ),
                                    IconButton(
                                      key: const Key('clipboard_pair_dismiss_btn'),
                                      visualDensity: VisualDensity.compact,
                                      padding: EdgeInsets.zero,
                                      constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                                      icon: Icon(Icons.close, size: 16, color: c.foregroundSubtle),
                                      onPressed: () {
                                        setState(() {
                                          _dismissedClipboardUri = _clipboardPairingUri;
                                          _clipboardPairingUri = null;
                                          _clipboardHostUrl = null;
                                          _clipboardRelayHost = null;
                                          _clipboardPubFingerprint = null;
                                        });
                                      },
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 8),
                                Align(
                                  alignment: Alignment.centerRight,
                                  child: FilledButton(
                                    key: const Key('clipboard_pair_connect_btn'),
                                    style: FilledButton.styleFrom(
                                      backgroundColor: c.brandAccent,
                                      foregroundColor: c.onBrandAccent,
                                      visualDensity: VisualDensity.compact,
                                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                                    ),
                                    onPressed: (ctrl.isBusy || _openingScanner)
                                        ? null
                                        : () {
                                            final uri = _clipboardPairingUri;
                                            if (uri != null) {
                                              unawaited(_pairUri(uri, clearFieldOnSuccess: false, fromQrScan: true));
                                            }
                                          },
                                    child: Text(s.clipboardConnectAction),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                        const SizedBox(height: 18),
                        PressScale(
                          child: FilledButton.icon(
                            key: const Key('scan_qr_btn'),
                            style: FilledButton.styleFrom(
                              backgroundColor: c.brandAccent,
                              foregroundColor: c.onBrandAccent,
                              padding: const EdgeInsets.symmetric(vertical: 14),
                            ),
                            onPressed: ctrl.isBusy ? null : _scanQr,
                            icon: ctrl.isBusy
                                ? SizedBox(
                                    width: 17,
                                    height: 17,
                                    child: CircularProgressIndicator(strokeWidth: 2, color: c.onBrandAccent),
                                  )
                                : const Icon(Icons.qr_code_scanner, size: 20),
                            label: Text(s.scanQr, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 15)),
                          ),
                        ),
                        const SizedBox(height: 10),
                        OutlinedButton.icon(
                          key: const Key('scan_qr_gallery_btn'),
                          style: OutlinedButton.styleFrom(
                            padding: const EdgeInsets.symmetric(vertical: 12),
                            side: BorderSide(color: c.border),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(AppRadius.sm)),
                          ),
                          onPressed: ctrl.isBusy ? null : _pickQrFromGallery,
                          icon: Icon(Icons.photo_library_outlined, size: 18, color: c.foregroundSubtle),
                          label: Text(s.pickQrFromGallery, style: TextStyle(color: c.foreground)),
                        ),
                        if (displayedError != null) ...[
                          const SizedBox(height: 12),
                          Text(
                            formatUserFriendlyError(displayedError, s),
                            key: const Key('pairing_error_text'),
                            maxLines: 4,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: c.destructive, fontSize: AppType.uiSm),
                          ),
                          if (_lastFailedScannedUri != null) ...[
                            const SizedBox(height: 8),
                            Align(
                              alignment: Alignment.centerLeft,
                              child: OutlinedButton.icon(
                                key: const Key('retry_scanned_qr_btn'),
                                style: OutlinedButton.styleFrom(
                                  visualDensity: VisualDensity.compact,
                                  minimumSize: const Size(0, 36),
                                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                                ),
                                onPressed: (ctrl.isBusy || _openingScanner || (widget.isModal && ctrl.isConnected && !ctrl.isDemoMode))
                                    ? null
                                    : () => _pairUri(
                                          _lastFailedScannedUri!,
                                          clearFieldOnSuccess: false,
                                          fromQrScan: true,
                                        ),
                                icon: const Icon(Icons.refresh, size: 16),
                                label: Text(s.retryScannedQr),
                              ),
                            ),
                          ],
                        ],
                        const SizedBox(height: 14),
                        Center(
                          child: TextButton.icon(
                            key: const Key('toggle_manual_uri_btn'),
                            style: TextButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              foregroundColor: c.foregroundSubtle,
                            ),
                            onPressed: () {
                              setState(() => _showManualEntry = !_showManualEntry);
                            },
                            icon: Icon(
                              _showManualEntry ? Icons.expand_less : Icons.link,
                              size: 16,
                            ),
                            label: Text(s.pasteUriLabel, style: const TextStyle(fontSize: AppType.uiSm)),
                          ),
                        ),
                        if (_showManualEntry) ...[
                          const SizedBox(height: 8),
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
                              onChanged: (_) {
                                if (_lastFailedScannedUri != null) {
                                  setState(() => _lastFailedScannedUri = null);
                                }
                              },
                            ),
                          ),
                          const SizedBox(height: 10),
                          PressScale(
                            child: FilledButton(
                              key: const Key('pair_connect_btn'),
                              style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 12)),
                              onPressed: (ctrl.isBusy || _openingScanner)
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
                      ],
                    ),
                  ),
                  if (!widget.isModal) ...[
                    const SizedBox(height: 14),
                    Center(
                      child: TextButton.icon(
                        key: const Key('enter_demo_btn'),
                        onPressed: (ctrl.isBusy || _openingScanner) ? null : _enterDemo,
                        icon: Icon(Icons.play_circle_outline, size: 17, color: c.foregroundSubtle),
                        label: Text(
                          s.tryOfflineDemo,
                          style: TextStyle(color: c.foregroundSubtle, fontSize: AppType.uiSm),
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(height: 6),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(Icons.lock_outline, size: 13, color: c.foregroundSubtlest),
                      const SizedBox(width: 5),
                      Flexible(
                        child: Text(
                          s.pairE2eeFooter,
                          textAlign: TextAlign.center,
                          style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtlest),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

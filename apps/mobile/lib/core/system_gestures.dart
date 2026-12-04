import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Official Android 10+ (`View.setSystemGestureExclusionRects`) bridge for
/// thumb-zone left/right edge swipe handles on wide/foldable layouts (ADR 0009).
///
/// Android enforces a hard platform limit of 200dp vertical exclusion per edge;
/// Kiteon stays conservatively within 160dp centered in the lower-middle thumb
/// reach zone so the rest of each screen edge preserves normal OS Back swipes.
class SystemGestureExclusionBridge {
  SystemGestureExclusionBridge._();

  static const MethodChannel _channel =
      MethodChannel('dev.kiteon/gesture_exclusion');

  static String? _lastSignature;
  static bool _obscured = false;
  static List<Map<String, int>> _desiredRects = const [];

  /// Pure logical-to-physical pixel rect builder for thumb-height edge handles.
  static List<Map<String, int>> buildThumbEdgeExclusionRects({
    required Size logicalSize,
    required double devicePixelRatio,
    required bool leftEdge,
    required bool rightEdge,
    double stripWidthDp = 36.0,
    double stripHeightDp = 160.0,
  }) {
    if ((!leftEdge && !rightEdge) ||
        logicalSize.width <= 0 ||
        logicalSize.height <= 0 ||
        devicePixelRatio <= 0) {
      return const [];
    }
    final safeHeight = math.min(stripHeightDp, math.min(180.0, logicalSize.height * 0.45));
    if (safeHeight <= 0) return const [];
    final safeWidth = math.min(stripWidthDp, logicalSize.width * 0.12);
    final maxTop = math.max(0.0, logicalSize.height - safeHeight - 24.0);
    final minTop = math.min(96.0, maxTop);
    final topDp = (logicalSize.height * 0.50).clamp(minTop, maxTop);
    final bottomDp = (topDp + safeHeight).clamp(topDp, logicalSize.height);

    final topPx = (topDp * devicePixelRatio).round();
    final bottomPx = (bottomDp * devicePixelRatio).round();
    final widthPx = (safeWidth * devicePixelRatio).round();
    final fullWidthPx = (logicalSize.width * devicePixelRatio).round();

    final rects = <Map<String, int>>[];
    if (leftEdge) {
      rects.add(<String, int>{
        'left': 0,
        'top': topPx,
        'right': widthPx,
        'bottom': bottomPx,
      });
    }
    if (rightEdge) {
      rects.add(<String, int>{
        'left': math.max(0, fullWidthPx - widthPx),
        'top': topPx,
        'right': fullWidthPx,
        'bottom': bottomPx,
      });
    }
    return rects;
  }

  /// Sends deduplicated exclusion rects to Android (no-op on other platforms).
  static Future<void> sync({
    required Size logicalSize,
    required double devicePixelRatio,
    required bool leftEdge,
    required bool rightEdge,
  }) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    final rects = buildThumbEdgeExclusionRects(
      logicalSize: logicalSize,
      devicePixelRatio: devicePixelRatio,
      leftEdge: leftEdge,
      rightEdge: rightEdge,
    );
    _desiredRects = rects;
    if (_obscured) {
      await _sendRects(const []);
      return;
    }
    await _sendRects(rects);
  }

  /// Clears all active edge gesture exclusions.
  static Future<void> clear() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    _desiredRects = const [];
    await _sendRects(const []);
  }

  /// Suppresses edge gesture exclusions while a full-screen security veil /
  /// PIN lock gate covers the app, and restores desired rects on unlock.
  static Future<void> setObscured(bool obscured) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    if (_obscured == obscured) return;
    _obscured = obscured;
    if (obscured) {
      await _sendRects(const []);
    } else {
      await _sendRects(_desiredRects);
    }
  }

  /// Invalidates the deduplication cache (e.g., on Activity resume) so the next
  /// sync re-applies exclusions even if viewport dimensions did not change.
  static void invalidateCache() {
    _lastSignature = null;
  }

  @visibleForTesting
  static void resetCacheForTest() {
    _lastSignature = null;
    _obscured = false;
    _desiredRects = const [];
  }

  static Future<void> _sendRects(List<Map<String, int>> rects) async {
    final sig = rects
        .map((r) => '${r['left']},${r['top']},${r['right']},${r['bottom']}')
        .join(';');
    if (sig == _lastSignature) return;
    try {
      await _channel.invokeMethod<void>('setExclusionRects', <String, Object>{
        'rects': rects,
      });
      _lastSignature = sig;
    } on MissingPluginException {
      // Headless / test host without Android platform channel.
      _lastSignature = null;
    } catch (_) {
      // Best-effort platform hint; never cache failed transmissions.
      _lastSignature = null;
    }
  }
}

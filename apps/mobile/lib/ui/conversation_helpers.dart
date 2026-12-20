import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show immutable;
import 'package:kiteon_client/kiteon_client.dart';

import 'conversation_search.dart';
import 'conversation_turn_model.dart';

@immutable
class PickedImageData {
  const PickedImageData({
    required this.bytes,
    required this.mimeType,
    this.fileName,
  });

  final Uint8List bytes;
  final String mimeType;
  final String? fileName;
}

typedef ImagePickerCallback = Future<PickedImageData?> Function();

/// Detects image MIME type strictly from file header magic bytes (`PNG`, `JPEG`, `WebP`).
String? detectAllowedImageMime(Uint8List bytes) {
  if (bytes.length >= 8 &&
      bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4E &&
      bytes[3] == 0x47 &&
      bytes[4] == 0x0D &&
      bytes[5] == 0x0A &&
      bytes[6] == 0x1A &&
      bytes[7] == 0x0A) {
    return 'image/png';
  }
  if (bytes.length >= 3 &&
      bytes[0] == 0xFF &&
      bytes[1] == 0xD8 &&
      bytes[2] == 0xFF) {
    return 'image/jpeg';
  }
  if (bytes.length >= 12 &&
      bytes[0] == 0x52 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x46 &&
      bytes[8] == 0x57 &&
      bytes[9] == 0x45 &&
      bytes[10] == 0x42 &&
      bytes[11] == 0x50) {
    return 'image/webp';
  }
  return null;
}

String sanitizeAttachmentName(String? raw, String mimeType) {
  final ext = switch (mimeType) {
    'image/jpeg' => 'jpg',
    'image/webp' => 'webp',
    _ => 'png',
  };
  if (raw == null || raw.trim().isEmpty) return 'image.$ext';
  var cleaned = raw.trim().replaceAll('\\', '/');
  final slash = cleaned.lastIndexOf('/');
  if (slash >= 0) cleaned = cleaned.substring(slash + 1);
  cleaned = cleaned.replaceAll('\x00', '').trim();
  if (cleaned.isEmpty) return 'image.$ext';
  return cleaned.length > 120 ? cleaned.substring(0, 120) : cleaned;
}

String _normLocationPath(String raw) {
  var norm = raw.trim().replaceAll('\\', '/').toLowerCase();
  while (norm.startsWith('./')) {
    norm = norm.substring(2);
  }
  return norm;
}

bool _isRootedLocationPath(String norm) =>
    norm.startsWith('/') || RegExp(r'^[a-z]:/').hasMatch(norm);

/// Returns [locations] not already represented by a file header in [diffs].
/// Suffix matching is restricted to absolute-vs-relative pairs so distinct
/// sibling files sharing a filename are never hidden.
List<String> filterLocationsNotCoveredByDiffs(
    List<String> locations, List<DiffContent> diffs) {
  if (locations.isEmpty) return const [];
  if (diffs.isEmpty) return locations;
  final diffPaths = diffs
      .map((d) => _normLocationPath(d.path))
      .where((p) => p.isNotEmpty)
      .toList(growable: false);
  if (diffPaths.isEmpty) return locations;
  return locations.where((loc) {
    final normLoc = _normLocationPath(loc);
    final locRooted = _isRootedLocationPath(normLoc);
    for (final dp in diffPaths) {
      if (normLoc == dp) return false;
      final dpRooted = _isRootedLocationPath(dp);
      if (locRooted && !dpRooted && normLoc.endsWith('/$dp')) return false;
      if (!locRooted && dpRooted && dp.endsWith('/$normLoc')) return false;
    }
    return true;
  }).toList(growable: false);
}

String formatBytesLabel(int bytes) {
  if (bytes < 1024) return '${bytes}B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(0)}KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)}MB';
}

final RegExp _markdownTableSepRe =
    RegExp(r'^\s*\|?\s*:?-{3,}:?\s*(\|\s*:?-{3,}:?\s*)+\|?\s*$', multiLine: true);

bool _textContainsWideBlock(String text) {
  if (text.isEmpty) return false;
  if (text.contains('```') || text.contains('~~~')) return true;
  if (text.contains('|') && _markdownTableSepRe.hasMatch(text)) return true;
  return false;
}

bool displayItemNeedsFullWidth(ConversationDisplayItem item) {
  return switch (item) {
    SegmentDividerDisplayItem() => false,
    InteractionReceiptDisplayItem() => false,
    UserMessageDisplayItem() => false,
    ActivityCardDisplayItem() => false,
    CollapsedUpdatesDisplayItem() => false,
    TurnWorkDisplayItem(:final entries) => entries.any(
        (e) =>
            e.entry.diffs.isNotEmpty ||
            _textContainsWideBlock(e.entry.text) ||
            _textContainsWideBlock(e.entry.thought),
      ),
  };
}

class PendingAttachment {
  const PendingAttachment({
    required this.bytes,
    required this.mimeType,
    required this.fileName,
  });

  final Uint8List bytes;
  final String mimeType;
  final String fileName;

  PromptImageAttachment toProtocolAttachment() => PromptImageAttachment(
        mimeType: mimeType,
        data: base64Encode(bytes),
        fileName: fileName,
      );
}

({TurnWorkDisplayItem? turn, int? jumpEntryIdx}) resolveLatestTurnContext(
  List<ConversationDisplayItem> displayItems,
) {
  for (var i = displayItems.length - 1; i >= 0; i--) {
    final item = displayItems[i];
    if (item is TurnWorkDisplayItem) {
      int? startIdx = item.entries.isNotEmpty ? item.entries.first.index : null;
      if (i > 0 && displayItems[i - 1] is UserMessageDisplayItem) {
        startIdx = (displayItems[i - 1] as UserMessageDisplayItem).item.index;
      }
      return (turn: item, jumpEntryIdx: startIdx);
    }
  }
  for (var i = displayItems.length - 1; i >= 0; i--) {
    final item = displayItems[i];
    if (item is UserMessageDisplayItem) {
      return (turn: null, jumpEntryIdx: item.item.index);
    }
  }
  return (turn: null, jumpEntryIdx: null);
}

bool activeSearchMatchIsThought(
  List<TimelineEntry> entries,
  int activeEntryIdx, {
  required String searchQuery,
  required bool useRegex,
}) {
  return activeEntryIdx >= 0 &&
      activeEntryIdx < entries.length &&
      entries[activeEntryIdx].thought.trim().isNotEmpty &&
      searchQuery.trim().isNotEmpty &&
      searchTimelineEntries(
            [
              TimelineEntry(
                id: entries[activeEntryIdx].id,
                seq: entries[activeEntryIdx].seq,
                kind: entries[activeEntryIdx].kind,
                thought: entries[activeEntryIdx].thought,
              ),
            ],
            searchQuery,
            useRegex: useRegex,
          ).totalMatches >
          0;
}

({TimelineEntry entry, bool turnRunning})? resolveLiveSubagentEntry({
  required ThreadTimelineState? timeline,
  required ThreadSummary? thread,
  required TimelineEntry snapshot,
}) {
  if (timeline == null) return null;
  final effectiveStatus =
      !timeline.isCachedPreview ? timeline.status : thread?.status;
  final turnRunning = effectiveStatus == 'running' &&
      !timeline.isCachedPreview &&
      timeline.pendingPermissions.isEmpty;
  final targetSubId = snapshot.subagent?.id;
  for (var i = timeline.entries.length - 1; i >= 0; i--) {
    final e = timeline.entries[i];
    if (e.kind != TimelineEntryKind.toolCall) continue;
    if (e.id == snapshot.id &&
        (e.seq == snapshot.seq ||
            targetSubId == null ||
            e.subagent?.id == targetSubId)) {
      return (entry: e, turnRunning: turnRunning);
    }
    if (targetSubId != null &&
        targetSubId.isNotEmpty &&
        e.subagent?.id == targetSubId) {
      return (entry: e, turnRunning: turnRunning);
    }
  }
  return null;
}

/// Estimates whether a short conversation fits comfortably inside the viewport
/// so `ListView.builder(reverse: true, shrinkWrap: true)` top-aligns short
/// threads cleanly without flickering back once content exceeds viewport height.
bool shouldCompactTopAlignConversation({
  required List<ConversationDisplayItem> items,
  required double viewportWidth,
  required double viewportHeight,
  required double textScale,
  required bool latchedFullViewport,
  required bool hasScrollableOverflow,
  required Map<String, bool> turnOpenMap,
  required Map<String, bool> turnLiveCollapsedMap,
  required Map<String, bool> reasoningOpenMap,
  bool hasOlderHeader = false,
  bool showWorkingRow = false,
}) {
  if (items.isEmpty) return true;
  if (latchedFullViewport) return false;
  if (items.length > 10 || viewportHeight <= 0) {
    return false;
  }
  if (hasScrollableOverflow) {
    return false;
  }
  final effWidth = viewportWidth > 0 ? viewportWidth : 360.0;
  final charsPerLine =
      math.max(18, ((effWidth - 56.0) / (8.2 * textScale)).floor());
  final lineHeight = 20.0 * textScale;
  var estHeight = (hasOlderHeader ? 64.0 : 24.0) +
      (showWorkingRow ? 36.0 * textScale : 0.0);
  final threshold = viewportHeight * 0.85;
  int estimateTextLines(String text) => text.isEmpty
      ? 0
      : '\n'.allMatches(text).length + 1 + (text.length ~/ charsPerLine);

  for (final item in items) {
    switch (item) {
      case SegmentDividerDisplayItem():
        estHeight += 40.0 * textScale;
      case InteractionReceiptDisplayItem():
        estHeight += 36.0 * textScale;
      case UserMessageDisplayItem(:final item):
        final lines = math.max(1, estimateTextLines(item.entry.text));
        estHeight +=
            44.0 + lines * lineHeight + item.entry.attachments.length * 84.0;
      case ActivityCardDisplayItem():
        estHeight += 48.0 * textScale;
      case CollapsedUpdatesDisplayItem():
        estHeight += 36.0 * textScale;
      case TurnWorkDisplayItem():
        final expandable = item.hasCollapsibleWork;
        final isExpanded = !expandable ||
            (item.isRunning
                ? !(turnLiveCollapsedMap[item.turnKey] ?? false)
                : (turnOpenMap[item.turnKey] ?? item.defaultOpen));
        if (expandable) {
          estHeight += 36.0 * textScale;
        }
        if (!isExpanded) {
          final reply = item.visibleReply;
          if (reply != null) {
            estHeight += 24.0 + estimateTextLines(reply.entry.text) * lineHeight;
          }
        } else {
          for (final e in item.entries) {
            final entry = e.entry;
            if (entry.thought.isNotEmpty) {
              final thoughtOpen =
                  reasoningOpenMap[timelineEntryStateKey(entry)] ??
                      item.isRunning;
              estHeight += thoughtOpen
                  ? (28.0 + estimateTextLines(entry.thought) * lineHeight)
                  : 32.0 * textScale;
            }
            if (entry.text.isNotEmpty) {
              estHeight += 20.0 + estimateTextLines(entry.text) * lineHeight;
            }
            if (entry.kind == TimelineEntryKind.toolCall) {
              estHeight += 36.0 * textScale +
                  entry.diffs.length * 180.0 +
                  (entry.subagent != null ? 56.0 : 0.0) +
                  (entry.rawOutput != null && entry.rawOutput!.isNotEmpty
                      ? 48.0
                      : 0.0);
            }
            if (estHeight >= threshold) {
              return false;
            }
          }
        }
    }
    if (estHeight >= threshold) {
      return false;
    }
  }
  return true;
}

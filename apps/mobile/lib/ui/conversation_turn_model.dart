import 'package:flutter/foundation.dart';
import 'package:kiteon_client/kiteon_client.dart';

/// Pairs a [TimelineEntry] with its original index in `ThreadTimelineState.entries`
/// so search hit indices and scroll targets remain aligned 1:1 after turn grouping.
@immutable
class IndexedTimelineEntry {
  const IndexedTimelineEntry({required this.index, required this.entry});

  final int index;
  final TimelineEntry entry;
}

/// Top-level visual item projected from a flat chronological [TimelineEntry] list.
sealed class ConversationDisplayItem {
  const ConversationDisplayItem();
}

@immutable
class SegmentDividerDisplayItem extends ConversationDisplayItem {
  const SegmentDividerDisplayItem(this.item);

  final IndexedTimelineEntry item;
}

@immutable
class UserMessageDisplayItem extends ConversationDisplayItem {
  const UserMessageDisplayItem(this.item);

  final IndexedTimelineEntry item;
}

/// One logical agent turn grouping all contiguous work entries (`assistantTurn`,
/// `toolCall`, `error`) between user prompts or segment boundaries.
@immutable
class TurnWorkDisplayItem extends ConversationDisplayItem {
  const TurnWorkDisplayItem({
    required this.turnKey,
    required this.entries,
    required this.isLatestTurn,
    required this.isRunning,
    this.isWaitingPermission = false,
    this.triggerUserTs,
  });

  final String turnKey;
  final List<IndexedTimelineEntry> entries;
  final bool isLatestTurn;
  final bool isRunning;
  final bool isWaitingPermission;
  final int? triggerUserTs;

  /// True only while actively crunching/streaming (not paused on a human approval prompt).
  bool get isActivelyStreaming => isRunning && !isWaitingPermission;

  /// The final non-empty assistant prose entry shown outside the collapsed turn
  /// header once the turn completes.
  IndexedTimelineEntry? get visibleReply {
    for (var i = entries.length - 1; i >= 0; i--) {
      final item = entries[i];
      if (item.entry.kind == TimelineEntryKind.assistantTurn && item.entry.text.trim().isNotEmpty) {
        return item;
      }
    }
    return null;
  }

  /// File-edit tool calls with inline diffs that stay scannable outside the
  /// collapsed turn header upon completion.
  List<IndexedTimelineEntry> get diffTools => entries
      .where((e) => e.entry.kind == TimelineEntryKind.toolCall && e.entry.diffs.isNotEmpty)
      .toList(growable: false);

  /// Whether this turn contains work worth folding behind a turn header
  /// (reasoning, tool calls, errors, or multiple interleaved segments).
  /// Pure single-block Q&A replies omit the header and flow directly.
  bool get hasCollapsibleWork {
    if (entries.isEmpty) return false;
    if (entries.length > 1) return true;
    final only = entries.first.entry;
    if (only.kind != TimelineEntryKind.assistantTurn) return true;
    return only.thought.trim().isNotEmpty;
  }

  /// Whether the turn ended abnormally (error entry, failed/cancelled tool, or
  /// interrupted stop reason) so it defaults expanded rather than hiding errors.
  bool get hasError {
    for (final item in entries) {
      final e = item.entry;
      if (e.kind == TimelineEntryKind.error) return true;
      if (e.kind == TimelineEntryKind.toolCall && isToolFailedOrDenied(e.status)) return true;
      final sr = e.stopReason?.toLowerCase();
      if (sr != null &&
          (sr == 'cancelled' ||
              sr == 'error' ||
              sr == 'failed' ||
              sr == 'interrupted' ||
              sr == 'aborted' ||
              sr == 'refusal')) {
        return true;
      }
    }
    return false;
  }

  /// Default expansion state for a completed turn:
  /// - Abnormal/error turns or tool-only turns with no final prose default open.
  /// - Normal completed turns with a visible reply default collapsed.
  bool get defaultOpen => hasError || (visibleReply == null && entries.isNotEmpty);

  int? get startedAtMs {
    if (triggerUserTs != null && triggerUserTs! > 0) return triggerUserTs;
    for (final item in entries) {
      final t = item.entry.ts;
      if (t != null && t > 0) return t;
    }
    return null;
  }

  int? get endedAtMs {
    if (isRunning) return null;
    int? latest;
    for (final item in entries) {
      final c = item.entry.completedAt ?? item.entry.thoughtEndedAt ?? item.entry.ts;
      if (c != null && c > 0 && (latest == null || c > latest)) {
        latest = c;
      }
    }
    return latest;
  }

  int? get durationMs {
    final start = startedAtMs;
    final end = endedAtMs;
    if (start == null || end == null || end < start) return null;
    return end - start;
  }

  /// Full assistant prose joined across segments for turn-tail copy.
  String get allReplyTextJoined {
    final parts = <String>[];
    for (final item in entries) {
      if (item.entry.kind == TimelineEntryKind.assistantTurn && item.entry.text.trim().isNotEmpty) {
        parts.add(item.entry.text);
      }
    }
    return parts.join('\n\n');
  }

  bool containsEntryIndex(int entryIdx) {
    if (entryIdx < 0) return false;
    for (final item in entries) {
      if (item.index == entryIdx) return true;
    }
    return false;
  }

  /// Whether [activeEntryIdx] targets content hidden inside the collapsible work
  /// drawer (intermediate tools/reasoning/text, or reasoning text on the visible reply).
  bool shouldRevealForSearch(int activeEntryIdx, {bool activeMatchInThought = false}) {
    if (activeEntryIdx < 0 || !hasCollapsibleWork) return false;
    for (final item in entries) {
      if (item.index != activeEntryIdx) continue;
      final reply = visibleReply;
      if (reply != null && reply.index == activeEntryIdx) {
        return activeMatchInThought && reply.entry.thought.trim().isNotEmpty;
      }
      // File-diff tools stay visible outside the fold, so no need to expand the turn drawer.
      if (item.entry.kind == TimelineEntryKind.toolCall && item.entry.diffs.isNotEmpty) {
        return false;
      }
      return true;
    }
    return false;
  }
}

/// Projects flat [entries] into user messages, segment dividers, and turn groups.
List<ConversationDisplayItem> buildConversationDisplayItems(
  List<TimelineEntry> entries, {
  required bool threadIsRunning,
  bool waitingPermission = false,
}) {
  final out = <ConversationDisplayItem>[];
  var currentTurnEntries = <IndexedTimelineEntry>[];
  int? pendingUserTs;
  String? pendingUserId;

  void flushTurn() {
    if (currentTurnEntries.isEmpty) return;
    final turnKey = pendingUserId != null
        ? 'turn_u_$pendingUserId'
        : 'turn_${currentTurnEntries.first.entry.id}';
    out.add(
      TurnWorkDisplayItem(
        turnKey: turnKey,
        entries: List.unmodifiable(currentTurnEntries),
        isLatestTurn: false,
        isRunning: false,
        triggerUserTs: pendingUserTs,
      ),
    );
    currentTurnEntries = <IndexedTimelineEntry>[];
    pendingUserTs = null;
    pendingUserId = null;
  }

  for (var i = 0; i < entries.length; i++) {
    final entry = entries[i];
    final indexed = IndexedTimelineEntry(index: i, entry: entry);
    switch (entry.kind) {
      case TimelineEntryKind.segmentDivider:
        flushTurn();
        out.add(SegmentDividerDisplayItem(indexed));
      case TimelineEntryKind.userMessage:
        flushTurn();
        pendingUserTs = entry.ts;
        pendingUserId = entry.id;
        out.add(UserMessageDisplayItem(indexed));
      case TimelineEntryKind.assistantTurn:
      case TimelineEntryKind.toolCall:
      case TimelineEntryKind.error:
        currentTurnEntries.add(indexed);
    }
  }

  // Only mark a turn as the live latest turn when it sits at the very end of
  // the timeline (no newer user prompt or handoff divider came after it).
  if (currentTurnEntries.isNotEmpty) {
    final turnKey = pendingUserId != null
        ? 'turn_u_$pendingUserId'
        : 'turn_${currentTurnEntries.first.entry.id}';
    out.add(
      TurnWorkDisplayItem(
        turnKey: turnKey,
        entries: List.unmodifiable(currentTurnEntries),
        isLatestTurn: true,
        isRunning: threadIsRunning,
        isWaitingPermission: threadIsRunning && waitingPermission,
        triggerUserTs: pendingUserTs,
      ),
    );
  }

  return List.unmodifiable(out);
}

enum ToolGroupKind {
  explore,
  terminal,
}

bool isToolFailedOrDenied(String? status) {
  final s = status?.toLowerCase();
  return s == 'failed' || s == 'error' || s == 'cancelled' || s == 'denied' || s == 'rejected';
}

bool isToolCompletedStatus(String? status) {
  final s = status?.toLowerCase();
  return s == 'completed' || s == 'done';
}

bool isToolRunningStatus(String? status, {required bool turnRunning}) {
  if (!turnRunning) return false;
  final s = status?.toLowerCase();
  return s == null || s.isEmpty || s == 'in_progress' || s == 'running' || s == 'pending';
}

/// Infers a tool's semantic category (explore vs terminal) solely from its kind
/// and title, independent of completion/failure status, so failed tools retain
/// accurate icons.
ToolGroupKind? inferToolCategory(TimelineEntry entry) {
  if (entry.kind != TimelineEntryKind.toolCall) return null;
  if (entry.diffs.isNotEmpty) return null;

  final kind = entry.toolKind?.trim().toLowerCase();
  if (kind != null && kind.isNotEmpty) {
    if (kind == 'read' ||
        kind == 'search' ||
        kind == 'fetch' ||
        kind == 'list' ||
        kind == 'glob' ||
        kind == 'grep') {
      return ToolGroupKind.explore;
    }
    if (kind == 'execute' ||
        kind == 'command' ||
        kind == 'shell' ||
        kind == 'terminal' ||
        kind == 'bash') {
      return ToolGroupKind.terminal;
    }
    if (kind == 'edit' || kind == 'write' || kind == 'delete' || kind == 'move') {
      return null;
    }
  }

  final title = entry.title?.trim().toLowerCase() ?? '';
  if (title.isEmpty) return null;
  if (RegExp(r'^(edit|write|update|create|modify|delete|patch|replace|apply)\b').hasMatch(title)) {
    return null;
  }
  if (RegExp(r'^(read|view|list|search|grep|find|glob|fetch|inspect|stat|ls|cat|open)\b').hasMatch(title)) {
    return ToolGroupKind.explore;
  }
  if (RegExp(r'^(run|exec|execute|bash|shell|terminal|command|npm|node|dart|flutter|git|python|pytest|cargo|go)\b')
      .hasMatch(title)) {
    return ToolGroupKind.terminal;
  }
  return null;
}

/// Classifies non-diff, non-failed tool calls for consecutive quiet grouping.
/// File edits (with diffs) and failed/denied tools always return `null` so they
/// remain individually prominent.
ToolGroupKind? classifyToolForGrouping(TimelineEntry entry) {
  if (isToolFailedOrDenied(entry.status)) return null;
  return inferToolCategory(entry);
}

/// Stable per-entry state key that remains unique even if the same `toolCallId`
/// is reused across different segments in the same thread.
String timelineEntryStateKey(TimelineEntry entry) => '${entry.id}@${entry.seq}';

/// Finds the display-item index containing [entryIndex], or `-1` if absent.
int displayItemIndexForEntry(List<ConversationDisplayItem> items, int entryIndex) {
  if (entryIndex < 0) return -1;
  for (var i = 0; i < items.length; i++) {
    final item = items[i];
    switch (item) {
      case SegmentDividerDisplayItem(item: final indexed):
        if (indexed.index == entryIndex) return i;
      case UserMessageDisplayItem(item: final indexed):
        if (indexed.index == entryIndex) return i;
      case TurnWorkDisplayItem():
        if (item.containsEntryIndex(entryIndex)) return i;
    }
  }
  return -1;
}

sealed class TurnWorkUnit {
  const TurnWorkUnit();
}

@immutable
class EntryWorkUnit extends TurnWorkUnit {
  const EntryWorkUnit(this.item);

  final IndexedTimelineEntry item;
}

@immutable
class ToolGroupWorkUnit extends TurnWorkUnit {
  const ToolGroupWorkUnit({required this.kind, required this.items});

  final ToolGroupKind kind;
  final List<IndexedTimelineEntry> items;

  String get groupKey => '${kind.name}_${items.first.entry.id}';
}

/// Groups runs of >= 2 consecutive explore or terminal tool calls inside one turn.
/// Single items, file edits, failed tools, reasoning, and prose stay ungrouped.
List<TurnWorkUnit> buildTurnWorkUnits(List<IndexedTimelineEntry> entries) {
  final units = <TurnWorkUnit>[];
  var i = 0;
  while (i < entries.length) {
    final kind = classifyToolForGrouping(entries[i].entry);
    if (kind == null) {
      units.add(EntryWorkUnit(entries[i]));
      i += 1;
      continue;
    }
    var j = i + 1;
    while (j < entries.length && classifyToolForGrouping(entries[j].entry) == kind) {
      j += 1;
    }
    if (j - i >= 2) {
      units.add(ToolGroupWorkUnit(kind: kind, items: List.unmodifiable(entries.sublist(i, j))));
    } else {
      units.add(EntryWorkUnit(entries[i]));
    }
    i = j;
  }
  return List.unmodifiable(units);
}

/// Clips the leading end of [text] safely without splitting UTF-16 surrogate pairs,
/// preserving the newest trailing tokens during streaming reasoning.
String clipHeadSafe(String text, int maxCodeUnits) {
  if (text.length <= maxCodeUnits || maxCodeUnits <= 1) return text;
  var cut = text.length - maxCodeUnits;
  // If `cut` lands on a UTF-16 low surrogate (0xDC00..0xDFFF), advance by 1
  // so we never leave an orphaned trailing half of an emoji/astral glyph.
  if (cut > 0 && cut < text.length) {
    final unit = text.codeUnitAt(cut);
    if (unit >= 0xDC00 && unit <= 0xDFFF) {
      cut += 1;
    }
  }
  if (cut >= text.length) return '…';
  return '…${text.substring(cut)}';
}

/// Returns the latest non-empty trimmed line of [thought], head-clipped safely.
String extractLatestNonEmptyLine(String thought, {int maxCodeUnits = 64}) {
  final lines = thought.split('\n');
  for (var i = lines.length - 1; i >= 0; i--) {
    final trimmed = lines[i].trim();
    if (trimmed.isNotEmpty) {
      return clipHeadSafe(trimmed, maxCodeUnits);
    }
  }
  return '';
}

/// Formats an elapsed duration in milliseconds for compact turn/reasoning bars.
String formatElapsedDuration(int ms, {required bool isZh}) {
  final clamped = ms < 0 ? 0 : ms;
  final totalSeconds = clamped < 1000 ? 1 : (clamped / 1000).round();
  if (totalSeconds < 60) {
    return isZh ? '$totalSeconds 秒' : '${totalSeconds}s';
  }
  final minutes = totalSeconds ~/ 60;
  final seconds = totalSeconds % 60;
  if (seconds == 0) {
    return isZh ? '$minutes 分' : '${minutes}m';
  }
  return isZh ? '$minutes 分 $seconds 秒' : '${minutes}m ${seconds}s';
}

/// Formats a local wall-clock timestamp as `HH:mm`.
String formatLocalClockHHmm(int epochMs) {
  final dt = DateTime.fromMillisecondsSinceEpoch(epochMs).toLocal();
  final hh = dt.hour.toString().padLeft(2, '0');
  final mm = dt.minute.toString().padLeft(2, '0');
  return '$hh:$mm';
}

import 'package:flutter/foundation.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';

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
class InteractionReceiptDisplayItem extends ConversationDisplayItem {
  const InteractionReceiptDisplayItem(this.item);

  final IndexedTimelineEntry item;
}

@immutable
class UserMessageDisplayItem extends ConversationDisplayItem {
  const UserMessageDisplayItem(this.item);

  final IndexedTimelineEntry item;
}

@immutable
class ActivityCardDisplayItem extends ConversationDisplayItem {
  const ActivityCardDisplayItem(this.item);

  final IndexedTimelineEntry item;
}

@immutable
class CollapsedUpdatesDisplayItem extends ConversationDisplayItem {
  const CollapsedUpdatesDisplayItem({
    required this.groupKey,
    required this.entries,
  });

  final String groupKey;
  final List<IndexedTimelineEntry> entries;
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
      if (item.entry.kind == TimelineEntryKind.assistantTurn &&
          item.entry.text.trim().isNotEmpty) {
        return item;
      }
    }
    return null;
  }

  /// File-edit tool calls with inline diffs that stay scannable outside the
  /// collapsed turn header upon completion.
  List<IndexedTimelineEntry> get diffTools => entries
      .where((e) =>
          e.entry.kind == TimelineEntryKind.toolCall &&
          e.entry.diffs.isNotEmpty)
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
      if (e.kind == TimelineEntryKind.toolCall &&
          isToolFailedOrDenied(e.subagent?.status ?? e.status)) {
        return true;
      }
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
  bool get defaultOpen =>
      hasError || (visibleReply == null && entries.isNotEmpty);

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
      final c =
          item.entry.completedAt ?? item.entry.thoughtEndedAt ?? item.entry.ts;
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
      if (item.entry.kind == TimelineEntryKind.assistantTurn &&
          item.entry.text.trim().isNotEmpty) {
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
  bool shouldRevealForSearch(int activeEntryIdx,
      {bool activeMatchInThought = false}) {
    if (activeEntryIdx < 0 || !hasCollapsibleWork) return false;
    for (final item in entries) {
      if (item.index != activeEntryIdx) continue;
      final reply = visibleReply;
      if (reply != null && reply.index == activeEntryIdx) {
        return activeMatchInThought && reply.entry.thought.trim().isNotEmpty;
      }
      // File-diff tools stay visible outside the fold, so no need to expand the turn drawer.
      if (item.entry.kind == TimelineEntryKind.toolCall &&
          item.entry.diffs.isNotEmpty) {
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
  var pendingUpdates = <IndexedTimelineEntry>[];
  int? pendingUserTs;
  String? pendingUserId;

  void flushUpdates() {
    if (pendingUpdates.isEmpty) return;
    if (pendingUpdates.length == 1) {
      out.add(ActivityCardDisplayItem(pendingUpdates.first));
    } else {
      out.add(
        CollapsedUpdatesDisplayItem(
          groupKey: 'updates_${pendingUpdates.first.entry.id}',
          entries: List.unmodifiable(pendingUpdates),
        ),
      );
    }
    pendingUpdates = <IndexedTimelineEntry>[];
  }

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
        flushUpdates();
        out.add(SegmentDividerDisplayItem(indexed));
      case TimelineEntryKind.interactionReceipt:
        flushTurn();
        flushUpdates();
        out.add(InteractionReceiptDisplayItem(indexed));
      case TimelineEntryKind.userMessage:
        flushTurn();
        flushUpdates();
        pendingUserTs = entry.ts;
        pendingUserId = entry.id;
        out.add(UserMessageDisplayItem(indexed));
      case TimelineEntryKind.activityCard:
        flushTurn();
        final card = entry.activityCard;
        final canCollapse = card != null &&
            card.collapsible &&
            card.cardKind != ActivityCardKind.workItemPrompt &&
            card.tone != ActivityCardTone.error;
        if (canCollapse) {
          pendingUpdates.add(indexed);
        } else {
          flushUpdates();
          out.add(ActivityCardDisplayItem(indexed));
        }
      case TimelineEntryKind.assistantTurn:
      case TimelineEntryKind.toolCall:
      case TimelineEntryKind.error:
        flushUpdates();
        currentTurnEntries.add(indexed);
    }
  }
  flushUpdates();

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
  edit,
  terminal,
  activity,
}

enum ToolActionBucket {
  webFetch,
  webSearch,
  fileRead,
  codeSearch,
  fileEdit,
  terminal,
  todo,
  other,
}

/// Normalizes a file path for cross-platform grouping and deduplication.
String normalizeToolFilePath(String raw) {
  var s = raw.trim().replaceAll('\\', '/');
  while (s.startsWith('./')) {
    s = s.substring(2);
  }
  while (s.length > 1 && s.endsWith('/')) {
    s = s.substring(0, s.length - 1);
  }
  return s;
}

bool isToolFailedOrDenied(String? status) {
  final s = status?.toLowerCase();
  return s == 'failed' ||
      s == 'error' ||
      s == 'cancelled' ||
      s == 'canceled' ||
      s == 'denied' ||
      s == 'rejected';
}

bool isToolCompletedStatus(String? status) {
  final s = status?.toLowerCase();
  return s == 'completed' || s == 'done';
}

bool isToolRunningStatus(String? status, {required bool turnRunning}) {
  if (!turnRunning) return false;
  final s = status?.toLowerCase();
  return s == null ||
      s.isEmpty ||
      s == 'in_progress' ||
      s == 'running' ||
      s == 'pending';
}

String _normalizeToken(String raw) =>
    raw.trim().toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '');

bool _isTodoTool(TimelineEntry entry) {
  if (entry.diffs.isNotEmpty) return false;
  final kind = entry.toolKind?.trim().toLowerCase();
  if (kind == 'todo') return true;
  final nameTok = _normalizeToken(entry.toolName ?? '');
  if (nameTok == 'todowrite' ||
      nameTok == 'todoread' ||
      nameTok == 'updateplan' ||
      nameTok == 'taskcreate' ||
      nameTok == 'taskupdate') {
    return true;
  }
  final titleTok = _normalizeToken(entry.title ?? '');
  return titleTok == 'todowrite' ||
      titleTok == 'edittodowrite' ||
      titleTok == 'writetodowrite' ||
      titleTok == 'todoread' ||
      titleTok == 'updateplan';
}

/// Returns `true` when [entry] represents a subagent delegation (`Agent`, `Task`,
/// `sub_agent`, Paseo provider subagent, or `create_agent`).
bool isSubagentEntry(TimelineEntry entry) {
  if (entry.kind != TimelineEntryKind.toolCall) return false;
  if (entry.subagent != null) return true;
  final kind = entry.toolKind?.trim().toLowerCase();
  if (kind == 'subagent' || kind == 'sub_agent') return true;
  final rawName = (entry.toolName ?? '').trim().toLowerCase();
  final nameTok = _normalizeToken(rawName);
  if (nameTok == 'taskoutput' ||
      nameTok == 'taskstop' ||
      nameTok == 'tasklist' ||
      nameTok == 'taskget') {
    return false;
  }
  if (nameTok == 'swarm') {
    final input = entry.rawInput;
    if (input != null) {
      for (final kv in input.entries) {
        final lk = kv.key.toLowerCase();
        final v = kv.value;
        if (v is String && v.trim().isNotEmpty) {
          if (lk == 'action' && v.trim().toLowerCase() == 'add') return true;
          if (lk == 'brief') return true;
        }
      }
    }
    return false;
  }
  if (nameTok == 'agent' ||
      nameTok == 'task' ||
      nameTok == 'subagent' ||
      nameTok == 'invokesubagent' ||
      nameTok == 'dispatchagent' ||
      nameTok == 'createagent' ||
      nameTok == 'spawnagent' ||
      rawName.endsWith('__create_agent') ||
      rawName.endsWith('.create_agent')) {
    return true;
  }
  final titleLower = (entry.title ?? '').trim().toLowerCase();
  final titleTok = _normalizeToken(titleLower);
  if (titleTok == 'taskoutput' || titleTok == 'taskstop') return false;
  if (titleTok == 'agent' ||
      titleTok == 'subagent' ||
      titleLower.startsWith('subagent:')) {
    return true;
  }
  return false;
}

/// Returns `true` when [entry] is a file-modification tool call (edit, write,
/// patch, delete, move, or carries inline diffs). Todo tools and subagents are
/// excluded so they remain classified in their dedicated buckets.
bool isFileEditTool(TimelineEntry entry) {
  if (entry.kind != TimelineEntryKind.toolCall) return false;
  if (_isTodoTool(entry) || isSubagentEntry(entry)) return false;
  if (entry.diffs.isNotEmpty) return true;

  final kind = entry.toolKind?.trim().toLowerCase() ?? '';
  if (kind == 'edit' || kind == 'write' || kind == 'delete' || kind == 'move') {
    return true;
  }
  if (kind == 'execute' ||
      kind == 'command' ||
      kind == 'shell' ||
      kind == 'terminal' ||
      kind == 'bash' ||
      kind == 'read' ||
      kind == 'list' ||
      kind == 'search' ||
      kind == 'grep' ||
      kind == 'glob' ||
      kind == 'fetch' ||
      kind == 'web_search') {
    return false;
  }
  final rawName = entry.toolName?.trim().toLowerCase() ?? '';
  final nameTok = _normalizeToken(rawName);
  if (nameTok == 'edit' ||
      nameTok == 'editfile' ||
      nameTok == 'multiedit' ||
      nameTok == 'write' ||
      nameTok == 'writefile' ||
      nameTok == 'writetofile' ||
      nameTok == 'createfile' ||
      nameTok == 'movefile' ||
      nameTok == 'renamefile' ||
      nameTok == 'applypatch' ||
      nameTok == 'patch' ||
      nameTok == 'patchfile' ||
      nameTok == 'replacefilecontent' ||
      nameTok == 'multireplacefilecontent' ||
      nameTok == 'strreplaceeditor' ||
      nameTok == 'strreplacebasededittool' ||
      nameTok == 'notebookedit' ||
      nameTok == 'editnotebook' ||
      nameTok == 'deletefile' ||
      rawName.endsWith('__edit_file') ||
      rawName.endsWith('.edit_file') ||
      rawName.endsWith('__write_file') ||
      rawName.endsWith('.write_file') ||
      rawName.endsWith('__create_file') ||
      rawName.endsWith('.create_file') ||
      rawName.endsWith('__delete_file') ||
      rawName.endsWith('.delete_file') ||
      rawName.endsWith('__move_file') ||
      rawName.endsWith('.move_file') ||
      rawName.endsWith('__rename_file') ||
      rawName.endsWith('.rename_file') ||
      rawName.endsWith('__apply_patch') ||
      rawName.endsWith('.apply_patch')) {
    return true;
  }
  // Do not let generic title verbs override known non-edit tool names (e.g. Bash: "Update deps").
  if (nameTok == 'bash' ||
      nameTok == 'shell' ||
      nameTok == 'terminal' ||
      nameTok == 'runcommand' ||
      nameTok == 'read' ||
      nameTok == 'readfile' ||
      nameTok == 'viewfile' ||
      nameTok == 'listdir' ||
      nameTok == 'grep' ||
      nameTok == 'glob' ||
      nameTok == 'webfetch' ||
      nameTok == 'websearch' ||
      nameTok == 'taskoutput' ||
      nameTok == 'taskstop' ||
      nameTok == 'tasklist' ||
      nameTok == 'taskget' ||
      nameTok.contains('fetch') ||
      nameTok.contains('search')) {
    return false;
  }
  final titleLower = entry.title?.trim().toLowerCase() ?? '';
  return RegExp(
          r'^(edit|write|update|create|modify|delete|patch|replace|apply|move|rename)\b')
      .hasMatch(titleLower);
}

/// Extracts distinct normalized file paths targeted by an edit tool call.
Set<String> extractEditedFilePaths(TimelineEntry entry) {
  final paths = <String>{};
  for (final d in entry.diffs) {
    final norm = normalizeToolFilePath(d.path);
    if (norm.isNotEmpty) paths.add(norm);
  }
  if (paths.isNotEmpty) return paths;
  for (final loc in entry.locations) {
    final norm = normalizeToolFilePath(loc);
    if (norm.isNotEmpty) paths.add(norm);
  }
  if (paths.isNotEmpty) return paths;
  final fromInput = _readRawInputString(
    entry.rawInput,
    const [
      'filePath',
      'file_path',
      'path',
      'target_file',
      'TargetFile',
      'AbsolutePath',
    ],
  );
  if (fromInput != null) {
    final norm = normalizeToolFilePath(fromInput);
    if (norm.isNotEmpty) paths.add(norm);
  }
  if (paths.isNotEmpty) return paths;
  final rawTitle = entry.title?.trim() ?? '';
  final m = RegExp(
    r'^(?:edit|write|update|create|modify|delete|patch|replace|apply|move|rename)\s*:?\s+(.+)$',
    caseSensitive: false,
  ).firstMatch(rawTitle);
  if (m != null) {
    var rawCandidate = (m.group(1) ?? '').trim();
    rawCandidate =
        rawCandidate.replaceAll(RegExp(r'^[`"\x27]+|[`"\x27]+$'), '').trim();
    final candidate = normalizeToolFilePath(rawCandidate);
    final tok = _normalizeToken(candidate);
    final looksLikePath = !candidate.contains(' ') ||
        candidate.contains('/') ||
        RegExp(r'\.[a-zA-Z0-9]{1,10}$').hasMatch(candidate);
    if (candidate.isNotEmpty &&
        tok != 'edit' &&
        tok != 'write' &&
        tok != 'file' &&
        looksLikePath) {
      paths.add(candidate);
    }
  }
  return paths;
}

/// Classifies a tool call into a fine-grained semantic bucket for icons and
/// cross-category summary counting (independent of completion/failure status).
ToolActionBucket classifyToolActionBucket(TimelineEntry entry) {
  if (_isTodoTool(entry)) return ToolActionBucket.todo;
  if (isFileEditTool(entry)) return ToolActionBucket.fileEdit;

  final kind = entry.toolKind?.trim().toLowerCase() ?? '';
  final nameTok = _normalizeToken(entry.toolName ?? '');
  final titleLower = entry.title?.trim().toLowerCase() ?? '';
  final titleTok = _normalizeToken(titleLower);

  if (kind == 'web_search' ||
      nameTok == 'websearch' ||
      titleTok.startsWith('websearch')) {
    return ToolActionBucket.webSearch;
  }
  if (kind == 'fetch' ||
      nameTok == 'webfetch' ||
      nameTok.contains('fetch') ||
      RegExp(r'^(fetch|webfetch|web_fetch|curl|http)\b').hasMatch(titleLower)) {
    return ToolActionBucket.webFetch;
  }
  if (kind == 'search' ||
      kind == 'grep' ||
      kind == 'glob' ||
      nameTok == 'grep' ||
      nameTok == 'glob' ||
      nameTok.contains('search') ||
      RegExp(r'^(search|grep|find|glob|rg)\b').hasMatch(titleLower)) {
    return ToolActionBucket.codeSearch;
  }
  if (kind == 'read' ||
      kind == 'list' ||
      nameTok == 'read' ||
      nameTok == 'readfile' ||
      nameTok == 'viewfile' ||
      nameTok == 'listdir' ||
      RegExp(r'^(read|view|list|inspect|stat|ls|cat|open)\b')
          .hasMatch(titleLower)) {
    return ToolActionBucket.fileRead;
  }
  if (kind == 'execute' ||
      kind == 'command' ||
      kind == 'shell' ||
      kind == 'terminal' ||
      kind == 'bash' ||
      nameTok == 'bash' ||
      nameTok == 'shell' ||
      nameTok == 'terminal' ||
      nameTok == 'runcommand' ||
      RegExp(r'^(run|exec|execute|bash|shell|terminal|command|npm|node|dart|flutter|git|python|pytest|cargo|go)\b')
          .hasMatch(titleLower)) {
    return ToolActionBucket.terminal;
  }
  return ToolActionBucket.other;
}

/// Infers a coarse category (explore, edit, terminal) from bucket semantics.
ToolGroupKind? inferToolCategory(TimelineEntry entry) {
  if (entry.kind != TimelineEntryKind.toolCall) return null;
  if (isSubagentEntry(entry)) return null;

  final bucket = classifyToolActionBucket(entry);
  return switch (bucket) {
    ToolActionBucket.webFetch ||
    ToolActionBucket.webSearch ||
    ToolActionBucket.fileRead ||
    ToolActionBucket.codeSearch =>
      ToolGroupKind.explore,
    ToolActionBucket.fileEdit => ToolGroupKind.edit,
    ToolActionBucket.terminal => ToolGroupKind.terminal,
    ToolActionBucket.todo || ToolActionBucket.other => null,
  };
}

/// Whether [entry] is eligible to merge into a contiguous tool-activity row.
/// Subagents ALWAYS remain standalone. File edits merge into contiguous runs;
/// failed/denied tools merge when [groupFailedTools] is `true` (default) and
/// stay standalone when the user disables failure grouping in Settings.
bool isToolCollapsibleIntoGroup(
  TimelineEntry entry, {
  bool groupFailedTools = true,
}) {
  if (entry.kind != TimelineEntryKind.toolCall) return false;
  if (isSubagentEntry(entry)) return false;
  if (!groupFailedTools && isToolFailedOrDenied(entry.status)) return false;
  return true;
}

/// Classifies eligible tool calls for consecutive grouping.
ToolGroupKind? classifyToolForGrouping(
  TimelineEntry entry, {
  bool groupFailedTools = true,
}) {
  if (!isToolCollapsibleIntoGroup(entry, groupFailedTools: groupFailedTools)) {
    return null;
  }
  return inferToolCategory(entry) ?? ToolGroupKind.activity;
}

/// Stable per-entry state key that remains unique even if the same `toolCallId`
/// is reused across different segments in the same thread.
String timelineEntryStateKey(TimelineEntry entry) => '${entry.id}@${entry.seq}';

/// Finds the display-item index containing [entryIndex], or `-1` if absent.
int displayItemIndexForEntry(
    List<ConversationDisplayItem> items, int entryIndex) {
  if (entryIndex < 0) return -1;
  for (var i = 0; i < items.length; i++) {
    final item = items[i];
    switch (item) {
      case SegmentDividerDisplayItem(item: final indexed):
        if (indexed.index == entryIndex) return i;
      case InteractionReceiptDisplayItem(item: final indexed):
        if (indexed.index == entryIndex) return i;
      case UserMessageDisplayItem(item: final indexed):
        if (indexed.index == entryIndex) return i;
      case ActivityCardDisplayItem(item: final indexed):
        if (indexed.index == entryIndex) return i;
      case CollapsedUpdatesDisplayItem(:final entries):
        if (entries.any((e) => e.index == entryIndex)) return i;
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
  const ToolGroupWorkUnit({
    required this.kind,
    required this.bucketCounts,
    required this.items,
    this.editedFileCount = 0,
    this.failedCount = 0,
  });

  final ToolGroupKind kind;
  final Map<ToolActionBucket, int> bucketCounts;
  final List<IndexedTimelineEntry> items;
  final int editedFileCount;
  final int failedCount;

  /// Stable key anchored to the first entry in the run so growing from a
  /// single-category run into a mixed run during streaming never resets expansion state.
  String get groupKey => 'run_${items.first.entry.id}@${items.first.entry.seq}';
}

/// Per-file aggregated diff group rendered inside a collapsed turn's file-change summary.
@immutable
class MergedFileChangeGroup {
  const MergedFileChangeGroup({
    required this.normalizedPath,
    required this.displayPath,
    required this.diffs,
    required this.entries,
    required this.hasFailure,
    required this.isRunning,
  });

  final String normalizedPath;
  final String displayPath;
  final List<DiffContent> diffs;
  final List<IndexedTimelineEntry> entries;
  final bool hasFailure;
  final bool isRunning;

  int get editCount => entries.length;

  String get fileName {
    final slash = normalizedPath.lastIndexOf('/');
    return (slash < 0 || slash == normalizedPath.length - 1)
        ? normalizedPath
        : normalizedPath.substring(slash + 1);
  }
}

/// Aggregates diff-bearing tool entries by normalized file path (preserving
/// first-seen order) for collapsed-turn change summaries.
List<MergedFileChangeGroup> buildMergedFileChangeGroups(
  List<IndexedTimelineEntry> items, {
  required bool turnRunning,
}) {
  final byPath = <String,
      ({
        String displayPath,
        List<DiffContent> diffs,
        List<IndexedTimelineEntry> entries,
        Set<int> seenEntryIndices,
        bool hasFailure,
        bool isRunning,
      })>{};

  for (final item in items) {
    final entry = item.entry;
    final entryFailed = isToolFailedOrDenied(entry.status);
    final entryRunning =
        isToolRunningStatus(entry.status, turnRunning: turnRunning);
    for (final diff in entry.diffs) {
      final norm = normalizeToolFilePath(diff.path);
      final key = norm.isNotEmpty
          ? norm
          : normalizeToolFilePath(entry.title ?? entry.id);
      if (key.isEmpty) continue;
      final existing = byPath[key];
      if (existing == null) {
        byPath[key] = (
          displayPath: norm.isNotEmpty ? norm : key,
          diffs: <DiffContent>[diff],
          entries: <IndexedTimelineEntry>[item],
          seenEntryIndices: <int>{item.index},
          hasFailure: entryFailed,
          isRunning: entryRunning,
        );
      } else {
        existing.diffs.add(diff);
        if (existing.seenEntryIndices.add(item.index)) {
          existing.entries.add(item);
        }
        if (entryFailed || entryRunning) {
          byPath[key] = (
            displayPath: existing.displayPath,
            diffs: existing.diffs,
            entries: existing.entries,
            seenEntryIndices: existing.seenEntryIndices,
            hasFailure: existing.hasFailure || entryFailed,
            isRunning: existing.isRunning || entryRunning,
          );
        }
      }
    }
  }

  return List<MergedFileChangeGroup>.unmodifiable([
    for (final kv in byPath.entries)
      MergedFileChangeGroup(
        normalizedPath: kv.key,
        displayPath: kv.value.displayPath,
        diffs: List<DiffContent>.unmodifiable(kv.value.diffs),
        entries: List<IndexedTimelineEntry>.unmodifiable(kv.value.entries),
        hasFailure: kv.value.hasFailure,
        isRunning: kv.value.isRunning,
      ),
  ]);
}

ToolGroupKind _resolveGroupKind(Map<ToolActionBucket, int> counts) {
  final nonZero = counts.entries
      .where((e) => e.value > 0)
      .map((e) => e.key)
      .toList(growable: false);
  if (nonZero.length == 1 && nonZero.first == ToolActionBucket.terminal) {
    return ToolGroupKind.terminal;
  }
  if (nonZero.length == 1 && nonZero.first == ToolActionBucket.fileEdit) {
    return ToolGroupKind.edit;
  }
  final allExplore = nonZero.isNotEmpty &&
      nonZero.every(
        (b) =>
            b == ToolActionBucket.webFetch ||
            b == ToolActionBucket.webSearch ||
            b == ToolActionBucket.fileRead ||
            b == ToolActionBucket.codeSearch,
      );
  if (allExplore) return ToolGroupKind.explore;
  return ToolGroupKind.activity;
}

/// Groups contiguous runs of >= 2 tool calls across categories (web fetch,
/// file read, search, file edits, shell commands, todo updates, helper tools)
/// into one compact summary row. Subagents always stay standalone; failed tools
/// merge by default unless [groupFailedTools] is `false`.
List<TurnWorkUnit> buildTurnWorkUnits(
  List<IndexedTimelineEntry> entries, {
  bool groupTools = true,
  bool groupFailedTools = true,
}) {
  if (!groupTools) {
    return List<TurnWorkUnit>.unmodifiable(entries.map(EntryWorkUnit.new));
  }
  final units = <TurnWorkUnit>[];
  var i = 0;
  while (i < entries.length) {
    if (!isToolCollapsibleIntoGroup(entries[i].entry,
        groupFailedTools: groupFailedTools)) {
      units.add(EntryWorkUnit(entries[i]));
      i += 1;
      continue;
    }
    var j = i + 1;
    while (j < entries.length &&
        isToolCollapsibleIntoGroup(entries[j].entry,
            groupFailedTools: groupFailedTools)) {
      j += 1;
    }
    if (j - i >= 2) {
      final slice =
          List<IndexedTimelineEntry>.unmodifiable(entries.sublist(i, j));
      final counts = <ToolActionBucket, int>{};
      final editedPaths = <String>{};
      var failedCount = 0;
      for (final it in slice) {
        final bucket = classifyToolActionBucket(it.entry);
        counts[bucket] = (counts[bucket] ?? 0) + 1;
        if (bucket == ToolActionBucket.fileEdit) {
          editedPaths.addAll(extractEditedFilePaths(it.entry));
        }
        if (isToolFailedOrDenied(it.entry.status)) {
          failedCount += 1;
        }
      }
      units.add(
        ToolGroupWorkUnit(
          kind: _resolveGroupKind(counts),
          bucketCounts: Map<ToolActionBucket, int>.unmodifiable(counts),
          items: slice,
          editedFileCount: editedPaths.length,
          failedCount: failedCount,
        ),
      );
    } else {
      units.add(EntryWorkUnit(entries[i]));
    }
    i = j;
  }
  return List.unmodifiable(units);
}

/// Formats a compact 1-line categorized summary for a merged tool-activity group
/// (e.g. `查阅 6 网页 · 2 文件 · 编辑 3 处 · 运行 14 命令`).
String formatToolGroupSummary(
  Map<ToolActionBucket, int> counts,
  KiteonStrings s, {
  int editedFileCount = 0,
}) {
  const order = [
    ToolActionBucket.webFetch,
    ToolActionBucket.webSearch,
    ToolActionBucket.fileRead,
    ToolActionBucket.codeSearch,
    ToolActionBucket.fileEdit,
    ToolActionBucket.terminal,
    ToolActionBucket.todo,
    ToolActionBucket.other,
  ];
  final active = [
    for (final b in order)
      if ((counts[b] ?? 0) > 0) (bucket: b, count: counts[b]!),
  ];
  if (active.isEmpty) return s.toolFallback;

  if (active.length == 1) {
    final only = active.single;
    return switch (only.bucket) {
      ToolActionBucket.webFetch => s.toolBucketSingleWebFetch(only.count),
      ToolActionBucket.webSearch => s.toolBucketSingleWebSearch(only.count),
      ToolActionBucket.fileRead => s.toolBucketSingleFileRead(only.count),
      ToolActionBucket.codeSearch => s.toolBucketSingleCodeSearch(only.count),
      ToolActionBucket.fileEdit =>
        s.toolBucketSingleFileEdit(only.count, editedFileCount),
      ToolActionBucket.terminal => s.toolBucketSingleTerminal(only.count),
      ToolActionBucket.todo => s.toolBucketSingleTodo(only.count),
      ToolActionBucket.other => s.toolBucketSingleOther(only.count),
    };
  }

  final parts = <String>[];
  var sawBrowseVerb = false;
  for (final item in active) {
    switch (item.bucket) {
      case ToolActionBucket.webFetch:
        parts.add(s.toolBucketCompactWebFetch(item.count));
        sawBrowseVerb = true;
      case ToolActionBucket.webSearch:
        parts.add(s.toolBucketCompactWebSearch(item.count));
      case ToolActionBucket.fileRead:
        parts.add(s.toolBucketCompactFileRead(item.count,
            afterBrowse: sawBrowseVerb));
        sawBrowseVerb = true;
      case ToolActionBucket.codeSearch:
        parts.add(s.toolBucketCompactCodeSearch(item.count));
      case ToolActionBucket.fileEdit:
        parts.add(s.toolBucketCompactFileEdit(item.count));
      case ToolActionBucket.terminal:
        parts.add(s.toolBucketCompactTerminal(item.count));
      case ToolActionBucket.todo:
        parts.add(s.toolBucketCompactTodo(item.count));
      case ToolActionBucket.other:
        parts.add(s.toolBucketCompactOther(item.count));
    }
  }
  return parts.join(' · ');
}

String _shortenUrlDisplay(String raw) {
  var s = raw.trim();
  s = s.replaceFirst(RegExp(r'^https?://', caseSensitive: false), '');
  if (s.endsWith('/')) s = s.substring(0, s.length - 1);
  return s.length > 64 ? '${s.substring(0, 61)}…' : s;
}

String? _readRawInputString(Map<String, Object?>? input, List<String> keys) {
  if (input == null) return null;
  for (final k in keys) {
    final v = input[k];
    if (v is String && v.trim().isNotEmpty) return v.trim();
  }
  return null;
}

/// Cleans noisy or redundant raw tool labels (`Fetch WebFetch`, `Edit TodoWrite`,
/// `Shell: Bash`, `TaskOutput`) into concise bilingual labels enriched with real
/// arguments when available.
String formatCleanToolTitle(TimelineEntry entry, KiteonStrings s) {
  final raw = entry.title?.trim() ?? '';
  final tok = _normalizeToken(raw);
  final nameTok = _normalizeToken(entry.toolName ?? '');

  if (_isTodoTool(entry)) {
    final todos = entry.rawInput?['todos'];
    if (todos is List && todos.isNotEmpty) {
      return s.toolLabelTodoUpdateCount(todos.length);
    }
    return s.toolLabelTodoUpdate;
  }

  if (nameTok == 'taskoutput' || tok == 'taskoutput') {
    final desc = _readRawInputString(
        entry.rawInput, const ['description', 'task_id', 'taskId']);
    if (desc != null) return '${s.toolLabelTaskOutput} · $desc';
    return s.toolLabelTaskOutput;
  }

  final bucket = classifyToolActionBucket(entry);
  if (bucket == ToolActionBucket.webFetch) {
    final url =
        _readRawInputString(entry.rawInput, const ['url', 'uri', 'href']);
    if (url != null && _normalizeToken(url) != 'webfetch') {
      return '${s.toolLabelWebFetch} · ${_shortenUrlDisplay(url)}';
    }
    if (tok == 'webfetch' ||
        tok == 'fetchwebfetch' ||
        tok == 'fetch' ||
        raw.isEmpty) {
      return s.toolLabelWebFetch;
    }
    final stripped = raw
        .replaceFirst(
            RegExp(r'^(fetch|webfetch|web_fetch)\s*:?\s*',
                caseSensitive: false),
            '')
        .trim();
    if (stripped.isNotEmpty && _normalizeToken(stripped) != 'webfetch') {
      return '${s.toolLabelWebFetch} · ${_shortenUrlDisplay(stripped)}';
    }
    return s.toolLabelWebFetch;
  }

  if (bucket == ToolActionBucket.webSearch) {
    final q = _readRawInputString(entry.rawInput, const ['query', 'q']);
    if (q != null) return '${s.toolLabelWebSearch} · $q';
    if (tok == 'websearch' || tok == 'searchwebsearch' || raw.isEmpty) {
      return s.toolLabelWebSearch;
    }
  }

  if (bucket == ToolActionBucket.terminal) {
    final cmd = _readRawInputString(entry.rawInput, const ['command', 'cmd']);
    if (cmd != null &&
        _normalizeToken(cmd) != 'bash' &&
        _normalizeToken(cmd) != 'shell') {
      final oneLine = cmd.replaceAll(RegExp(r'\s+'), ' ');
      return oneLine.length > 80 ? '${oneLine.substring(0, 77)}…' : oneLine;
    }
    if (tok == 'bash' ||
        tok == 'shell' ||
        tok == 'shellbash' ||
        tok == 'terminal' ||
        raw.isEmpty) {
      return s.toolLabelShell;
    }
  }

  if (raw.isEmpty) return s.toolFallback;
  return raw;
}

/// Computes the concise role badge + task headline for a [SubagentRow].
({String badge, String headline}) formatSubagentHeader(
    TimelineEntry entry, KiteonStrings s) {
  final sub = entry.subagent;
  final rawType = sub?.agentType?.trim();
  final subTitle = sub?.title?.trim();
  final subDesc = sub?.description?.trim();
  final entryTitle = entry.title?.trim();

  var badge = s.subagentBadge;
  if (rawType != null && rawType.isNotEmpty && rawType.length <= 28) {
    badge = rawType;
  } else if (subTitle != null &&
      subTitle.isNotEmpty &&
      subTitle.length <= 24 &&
      subDesc != null &&
      subDesc.isNotEmpty &&
      subTitle.toLowerCase() != subDesc.toLowerCase()) {
    badge = subTitle;
  }

  String? candidate = subDesc;
  if (candidate == null || candidate.isEmpty) {
    if (subTitle != null && subTitle.isNotEmpty && subTitle != badge) {
      candidate = subTitle;
    }
  }
  if (candidate == null || candidate.isEmpty) {
    if (entryTitle != null && entryTitle.isNotEmpty) {
      var cleaned = entryTitle;
      if (cleaned.toLowerCase().startsWith('subagent:')) {
        cleaned = cleaned.substring('subagent:'.length).trim();
      }
      if (badge != s.subagentBadge &&
          cleaned.toLowerCase().startsWith('${badge.toLowerCase()}:')) {
        cleaned = cleaned.substring(badge.length + 1).trim();
      }
      final cleanTok = _normalizeToken(cleaned);
      if (cleaned.isNotEmpty &&
          cleanTok != 'agent' &&
          cleanTok != 'task' &&
          cleanTok != 'subagent' &&
          cleanTok != 'invokesubagent' &&
          cleanTok != 'createagent' &&
          cleanTok != 'spawnagent' &&
          cleanTok != 'dispatchagent' &&
          cleanTok != 'swarm') {
        candidate = cleaned;
      }
    }
  }
  if (candidate == null || candidate.isEmpty) {
    final prompt = sub?.prompt?.trim() ?? '';
    if (prompt.isNotEmpty) {
      final firstLine = prompt
          .split('\n')
          .map((l) => l.trim())
          .firstWhere((l) => l.isNotEmpty, orElse: () => '');
      if (firstLine.isNotEmpty) {
        candidate = firstLine.length > 88
            ? '${firstLine.substring(0, 85)}…'
            : firstLine;
      }
    }
  }

  return (
    badge: badge,
    headline: (candidate != null && candidate.isNotEmpty)
        ? candidate
        : s.subagentBadge
  );
}

/// Categorizes a subagent's own tool steps into a single concise summary line
/// reusing the exact same cross-category formatter as the parent timeline.
String? summarizeSubagentToolSteps(
    List<SubagentStepEntry> steps, KiteonStrings s) {
  final counts = <ToolActionBucket, int>{};
  final editedPaths = <String>{};
  var toolTotal = 0;
  for (final st in steps) {
    if (st.kind != 'tool') continue;
    toolTotal += 1;
    final synthetic = TimelineEntry(
      id: st.id,
      seq: 0,
      kind: TimelineEntryKind.toolCall,
      title: st.title,
      toolKind: st.toolKind,
      status: st.status,
    );
    final bucket = classifyToolActionBucket(synthetic);
    counts[bucket] = (counts[bucket] ?? 0) + 1;
    if (bucket == ToolActionBucket.fileEdit) {
      editedPaths.addAll(extractEditedFilePaths(synthetic));
    }
  }
  if (toolTotal == 0) return null;
  return formatToolGroupSummary(counts, s, editedFileCount: editedPaths.length);
}

/// Returns the best single-line live activity preview for a subagent row.
String? extractSubagentLivePreview(TimelineEntry entry, KiteonStrings s) {
  final sub = entry.subagent;
  if (sub == null) return null;
  // Prefer an actively running step if present
  for (var i = sub.steps.length - 1; i >= 0; i--) {
    final st = sub.steps[i];
    if (st.kind == 'tool' && st.title != null && st.title!.trim().isNotEmpty) {
      final status = st.status?.toLowerCase() ?? '';
      if (status == 'in_progress' ||
          status == 'running' ||
          status == 'pending') {
        return st.title!.trim();
      }
    }
  }
  if (sub.currentActivity != null && sub.currentActivity!.trim().isNotEmpty) {
    return sub.currentActivity!.trim();
  }
  if (sub.subtitle != null && sub.subtitle!.trim().isNotEmpty) {
    return sub.subtitle!.trim();
  }
  final summarized = summarizeSubagentToolSteps(sub.steps, s);
  if (summarized != null) return summarized;
  if (sub.steps.isNotEmpty) {
    final last = sub.steps.last;
    final raw = (last.title ?? last.text ?? '').trim();
    if (raw.isNotEmpty) {
      return raw
          .split('\n')
          .firstWhere((l) => l.trim().isNotEmpty, orElse: () => '')
          .trim();
    }
  }
  return null;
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

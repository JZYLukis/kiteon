import 'package:flutter/foundation.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';

enum TaskHomeMode { recent, workspaces }

enum TaskHomeItemKind { section, group, thread, more }

/// Calendar time buckets used in the `Recent` Task Home view.
/// Order: `today` -> `yesterday` -> `thisWeek` (ISO Mon..Sun) -> `earlier`.
enum TaskHomeTimeBucket { today, yesterday, thisWeek, earlier }

const String kTaskHomeRecentGroupPrefix = 'recent:';
const String kTaskHomeWorkspaceGroupPrefix = 'ws:';

String recentBucketGroupKey(TaskHomeTimeBucket bucket) => switch (bucket) {
      TaskHomeTimeBucket.today => '${kTaskHomeRecentGroupPrefix}today',
      TaskHomeTimeBucket.yesterday => '${kTaskHomeRecentGroupPrefix}yesterday',
      TaskHomeTimeBucket.thisWeek => '${kTaskHomeRecentGroupPrefix}this_week',
      TaskHomeTimeBucket.earlier => '${kTaskHomeRecentGroupPrefix}earlier',
    };

String workspaceGroupKeyForNormalized(String normalizedKey) =>
    '$kTaskHomeWorkspaceGroupPrefix$normalizedKey';

/// Default progressive-disclosure row cap for a Task Home group.
/// Returns `-1` to display all items (`today` and `yesterday`), `5` for
/// `thisWeek` / `earlier`, and [defaultPerWorkspace] (`3`) for workspace groups.
int taskHomeGroupDefaultVisible(String groupKey, {int defaultPerWorkspace = 3}) {
  if (groupKey == '${kTaskHomeRecentGroupPrefix}today' ||
      groupKey == '${kTaskHomeRecentGroupPrefix}yesterday') {
    return -1;
  }
  if (groupKey.startsWith(kTaskHomeRecentGroupPrefix)) {
    return 5;
  }
  return defaultPerWorkspace;
}

/// Classifies a Unix millisecond timestamp into one of the four calendar time
/// buckets (`today`, `yesterday`, `thisWeek` [same ISO week Monday..Sunday],
/// or `earlier`) using DST-safe calendar-day arithmetic in local time.
TaskHomeTimeBucket taskHomeTimeBucket(int updatedAtMs, {DateTime? now}) {
  if (updatedAtMs <= 0) return TaskHomeTimeBucket.earlier;
  final ref = (now ?? DateTime.now()).toLocal();
  final dt = DateTime.fromMillisecondsSinceEpoch(updatedAtMs).toLocal();
  final todayUtc = DateTime.utc(ref.year, ref.month, ref.day);
  final dayUtc = DateTime.utc(dt.year, dt.month, dt.day);
  final diff = todayUtc.difference(dayUtc).inDays;
  if (diff <= 0) return TaskHomeTimeBucket.today;
  if (diff == 1) return TaskHomeTimeBucket.yesterday;
  final startOfThisWeekUtc = todayUtc.subtract(Duration(days: ref.weekday - 1));
  if (!dayUtc.isBefore(startOfThisWeekUtc)) return TaskHomeTimeBucket.thisWeek;
  return TaskHomeTimeBucket.earlier;
}

/// Splits a task search query into deduplicated lowercase terms (whitespace AND).
List<String> taskQueryTerms(String query) {
  final trimmed = query.trim().toLowerCase();
  if (trimmed.isEmpty) return const [];
  final parts = trimmed.split(RegExp(r'\s+')).where((t) => t.isNotEmpty).toList();
  return parts;
}

/// Returns `true` when [haystack] contains every term in [terms] (case-insensitive).
bool taskTextMatchesAllTerms(String haystack, List<String> terms) {
  if (terms.isEmpty) return true;
  final lower = haystack.toLowerCase();
  for (final t in terms) {
    if (!lower.contains(t)) return false;
  }
  return true;
}

@immutable
class TaskHomeItem {
  const TaskHomeItem._({
    required this.kind,
    required this.key,
    required this.title,
    this.subtitle,
    this.count = 0,
    this.running = 0,
    this.waiting = 0,
    this.collapsed = false,
    this.isRecentBucket = false,
    this.groupKey,
    this.workspaceKey,
    this.thread,
  });

  final TaskHomeItemKind kind;
  final String key;
  final String title;
  final String? subtitle;
  final int count;
  final int running;
  final int waiting;
  final bool collapsed;
  final bool isRecentBucket;
  final String? groupKey;
  final String? workspaceKey;
  final ThreadSummary? thread;

  factory TaskHomeItem.section(String key, String title, int count) => TaskHomeItem._(
        kind: TaskHomeItemKind.section,
        key: 'section:$key',
        title: title,
        count: count,
      );

  factory TaskHomeItem.timeBucketGroup({
    required String groupKey,
    required String title,
    required int count,
    required int running,
    required int waiting,
    required bool collapsed,
  }) =>
      TaskHomeItem._(
        kind: TaskHomeItemKind.group,
        key: 'group:$groupKey',
        title: title,
        count: count,
        running: running,
        waiting: waiting,
        collapsed: collapsed,
        isRecentBucket: true,
        groupKey: groupKey,
      );

  factory TaskHomeItem.workspaceGroup({
    required String workspaceKey,
    required String title,
    required String fullPath,
    required int count,
    required int running,
    required int waiting,
    required bool collapsed,
  }) =>
      TaskHomeItem._(
        kind: TaskHomeItemKind.group,
        key: 'ws:$workspaceKey',
        title: title,
        subtitle: fullPath,
        count: count,
        running: running,
        waiting: waiting,
        collapsed: collapsed,
        isRecentBucket: false,
        groupKey: workspaceGroupKeyForNormalized(workspaceKey),
        workspaceKey: workspaceKey,
      );

  factory TaskHomeItem.thread(ThreadSummary thread) => TaskHomeItem._(
        kind: TaskHomeItemKind.thread,
        key: 'thread:${thread.threadId}',
        title: thread.title,
        subtitle: thread.cwd,
        thread: thread,
      );

  factory TaskHomeItem.more({
    required String groupKey,
    required int remaining,
    String? workspaceKey,
  }) =>
      TaskHomeItem._(
        kind: TaskHomeItemKind.more,
        key: workspaceKey != null ? 'more:$workspaceKey' : 'more:$groupKey',
        title: 'more',
        count: remaining,
        groupKey: groupKey,
        workspaceKey: workspaceKey,
      );
}

final RegExp _multiSlash = RegExp(r'/+');
final RegExp _winDrivePrefix = RegExp(r'^[A-Za-z]:/');

/// Normalizes a workspace path (`cwd`) into a canonical grouping key across
/// Windows backslashes, redundant internal slashes, trailing separators, and
/// case-insensitive Windows drive/UNC paths while preserving POSIX case.
String normalizeWorkspaceKey(String cwd) {
  var normalized = cwd.trim().replaceAll('\\', '/');
  if (normalized.isEmpty) return '';

  final isUnc = normalized.startsWith('//');
  if (isUnc) {
    final rest = normalized.substring(2).replaceAll(_multiSlash, '/');
    normalized = '//$rest';
  } else {
    normalized = normalized.replaceAll(_multiSlash, '/');
  }

  while (normalized.length > 1 && normalized.endsWith('/')) {
    if (normalized.length == 3 && normalized[1] == ':') break;
    if (isUnc && normalized == '//') break;
    normalized = normalized.substring(0, normalized.length - 1);
  }

  if (_winDrivePrefix.hasMatch(normalized)) {
    return normalized[0].toUpperCase() + normalized.substring(1).toLowerCase();
  }
  if (isUnc) {
    return normalized.toLowerCase();
  }
  return normalized;
}

/// Extracts a concise human-readable directory label for a workspace path,
/// preserving original display casing.
String workspaceLabelForCwd(String cwd, {String fallback = 'Other Workspace'}) {
  var display = cwd.trim().replaceAll('\\', '/');
  if (display.isEmpty) return fallback;
  final isUnc = display.startsWith('//');
  display = isUnc ? '//${display.substring(2).replaceAll(_multiSlash, '/')}' : display.replaceAll(_multiSlash, '/');
  if (isUnc && display == '//') return fallback;
  while (display.length > 1 && display.endsWith('/')) {
    if (display.length == 3 && display[1] == ':') break;
    if (isUnc && display == '//') return fallback;
    display = display.substring(0, display.length - 1);
  }
  if (display == '/' || (display.length == 3 && display[1] == ':' && display[2] == '/')) {
    return display;
  }
  final slash = display.lastIndexOf('/');
  if (slash < 0 || slash == display.length - 1) return display;
  final tail = display.substring(slash + 1);
  return tail.isNotEmpty ? tail : fallback;
}

/// Returns a non-empty display title for [thread], falling back to workspace label.
String threadDisplayTitle(ThreadSummary thread, {String fallback = 'Other Workspace'}) {
  final trimmed = thread.title.trim();
  if (trimmed.isNotEmpty) return trimmed;
  return workspaceLabelForCwd(thread.cwd, fallback: fallback);
}

/// Formats a Unix millisecond timestamp into a concise bilingual relative label
/// (`Just now`, `3m ago`, `2h ago`, `Yesterday`, `4d ago`, or `MM-dd`).
String formatRelativeTime(
  int timestampMs,
  KiteonStrings s, {
  DateTime? now,
}) {
  if (timestampMs <= 0) return '';
  final ref = (now ?? DateTime.now()).toLocal();
  final dt = DateTime.fromMillisecondsSinceEpoch(timestampMs).toLocal();
  final diff = ref.difference(dt);
  if (diff.inSeconds < 60) return s.relativeJustNow;
  if (diff.inMinutes < 60) return s.relativeMinutesAgo(diff.inMinutes);
  if (diff.inHours < 24 && ref.day == dt.day && ref.month == dt.month && ref.year == dt.year) {
    return s.relativeHoursAgo(diff.inHours);
  }
  final refDay = DateTime.utc(ref.year, ref.month, ref.day);
  final dtDay = DateTime.utc(dt.year, dt.month, dt.day);
  final dayDiff = refDay.difference(dtDay).inDays;
  if (dayDiff <= 0) return s.relativeHoursAgo(diff.inHours < 1 ? 1 : diff.inHours);
  if (dayDiff == 1) return s.relativeYesterday;
  if (dayDiff < 7) return s.relativeDaysAgo(dayDiff);
  final mm = dt.month.toString().padLeft(2, '0');
  final dd = dt.day.toString().padLeft(2, '0');
  return '$mm-$dd';
}

bool _isActiveThread(ThreadSummary t) => t.status == 'running' || t.status == 'waiting_permission';

int _compareThreadsActiveRecent(ThreadSummary a, ThreadSummary b) {
  final actA = _isActiveThread(a);
  final actB = _isActiveThread(b);
  if (actA != actB) return actA ? -1 : 1;
  final byTime = b.updatedAt.compareTo(a.updatedAt);
  if (byTime != 0) return byTime;
  return a.threadId.compareTo(b.threadId);
}

int _resolveVisibleCount({
  required String groupKey,
  required int total,
  required Map<String, int> groupVisibleCounts,
  required Set<String> fullyExpandedGroups,
  required bool forceExpand,
  required int defaultPerWorkspace,
}) {
  if (forceExpand || fullyExpandedGroups.contains(groupKey)) return total;
  final def = taskHomeGroupDefaultVisible(groupKey, defaultPerWorkspace: defaultPerWorkspace);
  if (def < 0) return total;
  return (groupVisibleCounts[groupKey] ?? def).clamp(0, total);
}

/// Pure view-model builder for Task Home (`Recent` time buckets vs `Workspaces`).
List<TaskHomeItem> buildTaskHomeItems({
  required List<ThreadSummary> threads,
  required TaskHomeMode mode,
  required String otherWorkspaceLabel,
  String todayLabel = 'Today',
  String yesterdayLabel = 'Yesterday',
  String thisWeekLabel = 'This Week',
  String earlierLabel = 'Earlier',
  Set<String> collapsedGroups = const {},
  Map<String, int> groupVisibleCounts = const {},
  Set<String> fullyExpandedGroups = const {},
  String query = '',
  int defaultPerWorkspace = 3,
  DateTime? now,
}) {
  final terms = taskQueryTerms(query);
  final searching = terms.isNotEmpty;
  final filtered = !searching
      ? List<ThreadSummary>.of(threads)
      : threads
          .where(
            (t) => taskTextMatchesAllTerms(
              '${t.title} ${t.cwd} ${t.activeEngineId}',
              terms,
            ),
          )
          .toList();

  if (filtered.isEmpty) return const [];

  if (mode == TaskHomeMode.recent) {
    final refNow = now ?? DateTime.now();
    final buckets = <TaskHomeTimeBucket, List<ThreadSummary>>{
      for (final b in TaskHomeTimeBucket.values) b: <ThreadSummary>[],
    };
    for (final t in filtered) {
      buckets[taskHomeTimeBucket(t.updatedAt, now: refNow)]!.add(t);
    }

    String labelFor(TaskHomeTimeBucket b) => switch (b) {
          TaskHomeTimeBucket.today => todayLabel,
          TaskHomeTimeBucket.yesterday => yesterdayLabel,
          TaskHomeTimeBucket.thisWeek => thisWeekLabel,
          TaskHomeTimeBucket.earlier => earlierLabel,
        };

    final out = <TaskHomeItem>[];
    for (final b in TaskHomeTimeBucket.values) {
      final group = buckets[b]!;
      if (group.isEmpty) continue;
      group.sort(_compareThreadsActiveRecent);
      final gKey = recentBucketGroupKey(b);
      final isCollapsed = !searching && collapsedGroups.contains(gKey);
      out.add(
        TaskHomeItem.timeBucketGroup(
          groupKey: gKey,
          title: labelFor(b),
          count: group.length,
          running: group.where((t) => t.status == 'running').length,
          waiting: group.where((t) => t.status == 'waiting_permission').length,
          collapsed: isCollapsed,
        ),
      );
      if (!isCollapsed) {
        final visible = _resolveVisibleCount(
          groupKey: gKey,
          total: group.length,
          groupVisibleCounts: groupVisibleCounts,
          fullyExpandedGroups: fullyExpandedGroups,
          forceExpand: searching,
          defaultPerWorkspace: defaultPerWorkspace,
        );
        out.addAll(group.take(visible).map(TaskHomeItem.thread));
        final remaining = group.length - visible;
        if (remaining > 0) {
          out.add(TaskHomeItem.more(groupKey: gKey, remaining: remaining));
        }
      }
    }
    return out;
  }

  final grouped = <String, List<ThreadSummary>>{};
  for (final t in filtered) {
    final wsKey = normalizeWorkspaceKey(t.cwd);
    grouped.putIfAbsent(wsKey, () => <ThreadSummary>[]).add(t);
  }

  for (final items in grouped.values) {
    items.sort(_compareThreadsActiveRecent);
  }

  final sortedKeys = grouped.keys.toList()
    ..sort((a, b) {
      final listA = grouped[a]!;
      final listB = grouped[b]!;
      final activeA = listA.any(_isActiveThread) ? 1 : 0;
      final activeB = listB.any(_isActiveThread) ? 1 : 0;
      if (activeA != activeB) return activeB.compareTo(activeA);
      final byTime = listB.first.updatedAt.compareTo(listA.first.updatedAt);
      if (byTime != 0) return byTime;
      return a.compareTo(b);
    });

  final out = <TaskHomeItem>[];
  for (final wsKey in sortedKeys) {
    final items = grouped[wsKey]!;
    final gKey = workspaceGroupKeyForNormalized(wsKey);
    final running = items.where((t) => t.status == 'running').length;
    final waiting = items.where((t) => t.status == 'waiting_permission').length;
    final isCollapsed = !searching && (collapsedGroups.contains(gKey) || collapsedGroups.contains(wsKey));
    final trimmedPath = items.first.cwd.trim();

    out.add(
      TaskHomeItem.workspaceGroup(
        workspaceKey: wsKey,
        title: workspaceLabelForCwd(items.first.cwd, fallback: otherWorkspaceLabel),
        fullPath: trimmedPath.isNotEmpty ? trimmedPath : otherWorkspaceLabel,
        count: items.length,
        running: running,
        waiting: waiting,
        collapsed: isCollapsed,
      ),
    );

    if (!isCollapsed) {
      final visible = _resolveVisibleCount(
        groupKey: gKey,
        total: items.length,
        groupVisibleCounts: groupVisibleCounts,
        fullyExpandedGroups: {
          ...fullyExpandedGroups,
          if (fullyExpandedGroups.contains(wsKey)) gKey,
        },
        forceExpand: searching,
        defaultPerWorkspace: defaultPerWorkspace,
      );
      out.addAll(items.take(visible).map(TaskHomeItem.thread));
      final remaining = items.length - visible;
      if (remaining > 0) {
        out.add(TaskHomeItem.more(groupKey: gKey, workspaceKey: wsKey, remaining: remaining));
      }
    }
  }
  return out;
}

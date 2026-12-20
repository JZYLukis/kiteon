import 'package:flutter/foundation.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import 'workspace_tree_ordering.dart';

enum TaskHomeMode { recent, workspaces }

enum TaskHomeItemKind {
  section,
  group,
  project,
  assistantsHeader,
  workspace,
  thread,
  more,
}

/// Calendar time buckets used in the `Recent` Task Home view.
/// Order: `today` -> `yesterday` -> `thisWeek` (ISO Mon..Sun) -> `earlier`.
enum TaskHomeTimeBucket { today, yesterday, thisWeek, earlier }

const String kTaskHomeRecentGroupPrefix = 'recent:';
const String kTaskHomeWorkspaceGroupPrefix = 'ws:';
const String kTaskHomeProjectGroupPrefix = 'proj:';

String recentBucketGroupKey(TaskHomeTimeBucket bucket) => switch (bucket) {
      TaskHomeTimeBucket.today => '${kTaskHomeRecentGroupPrefix}today',
      TaskHomeTimeBucket.yesterday => '${kTaskHomeRecentGroupPrefix}yesterday',
      TaskHomeTimeBucket.thisWeek => '${kTaskHomeRecentGroupPrefix}this_week',
      TaskHomeTimeBucket.earlier => '${kTaskHomeRecentGroupPrefix}earlier',
    };

String workspaceGroupKeyForNormalized(String normalizedKey) =>
    '$kTaskHomeWorkspaceGroupPrefix$normalizedKey';

String projectGroupKey(String projectId) => '$kTaskHomeProjectGroupPrefix$projectId';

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

/// Strips redundant `<connectorId>::` namespace prefix from an aggregated
/// engine identifier for crisp user-facing display.
String formatDisplayEngineId(String rawEngineId, {String? connectorId}) {
  if (connectorId != null &&
      connectorId.isNotEmpty &&
      rawEngineId.startsWith('$connectorId::')) {
    return rawEngineId.substring(connectorId.length + 2);
  }
  return rawEngineId;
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
    this.unread = 0,
    this.collapsed = false,
    this.isRecentBucket = false,
    this.groupKey,
    this.workspaceKey,
    this.thread,
    this.project,
    this.workspace,
    this.workspaceThreads = const [],
    this.latestActivityAt = 0,
    this.lineageDepth = 0,
  });

  final TaskHomeItemKind kind;
  final String key;
  final String title;
  final String? subtitle;
  final int count;
  final int running;
  final int waiting;
  final int unread;
  final bool collapsed;
  final bool isRecentBucket;
  final String? groupKey;
  final String? workspaceKey;
  final ThreadSummary? thread;
  final ProjectDescriptor? project;
  final WorkspaceDescriptor? workspace;
  final List<ThreadSummary> workspaceThreads;
  final int latestActivityAt;
  final int lineageDepth;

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
    int unread = 0,
    required bool collapsed,
  }) =>
      TaskHomeItem._(
        kind: TaskHomeItemKind.group,
        key: 'group:$groupKey',
        title: title,
        count: count,
        running: running,
        waiting: waiting,
        unread: unread,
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
    int unread = 0,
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
        unread: unread,
        collapsed: collapsed,
        isRecentBucket: false,
        groupKey: workspaceGroupKeyForNormalized(workspaceKey),
        workspaceKey: workspaceKey,
      );

  factory TaskHomeItem.projectGroup({
    required ProjectDescriptor project,
    required int workspaceCount,
    required int running,
    required int waiting,
    int unread = 0,
    required bool collapsed,
  }) =>
      TaskHomeItem._(
        kind: TaskHomeItemKind.project,
        key: 'proj:${project.projectId}',
        title: project.name,
        subtitle: project.rootPath,
        count: workspaceCount,
        running: running,
        waiting: waiting,
        unread: unread,
        collapsed: collapsed,
        groupKey: projectGroupKey(project.projectId),
        project: project,
      );

  factory TaskHomeItem.assistantsSectionHeader({
    required int count,
    required int running,
    required int waiting,
    required int unread,
    required bool collapsed,
  }) =>
      TaskHomeItem._(
        kind: TaskHomeItemKind.assistantsHeader,
        key: 'section:assistants',
        title: '',
        count: count,
        running: running,
        waiting: waiting,
        unread: unread,
        collapsed: collapsed,
        groupKey: kAssistantsSectionGroupKey,
      );

  factory TaskHomeItem.workspaceCard({
    required WorkspaceDescriptor workspace,
    required List<ThreadSummary> threads,
    required int running,
    required int waiting,
    int unread = 0,
    required int latestActivityAt,
    int lineageDepth = 0,
  }) =>
      TaskHomeItem._(
        kind: TaskHomeItemKind.workspace,
        key: 'workspace:${workspace.workspaceId}',
        title: workspace.title,
        subtitle: workspace.cwd,
        count: threads.length,
        running: running,
        waiting: waiting,
        unread: unread,
        workspace: workspace,
        workspaceThreads: List.unmodifiable(threads),
        latestActivityAt: latestActivityAt,
        lineageDepth: lineageDepth,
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
///
/// When [mode] is [TaskHomeMode.workspaces] and [workspaceHierarchySupported]
/// is `true`, builds a 2-level `Project -> Workspace` hierarchy (including empty
/// projects/workspaces and an optional fallback group for standalone threads).
/// When [workspaceHierarchySupported] is `false`, degrades seamlessly to legacy
/// `cwd` directory grouping.
List<TaskHomeItem> buildTaskHomeItems({
  required List<ThreadSummary> threads,
  required TaskHomeMode mode,
  required String otherWorkspaceLabel,
  String todayLabel = 'Today',
  String yesterdayLabel = 'Yesterday',
  String thisWeekLabel = 'This Week',
  String earlierLabel = 'Earlier',
  bool workspaceHierarchySupported = false,
  List<ProjectDescriptor> projects = const [],
  List<WorkspaceDescriptor> workspaces = const [],
  String otherProjectLabel = 'Other Projects',
  String unassignedWorkspaceLabel = 'Standalone Threads',
  Set<String> collapsedGroups = const {},
  Map<String, int> groupVisibleCounts = const {},
  Set<String> fullyExpandedGroups = const {},
  Set<String> unreadThreadIds = const {},
  String query = '',
  int defaultPerWorkspace = 3,
  Map<String, int> workItemNeedsAttentionByWorkspace = const {},
  DateTime? now,
}) {
  final terms = taskQueryTerms(query);
  final searching = terms.isNotEmpty;

  bool threadMatches(ThreadSummary t) => taskTextMatchesAllTerms(
        '${t.title} ${t.cwd} ${t.activeEngineId} ${t.projectName ?? ''} ${t.workspaceTitle ?? ''} ${t.branch ?? ''}',
        terms,
      );

  if (mode == TaskHomeMode.workspaces && workspaceHierarchySupported) {
    return _buildProjectWorkspaceItems(
      threads: threads,
      projects: projects,
      workspaces: workspaces,
      otherProjectLabel: otherProjectLabel,
      unassignedWorkspaceLabel: unassignedWorkspaceLabel,
      collapsedGroups: collapsedGroups,
      groupVisibleCounts: groupVisibleCounts,
      fullyExpandedGroups: fullyExpandedGroups,
      unreadThreadIds: unreadThreadIds,
      terms: terms,
      searching: searching,
      defaultPerWorkspace: defaultPerWorkspace,
      workItemNeedsAttentionByWorkspace: workItemNeedsAttentionByWorkspace,
      threadMatches: threadMatches,
    );
  }

  final filtered = !searching ? List<ThreadSummary>.of(threads) : threads.where(threadMatches).toList();

  if (filtered.isEmpty) return const [];

  if (mode == TaskHomeMode.recent) {
    final refNow = now ?? DateTime.now();
    final buckets = <TaskHomeTimeBucket, List<ThreadSummary>>{
      for (final b in TaskHomeTimeBucket.values) b: <ThreadSummary>[],
    };
    for (final t in filtered) {
      final isActive =
          t.status == 'waiting_permission' || t.status == 'running';
      final bucket = isActive
          ? TaskHomeTimeBucket.today
          : taskHomeTimeBucket(t.updatedAt, now: refNow);
      buckets[bucket]!.add(t);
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
          unread: group
              .where((t) =>
                  t.status == 'idle' && unreadThreadIds.contains(t.threadId))
              .length,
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
    final unread = items
        .where(
            (t) => t.status == 'idle' && unreadThreadIds.contains(t.threadId))
        .length;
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
        unread: unread,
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

const String _kFallbackProjectId = '__kiteon_other_project__';
const String _kStandaloneGroupKey = '__kiteon_standalone__';
const String kAssistantsSectionGroupKey = 'assistants_section';

List<TaskHomeItem> _buildProjectWorkspaceItems({
  required List<ThreadSummary> threads,
  required List<ProjectDescriptor> projects,
  required List<WorkspaceDescriptor> workspaces,
  required String otherProjectLabel,
  required String unassignedWorkspaceLabel,
  required Set<String> collapsedGroups,
  required Map<String, int> groupVisibleCounts,
  required Set<String> fullyExpandedGroups,
  required Set<String> unreadThreadIds,
  required List<String> terms,
  required bool searching,
  required int defaultPerWorkspace,
  required Map<String, int> workItemNeedsAttentionByWorkspace,
  required bool Function(ThreadSummary) threadMatches,
}) {
  final seenWsIds = <String>{};
  final uniqueWorkspaces = <WorkspaceDescriptor>[];
  for (final ws in workspaces) {
    if (ws.workspaceId.isEmpty || !seenWsIds.add(ws.workspaceId)) continue;
    uniqueWorkspaces.add(ws);
  }
  final wsIds = seenWsIds;
  final threadsByWs = <String, List<ThreadSummary>>{};
  final orphanThreads = <ThreadSummary>[];
  for (final t in threads) {
    final wsId = t.workspaceId?.trim();
    if (wsId != null && wsId.isNotEmpty && wsIds.contains(wsId)) {
      threadsByWs.putIfAbsent(wsId, () => <ThreadSummary>[]).add(t);
    } else {
      orphanThreads.add(t);
    }
  }
  for (final list in threadsByWs.values) {
    list.sort(_compareThreadsActiveRecent);
  }

  final projectMap = <String, ProjectDescriptor>{
    for (final p in projects) p.projectId: p,
  };
  final workspacesByProject = <String, List<WorkspaceDescriptor>>{
    for (final p in projects) p.projectId: <WorkspaceDescriptor>[],
  };

  final assistantWorkspaces = <WorkspaceDescriptor>[];
  final projectWorkspaces = <WorkspaceDescriptor>[];
  for (final ws in uniqueWorkspaces) {
    if (ws.isAssistant) {
      assistantWorkspaces.add(ws);
    } else {
      projectWorkspaces.add(ws);
    }
  }

  for (final ws in projectWorkspaces) {
    final rawPid = ws.projectId?.trim();
    final pid = (rawPid != null && rawPid.isNotEmpty) ? rawPid : _kFallbackProjectId;
    if (!projectMap.containsKey(pid)) {
      final synthName = pid == _kFallbackProjectId
          ? otherProjectLabel
          : ((ws.projectName?.trim().isNotEmpty == true)
              ? ws.projectName!.trim()
              : workspaceLabelForCwd(ws.cwd, fallback: otherProjectLabel));
      projectMap[pid] = ProjectDescriptor(
        projectId: pid,
        name: synthName,
        rootPath: ws.cwd,
        kind: ws.isWorktree ? 'git' : 'directory',
      );
    }
    workspacesByProject.putIfAbsent(pid, () => <WorkspaceDescriptor>[]).add(ws);
  }

  int latestActivityForWorkspace(WorkspaceDescriptor ws) {
    var best = ws.updatedAt ?? ws.createdAt ?? 0;
    final wsThreads = threadsByWs[ws.workspaceId];
    if (wsThreads != null) {
      for (final t in wsThreads) {
        if (t.updatedAt > best) best = t.updatedAt;
      }
    }
    return best;
  }

  bool workspaceMatches(WorkspaceDescriptor ws, ProjectDescriptor proj) {
    if (!searching) return true;
    final wsHaystack =
        '${proj.name} ${proj.rootPath} ${ws.title} ${ws.cwd} ${ws.branch ?? ''} ${ws.projectName ?? ''}';
    if (taskTextMatchesAllTerms(wsHaystack, terms)) return true;
    final wsThreads = threadsByWs[ws.workspaceId];
    if (wsThreads != null) {
      for (final t in wsThreads) {
        if (threadMatches(t)) return true;
      }
    }
    return false;
  }

  final projectBuckets = <({
    ProjectDescriptor project,
    List<WorkspaceDescriptor> matchedWorkspaces,
    int running,
    int waiting,
    int unread,
    int latestAt,
  })>[];

  for (final entry in projectMap.entries) {
    final proj = entry.value;
    final rawList = workspacesByProject[proj.projectId] ?? const <WorkspaceDescriptor>[];
    final matched = rawList.where((w) => workspaceMatches(w, proj)).toList();

    if (searching) {
      final projDirectMatch = taskTextMatchesAllTerms('${proj.name} ${proj.rootPath}', terms);
      if (matched.isEmpty && !projDirectMatch) continue;
    }

    matched.sort((a, b) {
      final pinA = a.pinned ? 1 : 0;
      final pinB = b.pinned ? 1 : 0;
      if (pinA != pinB) return pinB.compareTo(pinA);
      final tabsA = threadsByWs[a.workspaceId] ?? const <ThreadSummary>[];
      final tabsB = threadsByWs[b.workspaceId] ?? const <ThreadSummary>[];
      final waitA = tabsA.any((t) => t.status == 'waiting_permission') ? 1 : 0;
      final waitB = tabsB.any((t) => t.status == 'waiting_permission') ? 1 : 0;
      if (waitA != waitB) return waitB.compareTo(waitA);
      final runA = tabsA.any((t) => t.status == 'running') ? 1 : 0;
      final runB = tabsB.any((t) => t.status == 'running') ? 1 : 0;
      if (runA != runB) return runB.compareTo(runA);
      final actA = latestActivityForWorkspace(a);
      final actB = latestActivityForWorkspace(b);
      if (actA != actB) return actB.compareTo(actA);
      final byTitle = a.title.toLowerCase().compareTo(b.title.toLowerCase());
      if (byTitle != 0) return byTitle;
      return a.workspaceId.compareTo(b.workspaceId);
    });

    var projRunning = 0;
    var projWaiting = 0;
    var projUnread = 0;
    var projLatest = 0;
    for (final ws in matched) {
      final tabs = threadsByWs[ws.workspaceId] ?? const <ThreadSummary>[];
      projRunning += tabs.where((t) => t.status == 'running').length;
      projWaiting += tabs.where((t) => t.status == 'waiting_permission').length;
      projUnread += tabs
          .where((t) =>
              t.status == 'idle' && unreadThreadIds.contains(t.threadId))
          .length;
      final act = latestActivityForWorkspace(ws);
      if (act > projLatest) projLatest = act;
    }

    projectBuckets.add((
      project: proj,
      matchedWorkspaces: matched,
      running: projRunning,
      waiting: projWaiting,
      unread: projUnread,
      latestAt: projLatest,
    ));
  }

  projectBuckets.sort((a, b) {
    final activeA = (a.waiting > 0 || a.running > 0) ? 1 : 0;
    final activeB = (b.waiting > 0 || b.running > 0) ? 1 : 0;
    if (activeA != activeB) return activeB.compareTo(activeA);
    final isFallbackA = a.project.projectId == _kFallbackProjectId ? 1 : 0;
    final isFallbackB = b.project.projectId == _kFallbackProjectId ? 1 : 0;
    if (isFallbackA != isFallbackB) return isFallbackA.compareTo(isFallbackB);
    if (a.latestAt != b.latestAt) return b.latestAt.compareTo(a.latestAt);
    final byName = a.project.name.toLowerCase().compareTo(b.project.name.toLowerCase());
    if (byName != 0) return byName;
    return a.project.projectId.compareTo(b.project.projectId);
  });

  final out = <TaskHomeItem>[];
  if (assistantWorkspaces.isNotEmpty) {
    final matchedAssistants = assistantWorkspaces.where((w) {
      if (!searching) return true;
      if (taskTextMatchesAllTerms('${w.title} ${w.cwd}', terms)) return true;
      return (threadsByWs[w.workspaceId] ?? const []).any(threadMatches);
    }).toList();
    if (matchedAssistants.isNotEmpty) {
      // Stable sort: pin assistants with pending work items to the top.
      final indexed = [
        for (var i = 0; i < matchedAssistants.length; i++)
          (idx: i, ws: matchedAssistants[i]),
      ];
      indexed.sort((a, b) {
        final attA = (workItemNeedsAttentionByWorkspace[a.ws.workspaceId] ?? 0) > 0 ? 1 : 0;
        final attB = (workItemNeedsAttentionByWorkspace[b.ws.workspaceId] ?? 0) > 0 ? 1 : 0;
        if (attA != attB) return attB.compareTo(attA);
        return a.idx.compareTo(b.idx);
      });
      matchedAssistants
        ..clear()
        ..addAll(indexed.map((e) => e.ws));
      var aRun = 0;
      var aWait = 0;
      var aUnread = 0;
      for (final ws in matchedAssistants) {
        final tabs = threadsByWs[ws.workspaceId] ?? const <ThreadSummary>[];
        aRun += tabs.where((t) => t.status == 'running').length;
        aWait += tabs.where((t) => t.status == 'waiting_permission').length;
        aUnread += tabs
            .where((t) =>
                t.status == 'idle' && unreadThreadIds.contains(t.threadId))
            .length;
      }
      final aCollapsed =
          !searching && collapsedGroups.contains(kAssistantsSectionGroupKey);
      out.add(TaskHomeItem.assistantsSectionHeader(
        count: matchedAssistants.length,
        running: aRun,
        waiting: aWait,
        unread: aUnread,
        collapsed: aCollapsed,
      ));
      if (!aCollapsed) {
        for (final ws in matchedAssistants) {
          final tabs = threadsByWs[ws.workspaceId] ?? const <ThreadSummary>[];
          out.add(TaskHomeItem.workspaceCard(
            workspace: ws,
            threads: tabs,
            running: tabs.where((t) => t.status == 'running').length,
            waiting: tabs.where((t) => t.status == 'waiting_permission').length,
            unread: tabs
                .where((t) =>
                    t.status == 'idle' && unreadThreadIds.contains(t.threadId))
                .length,
            latestActivityAt: latestActivityForWorkspace(ws),
          ));
        }
      }
    }
  }
  for (final bucket in projectBuckets) {
    final gKey = projectGroupKey(bucket.project.projectId);
    final isCollapsed = !searching && collapsedGroups.contains(gKey);
    out.add(
      TaskHomeItem.projectGroup(
        project: bucket.project,
        workspaceCount: bucket.matchedWorkspaces.length,
        running: bucket.running,
        waiting: bucket.waiting,
        unread: bucket.unread,
        collapsed: isCollapsed,
      ),
    );
    if (!isCollapsed) {
      final ordered = orderWorkspacesWithLineage(bucket.matchedWorkspaces);
      for (final entry in ordered) {
        final ws = entry.workspace;
        final tabs = threadsByWs[ws.workspaceId] ?? const <ThreadSummary>[];
        out.add(
          TaskHomeItem.workspaceCard(
            workspace: ws,
            threads: tabs,
            running: tabs.where((t) => t.status == 'running').length,
            waiting: tabs.where((t) => t.status == 'waiting_permission').length,
            unread: tabs
                .where((t) =>
                    t.status == 'idle' && unreadThreadIds.contains(t.threadId))
                .length,
            latestActivityAt: latestActivityForWorkspace(ws),
            lineageDepth: entry.lineageDepth,
          ),
        );
      }
    }
  }

  final filteredOrphans = !searching ? orphanThreads : orphanThreads.where(threadMatches).toList();
  if (filteredOrphans.isNotEmpty) {
    filteredOrphans.sort(_compareThreadsActiveRecent);
    final gKey = workspaceGroupKeyForNormalized(_kStandaloneGroupKey);
    final isCollapsed = !searching && collapsedGroups.contains(gKey);
    out.add(
      TaskHomeItem.workspaceGroup(
        workspaceKey: _kStandaloneGroupKey,
        title: unassignedWorkspaceLabel,
        fullPath: unassignedWorkspaceLabel,
        count: filteredOrphans.length,
        running: filteredOrphans.where((t) => t.status == 'running').length,
        waiting: filteredOrphans.where((t) => t.status == 'waiting_permission').length,
        unread: filteredOrphans
            .where((t) =>
                t.status == 'idle' && unreadThreadIds.contains(t.threadId))
            .length,
        collapsed: isCollapsed,
      ),
    );
    if (!isCollapsed) {
      final visible = _resolveVisibleCount(
        groupKey: gKey,
        total: filteredOrphans.length,
        groupVisibleCounts: groupVisibleCounts,
        fullyExpandedGroups: fullyExpandedGroups,
        forceExpand: searching,
        defaultPerWorkspace: defaultPerWorkspace,
      );
      out.addAll(filteredOrphans.take(visible).map(TaskHomeItem.thread));
      final remaining = filteredOrphans.length - visible;
      if (remaining > 0) {
        out.add(
          TaskHomeItem.more(
            groupKey: gKey,
            workspaceKey: _kStandaloneGroupKey,
            remaining: remaining,
          ),
        );
      }
    }
  }

  return out;
}

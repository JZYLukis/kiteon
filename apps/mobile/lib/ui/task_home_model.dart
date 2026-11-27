import 'package:flutter/foundation.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';

enum TaskHomeMode { recent, workspaces }

enum TaskHomeItemKind { section, workspaceGroup, thread, more }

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
  final String? workspaceKey;
  final ThreadSummary? thread;

  factory TaskHomeItem.section(String key, String title, int count) => TaskHomeItem._(
        kind: TaskHomeItemKind.section,
        key: 'section:$key',
        title: title,
        count: count,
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
        kind: TaskHomeItemKind.workspaceGroup,
        key: 'ws:$workspaceKey',
        title: title,
        subtitle: fullPath,
        count: count,
        running: running,
        waiting: waiting,
        collapsed: collapsed,
        workspaceKey: workspaceKey,
      );

  factory TaskHomeItem.thread(ThreadSummary thread) => TaskHomeItem._(
        kind: TaskHomeItemKind.thread,
        key: 'thread:${thread.threadId}',
        title: thread.title,
        subtitle: thread.cwd,
        thread: thread,
      );

  factory TaskHomeItem.more(String workspaceKey, int remaining) => TaskHomeItem._(
        kind: TaskHomeItemKind.more,
        key: 'more:$workspaceKey',
        title: 'more',
        count: remaining,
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
  while (display.length > 1 && display.endsWith('/')) {
    if (display.length == 3 && display[1] == ':') break;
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

/// Pure view-model builder for Task Home (`Recent` vs `By Workspace`).
List<TaskHomeItem> buildTaskHomeItems({
  required List<ThreadSummary> threads,
  required TaskHomeMode mode,
  required String activeSectionLabel,
  required String recentSectionLabel,
  required String otherWorkspaceLabel,
  Set<String> collapsedWorkspaces = const {},
  Set<String> expandedWorkspaces = const {},
  String query = '',
  int defaultPerWorkspace = 5,
}) {
  final needle = query.trim().toLowerCase();
  final filtered = needle.isEmpty
      ? List<ThreadSummary>.of(threads)
      : threads
          .where(
            (t) =>
                t.title.toLowerCase().contains(needle) ||
                t.cwd.toLowerCase().contains(needle) ||
                t.activeEngineId.toLowerCase().contains(needle),
          )
          .toList();

  filtered.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
  if (filtered.isEmpty) return const [];

  if (mode == TaskHomeMode.recent) {
    final active = filtered.where(_isActiveThread).toList(growable: false);
    final rest = filtered.where((t) => !_isActiveThread(t)).toList(growable: false);
    final out = <TaskHomeItem>[];
    if (active.isNotEmpty) {
      out.add(TaskHomeItem.section('active', activeSectionLabel, active.length));
      out.addAll(active.map(TaskHomeItem.thread));
    }
    if (rest.isNotEmpty) {
      if (active.isNotEmpty) {
        out.add(TaskHomeItem.section('recent', recentSectionLabel, rest.length));
      }
      out.addAll(rest.map(TaskHomeItem.thread));
    }
    return out;
  }

  final grouped = <String, List<ThreadSummary>>{};
  for (final t in filtered) {
    final wsKey = normalizeWorkspaceKey(t.cwd);
    grouped.putIfAbsent(wsKey, () => <ThreadSummary>[]).add(t);
  }

  final sortedKeys = grouped.keys.toList()
    ..sort((a, b) {
      final listA = grouped[a]!;
      final listB = grouped[b]!;
      final activeA = listA.any(_isActiveThread) ? 1 : 0;
      final activeB = listB.any(_isActiveThread) ? 1 : 0;
      if (activeA != activeB) return activeB.compareTo(activeA);
      return listB.first.updatedAt.compareTo(listA.first.updatedAt);
    });

  final out = <TaskHomeItem>[];
  for (final wsKey in sortedKeys) {
    final items = grouped[wsKey]!;
    final running = items.where((t) => t.status == 'running').length;
    final waiting = items.where((t) => t.status == 'waiting_permission').length;
    final isCollapsed = needle.isEmpty && collapsedWorkspaces.contains(wsKey);
    final isExpanded = needle.isNotEmpty || expandedWorkspaces.contains(wsKey);
    final trimmedPath = items.first.cwd.trim();

    out.add(TaskHomeItem.workspaceGroup(
      workspaceKey: wsKey,
      title: workspaceLabelForCwd(items.first.cwd, fallback: otherWorkspaceLabel),
      fullPath: trimmedPath.isNotEmpty ? trimmedPath : otherWorkspaceLabel,
      count: items.length,
      running: running,
      waiting: waiting,
      collapsed: isCollapsed,
    ));

    if (!isCollapsed) {
      final limit = isExpanded ? items.length : defaultPerWorkspace;
      final shown = items.take(limit);
      out.addAll(shown.map(TaskHomeItem.thread));
      final remaining = items.length - limit;
      if (remaining > 0) {
        out.add(TaskHomeItem.more(wsKey, remaining));
      }
    }
  }
  return out;
}

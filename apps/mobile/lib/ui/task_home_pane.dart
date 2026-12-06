import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/session_controller.dart';
import 'companion_inspector_pane.dart';
import 'multi_pane_cockpit.dart';
import 'status_badge.dart';
import 'task_home_model.dart';
import 'task_home_workspace_items.dart';

/// Memoizes derived Task Home list items and Companion Inspector summaries
/// across high-frequency controller rebuilds.
class TaskHomeViewCaches {
  ThreadTimelineState? _inspectablesTimeline;
  int _inspectablesRev = -1;
  ThreadInspectableSummary? _inspectablesSummary;

  List<ThreadSummary>? _homeThreads;
  List<ProjectDescriptor>? _homeProjects;
  List<WorkspaceDescriptor>? _homeWorkspaces;
  TaskHomeMode? _homeMode;
  bool _homeHierarchy = false;
  String _homeQuery = '';
  Set<String> _homeCollapsed = const {};
  Map<String, int> _homeVisibleCounts = const {};
  Set<String> _homeFullyExpanded = const {};
  Set<String> _homeUnread = const {};
  DateTime? _homeNow;
  int _homeDayStamp = -1;
  bool _homeIsZh = false;
  List<TaskHomeItem> _homeItems = const [];

  ThreadInspectableSummary inspectablesFor(ThreadTimelineState? timeline) {
    final rev = timeline?.revision ?? -1;
    if (_inspectablesSummary != null &&
        identical(_inspectablesTimeline, timeline) &&
        _inspectablesRev == rev) {
      return _inspectablesSummary!;
    }
    final summary = summarizeThreadInspectables(timeline);
    _inspectablesTimeline = timeline;
    _inspectablesRev = rev;
    _inspectablesSummary = summary;
    return summary;
  }

  List<TaskHomeItem> buildItems({
    required SessionController controller,
    required KiteonStrings strings,
    required TaskHomeMode mode,
    required String query,
    required Set<String> collapsedGroups,
    required Map<String, int> groupVisibleCounts,
    required Set<String> fullyExpandedGroups,
    DateTime? now,
  }) {
    final threads = controller.threads;
    final projects = controller.projects;
    final workspaces = controller.workspaces;
    final hierarchy = controller.workspaceHierarchySupported;
    final unread = controller.unreadThreadIds;
    final ref = (now ?? DateTime.now()).toLocal();
    final dayStamp = ref.year * 10000 + ref.month * 100 + ref.day;

    if (identical(_homeThreads, threads) &&
        identical(_homeProjects, projects) &&
        identical(_homeWorkspaces, workspaces) &&
        _homeMode == mode &&
        _homeHierarchy == hierarchy &&
        _homeQuery == query &&
        _homeNow == now &&
        _homeDayStamp == dayStamp &&
        _homeIsZh == strings.isZh &&
        setEquals(_homeCollapsed, collapsedGroups) &&
        mapEquals(_homeVisibleCounts, groupVisibleCounts) &&
        setEquals(_homeFullyExpanded, fullyExpandedGroups) &&
        setEquals(_homeUnread, unread)) {
      return _homeItems;
    }

    final items = buildTaskHomeItems(
      threads: threads,
      mode: mode,
      otherWorkspaceLabel: strings.otherWorkspace,
      todayLabel: strings.bucketToday,
      yesterdayLabel: strings.bucketYesterday,
      thisWeekLabel: strings.bucketThisWeek,
      earlierLabel: strings.bucketEarlier,
      workspaceHierarchySupported: hierarchy,
      projects: projects,
      workspaces: workspaces,
      otherProjectLabel: strings.otherProject,
      unassignedWorkspaceLabel: strings.unassignedWorkspaceGroup,
      collapsedGroups: collapsedGroups,
      groupVisibleCounts: groupVisibleCounts,
      fullyExpandedGroups: fullyExpandedGroups,
      unreadThreadIds: unread,
      query: query,
      now: now,
    );
    _homeThreads = threads;
    _homeProjects = projects;
    _homeWorkspaces = workspaces;
    _homeMode = mode;
    _homeHierarchy = hierarchy;
    _homeQuery = query;
    _homeCollapsed = Set<String>.of(collapsedGroups);
    _homeVisibleCounts = Map<String, int>.of(groupVisibleCounts);
    _homeFullyExpanded = Set<String>.of(fullyExpandedGroups);
    _homeUnread = Set<String>.of(unread);
    _homeNow = now;
    _homeDayStamp = dayStamp;
    _homeIsZh = strings.isZh;
    _homeItems = items;
    return items;
  }
}

class TaskHomePane extends StatelessWidget {
  const TaskHomePane({
    super.key,
    required this.controller,
    required this.strings,
    required this.compact,
    required this.items,
    required this.mode,
    required this.searchOpen,
    required this.searchController,
    required this.query,
    required this.multiPaneMode,
    required this.paneSlots,
    this.homeNow,
    required this.onSearchChanged,
    required this.onCloseSearch,
    required this.onModeChanged,
    required this.onTogglePaneCollapsed,
    required this.onCreateWorkspace,
    required this.onCreateThread,
    required this.onToggleGroupCollapsed,
    required this.onShowMoreGroup,
    required this.onExpandAllGroup,
    required this.onSelectWorkspace,
    required this.onShowWorkspaceActions,
    required this.onSelectCompactThread,
    required this.onSelectNarrowThread,
    required this.onShowThreadActions,
  });

  final SessionController controller;
  final KiteonStrings strings;
  final bool compact;
  final List<TaskHomeItem> items;
  final TaskHomeMode mode;
  final bool searchOpen;
  final TextEditingController searchController;
  final String query;
  final MultiPaneLayoutMode multiPaneMode;
  final List<String?> paneSlots;
  final DateTime? homeNow;
  final ValueChanged<String> onSearchChanged;
  final VoidCallback onCloseSearch;
  final ValueChanged<TaskHomeMode> onModeChanged;
  final VoidCallback onTogglePaneCollapsed;
  final void Function({String? preselectedProjectId}) onCreateWorkspace;
  final VoidCallback onCreateThread;
  final ValueChanged<String> onToggleGroupCollapsed;
  final void Function(String groupKey, int remainingCount) onShowMoreGroup;
  final ValueChanged<String> onExpandAllGroup;
  final ValueChanged<String> onSelectWorkspace;
  final ValueChanged<WorkspaceDescriptor> onShowWorkspaceActions;
  final ValueChanged<String> onSelectCompactThread;
  final ValueChanged<String> onSelectNarrowThread;
  final ValueChanged<ThreadSummary> onShowThreadActions;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final ctrl = controller;
    final s = strings;
    final inHierarchyWorkspacesMode =
        mode == TaskHomeMode.workspaces && ctrl.workspaceHierarchySupported;
    final hasAnyData = ctrl.threads.isNotEmpty ||
        (inHierarchyWorkspacesMode &&
            (ctrl.workspaces.isNotEmpty || ctrl.projects.isNotEmpty));
    final showWideNewRow =
        compact && ctrl.isConnected && query.trim().isEmpty && !searchOpen;
    final fabScale =
        MediaQuery.textScalerOf(context).scale(1.0).clamp(1.0, 2.0);
    final bottomInset = compact
        ? (24.0 + MediaQuery.viewPaddingOf(context).bottom)
        : ((88.0 * fabScale) + MediaQuery.viewPaddingOf(context).bottom);

    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onVerticalDragEnd: (_) => FocusManager.instance.primaryFocus?.unfocus(),
      child: Column(
        children: [
          if (searchOpen)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 2),
              child: TextField(
                key: const Key('task_search_field'),
                controller: searchController,
                autofocus: true,
                onChanged: onSearchChanged,
                style: const TextStyle(fontSize: AppType.uiCaption),
                decoration: InputDecoration(
                  isDense: true,
                  hintText: s.searchTasksHint,
                  prefixIcon:
                      Icon(Icons.search, size: 18, color: c.foregroundSubtlest),
                  prefixIconConstraints:
                      const BoxConstraints(minWidth: 36, minHeight: 36),
                  suffixIcon: IconButton(
                    key: const Key('close_search_btn'),
                    tooltip: s.close,
                    icon: Icon(Icons.close,
                        size: 18, color: c.foregroundSubtlest),
                    onPressed: onCloseSearch,
                  ),
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(AppRadius.bubble),
                    borderSide: BorderSide(color: c.border),
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(AppRadius.bubble),
                    borderSide: BorderSide(color: c.border),
                  ),
                ),
              ),
            ),
          Padding(
            padding:
                EdgeInsets.fromLTRB(compact ? 10 : 14, 8, compact ? 4 : 14, 6),
            child: Row(
              children: [
                Expanded(
                  child: SegmentedButton<TaskHomeMode>(
                    key: const Key('task_home_mode_segmented'),
                    showSelectedIcon: false,
                    style: SegmentedButton.styleFrom(
                      minimumSize: const Size(0, 38),
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      selectedBackgroundColor:
                          c.brandAccent.withValues(alpha: AppAlpha.faint),
                      selectedForegroundColor: c.brandAccentBright,
                      side: BorderSide(color: c.border),
                    ),
                    segments: [
                      ButtonSegment<TaskHomeMode>(
                        value: TaskHomeMode.recent,
                        label: KeyedSubtree(
                          key: const Key('task_mode_recent'),
                          child: Text(
                            s.recentTab,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ),
                      ButtonSegment<TaskHomeMode>(
                        value: TaskHomeMode.workspaces,
                        label: KeyedSubtree(
                          key: const Key('task_mode_workspaces'),
                          child: Text(
                            s.byWorkspaceTab,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ),
                    ],
                    selected: {mode},
                    onSelectionChanged: (sel) {
                      if (sel.isNotEmpty) onModeChanged(sel.first);
                    },
                  ),
                ),
                if (compact) ...[
                  const SizedBox(width: 2),
                  IconButton(
                    key: const Key('toggle_pane_collapsed_btn'),
                    tooltip: s.collapseSidebarTooltip,
                    visualDensity: VisualDensity.compact,
                    icon: Icon(Icons.keyboard_double_arrow_left,
                        size: 19, color: c.foregroundSubtle),
                    onPressed: onTogglePaneCollapsed,
                  ),
                ],
              ],
            ),
          ),
          Expanded(
            child: RefreshIndicator.adaptive(
              key: const Key('thread_list_refresh'),
              onRefresh: ctrl.refreshThreads,
              child: TaskHomeMinuteTicker(
                builder: (context) => !hasAnyData
                    ? ListView(
                        keyboardDismissBehavior:
                            ScrollViewKeyboardDismissBehavior.onDrag,
                        physics: const AlwaysScrollableScrollPhysics(),
                        padding: EdgeInsets.fromLTRB(20, 48, 20, bottomInset),
                        children: [
                          Icon(Icons.chat_bubble_outline,
                              size: 36, color: c.foregroundSubtlest),
                          const SizedBox(height: 12),
                          Text(
                            s.noThreadsYet,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                                color: c.foregroundSubtle,
                                fontSize: AppType.uiCaption,
                                height: 1.5),
                          ),
                          if (showWideNewRow) ...[
                            const SizedBox(height: 16),
                            WideNewThreadRow(
                              buttonKey: Key(inHierarchyWorkspacesMode
                                  ? 'create_workspace_btn'
                                  : 'create_thread_btn'),
                              label: inHierarchyWorkspacesMode
                                  ? s.newWorkspaceAction
                                  : s.newThread,
                              enabled: !ctrl.isBusy,
                              onTap: inHierarchyWorkspacesMode
                                  ? () => onCreateWorkspace()
                                  : onCreateThread,
                            ),
                          ],
                        ],
                      )
                    : items.isEmpty
                        ? ListView(
                            keyboardDismissBehavior:
                                ScrollViewKeyboardDismissBehavior.onDrag,
                            physics: const AlwaysScrollableScrollPhysics(),
                            padding:
                                EdgeInsets.fromLTRB(20, 48, 20, bottomInset),
                            children: [
                              Icon(Icons.search_off,
                                  size: 36, color: c.foregroundSubtlest),
                              const SizedBox(height: 12),
                              Text(
                                s.noMatchingThreads,
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                    color: c.foregroundSubtle,
                                    fontSize: AppType.uiCaption),
                              ),
                            ],
                          )
                        : ListView.builder(
                            keyboardDismissBehavior:
                                ScrollViewKeyboardDismissBehavior.onDrag,
                            physics: const AlwaysScrollableScrollPhysics(),
                            padding: EdgeInsets.fromLTRB(
                              compact ? 0 : 12,
                              2,
                              compact ? 0 : 12,
                              bottomInset,
                            ),
                            itemCount: items.length + (showWideNewRow ? 1 : 0),
                            itemBuilder: (context, idx) {
                              if (showWideNewRow && idx == items.length) {
                                return Padding(
                                  padding:
                                      const EdgeInsets.fromLTRB(8, 10, 8, 0),
                                  child: WideNewThreadRow(
                                    buttonKey: Key(inHierarchyWorkspacesMode
                                        ? 'create_workspace_btn'
                                        : 'create_thread_btn'),
                                    label: inHierarchyWorkspacesMode
                                        ? s.newWorkspaceAction
                                        : s.newThread,
                                    enabled: !ctrl.isBusy,
                                    onTap: inHierarchyWorkspacesMode
                                        ? () => onCreateWorkspace()
                                        : onCreateThread,
                                  ),
                                );
                              }
                              final item = items[idx];
                              return switch (item.kind) {
                                TaskHomeItemKind.section => Padding(
                                    padding: EdgeInsets.fromLTRB(
                                        compact ? 14 : 4,
                                        10,
                                        compact ? 14 : 4,
                                        4),
                                    child: Text(
                                      '${item.title} ${item.count}',
                                      style: TextStyle(
                                        fontSize: AppType.uiCaption,
                                        fontWeight: FontWeight.w500,
                                        color: c.foregroundSubtle,
                                      ),
                                    ),
                                  ),
                                TaskHomeItemKind.group => TaskHomeGroupHeader(
                                    item: item,
                                    strings: s,
                                    compact: compact,
                                    onToggle: () {
                                      final gKey = item.groupKey;
                                      if (gKey != null) {
                                        onToggleGroupCollapsed(gKey);
                                      }
                                    },
                                  ),
                                TaskHomeItemKind.project =>
                                  TaskHomeProjectGroupHeader(
                                    item: item,
                                    strings: s,
                                    compact: compact,
                                    canCreateWorkspace:
                                        ctrl.isConnected && !ctrl.isBusy,
                                    onToggle: () {
                                      final gKey = item.groupKey;
                                      if (gKey != null) {
                                        onToggleGroupCollapsed(gKey);
                                      }
                                    },
                                    onCreateWorkspace: item.project != null &&
                                            ctrl.projects.any(
                                              (p) =>
                                                  p.projectId ==
                                                  item.project!.projectId,
                                            )
                                        ? () => onCreateWorkspace(
                                              preselectedProjectId:
                                                  item.project!.projectId,
                                            )
                                        : null,
                                  ),
                                TaskHomeItemKind.workspace => compact
                                    ? TaskHomeCompactWorkspaceRow(
                                        item: item,
                                        selected: item.workspace!.workspaceId ==
                                            (ctrl.selectedWorkspaceId ??
                                                ctrl.activeWorkspace
                                                    ?.workspaceId),
                                        strings: s,
                                        now: homeNow,
                                        searchQuery: query,
                                        hasDraft: ctrl.activeHostKey != null &&
                                            item.workspaceThreads.any(
                                              (t) =>
                                                  ctrl.draftStore?.hasDraft(
                                                    ctrl.activeHostKey!,
                                                    t.threadId,
                                                  ) ??
                                                  false,
                                            ),
                                        onTap: () => onSelectWorkspace(
                                            item.workspace!.workspaceId),
                                        onLongPress: () =>
                                            onShowWorkspaceActions(
                                                item.workspace!),
                                      )
                                    : TaskHomeWorkspaceRowCard(
                                        item: item,
                                        selected: item.workspace!.workspaceId ==
                                            (ctrl.selectedWorkspaceId ??
                                                ctrl.activeWorkspace
                                                    ?.workspaceId),
                                        strings: s,
                                        now: homeNow,
                                        searchQuery: query,
                                        hasDraft: ctrl.activeHostKey != null &&
                                            item.workspaceThreads.any(
                                              (t) =>
                                                  ctrl.draftStore?.hasDraft(
                                                    ctrl.activeHostKey!,
                                                    t.threadId,
                                                  ) ??
                                                  false,
                                            ),
                                        queuedCount: ctrl.activeHostKey != null
                                            ? item.workspaceThreads.fold<int>(
                                                0,
                                                (sum, t) =>
                                                    sum +
                                                    (ctrl.sendQueueStore
                                                            ?.itemsFor(
                                                              ctrl.activeHostKey!,
                                                              t.threadId,
                                                            )
                                                            .length ??
                                                        0),
                                              )
                                            : 0,
                                        onTap: () => onSelectWorkspace(
                                            item.workspace!.workspaceId),
                                        onLongPress: () =>
                                            onShowWorkspaceActions(
                                                item.workspace!),
                                      ),
                                TaskHomeItemKind.thread => compact
                                    ? TaskHomeCompactThreadRow(
                                        thread: item.thread!,
                                        displayStatus:
                                            ctrl.displayStatusForThread(
                                                item.thread!),
                                        isUnread: ctrl.isThreadUnread(
                                            item.thread!.threadId),
                                        selected: item.thread!.threadId ==
                                            ctrl.selectedThreadId,
                                        paneBadgeNumber:
                                            multiPaneMode.isMultiPane
                                                ? (() {
                                                    final i = paneSlots.indexOf(
                                                        item.thread!.threadId);
                                                    return i >= 0
                                                        ? i + 1
                                                        : null;
                                                  })()
                                                : null,
                                        strings: s,
                                        now: homeNow,
                                        searchQuery: query,
                                        showConnectorTag: ctrl.isMultiConnector,
                                        hasDraft: ctrl.activeHostKey != null &&
                                            (ctrl.draftStore?.hasDraft(
                                                    ctrl.activeHostKey!,
                                                    item.thread!.threadId) ??
                                                false),
                                        onTap: () => onSelectCompactThread(
                                            item.thread!.threadId),
                                        onLongPress: () =>
                                            onShowThreadActions(item.thread!),
                                      )
                                    : TaskHomeThreadRowCard(
                                        thread: item.thread!,
                                        displayStatus:
                                            ctrl.displayStatusForThread(
                                                item.thread!),
                                        isUnread: ctrl.isThreadUnread(
                                            item.thread!.threadId),
                                        selected: item.thread!.threadId ==
                                            ctrl.selectedThreadId,
                                        strings: s,
                                        now: homeNow,
                                        searchQuery: query,
                                        showWorkspaceTag:
                                            mode == TaskHomeMode.recent ||
                                                (item.thread!.workspaceId ==
                                                        null ||
                                                    item.thread!.workspaceId!
                                                        .isEmpty),
                                        showConnectorTag: ctrl.isMultiConnector,
                                        hasDraft: ctrl.activeHostKey != null &&
                                            (ctrl.draftStore?.hasDraft(
                                                    ctrl.activeHostKey!,
                                                    item.thread!.threadId) ??
                                                false),
                                        queuedCount: ctrl.activeHostKey != null
                                            ? (ctrl.sendQueueStore
                                                    ?.itemsFor(
                                                        ctrl.activeHostKey!,
                                                        item.thread!.threadId)
                                                    .length ??
                                                0)
                                            : 0,
                                        onTap: () => onSelectNarrowThread(
                                            item.thread!.threadId),
                                        onLongPress: () =>
                                            onShowThreadActions(item.thread!),
                                      ),
                                TaskHomeItemKind.more => TaskHomeGroupMoreRow(
                                    item: item,
                                    strings: s,
                                    compact: compact,
                                    onShowMore: () {
                                      final gKey = item.groupKey;
                                      if (gKey != null) {
                                        onShowMoreGroup(gKey, item.count);
                                      }
                                    },
                                    onExpandAll: () {
                                      final gKey = item.groupKey;
                                      if (gKey != null) {
                                        onExpandAllGroup(gKey);
                                      }
                                    },
                                  ),
                              };
                            },
                          ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Foreground-only 1-minute ticker refreshing relative time labels on visible cards.
class TaskHomeMinuteTicker extends StatefulWidget {
  const TaskHomeMinuteTicker({super.key, required this.builder});

  final WidgetBuilder builder;

  @override
  State<TaskHomeMinuteTicker> createState() => _TaskHomeMinuteTickerState();
}

class _TaskHomeMinuteTickerState extends State<TaskHomeMinuteTicker>
    with WidgetsBindingObserver {
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _timer = Timer.periodic(const Duration(minutes: 1), (_) {
      if (!mounted) return;
      final life = WidgetsBinding.instance.lifecycleState;
      if (life != null && life != AppLifecycleState.resumed) {
        return;
      }
      final route = ModalRoute.of(context);
      if (route != null && !route.isCurrent) return;
      setState(() {});
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted) {
      final route = ModalRoute.of(context);
      if (route == null || route.isCurrent) {
        setState(() {});
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context);
}

class WideNewThreadRow extends StatelessWidget {
  const WideNewThreadRow({
    super.key,
    this.buttonKey = const Key('create_thread_btn'),
    required this.label,
    required this.enabled,
    required this.onTap,
  });

  final Key buttonKey;
  final String label;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        key: buttonKey,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        onTap: enabled ? onTap : null,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
          child: Row(
            children: [
              Icon(Icons.add, size: 18, color: c.foregroundSubtle),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: AppType.uiBase,
                    fontWeight: FontWeight.w500,
                    color: enabled ? c.foreground : c.foregroundSubtlest,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Compact single-line task row used inside the wide (`>= 600dp`) dual-pane
/// left sidebar: icon slot + single-line title + right-aligned relative time.
class TaskHomeCompactThreadRow extends StatelessWidget {
  const TaskHomeCompactThreadRow({
    super.key,
    required this.thread,
    required this.selected,
    required this.strings,
    required this.onTap,
    this.showConnectorTag = false,
    this.displayStatus,
    this.isUnread = false,
    this.now,
    this.searchQuery = '',
    this.hasDraft = false,
    this.paneBadgeNumber,
    this.onLongPress,
  });

  final ThreadSummary thread;
  final String? displayStatus;
  final bool isUnread;
  final bool selected;
  final bool showConnectorTag;
  final KiteonStrings strings;
  final DateTime? now;
  final String searchQuery;
  final bool hasDraft;
  final int? paneBadgeNumber;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final title = threadDisplayTitle(thread, fallback: strings.otherWorkspace);
    final relTime = formatRelativeTime(thread.updatedAt, strings, now: now);
    final effectiveStatus = displayStatus ?? thread.status;
    final isRunning = effectiveStatus == 'running';
    final isWaiting = effectiveStatus == 'waiting_permission';
    final isError = effectiveStatus == 'error';
    final showUnread = isUnread && thread.status == 'idle';
    final isCompleted = effectiveStatus == 'completed' ||
        effectiveStatus == 'completed_unread';
    final baseStyle = TextStyle(
      fontSize: AppType.uiBase,
      fontWeight: showUnread ? FontWeight.w600 : FontWeight.w500,
      color: c.foreground,
    );
    final spans =
        buildTaskQueryHighlightSpans(context, title, searchQuery, baseStyle);

    return Semantics(
      selected: selected,
      button: true,
      label: showUnread ? '$title · ${strings.unreadBadgeLabel}' : title,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
        child: Material(
          color: selected ? c.selected : Colors.transparent,
          borderRadius: BorderRadius.circular(AppRadius.sm),
          child: InkWell(
            key: Key('thread_row_${thread.threadId}'),
            borderRadius: BorderRadius.circular(AppRadius.sm),
            onTap: onTap,
            onLongPress: onLongPress,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 42),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                child: Row(
                  children: [
                    SizedBox(
                      width: 20,
                      height: 20,
                      child: Center(
                        child: isRunning
                            ? SizedBox(
                                width: 13,
                                height: 13,
                                child: CircularProgressIndicator(
                                  strokeWidth: 1.6,
                                  color: c.running,
                                ),
                              )
                            : isWaiting
                                ? Icon(Icons.front_hand_outlined,
                                    size: 13, color: c.interactionAskForeground)
                                : isError
                                    ? Icon(Icons.error_outline,
                                        size: 13, color: c.destructive)
                                    : showUnread
                                        ? Semantics(
                                            label: strings.unreadBadgeLabel,
                                            child: Container(
                                              key: Key(
                                                  'thread_unread_dot_${thread.threadId}'),
                                              width: 8,
                                              height: 8,
                                              decoration: BoxDecoration(
                                                color: c.success,
                                                shape: BoxShape.circle,
                                              ),
                                            ),
                                          )
                                        : hasDraft
                                            ? Container(
                                                width: 6,
                                                height: 6,
                                                decoration: BoxDecoration(
                                                    color: c.brandAccent,
                                                    shape: BoxShape.circle),
                                              )
                                            : isCompleted
                                                ? Icon(
                                                    Icons.check_circle_outline,
                                                    size: 13,
                                                    color: c.foregroundSubtlest,
                                                  )
                                                : null,
                      ),
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      child: spans != null
                          ? Text.rich(
                              TextSpan(children: spans),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            )
                          : Text(
                              title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: baseStyle,
                            ),
                    ),
                    if (showConnectorTag &&
                        (thread.connectorId?.isNotEmpty == true ||
                            thread.connectorName?.isNotEmpty == true)) ...[
                      const SizedBox(width: 6),
                      ConstrainedBox(
                        constraints: BoxConstraints(
                          maxWidth: paneBadgeNumber != null ? 44 : 68,
                        ),
                        child: Container(
                          key: Key(
                              'compact_thread_connector_tag_${thread.threadId}'),
                          padding: const EdgeInsets.symmetric(
                              horizontal: 5, vertical: 1),
                          decoration: BoxDecoration(
                            color: c.surface,
                            borderRadius: BorderRadius.circular(AppRadius.pill),
                            border: Border.all(color: c.borderFaint),
                          ),
                          child: Text(
                            thread.connectorId ?? thread.connectorName!,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            textScaler: MediaQuery.textScalerOf(context)
                                .clamp(maxScaleFactor: 1.3),
                            style: TextStyle(
                              fontSize: 10,
                              fontFamily: 'monospace',
                              color: c.foregroundSubtle,
                            ),
                          ),
                        ),
                      ),
                    ],
                    if (paneBadgeNumber != null) ...[
                      const SizedBox(width: 5),
                      Container(
                        key: Key(
                            'compact_thread_pane_badge_${thread.threadId}'),
                        width: 16,
                        height: 16,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: selected ? c.brandAccent : c.surface,
                          borderRadius: BorderRadius.circular(4),
                          border:
                              selected ? null : Border.all(color: c.border),
                        ),
                        child: Text(
                          '$paneBadgeNumber',
                          textScaler: const TextScaler.linear(1.0),
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w700,
                            color: selected
                                ? c.onBrandAccent
                                : c.foregroundSubtle,
                          ),
                        ),
                      ),
                    ],
                    if (relTime.isNotEmpty) ...[
                      const SizedBox(width: 8),
                      Flexible(
                        flex: 0,
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 88),
                          child: Text(
                            relTime,
                            key: Key('thread_time_${thread.threadId}'),
                            maxLines: 1,
                            softWrap: false,
                            overflow: TextOverflow.ellipsis,
                            textScaler: MediaQuery.textScalerOf(context)
                                .clamp(maxScaleFactor: 1.3),
                            style: TextStyle(
                                fontSize: AppType.uiXs,
                                color: c.foregroundSubtlest),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

String _displayEngineLabel(ThreadSummary thread) =>
    formatDisplayEngineId(thread.activeEngineId,
        connectorId: thread.connectorId);

class TaskHomeThreadRowCard extends StatelessWidget {
  const TaskHomeThreadRowCard({
    super.key,
    required this.thread,
    required this.selected,
    required this.strings,
    required this.showWorkspaceTag,
    required this.onTap,
    this.showConnectorTag = false,
    this.displayStatus,
    this.isUnread = false,
    this.now,
    this.searchQuery = '',
    this.hasDraft = false,
    this.queuedCount = 0,
    this.onLongPress,
  });

  final ThreadSummary thread;
  final String? displayStatus;
  final bool isUnread;
  final bool selected;
  final KiteonStrings strings;
  final bool showWorkspaceTag;
  final bool showConnectorTag;
  final DateTime? now;
  final String searchQuery;
  final bool hasDraft;
  final int queuedCount;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final rawWsTitle = thread.workspaceTitle?.trim();
    final rawProjName = thread.projectName?.trim();
    final wsLabel = (rawWsTitle != null && rawWsTitle.isNotEmpty)
        ? ((rawProjName != null &&
                rawProjName.isNotEmpty &&
                rawProjName != rawWsTitle)
            ? '$rawProjName / $rawWsTitle'
            : rawWsTitle)
        : workspaceLabelForCwd(thread.cwd, fallback: strings.otherWorkspace);
    final isWorktree = thread.workspaceKind == 'worktree';
    final title = threadDisplayTitle(thread, fallback: strings.otherWorkspace);
    final relTime = formatRelativeTime(thread.updatedAt, strings, now: now);
    final effectiveStatus = displayStatus ?? thread.status;
    final showUnread = isUnread && thread.status == 'idle';
    final titleStyle = TextStyle(
      fontSize: AppType.uiBase,
      fontWeight: showUnread ? FontWeight.w600 : FontWeight.w500,
      color: c.foreground,
    );
    final spans =
        buildTaskQueryHighlightSpans(context, title, searchQuery, titleStyle);

    return Semantics(
      selected: selected,
      button: true,
      label: showUnread ? '$title · ${strings.unreadBadgeLabel}' : title,
      child: Container(
        margin: const EdgeInsets.only(bottom: 8),
        decoration: BoxDecoration(
          color: selected ? c.selected : c.card,
          borderRadius: BorderRadius.circular(AppRadius.sm),
          border: Border.all(color: selected ? c.brandAccent : c.borderFaint),
          boxShadow: context.shadows.xs,
        ),
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            key: Key('thread_row_${thread.threadId}'),
            borderRadius: BorderRadius.circular(AppRadius.sm),
            onTap: onTap,
            onLongPress: onLongPress,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      if (showUnread) ...[
                        Semantics(
                          label: strings.unreadBadgeLabel,
                          child: Container(
                            key: Key('thread_unread_dot_${thread.threadId}'),
                            width: 8,
                            height: 8,
                            decoration: BoxDecoration(
                              color: c.success,
                              shape: BoxShape.circle,
                            ),
                          ),
                        ),
                        const SizedBox(width: 7),
                      ],
                      Expanded(
                        child: spans != null
                            ? Text.rich(
                                TextSpan(children: spans),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              )
                            : Text(
                                title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: titleStyle,
                              ),
                      ),
                      const SizedBox(width: 8),
                      ThreadStatusPill(status: effectiveStatus, strings: strings),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Expanded(
                        child: Row(
                          children: [
                            if (showWorkspaceTag) ...[
                              Icon(
                                isWorktree
                                    ? Icons.account_tree_outlined
                                    : Icons.folder_outlined,
                                size: 12,
                                color: c.foregroundSubtlest,
                              ),
                              const SizedBox(width: 4),
                              Flexible(
                                child: Text(
                                  wsLabel,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                      fontSize: AppType.uiXs,
                                      color: c.foregroundSubtlest),
                                ),
                              ),
                              Text(' · ',
                                  style: TextStyle(
                                      fontSize: AppType.uiXs,
                                      color: c.foregroundSubtlest)),
                            ],
                            if (showConnectorTag &&
                                (thread.connectorName?.isNotEmpty == true ||
                                    thread.connectorId?.isNotEmpty ==
                                        true)) ...[
                              Flexible(
                                child: ConstrainedBox(
                                  constraints:
                                      const BoxConstraints(maxWidth: 112),
                                  child: Container(
                                    key: Key(
                                        'thread_connector_tag_${thread.threadId}'),
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 5, vertical: 1),
                                    decoration: BoxDecoration(
                                      color: c.surface,
                                      borderRadius:
                                          BorderRadius.circular(AppRadius.pill),
                                      border: Border.all(color: c.borderFaint),
                                    ),
                                    child: Text(
                                      thread.connectorName ??
                                          thread.connectorId!,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      textScaler:
                                          MediaQuery.textScalerOf(context)
                                              .clamp(maxScaleFactor: 1.3),
                                      style: TextStyle(
                                        fontSize: AppType.uiXs,
                                        color: c.foregroundSubtle,
                                        fontWeight: FontWeight.w500,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                            ],
                            Flexible(
                              child: Text(
                                _displayEngineLabel(thread),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: AppType.uiXs,
                                  color: c.foregroundSubtlest,
                                  fontFamily: 'monospace',
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (relTime.isNotEmpty) ...[
                        const SizedBox(width: 8),
                        Flexible(
                          flex: 0,
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 96),
                            child: Text(
                              relTime,
                              key: Key('thread_time_${thread.threadId}'),
                              maxLines: 1,
                              softWrap: false,
                              overflow: TextOverflow.ellipsis,
                              textScaler: MediaQuery.textScalerOf(context)
                                  .clamp(maxScaleFactor: 1.3),
                              style: TextStyle(
                                  fontSize: AppType.uiXs,
                                  color: c.foregroundSubtlest),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                  if (hasDraft || queuedCount > 0) ...[
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: [
                        if (hasDraft)
                          Container(
                            key: Key('thread_draft_badge_${thread.threadId}'),
                            padding: const EdgeInsets.symmetric(
                                horizontal: 6, vertical: 2),
                            decoration: BoxDecoration(
                              color:
                                  c.warning.withValues(alpha: AppAlpha.faint),
                              borderRadius: BorderRadius.circular(AppRadius.sm),
                              border: Border.all(
                                  color: c.warning
                                      .withValues(alpha: AppAlpha.mid)),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(Icons.edit_note_outlined,
                                    size: 12, color: c.warning),
                                const SizedBox(width: 3),
                                Text(
                                  strings.draftBadge,
                                  style: TextStyle(
                                    fontSize: AppType.uiXs,
                                    fontWeight: FontWeight.w600,
                                    color: c.warning,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        if (queuedCount > 0)
                          Container(
                            key: Key('thread_queue_badge_${thread.threadId}'),
                            padding: const EdgeInsets.symmetric(
                                horizontal: 6, vertical: 2),
                            decoration: BoxDecoration(
                              color: c.brandAccent
                                  .withValues(alpha: AppAlpha.faint),
                              borderRadius: BorderRadius.circular(AppRadius.sm),
                              border: Border.all(
                                  color: c.brandAccent
                                      .withValues(alpha: AppAlpha.mid)),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(Icons.schedule_send_outlined,
                                    size: 11, color: c.brandAccentBright),
                                const SizedBox(width: 3),
                                Text(
                                  strings.queuedBadge(queuedCount),
                                  style: TextStyle(
                                    fontSize: AppType.uiXs,
                                    fontWeight: FontWeight.w600,
                                    color: c.brandAccentBright,
                                  ),
                                ),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

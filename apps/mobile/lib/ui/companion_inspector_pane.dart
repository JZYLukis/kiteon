import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/session_controller.dart';
import '../state/work_item_controller.dart';
import '../state/workspace_diff_controller.dart';
import 'conversation_turn_model.dart';
import 'conversation_turn_widgets.dart';
import 'diff_viewer_page.dart';
import 'markdown_view.dart';
import 'motion.dart';
import 'wide_layout_widgets.dart';
import 'work_item_detail_body.dart';
import 'work_item_list_view.dart';
import 'workspace_diff_inspector_body.dart';

/// Active content mode inside the docked Right Companion Inspector (ADR 0009).
enum CompanionInspectorTab { diff, subagent, plan, items }

/// Immutable state snapshot describing what the Right Companion Inspector is
/// currently inspecting for [threadId].
@immutable
class CompanionInspectorState {
  const CompanionInspectorState({
    required this.threadId,
    required this.tab,
    this.selectedDiffPath,
    this.selectedSubagentEntryId,
    this.planTitle,
    this.planMarkdown,
    this.selectedWorkItemRef,
  });

  final String threadId;
  final CompanionInspectorTab tab;
  final String? selectedDiffPath;
  final String? selectedSubagentEntryId;
  final String? planTitle;
  final String? planMarkdown;
  final String? selectedWorkItemRef;

  CompanionInspectorState copyWith({
    String? threadId,
    CompanionInspectorTab? tab,
    String? selectedDiffPath,
    String? selectedSubagentEntryId,
    String? planTitle,
    String? planMarkdown,
    String? selectedWorkItemRef,
    bool clearWorkItemRef = false,
  }) {
    return CompanionInspectorState(
      threadId: threadId ?? this.threadId,
      tab: tab ?? this.tab,
      selectedDiffPath: selectedDiffPath ?? this.selectedDiffPath,
      selectedSubagentEntryId:
          selectedSubagentEntryId ?? this.selectedSubagentEntryId,
      planTitle: planTitle ?? this.planTitle,
      planMarkdown: planMarkdown ?? this.planMarkdown,
      selectedWorkItemRef: clearWorkItemRef
          ? null
          : (selectedWorkItemRef ?? this.selectedWorkItemRef),
    );
  }
}

/// Inspectable summary computed synchronously from a thread's live timeline.
@immutable
class ThreadInspectableSummary {
  const ThreadInspectableSummary({
    required this.diffs,
    required this.subagents,
    this.activePlanTitle,
    this.activePlanMarkdown,
  });

  final List<DiffContent> diffs;
  final List<TimelineEntry> subagents;
  final String? activePlanTitle;
  final String? activePlanMarkdown;

  bool get hasDiffs => diffs.isNotEmpty;
  bool get hasSubagents => subagents.isNotEmpty;
  bool get hasPlan =>
      activePlanMarkdown != null && activePlanMarkdown!.trim().isNotEmpty;
  bool get hasAny => hasDiffs || hasSubagents || hasPlan;

  CompanionInspectorTab get defaultTab {
    if (hasPlan) return CompanionInspectorTab.plan;
    if (hasDiffs) return CompanionInspectorTab.diff;
    return CompanionInspectorTab.subagent;
  }
}

final Expando<({int rev, int entriesLen, int permsLen, ThreadInspectableSummary summary})>
    _inspectablesMemoExpando = Expando();

/// Extracts live diffs, subagents, and any active plan markdown from [timeline].
/// Memoized per `(timeline, revision)` so 32ms streaming chunks on unrelated
/// state or unchanged timelines skip redundant O(entries) scans.
ThreadInspectableSummary summarizeThreadInspectables(
  ThreadTimelineState? timeline,
) {
  if (timeline == null) {
    return const ThreadInspectableSummary(diffs: [], subagents: []);
  }
  final rev = timeline.revision;
  final entriesLen = timeline.entryCount;
  final permsLen = timeline.pendingPermissions.length;
  final cached = _inspectablesMemoExpando[timeline];
  if (cached != null &&
      cached.rev == rev &&
      cached.entriesLen == entriesLen &&
      cached.permsLen == permsLen) {
    return cached.summary;
  }
  final diffs = <DiffContent>[];
  final subagents = <TimelineEntry>[];
  for (final e in timeline.entries) {
    if (e.diffs.isNotEmpty) {
      diffs.addAll(e.diffs);
    }
    if (e.kind == TimelineEntryKind.toolCall && isSubagentEntry(e)) {
      subagents.add(e);
    }
  }
  String? planTitle;
  String? planMarkdown;
  for (final p in timeline.pendingPermissions) {
    if (p.diffs.isNotEmpty) {
      diffs.addAll(p.diffs);
    }
    if (p.isPlan &&
        p.description != null &&
        p.description!.trim().isNotEmpty) {
      planTitle = p.title;
      planMarkdown = p.description!.trim();
    }
  }
  final summary = ThreadInspectableSummary(
    diffs: diffs,
    subagents: subagents,
    activePlanTitle: planTitle,
    activePlanMarkdown: planMarkdown,
  );
  _inspectablesMemoExpando[timeline] = (
    rev: rev,
    entriesLen: entriesLen,
    permsLen: permsLen,
    summary: summary,
  );
  return summary;
}

/// Docked Right Companion Inspector pane (ADR 0009 §2.4).
///
/// Displays live Code Diffs, Subagent timelines, and Plan documents right beside
/// the Conversation + Composer on wide/foldable displays, with mode tabs and
/// primary actions placed along the **bottom edge** for effortless right-thumb
/// reach.
class CompanionInspectorPane extends StatefulWidget {
  const CompanionInspectorPane({
    super.key,
    required this.controller,
    required this.state,
    required this.strings,
    this.codeHighlightEnabled = true,
    required this.onStateChanged,
    required this.onClose,
  });

  final SessionController controller;
  final CompanionInspectorState state;
  final KiteonStrings strings;
  final bool codeHighlightEnabled;
  final ValueChanged<CompanionInspectorState> onStateChanged;
  final VoidCallback onClose;

  @override
  State<CompanionInspectorPane> createState() => _CompanionInspectorPaneState();
}

class _CompanionInspectorPaneState extends State<CompanionInspectorPane> {
  ({TimelineEntry entry, bool turnRunning})? _resolveLiveSubagent(
    TimelineEntry snapshot,
  ) {
    final timeline = widget.controller.timelineFor(widget.state.threadId);
    final thread = widget.controller.threadById(widget.state.threadId);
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
      if (e.id == snapshot.id ||
          e.seq == snapshot.seq ||
          (targetSubId != null &&
              targetSubId.isNotEmpty &&
              e.subagent?.id == targetSubId)) {
        return (entry: e, turnRunning: turnRunning);
      }
    }
    return null;
  }

  void _expandFullScreen(
    BuildContext context,
    ThreadInspectableSummary summary,
    ThreadTimelineState? timeline,
    ThreadSummary? thread,
  ) {
    final s = widget.strings;
    final st = widget.state;
    switch (st.tab) {
      case CompanionInspectorTab.diff:
        final wsDiffSupported = widget.controller.supportsWorkspaceDiffFor(thread);
        final targetKey = WorkspaceDiffController.targetKey(
          hostKey: widget.controller.activeHostKey,
          workspaceId: thread?.workspaceId,
          threadId: st.threadId,
        );
        if (wsDiffSupported &&
            widget.controller.workspaceDiffController.resolveEffectiveSource(
                  key: targetKey,
                  workspaceDiffSupported: true,
                ) ==
                WorkspaceDiffSource.workspace) {
          final selEntry =
              widget.controller.workspaceDiffController.selectedEntryFor(targetKey);
          final snap =
              widget.controller.workspaceDiffController.snapshotFor(targetKey);
          final entry = selEntry != null
              ? snap?.entries
                  .where((e) =>
                      e.path == selEntry.path && e.area == selEntry.area)
                  .firstOrNull
              : null;
          if (entry != null) {
            final fKey = WorkspaceDiffController.fileCacheKey(
              targetKey: targetKey,
              path: entry.path,
              area: entry.area,
            );
            final fRes =
                widget.controller.workspaceDiffController.fileDiffFor(fKey);
            if (fRes != null && fRes.isText && fRes.diff != null) {
              Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => DiffViewerPage(
                    diffs: [fRes.diff!],
                    strings: s,
                    initialPath: fRes.diff!.path,
                    subtitle: s.workspaceDiffReadOnlyHint,
                    codeHighlightEnabled: widget.codeHighlightEnabled,
                  ),
                ),
              );
              return;
            }
          }
          return;
        }
        if (!summary.hasDiffs) return;
        Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => DiffViewerPage(
              diffs: summary.diffs,
              strings: s,
              initialPath: st.selectedDiffPath,
              codeHighlightEnabled: widget.codeHighlightEnabled,
            ),
          ),
        );
        return;
      case CompanionInspectorTab.subagent:
        if (!summary.hasSubagents) return;
        final activeSub = summary.subagents
                .where((e) => e.id == st.selectedSubagentEntryId)
                .firstOrNull ??
            summary.subagents.last;
        final header = formatSubagentHeader(activeSub, s);
        final effectiveStatus =
            (timeline != null && !timeline.isCachedPreview)
                ? timeline.status
                : thread?.status;
        final turnRunning = effectiveStatus == 'running';
        final subStatus = activeSub.subagent?.status ?? activeSub.status;
        showModalBottomSheet<void>(
          context: context,
          isScrollControlled: true,
          showDragHandle: true,
          constraints: wideSheetConstraints(context),
          builder: (_) => SubagentDetailSheet(
            entry: activeSub,
            badge: header.badge,
            headline: header.headline,
            running: isToolRunningStatus(subStatus, turnRunning: turnRunning),
            failed: isToolFailedOrDenied(subStatus),
            strings: s,
            codeHighlightEnabled: widget.codeHighlightEnabled,
            liveListenable: widget.controller,
            liveResolver: _resolveLiveSubagent,
          ),
        );
        return;
      case CompanionInspectorTab.plan:
        final livePlanMd = timeline != null
            ? (summary.activePlanMarkdown ?? '')
            : (st.planMarkdown ?? '');
        final title = timeline != null
            ? (summary.activePlanTitle ?? s.inspectorTabPlan)
            : (st.planTitle ?? s.inspectorTabPlan);
        if (livePlanMd.trim().isEmpty) return;
        showModalBottomSheet<void>(
          context: context,
          isScrollControlled: true,
          showDragHandle: true,
          constraints: wideSheetConstraints(context),
          builder: (sheetCtx) {
            final c = sheetCtx.colors;
            return SafeArea(
              top: false,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.sizeOf(sheetCtx).height * 0.86,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 12, 8),
                      child: Row(
                        children: [
                          Icon(Icons.assignment_outlined,
                              size: 18, color: c.interactionAskForeground),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                  fontSize: AppType.uiBase,
                                  fontWeight: FontWeight.w700),
                            ),
                          ),
                          IconButton(
                            tooltip: s.close,
                            icon: const Icon(Icons.close, size: 19),
                            onPressed: () => Navigator.of(sheetCtx).pop(),
                          ),
                        ],
                      ),
                    ),
                    Divider(height: 1, color: c.border),
                    Flexible(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.all(16),
                        child: KiteonMarkdownView(
                          data: livePlanMd,
                          strings: s,
                          codeHighlightEnabled: widget.codeHighlightEnabled,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
        return;
      case CompanionInspectorTab.items:
        return;
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = widget.strings;
    final ctrl = widget.controller;
    final st = widget.state;

    return ListenableBuilder(
      listenable: Listenable.merge([ctrl, ctrl.workItemController]),
      builder: (context, _) {
        final timeline = ctrl.timelineFor(st.threadId);
        final thread = ctrl.threadById(st.threadId);
        final summary = summarizeThreadInspectables(timeline);
        final effectiveStatus =
            (timeline != null && !timeline.isCachedPreview)
                ? timeline.status
                : thread?.status;
        final turnRunning = effectiveStatus == 'running';

        final distinctDiffCount = summary.diffs
            .map((d) => normalizeToolFilePath(d.path))
            .where((p) => p.isNotEmpty)
            .toSet()
            .length;
        // Once the thread timeline is hydrated, reflect live pending Plan state
        // strictly so approving/rejecting a Plan immediately clears stale text.
        final hasLivePlan = timeline != null
            ? summary.hasPlan
            : (st.planMarkdown != null && st.planMarkdown!.trim().isNotEmpty);
        final planTitle = timeline != null
            ? (summary.activePlanTitle ?? s.inspectorTabPlan)
            : (st.planTitle ?? s.inspectorTabPlan);
        final planMarkdown = timeline != null
            ? (summary.activePlanMarkdown ?? '')
            : (st.planMarkdown ?? '');

        final supportsWorkItems = ctrl.supportsWorkItemsFor(thread);
        final showItemsTab = ctrl.showsWorkItemsPanelFor(thread) ||
            st.tab == CompanionInspectorTab.items;
        final workItemsNeedsCount = supportsWorkItems
            ? ctrl.workItemController.needsAttentionForWorkspace(thread?.workspaceId)
            : 0;
        final headerLabel = switch (st.tab) {
          CompanionInspectorTab.diff => distinctDiffCount > 0
              ? '${s.fullDiffTitle} ($distinctDiffCount)'
              : s.fullDiffTitle,
          CompanionInspectorTab.subagent => summary.subagents.isNotEmpty
              ? '${s.inspectorTabSubagent} (${summary.subagents.length})'
              : s.inspectorTabSubagent,
          CompanionInspectorTab.plan => planTitle,
          CompanionInspectorTab.items => workItemsNeedsCount > 0
              ? '${s.workItemsTitle} ($workItemsNeedsCount)'
              : s.workItemsTitle,
        };

        final canExpand = switch (st.tab) {
          CompanionInspectorTab.diff => (() {
              if (!ctrl.supportsWorkspaceDiffFor(thread)) {
                return summary.hasDiffs;
              }
              final tk = WorkspaceDiffController.targetKey(
                hostKey: ctrl.activeHostKey,
                workspaceId: thread?.workspaceId,
                threadId: st.threadId,
              );
              final src = ctrl.workspaceDiffController.resolveEffectiveSource(
                key: tk,
                workspaceDiffSupported: true,
              );
              if (src == WorkspaceDiffSource.session) return summary.hasDiffs;
              final sel = ctrl.workspaceDiffController.selectedEntryFor(tk);
              if (sel == null) return false;
              final fk = WorkspaceDiffController.fileCacheKey(
                targetKey: tk,
                path: sel.path,
                area: sel.area,
              );
              final fr = ctrl.workspaceDiffController.fileDiffFor(fk);
              return fr != null && fr.isText && fr.diff != null;
            })(),
          CompanionInspectorTab.subagent => summary.hasSubagents,
          CompanionInspectorTab.plan => hasLivePlan,
          CompanionInspectorTab.items => false,
        };

        Widget buildBody() {
          switch (st.tab) {
            case CompanionInspectorTab.diff:
              final wsDiffSupported = ctrl.supportsWorkspaceDiffFor(thread);
              if (wsDiffSupported) {
                return WorkspaceDiffInspectorBody(
                  controller: ctrl.workspaceDiffController,
                  targetKey: WorkspaceDiffController.targetKey(
                    hostKey: ctrl.activeHostKey,
                    workspaceId: thread?.workspaceId,
                    threadId: st.threadId,
                  ),
                  workspaceDiffSupported: true,
                  sessionDiffs: summary.diffs,
                  strings: s,
                  workspaceId: thread?.workspaceId,
                  threadId: st.threadId,
                  initialSessionPath: st.selectedDiffPath,
                  codeHighlightEnabled: widget.codeHighlightEnabled,
                  onSelectedSessionPathChanged: (nextPath) {
                    if (nextPath != st.selectedDiffPath) {
                      widget.onStateChanged(
                          st.copyWith(selectedDiffPath: nextPath));
                    }
                  },
                );
              }
              return CompactDiffInspectorView(
                diffs: summary.diffs,
                strings: s,
                initialPath: st.selectedDiffPath,
                codeHighlightEnabled: widget.codeHighlightEnabled,
                onSelectedPathChanged: (nextPath) {
                  if (nextPath != st.selectedDiffPath) {
                    widget.onStateChanged(
                        st.copyWith(selectedDiffPath: nextPath));
                  }
                },
              );
            case CompanionInspectorTab.subagent:
              if (!summary.hasSubagents) {
                return Center(
                  child: Padding(
                    padding: const EdgeInsets.all(20),
                    child: Text(
                      s.inspectorNoSubagents,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                          color: c.foregroundSubtle, fontSize: AppType.uiSm),
                    ),
                  ),
                );
              }
              final activeSub = summary.subagents
                      .where((e) => e.id == st.selectedSubagentEntryId)
                      .firstOrNull ??
                  summary.subagents.last;
              final header = formatSubagentHeader(activeSub, s);
              final subStatus = activeSub.subagent?.status ?? activeSub.status;
              final textScale =
                  MediaQuery.textScalerOf(context).scale(1.0).clamp(1.0, 2.0);
              final stripHeight = math.max(34.0, 14.0 + 18.0 * textScale);

              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (summary.subagents.length > 1)
                    Container(
                      height: stripHeight + 10,
                      decoration: BoxDecoration(
                        color: c.surface,
                        border:
                            Border(bottom: BorderSide(color: c.borderFaint)),
                      ),
                      child: ListView.separated(
                        scrollDirection: Axis.horizontal,
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 5),
                        itemCount: summary.subagents.length,
                        separatorBuilder: (_, __) => const SizedBox(width: 6),
                        itemBuilder: (context, idx) {
                          final item = summary.subagents[idx];
                          final itemHeader = formatSubagentHeader(item, s);
                          final isSelected = item.id == activeSub.id;
                          final itemStatus = item.subagent?.status ?? item.status;
                          final itemRunning = isToolRunningStatus(itemStatus,
                              turnRunning: turnRunning);
                          return Material(
                            color: isSelected ? c.card : Colors.transparent,
                            borderRadius: BorderRadius.circular(AppRadius.sm),
                            child: InkWell(
                              key: Key('inspector_subagent_chip_${item.id}'),
                              borderRadius: BorderRadius.circular(AppRadius.sm),
                              onTap: () => widget.onStateChanged(
                                st.copyWith(selectedSubagentEntryId: item.id),
                              ),
                              child: Container(
                                constraints:
                                    const BoxConstraints(maxWidth: 168),
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 8, vertical: 4),
                                alignment: Alignment.center,
                                decoration: BoxDecoration(
                                  borderRadius:
                                      BorderRadius.circular(AppRadius.sm),
                                  border: Border.all(
                                    color: isSelected
                                        ? c.brandAccent
                                        : c.borderFaint,
                                  ),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if (itemRunning) ...[
                                      RunningPulseDot(
                                          color: c.running, size: 7),
                                      const SizedBox(width: 5),
                                    ],
                                    Flexible(
                                      child: Text(
                                        itemHeader.headline,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: AppType.uiXs,
                                          fontWeight: isSelected
                                              ? FontWeight.w700
                                              : FontWeight.w500,
                                          color: c.foreground,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  Expanded(
                    child: SubagentDetailSheet(
                      entry: activeSub,
                      badge: header.badge,
                      headline: header.headline,
                      running: isToolRunningStatus(subStatus,
                          turnRunning: turnRunning),
                      failed: isToolFailedOrDenied(subStatus),
                      strings: s,
                      codeHighlightEnabled: widget.codeHighlightEnabled,
                      liveListenable: ctrl,
                      liveResolver: _resolveLiveSubagent,
                      embedded: true,
                    ),
                  ),
                ],
              );
            case CompanionInspectorTab.plan:
              if (!hasLivePlan) {
                return Center(
                  child: Padding(
                    padding: const EdgeInsets.all(20),
                    child: Text(
                      s.inspectorNoPlan,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                          color: c.foregroundSubtle, fontSize: AppType.uiSm),
                    ),
                  ),
                );
              }
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 12, vertical: 6),
                    decoration: BoxDecoration(
                      color: c.interactionAskForeground
                          .withValues(alpha: AppAlpha.faint),
                      border: Border(bottom: BorderSide(color: c.borderFaint)),
                    ),
                    child: Row(
                      children: [
                        Icon(Icons.assignment_outlined,
                            size: 14, color: c.interactionAskForeground),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            s.inspectorPlanApprovalHint,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: AppType.uiXs,
                              color: c.interactionAskForeground,
                            ),
                          ),
                        ),
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          constraints: const BoxConstraints(
                              minWidth: 30, minHeight: 30),
                          padding: EdgeInsets.zero,
                          tooltip: s.copyOutputTooltip,
                          icon: Icon(Icons.copy_outlined,
                              size: 15, color: c.interactionAskForeground),
                          onPressed: () {
                            unawaited(
                              Clipboard.setData(
                                      ClipboardData(text: planMarkdown))
                                  .catchError((Object _) {}),
                            );
                            ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                              SnackBar(
                                content: Text(s.outputCopied),
                                duration: const Duration(seconds: 2),
                              ),
                            );
                          },
                        ),
                      ],
                    ),
                  ),
                  Expanded(
                    child: SingleChildScrollView(
                      key: const Key('inspector_plan_scroll'),
                      padding: const EdgeInsets.all(14),
                      child: KiteonMarkdownView(
                        data: planMarkdown,
                        strings: s,
                        codeHighlightEnabled: widget.codeHighlightEnabled,
                      ),
                    ),
                  ),
                ],
              );
            case CompanionInspectorTab.items:
              final wsId = thread?.workspaceId ?? '';
              if (!supportsWorkItems || wsId.isEmpty) {
                return Center(
                  child: Padding(
                    padding: const EdgeInsets.all(20),
                    child: Text(
                      s.workItemsUnsupported,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: c.foregroundSubtle,
                        fontSize: AppType.uiSm,
                      ),
                    ),
                  ),
                );
              }
              if (st.selectedWorkItemRef != null &&
                  st.selectedWorkItemRef!.isNotEmpty) {
                return WorkItemDetailBody(
                  controller: ctrl.workItemController,
                  strings: s,
                  codeHighlightEnabled: widget.codeHighlightEnabled,
                  onBackToList: () {
                    ctrl.workItemController.clearActiveDetail();
                    widget.onStateChanged(st.copyWith(clearWorkItemRef: true));
                  },
                  onOpenThread: (tid) => unawaited(ctrl.selectThread(tid)),
                  onOpenWorkItem: (numRef) {
                    unawaited(ctrl.workItemController.openItem(
                      itemRef: numRef,
                      workspaceId: wsId,
                      threadId: st.threadId,
                      force: true,
                    ));
                    widget.onStateChanged(
                      st.copyWith(selectedWorkItemRef: numRef),
                    );
                  },
                );
              }
              return WorkItemListView(
                controller: ctrl.workItemController,
                workspaceId: wsId,
                threadId: st.threadId,
                strings: s,
                onSelectItem: (item) {
                  unawaited(ctrl.workItemController.openItem(
                    itemRef: item.itemId,
                    workspaceId: wsId,
                    threadId: st.threadId,
                    force: true,
                  ));
                  widget.onStateChanged(
                    st.copyWith(selectedWorkItemRef: item.itemId),
                  );
                },
              );
          }
        }

        final anySubagentRunning = summary.subagents.any((e) =>
            isToolRunningStatus(e.subagent?.status ?? e.status,
                turnRunning: turnRunning));

        return ColoredBox(
          key: const Key('companion_inspector_pane'),
          color: c.background,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Slim read-only context header (swipe right on header to dismiss).
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onHorizontalDragEnd: (d) {
                  if ((d.primaryVelocity ?? 0.0) > 320.0) {
                    widget.onClose();
                  }
                },
                child: Container(
                  constraints: const BoxConstraints(minHeight: 44),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  decoration: BoxDecoration(
                    color: c.header,
                    border: Border(bottom: BorderSide(color: c.border)),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        switch (st.tab) {
                          CompanionInspectorTab.diff =>
                            Icons.difference_outlined,
                          CompanionInspectorTab.subagent =>
                            Icons.hub_outlined,
                          CompanionInspectorTab.plan =>
                            Icons.assignment_outlined,
                          CompanionInspectorTab.items =>
                            Icons.checklist_rounded,
                        },
                        size: 16,
                        color: c.brandAccentBright,
                      ),
                      const SizedBox(width: 7),
                      Expanded(
                        child: Text(
                          headerLabel,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: AppType.uiCaption,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              Expanded(child: buildBody()),
              // Bottom thumb control bar (ADR 0009 §2.4): tabs & primary actions
              // anchored at the bottom for effortless right-thumb ergonomics.
              SafeArea(
                top: false,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onHorizontalDragEnd: (d) {
                    if ((d.primaryVelocity ?? 0.0) > 320.0) {
                      widget.onClose();
                    }
                  },
                  child: Container(
                    key: const Key('companion_inspector_bottom_bar'),
                    padding: const EdgeInsets.fromLTRB(6, 6, 6, 8),
                    decoration: BoxDecoration(
                      color: c.header,
                      border: Border(top: BorderSide(color: c.border)),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                _InspectorBottomTabPill(
                                  key: const Key('inspector_tab_diff'),
                                  label: s.inspectorTabDiff,
                                  count: distinctDiffCount > 0
                                      ? distinctDiffCount
                                      : null,
                                  icon: Icons.difference_outlined,
                                  selected: st.tab == CompanionInspectorTab.diff,
                                  onTap: () => widget.onStateChanged(
                                    st.copyWith(
                                        tab: CompanionInspectorTab.diff),
                                  ),
                                ),
                                const SizedBox(width: 3),
                                _InspectorBottomTabPill(
                                  key: const Key('inspector_tab_subagent'),
                                  label: s.inspectorTabSubagent,
                                  count: summary.subagents.isNotEmpty
                                      ? summary.subagents.length
                                      : null,
                                  runningDot: anySubagentRunning,
                                  icon: Icons.hub_outlined,
                                  selected:
                                      st.tab == CompanionInspectorTab.subagent,
                                  onTap: () => widget.onStateChanged(
                                    st.copyWith(
                                        tab: CompanionInspectorTab.subagent),
                                  ),
                                ),
                                const SizedBox(width: 3),
                                _InspectorBottomTabPill(
                                  key: const Key('inspector_tab_plan'),
                                  label: s.inspectorTabPlan,
                                  dotAccent: hasLivePlan,
                                  icon: Icons.assignment_outlined,
                                  selected: st.tab == CompanionInspectorTab.plan,
                                  onTap: () => widget.onStateChanged(
                                    st.copyWith(
                                        tab: CompanionInspectorTab.plan),
                                  ),
                                ),
                                if (showItemsTab) ...[
                                  const SizedBox(width: 3),
                                  _InspectorBottomTabPill(
                                    key: const Key('inspector_tab_items'),
                                    label: s.workItemsTitle,
                                    count: workItemsNeedsCount > 0
                                        ? workItemsNeedsCount
                                        : null,
                                    dotAccent: workItemsNeedsCount > 0,
                                    icon: Icons.checklist_rounded,
                                    selected:
                                        st.tab == CompanionInspectorTab.items,
                                    onTap: () {
                                      final wsId = thread?.workspaceId;
                                      if (wsId != null && wsId.isNotEmpty) {
                                        unawaited(ctrl.workItemController
                                            .markOpened(workspaceId: wsId));
                                      }
                                      widget.onStateChanged(
                                        st.copyWith(
                                            tab: CompanionInspectorTab.items),
                                      );
                                    },
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(width: 4),
                        IconButton(
                          key: const Key('inspector_expand_fullscreen_btn'),
                          style: IconButton.styleFrom(
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            minimumSize: const Size(30, 32),
                            padding: EdgeInsets.zero,
                          ),
                          constraints: const BoxConstraints(
                              minWidth: 30, minHeight: 32),
                          tooltip: s.inspectorExpandTooltip,
                          icon: Icon(
                            Icons.open_in_full,
                            size: 16,
                            color: canExpand
                                ? c.foregroundSubtle
                                : c.foregroundSubtlest,
                          ),
                          onPressed: canExpand
                              ? () => _expandFullScreen(
                                  context, summary, timeline, thread)
                              : null,
                        ),
                        const SizedBox(width: 4),
                        IconButton(
                          key: const Key('inspector_close_btn'),
                          style: IconButton.styleFrom(
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            minimumSize: const Size(30, 32),
                            padding: EdgeInsets.zero,
                          ),
                          constraints: const BoxConstraints(
                              minWidth: 30, minHeight: 32),
                          tooltip: s.inspectorCloseTooltip,
                          icon: Icon(Icons.close,
                              size: 17, color: c.foregroundSubtle),
                          onPressed: widget.onClose,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _InspectorBottomTabPill extends StatelessWidget {
  const _InspectorBottomTabPill({
    super.key,
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
    this.count,
    this.runningDot = false,
    this.dotAccent = false,
  });

  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;
  final int? count;
  final bool runningDot;
  final bool dotAccent;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      child: Material(
        color: selected
            ? c.brandAccent.withValues(alpha: AppAlpha.light)
            : c.surface,
        borderRadius: BorderRadius.circular(AppRadius.pill),
        child: InkWell(
          borderRadius: BorderRadius.circular(AppRadius.pill),
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(AppRadius.pill),
              border: Border.all(
                color: selected ? c.brandAccent : c.borderFaint,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (runningDot) ...[
                  RunningPulseDot(color: c.running, size: 6),
                  const SizedBox(width: 3),
                ] else ...[
                  Icon(
                    icon,
                    size: 12,
                    color: selected ? c.brandAccentBright : c.foregroundSubtle,
                  ),
                  const SizedBox(width: 2),
                ],
                Text(
                  label,
                  style: TextStyle(
                    fontSize: AppType.uiXs,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    color: selected ? c.brandAccentBright : c.foregroundSubtle,
                  ),
                ),
                if (count != null) ...[
                  const SizedBox(width: 3),
                  Text(
                    '$count',
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w600,
                      color:
                          selected ? c.brandAccentBright : c.foregroundSubtlest,
                    ),
                  ),
                ] else if (dotAccent) ...[
                  const SizedBox(width: 3),
                  Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      color: c.interactionAskForeground,
                      shape: BoxShape.circle,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

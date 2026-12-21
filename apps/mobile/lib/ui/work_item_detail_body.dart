import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/work_item_controller.dart';
import 'markdown_view.dart';
import 'work_item_activity_widgets.dart';
import 'work_item_attachment_sheet.dart';
import 'work_item_decision_card.dart';
import 'work_item_detail_chrome.dart';
import 'work_item_list_view.dart';

/// Reusable WorkItem detail body mounted inside both `WorkItemDetailSheet`
/// (narrow `< 600dp`) and `CompanionInspectorPane` (unfolded `>= 600dp`).
class WorkItemDetailBody extends StatefulWidget {
  const WorkItemDetailBody({
    super.key,
    required this.controller,
    required this.strings,
    required this.onBackToList,
    this.onOpenThread,
    this.onOpenWorkItem,
    this.codeHighlightEnabled = true,
  });

  final WorkItemController controller;
  final KiteonStrings strings;
  final VoidCallback onBackToList;
  final ValueChanged<String>? onOpenThread;
  final void Function(String itemNumber)? onOpenWorkItem;
  final bool codeHighlightEnabled;

  @override
  State<WorkItemDetailBody> createState() => _WorkItemDetailBodyState();
}

class _WorkItemDetailBodyState extends State<WorkItemDetailBody> {
  bool _descExpanded = false;
  String? _lastItemId;
  final TextEditingController _commentCtrl = TextEditingController();
  String? _syncedDraftKey;

  @override
  void dispose() {
    _commentCtrl.dispose();
    super.dispose();
  }

  void _syncCommentDraft(WorkItemDetail detail) {
    final promptId = detail.activePrompt?.promptId;
    final key = '${detail.summary.itemId}|${promptId ?? ''}';
    if (_syncedDraftKey == key) return;
    _syncedDraftKey = key;
    final nextText = widget.controller
        .plainDraftForItem(detail.summary.itemId, promptId: promptId);
    if (_commentCtrl.text != nextText) _commentCtrl.text = nextText;
  }

  void _openAttachment(WorkItemDetail detail, WorkItemAttachmentRef att) {
    unawaited(showWorkItemAttachmentSheet(
      context: context,
      controller: widget.controller,
      itemId: detail.summary.itemId,
      attachment: att,
      strings: widget.strings,
      workspaceId: detail.summary.workspaceId,
      codeHighlightEnabled: widget.codeHighlightEnabled,
    ));
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = widget.strings;
    final ctrl = widget.controller;
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return ListenableBuilder(
      listenable: ctrl,
      builder: (context, _) {
        final detail = ctrl.activeDetail;
        final loading = ctrl.loadingDetail;
        final error = ctrl.detailError;

        if (loading && detail == null) {
          return Column(
            key: const Key('work_item_detail_body'),
            children: [
              WorkItemDetailTopBar(strings: s, onBack: widget.onBackToList),
              const Expanded(child: Center(child: CircularProgressIndicator())),
            ],
          );
        }

        if (detail == null) {
          return Column(
            key: const Key('work_item_detail_body'),
            children: [
              WorkItemDetailTopBar(strings: s, onBack: widget.onBackToList),
              Expanded(
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          error ?? s.workItemsErrorLoad,
                          textAlign: TextAlign.center,
                          style: TextStyle(color: c.destructive),
                        ),
                        if (ctrl.activeItemRef != null) ...[
                          const SizedBox(height: 12),
                          OutlinedButton(
                            onPressed: () => unawaited(ctrl.openItem(
                              itemRef: ctrl.activeItemRef!,
                              force: true,
                            )),
                            child: Text(s.workItemsRetry),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ],
          );
        }

        _syncCommentDraft(detail);
        final summary = detail.summary;
        if (_lastItemId != summary.itemId) {
          _lastItemId = summary.itemId;
          _descExpanded = false;
        }
        final prompt = detail.activePrompt;
        final draft = prompt != null
            ? ctrl.draftFor(summary.itemId, prompt.promptId)
            : null;
        final showDecisionExpanded =
            prompt != null && !(draft!.collapsedForLater);
        final showCommentComposer = (prompt == null &&
                (detail.capabilities.canReplyToPrompt ||
                    detail.capabilities.supportsPlainComment)) ||
            (prompt != null &&
                (draft?.collapsedForLater ?? false) &&
                detail.capabilities.supportsPlainComment);
        final listItems = ctrl.orderedItemsForActiveWorkspace();
        final itemIdx = ctrl.activeItemIndex();
        final sortedLinks = sortWorkItemLinks(detail.links);
        final desc = detail.description?.trim() ?? '';
        final showExpandDesc = desc.length > 140 || desc.split('\n').length > 3;

        return LayoutBuilder(
          builder: (context, constraints) {
            final availH = constraints.maxHeight.isFinite
                ? constraints.maxHeight
                : MediaQuery.sizeOf(context).height;
            final baseMax = MediaQuery.sizeOf(context).height * 0.55;
            final roomMax = (availH - 52).clamp(140.0, double.infinity);
            var cardMaxH = math.min(baseMax, roomMax);
            if (availH < 480) {
              cardMaxH = math.min(cardMaxH, (availH * 0.68).clamp(140.0, availH));
            }
            return Column(
          key: const Key('work_item_detail_body'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            WorkItemDetailTopBar(
              strings: s,
              number: summary.number,
              status: summary.status,
              itemIndex: itemIdx,
              totalCount: listItems.length,
              onBack: widget.onBackToList,
              onPrev: itemIdx > 0 ? () => unawaited(ctrl.stepItem(-1)) : null,
              onNext: (itemIdx >= 0 && itemIdx < listItems.length - 1)
                  ? () => unawaited(ctrl.stepItem(1))
                  : null,
            ),
            if (loading)
              LinearProgressIndicator(
                minHeight: 2,
                backgroundColor: c.borderFaint,
                valueColor: AlwaysStoppedAnimation<Color>(c.brandAccentBright),
              ),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
                children: [
                  Text(
                    summary.title,
                    style: TextStyle(
                      fontSize: AppType.uiLg,
                      fontWeight: FontWeight.w700,
                      color: c.foreground,
                      height: 1.3,
                    ),
                  ),
                  if (summary.snoozedUntil != null) ...[
                    const SizedBox(height: 6),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 3),
                        decoration: BoxDecoration(
                          color: c.surface,
                          borderRadius: BorderRadius.circular(AppRadius.pill),
                          border: Border.all(color: c.border),
                        ),
                        child: Text(
                          '${s.workItemsSnoozed} · ${formatWorkItemTimestamp(summary.snoozedUntil!)}',
                          style: TextStyle(
                            fontSize: AppType.uiXs,
                            color: c.foregroundSubtle,
                          ),
                        ),
                      ),
                    ),
                  ],
                  if (summary.status == WorkItemStatus.waiting &&
                      summary.waitReason != null &&
                      summary.waitReason!.trim().isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 7),
                      decoration: BoxDecoration(
                        color: c.warning.withValues(alpha: isDark ? 0.12 : 0.07),
                        borderRadius: BorderRadius.circular(AppRadius.sm),
                        border:
                            Border.all(color: c.warning.withValues(alpha: 0.28)),
                      ),
                      child: Text(
                        summary.waitReason!.trim(),
                        style: TextStyle(fontSize: AppType.uiSm, color: c.warning),
                      ),
                    ),
                  ],
                  if (detail.closeNote != null &&
                      detail.closeNote!.trim().isNotEmpty) ...[
                    const SizedBox(height: 8),
                    WorkItemMetaCallout(
                      title: s.workItemsCloseNote,
                      body: detail.closeNote!.trim(),
                    ),
                  ],
                  if (desc.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    if (_descExpanded || !showExpandDesc)
                      KiteonMarkdownView(
                        data: desc,
                        strings: s,
                        codeHighlightEnabled: widget.codeHighlightEnabled,
                        onOpenWorkItem: widget.onOpenWorkItem,
                      )
                    else
                      Text(
                        desc,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: AppType.uiCaption,
                          color: c.foregroundSubtle,
                          height: 1.45,
                        ),
                      ),
                    if (showExpandDesc)
                      Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton(
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: EdgeInsets.zero,
                            minimumSize: const Size(0, 26),
                          ),
                          onPressed: () =>
                              setState(() => _descExpanded = !_descExpanded),
                          child: Text(
                            _descExpanded
                                ? s.workItemsShowLess
                                : s.workItemsShowMore,
                            style: const TextStyle(fontSize: AppType.uiXs),
                          ),
                        ),
                      ),
                  ],
                  if (detail.doneMeans != null &&
                      detail.doneMeans!.trim().isNotEmpty) ...[
                    const SizedBox(height: 10),
                    WorkItemMetaCallout(
                      title: s.workItemsDoneMeans,
                      body: detail.doneMeans!.trim(),
                    ),
                  ],
                  if (sortedLinks.isNotEmpty) ...[
                    const SizedBox(height: 14),
                    Text(
                      s.workItemsLinks,
                      style: TextStyle(
                        fontSize: AppType.uiXs,
                        fontWeight: FontWeight.w700,
                        color: c.foregroundSubtle,
                      ),
                    ),
                    const SizedBox(height: 6),
                    for (final link in sortedLinks)
                      WorkItemLinkTile(
                        link: link,
                        strings: s,
                        onOpenThread: widget.onOpenThread,
                        onOpenFile: (att) => _openAttachment(detail, att),
                      ),
                  ],
                  const SizedBox(height: 14),
                  Text(
                    s.workItemsActivity,
                    style: TextStyle(
                      fontSize: AppType.uiXs,
                      fontWeight: FontWeight.w700,
                      color: c.foregroundSubtle,
                    ),
                  ),
                  const SizedBox(height: 6),
                  if (ctrl.paginationError != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Text(
                        ctrl.paginationError!,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: AppType.uiXs,
                          color: c.destructive,
                        ),
                      ),
                    ),
                  if (detail.earlierCursor != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: OutlinedButton(
                        key: const Key('work_item_load_earlier_btn'),
                        onPressed: ctrl.loadingEarlierEvents
                            ? null
                            : () => unawaited(ctrl.loadEarlierEvents()),
                        child: Text(s.workItemsLoadEarlier),
                      ),
                    ),
                  for (final ev in detail.events)
                    WorkItemEventRow(
                      event: ev,
                      strings: s,
                      codeHighlightEnabled: widget.codeHighlightEnabled,
                      onOpenWorkItem: widget.onOpenWorkItem,
                      onOpenAttachment: (att) => _openAttachment(detail, att),
                    ),
                ],
              ),
            ),
            if (prompt != null && draft != null)
              WorkItemDecisionCard(
                itemId: summary.itemId,
                prompt: prompt,
                capabilities: detail.capabilities,
                draft: draft,
                strings: s,
                submitting: ctrl.submitting,
                submitError: showDecisionExpanded ? ctrl.submitError : null,
                conflictNotice: ctrl.conflictNotice,
                maxHeight: cardMaxH,
                codeHighlightEnabled: widget.codeHighlightEnabled,
                onDraftChanged: ctrl.notifyDraftChanged,
                onSubmit: () => unawaited(ctrl.submitPromptAnswer(
                  itemId: summary.itemId,
                  prompt: prompt,
                  workspaceId: summary.workspaceId,
                  conflictFallbackText: s.workItemsConflictReloaded,
                )),
              ),
            if (showCommentComposer && !showDecisionExpanded && ctrl.submitError != null)
              Container(
                key: const Key('work_item_comment_error_banner'),
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                color: c.destructive.withValues(alpha: isDark ? 0.10 : 0.08),
                child: Text(
                  ctrl.submitError!,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: AppType.uiXs,
                    color: isDark ? const Color(0xFFFF9A9A) : c.destructive,
                  ),
                ),
              ),
            if (showCommentComposer)
              WorkItemPlainCommentBar(
                controller: _commentCtrl,
                strings: s,
                submitting: ctrl.submitting,
                hasCollapsedPrompt: prompt != null,
                onChanged: (v) => ctrl.setPlainDraftForItem(
                  summary.itemId,
                  v,
                  promptId: prompt?.promptId,
                ),
                onSend: () async {
                  final ok = await ctrl.submitPlainComment(
                    itemId: summary.itemId,
                    text: _commentCtrl.text,
                    workspaceId: summary.workspaceId,
                    activePromptId: prompt?.promptId,
                  );
                  if (ok && mounted) _commentCtrl.clear();
                },
              ),
          ],
        );
          },
        );
      },
    );
  }
}

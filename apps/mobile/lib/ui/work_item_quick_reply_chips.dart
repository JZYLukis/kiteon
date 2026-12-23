import 'dart:async';

import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/work_item_controller.dart';
import 'work_item_status_widgets.dart';

/// Inline 1-tap quick-reply chips mounted under `Needs you` rows in
/// [WorkItemListView]. Strictly limited to single-question, single-select
/// prompts when `capabilities.canReplyToPrompt == true`. Always performs a
/// `getWorkItem` freshness check before submitting with a deterministic key.
class WorkItemQuickReplyChips extends StatefulWidget {
  const WorkItemQuickReplyChips({
    super.key,
    required this.item,
    required this.controller,
    required this.strings,
    required this.capabilities,
    required this.onOpenDetail,
  });

  final WorkItemSummary item;
  final WorkItemController controller;
  final KiteonStrings strings;
  final WorkItemCapabilities? capabilities;
  final ValueChanged<WorkItemSummary> onOpenDetail;

  static bool supportsInlineChoices({
    required WorkItemSummary item,
    required WorkItemCapabilities? capabilities,
  }) {
    final prompt = item.quickPrompt;
    return (capabilities?.canReplyToPrompt ?? false) &&
        item.status == WorkItemStatus.needsAttention &&
        prompt != null &&
        prompt.questions.length == 1 &&
        !prompt.questions.first.multi &&
        prompt.questions.first.options.isNotEmpty;
  }

  @override
  State<WorkItemQuickReplyChips> createState() =>
      _WorkItemQuickReplyChipsState();
}

class _WorkItemQuickReplyChipsState extends State<WorkItemQuickReplyChips> {
  String? _sendingLabel;
  String? _repliedLabel;
  String? _error;

  @override
  void didUpdateWidget(covariant WorkItemQuickReplyChips oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.item.itemId != widget.item.itemId ||
        oldWidget.item.quickPrompt?.promptId !=
            widget.item.quickPrompt?.promptId) {
      _sendingLabel = null;
      _repliedLabel = null;
      _error = null;
    }
  }

  Future<void> _handleQuickTap(int optIndex, String label) async {
    final prompt = widget.item.quickPrompt;
    final targetItemId = widget.item.itemId;
    if (_sendingLabel != null || prompt == null) return;
    setState(() {
      _sendingLabel = label;
      _error = null;
    });
    final ctrl = widget.controller;
    final s = widget.strings;
    try {
      final fresh = await ctrl.getWorkItemFn(
        itemRef: targetItemId,
        workspaceId: widget.item.workspaceId,
      );
      if (!mounted || widget.item.itemId != targetItemId) return;
      final freshPrompt = fresh.activePrompt;
      final isStillValidSingleSelect =
          fresh.summary.status == WorkItemStatus.needsAttention &&
              freshPrompt != null &&
              freshPrompt.promptId == prompt.promptId &&
              freshPrompt.questions.length == 1 &&
              !freshPrompt.questions.first.multi &&
              freshPrompt.questions.first.options.any((o) => o.label == label);
      if (!isStillValidSingleSelect) {
        setState(() => _sendingLabel = null);
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(
            content: Text(s.quickReplyStaleOpened),
            duration: const Duration(seconds: 2),
          ),
        );
        widget.onOpenDetail(fresh.summary);
        return;
      }
      final reqId = 'needs-you:${prompt.promptId}:$optIndex';
      await ctrl.replyWorkItemFn(
        itemId: targetItemId,
        text: label,
        workspaceId: widget.item.workspaceId,
        promptId: prompt.promptId,
        plainComment: false,
        clientRequestId: reqId,
      );
      if (!mounted || widget.item.itemId != targetItemId) return;
      setState(() {
        _sendingLabel = null;
        _repliedLabel = label;
      });
      final wsId = widget.item.workspaceId;
      if (wsId != null && wsId.isNotEmpty) {
        unawaited(ctrl.loadList(workspaceId: wsId, force: true, silent: true));
      }
    } on KiteonClientException catch (e) {
      if (!mounted || widget.item.itemId != targetItemId) return;
      setState(() => _sendingLabel = null);
      if (e.code == kWorkItemChangedErrorCode) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(
            content: Text(s.quickReplyStaleOpened),
            duration: const Duration(seconds: 2),
          ),
        );
        widget.onOpenDetail(widget.item);
      } else {
        setState(() => _error = e.message);
      }
    } catch (err) {
      if (!mounted || widget.item.itemId != targetItemId) return;
      setState(() {
        _sendingLabel = null;
        _error = err.toString();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final s = widget.strings;
    final item = widget.item;
    if (!item.needsAttention) return const SizedBox.shrink();

    if (_repliedLabel != null) {
      return Padding(
        padding: const EdgeInsets.only(top: 6),
        child: Text(
          s.quickReplySent(_repliedLabel!),
          style: TextStyle(
            fontSize: AppType.uiXs,
            fontWeight: FontWeight.w600,
            color: workItemSuccessTextColor(c, isDark),
          ),
        ),
      );
    }

    if (_sendingLabel != null) {
      return Padding(
        padding: const EdgeInsets.only(top: 6),
        child: Row(
          children: [
            SizedBox(
              width: 12,
              height: 12,
              child: CircularProgressIndicator(
                strokeWidth: 1.8,
                color: c.brandAccentBright,
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                s.quickReplySending(_sendingLabel!),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: AppType.uiXs,
                  color: c.foregroundSubtle,
                ),
              ),
            ),
          ],
        ),
      );
    }

    final canInline = WorkItemQuickReplyChips.supportsInlineChoices(
      item: item,
      capabilities: widget.capabilities,
    );

    if (!canInline) {
      return Padding(
        padding: const EdgeInsets.only(top: 6),
        child: Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            ActionChip(
              key: Key('work_item_quick_answer_${item.number}'),
              visualDensity: VisualDensity.compact,
              label: Text(
                s.quickReplyAnswerAction,
                style: TextStyle(
                  fontSize: AppType.uiXs,
                  fontWeight: FontWeight.w600,
                  color: isDark ? c.brandAccentBright : c.brandAccent,
                ),
              ),
              side: BorderSide(color: c.brandAccent.withValues(alpha: 0.45)),
              backgroundColor: isDark ? c.surface : c.card,
              onPressed: () => widget.onOpenDetail(item),
            ),
          ],
        ),
      );
    }

    final options = item.quickPrompt!.questions.first.options;
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (var i = 0; i < options.length; i++)
                ActionChip(
                  key: Key('work_item_quick_opt_${item.number}_$i'),
                  materialTapTargetSize: MaterialTapTargetSize.padded,
                  label: Text(
                    options[i].label,
                    style: TextStyle(
                      fontSize: AppType.uiXs,
                      fontWeight: options[i].recommended
                          ? FontWeight.w700
                          : FontWeight.w500,
                      color: options[i].recommended
                          ? c.brandAccentBright
                          : c.foreground,
                    ),
                  ),
                  side: BorderSide(
                    color: options[i].recommended
                        ? c.brandAccent
                        : c.border,
                  ),
                  backgroundColor: options[i].recommended ? c.accent : c.card,
                  onPressed: () =>
                      unawaited(_handleQuickTap(i, options[i].label)),
                ),
              ActionChip(
                key: Key('work_item_quick_other_${item.number}'),
                materialTapTargetSize: MaterialTapTargetSize.padded,
                label: Text(
                  s.workItemsOtherOption,
                  style: TextStyle(
                    fontSize: AppType.uiXs,
                    color: c.foregroundSubtle,
                  ),
                ),
                side: BorderSide(color: c.borderFaint),
                backgroundColor: c.surface,
                onPressed: () => widget.onOpenDetail(item),
              ),
            ],
          ),
          if (_error != null) ...[
            const SizedBox(height: 4),
            Text(
              _error!,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: AppType.uiXs, color: c.destructive),
            ),
          ],
        ],
      ),
    );
  }
}

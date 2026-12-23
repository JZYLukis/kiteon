import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/work_item_controller.dart';
import 'markdown_view.dart';
import 'work_item_decision_tiles.dart';

/// Bottom-docked `Needs you` structured decision card (max 55% height with
/// scrollable interior so the item timeline remains readable above).
/// Uses select-then-submit for both single- and multi-select questions.
class WorkItemDecisionCard extends StatefulWidget {
  const WorkItemDecisionCard({
    super.key,
    required this.itemId,
    required this.prompt,
    required this.capabilities,
    required this.draft,
    required this.strings,
    required this.submitting,
    required this.onDraftChanged,
    required this.onSubmit,
    this.submitError,
    this.conflictNotice,
    this.maxHeight,
    this.codeHighlightEnabled = true,
  });

  final String itemId;
  final WorkItemDecisionPrompt prompt;
  final WorkItemCapabilities capabilities;
  final WorkItemPromptDraft draft;
  final KiteonStrings strings;
  final bool submitting;
  final VoidCallback onDraftChanged;
  final VoidCallback onSubmit;
  final String? submitError;
  final String? conflictNotice;
  final double? maxHeight;
  final bool codeHighlightEnabled;

  @override
  State<WorkItemDecisionCard> createState() => _WorkItemDecisionCardState();
}

class _WorkItemDecisionCardState extends State<WorkItemDecisionCard> {
  final Map<int, TextEditingController> _otherCtrls = {};
  final Map<int, FocusNode> _otherFocus = {};
  late final TextEditingController _freeTextCtrl;

  @override
  void initState() {
    super.initState();
    _freeTextCtrl = TextEditingController(text: widget.draft.freeTextAnswer);
  }

  @override
  void didUpdateWidget(covariant WorkItemDecisionCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.draft != widget.draft ||
        oldWidget.prompt.promptId != widget.prompt.promptId) {
      if (_freeTextCtrl.text != widget.draft.freeTextAnswer) {
        _freeTextCtrl.text = widget.draft.freeTextAnswer;
      }
      for (final e in _otherCtrls.entries) {
        final next = widget.draft.otherTextByQuestion[e.key] ?? '';
        if (e.value.text != next) e.value.text = next;
      }
    }
  }

  @override
  void dispose() {
    _freeTextCtrl.dispose();
    for (final c in _otherCtrls.values) {
      c.dispose();
    }
    for (final f in _otherFocus.values) {
      f.dispose();
    }
    super.dispose();
  }

  TextEditingController _otherControllerFor(int qIndex) =>
      _otherCtrls.putIfAbsent(
        qIndex,
        () => TextEditingController(
            text: widget.draft.otherTextByQuestion[qIndex] ?? ''),
      );

  FocusNode _otherFocusFor(int qIndex) =>
      _otherFocus.putIfAbsent(qIndex, FocusNode.new);

  bool _questionHasAnswer(int qIndex) {
    final picked = widget.draft.selectedOptionsByQuestion[qIndex];
    if (picked != null && picked.isNotEmpty) return true;
    return widget.draft.otherSelectedByQuestion[qIndex] == true &&
        (widget.draft.otherTextByQuestion[qIndex] ?? '').trim().isNotEmpty;
  }

  bool get _canSubmitNow =>
      widget.capabilities.canReplyToPrompt &&
      !widget.submitting &&
      WorkItemController.formatPromptAnswer(widget.prompt, widget.draft)
          .text
          .isNotEmpty;

  void _selectOption(int qIndex, int optIndex, {required bool multi}) {
    final draft = widget.draft;
    draft.skippedQuestions.remove(qIndex);
    final set = draft.selectedOptionsByQuestion.putIfAbsent(qIndex, () => {});
    if (multi) {
      if (!set.remove(optIndex)) set.add(optIndex);
    } else {
      set
        ..clear()
        ..add(optIndex);
      draft.otherSelectedByQuestion[qIndex] = false;
    }
    widget.onDraftChanged();
  }

  void _toggleOther(int qIndex, {required bool multi}) {
    final draft = widget.draft;
    draft.skippedQuestions.remove(qIndex);
    final wasSelected = draft.otherSelectedByQuestion[qIndex] == true;
    if (multi) {
      draft.otherSelectedByQuestion[qIndex] = !wasSelected;
    } else {
      draft.selectedOptionsByQuestion[qIndex]?.clear();
      draft.otherSelectedByQuestion[qIndex] = true;
    }
    widget.onDraftChanged();
    if (draft.otherSelectedByQuestion[qIndex] == true) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _otherFocusFor(qIndex).requestFocus();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = widget.strings;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final amberBg = c.warning.withValues(alpha: isDark ? 0.14 : 0.08);
    final amberBorder = c.warning.withValues(alpha: isDark ? 0.45 : 0.30);
    final draft = widget.draft;
    final qs = widget.prompt.questions;

    if (draft.collapsedForLater) {
      return WorkItemPromptCollapsedStrip(
        strings: s,
        onExpand: () {
          draft.collapsedForLater = false;
          widget.onDraftChanged();
        },
      );
    }

    final maxH = widget.maxHeight ?? MediaQuery.sizeOf(context).height * 0.55;
    final safeIdx =
        qs.isEmpty ? 0 : draft.currentQuestionIndex.clamp(0, qs.length - 1);
    final isMultiQ = qs.length > 1;
    final isLastQ = qs.isEmpty || safeIdx >= qs.length - 1;
    final activeQ = qs.isNotEmpty ? qs[safeIdx] : null;
    final otherSelected =
        activeQ != null && draft.otherSelectedByQuestion[safeIdx] == true;
    final pickedSet = activeQ != null
        ? (draft.selectedOptionsByQuestion[safeIdx] ?? const <int>{})
        : const <int>{};

    return Container(
      key: const Key('work_item_decision_card'),
      constraints: BoxConstraints(maxHeight: maxH),
      decoration: BoxDecoration(
        color: c.card,
        border: Border(top: BorderSide(color: amberBorder, width: 1.5)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.fromLTRB(12, 7, 8, 6),
            color: amberBg,
            child: Row(
              children: [
                Expanded(
                  child: Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.diamond_outlined, size: 13, color: c.warning),
                          const SizedBox(width: 4),
                          Text(
                            s.workItemsNeedsYou,
                            style: TextStyle(
                              fontSize: AppType.uiXs,
                              fontWeight: FontWeight.w700,
                              color: c.warning,
                            ),
                          ),
                        ],
                      ),
                      if (isMultiQ)
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              s.workItemsQuestionStep(safeIdx + 1, qs.length),
                              style: TextStyle(
                                fontSize: AppType.uiXs,
                                fontWeight: FontWeight.w600,
                                color: c.foregroundSubtle,
                              ),
                            ),
                            const SizedBox(width: 5),
                            for (var i = 0; i < qs.length; i++)
                              Container(
                                width: i == safeIdx ? 10 : 5,
                                height: 5,
                                margin: const EdgeInsets.only(right: 2),
                                decoration: BoxDecoration(
                                  color: i == safeIdx
                                      ? c.warning
                                      : _questionHasAnswer(i)
                                          ? c.brandAccent
                                          : c.borderHover,
                                  borderRadius:
                                      BorderRadius.circular(AppRadius.pill),
                                ),
                              ),
                          ],
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: 4),
                TextButton.icon(
                  key: const Key('work_item_not_now_btn'),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    minimumSize: const Size(0, 26),
                    foregroundColor: c.foregroundSubtle,
                  ),
                  onPressed: widget.submitting
                      ? null
                      : () {
                          draft.collapsedForLater = true;
                          widget.onDraftChanged();
                        },
                  icon: const Icon(Icons.expand_more_rounded, size: 15),
                  label: Text(
                    s.workItemsNotNow,
                    style: const TextStyle(fontSize: AppType.uiXs),
                  ),
                ),
              ],
            ),
          ),
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (widget.conflictNotice != null)
                    Container(
                      key: const Key('work_item_conflict_banner'),
                      margin: const EdgeInsets.only(bottom: 8),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 7),
                      decoration: BoxDecoration(
                        color: amberBg,
                        borderRadius: BorderRadius.circular(AppRadius.sm),
                      ),
                      child: Row(
                        children: [
                          Icon(Icons.sync_problem_outlined,
                              size: 15, color: c.warning),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              widget.conflictNotice!,
                              style: TextStyle(
                                fontSize: AppType.uiXs,
                                fontWeight: FontWeight.w600,
                                color: c.warning,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  if (widget.submitError != null)
                    Container(
                      key: const Key('work_item_submit_error_banner'),
                      margin: const EdgeInsets.only(bottom: 8),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 6),
                      decoration: BoxDecoration(
                        color: c.destructive
                            .withValues(alpha: isDark ? 0.10 : 0.08),
                        borderRadius: BorderRadius.circular(AppRadius.sm),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            Icons.error_outline,
                            size: 15,
                            color: isDark
                                ? const Color(0xFFFF9A9A)
                                : c.destructive,
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              widget.submitError!,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: AppType.uiXs,
                                color: isDark
                                    ? const Color(0xFFFF9A9A)
                                    : c.destructive,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  if (widget.prompt.context != null &&
                      widget.prompt.context!.trim().isNotEmpty) ...[
                    KiteonMarkdownView(
                      data: widget.prompt.context!,
                      strings: s,
                      codeHighlightEnabled: widget.codeHighlightEnabled,
                    ),
                    const SizedBox(height: 8),
                  ],
                  if (activeQ == null) ...[
                    if (widget.prompt.fallbackText != null &&
                        widget.prompt.fallbackText!.trim().isNotEmpty) ...[
                      Text(
                        widget.prompt.fallbackText!,
                        style: TextStyle(
                          fontSize: AppType.uiBase,
                          fontWeight: FontWeight.w600,
                          color: c.foreground,
                        ),
                      ),
                      const SizedBox(height: 8),
                    ],
                    TextField(
                      key: const Key('work_item_free_text_input'),
                      controller: _freeTextCtrl,
                      minLines: 2,
                      maxLines: 5,
                      enabled: !widget.submitting,
                      onChanged: (v) {
                        draft.freeTextAnswer = v;
                        widget.onDraftChanged();
                      },
                      decoration: InputDecoration(
                        hintText: s.workItemsFreeTextHint,
                        isDense: true,
                        filled: true,
                        fillColor: c.inputSurface,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(AppRadius.sm),
                          borderSide: BorderSide(color: c.border),
                        ),
                      ),
                    ),
                  ] else ...[
                    Text(
                      activeQ.prompt,
                      style: TextStyle(
                        fontSize: AppType.uiBase,
                        fontWeight: FontWeight.w600,
                        color: c.foreground,
                        height: 1.35,
                      ),
                    ),
                    const SizedBox(height: 8),
                    for (var i = 0; i < activeQ.options.length; i++)
                      WorkItemDecisionOptionTile(
                        key: Key('work_item_opt_${safeIdx}_$i'),
                        option: activeQ.options[i],
                        multi: activeQ.multi,
                        selected: pickedSet.contains(i),
                        strings: s,
                        enabled: !widget.submitting,
                        onTap: () =>
                            _selectOption(safeIdx, i, multi: activeQ.multi),
                      ),
                    WorkItemOtherOptionTile(
                      multi: activeQ.multi,
                      selected: otherSelected,
                      controller: _otherControllerFor(safeIdx),
                      focusNode: _otherFocusFor(safeIdx),
                      strings: s,
                      enabled: !widget.submitting,
                      onSelect: () =>
                          _toggleOther(safeIdx, multi: activeQ.multi),
                      onChanged: (v) {
                        draft.otherTextByQuestion[safeIdx] = v;
                        draft.otherSelectedByQuestion[safeIdx] = true;
                        draft.skippedQuestions.remove(safeIdx);
                        widget.onDraftChanged();
                      },
                    ),
                  ],
                ],
              ),
            ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
              child: Row(
                children: [
                  if (isMultiQ && safeIdx > 0) ...[
                    OutlinedButton(
                      key: const Key('work_item_back_btn'),
                      style: OutlinedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                      ),
                      onPressed: widget.submitting
                          ? null
                          : () {
                              draft.currentQuestionIndex = safeIdx - 1;
                              widget.onDraftChanged();
                            },
                      child: Text(s.workItemsBack),
                    ),
                    const SizedBox(width: 6),
                  ],
                  if (isMultiQ &&
                      widget.capabilities.supportsSkippedQuestions &&
                      !isLastQ)
                    TextButton(
                      key: const Key('work_item_skip_btn'),
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                      ),
                      onPressed: widget.submitting
                          ? null
                          : () {
                              draft.skippedQuestions.add(safeIdx);
                              draft.currentQuestionIndex = safeIdx + 1;
                              widget.onDraftChanged();
                            },
                      child: Text(s.workItemsSkip),
                    ),
                  const Spacer(),
                  if (isMultiQ && !isLastQ)
                    FilledButton(
                      key: const Key('work_item_next_btn'),
                      style: FilledButton.styleFrom(
                        backgroundColor: c.brandAccent,
                        foregroundColor: c.onBrandAccent,
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(
                            horizontal: 14, vertical: 8),
                      ),
                      onPressed:
                          (widget.submitting || !_questionHasAnswer(safeIdx))
                              ? null
                              : () {
                                  draft.currentQuestionIndex = safeIdx + 1;
                                  widget.onDraftChanged();
                                },
                      child: Text(s.workItemsNext),
                    )
                  else
                    FilledButton(
                      key: const Key('work_item_send_answer_btn'),
                      style: FilledButton.styleFrom(
                        backgroundColor: c.brandAccent,
                        foregroundColor: c.onBrandAccent,
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(
                            horizontal: 14, vertical: 8),
                      ),
                      onPressed: _canSubmitNow ? widget.onSubmit : null,
                      child: widget.submitting
                          ? SizedBox(
                              width: 15,
                              height: 15,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: c.onBrandAccent,
                              ),
                            )
                          : Text(s.workItemsSendAnswer),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';
import 'conversation_helpers.dart';
import 'inline_diff_preview.dart';
import 'markdown_view.dart';
import 'question_step_dots.dart';
import 'wide_layout_widgets.dart';

/// Represents an unanswered `ask_question`-style tool call emitted on the
/// timeline without a blocking `permission_request` RPC (for example,
/// Antigravity's `ask_question` tool which prints options and ends the turn).
@immutable
class UnansweredTimelineQuestion {
  const UnansweredTimelineQuestion({
    required this.dismissKey,
    required this.title,
    required this.questions,
  });

  final String dismissKey;
  final String title;
  final List<InteractionQuestion> questions;
}

String _normalizeToolToken(String raw) =>
    raw.trim().toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '');

bool _isQuestionToolEntry(TimelineEntry entry) {
  final nameTok = _normalizeToolToken(entry.toolName ?? '');
  if (nameTok == 'askquestion' ||
      nameTok == 'askuserquestion' ||
      nameTok == 'requestuserinput' ||
      nameTok.endsWith('askquestion') ||
      nameTok.endsWith('askuserquestion') ||
      nameTok.endsWith('requestuserinput')) {
    return true;
  }
  final titleTok = _normalizeToolToken(entry.title ?? '');
  return titleTok == 'askquestion' ||
      titleTok == 'askuserquestion' ||
      titleTok == 'requestuserinput' ||
      titleTok.startsWith('askquestion') ||
      titleTok.startsWith('askuserquestion') ||
      titleTok.startsWith('requestuserinput');
}

bool _isTerminalFailedStatus(String? status) {
  final lower = (status ?? '').trim().toLowerCase();
  return lower == 'failed' ||
      lower == 'error' ||
      lower == 'cancelled' ||
      lower == 'canceled' ||
      lower == 'denied' ||
      lower == 'rejected';
}

/// Parses structured [InteractionQuestion] entries from a tool's `rawInput`
/// map, supporting both native JSON lists (direct ACP daemon) and JSON-encoded
/// strings (e.g. bounded bridge serialization).
List<InteractionQuestion> parseQuestionsFromRawInput(Map<String, Object?>? rawInput) {
  if (rawInput == null || rawInput.isEmpty) return const [];
  Object? rawQuestions = rawInput['questions'];
  if (rawQuestions is String) {
    final trimmed = rawQuestions.trim();
    if (trimmed.startsWith('[')) {
      try {
        rawQuestions = jsonDecode(trimmed);
      } catch (_) {
        rawQuestions = null;
      }
    }
  }
  if (rawQuestions is! List) return const [];
  final parsed = <InteractionQuestion>[];
  for (final item in rawQuestions.take(16)) {
    final q = InteractionQuestion.tryFromDynamic(item);
    if (q != null) parsed.add(q);
  }
  return List<InteractionQuestion>.unmodifiable(parsed);
}

/// Scans the latest turn (entries after the last user message or engine
/// handoff divider) for an unanswered question tool call.
///
/// Returns `null` if:
/// - the user has already replied after the question,
/// - a subsequent tool call ran after the question (meaning the tool already
///   resolved inline),
/// - the tool failed/cancelled or produced a non-empty `rawOutput`, or
/// - the user locally dismissed this question card.
UnansweredTimelineQuestion? extractUnansweredTimelineQuestion(
  List<TimelineEntry> entries, {
  Set<String> dismissedKeys = const {},
}) {
  if (entries.isEmpty) return null;
  var sawLaterNonQuestionTool = false;
  for (var i = entries.length - 1; i >= 0; i -= 1) {
    final entry = entries[i];
    if (entry.kind == TimelineEntryKind.userMessage ||
        entry.kind == TimelineEntryKind.segmentDivider ||
        entry.kind == TimelineEntryKind.error) {
      break;
    }
    if (entry.kind == TimelineEntryKind.assistantTurn) {
      final stop = (entry.stopReason ?? '').trim().toLowerCase();
      if (stop == 'cancelled' || stop == 'canceled' || stop == 'refusal') {
        break;
      }
      continue;
    }
    if (entry.kind != TimelineEntryKind.toolCall) continue;
    if (_isQuestionToolEntry(entry)) {
      if (sawLaterNonQuestionTool) return null;
      if (_isTerminalFailedStatus(entry.status)) return null;
      if (entry.rawOutput != null && entry.rawOutput!.trim().isNotEmpty) {
        return null;
      }
      final questions = parseQuestionsFromRawInput(entry.rawInput);
      if (questions.isEmpty) return null;
      final dismissKey = '${entry.id}:${entry.seq}';
      if (dismissedKeys.contains(dismissKey)) return null;
      final title = questions.first.question;
      return UnansweredTimelineQuestion(
        dismissKey: dismissKey,
        title: title,
        questions: questions,
      );
    }
    sawLaterNonQuestionTool = true;
  }
  return null;
}

/// Computes a collision-free answer key for [questions] at [index].
/// Preserves `q.answerKey` verbatim when unique within the form; disambiguates
/// duplicate question texts that lack distinct `id`s so answers never overwrite
/// each other.
String resolveQuestionAnswerKey(List<InteractionQuestion> questions, int index) {
  final q = questions[index];
  final base = q.answerKey;
  var duplicateCount = 0;
  for (final other in questions) {
    if (other.answerKey == base) duplicateCount += 1;
  }
  if (duplicateCount <= 1) return base;
  final header = q.header?.trim();
  if (header != null && header.isNotEmpty) {
    final candidate = '$base ($header)';
    var headerDup = 0;
    for (final other in questions) {
      if (other.answerKey == base && other.header?.trim() == header) headerDup += 1;
    }
    if (headerDup <= 1) return candidate;
  }
  return '$base#${index + 1}';
}

/// Formats structured answers into a concise, unambiguous user reply when
/// answering a non-blocking timeline `ask_question` card via `sendPrompt`.
String formatQuestionAnswersForPrompt(
  List<InteractionQuestion> questions,
  Map<String, Object?> answers,
) {
  if (questions.length == 1) {
    final key = resolveQuestionAnswerKey(questions, 0);
    final val = answers[key];
    if (val is List) {
      return val.map((e) => e.toString().trim()).where((s) => s.isNotEmpty).join(', ');
    }
    if (val != null) return val.toString().trim();
  }
  final lines = <String>[];
  for (var i = 0; i < questions.length; i += 1) {
    final q = questions[i];
    final key = resolveQuestionAnswerKey(questions, i);
    final val = answers[key];
    final formatted = val is List
        ? val.map((e) => e.toString().trim()).where((s) => s.isNotEmpty).join(', ')
        : (val?.toString().trim() ?? '');
    if (formatted.isEmpty) continue;
    final label = (q.header != null && q.header!.trim().isNotEmpty)
        ? q.header!.trim()
        : q.question.trim();
    lines.add('- $label: $formatted');
  }
  return lines.join('\n');
}

/// Builds a concise, non-redundant preview of `permission.rawInput` for
/// approval cards (e.g. shell command line or key parameters when not already
/// verbatim in the title or diffs).
String? formatApprovalRawInputPreview(PendingPermission perm) {
  if (perm.diffs.isNotEmpty || perm.isQuestion || perm.isPlan) return null;
  final raw = perm.rawInput;
  if (raw == null || raw.isEmpty) return null;

  final titleLower = perm.title.trim().toLowerCase();
  final locSet = perm.locations.map((e) => e.trim().toLowerCase()).toSet();

  for (final cmdKey in const ['CommandLine', 'command', 'cmd', 'script']) {
    final val = raw[cmdKey];
    if (val is String && val.trim().isNotEmpty) {
      final cmd = val.trim();
      final lines = <String>[];
      if (!titleLower.contains(cmd.toLowerCase())) {
        lines.add(cmd.length > 360 ? '${cmd.substring(0, 359)}…' : cmd);
      }
      final cwd = raw['Cwd'] ?? raw['cwd'];
      if (cwd is String &&
          cwd.trim().isNotEmpty &&
          !titleLower.contains(cwd.trim().toLowerCase())) {
        lines.add('cwd: ${cwd.trim()}');
      }
      return lines.isEmpty ? null : lines.join('\n');
    }
  }

  const skippedKeys = {
    'repaseo',
    'questions',
    'oldtext',
    'newtext',
    'oldstring',
    'newstring',
    'content',
    'filecontent',
    'codecontent',
  };

  final lines = <String>[];
  for (final entry in raw.entries) {
    if (lines.length >= 4) break;
    final key = entry.key.trim();
    if (key.isEmpty || skippedKeys.contains(key.toLowerCase())) continue;
    final val = entry.value;
    if (val == null) continue;
    String text;
    if (val is String) {
      text = val.trim();
    } else if (val is num || val is bool) {
      text = val.toString();
    } else {
      continue;
    }
    if (text.isEmpty) continue;
    final lower = text.toLowerCase();
    if (titleLower.contains(lower) || locSet.contains(lower)) continue;
    final clipped = text.length > 180 ? '${text.substring(0, 179)}…' : text;
    lines.add('$key: $clipped');
  }
  return lines.isEmpty ? null : lines.join('\n');
}

/// Interactive card rendered above the composer for any pending daemon/bridge
/// interaction: standard tool approval (`permission`), mode change (`mode`),
/// plan approval (`plan`), or structured question (`question`).
class InteractionBanner extends StatefulWidget {
  const InteractionBanner({
    super.key,
    required this.permission,
    required this.strings,
    required this.busy,
    required this.codeHighlightEnabled,
    required this.maxDiffHeight,
    required this.onOpenFullDiff,
    required this.onSelect,
    required this.onSubmitAnswers,
    required this.onCancel,
    this.onOpenFullPlan,
    this.maxCardHeight,
    this.compactMode = false,
  });

  final PendingPermission permission;
  final KiteonStrings strings;
  final bool busy;
  final bool codeHighlightEnabled;
  final double maxDiffHeight;
  final double? maxCardHeight;
  final void Function(String filePath) onOpenFullDiff;
  final void Function(String title, String markdown)? onOpenFullPlan;
  final void Function(String optionId) onSelect;
  final void Function(Map<String, Object?> answers, {String? optionId}) onSubmitAnswers;
  final VoidCallback onCancel;

  /// Tight multi-pane cell mode: collapses inline diff details by default so
  /// 1-tap Approve/Reject actions stay immediately visible inside compact cells.
  final bool compactMode;

  @override
  State<InteractionBanner> createState() => _InteractionBannerState();
}

class _InteractionBannerState extends State<InteractionBanner> {
  bool _minimized = false;
  late bool _detailsExpanded;

  @override
  void initState() {
    super.initState();
    _detailsExpanded = !widget.compactMode;
  }

  @override
  void didUpdateWidget(covariant InteractionBanner oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.compactMode != widget.compactMode) {
      _detailsExpanded = !widget.compactMode;
    }
  }

  void _openFullPlanSheet(BuildContext context, String title, String markdown) {
    if (widget.onOpenFullPlan != null) {
      widget.onOpenFullPlan!(title, markdown);
      return;
    }
    final c = context.colors;
    final s = widget.strings;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      constraints: wideSheetConstraints(context),
      backgroundColor: c.card,
      builder: (sheetCtx) {
        final maxH = MediaQuery.sizeOf(sheetCtx).height * 0.84;
        return SafeArea(
          top: false,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: maxH),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 12, 8),
                  child: Row(
                    children: [
                      Icon(Icons.assignment_outlined, size: 18, color: c.interactionAskForeground),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: AppType.uiBase, fontWeight: FontWeight.w700),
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
                      data: markdown,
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
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = widget.strings;
    final perm = widget.permission;
    final type = perm.effectiveInteractionType;
    final isQuestion = type == 'question' && perm.questions.isNotEmpty;
    final isPlan = type == 'plan';

    final accentColor = (isQuestion || isPlan)
        ? c.interactionAskForeground
        : c.interactionConfirmForeground;
    final borderColor = accentColor.withValues(alpha: 0.45);
    final headerIcon = isQuestion
        ? Icons.help_outline
        : (isPlan
            ? Icons.assignment_outlined
            : (type == 'mode' ? Icons.tune_outlined : Icons.privacy_tip_outlined));

    if (_minimized) {
      final minimizedLabel = isQuestion
          ? s.minimizedQuestionHint(perm.title)
          : (isPlan ? s.minimizedPlanHint(perm.title) : s.minimizedApprovalHint(perm.title));
      return Container(
        key: Key('permission_banner_${perm.requestId}'),
        margin: const EdgeInsets.fromLTRB(8, 4, 8, 2),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(AppRadius.card),
          boxShadow: context.shadows.xs,
        ),
        child: Material(
          color: c.card,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppRadius.card),
            side: BorderSide(color: borderColor, width: 1.2),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: Key('permission_minimized_bar_${perm.requestId}'),
            borderRadius: BorderRadius.circular(AppRadius.card),
            onTap: () => setState(() => _minimized = false),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              child: Row(
                children: [
                  Icon(headerIcon, size: 17, color: accentColor),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      minimizedLabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: AppType.uiSm, fontWeight: FontWeight.w600),
                    ),
                  ),
                  Icon(Icons.expand_less, size: 18, color: c.foregroundSubtle),
                ],
              ),
            ),
          ),
        ),
      );
    }

    if (isQuestion) {
      return _buildQuestionCard(context, c, s, perm, accentColor, borderColor);
    }

    return _buildApprovalOrPlanCard(
      context,
      c,
      s,
      perm,
      type: type,
      isPlan: isPlan,
      accentColor: accentColor,
      borderColor: borderColor,
      headerIcon: headerIcon,
    );
  }

  Widget _buildQuestionCard(
    BuildContext context,
    AppColors c,
    KiteonStrings s,
    PendingPermission perm,
    Color accentColor,
    Color borderColor,
  ) {
    final questions = perm.questions;
    final singleQ = questions.length == 1 ? questions.first : null;
    final isDirectActionSingleSelect = singleQ != null &&
        !singleQ.multiSelect &&
        !singleQ.allowOther &&
        singleQ.options.isNotEmpty &&
        singleQ.options.every((o) => o.optionId != null && o.optionId!.isNotEmpty);

    if (isDirectActionSingleSelect) {
      final rejectOptions = perm.options
          .where((o) => o.kind.startsWith('reject') || o.kind == 'deny')
          .toList(growable: false);
      final desc = perm.description?.trim();
      final showDesc = desc != null &&
          desc.isNotEmpty &&
          desc.toLowerCase() != singleQ.question.trim().toLowerCase();

      return Container(
        key: Key('permission_banner_${perm.requestId}'),
        width: double.infinity,
        margin: const EdgeInsets.fromLTRB(8, 4, 8, 2),
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
        decoration: BoxDecoration(
          color: c.card,
          borderRadius: BorderRadius.circular(AppRadius.card),
          border: Border.all(color: borderColor, width: 1.5),
          boxShadow: context.shadows.md,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Icon(Icons.help_outline, size: 17, color: accentColor),
                const SizedBox(width: 7),
                Expanded(
                  child: Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        s.questionCardTitle,
                        style: TextStyle(
                          fontWeight: FontWeight.w700,
                          fontSize: AppType.uiCaption,
                          color: accentColor,
                        ),
                      ),
                      if (singleQ.header != null && singleQ.header!.isNotEmpty)
                        _QuestionTagChip(label: singleQ.header!, color: accentColor, bg: c.interactionAskSurface),
                    ],
                  ),
                ),
                IconButton(
                  key: Key('permission_minimize_${perm.requestId}'),
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                  padding: EdgeInsets.zero,
                  tooltip: s.minimizeBannerTooltip,
                  icon: Icon(Icons.remove, size: 18, color: c.foregroundSubtle),
                  onPressed: () => setState(() => _minimized = true),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              singleQ.question,
              style: const TextStyle(fontSize: AppType.uiBase, fontWeight: FontWeight.w600, height: 1.35),
            ),
            if (showDesc) ...[
              const SizedBox(height: 4),
              Text(
                desc,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle, height: 1.35),
              ),
            ],
            const SizedBox(height: 8),
            ...() {
              final seenQOptKeys = <String>{};
              return <Widget>[
                for (final (idx, opt) in singleQ.options.indexed)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Material(
                      color: idx == 0 ? c.interactionAskSurface : c.surface,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10),
                        side: BorderSide(
                          color: idx == 0 ? accentColor.withValues(alpha: 0.40) : c.borderFaint,
                        ),
                      ),
                      child: InkWell(
                        key: Key(
                          seenQOptKeys.add(opt.optionId!)
                              ? 'perm_opt_${opt.optionId!}'
                              : 'perm_opt_${opt.optionId!}#$idx',
                        ),
                        borderRadius: BorderRadius.circular(10),
                        onTap: widget.busy ? null : () => widget.onSelect(opt.optionId!),
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(minHeight: 40),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.center,
                              children: [
                                Text(
                                  '${idx + 1}.',
                                  style: TextStyle(
                                    fontSize: AppType.uiSm,
                                    fontWeight: FontWeight.w700,
                                    fontFamily: 'monospace',
                                    color: idx == 0 ? accentColor : c.foregroundSubtle,
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(
                                        opt.label,
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: AppType.uiSm,
                                          fontWeight: FontWeight.w600,
                                          color: idx == 0 ? accentColor : c.foreground,
                                        ),
                                      ),
                                      if (opt.description != null && opt.description!.isNotEmpty) ...[
                                        const SizedBox(height: 2),
                                        Text(
                                          opt.description!,
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: AppType.uiXs,
                                            color: c.foregroundSubtle,
                                            height: 1.3,
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 6),
                                Icon(
                                  Icons.chevron_right,
                                  size: 16,
                                  color: idx == 0 ? accentColor : c.foregroundSubtlest,
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                Align(
                  alignment: Alignment.centerRight,
                  child: Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    alignment: WrapAlignment.end,
                    children: [
                      for (final (rIdx, rej) in rejectOptions.indexed)
                        TextButton(
                          key: Key(
                            seenQOptKeys.add(rej.optionId)
                                ? 'perm_opt_${rej.optionId}'
                                : 'perm_opt_${rej.optionId}#rej$rIdx',
                          ),
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                            minimumSize: const Size(0, 28),
                          ),
                          onPressed: widget.busy ? null : () => widget.onSelect(rej.optionId),
                          child: Text(
                            rej.name,
                            style: TextStyle(fontSize: AppType.uiXs, color: c.destructive),
                          ),
                        ),
                      if (rejectOptions.isEmpty)
                        TextButton(
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                            minimumSize: const Size(0, 28),
                          ),
                          onPressed: widget.busy ? null : widget.onCancel,
                          child: Text(s.cancel, style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle)),
                        ),
                    ],
                  ),
                ),
              ];
            }(),
          ],
        ),
      );
    }

    return Container(
      key: Key('permission_banner_${perm.requestId}'),
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(8, 4, 8, 2),
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(AppRadius.card),
        border: Border.all(color: borderColor, width: 1.5),
        boxShadow: context.shadows.md,
      ),
      child: _StructuredQuestionForm(
        questions: questions,
        description: perm.description,
        strings: s,
        busy: widget.busy,
        cancelLabel: s.cancel,
        minimizeKey: Key('permission_minimize_${perm.requestId}'),
        onMinimize: () => setState(() => _minimized = true),
        onCancel: widget.onCancel,
        onSubmit: (answers, singleOptionId) {
          final validOptionId = (singleOptionId != null &&
                  perm.options.any((o) => o.optionId == singleOptionId))
              ? singleOptionId
              : null;
          widget.onSubmitAnswers(answers, optionId: validOptionId);
        },
      ),
    );
  }

  Widget _buildApprovalOrPlanCard(
    BuildContext context,
    AppColors c,
    KiteonStrings s,
    PendingPermission perm, {
    required String type,
    required bool isPlan,
    required Color accentColor,
    required Color borderColor,
    required IconData headerIcon,
  }) {
    final extraLocations = filterLocationsNotCoveredByDiffs(perm.locations, perm.diffs);
    final rawDesc = perm.description?.trim();
    final hasDescription = rawDesc != null &&
        rawDesc.isNotEmpty &&
        rawDesc.toLowerCase() != perm.title.trim().toLowerCase();
    final rawInputPreview = formatApprovalRawInputPreview(perm);
    final hasDetails = extraLocations.isNotEmpty ||
        perm.diffs.isNotEmpty ||
        hasDescription ||
        rawInputPreview != null;

    final headerPrefix = isPlan
        ? s.planApprovalTitle
        : (type == 'mode' ? s.modeChangeTitle : s.permissionRequired);
    final headerText = perm.title.trim().isEmpty ||
            perm.title.trim().toLowerCase() == headerPrefix.trim().toLowerCase()
        ? headerPrefix
        : '$headerPrefix: ${perm.title}';

    final detailsWidgets = <Widget>[
      if (hasDetails && !_detailsExpanded && perm.diffs.isNotEmpty) ...[
        const SizedBox(height: 4),
        InkWell(
          borderRadius: BorderRadius.circular(AppRadius.sm),
          onTap: () => widget.onOpenFullDiff(perm.diffs.first.path),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
            decoration: BoxDecoration(
              color: c.surface,
              borderRadius: BorderRadius.circular(AppRadius.sm),
              border: Border.all(color: c.borderFaint),
            ),
            child: Row(
              children: [
                Icon(Icons.difference_outlined,
                    size: 13, color: c.foregroundSubtle),
                const SizedBox(width: 5),
                Expanded(
                  child: Text(
                    perm.diffs.first.path,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: AppType.uiXs,
                      fontFamily: 'monospace',
                      color: c.foregroundSubtle,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  s.openFullDiff,
                  style: TextStyle(
                    fontSize: AppType.uiXs,
                    fontWeight: FontWeight.w600,
                    color: c.brandAccent,
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
      if (hasDetails && _detailsExpanded) ...[
        if (hasDescription && isPlan) ...[
          const SizedBox(height: 6),
          Container(
            width: double.infinity,
            decoration: BoxDecoration(
              color: c.surface,
              borderRadius: BorderRadius.circular(AppRadius.sm),
              border: Border.all(color: c.borderFaint),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                ConstrainedBox(
                  constraints: BoxConstraints(
                    maxHeight: (widget.maxDiffHeight * 0.85).clamp(84.0, 170.0),
                  ),
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
                    child: KiteonMarkdownView(
                      data: rawDesc,
                      strings: s,
                      codeHighlightEnabled: widget.codeHighlightEnabled,
                    ),
                  ),
                ),
                if (rawDesc.length > 180 || rawDesc.contains('\n'))
                  Align(
                    alignment: Alignment.centerRight,
                    child: TextButton.icon(
                      key: Key('open_full_plan_btn_${perm.requestId}'),
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
                        minimumSize: const Size(0, 28),
                      ),
                      onPressed: () => _openFullPlanSheet(context, perm.title, rawDesc),
                      icon: Icon(Icons.open_in_full, size: 13, color: accentColor),
                      label: Text(
                        s.planViewFullAction,
                        style: TextStyle(fontSize: AppType.uiXs, color: accentColor),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ] else if (hasDescription) ...[
          const SizedBox(height: 4),
          Text(
            rawDesc,
            key: Key('permission_description_${perm.requestId}'),
            maxLines: 4,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle, height: 1.35),
          ),
        ],
        if (rawInputPreview != null) ...[
          const SizedBox(height: 5),
          Container(
            key: Key('permission_raw_input_${perm.requestId}'),
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
            decoration: BoxDecoration(
              color: c.surface,
              borderRadius: BorderRadius.circular(AppRadius.sm),
              border: Border.all(color: c.borderFaint),
            ),
            child: Text(
              rawInputPreview,
              maxLines: 5,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: AppType.uiXs,
                fontFamily: 'monospace',
                color: c.foreground,
                height: 1.35,
              ),
            ),
          ),
        ],
        if (extraLocations.isNotEmpty) ...[
          const SizedBox(height: 4),
          Text(
            extraLocations.join(', '),
            key: Key('permission_locations_${perm.requestId}'),
            style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle, fontFamily: 'monospace'),
          ),
        ],
        if (perm.diffs.isNotEmpty) ...[
          const SizedBox(height: 4),
          InlineDiffPreview(
            diffs: perm.diffs,
            strings: s,
            collapsible: true,
            codeHighlightEnabled: widget.codeHighlightEnabled,
            maxHeight: widget.maxDiffHeight,
            onOpenFullDiff: widget.onOpenFullDiff,
          ),
        ],
      ],
    ];

    final seenOptKeys = <String>{};
    Widget buildOptionButton(int idx, PermissionOption opt,
        {required bool compact}) {
      final isAllow = opt.kind.startsWith('allow');
      final isReject =
          opt.kind.startsWith('reject') || opt.kind == 'deny';
      final isPrimaryAllow = isAllow && idx == 0;
      final primarySurface = isPlan
          ? c.interactionAskSurface
          : c.interactionConfirmSurface;
      final rowBg = isPrimaryAllow
          ? primarySurface
          : (isReject
              ? c.destructive.withValues(alpha: 0.06)
              : c.surface);
      final rowBorder = isPrimaryAllow
          ? accentColor.withValues(alpha: 0.40)
          : (isReject
              ? c.destructive.withValues(alpha: 0.35)
              : c.borderFaint);
      final textColor = isPrimaryAllow
          ? accentColor
          : (isReject ? c.destructive : c.foreground);
      final optKeyStr = seenOptKeys.add(opt.optionId)
          ? 'perm_opt_${opt.optionId}'
          : 'perm_opt_${opt.optionId}#$idx';

      return Material(
        color: rowBg,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(color: rowBorder),
        ),
        child: InkWell(
          key: Key(optKeyStr),
          borderRadius: BorderRadius.circular(10),
          onTap: widget.busy ? null : () => widget.onSelect(opt.optionId),
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: compact ? 34 : 38),
            child: Padding(
              padding: EdgeInsets.symmetric(
                horizontal: compact ? 8 : 11,
                vertical: compact ? 5 : 8,
              ),
              child: Row(
                mainAxisAlignment: compact
                    ? MainAxisAlignment.center
                    : MainAxisAlignment.start,
                children: [
                  if (!compact) ...[
                    Text(
                      '${idx + 1}.',
                      style: TextStyle(
                        fontSize: AppType.uiSm,
                        fontWeight: FontWeight.w700,
                        fontFamily: 'monospace',
                        color: textColor.withValues(alpha: 0.8),
                      ),
                    ),
                    const SizedBox(width: 8),
                  ],
                  Flexible(
                    fit: compact ? FlexFit.loose : FlexFit.tight,
                    child: Text(
                      opt.name,
                      maxLines: compact ? 1 : 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: AppType.uiSm,
                        fontWeight: isPrimaryAllow
                            ? FontWeight.w600
                            : FontWeight.w500,
                        color: textColor,
                      ),
                    ),
                  ),
                  if (!compact) ...[
                    if (isPrimaryAllow)
                      Icon(Icons.check_circle_outline,
                          size: 16, color: textColor)
                    else if (isReject)
                      Icon(Icons.close, size: 16, color: textColor),
                  ],
                ],
              ),
            ),
          ),
        ),
      );
    }

    final useSideBySideRow = widget.compactMode &&
        perm.options.length == 2 &&
        perm.options.every((o) => o.name.trim().length <= 24);
    final optionButtons = useSideBySideRow
        ? <Widget>[
            Row(
              children: [
                Expanded(
                    child: buildOptionButton(0, perm.options[0], compact: true)),
                const SizedBox(width: 6),
                Expanded(
                    child: buildOptionButton(1, perm.options[1], compact: true)),
              ],
            ),
          ]
        : <Widget>[
            for (final (idx, opt) in perm.options.indexed)
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: buildOptionButton(idx, opt, compact: false),
              ),
          ];

    return LayoutBuilder(
      builder: (context, constraints) {
        final effectiveCap = widget.maxCardHeight ??
            (constraints.hasBoundedHeight ? constraints.maxHeight : null);
        final pinFooterOutsideScroll =
            widget.compactMode && effectiveCap != null;
        final card = Container(
          key: Key('permission_banner_${perm.requestId}'),
          width: double.infinity,
          margin: widget.compactMode
              ? const EdgeInsets.fromLTRB(6, 3, 6, 2)
              : const EdgeInsets.fromLTRB(8, 4, 8, 2),
          padding: widget.compactMode
              ? const EdgeInsets.fromLTRB(9, 6, 9, 7)
              : const EdgeInsets.fromLTRB(12, 10, 12, 8),
          decoration: BoxDecoration(
            color: c.card,
            borderRadius: BorderRadius.circular(AppRadius.card),
            border: Border.all(color: borderColor, width: 1.5),
            boxShadow: context.shadows.md,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Icon(headerIcon, size: widget.compactMode ? 15 : 17, color: accentColor),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      headerText,
                      maxLines: widget.compactMode ? 1 : 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontWeight: FontWeight.w700,
                        fontSize: widget.compactMode ? AppType.uiXs : AppType.uiCaption,
                      ),
                    ),
                  ),
                  if (widget.compactMode)
                    TextButton(
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        minimumSize: const Size(0, 24),
                      ),
                      onPressed: widget.busy ? null : widget.onCancel,
                      child: Text(
                        s.cancel,
                        style: TextStyle(
                          fontSize: AppType.uiXs,
                          color: c.foregroundSubtle,
                        ),
                      ),
                    ),
                  if (hasDetails)
                    IconButton(
                      key: Key('permission_toggle_details_${perm.requestId}'),
                      visualDensity: VisualDensity.compact,
                      constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                      padding: EdgeInsets.zero,
                      tooltip: _detailsExpanded ? s.collapseDetailsTooltip : s.expandDetailsTooltip,
                      icon: Icon(
                        _detailsExpanded ? Icons.expand_more : Icons.chevron_right,
                        size: 18,
                        color: c.foregroundSubtle,
                      ),
                      onPressed: () => setState(() => _detailsExpanded = !_detailsExpanded),
                    ),
                  IconButton(
                    key: Key('permission_minimize_${perm.requestId}'),
                    visualDensity: VisualDensity.compact,
                    constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                    padding: EdgeInsets.zero,
                    tooltip: s.minimizeBannerTooltip,
                    icon: Icon(Icons.remove, size: 18, color: c.foregroundSubtle),
                    onPressed: () => setState(() => _minimized = true),
                  ),
                ],
              ),
              if (pinFooterOutsideScroll && detailsWidgets.isNotEmpty)
                Flexible(
                  fit: FlexFit.loose,
                  child: SingleChildScrollView(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: detailsWidgets,
                    ),
                  ),
                )
              else
                ...detailsWidgets,
              SizedBox(height: widget.compactMode ? 5 : 8),
              if (pinFooterOutsideScroll && !useSideBySideRow && optionButtons.length > 2)
                ConstrainedBox(
                  constraints: BoxConstraints(
                    maxHeight: math.max(44.0, effectiveCap * 0.48),
                  ),
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: optionButtons,
                    ),
                  ),
                )
              else
                ...optionButtons,
              if (!widget.compactMode)
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton(
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                      minimumSize: const Size(0, 28),
                    ),
                    onPressed: widget.busy ? null : widget.onCancel,
                    child: Text(s.cancel, style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle)),
                  ),
                ),
            ],
          ),
        );

        if (widget.compactMode && widget.maxCardHeight != null) {
          return ConstrainedBox(
            constraints: BoxConstraints(maxHeight: widget.maxCardHeight!),
            child: card,
          );
        }
        return card;
      },
    );
  }
}

/// Interactive question card rendered for non-blocking timeline `ask_question`
/// tool calls (such as Antigravity ACP), submitting the chosen answer(s) as a
/// normal formatted reply prompt.
class TimelineQuestionBanner extends StatefulWidget {
  const TimelineQuestionBanner({
    super.key,
    required this.questionCard,
    required this.strings,
    required this.busy,
    required this.onSubmitPrompt,
    required this.onDismiss,
  });

  final UnansweredTimelineQuestion questionCard;
  final KiteonStrings strings;
  final bool busy;
  final ValueChanged<String> onSubmitPrompt;
  final VoidCallback onDismiss;

  @override
  State<TimelineQuestionBanner> createState() => _TimelineQuestionBannerState();
}

class _TimelineQuestionBannerState extends State<TimelineQuestionBanner> {
  bool _minimized = false;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = widget.strings;
    final accentColor = c.interactionAskForeground;
    final borderColor = accentColor.withValues(alpha: 0.45);

    if (_minimized) {
      return Container(
        key: const Key('timeline_question_banner'),
        margin: const EdgeInsets.fromLTRB(8, 4, 8, 2),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(AppRadius.card),
          boxShadow: context.shadows.xs,
        ),
        child: Material(
          color: c.card,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppRadius.card),
            side: BorderSide(color: borderColor, width: 1.2),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: const Key('timeline_question_minimized_bar'),
            borderRadius: BorderRadius.circular(AppRadius.card),
            onTap: () => setState(() => _minimized = false),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              child: Row(
                children: [
                  Icon(Icons.help_outline, size: 17, color: accentColor),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      s.minimizedQuestionHint(widget.questionCard.title),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: AppType.uiSm, fontWeight: FontWeight.w600),
                    ),
                  ),
                  Icon(Icons.expand_less, size: 18, color: c.foregroundSubtle),
                ],
              ),
            ),
          ),
        ),
      );
    }

    return Container(
      key: const Key('timeline_question_banner'),
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(8, 4, 8, 2),
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(AppRadius.card),
        border: Border.all(color: borderColor, width: 1.5),
        boxShadow: context.shadows.md,
      ),
      child: _StructuredQuestionForm(
        questions: widget.questionCard.questions,
        strings: s,
        busy: widget.busy,
        cancelLabel: s.questionDismissAction,
        cancelButtonKey: const Key('timeline_question_dismiss_btn'),
        minimizeKey: const Key('timeline_question_minimize_btn'),
        onMinimize: () => setState(() => _minimized = true),
        onCancel: widget.onDismiss,
        onSubmit: (answers, _) {
          final formatted = formatQuestionAnswersForPrompt(widget.questionCard.questions, answers);
          if (formatted.isNotEmpty) {
            widget.onSubmitPrompt(formatted);
          }
        },
      ),
    );
  }
}

class _QuestionTagChip extends StatelessWidget {
  const _QuestionTagChip({
    required this.label,
    required this.color,
    required this.bg,
  });

  final String label;
  final Color color;
  final Color bg;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(AppRadius.pill),
        border: Border.all(color: color.withValues(alpha: 0.3)),
      ),
      child: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: AppType.uiXs, fontWeight: FontWeight.w600, color: color),
      ),
    );
  }
}

class _StructuredQuestionForm extends StatefulWidget {
  const _StructuredQuestionForm({
    required this.questions,
    required this.strings,
    required this.busy,
    required this.cancelLabel,
    required this.onMinimize,
    required this.onCancel,
    required this.onSubmit,
    this.description,
    this.minimizeKey,
    this.cancelButtonKey,
  });

  final List<InteractionQuestion> questions;
  final String? description;
  final KiteonStrings strings;
  final bool busy;
  final String cancelLabel;
  final Key? minimizeKey;
  final Key? cancelButtonKey;
  final VoidCallback onMinimize;
  final VoidCallback onCancel;
  final void Function(Map<String, Object?> answers, String? singleOptionId) onSubmit;

  @override
  State<_StructuredQuestionForm> createState() => _StructuredQuestionFormState();
}

class _StructuredQuestionFormState extends State<_StructuredQuestionForm> {
  int _stepIndex = 0;
  final Map<int, Set<int>> _selectedOptionIndices = {};
  final Map<int, bool> _otherEnabled = {};
  final Map<int, TextEditingController> _otherControllers = {};

  static String _questionsSignature(List<InteractionQuestion> qs) {
    final buf = StringBuffer();
    for (final q in qs) {
      buf
        ..write(q.id ?? '')
        ..write('|')
        ..write(q.question)
        ..write('|')
        ..write(q.multiSelect)
        ..write('|')
        ..write(q.allowOther)
        ..write('|');
      for (final o in q.options) {
        buf
          ..write(o.label)
          ..write(':')
          ..write(o.optionId ?? '')
          ..write(',');
      }
      buf.write(';');
    }
    return buf.toString();
  }

  @override
  void didUpdateWidget(covariant _StructuredQuestionForm oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_questionsSignature(oldWidget.questions) != _questionsSignature(widget.questions)) {
      for (final ctrl in _otherControllers.values) {
        ctrl.dispose();
      }
      _otherControllers.clear();
      _selectedOptionIndices.clear();
      _otherEnabled.clear();
      _stepIndex = 0;
    } else if (widget.questions.isNotEmpty && _stepIndex >= widget.questions.length) {
      _stepIndex = widget.questions.length - 1;
    }
  }

  @override
  void dispose() {
    for (final ctrl in _otherControllers.values) {
      ctrl.dispose();
    }
    super.dispose();
  }

  TextEditingController _controllerFor(int idx) =>
      _otherControllers.putIfAbsent(idx, TextEditingController.new);

  bool _isQuestionAnswered(int idx) {
    if (idx < 0 || idx >= widget.questions.length) return false;
    final q = widget.questions[idx];
    final selected = _selectedOptionIndices[idx] ?? const <int>{};
    final otherText = _otherControllers[idx]?.text.trim() ?? '';
    final usingOther = q.options.isEmpty || (_otherEnabled[idx] == true);
    if (q.multiSelect) {
      return selected.isNotEmpty || (usingOther && otherText.isNotEmpty);
    }
    if (usingOther) {
      return otherText.isNotEmpty;
    }
    return selected.isNotEmpty;
  }

  bool get _allAnswered {
    for (var i = 0; i < widget.questions.length; i += 1) {
      if (!_isQuestionAnswered(i)) return false;
    }
    return widget.questions.isNotEmpty;
  }

  void _toggleOption(int qIdx, InteractionQuestion q, int optIdx) {
    setState(() {
      final set = _selectedOptionIndices.putIfAbsent(qIdx, () => <int>{});
      if (q.multiSelect) {
        if (!set.remove(optIdx)) {
          set.add(optIdx);
        }
      } else {
        set
          ..clear()
          ..add(optIdx);
        _otherEnabled[qIdx] = false;
      }
    });
  }

  void _toggleOther(int qIdx, InteractionQuestion q) {
    setState(() {
      if (q.multiSelect) {
        final next = !(_otherEnabled[qIdx] == true);
        _otherEnabled[qIdx] = next;
      } else {
        _selectedOptionIndices[qIdx]?.clear();
        _otherEnabled[qIdx] = true;
      }
    });
  }

  void _handleSubmit() {
    if (!_allAnswered || widget.busy) return;
    final answers = <String, Object?>{};
    String? singleOptionId;
    for (var i = 0; i < widget.questions.length; i += 1) {
      final q = widget.questions[i];
      final key = resolveQuestionAnswerKey(widget.questions, i);
      final selected = _selectedOptionIndices[i] ?? const <int>{};
      final otherText = _otherControllers[i]?.text.trim() ?? '';
      final usingOther = q.options.isEmpty || (_otherEnabled[i] == true);

      if (q.multiSelect) {
        final ordered = <String>[];
        for (var optIdx = 0; optIdx < q.options.length; optIdx += 1) {
          if (selected.contains(optIdx)) {
            ordered.add(q.options[optIdx].effectiveValue);
          }
        }
        if (usingOther && otherText.isNotEmpty) {
          ordered.add(otherText);
        }
        answers[key] = ordered;
      } else if (usingOther && otherText.isNotEmpty) {
        answers[key] = otherText;
      } else if (selected.isNotEmpty) {
        final chosenIdx = selected.first;
        if (chosenIdx >= 0 && chosenIdx < q.options.length) {
          final chosenOpt = q.options[chosenIdx];
          answers[key] = chosenOpt.effectiveValue;
          if (widget.questions.length == 1 &&
              chosenOpt.optionId != null &&
              chosenOpt.optionId!.isNotEmpty) {
            singleOptionId = chosenOpt.optionId;
          }
        }
      }
    }
    widget.onSubmit(answers, singleOptionId);
  }

  @override
  Widget build(BuildContext context) {
    if (widget.questions.isEmpty) return const SizedBox.shrink();
    final c = context.colors;
    final s = widget.strings;
    final accent = c.interactionAskForeground;
    final safeStep = _stepIndex.clamp(0, widget.questions.length - 1);
    final q = widget.questions[safeStep];
    final selected = _selectedOptionIndices[safeStep] ?? const <int>{};
    final otherOn = q.options.isEmpty || (_otherEnabled[safeStep] == true);
    final desc = widget.description?.trim();
    final showDesc = safeStep == 0 &&
        desc != null &&
        desc.isNotEmpty &&
        desc.toLowerCase() != q.question.trim().toLowerCase();
    final isLastStep = safeStep >= widget.questions.length - 1;
    final currentAnswered = _isQuestionAnswered(safeStep);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Icon(Icons.help_outline, size: 17, color: accent),
            const SizedBox(width: 7),
            Expanded(
              child: Wrap(
                spacing: 6,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    s.questionCardTitle,
                    style: TextStyle(
                      fontWeight: FontWeight.w700,
                      fontSize: AppType.uiCaption,
                      color: accent,
                    ),
                  ),
                  if (widget.questions.length > 1)
                    _QuestionTagChip(
                      label: s.questionStepCounter(safeStep + 1, widget.questions.length),
                      color: accent,
                      bg: c.interactionAskSurface,
                    ),
                  if (q.header != null && q.header!.isNotEmpty)
                    _QuestionTagChip(
                      label: q.header!,
                      color: c.foregroundSubtle,
                      bg: c.surface,
                    ),
                  if (q.multiSelect)
                    _QuestionTagChip(
                      label: s.questionMultiSelectHint,
                      color: accent,
                      bg: c.interactionAskSurface,
                    ),
                ],
              ),
            ),
            IconButton(
              key: widget.minimizeKey,
              visualDensity: VisualDensity.compact,
              constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
              padding: EdgeInsets.zero,
              tooltip: s.minimizeBannerTooltip,
              icon: Icon(Icons.remove, size: 18, color: c.foregroundSubtle),
              onPressed: widget.onMinimize,
            ),
          ],
        ),
        const SizedBox(height: 6),
        if (widget.questions.length > 1) ...[
          QuestionStepDots(
            totalSteps: widget.questions.length,
            currentStep: safeStep,
            isStepAnswered: _isQuestionAnswered,
            isZh: s.isZh,
            onSelectStep: (idx) => setState(() => _stepIndex = idx),
          ),
          const SizedBox(height: 6),
        ],
        Text(
          q.question,
          style: const TextStyle(fontSize: AppType.uiBase, fontWeight: FontWeight.w600, height: 1.35),
        ),
        if (showDesc) ...[
          const SizedBox(height: 4),
          Text(
            desc,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle, height: 1.35),
          ),
        ],
        const SizedBox(height: 8),
        WideTwoColumnGrid(
          columnSpacing: 8,
          rowSpacing: 6,
          children: [
            for (final (optIdx, opt) in q.options.indexed)
              Builder(
                builder: (_) {
                  final isSelected = selected.contains(optIdx);
                  return Material(
                    color: isSelected ? c.interactionAskSurface : c.surface,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                      side: BorderSide(
                        color: isSelected ? accent.withValues(alpha: 0.55) : c.borderFaint,
                      ),
                    ),
                    child: InkWell(
                      key: Key('question_opt_${safeStep}_$optIdx'),
                      borderRadius: BorderRadius.circular(10),
                      onTap: widget.busy ? null : () => _toggleOption(safeStep, q, optIdx),
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(minHeight: 38),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.center,
                            children: [
                              Icon(
                                q.multiSelect
                                    ? (isSelected ? Icons.check_box : Icons.check_box_outline_blank)
                                    : (isSelected ? Icons.radio_button_checked : Icons.radio_button_off),
                                size: 18,
                                color: isSelected ? accent : c.foregroundSubtle,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(
                                      opt.label,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: AppType.uiSm,
                                        fontWeight: isSelected ? FontWeight.w600 : FontWeight.w500,
                                        color: isSelected ? accent : c.foreground,
                                      ),
                                    ),
                                    if (opt.description != null && opt.description!.isNotEmpty) ...[
                                      const SizedBox(height: 2),
                                      Text(
                                        opt.description!,
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: AppType.uiXs,
                                          color: c.foregroundSubtle,
                                          height: 1.3,
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
          ],
        ),
        if (q.options.isNotEmpty) const SizedBox(height: 6),
        if (q.allowOther && q.options.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Material(
              color: otherOn ? c.interactionAskSurface : c.surface,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
                side: BorderSide(
                  color: otherOn ? accent.withValues(alpha: 0.55) : c.borderFaint,
                ),
              ),
              child: InkWell(
                key: Key('question_other_opt_$safeStep'),
                borderRadius: BorderRadius.circular(10),
                onTap: widget.busy ? null : () => _toggleOther(safeStep, q),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 38),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                    child: Row(
                      children: [
                        Icon(
                          q.multiSelect
                              ? (otherOn ? Icons.check_box : Icons.check_box_outline_blank)
                              : (otherOn ? Icons.radio_button_checked : Icons.radio_button_off),
                          size: 18,
                          color: otherOn ? accent : c.foregroundSubtle,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            s.questionOtherOption,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: AppType.uiSm,
                              fontWeight: otherOn ? FontWeight.w600 : FontWeight.w500,
                              color: otherOn ? accent : c.foreground,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        if (otherOn) ...[
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: TextField(
              key: Key('question_other_input_$safeStep'),
              controller: _controllerFor(safeStep),
              enabled: !widget.busy,
              minLines: 1,
              maxLines: 2,
              maxLength: 2000,
              style: const TextStyle(fontSize: AppType.mobileInputSafe),
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                isDense: true,
                hintText: s.questionOtherInputHint,
                counterText: '',
                contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              ),
            ),
          ),
        ],
        const SizedBox(height: 2),
        Align(
          alignment: Alignment.centerRight,
          child: Wrap(
            spacing: 8,
            runSpacing: 6,
            alignment: WrapAlignment.end,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              TextButton(
                key: widget.cancelButtonKey,
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  minimumSize: const Size(0, 30),
                ),
                onPressed: widget.busy ? null : widget.onCancel,
                child: Text(
                  widget.cancelLabel,
                  style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle),
                ),
              ),
              if (safeStep > 0)
                OutlinedButton(
                  key: const Key('question_prev_btn'),
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    minimumSize: const Size(0, 30),
                  ),
                  onPressed: widget.busy ? null : () => setState(() => _stepIndex = safeStep - 1),
                  child: Text(s.questionPrevAction, style: const TextStyle(fontSize: AppType.uiXs)),
                ),
              if (!isLastStep)
                FilledButton(
                  key: const Key('question_next_btn'),
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    backgroundColor: accent,
                    foregroundColor: c.onBrandAccent,
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                    minimumSize: const Size(0, 30),
                  ),
                  onPressed: (widget.busy || !currentAnswered)
                      ? null
                      : () => setState(() => _stepIndex = safeStep + 1),
                  child: Text(s.questionNextAction, style: const TextStyle(fontSize: AppType.uiXs)),
                )
              else
                FilledButton(
                  key: const Key('question_submit_btn'),
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    backgroundColor: accent,
                    foregroundColor: c.onBrandAccent,
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                    minimumSize: const Size(0, 30),
                  ),
                  onPressed: (widget.busy || !_allAnswered) ? null : _handleSubmit,
                  child: Text(s.questionSubmitAction, style: const TextStyle(fontSize: AppType.uiXs)),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

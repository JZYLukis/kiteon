import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';

class WorkItemPromptCollapsedStrip extends StatelessWidget {
  const WorkItemPromptCollapsedStrip({
    super.key,
    required this.strings,
    required this.onExpand,
  });

  final KiteonStrings strings;
  final VoidCallback onExpand;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final amberBg = c.warning.withValues(alpha: isDark ? 0.14 : 0.08);
    final amberBorder = c.warning.withValues(alpha: isDark ? 0.45 : 0.30);
    return Material(
      key: const Key('work_item_prompt_collapsed_strip'),
      color: amberBg,
      child: InkWell(
        onTap: onExpand,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            border: Border(
              top: BorderSide(color: amberBorder),
              bottom: BorderSide(color: amberBorder),
            ),
          ),
          child: Row(
            children: [
              Icon(Icons.diamond_outlined, size: 14, color: c.warning),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  strings.workItemsExpandPrompt,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: AppType.uiSm,
                    fontWeight: FontWeight.w600,
                    color: c.warning,
                  ),
                ),
              ),
              Icon(Icons.expand_less_rounded, size: 18, color: c.warning),
            ],
          ),
        ),
      ),
    );
  }
}

class WorkItemDecisionOptionTile extends StatelessWidget {
  const WorkItemDecisionOptionTile({
    super.key,
    required this.option,
    required this.multi,
    required this.selected,
    required this.strings,
    required this.enabled,
    required this.onTap,
  });

  final WorkItemDecisionOption option;
  final bool multi;
  final bool selected;
  final KiteonStrings strings;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Material(
        color: selected
            ? c.brandAccent.withValues(alpha: AppAlpha.light)
            : c.surface,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        child: InkWell(
          borderRadius: BorderRadius.circular(AppRadius.sm),
          onTap: enabled ? onTap : null,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(AppRadius.sm),
              border: Border.all(
                color: selected ? c.brandAccent : c.border,
                width: selected ? 1.4 : 1,
              ),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(
                    multi
                        ? (selected
                            ? Icons.check_box_rounded
                            : Icons.check_box_outline_blank_rounded)
                        : (selected
                            ? Icons.radio_button_checked_rounded
                            : Icons.radio_button_off_rounded),
                    size: 18,
                    color: selected ? c.brandAccentBright : c.foregroundSubtlest,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 6,
                        runSpacing: 3,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            option.label,
                            style: TextStyle(
                              fontSize: AppType.uiCaption,
                              fontWeight:
                                  selected ? FontWeight.w700 : FontWeight.w500,
                              color: c.foreground,
                            ),
                          ),
                          if (option.recommended)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 6, vertical: 1),
                              decoration: BoxDecoration(
                                color: c.accent,
                                borderRadius:
                                    BorderRadius.circular(AppRadius.pill),
                                border: Border.all(
                                    color: c.brandAccent.withValues(alpha: 0.4)),
                              ),
                              child: Text(
                                strings.workItemsRecommended,
                                style: TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w700,
                                  color: c.brandAccentBright,
                                ),
                              ),
                            ),
                        ],
                      ),
                      if (option.detail != null &&
                          option.detail!.trim().isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(
                          option.detail!,
                          style: TextStyle(
                            fontSize: AppType.uiXs,
                            color: c.foregroundSubtle,
                            height: 1.35,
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
  }
}

class WorkItemOtherOptionTile extends StatelessWidget {
  const WorkItemOtherOptionTile({
    super.key,
    required this.multi,
    required this.selected,
    required this.controller,
    required this.focusNode,
    required this.strings,
    required this.enabled,
    required this.onSelect,
    required this.onChanged,
  });

  final bool multi;
  final bool selected;
  final TextEditingController controller;
  final FocusNode focusNode;
  final KiteonStrings strings;
  final bool enabled;
  final VoidCallback onSelect;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Material(
      color: selected
          ? c.brandAccent.withValues(alpha: AppAlpha.light)
          : c.surface,
      borderRadius: BorderRadius.circular(AppRadius.sm),
      child: InkWell(
        key: const Key('work_item_opt_other'),
        borderRadius: BorderRadius.circular(AppRadius.sm),
        onTap: enabled ? onSelect : null,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(AppRadius.sm),
            border: Border.all(
              color: selected ? c.brandAccent : c.border,
              width: selected ? 1.4 : 1,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(
                    multi
                        ? (selected
                            ? Icons.check_box_rounded
                            : Icons.check_box_outline_blank_rounded)
                        : (selected
                            ? Icons.radio_button_checked_rounded
                            : Icons.radio_button_off_rounded),
                    size: 18,
                    color: selected ? c.brandAccentBright : c.foregroundSubtlest,
                  ),
                  const SizedBox(width: 8),
                  Text(
                    strings.workItemsOtherOption,
                    style: TextStyle(
                      fontSize: AppType.uiCaption,
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                      color: c.foreground,
                    ),
                  ),
                ],
              ),
              if (selected) ...[
                const SizedBox(height: 8),
                TextField(
                  key: const Key('work_item_other_input'),
                  controller: controller,
                  focusNode: focusNode,
                  minLines: 2,
                  maxLines: 5,
                  enabled: enabled,
                  onChanged: onChanged,
                  decoration: InputDecoration(
                    hintText: strings.workItemsOtherHint,
                    isDense: true,
                    filled: true,
                    fillColor: c.inputSurface,
                    contentPadding: const EdgeInsets.all(10),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(AppRadius.sm),
                      borderSide: BorderSide(color: c.border),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/config_option_l10n.dart';
import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/session_controller.dart';
import 'brand_logo.dart';
import 'composer_dual_control_pills.dart';
import 'task_home_model.dart';
import 'wide_layout_widgets.dart';

const Set<String> _modelTierParenTokens = {
  'low',
  'medium',
  'high',
  'xhigh',
  'max',
  'fast',
  'pro',
  'mini',
  'flash',
  'nano',
  'lite',
  'neon',
  'carbon',
  'argon',
  'hydrogen',
};

/// Strips a single trailing balanced `(...)` qualifier (including nested parens
/// such as `deepseek-v4.1-flash (OpenCode Go (Chat))`) unless the parenthesized
/// text represents a model variant/reasoning tier.
String _stripTrailingProviderParens(String name) {
  final trimmed = name.trim();
  if (!trimmed.endsWith(')')) return trimmed;
  var depth = 0;
  var openIdx = -1;
  for (var i = trimmed.length - 1; i >= 0; i--) {
    final ch = trimmed.codeUnitAt(i);
    if (ch == 0x29 /* ) */) {
      depth++;
    } else if (ch == 0x28 /* ( */) {
      depth--;
      if (depth == 0) {
        openIdx = i;
        break;
      }
    }
  }
  if (openIdx <= 0) return trimmed;
  final inner = trimmed.substring(openIdx + 1, trimmed.length - 1).trim();
  if (inner.isEmpty || _modelTierParenTokens.contains(inner.toLowerCase())) {
    return trimmed;
  }
  final prefix = trimmed.substring(0, openIdx).trim();
  return prefix.isNotEmpty ? prefix : trimmed;
}

/// Formats a compact, readable model short name for the composer chip and badges.
String formatShortModelName(String? modelId, [List<ConfigOption> options = const []]) {
  final modelOpt = options.where((o) => o.id == 'model' || o.category == 'model').firstOrNull;
  final effectiveId = (modelId != null && modelId.trim().isNotEmpty)
      ? modelId.trim()
      : (modelOpt?.currentValue.trim() ?? '');
  if (effectiveId.isEmpty) return '';
  if (modelOpt != null) {
    final matched = modelOpt.options.where((o) => o.value == effectiveId).firstOrNull;
    if (matched != null && matched.name.trim().isNotEmpty) {
      final rawName = matched.name.trim();
      final cleanName = effectiveId.contains('/') ? _stripTrailingProviderParens(rawName) : rawName;
      if (cleanName.isNotEmpty) return cleanName;
    }
  }
  final slash = effectiveId.lastIndexOf('/');
  return slash >= 0 && slash + 1 < effectiveId.length ? effectiveId.substring(slash + 1) : effectiveId;
}

/// Extracts the active reasoning/thought level label for compact display next to
/// the model name inside the unified composer pill.
String? formatShortThoughtLevel(List<ConfigOption> options, KiteonStrings s) {
  final thoughtOpt = options
      .where((o) =>
          o.id == 'thought_level' ||
          o.category == 'thought_level' ||
          o.id.toLowerCase().contains('thought') ||
          o.id.toLowerCase().contains('reason'))
      .firstOrNull;
  if (thoughtOpt == null) return null;
  final val = thoughtOpt.currentValue.trim();
  if (val.isEmpty) return null;
  final matched = thoughtOpt.options.where((o) => o.value == val).firstOrNull;
  return s.localizeThoughtLevel(val, matched?.name);
}

/// Formats token counts compactly (`950`, `18.4k`, `1.25M`).
String formatCompactTokens(int tokens) {
  if (tokens < 0) return '0';
  if (tokens < 1000) return '$tokens';
  if (tokens < 999500) {
    final k = tokens / 1000.0;
    return k >= 100 ? '${k.toStringAsFixed(0)}k' : '${k.toStringAsFixed(1)}k';
  }
  final m = tokens / 1000000.0;
  return '${m.toStringAsFixed(m >= 10 ? 1 : 2)}M';
}

/// 2px hairline context-window progress bar (kept for lightweight headers).
class ContextUsageHairline extends StatelessWidget {
  const ContextUsageHairline({
    super.key,
    required this.used,
    required this.size,
  });

  final int used;
  final int size;

  @override
  Widget build(BuildContext context) {
    if (size <= 0) return const SizedBox.shrink();
    final c = context.colors;
    final ratio = (used / size).clamp(0.0, 1.0);
    final barColor = ratio >= 0.90
        ? c.destructive
        : (ratio >= 0.75 ? c.warning : c.brandAccent);

    return SizedBox(
      key: const Key('context_usage_hairline'),
      height: 2,
      width: double.infinity,
      child: ColoredBox(
        color: c.borderFaint,
        child: FractionallySizedBox(
          alignment: Alignment.centerLeft,
          widthFactor: ratio,
          child: ColoredBox(color: barColor),
        ),
      ),
    );
  }
}

/// Dedicated Mode Picker Bottom Sheet opened from the outlined Mode pill above
/// the composer bubble.
Future<void> showModePickerSheet({
  required BuildContext context,
  required SessionController controller,
  required ThreadSummary thread,
  required KiteonStrings strings,
}) {
  FocusManager.instance.primaryFocus?.unfocus();
  final origHostKey = controller.activeHostKey;
  final origThreadId = thread.threadId;

  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    constraints: wideSheetConstraints(context),
    builder: (sheetCtx) {
      return ListenableBuilder(
        listenable: controller,
        builder: (ctx, _) {
          final c = ctx.colors;
          final stillSameThread = controller.activeHostKey == origHostKey &&
              (controller.selectedThreadId == origThreadId ||
                  controller.pinnedPaneThreadIds.contains(origThreadId));
          final timeline =
              stillSameThread ? controller.timelineFor(origThreadId) : null;
          final config = timeline?.config ?? const SessionConfigSnapshot();
          final canMutate = controller.isConnected && stillSameThread;

          final dualControls = hasDualPlanPermissionControls(config);
          final modeOpt = dualControls
              ? findPermissionConfigOption(config)
              : config.configOptions.where((o) => o.category == 'mode' || o.id == 'mode').firstOrNull;
          final currentSelection = dualControls
              ? (modeOpt?.currentValue ?? '')
              : (config.currentModeId ?? '');
          final modeChoices = modeOpt != null && modeOpt.options.isNotEmpty
              ? modeOpt.options.map((o) => (id: o.value, label: strings.localizeModeName(o.value, o.name))).toList(growable: false)
              : [
                  (id: 'code', label: strings.localizeModeName('code')),
                  (id: 'architect', label: strings.localizeModeName('architect')),
                  (id: 'ask', label: strings.localizeModeName('ask')),
                ];

          final maxH = MediaQuery.sizeOf(ctx).height * 0.72;
          return SafeArea(
            top: false,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: maxH),
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (dualControls) ...[
                      Builder(
                        builder: (_) {
                          final planOpt = findPlanConfigOption(config);
                          final isPlan =
                              planOpt?.currentValue.toLowerCase() == 'plan';
                          if (planOpt == null) return const SizedBox.shrink();
                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                strings.dualControlPlanHeading,
                                style: const TextStyle(
                                  fontSize: AppType.uiLg,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              const SizedBox(height: 6),
                              SwitchListTile(
                                key: const Key('mode_sheet_plan_switch'),
                                contentPadding: EdgeInsets.zero,
                                value: isPlan,
                                title: Text(strings.dualControlPlanLabel),
                                onChanged: !canMutate
                                    ? null
                                    : (next) {
                                        controller.setConfigOption(
                                          planOpt.id,
                                          next
                                              ? 'plan'
                                              : nextPlanToggleValue(planOpt),
                                          threadId: origThreadId,
                                        );
                                      },
                              ),
                              const SizedBox(height: 10),
                            ],
                          );
                        },
                      ),
                    ],
                    Text(
                      dualControls
                          ? strings.dualControlPermissionHeading
                          : strings.modeLabel,
                      style: const TextStyle(fontSize: AppType.uiLg, fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 8),
                    WideTwoColumnGrid(
                      key: const Key('mode_picker_grid'),
                      rowSpacing: 6,
                      children: [
                        for (final choice in modeChoices)
                          Builder(
                            builder: (_) {
                              final selected = currentSelection == choice.id;
                              final lower = choice.id.toLowerCase();
                              final isYolo =
                                  lower == 'yolo' || lower == 'full_access' || lower == 'bypasspermissions';
                              final desc = strings.localizeModeDescription(choice.id);
                              return Material(
                                color: selected ? c.selected : Colors.transparent,
                                borderRadius: BorderRadius.circular(AppRadius.sm),
                                child: InkWell(
                                  key: Key('mode_choice_${choice.id}'),
                                  borderRadius: BorderRadius.circular(AppRadius.sm),
                                  onTap: !canMutate
                                      ? null
                                      : () {
                                          Navigator.of(sheetCtx).pop();
                                          if (dualControls && modeOpt != null) {
                                            controller.setConfigOption(
                                              modeOpt.id,
                                              choice.id,
                                              threadId: origThreadId,
                                            );
                                          } else {
                                            controller.setMode(
                                              choice.id,
                                              threadId: origThreadId,
                                            );
                                          }
                                        },
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                                    child: Row(
                                      children: [
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment: CrossAxisAlignment.start,
                                            children: [
                                              Text(
                                                choice.label,
                                                style: TextStyle(
                                                  fontSize: AppType.uiBase,
                                                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                                                  color: isYolo ? c.warning : c.foreground,
                                                ),
                                              ),
                                              if (desc.isNotEmpty) ...[
                                                const SizedBox(height: 2),
                                                Text(
                                                  desc,
                                                  style: TextStyle(
                                                    fontSize: AppType.uiSm,
                                                    color: c.foregroundSubtle,
                                                  ),
                                                ),
                                              ],
                                            ],
                                          ),
                                        ),
                                        if (selected)
                                          Icon(
                                            Icons.check,
                                            size: 18,
                                            color: isYolo ? c.warning : c.foregroundSubtle,
                                          ),
                                      ],
                                    ),
                                  ),
                                ),
                              );
                            },
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      );
    },
  );
}

/// Model, Reasoning-Level Slider & Session Controls Bottom Sheet opened from
/// the composer model trigger (or session controls shortcut).
///
/// Features:
/// - Collapsible provider-grouped model list with real brand SVG logos, auto-scroll
///   to active selection, and live search filter when > 8 models
/// - Tactile gradient Thought/Reasoning Level slider (tap or drag)
/// - Context window usage summary card + optional mode chips + cross-engine handoff row
Future<void> showSessionControlsSheet({
  required BuildContext context,
  required SessionController controller,
  required ThreadSummary thread,
  required KiteonStrings strings,
  VoidCallback? onOpenEngineHandoff,
  bool includeModeSection = false,
}) {
  FocusManager.instance.primaryFocus?.unfocus();
  final origHostKey = controller.activeHostKey;
  final origThreadId = thread.threadId;

  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    constraints: wideSheetConstraints(context),
    builder: (sheetCtx) {
      return ListenableBuilder(
        listenable: controller,
        builder: (ctx, _) {
          final c = ctx.colors;
          final stillSameThread = controller.activeHostKey == origHostKey &&
              (controller.selectedThreadId == origThreadId ||
                  controller.pinnedPaneThreadIds.contains(origThreadId));
          final liveThread = stillSameThread
              ? (controller.threadById(origThreadId) ?? thread)
              : thread;
          final timeline =
              stillSameThread ? controller.timelineFor(origThreadId) : null;
          final config = timeline?.config ?? const SessionConfigSnapshot();
          final effectiveStatus =
              (timeline != null && !timeline.isCachedPreview) ? timeline.status : liveThread.status;
          final liveIsRunning = effectiveStatus == 'running' || effectiveStatus == 'waiting_permission';
          final maxH = MediaQuery.sizeOf(ctx).height * 0.82;
          final canMutate = controller.isConnected && stillSameThread;

          final modeOpt =
              config.configOptions.where((o) => o.category == 'mode' || o.id == 'mode').firstOrNull;
          final modeChoices = modeOpt != null && modeOpt.options.isNotEmpty
              ? modeOpt.options.map((o) => (id: o.value, label: strings.localizeModeName(o.value, o.name))).toList(growable: false)
              : [
                  (id: 'code', label: strings.localizeModeName('code')),
                  (id: 'architect', label: strings.localizeModeName('architect')),
                  (id: 'ask', label: strings.localizeModeName('ask')),
                ];

          final modelOpt = config.configOptions
              .where((o) => (o.id == 'model' || o.category == 'model') && o.options.isNotEmpty)
              .firstOrNull;
          final thoughtOpt = config.configOptions
              .where((o) =>
                  (o.id == 'thought_level' ||
                      o.category == 'thought_level' ||
                      o.id.toLowerCase().contains('thought') ||
                      o.id.toLowerCase().contains('reason')) &&
                  o.options.isNotEmpty)
              .firstOrNull;
          final otherOptions = config.configOptions
              .where((o) =>
                  o != modeOpt &&
                  o != modelOpt &&
                  o != thoughtOpt &&
                  o.category != 'mode' &&
                  o.id != 'mode' &&
                  o.options.isNotEmpty)
              .toList(growable: false);

          final used = config.contextUsed;
          final size = config.contextSize;
          final hasUsage = used != null && size != null && size > 0;
          final ratio = hasUsage ? (used / size).clamp(0.0, 1.0) : 0.0;
          final pct = (ratio * 100).round();
          final bottomInset = MediaQuery.viewInsetsOf(ctx).bottom;

          return Padding(
            padding: EdgeInsets.only(bottom: bottomInset),
            child: SafeArea(
              top: false,
              child: ConstrainedBox(
                constraints: BoxConstraints(maxHeight: maxH),
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 18),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (modelOpt != null) ...[
                        _GroupHeader(strings.modelLabel),
                        const SizedBox(height: 6),
                        _GroupedModelList(
                          key: ValueKey('session_model_list_${modelOpt.id}'),
                          option: modelOpt,
                          strings: strings,
                          canMutate: canMutate,
                          onSelect: (val) {
                            Navigator.of(sheetCtx).pop();
                            controller.setConfigOption(
                              modelOpt.id,
                              val,
                              threadId: origThreadId,
                            );
                          },
                        ),
                      ],
                      if (thoughtOpt != null) ...[
                        const SizedBox(height: 16),
                        ThoughtLevelSlider(
                          key: Key('thought_slider_${thoughtOpt.id}'),
                          strings: strings,
                          choices: [
                            for (final v in thoughtOpt.options)
                              (
                                value: v.value,
                                label: strings.localizeThoughtLevel(v.value, v.name),
                              ),
                          ],
                          currentValue: thoughtOpt.currentValue,
                          enabled: canMutate,
                          onChanged: (val) {
                            controller.setConfigOption(
                              thoughtOpt.id,
                              val,
                              threadId: origThreadId,
                            );
                          },
                        ),
                      ],
                      if (includeModeSection) ...[
                        const SizedBox(height: 16),
                        _GroupHeader(strings.modeLabel),
                        const SizedBox(height: 6),
                        Wrap(
                          spacing: 8,
                          runSpacing: 6,
                          children: [
                            for (final choice in modeChoices)
                              ChoiceChip(
                                key: Key('mode_choice_${choice.id}'),
                                label: ConstrainedBox(
                                  constraints: const BoxConstraints(maxWidth: 240),
                                  child: Text(
                                    choice.label,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: AppType.uiSm,
                                      fontWeight: config.currentModeId == choice.id
                                          ? FontWeight.w700
                                          : FontWeight.w500,
                                    ),
                                  ),
                                ),
                                selected: config.currentModeId == choice.id,
                                onSelected: !canMutate
                                    ? null
                                    : (_) {
                                        Navigator.of(sheetCtx).pop();
                                        controller.setMode(
                                          choice.id,
                                          threadId: origThreadId,
                                        );
                                      },
                              ),
                          ],
                        ),
                      ],
                      for (final opt in otherOptions) ...[
                        const SizedBox(height: 14),
                        _GroupHeader(localizeConfigOptionName(opt, strings)),
                        const SizedBox(height: 6),
                        Wrap(
                          spacing: 8,
                          runSpacing: 6,
                          children: [
                            for (final val in opt.options)
                              ChoiceChip(
                                key: Key('config_choice_${opt.id}_${val.value}'),
                                label: ConstrainedBox(
                                  constraints: const BoxConstraints(maxWidth: 240),
                                  child: Text(
                                    localizeConfigOptionValue(
                                      opt,
                                      val,
                                      strings,
                                    ),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: AppType.uiSm,
                                      fontWeight: opt.currentValue == val.value
                                          ? FontWeight.w700
                                          : FontWeight.w500,
                                    ),
                                  ),
                                ),
                                selected: opt.currentValue == val.value,
                                onSelected: !canMutate
                                    ? null
                                    : (_) {
                                        Navigator.of(sheetCtx).pop();
                                        controller.setConfigOption(
                                          opt.id,
                                          val.value,
                                          threadId: origThreadId,
                                        );
                                      },
                              ),
                          ],
                        ),
                      ],
                      if (hasUsage &&
                          controller.supportsCommandsAndContextFor(liveThread)) ...[
                        const SizedBox(height: 14),
                        Container(
                          key: const Key('session_context_usage_card'),
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                          decoration: BoxDecoration(
                            color: c.surface,
                            borderRadius: BorderRadius.circular(AppRadius.sm),
                            border: Border.all(color: c.borderFaint),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      strings.contextUsageLabel,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: AppType.uiXs,
                                        fontWeight: FontWeight.w600,
                                        color: c.foregroundSubtle,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  ConstrainedBox(
                                    constraints: const BoxConstraints(maxWidth: 190),
                                    child: FittedBox(
                                      fit: BoxFit.scaleDown,
                                      alignment: Alignment.centerRight,
                                      child: Text(
                                        '${formatCompactTokens(used)} / ${formatCompactTokens(size)} ($pct%)',
                                        maxLines: 1,
                                        style: TextStyle(
                                          fontSize: AppType.uiXs,
                                          fontFamily: 'monospace',
                                          fontWeight: FontWeight.w600,
                                          color: ratio >= 0.90
                                              ? c.destructive
                                              : (ratio >= 0.75 ? c.warning : c.foreground),
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 6),
                              ClipRRect(
                                borderRadius: BorderRadius.circular(AppRadius.pill),
                                child: LinearProgressIndicator(
                                  value: ratio,
                                  minHeight: 5,
                                  backgroundColor: c.borderFaint,
                                  valueColor: AlwaysStoppedAnimation<Color>(
                                    ratio >= 0.90
                                        ? c.destructive
                                        : (ratio >= 0.75 ? c.warning : c.brandAccent),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                      if (onOpenEngineHandoff != null &&
                          controller.supportsCrossEngineHandoffFor(liveThread) &&
                          controller.enginesForThread(liveThread).length >= 2) ...[
                        const SizedBox(height: 14),
                        const Divider(height: 1),
                        const SizedBox(height: 8),
                        ListTile(
                          key: const Key('session_controls_switch_engine_row'),
                          contentPadding: EdgeInsets.zero,
                          dense: true,
                          leading: Icon(Icons.swap_horiz, size: 18, color: c.brandAccentBright),
                          title: Text(
                            '${strings.switchEngineTitle} (${formatDisplayEngineId(liveThread.activeEngineId, connectorId: liveThread.connectorId)})',
                            style: const TextStyle(fontSize: AppType.uiCaption, fontWeight: FontWeight.w600),
                          ),
                          subtitle: Text(
                            liveIsRunning ? strings.engineBusyHint : strings.switchEngineRowHint,
                            style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle),
                          ),
                          trailing: Icon(Icons.chevron_right, size: 18, color: c.foregroundSubtlest),
                          onTap: !canMutate || liveIsRunning
                              ? null
                              : () {
                                  Navigator.of(sheetCtx).pop();
                                  onOpenEngineHandoff();
                                },
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      );
    },
  );
}

String _providerGroupNameForModel(ConfigOptionValue v) {
  final val = v.value.trim();
  if (val.contains('/')) {
    final prefix = val.substring(0, val.indexOf('/')).trim();
    if (prefix.isNotEmpty) {
      final lower = prefix.toLowerCase();
      if (lower.contains('bigmodel')) return 'BigModel';
      if (lower.contains('zai')) return 'Z.AI';
      if (lower.contains('moonshot')) return 'Moonshot';
      if (lower.contains('opencode')) return 'OpenCode';
      if (lower.contains('openrouter')) return 'OpenRouter';
      if (lower.contains('anthropic')) return 'Anthropic';
      if (lower.contains('openai')) return 'OpenAI';
      if (lower.contains('deepseek')) return 'DeepSeek';
      if (lower.contains('google') || lower.contains('gemini')) return 'Google';
      return prefix;
    }
  }
  return '';
}

/// Provider-grouped collapsible model selector with brand SVG logos, auto-scroll
/// to the active row, and search filtering when > 8 models are available.
class _GroupedModelList extends StatefulWidget {
  const _GroupedModelList({
    super.key,
    required this.option,
    required this.strings,
    required this.canMutate,
    required this.onSelect,
  });

  final ConfigOption option;
  final KiteonStrings strings;
  final bool canMutate;
  final ValueChanged<String> onSelect;

  @override
  State<_GroupedModelList> createState() => _GroupedModelListState();
}

class _GroupedModelListState extends State<_GroupedModelList> {
  final TextEditingController _filterCtrl = TextEditingController();
  final GlobalKey _selectedKey = GlobalKey();
  final Map<String, bool> _collapsedByGroup = {};
  String _query = '';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final ctx = _selectedKey.currentContext;
      if (ctx != null) {
        Scrollable.ensureVisible(ctx, alignment: 0.4);
      }
    });
  }

  @override
  void dispose() {
    _filterCtrl.dispose();
    super.dispose();
  }

  Widget _buildModelRow(BuildContext context, ConfigOptionValue val, bool selected) {
    final c = context.colors;
    final cleanLabel = val.value.contains('/')
        ? _stripTrailingProviderParens(val.name.trim())
        : val.name.trim();
    final displayTitle = cleanLabel.isNotEmpty ? cleanLabel : val.value;
    final asset = brandLogoAsset('${val.value} ${val.name}');

    final row = Material(
      color: selected ? c.selected : Colors.transparent,
      borderRadius: BorderRadius.circular(AppRadius.sm),
      child: InkWell(
        key: Key('config_choice_${widget.option.id}_${val.value}'),
        borderRadius: BorderRadius.circular(AppRadius.sm),
        onTap: !widget.canMutate ? null : () => widget.onSelect(val.value),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 40),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            child: Row(
              children: [
                SizedBox(
                  width: 18,
                  height: 18,
                  child: Center(
                    child: asset != null
                        ? BrandLogo(asset: asset, size: 17)
                        : Container(
                            width: 6,
                            height: 6,
                            decoration: BoxDecoration(
                              color: c.foregroundSubtlest,
                              shape: BoxShape.circle,
                            ),
                          ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    displayTitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: AppType.uiCaption,
                      fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                      color: c.foreground,
                    ),
                  ),
                ),
                SizedBox(
                  width: 24,
                  child: selected
                      ? Icon(Icons.check, size: 17, color: c.foregroundSubtle)
                      : null,
                ),
              ],
            ),
          ),
        ),
      ),
    );
    return selected ? KeyedSubtree(key: _selectedKey, child: row) : row;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final opt = widget.option;
    final seenValues = <String>{};
    final uniqueOptions = <ConfigOptionValue>[];
    for (final v in opt.options) {
      if (seenValues.add(v.value)) {
        uniqueOptions.add(v);
      }
    }
    final showFilter = uniqueOptions.length > 8;
    final needle = showFilter ? _query.trim().toLowerCase() : '';
    final filtered = needle.isEmpty
        ? uniqueOptions
        : uniqueOptions
            .where(
              (v) => v.name.toLowerCase().contains(needle) || v.value.toLowerCase().contains(needle),
            )
            .toList(growable: false);

    // Group by provider prefix when multiple distinct providers exist.
    final groups = <String, List<ConfigOptionValue>>{};
    for (final v in filtered) {
      final g = _providerGroupNameForModel(v);
      groups.putIfAbsent(g, () => []).add(v);
    }
    final useGroups = groups.length > 1 || (groups.length == 1 && groups.keys.first.isNotEmpty);
    final selectedGroupKey = groups.entries
        .where((e) => e.value.any((v) => v.value == opt.currentValue))
        .map((e) => e.key)
        .firstOrNull;
    final defaultOpen = selectedGroupKey ?? (groups.isNotEmpty ? groups.keys.first : '');

    bool isGroupCollapsed(String key) =>
        needle.isEmpty && (_collapsedByGroup[key] ?? (key != defaultOpen));

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (showFilter) ...[
          TextField(
            key: const Key('session_controls_model_filter_field'),
            controller: _filterCtrl,
            onChanged: (v) => setState(() => _query = v),
            style: const TextStyle(fontSize: AppType.uiCaption),
            decoration: InputDecoration(
              hintText: widget.strings.filterModelsHint,
              isDense: true,
              prefixIcon: Icon(Icons.search, size: 16, color: c.foregroundSubtlest),
              prefixIconConstraints: const BoxConstraints(minWidth: 32, minHeight: 32),
              suffixIcon: _query.isNotEmpty
                  ? IconButton(
                      padding: EdgeInsets.zero,
                      visualDensity: VisualDensity.compact,
                      tooltip: widget.strings.close,
                      icon: Icon(Icons.close, size: 15, color: c.foregroundSubtlest),
                      onPressed: () {
                        _filterCtrl.clear();
                        setState(() => _query = '');
                      },
                    )
                  : null,
              contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            ),
          ),
          const SizedBox(height: 8),
        ],
        if (filtered.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text(
              widget.strings.noMatchingModels,
              style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtlest),
            ),
          )
        else if (!useGroups)
          WideTwoColumnGrid(
            rowSpacing: 4,
            columnSpacing: 10,
            children: [
              for (final val in filtered)
                _buildModelRow(context, val, opt.currentValue == val.value),
            ],
          )
        else
          for (final entry in groups.entries) ...[
            InkWell(
              key: Key('model_group_${entry.key}'),
              borderRadius: BorderRadius.circular(AppRadius.sm),
              onTap: () => setState(
                () => _collapsedByGroup[entry.key] = !isGroupCollapsed(entry.key),
              ),
              child: Padding(
                padding: const EdgeInsets.only(left: 2, top: 8, bottom: 4),
                child: Row(
                  children: [
                    Icon(
                      isGroupCollapsed(entry.key) ? Icons.expand_more : Icons.expand_less,
                      size: 17,
                      color: c.foregroundSubtle,
                    ),
                    const SizedBox(width: 4),
                    Flexible(
                      child: Text(
                        entry.key.isEmpty ? widget.strings.modelLabel : entry.key,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: AppType.uiCaption,
                          fontWeight: FontWeight.w600,
                          color: c.foregroundSubtle,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      '${entry.value.length}',
                      style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtlest),
                    ),
                  ],
                ),
              ),
            ),
            if (!isGroupCollapsed(entry.key))
              WideTwoColumnGrid(
                rowSpacing: 4,
                columnSpacing: 10,
                children: [
                  for (final val in entry.value)
                    _buildModelRow(context, val, opt.currentValue == val.value),
                ],
              ),
          ],
      ],
    );
  }
}

/// Gradient-track reasoning/thought-level selector supporting both one-tap
/// level selection (via quick option buttons + track tap) and smooth drag.
class ThoughtLevelSlider extends StatefulWidget {
  const ThoughtLevelSlider({
    super.key,
    required this.strings,
    required this.choices,
    required this.currentValue,
    required this.enabled,
    required this.onChanged,
  });

  final KiteonStrings strings;
  final List<({String value, String label})> choices;
  final String currentValue;
  final bool enabled;
  final ValueChanged<String> onChanged;

  @override
  State<ThoughtLevelSlider> createState() => _ThoughtLevelSliderState();
}

class _ThoughtLevelSliderState extends State<ThoughtLevelSlider> {
  int _dragIndex = -1;

  int get _count => widget.choices.length;

  int get _selectedIndex {
    for (var i = 0; i < _count; i++) {
      if (widget.choices[i].value == widget.currentValue) return i;
    }
    return 0;
  }

  int get _displayIndex => _dragIndex >= 0 ? _dragIndex : _selectedIndex;

  double _progressOf(int index) => _count <= 1 ? 0.0 : index / (_count - 1);

  int _indexAtProgress(double t) => (t * (_count - 1)).round().clamp(0, _count - 1);

  @override
  Widget build(BuildContext context) {
    if (_count == 0) return const SizedBox.shrink();
    final c = context.colors;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final currentLabel = widget.choices[_displayIndex].label;
    final unavailable = widget.currentValue.isNotEmpty &&
        !widget.choices.any((item) => item.value == widget.currentValue);
    final isMax = _displayIndex == _count - 1 && _count > 1;

    final fillGreen = isDark ? const Color(0xFF22C55E) : const Color(0xFF16A34A);
    const fillTeal = Color(0xFF14B8A6);
    const fillBlue = Color(0xFF3B82F6);
    final reduceMotion = MediaQuery.disableAnimationsOf(context);

    return Opacity(
      opacity: widget.enabled ? 1.0 : 0.55,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              for (final ch in widget.choices)
                InkWell(
                  key: Key('config_choice_thought_level_${ch.value}'),
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  onTap: widget.enabled
                      ? () {
                          if (ch.value != widget.currentValue) {
                            widget.onChanged(ch.value);
                          }
                        }
                      : null,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
                    decoration: BoxDecoration(
                      color: widget.currentValue == ch.value ? c.selected : c.surface,
                      borderRadius: BorderRadius.circular(AppRadius.sm),
                      border: Border.all(
                        color: widget.currentValue == ch.value ? c.brandAccent : c.borderFaint,
                      ),
                    ),
                    child: Text(
                      ch.label,
                      style: TextStyle(
                        fontSize: AppType.uiSm,
                        fontWeight: widget.currentValue == ch.value ? FontWeight.w600 : FontWeight.w400,
                        color: c.foreground,
                      ),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 12),
          Text.rich(
            TextSpan(
              children: [
                TextSpan(
                  text: '${widget.strings.thoughtLevelHeading} ',
                  style: TextStyle(fontSize: AppType.uiCaption, color: c.foregroundSubtle),
                ),
                TextSpan(
                  text: currentLabel,
                  style: TextStyle(
                    fontSize: AppType.uiCaption,
                    fontWeight: FontWeight.w600,
                    color: c.foreground,
                  ),
                ),
              ],
            ),
          ),
          if (unavailable)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                widget.strings.thoughtLevelUnavailableHint,
                style: TextStyle(fontSize: AppType.uiXs, color: c.warning),
              ),
            ),
          const SizedBox(height: 8),
          LayoutBuilder(
            builder: (context, constraints) {
              final w = constraints.maxWidth;
              const thumb = 28.0;
              final travel = (w - thumb).clamp(1.0, double.infinity);
              final p = _progressOf(_displayIndex);
              final thumbLeft = travel * p;
              final fillWidth = thumb / 2 + travel * p;

              return GestureDetector(
                behavior: HitTestBehavior.opaque,
                onHorizontalDragStart: !widget.enabled
                    ? null
                    : (d) => setState(
                          () => _dragIndex = _indexAtProgress((d.localPosition.dx - thumb / 2) / travel),
                        ),
                onHorizontalDragUpdate: !widget.enabled
                    ? null
                    : (d) {
                        final t = ((d.localPosition.dx - thumb / 2) / travel).clamp(0.0, 1.0);
                        final idx = _indexAtProgress(t);
                        if (idx != _dragIndex) setState(() => _dragIndex = idx);
                      },
                onHorizontalDragEnd: !widget.enabled
                    ? null
                    : (_) {
                        final chosen = widget.choices[_displayIndex].value;
                        setState(() => _dragIndex = -1);
                        if (chosen != widget.currentValue) {
                          widget.onChanged(chosen);
                        }
                      },
                onHorizontalDragCancel: () => setState(() => _dragIndex = -1),
                onTapUp: !widget.enabled
                    ? null
                    : (d) {
                        final t = ((d.localPosition.dx - thumb / 2) / travel).clamp(0.0, 1.0);
                        final chosen = widget.choices[_indexAtProgress(t)].value;
                        if (chosen != widget.currentValue) {
                          widget.onChanged(chosen);
                        }
                      },
              child: SizedBox(
                height: 32,
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    Positioned(
                      top: 4,
                      bottom: 4,
                      left: 0,
                      right: 0,
                      child: Container(
                        decoration: BoxDecoration(
                          color: c.foreground.withValues(alpha: 0.10),
                          border: Border.all(color: c.foreground.withValues(alpha: 0.10)),
                          borderRadius: BorderRadius.circular(AppRadius.pill),
                        ),
                      ),
                    ),
                    Positioned(
                      top: 4,
                      bottom: 4,
                      left: 0,
                      child: AnimatedContainer(
                        duration: reduceMotion ? Duration.zero : const Duration(milliseconds: 120),
                        curve: Curves.easeOut,
                        width: fillWidth,
                        decoration: BoxDecoration(
                          color: isMax ? null : fillGreen,
                          gradient: isMax
                              ? LinearGradient(colors: [fillGreen, fillTeal, fillBlue])
                              : null,
                          borderRadius: BorderRadius.circular(AppRadius.pill),
                        ),
                      ),
                    ),
                    for (var i = 0; i < _count; i++)
                      Positioned(
                        left: travel * _progressOf(i) + thumb / 2 - 2,
                        top: 0,
                        bottom: 0,
                        child: Center(
                          child: Container(
                            width: 4,
                            height: 4,
                            decoration: BoxDecoration(
                              color: i <= _displayIndex
                                  ? Colors.white.withValues(alpha: 0.35)
                                  : c.foregroundSubtlest,
                              shape: BoxShape.circle,
                            ),
                          ),
                        ),
                      ),
                    AnimatedPositioned(
                      duration: reduceMotion ? Duration.zero : const Duration(milliseconds: 120),
                      curve: Curves.easeOut,
                      left: thumbLeft,
                      top: 2,
                      width: thumb,
                      height: thumb,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: Colors.white,
                          shape: BoxShape.circle,
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withValues(alpha: 0.16),
                              blurRadius: 3,
                              offset: const Offset(0, 1),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      ],
    ),
    );
  }
}

class _GroupHeader extends StatelessWidget {
  const _GroupHeader(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      style: TextStyle(
        fontSize: AppType.uiXs,
        fontWeight: FontWeight.w700,
        color: context.colors.foregroundSubtlest,
      ),
    );
  }
}

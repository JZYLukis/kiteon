import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/session_controller.dart';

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

/// Formats a compact, readable model short name for the composer chip and badges
/// (e.g. `bigmodel/glm-5.4` with `"GLM-5.4 (Zhipu)"` -> `"GLM-5.4"`,
/// `opencode/deepseek-v4.1-flash` with `"deepseek-v4.1-flash (OpenCode Go (Chat))"`
/// -> `"deepseek-v4.1-flash"`, while preserving variant/tier names such as
/// `"Orchestrator (Neon)"` or `"GPT-OSS 120B (Medium)"`).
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

/// 2px hairline context-window progress bar placed cleanly along the bottom of
/// the conversation header (zero extra horizontal space consumed on narrow phones).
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

/// Unified ACP Session Controls Bottom Sheet exposing:
/// - Real-time context window usage meter (when advertised by the ACP agent)
/// - Mode selector (`setMode`)
/// - Dynamic ACP `configOptions` (Model, Reasoning/Thought Level, and any custom options via `setConfigOption`)
/// - Optional shortcut row to open the Engine Handoff Sheet when >= 2 engines exist
Future<void> showSessionControlsSheet({
  required BuildContext context,
  required SessionController controller,
  required ThreadSummary thread,
  required KiteonStrings strings,
  VoidCallback? onOpenEngineHandoff,
}) {
  FocusManager.instance.primaryFocus?.unfocus();
  final origHostKey = controller.activeHostKey;
  final origThreadId = thread.threadId;

  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (sheetCtx) {
      return ListenableBuilder(
        listenable: controller,
        builder: (ctx, _) {
          final c = ctx.colors;
          final stillSameThread =
              controller.activeHostKey == origHostKey && controller.selectedThreadId == origThreadId;
          final liveThread = stillSameThread ? (controller.activeThread ?? thread) : thread;
          final timeline = stillSameThread ? controller.activeTimeline : null;
          final config = timeline?.config ?? const SessionConfigSnapshot();
          final effectiveStatus =
              (timeline != null && !timeline.isCachedPreview) ? timeline.status : liveThread.status;
          final liveIsRunning = effectiveStatus == 'running' || effectiveStatus == 'waiting_permission';
          final maxH = MediaQuery.sizeOf(ctx).height * 0.82;
          final canMutate = controller.isConnected && stillSameThread;

          final modeOpt =
              config.configOptions.where((o) => o.category == 'mode' || o.id == 'mode').firstOrNull;
          final modeChoices = modeOpt != null && modeOpt.options.isNotEmpty
              ? modeOpt.options.map((o) => (id: o.value, label: o.name)).toList(growable: false)
              : const [
                  (id: 'code', label: 'code'),
                  (id: 'architect', label: 'architect'),
                  (id: 'ask', label: 'ask'),
                ];

          final extraOptions = config.configOptions
              .where((o) => o.category != 'mode' && o.id != 'mode' && o.options.isNotEmpty)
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
                    Text(
                      strings.sessionControlsTitle,
                      style: const TextStyle(fontSize: AppType.uiLg, fontWeight: FontWeight.w700),
                    ),
                    if (hasUsage) ...[
                      const SizedBox(height: 12),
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
                                    style: TextStyle(
                                      fontSize: AppType.uiXs,
                                      fontWeight: FontWeight.w600,
                                      color: c.foregroundSubtle,
                                    ),
                                  ),
                                ),
                                Text(
                                  '${formatCompactTokens(used)} / ${formatCompactTokens(size)} ($pct%)',
                                  style: TextStyle(
                                    fontSize: AppType.uiXs,
                                    fontFamily: 'monospace',
                                    fontWeight: FontWeight.w600,
                                    color: ratio >= 0.90
                                        ? c.destructive
                                        : (ratio >= 0.75 ? c.warning : c.foreground),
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
                    const SizedBox(height: 14),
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
                                  fontWeight:
                                      config.currentModeId == choice.id ? FontWeight.w700 : FontWeight.w500,
                                ),
                              ),
                            ),
                            selected: config.currentModeId == choice.id,
                            onSelected: !canMutate
                                ? null
                                : (_) {
                                    Navigator.of(sheetCtx).pop();
                                    controller.setMode(choice.id);
                                  },
                          ),
                      ],
                    ),
                    for (final opt in extraOptions) ...[
                      const SizedBox(height: 14),
                      _GroupHeader(_localizedOptionLabel(opt, strings)),
                      const SizedBox(height: 6),
                      if (opt.id == 'model' || opt.category == 'model')
                        _SessionModelOptionList(
                          key: ValueKey('session_model_list_${opt.id}'),
                          option: opt,
                          strings: strings,
                          canMutate: canMutate,
                          onSelect: (val) {
                            Navigator.of(sheetCtx).pop();
                            controller.setConfigOption(opt.id, val);
                          },
                        )
                      else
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
                                    val.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: AppType.uiSm,
                                      fontWeight:
                                          opt.currentValue == val.value ? FontWeight.w700 : FontWeight.w500,
                                    ),
                                  ),
                                ),
                                selected: opt.currentValue == val.value,
                                onSelected: !canMutate
                                    ? null
                                    : (_) {
                                        Navigator.of(sheetCtx).pop();
                                        controller.setConfigOption(opt.id, val.value);
                                      },
                              ),
                          ],
                        ),
                    ],
                    if (onOpenEngineHandoff != null && controller.availableEngines.length >= 2) ...[
                      const SizedBox(height: 14),
                      const Divider(height: 1),
                      const SizedBox(height: 8),
                      ListTile(
                        key: const Key('session_controls_switch_engine_row'),
                        contentPadding: EdgeInsets.zero,
                        dense: true,
                        leading: Icon(Icons.swap_horiz, size: 18, color: c.brandAccentBright),
                        title: Text(
                          '${strings.switchEngineTitle} (${liveThread.activeEngineId})',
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

String _localizedOptionLabel(ConfigOption opt, KiteonStrings s) {
  if (opt.id == 'model' || opt.category == 'model') return s.modelLabel;
  if (opt.id == 'thought_level' || opt.category == 'thought_level') return s.reasoningLevelLabel;
  if (opt.id == 'mode' || opt.category == 'mode') return s.modeLabel;
  return opt.name;
}

class _SessionModelOptionList extends StatefulWidget {
  const _SessionModelOptionList({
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
  State<_SessionModelOptionList> createState() => _SessionModelOptionListState();
}

class _SessionModelOptionListState extends State<_SessionModelOptionList> {
  final TextEditingController _filterCtrl = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _filterCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final opt = widget.option;
    final showFilter = opt.options.length > 8;
    final needle = showFilter ? _query.trim().toLowerCase() : '';
    final filtered = needle.isEmpty
        ? opt.options
        : opt.options
            .where(
              (v) => v.name.toLowerCase().contains(needle) || v.value.toLowerCase().contains(needle),
            )
            .toList(growable: false);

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
        else
          for (final val in filtered)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Material(
                color: opt.currentValue == val.value ? c.selected : c.surface,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  side: BorderSide(
                    color: opt.currentValue == val.value ? c.brandAccent : c.borderFaint,
                  ),
                ),
                child: InkWell(
                  key: Key('config_choice_${opt.id}_${val.value}'),
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  onTap: !widget.canMutate ? null : () => widget.onSelect(val.value),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                val.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: AppType.uiCaption,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              if (val.name != val.value)
                                Text(
                                  val.value,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: AppType.uiXs,
                                    fontFamily: 'monospace',
                                    color: c.foregroundSubtlest,
                                  ),
                                ),
                            ],
                          ),
                        ),
                        if (opt.currentValue == val.value)
                          Icon(Icons.check, size: 17, color: c.brandAccentBright),
                      ],
                    ),
                  ),
                ),
              ),
            ),
      ],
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

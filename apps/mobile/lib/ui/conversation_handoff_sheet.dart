import 'dart:async';

import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/session_controller.dart';
import 'task_home_model.dart';
import 'wide_layout_widgets.dart';

typedef EngineHandoffResult = ({
  String engineId,
  String? modelId,
  bool includeHandoffContext,
  String handoffNote,
});

Future<EngineHandoffResult?> showEngineHandoffSheet(
  BuildContext context, {
  required SessionController controller,
  required ThreadSummary thread,
  required KiteonStrings strings,
}) {
  return showModalBottomSheet<EngineHandoffResult>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    constraints: wideSheetConstraints(context),
    builder: (_) => EngineHandoffSheet(
      controller: controller,
      thread: thread,
      currentEngineId: thread.activeEngineId,
      strings: strings,
    ),
  );
}

class EngineHandoffSheet extends StatefulWidget {
  const EngineHandoffSheet({
    super.key,
    required this.controller,
    required this.thread,
    required this.currentEngineId,
    required this.strings,
  });

  final SessionController controller;
  final ThreadSummary thread;
  final String currentEngineId;
  final KiteonStrings strings;

  @override
  State<EngineHandoffSheet> createState() => _EngineHandoffSheetState();
}

class _EngineHandoffSheetState extends State<EngineHandoffSheet> {
  final TextEditingController _noteController = TextEditingController();
  final TextEditingController _modelFilterController = TextEditingController();
  String _modelFilter = '';
  String? _selectedEngineId;
  final Map<String, String?> _selectedModelByEngine = {};
  bool _includeContext = true;
  bool _refreshingModels = false;

  @override
  void initState() {
    super.initState();
    for (final eng in widget.controller.enginesForThread(widget.thread)) {
      _selectedModelByEngine[eng.id] = eng.preferredModelId;
      if (_selectedEngineId == null && eng.id != widget.currentEngineId) {
        _selectedEngineId = eng.id;
      }
    }
  }

  @override
  void dispose() {
    _noteController.dispose();
    _modelFilterController.dispose();
    super.dispose();
  }

  String? _effectiveModelFor(EngineDescriptor? eng) {
    if (eng == null) return null;
    final chosen = _selectedModelByEngine[eng.id];
    if (chosen != null &&
        (eng.models.isEmpty || eng.models.any((m) => m.value == chosen))) {
      return chosen;
    }
    return eng.preferredModelId;
  }

  Future<void> _refreshModelsFor(String engineId) async {
    if (_refreshingModels) return;
    setState(() => _refreshingModels = true);
    try {
      await widget.controller
          .probeEngineModels(engineId: engineId, force: true);
      if (!mounted) return;
      final refreshed = widget.controller.availableEngines
          .where((e) => e.id == engineId)
          .firstOrNull;
      if (refreshed != null) {
        final cur = _selectedModelByEngine[engineId];
        if (cur == null ||
            (refreshed.models.isNotEmpty &&
                !refreshed.models.any((m) => m.value == cur))) {
          _selectedModelByEngine[engineId] = refreshed.preferredModelId;
        }
      }
    } finally {
      if (mounted) setState(() => _refreshingModels = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.strings;
    final c = context.colors;
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    final maxSheetHeight = MediaQuery.sizeOf(context).height * 0.85;

    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final engines = widget.controller.enginesForThread(widget.thread);
        final targetEng = _selectedEngineId != null
            ? engines.where((e) => e.id == _selectedEngineId).firstOrNull
            : null;
        final effectiveModelId = _effectiveModelFor(targetEng);

        return Padding(
          padding: EdgeInsets.only(bottom: bottomInset),
          child: SafeArea(
            top: false,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: maxSheetHeight),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Flexible(
                      child: SingleChildScrollView(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              s.switchEngineTitle,
                              style: const TextStyle(
                                  fontSize: AppType.uiLg,
                                  fontWeight: FontWeight.w700),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              s.switchEngineSubtitle,
                              style: TextStyle(
                                  fontSize: AppType.uiSm,
                                  color: c.foregroundSubtle),
                            ),
                            const SizedBox(height: 12),
                            WideTwoColumnGrid(
                              key: const Key('handoff_engines_grid'),
                              rowSpacing: 6,
                              children: [
                                for (final eng in engines)
                                  Builder(
                                    builder: (context) {
                                      final isCurrent =
                                          eng.id == widget.currentEngineId;
                                      final isSelected =
                                          _selectedEngineId == eng.id;
                                      return Material(
                                        color:
                                            isSelected ? c.selected : c.surface,
                                        shape: RoundedRectangleBorder(
                                          borderRadius: BorderRadius.circular(
                                              AppRadius.sm),
                                          side: BorderSide(
                                              color: isSelected
                                                  ? c.brandAccent
                                                  : c.borderFaint),
                                        ),
                                        child: InkWell(
                                          key: Key('handoff_engine_${eng.id}'),
                                          borderRadius: BorderRadius.circular(
                                              AppRadius.sm),
                                          onTap: isCurrent
                                              ? null
                                              : () {
                                                  _modelFilterController
                                                      .clear();
                                                  setState(() {
                                                    _selectedEngineId = eng.id;
                                                    _modelFilter = '';
                                                    _selectedModelByEngine
                                                        .putIfAbsent(
                                                      eng.id,
                                                      () =>
                                                          eng.preferredModelId,
                                                    );
                                                  });
                                                },
                                          child: Padding(
                                            padding: const EdgeInsets.symmetric(
                                                horizontal: 12, vertical: 10),
                                            child: Row(
                                              children: [
                                                Icon(
                                                  isCurrent
                                                      ? Icons
                                                          .check_circle_outline
                                                      : (isSelected
                                                          ? Icons
                                                              .radio_button_checked
                                                          : Icons
                                                              .radio_button_off),
                                                  size: 18,
                                                  color: isCurrent
                                                      ? c.foregroundSubtlest
                                                      : (isSelected
                                                          ? c.brandAccentBright
                                                          : c.foregroundSubtle),
                                                ),
                                                const SizedBox(width: 10),
                                                Expanded(
                                                  child: Column(
                                                    crossAxisAlignment:
                                                        CrossAxisAlignment
                                                            .start,
                                                    children: [
                                                      Text(
                                                        eng.name,
                                                        maxLines: 1,
                                                        overflow: TextOverflow
                                                            .ellipsis,
                                                        style: TextStyle(
                                                          fontSize:
                                                              AppType.uiBase,
                                                          fontWeight:
                                                              FontWeight.w600,
                                                          color: isCurrent
                                                              ? c.foregroundSubtle
                                                              : c.foreground,
                                                        ),
                                                      ),
                                                      Text(
                                                        [
                                                          formatDisplayEngineId(
                                                            eng.id,
                                                            connectorId:
                                                                eng.connectorId,
                                                          ),
                                                          if (eng.verificationTier !=
                                                              null)
                                                            s.verificationTierLabel(
                                                                eng.verificationTier!),
                                                          if (eng.capabilities
                                                                  ?.supportsImages ==
                                                              false)
                                                            s.engineTextOnlyTag,
                                                        ].join(' · '),
                                                        maxLines: 2,
                                                        overflow: TextOverflow
                                                            .ellipsis,
                                                        style: TextStyle(
                                                          fontSize:
                                                              AppType.uiXs,
                                                          fontFamily:
                                                              'monospace',
                                                          color: c
                                                              .foregroundSubtlest,
                                                        ),
                                                      ),
                                                    ],
                                                  ),
                                                ),
                                                if (isCurrent)
                                                  Container(
                                                    padding: const EdgeInsets
                                                        .symmetric(
                                                        horizontal: 7,
                                                        vertical: 2),
                                                    decoration: BoxDecoration(
                                                      color: c.card,
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                              AppRadius.pill),
                                                      border: Border.all(
                                                          color: c.border),
                                                    ),
                                                    child: Text(
                                                      s.activeHostBadge,
                                                      style: TextStyle(
                                                          fontSize:
                                                              AppType.uiXs,
                                                          color: c
                                                              .foregroundSubtle),
                                                    ),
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
                            if (targetEng != null) ...[
                              const SizedBox(height: 8),
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      s.targetModelLabel,
                                      style: TextStyle(
                                        fontSize: AppType.uiXs,
                                        fontWeight: FontWeight.w600,
                                        color: c.foregroundSubtle,
                                      ),
                                    ),
                                  ),
                                  if (widget.controller.isConnected)
                                    SizedBox(
                                      width: 32,
                                      height: 32,
                                      child: _refreshingModels
                                          ? Padding(
                                              padding: const EdgeInsets.all(7),
                                              child: CircularProgressIndicator(
                                                strokeWidth: 1.5,
                                                color: c.brandAccentBright,
                                              ),
                                            )
                                          : IconButton(
                                              key: const Key(
                                                  'handoff_refresh_models_btn'),
                                              padding: EdgeInsets.zero,
                                              visualDensity:
                                                  VisualDensity.compact,
                                              tooltip: s.refreshModelsTooltip,
                                              icon: Icon(Icons.refresh,
                                                  size: 16,
                                                  color: c.foregroundSubtle),
                                              onPressed: () => unawaited(
                                                  _refreshModelsFor(
                                                      targetEng.id)),
                                            ),
                                    ),
                                ],
                              ),
                              const SizedBox(height: 6),
                              if (targetEng.models.length > 8) ...[
                                TextField(
                                  key: const Key('handoff_model_filter_field'),
                                  controller: _modelFilterController,
                                  onChanged: (v) =>
                                      setState(() => _modelFilter = v),
                                  style: const TextStyle(
                                      fontSize: AppType.uiCaption),
                                  decoration: InputDecoration(
                                    hintText: s.filterModelsHint,
                                    isDense: true,
                                    prefixIcon: Icon(Icons.search,
                                        size: 16, color: c.foregroundSubtlest),
                                    prefixIconConstraints: const BoxConstraints(
                                        minWidth: 32, minHeight: 32),
                                    suffixIcon: _modelFilter.isNotEmpty
                                        ? IconButton(
                                            padding: EdgeInsets.zero,
                                            visualDensity:
                                                VisualDensity.compact,
                                            tooltip: s.close,
                                            icon: Icon(Icons.close,
                                                size: 15,
                                                color: c.foregroundSubtlest),
                                            onPressed: () {
                                              _modelFilterController.clear();
                                              setState(() => _modelFilter = '');
                                            },
                                          )
                                        : null,
                                    contentPadding: const EdgeInsets.symmetric(
                                        horizontal: 10, vertical: 8),
                                  ),
                                ),
                                const SizedBox(height: 8),
                              ],
                              if (targetEng.models.isNotEmpty)
                                Builder(
                                  builder: (context) {
                                    final needle = targetEng.models.length > 8
                                        ? _modelFilter.trim().toLowerCase()
                                        : '';
                                    final visibleModels = needle.isEmpty
                                        ? targetEng.models
                                        : targetEng.models
                                            .where(
                                              (m) =>
                                                  m.name
                                                      .toLowerCase()
                                                      .contains(needle) ||
                                                  m.value
                                                      .toLowerCase()
                                                      .contains(needle),
                                            )
                                            .toList(growable: false);
                                    if (visibleModels.isEmpty) {
                                      return Padding(
                                        padding: const EdgeInsets.symmetric(
                                            vertical: 6),
                                        child: Text(
                                          s.noMatchingModels,
                                          style: TextStyle(
                                              fontSize: AppType.uiXs,
                                              color: c.foregroundSubtlest),
                                        ),
                                      );
                                    }
                                    return ConstrainedBox(
                                      constraints:
                                          const BoxConstraints(maxHeight: 210),
                                      child: SingleChildScrollView(
                                        child: Column(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            for (final m in visibleModels)
                                              Padding(
                                                padding: const EdgeInsets.only(
                                                    bottom: 5),
                                                child: Material(
                                                  color: effectiveModelId ==
                                                          m.value
                                                      ? c.selected
                                                      : c.surface,
                                                  shape: RoundedRectangleBorder(
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                            AppRadius.sm),
                                                    side: BorderSide(
                                                      color: effectiveModelId ==
                                                              m.value
                                                          ? c.brandAccent
                                                          : c.borderFaint,
                                                    ),
                                                  ),
                                                  child: InkWell(
                                                    key: Key(
                                                        'handoff_model_${m.value}'),
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                            AppRadius.sm),
                                                    onTap: () => setState(
                                                      () =>
                                                          _selectedModelByEngine[
                                                                  targetEng
                                                                      .id] =
                                                              m.value,
                                                    ),
                                                    child: Padding(
                                                      padding: const EdgeInsets
                                                          .symmetric(
                                                          horizontal: 10,
                                                          vertical: 8),
                                                      child: Row(
                                                        children: [
                                                          Icon(
                                                            effectiveModelId ==
                                                                    m.value
                                                                ? Icons
                                                                    .radio_button_checked
                                                                : Icons
                                                                    .radio_button_off,
                                                            size: 16,
                                                            color: effectiveModelId ==
                                                                    m.value
                                                                ? c.brandAccentBright
                                                                : c.foregroundSubtle,
                                                          ),
                                                          const SizedBox(
                                                              width: 8),
                                                          Expanded(
                                                            child: Column(
                                                              crossAxisAlignment:
                                                                  CrossAxisAlignment
                                                                      .start,
                                                              children: [
                                                                Text(
                                                                  m.name,
                                                                  maxLines: 1,
                                                                  overflow:
                                                                      TextOverflow
                                                                          .ellipsis,
                                                                  style:
                                                                      TextStyle(
                                                                    fontSize:
                                                                        AppType
                                                                            .uiSm,
                                                                    fontWeight: effectiveModelId ==
                                                                            m
                                                                                .value
                                                                        ? FontWeight
                                                                            .w600
                                                                        : FontWeight
                                                                            .w500,
                                                                    color: c
                                                                        .foreground,
                                                                  ),
                                                                ),
                                                                if (m.name !=
                                                                    m.value)
                                                                  Text(
                                                                    m.value,
                                                                    maxLines: 1,
                                                                    overflow:
                                                                        TextOverflow
                                                                            .ellipsis,
                                                                    style:
                                                                        TextStyle(
                                                                      fontSize:
                                                                          AppType
                                                                              .uiXs,
                                                                      fontFamily:
                                                                          'monospace',
                                                                      color: c
                                                                          .foregroundSubtlest,
                                                                    ),
                                                                  ),
                                                              ],
                                                            ),
                                                          ),
                                                          if (targetEng
                                                                  .lastModelId ==
                                                              m.value)
                                                            Container(
                                                              padding:
                                                                  const EdgeInsets
                                                                      .symmetric(
                                                                horizontal: 6,
                                                                vertical: 2,
                                                              ),
                                                              decoration:
                                                                  BoxDecoration(
                                                                color: c.card,
                                                                borderRadius:
                                                                    BorderRadius.circular(
                                                                        AppRadius
                                                                            .pill),
                                                                border: Border.all(
                                                                    color: c
                                                                        .border),
                                                              ),
                                                              child: Text(
                                                                s.lastUsedModelTag,
                                                                style:
                                                                    TextStyle(
                                                                  fontSize:
                                                                      AppType
                                                                          .uiXs,
                                                                  color: c
                                                                      .foregroundSubtle,
                                                                ),
                                                              ),
                                                            )
                                                          else if (targetEng
                                                                  .defaultModelId ==
                                                              m.value)
                                                            Container(
                                                              padding:
                                                                  const EdgeInsets
                                                                      .symmetric(
                                                                horizontal: 6,
                                                                vertical: 2,
                                                              ),
                                                              decoration:
                                                                  BoxDecoration(
                                                                color: c.card,
                                                                borderRadius:
                                                                    BorderRadius.circular(
                                                                        AppRadius
                                                                            .pill),
                                                                border: Border.all(
                                                                    color: c
                                                                        .border),
                                                              ),
                                                              child: Text(
                                                                s.defaultEngineTag,
                                                                style:
                                                                    TextStyle(
                                                                  fontSize:
                                                                      AppType
                                                                          .uiXs,
                                                                  color: c
                                                                      .foregroundSubtlest,
                                                                ),
                                                              ),
                                                            ),
                                                        ],
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              ),
                                          ],
                                        ),
                                      ),
                                    );
                                  },
                                )
                              else
                                Container(
                                  width: double.infinity,
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 10, vertical: 8),
                                  decoration: BoxDecoration(
                                    color: c.surface,
                                    borderRadius:
                                        BorderRadius.circular(AppRadius.sm),
                                    border: Border.all(color: c.borderFaint),
                                  ),
                                  child: Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          s.engineDefaultModelFallback,
                                          style: TextStyle(
                                              fontSize: AppType.uiXs,
                                              color: c.foregroundSubtle),
                                        ),
                                      ),
                                      const SizedBox(width: 8),
                                      TextButton(
                                        key: const Key(
                                            'handoff_fetch_models_btn'),
                                        style: TextButton.styleFrom(
                                          visualDensity: VisualDensity.compact,
                                          padding: const EdgeInsets.symmetric(
                                              horizontal: 8),
                                          minimumSize: const Size(0, 32),
                                        ),
                                        onPressed: (_refreshingModels ||
                                                !widget.controller.isConnected)
                                            ? null
                                            : () => unawaited(_refreshModelsFor(
                                                targetEng.id)),
                                        child: Text(
                                          s.fetchModelsAction,
                                          style: TextStyle(
                                              fontSize: AppType.uiXs,
                                              color: c.brandAccentBright),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                            ],
                            const SizedBox(height: 6),
                            SwitchListTile.adaptive(
                              key: const Key('handoff_context_switch'),
                              contentPadding: EdgeInsets.zero,
                              dense: true,
                              title: Text(
                                s.includeHandoffContextLabel,
                                style: const TextStyle(
                                    fontSize: AppType.uiCaption,
                                    fontWeight: FontWeight.w600),
                              ),
                              subtitle: Text(
                                s.includeHandoffContextSub,
                                style: TextStyle(
                                    fontSize: AppType.uiXs,
                                    color: c.foregroundSubtle),
                              ),
                              value: _includeContext,
                              onChanged: (v) =>
                                  setState(() => _includeContext = v),
                            ),
                            if (_includeContext) ...[
                              const SizedBox(height: 6),
                              TextField(
                                key: const Key('handoff_note_field'),
                                controller: _noteController,
                                maxLength: 500,
                                minLines: 1,
                                maxLines: 2,
                                style: const TextStyle(
                                    fontSize: AppType.mobileInputSafe),
                                decoration: InputDecoration(
                                  labelText: s.handoffNoteLabel,
                                  hintText: s.handoffNoteHint,
                                  counterText: '',
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    Align(
                      alignment: Alignment.centerRight,
                      child: Wrap(
                        alignment: WrapAlignment.end,
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          TextButton(
                            onPressed: () => Navigator.of(context).pop(),
                            child: Text(s.cancel),
                          ),
                          FilledButton.icon(
                            key: const Key('confirm_handoff_btn'),
                            onPressed: (!widget.controller.isConnected ||
                                    targetEng == null ||
                                    targetEng.id == widget.currentEngineId)
                                ? null
                                : () => Navigator.of(context)
                                        .pop<EngineHandoffResult>(
                                      (
                                        engineId: targetEng.id,
                                        modelId: effectiveModelId,
                                        includeHandoffContext: _includeContext,
                                        handoffNote: _includeContext
                                            ? _noteController.text.trim()
                                            : '',
                                      ),
                                    ),
                            icon: const Icon(Icons.swap_horiz, size: 17),
                            label: Text(s.switchEngineAction),
                          ),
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
    );
  }
}

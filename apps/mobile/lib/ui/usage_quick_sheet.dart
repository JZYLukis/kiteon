import 'dart:async';

import 'package:flutter/material.dart';

import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/session_controller.dart';
import 'session_controls_sheet.dart';

/// Opens the Home top-bar Usage Quick View bottom sheet (`用量速览`).
///
/// Displays live host/engine session context occupancy and thread activity;
/// extended in Batch 2 with backend `get_usage` subscription quotas (e.g.
/// Paseo bridge usage reports) and optional user-configured external quotas.
Future<void> showUsageQuickSheet({
  required BuildContext context,
  required SessionController controller,
  required KiteonStrings strings,
}) {
  FocusManager.instance.primaryFocus?.unfocus();
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (sheetCtx) => _UsageQuickSheet(
      controller: controller,
      strings: strings,
    ),
  );
}

class _UsageQuickSheet extends StatefulWidget {
  const _UsageQuickSheet({
    required this.controller,
    required this.strings,
  });

  final SessionController controller;
  final KiteonStrings strings;

  @override
  State<_UsageQuickSheet> createState() => _UsageQuickSheetState();
}

class _UsageQuickSheetState extends State<_UsageQuickSheet> {
  bool _refreshing = false;
  DateTime _updatedAt = DateTime.now();

  String _formatClock(DateTime dt) {
    final local = dt.toLocal();
    final hh = local.hour.toString().padLeft(2, '0');
    final mm = local.minute.toString().padLeft(2, '0');
    return '$hh:$mm';
  }

  Future<void> _refresh() async {
    if (_refreshing) return;
    setState(() => _refreshing = true);
    try {
      if (widget.controller.isConnected) {
        await widget.controller.refreshThreads();
      }
    } finally {
      if (mounted) {
        setState(() {
          _refreshing = false;
          _updatedAt = DateTime.now();
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.strings;
    final c = context.colors;

    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final ctrl = widget.controller;
        final threads = ctrl.threads;
        final activeCount =
            threads.where((t) => t.status == 'running' || t.status == 'waiting_permission').length;
        final timeline = ctrl.activeTimeline;
        final ctxUsed = timeline?.config.contextUsed;
        final ctxSize = timeline?.config.contextSize;
        final hasActiveContext = ctxUsed != null && ctxSize != null && ctxSize > 0;
        final ratio = hasActiveContext ? (ctxUsed / ctxSize).clamp(0.0, 1.0) : 0.0;
        final pct = (ratio * 100).round();

        final byEngine = <String, int>{};
        for (final t in threads) {
          final id = t.activeEngineId.trim().isEmpty ? 'acp' : t.activeEngineId.trim();
          byEngine[id] = (byEngine[id] ?? 0) + 1;
        }

        final hostLabel = ctrl.isDemoMode
            ? s.demoModeBadge
            : (ctrl.activeHost?.daemonName ?? s.appTitle);

        return SafeArea(
          top: false,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.78),
            child: Column(
              key: const Key('usage_quick_sheet'),
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 8, 4),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              s.usageQuickTitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: AppType.uiLg,
                                fontWeight: FontWeight.w600,
                                color: c.foreground,
                              ),
                            ),
                            Text(
                              s.usageUpdatedAt(_formatClock(_updatedAt)),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: AppType.uiXs,
                                color: c.foregroundSubtlest,
                                fontFeatures: const [FontFeature.tabularFigures()],
                              ),
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        key: const Key('usage_quick_refresh_btn'),
                        tooltip: s.usageRefreshTooltip,
                        visualDensity: VisualDensity.compact,
                        icon: _refreshing
                            ? SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: c.brandAccent,
                                ),
                              )
                            : const Icon(Icons.refresh, size: 20),
                        onPressed: _refreshing ? null : () => unawaited(_refresh()),
                      ),
                    ],
                  ),
                ),
                Divider(height: 1, color: c.borderFaint),
                Flexible(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 18),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            Container(
                              width: 7,
                              height: 7,
                              decoration: BoxDecoration(
                                color: ctrl.isConnected ? c.success : c.foregroundSubtlest,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 7),
                            Expanded(
                              child: Text(
                                '$hostLabel · ${s.usageHostSummaryTitle}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: AppType.uiBase,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        Row(
                          children: [
                            Expanded(
                              child: _UsageMetricTile(
                                label: s.usageActiveThreadsLabel,
                                value: '$activeCount',
                                accent: activeCount > 0 ? c.running : c.foreground,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: _UsageMetricTile(
                                label: s.usageTotalThreadsLabel,
                                value: '${threads.length}',
                                accent: c.foreground,
                              ),
                            ),
                          ],
                        ),
                        if (hasActiveContext) ...[
                          const SizedBox(height: 12),
                          Container(
                            padding: const EdgeInsets.all(12),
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
                                        s.contextCapacityTitle,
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
                                    Flexible(
                                      child: FittedBox(
                                        fit: BoxFit.scaleDown,
                                        alignment: Alignment.centerRight,
                                        child: Text(
                                          '${formatCompactTokens(ctxUsed)} / ${formatCompactTokens(ctxSize)} ($pct%)',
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
                        ] else ...[
                          const SizedBox(height: 10),
                          Text(
                            s.usageNoActiveContextHint,
                            style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle),
                          ),
                        ],
                        if (byEngine.isNotEmpty) ...[
                          const SizedBox(height: 12),
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: [
                              for (final entry in byEngine.entries)
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                                  decoration: BoxDecoration(
                                    color: c.surface,
                                    borderRadius: BorderRadius.circular(AppRadius.pill),
                                    border: Border.all(color: c.borderFaint),
                                  ),
                                  child: Text(
                                    '${entry.key} · ${entry.value}',
                                    style: TextStyle(
                                      fontSize: AppType.uiXs,
                                      fontFamily: 'monospace',
                                      color: c.foregroundSubtle,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ],
                      ],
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
}

class _UsageMetricTile extends StatelessWidget {
  const _UsageMetricTile({
    required this.label,
    required this.value,
    required this.accent,
  });

  final String label;
  final String value;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        border: Border.all(color: c.borderFaint),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle),
          ),
          const SizedBox(height: 4),
          Text(
            value,
            style: TextStyle(
              fontSize: AppType.uiLg,
              fontWeight: FontWeight.w700,
              color: accent,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
  }
}

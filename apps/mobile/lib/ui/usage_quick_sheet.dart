import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/external_quota.dart';
import '../core/l10n.dart';
import '../core/quota_period.dart';
import '../core/theme.dart';
import '../state/session_controller.dart';
import 'brand_logo.dart';
import 'session_controls_sheet.dart';
import 'wide_layout_widgets.dart';

/// Shared default client for optional user-configured direct HTTPS quota queries.
/// Performs zero outbound requests unless the user explicitly adds an account.
final ExternalQuotaClient sharedExternalQuotaClient = ExternalQuotaClient();

/// Opens the Usage Quick View modal bottom sheet from the Home AppBar or Settings.
///
/// Adaptive behavior:
/// - Queries connected host via encrypted `get_usage` RPC (returns real subscription
///   quota cards when connected to a Paseo bridge host or Demo Mode, and local host
///   session/context summary on native ACP hosts).
/// - Queries user-configured direct HTTPS quota accounts in parallel ONLY if the user
///   has explicitly added an API key via the inline `+` Customize view.
Future<void> showUsageQuickSheet({
  required BuildContext context,
  required SessionController controller,
  required KiteonStrings strings,
  ExternalQuotaStore? externalQuotaStore,
  ExternalQuotaClient? externalQuotaClient,
}) {
  FocusManager.instance.primaryFocus?.unfocus();
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    constraints: wideSheetConstraints(context),
    builder: (ctx) => _UsageQuickSheet(
      controller: controller,
      strings: strings,
      externalQuotaStore: externalQuotaStore,
      externalQuotaClient: externalQuotaClient ?? sharedExternalQuotaClient,
    ),
  );
}

class _UsageQuickSheet extends StatefulWidget {
  const _UsageQuickSheet({
    required this.controller,
    required this.strings,
    this.externalQuotaStore,
    required this.externalQuotaClient,
  });

  final SessionController controller;
  final KiteonStrings strings;
  final ExternalQuotaStore? externalQuotaStore;
  final ExternalQuotaClient externalQuotaClient;

  @override
  State<_UsageQuickSheet> createState() => _UsageQuickSheetState();
}

class _UsageQuickSheetState extends State<_UsageQuickSheet> {
  bool _refreshingHost = false;
  bool _refreshingExternal = false;
  bool _customizing = false;
  bool _dirtyExternal = false;
  bool _wasStoreLoaded = false;
  DateTime? _updatedAt;
  List<ExternalQuotaSnapshot> _externalSnapshots = const [];
  int _externalGen = 0;
  Set<String> _lastActiveExternalIds = const {};

  bool get _anyRefreshing => _refreshingHost || _refreshingExternal;

  @override
  void initState() {
    super.initState();
    final store = widget.externalQuotaStore;
    _wasStoreLoaded = store?.isLoaded ?? true;
    _lastActiveExternalIds = _computeActiveIds(store);
    final existingSnapTs = widget.controller.usageSnapshot?.fetchedAt;
    if (existingSnapTs != null && existingSnapTs > 0) {
      _updatedAt = DateTime.fromMillisecondsSinceEpoch(existingSnapTs);
    }
    store?.addListener(_onStoreChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_loadAll(force: false));
    });
  }

  @override
  void dispose() {
    widget.externalQuotaStore?.removeListener(_onStoreChanged);
    super.dispose();
  }

  Set<String> _computeActiveIds(ExternalQuotaStore? store) {
    if (store == null) return const {};
    return {
      for (final e in store.entries)
        if (e.enabled && e.isConfigured) e.id,
    };
  }

  void _onStoreChanged() {
    if (!mounted) return;
    final store = widget.externalQuotaStore;
    if (store != null) {
      final activeIds = _computeActiveIds(store);
      final idsChanged = activeIds.length != _lastActiveExternalIds.length ||
          !activeIds.every(_lastActiveExternalIds.contains);
      if (idsChanged) {
        _lastActiveExternalIds = activeIds;
        // Invalidate any in-flight external fetch so deleted/disabled entries cannot resurrect.
        _externalGen += 1;
        _dirtyExternal = true;
      }
      final pruned = _externalSnapshots
          .where((snap) => activeIds.contains(snap.entryId))
          .toList(growable: false);
      final justLoaded = !_wasStoreLoaded && store.isLoaded;
      _wasStoreLoaded = store.isLoaded;
      setState(() {
        _externalSnapshots = pruned;
        if (idsChanged) _refreshingExternal = false;
      });
      if (justLoaded && !_customizing && activeIds.isNotEmpty) {
        unawaited(_loadExternalQuotas(force: false));
      }
      return;
    }
    setState(() {});
  }

  String _formatClock(DateTime dt) {
    final local = dt.toLocal();
    final hh = local.hour.toString().padLeft(2, '0');
    final mm = local.minute.toString().padLeft(2, '0');
    return '$hh:$mm';
  }

  Future<void> _loadAll({required bool force}) async {
    final results = await Future.wait([
      _loadHostUsage(force: force),
      _loadExternalQuotas(force: force),
    ]);
    if (mounted && (results[0] || results[1])) {
      setState(() => _updatedAt = DateTime.now());
    }
  }

  Future<bool> _loadHostUsage({required bool force}) async {
    if (!widget.controller.isConnected) return false;
    if (mounted) setState(() => _refreshingHost = true);
    try {
      final snap = await widget.controller.fetchUsage(forceRefresh: force);
      return snap != null;
    } finally {
      if (mounted) setState(() => _refreshingHost = false);
    }
  }

  Future<bool> _loadExternalQuotas({required bool force}) async {
    final store = widget.externalQuotaStore;
    if (store == null) return false;
    // Increment generation unconditionally BEFORE empty early-return so any prior
    // slow in-flight fetchAll cannot overwrite state after entries are deleted/disabled.
    final gen = ++_externalGen;
    final active = store.entries.where((e) => e.enabled && e.isConfigured).toList(growable: false);
    if (active.isEmpty) {
      await widget.externalQuotaClient.fetchAll(const [], isZh: widget.strings.isZh);
      if (mounted && gen == _externalGen) {
        setState(() {
          _externalSnapshots = const [];
          _refreshingExternal = false;
        });
      }
      return false;
    }
    if (mounted) setState(() => _refreshingExternal = true);
    try {
      final results = await widget.externalQuotaClient.fetchAll(
        active,
        isZh: widget.strings.isZh,
        force: force,
      );
      if (!mounted || gen != _externalGen) return false;
      setState(() => _externalSnapshots = results);
      return results.any((r) => r.ok);
    } finally {
      if (mounted && gen == _externalGen) {
        setState(() => _refreshingExternal = false);
      }
    }
  }

  Future<void> _openAddOrEditExternalDialog([ExternalQuotaConfig? existing]) async {
    final store = widget.externalQuotaStore;
    if (store == null) return;
    final saved = await showDialog<ExternalQuotaConfig>(
      context: context,
      builder: (_) => _ExternalQuotaEditorDialog(
        strings: widget.strings,
        existing: existing,
      ),
    );
    if (!mounted || saved == null) return;
    try {
      await store.upsert(saved);
      widget.externalQuotaClient.evict(saved.id);
      _dirtyExternal = true;
      if (mounted && !_customizing) {
        unawaited(_loadExternalQuotas(force: true));
      }
    } catch (_) {
      // Invalid or limit reached — dialog already validates inputs.
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.strings;
    final c = context.colors;
    final store = widget.externalQuotaStore;

    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final ctrl = widget.controller;
        final snapshot = ctrl.usageSnapshot;
        final providers = snapshot?.providers ?? const <UsageProviderReport>[];
        final threads = ctrl.threads;
        final activeCount = snapshot?.localSummary.activeThreads ??
            threads.where((t) => t.status == 'running' || t.status == 'waiting_permission').length;
        final totalCount = snapshot?.localSummary.totalThreads ?? threads.length;
        final byEngine = <String, int>{};
        if (snapshot != null && snapshot.localSummary.byEngine.isNotEmpty) {
          byEngine.addAll(snapshot.localSummary.byEngine);
        } else {
          for (final t in threads) {
            final id = t.activeEngineId.trim().isEmpty ? 'acp' : t.activeEngineId.trim();
            byEngine[id] = (byEngine[id] ?? 0) + 1;
          }
        }

        final timeline = ctrl.activeTimeline;
        final ctxUsed = timeline?.config.contextUsed;
        final ctxSize = timeline?.config.contextSize;
        final hasActiveContext = ctxUsed != null && ctxSize != null && ctxSize > 0;
        final ratio = hasActiveContext ? (ctxUsed / ctxSize).clamp(0.0, 1.0) : 0.0;
        final pct = (ratio * 100).round();

        final hostLabel = ctrl.isDemoMode
            ? s.demoModeBadge
            : (ctrl.activeHost?.daemonName ?? s.appTitle);

        return SafeArea(
          top: false,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.82),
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
                              _customizing ? s.usageCustomizeTitle : s.usageQuickTitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: AppType.uiLg,
                                fontWeight: FontWeight.w600,
                                color: c.foreground,
                              ),
                            ),
                            Text(
                              _updatedAt != null
                                  ? s.usageUpdatedAt(_formatClock(_updatedAt!))
                                  : (ctrl.isConnected ? s.e2eeConnected : s.disconnected),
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
                      if (store != null)
                        IconButton(
                          key: const Key('usage_customize_btn'),
                          tooltip: s.usageCustomizeTooltip,
                          visualDensity: VisualDensity.compact,
                          icon: Icon(
                            _customizing ? Icons.check : Icons.add,
                            size: 21,
                            color: _customizing ? c.brandAccentBright : c.foreground,
                          ),
                          onPressed: () {
                            final leaving = _customizing;
                            final shouldForce = _dirtyExternal;
                            if (leaving) _dirtyExternal = false;
                            setState(() => _customizing = !_customizing);
                            if (leaving) {
                              unawaited(_loadExternalQuotas(force: shouldForce).then((ok) {
                                if (ok && mounted) setState(() => _updatedAt = DateTime.now());
                              }));
                            }
                          },
                        ),
                      IconButton(
                        key: const Key('usage_quick_refresh_btn'),
                        tooltip: s.usageRefreshTooltip,
                        visualDensity: VisualDensity.compact,
                        icon: _anyRefreshing
                            ? SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: c.brandAccent,
                                ),
                              )
                            : const Icon(Icons.refresh, size: 20),
                        onPressed: _anyRefreshing ? null : () => unawaited(_loadAll(force: true)),
                      ),
                    ],
                  ),
                ),
                Divider(height: 1, color: c.borderFaint),
                Flexible(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 18),
                    child: _customizing && store != null
                        ? _buildCustomizeView(context, store, s, c)
                        : Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (providers.isNotEmpty) ...[
                                _UsageSectionLabel(s.usageHostProvidersHeading),
                                const SizedBox(height: 8),
                                WideTwoColumnGrid(
                                  key: const Key('usage_providers_grid'),
                                  rowSpacing: 10,
                                  children: [
                                    for (final p in providers)
                                      _ProviderQuotaCard(
                                        key: Key('usage_provider_card_${p.id}'),
                                        id: p.id,
                                        title: p.displayName,
                                        brandHint: '${p.providerId} ${p.displayName}',
                                        badge: p.planLabel ?? p.accountLabel,
                                        ok: p.status == 'available',
                                        errorText: p.error ??
                                            (p.status != 'available' ? s.usageUnavailableLabel : null),
                                        windows: [
                                          for (final w in p.windows)
                                            _QuotaBarData(
                                              windowId: w.id,
                                              period: classifyQuotaWindow(
                                                id: w.id,
                                                label: w.label,
                                                durationSeconds: w.durationSeconds,
                                              ),
                                              label: w.label,
                                              remainingPercent:
                                                  w.remainingPercent ?? (100.0 - (w.usedPercent ?? 0.0)),
                                              resetLabel: w.resetsAt != null
                                                  ? formatUsageResetTime(
                                                      DateTime.tryParse(w.resetsAt!),
                                                      _updatedAt ?? DateTime.now(),
                                                    )
                                                  : '',
                                              tone: w.tone,
                                            ),
                                        ],
                                        notes: p.notes,
                                        strings: s,
                                      ),
                                  ],
                                ),
                                const SizedBox(height: 10),
                              ],
                              if (_externalSnapshots.isNotEmpty) ...[
                                _UsageSectionLabel(s.usageExternalHeading),
                                const SizedBox(height: 8),
                                WideTwoColumnGrid(
                                  key: const Key('usage_external_grid'),
                                  rowSpacing: 10,
                                  children: [
                                    for (final ext in _externalSnapshots)
                                      _ProviderQuotaCard(
                                        key: Key('usage_external_card_${ext.entryId}'),
                                        id: ext.entryId,
                                        title: ext.displayTitle,
                                        brandHint: '${ext.providerId} ${ext.providerName}',
                                        ok: ext.ok,
                                        errorText: ext.error,
                                        hintText: ext.hint,
                                        windows: [
                                          for (final (i, w) in ext.windows.indexed)
                                            _QuotaBarData(
                                              windowId: w.id.isEmpty ? 'w$i' : w.id,
                                              period: classifyQuotaWindow(
                                                id: w.id,
                                                label: w.label,
                                                durationSeconds: w.durationSeconds,
                                              ),
                                              label: w.label,
                                              remainingPercent: w.remainingPercent,
                                              resetLabel: w.resetLabel,
                                            ),
                                        ],
                                        notes: ext.notes,
                                        strings: s,
                                      ),
                                  ],
                                ),
                                const SizedBox(height: 10),
                              ],
                              _buildHostContextCard(
                                context: context,
                                c: c,
                                s: s,
                                ctrl: ctrl,
                                hostLabel: hostLabel,
                                activeCount: activeCount,
                                totalCount: totalCount,
                                hasActiveContext: hasActiveContext,
                                ctxUsed: ctxUsed ?? 0,
                                ctxSize: ctxSize ?? 0,
                                ratio: ratio,
                                pct: pct,
                                byEngine: byEngine,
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
    );
  }

  Widget _buildCustomizeView(
    BuildContext context,
    ExternalQuotaStore store,
    KiteonStrings s,
    AppColors c,
  ) {
    final entries = store.entries;
    return Column(
      key: const Key('usage_customize_panel'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (entries.isEmpty)
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: c.surface,
              borderRadius: BorderRadius.circular(AppRadius.card),
              border: Border.all(color: c.borderFaint),
            ),
            child: Text(
              s.usageNoExternalEntriesHint,
              style: TextStyle(fontSize: AppType.uiSm, color: c.foregroundSubtle, height: 1.45),
            ),
          )
        else
          WideTwoColumnGrid(
            rowSpacing: 8,
            children: [
              for (final entry in entries)
                Builder(
                  builder: (_) {
                    final adapter = externalQuotaAdapterById(entry.providerId);
                    final title = entry.label.trim().isEmpty
                        ? (adapter?.displayName ?? entry.providerId)
                        : '${adapter?.displayName ?? entry.providerId} · ${entry.label.trim()}';
                    final asset = brandLogoAsset('${entry.providerId} ${adapter?.displayName ?? ''}');
                    return Container(
                      key: Key('usage_ext_row_${entry.id}'),
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                      decoration: BoxDecoration(
                        color: c.card,
                        borderRadius: BorderRadius.circular(AppRadius.sm),
                        border: Border.all(color: c.borderFaint),
                      ),
                      child: Row(
                        children: [
                          if (asset != null) ...[
                            BrandLogo(asset: asset, size: 18),
                            const SizedBox(width: 8),
                          ],
                          Expanded(
                            child: Text(
                              title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: AppType.uiSm, fontWeight: FontWeight.w600),
                            ),
                          ),
                          Switch.adaptive(
                            key: Key('usage_ext_toggle_${entry.id}'),
                            value: entry.enabled,
                            onChanged: (v) {
                              unawaited(store.setEnabled(entry.id, v));
                              if (!v) {
                                widget.externalQuotaClient.evict(entry.id);
                              }
                            },
                          ),
                          IconButton(
                            key: Key('usage_ext_edit_${entry.id}'),
                            tooltip: s.usageEditAccountTooltip,
                            visualDensity: VisualDensity.compact,
                            icon: Icon(Icons.edit_outlined, size: 18, color: c.foregroundSubtle),
                            onPressed: () => unawaited(_openAddOrEditExternalDialog(entry)),
                          ),
                          IconButton(
                            key: Key('usage_ext_delete_${entry.id}'),
                            tooltip: s.usageDeleteAccountTooltip,
                            visualDensity: VisualDensity.compact,
                            icon: Icon(Icons.delete_outline, size: 18, color: c.destructive),
                            onPressed: () {
                              unawaited(store.remove(entry.id));
                              widget.externalQuotaClient.evict(entry.id);
                            },
                          ),
                        ],
                      ),
                    );
                  },
                ),
            ],
          ),
        const SizedBox(height: 12),
        FilledButton.icon(
          key: const Key('usage_add_external_btn'),
          onPressed: entries.length >= maxExternalQuotaEntries
              ? null
              : () => unawaited(_openAddOrEditExternalDialog()),
          icon: const Icon(Icons.add, size: 18),
          label: Text(s.usageAddAccountAction),
        ),
        const SizedBox(height: 12),
        ExpansionTile(
          tilePadding: const EdgeInsets.symmetric(horizontal: 4),
          childrenPadding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
          leading: Icon(Icons.verified_user_outlined, size: 18, color: c.foregroundSubtle),
          title: Text(
            s.usageSecurityNoteTitle,
            style: TextStyle(fontSize: AppType.uiSm, fontWeight: FontWeight.w600, color: c.foreground),
          ),
          children: [
            Text(
              s.usageSecurityNoteBody,
              style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle, height: 1.45),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildHostContextCard({
    required BuildContext context,
    required AppColors c,
    required KiteonStrings s,
    required SessionController ctrl,
    required String hostLabel,
    required int activeCount,
    required int totalCount,
    required bool hasActiveContext,
    required int ctxUsed,
    required int ctxSize,
    required double ratio,
    required int pct,
    required Map<String, int> byEngine,
  }) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(AppRadius.card),
        border: Border.all(color: c.borderFaint),
        boxShadow: context.shadows.xs,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.computer_outlined, size: 17, color: c.foregroundSubtle),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  hostLabel,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: AppType.uiBase, fontWeight: FontWeight.w600),
                ),
              ),
              const SizedBox(width: 8),
              Flexible(
                flex: 0,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 140),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    decoration: BoxDecoration(
                      color: ctrl.isConnected
                          ? c.success.withValues(alpha: AppAlpha.faint)
                          : c.surface,
                      borderRadius: BorderRadius.circular(AppRadius.pill),
                    ),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        ctrl.isConnected ? s.e2eeConnected : s.disconnected,
                        maxLines: 1,
                        style: TextStyle(
                          fontSize: AppType.uiXs,
                          fontWeight: FontWeight.w600,
                          color: ctrl.isConnected ? c.success : c.foregroundSubtle,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: _UsageMetricTile(
                  label: s.usageActiveThreadsLabel,
                  value: '$activeCount',
                  accent: activeCount > 0 ? c.running : c.foreground,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: _UsageMetricTile(
                  label: s.usageTotalThreadsLabel,
                  value: '$totalCount',
                  accent: c.foreground,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (hasActiveContext) ...[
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
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 190),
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
          ] else
            Text(
              s.usageNoActiveContextHint,
              style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtlest),
            ),
          if (byEngine.isNotEmpty) ...[
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                for (final entry in byEngine.entries)
                  Builder(
                    builder: (_) {
                      final asset = brandLogoAsset(entry.key);
                      return Container(
                        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                        decoration: BoxDecoration(
                          color: c.surface,
                          borderRadius: BorderRadius.circular(AppRadius.pill),
                          border: Border.all(color: c.borderFaint),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (asset != null) ...[
                              BrandLogo(asset: asset, size: 13),
                              const SizedBox(width: 5),
                            ],
                            Text(
                              '${entry.key}: ${entry.value}',
                              style: TextStyle(
                                fontSize: AppType.uiXs,
                                fontFamily: 'monospace',
                                fontWeight: FontWeight.w600,
                                color: c.foregroundSubtle,
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _UsageSectionLabel extends StatelessWidget {
  const _UsageSectionLabel(this.text);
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

@immutable
class _QuotaBarData {
  const _QuotaBarData({
    required this.label,
    required this.remainingPercent,
    this.windowId = '',
    this.period = QuotaPeriod.other,
    this.resetLabel = '',
    this.tone = 'default',
  });

  final String label;
  final double remainingPercent;
  final String windowId;
  final QuotaPeriod period;
  final String resetLabel;
  final String tone;
}

class _ProviderQuotaCard extends StatelessWidget {
  const _ProviderQuotaCard({
    super.key,
    required this.id,
    required this.title,
    required this.brandHint,
    required this.ok,
    required this.windows,
    required this.strings,
    this.badge,
    this.notes = const [],
    this.errorText,
    this.hintText,
  });

  /// Stable card identity (host report id or external entry id) used for tile keys.
  final String id;
  final String title;
  final String brandHint;
  final String? badge;
  final bool ok;
  final List<_QuotaBarData> windows;
  final List<String> notes;
  final String? errorText;
  final String? hintText;
  final KiteonStrings strings;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final asset = brandLogoAsset(brandHint);

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(AppRadius.card),
        border: Border.all(color: c.borderFaint),
        boxShadow: context.shadows.xs,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              if (asset != null) ...[
                BrandLogo(asset: asset, size: 17),
                const SizedBox(width: 7),
              ],
              Expanded(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: AppType.uiBase, fontWeight: FontWeight.w600),
                ),
              ),
              if (badge != null && badge!.trim().isNotEmpty) ...[
                const SizedBox(width: 8),
                Flexible(
                  flex: 0,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 120),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                      decoration: BoxDecoration(
                        color: c.surface,
                        borderRadius: BorderRadius.circular(AppRadius.pill),
                        border: Border.all(color: c.borderFaint),
                      ),
                      child: Text(
                        badge!.trim(),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle),
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
          if (!ok || windows.isEmpty) ...[
            const SizedBox(height: 8),
            Text(
              errorText ?? strings.usageUnavailableLabel,
              style: TextStyle(
                fontSize: AppType.uiSm,
                color: ok ? c.foregroundSubtle : c.destructive,
              ),
            ),
            if (hintText != null && hintText!.trim().isNotEmpty) ...[
              const SizedBox(height: 3),
              Text(
                hintText!,
                style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtlest),
              ),
            ],
          ] else ...[
            const SizedBox(height: 10),
            // Upstream may repeat or omit window ids, so tile keys are made unique per card.
            Builder(
              builder: (context) {
                final seenWindowIds = <String>{};
                String tileKey(int index, String windowId) {
                  var candidate = windowId.trim().isEmpty ? 'w$index' : windowId.trim();
                  if (!seenWindowIds.add(candidate)) {
                    candidate = '${candidate}_$index';
                    seenWindowIds.add(candidate);
                  }
                  return 'usage_quota_bar_${id}_$candidate';
                }

                return LayoutBuilder(
                  builder: (context, constraints) {
                    final textScale = MediaQuery.textScalerOf(context).scale(1.0);
                    final twoCols = constraints.maxWidth >= 260 * textScale && windows.length >= 2;
                    Widget tile(int index) => _QuotaBarTile(
                          key: ValueKey(tileKey(index, windows[index].windowId)),
                          data: windows[index],
                          strings: strings,
                        );
                    if (!twoCols) {
                      return Column(
                        children: [
                          for (var i = 0; i < windows.length; i++) ...[
                            tile(i),
                            if (i + 1 < windows.length) const SizedBox(height: 8),
                          ],
                        ],
                      );
                    }
                    final rows = <Widget>[];
                    for (var i = 0; i < windows.length; i += 2) {
                      final hasRight = i + 1 < windows.length;
                      rows.add(
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(child: tile(i)),
                            const SizedBox(width: 10),
                            Expanded(
                              child: hasRight ? tile(i + 1) : const SizedBox.shrink(),
                            ),
                          ],
                        ),
                      );
                      if (i + 2 < windows.length) {
                        rows.add(const SizedBox(height: 8));
                      }
                    }
                    return Column(children: rows);
                  },
                );
              },
            ),
            if (notes.isNotEmpty) ...[
              const SizedBox(height: 8),
              for (final note in notes)
                Text(
                  note,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle),
                ),
            ],
          ],
        ],
      ),
    );
  }
}

class _QuotaBarTile extends StatelessWidget {
  const _QuotaBarTile({super.key, required this.data, required this.strings});

  final _QuotaBarData data;
  final KiteonStrings strings;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final rem = data.remainingPercent.clamp(0.0, 100.0);
    final remLabel = rem == rem.roundToDouble() ? '${rem.round()}%' : '${rem.toStringAsFixed(1)}%';
    final Color barColor;
    if (data.tone == 'danger' || rem <= 15.0) {
      barColor = c.destructive;
    } else if (data.tone == 'warning' || rem <= 30.0) {
      barColor = c.warning;
    } else {
      // Healthy bars are told apart by window length instead of sharing one green.
      barColor = switch (data.period) {
        QuotaPeriod.short => c.quotaShort,
        QuotaPeriod.monthly => c.quotaMonthly,
        QuotaPeriod.weekly || QuotaPeriod.other => c.success,
      };
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        border: Border.all(color: c.borderFaint),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  data.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle),
                ),
              ),
              const SizedBox(width: 4),
              Text(
                remLabel,
                maxLines: 1,
                style: TextStyle(
                  fontSize: AppType.uiSm,
                  fontWeight: FontWeight.w700,
                  color: barColor,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
          const SizedBox(height: 5),
          ClipRRect(
            borderRadius: BorderRadius.circular(AppRadius.pill),
            child: LinearProgressIndicator(
              value: rem / 100.0,
              minHeight: 5,
              backgroundColor: c.borderFaint,
              valueColor: AlwaysStoppedAnimation<Color>(barColor),
            ),
          ),
          if (data.resetLabel.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              strings.usageResetAtLabel(data.resetLabel),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 10,
                color: c.foregroundSubtlest,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _ExternalQuotaEditorDialog extends StatefulWidget {
  const _ExternalQuotaEditorDialog({
    required this.strings,
    this.existing,
  });

  final KiteonStrings strings;
  final ExternalQuotaConfig? existing;

  @override
  State<_ExternalQuotaEditorDialog> createState() => _ExternalQuotaEditorDialogState();
}

class _ExternalQuotaEditorDialogState extends State<_ExternalQuotaEditorDialog> {
  late String _providerId;
  late final TextEditingController _apiKeyCtrl;
  late final TextEditingController _labelCtrl;
  late final TextEditingController _baseUrlCtrl;
  bool _obscureKey = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _providerId = externalQuotaAdapterById(widget.existing?.providerId ?? '')?.id ??
        kExternalQuotaAdapters.first.id;
    _apiKeyCtrl = TextEditingController(text: widget.existing?.apiKey ?? '');
    _labelCtrl = TextEditingController(text: widget.existing?.label ?? '');
    _baseUrlCtrl = TextEditingController(text: widget.existing?.baseUrl ?? '');
  }

  @override
  void dispose() {
    _apiKeyCtrl.dispose();
    _labelCtrl.dispose();
    _baseUrlCtrl.dispose();
    super.dispose();
  }

  ExternalQuotaAdapter get _adapter =>
      externalQuotaAdapterById(_providerId) ?? kExternalQuotaAdapters.first;

  void _submit() {
    final s = widget.strings;
    final key = _apiKeyCtrl.text.trim();
    if (!isValidExternalApiKey(key)) {
      setState(() => _error = s.usageInvalidKeyError);
      return;
    }
    final customBase = _baseUrlCtrl.text.trim();
    if (customBase.isNotEmpty &&
        resolveExternalQuotaUri(_adapter, customBaseUrl: customBase) == null) {
      setState(() => _error = s.usageInvalidUrlError);
      return;
    }
    final id = widget.existing?.id ??
        '${_adapter.id}_${DateTime.now().microsecondsSinceEpoch}';
    Navigator.of(context).pop(
      ExternalQuotaConfig(
        id: id,
        providerId: _adapter.id,
        apiKey: key,
        label: _labelCtrl.text.trim(),
        baseUrl: customBase,
        enabled: widget.existing?.enabled ?? true,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.strings;
    final c = context.colors;
    final resolvedUri = resolveExternalQuotaUri(_adapter, customBaseUrl: _baseUrlCtrl.text);

    return AlertDialog(
      title: Text(widget.existing == null ? s.usageAddAccountAction : s.usageEditAccountTitle),
      content: SizedBox(
        width: math.min(440.0, MediaQuery.sizeOf(context).width - 48),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              DropdownButtonFormField<String>(
                key: const Key('usage_ext_provider_dropdown'),
                initialValue: _providerId,
                isExpanded: true,
                decoration: InputDecoration(labelText: s.usageProviderLabel),
                items: [
                  for (final a in kExternalQuotaAdapters)
                    DropdownMenuItem(value: a.id, child: Text(a.displayName)),
                ],
                onChanged: widget.existing != null
                    ? null
                    : (v) {
                        if (v != null) setState(() => _providerId = v);
                      },
              ),
              const SizedBox(height: 10),
              TextField(
                key: const Key('usage_ext_apikey_field'),
                controller: _apiKeyCtrl,
                obscureText: _obscureKey,
                autocorrect: false,
                enableSuggestions: false,
                decoration: InputDecoration(
                  labelText: s.usageApiKeyLabel,
                  hintText: s.usageApiKeyHint,
                  suffixIcon: IconButton(
                    tooltip: s.usageToggleKeyVisibilityTooltip,
                    icon: Icon(_obscureKey ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                    onPressed: () => setState(() => _obscureKey = !_obscureKey),
                  ),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                key: const Key('usage_ext_label_field'),
                controller: _labelCtrl,
                maxLength: 48,
                decoration: InputDecoration(
                  labelText: s.usageAccountAliasLabel,
                  hintText: s.usageAccountAliasHint,
                  counterText: '',
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                key: const Key('usage_ext_baseurl_field'),
                controller: _baseUrlCtrl,
                autocorrect: false,
                onChanged: (_) => setState(() {}),
                decoration: InputDecoration(
                  labelText: s.usageBaseUrlLabel,
                  hintText: _adapter.defaultBaseUrl,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                '${s.usageDirectEndpointPrefix}${resolvedUri?.toString() ?? '—'}',
                style: TextStyle(
                  fontSize: AppType.uiXs,
                  fontFamily: 'monospace',
                  color: resolvedUri == null ? c.destructive : c.foregroundSubtlest,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                _adapter.authHint(isZh: s.isZh),
                style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle),
              ),
              if (_error != null) ...[
                const SizedBox(height: 8),
                Text(
                  _error!,
                  key: const Key('usage_ext_form_error'),
                  style: TextStyle(fontSize: AppType.uiXs, color: c.destructive),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.cancel),
        ),
        FilledButton(
          key: const Key('usage_ext_save_btn'),
          onPressed: _submit,
          child: Text(s.usageSaveAction),
        ),
      ],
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

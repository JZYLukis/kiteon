import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/breakpoints.dart';
import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/session_controller.dart';
import 'wide_layout_widgets.dart';

/// Deterministic signature used to show the one-time onboarding/switch banner
/// once per `(host, backend mode)` and automatically resurface it when a host
/// hot-switches backends (e.g. Native ACP <-> Paseo Desktop Bridge).
String capabilityBannerSignature(BackendCapabilitiesSnapshot snap) {
  final connSig = snap.connectors == null
      ? ''
      : '|${(snap.connectors!.map((c) => c.connectorId).toList()..sort()).join(',')}';
  return '${snap.backendId}|${snap.continuityMode.wireValue}|${snap.deleteSemantics.wireValue}$connSig';
}

/// Counts how many of the 15 standardized capabilities are supported
/// (`native`, `emulated`, or `partial`).
int countSupportedCapabilities(BackendCapabilitiesMap caps) {
  final all = <CapabilityItemStatus>[
    caps.compliantAccess,
    caps.sessionCrud,
    caps.turnStreaming,
    caps.losslessSync,
    caps.liveDesktopContinuity,
    caps.processTransparency,
    caps.structuredDiff,
    caps.permissionApproval,
    caps.runtimeControls,
    caps.imageAttachments,
    caps.historyPagination,
    caps.commandsAndContext,
    caps.workspaceHierarchy,
    caps.crossEngineHandoff,
    caps.providerUsage,
  ];
  return all.where((item) => item.isSupported).length;
}

/// Compact one-time dismissible banner displayed on Task Home upon initial
/// connection to a real host or after a daemon hot backend switch.
class BackendCapabilitiesBanner extends StatelessWidget {
  const BackendCapabilitiesBanner({
    super.key,
    required this.snapshot,
    required this.strings,
    required this.onInspect,
    required this.onDismiss,
  });

  final BackendCapabilitiesSnapshot snapshot;
  final KiteonStrings strings;
  final VoidCallback onInspect;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final isLive = snapshot.isLiveDesktop;
    final accent = isLive ? c.brandAccentBright : c.foregroundSubtle;
    final verdict = isLive
        ? strings.continuityLiveDesktop
        : strings.continuityHeadlessLocal;

    final textScale = MediaQuery.textScalerOf(context).scale(1.0);
    final compactStack = textScale > 1.35;

    return Container(
      key: const Key('backend_capabilities_onboarding_banner'),
      width: double.infinity,
      decoration: BoxDecoration(
        color: c.surface,
        border: Border(bottom: BorderSide(color: c.border)),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: compactStack
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Icon(
                        isLive ? Icons.sync_alt : Icons.terminal_outlined,
                        size: 16,
                        color: accent,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        strings.capabilitiesBannerSummary(
                            snapshot.displayName, verdict),
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: AppType.uiXs, color: c.foreground),
                      ),
                    ),
                    IconButton(
                      key: const Key('dismiss_capabilities_banner_btn'),
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints:
                          const BoxConstraints(minWidth: 28, minHeight: 28),
                      tooltip: strings.close,
                      icon: Icon(Icons.close,
                          size: 15, color: c.foregroundSubtle),
                      onPressed: onDismiss,
                    ),
                  ],
                ),
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton(
                    key: const Key('open_capabilities_from_banner_btn'),
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      minimumSize: const Size(0, 28),
                    ),
                    onPressed: onInspect,
                    child: Text(
                      strings.capabilitiesDetailsAction,
                      style: TextStyle(
                        fontSize: AppType.uiXs,
                        fontWeight: FontWeight.w600,
                        color: c.brandAccentBright,
                      ),
                    ),
                  ),
                ),
              ],
            )
          : Row(
              children: [
                Icon(
                  isLive ? Icons.sync_alt : Icons.terminal_outlined,
                  size: 16,
                  color: accent,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    strings.capabilitiesBannerSummary(
                        snapshot.displayName, verdict),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style:
                        TextStyle(fontSize: AppType.uiXs, color: c.foreground),
                  ),
                ),
                const SizedBox(width: 4),
                TextButton(
                  key: const Key('open_capabilities_from_banner_btn'),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    minimumSize: const Size(0, 28),
                  ),
                  onPressed: onInspect,
                  child: Text(
                    strings.capabilitiesDetailsAction,
                    style: TextStyle(
                      fontSize: AppType.uiXs,
                      fontWeight: FontWeight.w600,
                      color: c.brandAccentBright,
                    ),
                  ),
                ),
                IconButton(
                  key: const Key('dismiss_capabilities_banner_btn'),
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints:
                      const BoxConstraints(minWidth: 28, minHeight: 28),
                  tooltip: strings.close,
                  icon: Icon(Icons.close, size: 15, color: c.foregroundSubtle),
                  onPressed: onDismiss,
                ),
              ],
            ),
    );
  }
}

/// Opens the transparent Connection & Backend Capability Card modal sheet.
Future<void> showBackendCapabilitiesSheet({
  required BuildContext context,
  required SessionController controller,
  required KiteonStrings strings,
}) {
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    constraints: wideSheetConstraints(context),
    builder: (sheetCtx) {
      return ListenableBuilder(
        listenable: controller,
        builder: (ctx, _) {
          final c = ctx.colors;
          final snap = controller.backendCapabilities;
          final host = controller.activeHost;
          final transportLabel = switch (controller.activeTransport) {
            ActiveTransportKind.lan => strings.transportLan,
            ActiveTransportKind.relay => strings.transportRelay,
            ActiveTransportKind.demo => strings.demoModeBadge,
            ActiveTransportKind.none => strings.disconnected,
          };

          return SafeArea(
            key: const Key('backend_capabilities_sheet'),
            top: false,
            child: Center(
              widthFactor: 1.0,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: 760,
                  maxHeight: MediaQuery.sizeOf(ctx).height * 0.84,
                ),
                child: ListView(
                  shrinkWrap: true,
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            strings.capabilitiesTitle,
                            style: const TextStyle(
                              fontSize: AppType.uiLg,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        IconButton(
                          key: const Key('close_capabilities_sheet_btn'),
                          visualDensity: VisualDensity.compact,
                          tooltip: strings.close,
                          onPressed: () => Navigator.of(sheetCtx).pop(),
                          icon: const Icon(Icons.close, size: 19),
                        ),
                      ],
                    ),
                    if (host != null) ...[
                      const SizedBox(height: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 10),
                        decoration: BoxDecoration(
                          color: c.surface,
                          borderRadius: BorderRadius.circular(AppRadius.sm),
                          border: Border.all(color: c.border),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Wrap(
                              spacing: 6,
                              runSpacing: 6,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                Text(
                                  host.daemonName,
                                  style: const TextStyle(
                                    fontSize: AppType.uiBase,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                _MetaPill(
                                  label: transportLabel,
                                  color: c.brandAccentBright,
                                  bg: c.brandAccent
                                      .withValues(alpha: AppAlpha.light),
                                ),
                                if (!controller.isDemoMode)
                                  _MetaPill(
                                    label: strings.connectionDetailsE2eeVerified,
                                    color: c.success,
                                    bg: c.success
                                        .withValues(alpha: AppAlpha.light),
                                  ),
                              ],
                            ),
                            if (host.url.isNotEmpty) ...[
                              const SizedBox(height: 4),
                              Text(
                                host.url,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: AppType.uiXs,
                                  fontFamily: 'monospace',
                                  color: c.foregroundSubtle,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ],
                    const SizedBox(height: 12),
                    if (snap != null)
                      BackendCapabilityCard(
                        snapshot: snap,
                        strings: strings,
                      )
                    else
                      Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: c.surface,
                          borderRadius: BorderRadius.circular(AppRadius.sm),
                          border: Border.all(color: c.border),
                        ),
                        child: Text(
                          strings.capabilitiesUnavailableHint,
                          style: TextStyle(
                            fontSize: AppType.uiCaption,
                            color: c.foregroundSubtle,
                          ),
                        ),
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

/// Full single-source-of-truth Backend Capability Card driven directly by
/// runtime [BackendCapabilitiesSnapshot] (ADR 0007).
class BackendCapabilityCard extends StatelessWidget {
  const BackendCapabilityCard({
    super.key,
    required this.snapshot,
    required this.strings,
  });

  final BackendCapabilitiesSnapshot snapshot;
  final KiteonStrings strings;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final caps = snapshot.capabilities;
    final supportedCount = countSupportedCapabilities(caps);
    final isLive = snapshot.isLiveDesktop;
    final isArchive =
        snapshot.deleteSemantics == ThreadDeleteSemantics.archive;

    final l0Rows = <_CapRowData>[
      _CapRowData('L0.1', strings.capL01CompliantAccess, caps.compliantAccess),
      _CapRowData('L0.2', strings.capL02SessionCrud, caps.sessionCrud),
      _CapRowData('L0.3', strings.capL03TurnStreaming, caps.turnStreaming),
      _CapRowData('L0.4', strings.capL04LosslessSync, caps.losslessSync),
    ];
    final l1Rows = <_CapRowData>[
      _CapRowData(
          'L1.1', strings.capL11LiveDesktop, caps.liveDesktopContinuity),
      _CapRowData('L1.2', strings.capL12ProcessTransparency,
          caps.processTransparency),
      _CapRowData('L1.3', strings.capL13StructuredDiff, caps.structuredDiff),
      _CapRowData(
          'L1.4', strings.capL14PermissionApproval, caps.permissionApproval),
      _CapRowData('L1.5', strings.capL15RuntimeControls, caps.runtimeControls),
    ];
    final l2Rows = <_CapRowData>[
      _CapRowData(
          'L2.1', strings.capL21ImageAttachments, caps.imageAttachments),
      _CapRowData(
          'L2.2', strings.capL22HistoryPagination, caps.historyPagination),
      _CapRowData(
          'L2.3', strings.capL23CommandsAndContext, caps.commandsAndContext),
      _CapRowData(
          'L2.4', strings.capL24WorkspaceHierarchy, caps.workspaceHierarchy),
      _CapRowData(
          'L2.5', strings.capL25CrossEngineHandoff, caps.crossEngineHandoff),
      _CapRowData('L2.6', strings.capL26ProviderUsage, caps.providerUsage),
    ];

    return Container(
      key: const Key('backend_capability_card'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(AppRadius.card),
        border: Border.all(color: c.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                snapshot.displayName,
                style: const TextStyle(
                  fontSize: AppType.uiBase,
                  fontWeight: FontWeight.w700,
                ),
              ),
              _MetaPill(
                label: strings.capabilitiesSupportedCount(supportedCount, 15),
                color: c.foreground,
                bg: c.surface,
              ),
            ],
          ),
          const SizedBox(height: 3),
          Text(
            snapshot.protocolSummary,
            style: TextStyle(
              fontSize: AppType.uiXs,
              color: c.foregroundSubtle,
            ),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              _MetaPill(
                key: const Key('capability_continuity_verdict'),
                icon: isLive ? Icons.sync_alt : Icons.terminal_outlined,
                label: isLive
                    ? strings.continuityLiveDesktop
                    : strings.continuityHeadlessLocal,
                color: isLive ? c.brandAccentBright : c.foregroundSubtle,
                bg: isLive
                    ? c.brandAccent.withValues(alpha: AppAlpha.light)
                    : c.surface,
              ),
              _MetaPill(
                key: const Key('capability_delete_semantics'),
                icon: isArchive
                    ? Icons.archive_outlined
                    : Icons.delete_outline,
                label: isArchive
                    ? strings.deleteSemanticsArchive
                    : strings.deleteSemanticsDelete,
                color: c.foregroundSubtle,
                bg: c.surface,
              ),
              if (snapshot.verificationTier != null)
                _verificationTierPill(
                  key: const Key('capability_verification_tier'),
                  tier: snapshot.verificationTier!,
                  strings: strings,
                  c: c,
                ),
            ],
          ),
          const SizedBox(height: 14),
          if (snapshot.connectors != null &&
              snapshot.connectors!.length >= 2) ...[
            _MountedConnectorsSection(
              connectors: snapshot.connectors!,
              strings: strings,
            ),
            const SizedBox(height: 14),
          ],
          _TierSection(
              title: strings.capabilityTierL0, rows: l0Rows, strings: strings),
          const SizedBox(height: 12),
          _TierSection(
              title: strings.capabilityTierL1, rows: l1Rows, strings: strings),
          const SizedBox(height: 12),
          _TierSection(
              title: strings.capabilityTierL2, rows: l2Rows, strings: strings),
        ],
      ),
    );
  }
}

class _MountedConnectorsSection extends StatelessWidget {
  const _MountedConnectorsSection({
    required this.connectors,
    required this.strings,
  });

  final List<ConnectorCapabilitySummary> connectors;
  final KiteonStrings strings;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Column(
      key: const Key('mounted_connectors_section'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          strings.mountedConnectorsTitle,
          style: TextStyle(
            fontSize: AppType.uiXs,
            fontWeight: FontWeight.w700,
            color: c.foregroundSubtle,
          ),
        ),
        const SizedBox(height: 6),
        WideTwoColumnGrid(
          key: const Key('mounted_connectors_grid'),
          minTwoColumnWidth: kiteonTwoColumnSheetBreakpoint,
          rowSpacing: 8,
          children: [
            for (final conn in connectors)
              Container(
                key: Key('mounted_connector_${conn.connectorId}'),
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color: c.surface,
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  border: Border.all(color: c.borderFaint),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          conn.displayName,
                          style: const TextStyle(
                            fontSize: AppType.uiSm,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        _MetaPill(
                          icon: conn.isOnline
                              ? Icons.check_circle_outline
                              : Icons.cloud_off_outlined,
                          label: conn.isOnline
                              ? strings.connectorOnline
                              : strings.connectorOffline,
                          color: conn.isOnline ? c.success : c.destructive,
                          bg: (conn.isOnline ? c.success : c.destructive)
                              .withValues(alpha: AppAlpha.light),
                        ),
                        _MetaPill(
                          label: conn.isLiveDesktop
                              ? strings.continuityLiveDesktop
                              : strings.continuityHeadlessLocal,
                          color: conn.isLiveDesktop
                              ? c.brandAccentBright
                              : c.foregroundSubtle,
                          bg: conn.isLiveDesktop
                              ? c.brandAccent.withValues(alpha: AppAlpha.light)
                              : c.card,
                        ),
                        if (conn.verificationTier != null)
                          _verificationTierPill(
                            key: Key(
                                'mounted_connector_tier_${conn.connectorId}'),
                            tier: conn.verificationTier!,
                            strings: strings,
                            c: c,
                          ),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      conn.error != null && conn.error!.isNotEmpty
                          ? '${conn.protocolSummary} — ${conn.error}'
                          : conn.protocolSummary,
                      style: TextStyle(
                        fontSize: AppType.uiXs,
                        color: conn.isOnline
                            ? c.foregroundSubtle
                            : c.destructive,
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ],
    );
  }
}

class _CapRowData {
  const _CapRowData(this.code, this.label, this.status);

  final String code;
  final String label;
  final CapabilityItemStatus status;
}

class _TierSection extends StatelessWidget {
  const _TierSection({
    required this.title,
    required this.rows,
    required this.strings,
  });

  final String title;
  final List<_CapRowData> rows;
  final KiteonStrings strings;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: TextStyle(
            fontSize: AppType.uiXs,
            fontWeight: FontWeight.w700,
            color: c.foregroundSubtle,
          ),
        ),
        const SizedBox(height: 6),
        LayoutBuilder(
          builder: (context, constraints) {
            final useTwoCols =
                constraints.maxWidth >= kiteonTwoColumnSheetBreakpoint &&
                    rows.length >= 2;
            if (!useTwoCols) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (var i = 0; i < rows.length; i++) ...[
                    if (i > 0) Divider(height: 12, color: c.borderFaint),
                    _CapabilityRow(row: rows[i], strings: strings),
                  ],
                ],
              );
            }
            return WideTwoColumnGrid(
              minTwoColumnWidth: kiteonTwoColumnSheetBreakpoint,
              columnSpacing: 14,
              rowSpacing: 8,
              children: [
                for (final row in rows)
                  Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 10, vertical: 8),
                    decoration: BoxDecoration(
                      color: c.surface,
                      borderRadius: BorderRadius.circular(AppRadius.sm),
                      border: Border.all(color: c.borderFaint),
                    ),
                    child: _CapabilityRow(row: row, strings: strings),
                  ),
              ],
            );
          },
        ),
      ],
    );
  }
}

class _CapabilityRow extends StatelessWidget {
  const _CapabilityRow({required this.row, required this.strings});

  final _CapRowData row;
  final KiteonStrings strings;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final (icon, color, bg) = switch (row.status.level) {
      CapabilitySupportLevel.native => (
          Icons.check_circle_outline,
          c.success,
          c.success.withValues(alpha: AppAlpha.light),
        ),
      CapabilitySupportLevel.emulated => (
          Icons.auto_fix_high_outlined,
          c.brandAccentBright,
          c.brandAccent.withValues(alpha: AppAlpha.light),
        ),
      CapabilitySupportLevel.partial => (
          Icons.warning_amber_rounded,
          c.warning,
          c.warning.withValues(alpha: AppAlpha.light),
        ),
      CapabilitySupportLevel.unsupported => (
          Icons.block_outlined,
          c.foregroundSubtle,
          c.surface,
        ),
    };

    return LayoutBuilder(
      builder: (context, constraints) {
        final textScale = MediaQuery.textScalerOf(context).scale(1.0);
        final stacked = textScale > 1.3 || constraints.maxWidth < 310;
        final codeWidget = Text(
          row.code,
          maxLines: 1,
          softWrap: false,
          style: TextStyle(
            fontSize: AppType.uiXs,
            fontFamily: 'monospace',
            fontWeight: FontWeight.w600,
            color: c.foregroundSubtlest,
          ),
        );
        final labelWidget = Text(
          row.label,
          style: TextStyle(
            fontSize: AppType.uiSm,
            fontWeight: FontWeight.w500,
            color: row.status.isSupported ? c.foreground : c.foregroundSubtle,
          ),
        );
        final pillWidget = _MetaPill(
          icon: icon,
          label: strings.capabilityLevelLabel(row.status.level),
          color: color,
          bg: bg,
        );

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (stacked) ...[
              Row(
                children: [
                  codeWidget,
                  const SizedBox(width: 8),
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: pillWidget,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 3),
              labelWidget,
            ] else
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  ConstrainedBox(
                    constraints: const BoxConstraints(minWidth: 36),
                    child: codeWidget,
                  ),
                  const SizedBox(width: 6),
                  Expanded(child: labelWidget),
                  const SizedBox(width: 8),
                  Flexible(flex: 0, child: pillWidget),
                ],
              ),
            if (row.status.reason != null && row.status.reason!.isNotEmpty) ...[
              const SizedBox(height: 3),
              Padding(
                padding: EdgeInsets.only(left: stacked ? 0 : 42),
                child: Text(
                  row.status.reason!,
                  style: TextStyle(
                    fontSize: AppType.uiXs,
                    color: c.foregroundSubtle,
                  ),
                ),
              ),
            ],
          ],
        );
      },
    );
  }
}

Widget _verificationTierPill({
  Key? key,
  required VerificationTier tier,
  required KiteonStrings strings,
  required AppColors c,
}) {
  final (icon, color, bg) = switch (tier) {
    VerificationTier.gate0Verified => (
        Icons.verified_outlined,
        c.success,
        c.success.withValues(alpha: AppAlpha.light),
      ),
    VerificationTier.contractVerified => (
        Icons.fact_check_outlined,
        c.brandAccentBright,
        c.brandAccent.withValues(alpha: AppAlpha.light),
      ),
    VerificationTier.unverifiedCustom => (
        Icons.tune_outlined,
        c.warning,
        c.warning.withValues(alpha: AppAlpha.light),
      ),
  };
  return _MetaPill(
    key: key,
    icon: icon,
    label: strings.verificationTierLabel(tier),
    color: color,
    bg: bg,
  );
}

class _MetaPill extends StatelessWidget {
  const _MetaPill({
    super.key,
    this.icon,
    required this.label,
    required this.color,
    required this.bg,
  });

  final IconData? icon;
  final String label;
  final Color color;
  final Color bg;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(AppRadius.pill),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 12, color: color),
            const SizedBox(width: 4),
          ],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: AppType.uiXs,
                fontWeight: FontWeight.w600,
                color: color,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

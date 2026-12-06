import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/error_format.dart';
import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/session_controller.dart';
import '../state/ui_prefs.dart';
import 'backend_capability_card.dart';
import 'status_badge.dart';

class TaskHomeHeaderTitle extends StatelessWidget {
  const TaskHomeHeaderTitle({
    super.key,
    required this.label,
    required this.subtitle,
    required this.semanticsLabel,
    required this.state,
    required this.isDemo,
    required this.transport,
    required this.hasRelayConfigured,
    required this.lanLabel,
    required this.relayLabel,
    required this.onTap,
  });

  final String label;
  final String subtitle;
  final String semanticsLabel;
  final KiteonConnectionState state;
  final bool isDemo;
  final ActiveTransportKind transport;
  final bool hasRelayConfigured;
  final String lanLabel;
  final String relayLabel;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final dot = connectionDotColor(c, state, isDemo: isDemo);
    final showRelayBadge = !isDemo &&
        state == KiteonConnectionState.connected &&
        transport == ActiveTransportKind.relay;
    final showLanBadge = !isDemo &&
        state == KiteonConnectionState.connected &&
        transport == ActiveTransportKind.lan &&
        hasRelayConfigured;

    return Align(
      alignment: Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 320),
        child: Semantics(
          container: true,
          button: true,
          label: '$semanticsLabel: $label',
          child: InkWell(
            key: const Key('host_switcher_btn'),
            borderRadius: BorderRadius.circular(AppRadius.sm),
            onTap: onTap,
            child: Container(
              constraints: const BoxConstraints(minHeight: 46),
              padding: const EdgeInsets.symmetric(horizontal: 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.center,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 7,
                        height: 7,
                        decoration:
                            BoxDecoration(color: dot, shape: BoxShape.circle),
                      ),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: AppType.uiLg,
                            fontWeight: FontWeight.w600,
                            color: c.foreground,
                          ),
                        ),
                      ),
                      const SizedBox(width: 2),
                      Icon(Icons.expand_more,
                          size: 18, color: c.foregroundSubtle),
                    ],
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: Text(
                          subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              fontSize: AppType.uiXs,
                              color: c.foregroundSubtlest),
                        ),
                      ),
                      if (showRelayBadge || showLanBadge) ...[
                        const SizedBox(width: 6),
                        Container(
                          key: Key(showRelayBadge
                              ? 'transport_badge_relay'
                              : 'transport_badge_lan'),
                          padding: const EdgeInsets.symmetric(
                              horizontal: 5, vertical: 0.5),
                          decoration: BoxDecoration(
                            color: showRelayBadge
                                ? c.brandAccent
                                    .withValues(alpha: AppAlpha.light)
                                : c.accent,
                            borderRadius: BorderRadius.circular(AppRadius.pill),
                          ),
                          child: Text(
                            showRelayBadge ? relayLabel : lanLabel,
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w600,
                              color: showRelayBadge
                                  ? c.brandAccentBright
                                  : c.foregroundSubtle,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class TaskHomeStatusBanners extends StatelessWidget {
  const TaskHomeStatusBanners({
    super.key,
    required this.controller,
    required this.strings,
    required this.uiPrefs,
    required this.sessionDismissedCapSigs,
    required this.onInspectCapabilities,
    required this.onDismissCapabilities,
  });

  final SessionController controller;
  final KiteonStrings strings;
  final UiPrefsController? uiPrefs;
  final Map<String, String> sessionDismissedCapSigs;
  final void Function(String hostKey, BackendCapabilitiesSnapshot snapshot)
      onInspectCapabilities;
  final void Function(String hostKey, BackendCapabilitiesSnapshot snapshot)
      onDismissCapabilities;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final ctrl = controller;
    final s = strings;
    final showCapabilitiesBanner = !ctrl.isDemoMode &&
        ctrl.isConnected &&
        ctrl.backendCapabilities != null &&
        ctrl.activeHostKey != null &&
        (uiPrefs?.isLoaded ?? true) &&
        !(uiPrefs?.isBackendCapabilitiesAcknowledged(
                ctrl.activeHostKey!,
                capabilityBannerSignature(ctrl.backendCapabilities!)) ??
            false) &&
        sessionDismissedCapSigs[ctrl.activeHostKey!] !=
            capabilityBannerSignature(ctrl.backendCapabilities!);

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (ctrl.isDemoMode)
          Container(
            key: const Key('demo_mode_banner'),
            width: double.infinity,
            color: c.brandAccent.withValues(alpha: AppAlpha.faint),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Row(
              children: [
                Icon(Icons.science_outlined,
                    size: 15, color: c.brandAccentBright),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    s.demoBannerText,
                    style:
                        TextStyle(fontSize: AppType.uiXs, color: c.foreground),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                TextButton(
                  key: const Key('exit_demo_btn'),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    minimumSize: const Size(0, 28),
                  ),
                  onPressed: () => ctrl.exitDemoMode(),
                  child: Text(
                    s.exitDemo,
                    style: TextStyle(
                        fontSize: AppType.uiXs, color: c.brandAccentBright),
                  ),
                ),
              ],
            ),
          ),
        if (showCapabilitiesBanner)
          BackendCapabilitiesBanner(
            snapshot: ctrl.backendCapabilities!,
            strings: s,
            onInspect: () => onInspectCapabilities(
              ctrl.activeHostKey!,
              ctrl.backendCapabilities!,
            ),
            onDismiss: () => onDismissCapabilities(
              ctrl.activeHostKey!,
              ctrl.backendCapabilities!,
            ),
          ),
        if (!ctrl.isConnected && !ctrl.isDemoMode && ctrl.savedHosts.isNotEmpty)
          Container(
            key: const Key('offline_reconnect_strip'),
            width: double.infinity,
            color: c.surface,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Row(
              children: [
                Icon(Icons.cloud_off_outlined,
                    size: 15, color: c.foregroundSubtle),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    ctrl.isBusy
                        ? s.connecting
                        : (ctrl.isAutoReconnecting
                            ? s.reconnectingAttempt(
                                ctrl.autoReconnectAttempt,
                                ctrl.maxAutoReconnectAttempts,
                              )
                            : s.offlineStripText),
                    style: TextStyle(
                        fontSize: AppType.uiXs, color: c.foregroundSubtle),
                  ),
                ),
                TextButton(
                  key: const Key('offline_reconnect_btn'),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    minimumSize: const Size(0, 28),
                  ),
                  onPressed: ctrl.isBusy
                      ? null
                      : () {
                          if (ctrl.activeHost != null) {
                            ctrl.reconnectAndSync();
                          } else if (ctrl.savedHosts.isNotEmpty) {
                            ctrl.connectSavedHost(ctrl.savedHosts.first);
                          }
                        },
                  child: Text(
                    s.reconnectNow,
                    style: TextStyle(
                        fontSize: AppType.uiXs, color: c.brandAccentBright),
                  ),
                ),
              ],
            ),
          ),
        if (ctrl.lastError != null)
          Container(
            key: const Key('connected_error_banner'),
            width: double.infinity,
            color: c.destructive.withValues(alpha: AppAlpha.faint),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    formatUserFriendlyError(ctrl.lastError!, s),
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: AppType.uiSm, color: c.destructive),
                  ),
                ),
                IconButton(
                  key: const Key('dismiss_error_btn'),
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints:
                      const BoxConstraints(minWidth: 28, minHeight: 28),
                  tooltip: s.close,
                  icon: Icon(Icons.close, size: 16, color: c.destructive),
                  onPressed: ctrl.clearError,
                ),
              ],
            ),
          ),
      ],
    );
  }
}

class DraggableSidebarDivider extends StatelessWidget {
  const DraggableSidebarDivider({
    super.key,
    required this.tooltip,
    required this.dragging,
    required this.onDragDown,
    required this.onDragStart,
    required this.onDragUpdate,
    required this.onDragEnd,
    required this.onDragCancel,
    required this.onDoubleTapReset,
  });

  final String tooltip;
  final bool dragging;
  final ValueChanged<double> onDragDown;
  final ValueChanged<double> onDragStart;
  final ValueChanged<double> onDragUpdate;
  final ValueChanged<double> onDragEnd;
  final VoidCallback onDragCancel;
  final VoidCallback onDoubleTapReset;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return MouseRegion(
      cursor: SystemMouseCursors.resizeColumn,
      child: Tooltip(
        message: tooltip,
        child: Semantics(
          slider: true,
          label: tooltip,
          child: GestureDetector(
            key: const Key('wide_sidebar_resize_divider'),
            behavior: HitTestBehavior.opaque,
            onHorizontalDragDown: (d) => onDragDown(d.globalPosition.dx),
            onHorizontalDragStart: (d) => onDragStart(d.globalPosition.dx),
            onHorizontalDragUpdate: (d) => onDragUpdate(d.globalPosition.dx),
            onHorizontalDragEnd: (d) => onDragEnd(d.primaryVelocity ?? 0.0),
            onHorizontalDragCancel: onDragCancel,
            onDoubleTap: onDoubleTapReset,
            child: SizedBox(
              width: 16,
              child: Stack(
                alignment: Alignment.center,
                children: [
                  VerticalDivider(
                    width: 1,
                    thickness: dragging ? 2 : 1,
                    color: dragging ? c.brandAccent : c.border,
                  ),
                  Container(
                    width: 3,
                    height: 32,
                    decoration: BoxDecoration(
                      color: dragging
                          ? c.brandAccent
                          : c.foregroundSubtlest.withValues(alpha: 0.35),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class DraggableInspectorDivider extends StatelessWidget {
  const DraggableInspectorDivider({
    super.key,
    required this.tooltip,
    required this.width,
    required this.dragging,
    required this.onDragStart,
    required this.onDragUpdate,
    required this.onDragEnd,
    required this.onDragCancel,
    required this.onDoubleTapReset,
  });

  final String tooltip;
  final double width;
  final bool dragging;
  final VoidCallback onDragStart;
  final ValueChanged<double> onDragUpdate;
  final ValueChanged<double> onDragEnd;
  final VoidCallback onDragCancel;
  final VoidCallback onDoubleTapReset;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return MouseRegion(
      cursor: SystemMouseCursors.resizeColumn,
      child: Tooltip(
        message: tooltip,
        child: Semantics(
          slider: true,
          label: tooltip,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onHorizontalDragStart: (_) => onDragStart(),
            onHorizontalDragUpdate: (d) => onDragUpdate(d.delta.dx),
            onHorizontalDragEnd: (d) => onDragEnd(d.primaryVelocity ?? 0.0),
            onHorizontalDragCancel: onDragCancel,
            onDoubleTap: onDoubleTapReset,
            child: SizedBox(
              width: width,
              child: Stack(
                alignment: Alignment.center,
                children: [
                  VerticalDivider(
                    width: 1,
                    thickness: dragging ? 2 : 1,
                    color: dragging ? c.brandAccent : c.border,
                  ),
                  Container(
                    width: 3,
                    height: 32,
                    decoration: BoxDecoration(
                      color: dragging
                          ? c.brandAccent
                          : c.foregroundSubtlest.withValues(alpha: 0.35),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class CollapsedInspectorHandle extends StatefulWidget {
  const CollapsedInspectorHandle({
    super.key,
    required this.tooltip,
    required this.onOpen,
  });

  final String tooltip;
  final VoidCallback onOpen;

  @override
  State<CollapsedInspectorHandle> createState() =>
      _CollapsedInspectorHandleState();
}

class _CollapsedInspectorHandleState extends State<CollapsedInspectorHandle> {
  double? _dragDownX;
  double _lastDragX = 0.0;
  bool _triggered = false;

  void _triggerOpen() {
    if (_triggered) return;
    _triggered = true;
    unawaited(HapticFeedback.selectionClick().catchError((Object _) {}));
    widget.onOpen();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return SizedBox(
      width: 14,
      height: 112,
      child: Material(
        color: Colors.transparent,
        child: Tooltip(
          message: widget.tooltip,
          child: Semantics(
            button: true,
            label: widget.tooltip,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onHorizontalDragDown: (d) {
                _dragDownX = d.globalPosition.dx;
                _lastDragX = d.globalPosition.dx;
                _triggered = false;
              },
              onHorizontalDragStart: (d) {
                _dragDownX ??= d.globalPosition.dx;
                _lastDragX = d.globalPosition.dx;
                if (_lastDragX - _dragDownX! <= -20.0) {
                  _triggerOpen();
                }
              },
              onHorizontalDragUpdate: (d) {
                _lastDragX = d.globalPosition.dx;
                if (_dragDownX != null && _lastDragX - _dragDownX! <= -20.0) {
                  _triggerOpen();
                }
              },
              onHorizontalDragEnd: (d) {
                final vx = d.primaryVelocity ?? 0.0;
                final totalDx =
                    _dragDownX != null ? (_lastDragX - _dragDownX!) : 0.0;
                if (!_triggered && (totalDx < 0.0 || vx < -120.0)) {
                  _triggerOpen();
                }
                _dragDownX = null;
                _lastDragX = 0.0;
                _triggered = false;
              },
              onHorizontalDragCancel: () {
                _dragDownX = null;
                _lastDragX = 0.0;
                _triggered = false;
              },
              child: InkWell(
                key: const Key('open_inspector_edge_handle'),
                borderRadius: const BorderRadius.horizontal(
                  left: Radius.circular(8),
                ),
                onTap: widget.onOpen,
                child: Align(
                  alignment: Alignment.centerRight,
                  child: Padding(
                    padding: const EdgeInsets.only(right: 2),
                    child: Container(
                      width: 4,
                      height: 44,
                      decoration: BoxDecoration(
                        color: c.brandAccent.withValues(alpha: 0.48),
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class CollapsedSidebarHandle extends StatefulWidget {
  const CollapsedSidebarHandle({
    super.key,
    required this.tooltip,
    required this.onExpand,
  });

  final String tooltip;
  final VoidCallback onExpand;

  @override
  State<CollapsedSidebarHandle> createState() => _CollapsedSidebarHandleState();
}

class _CollapsedSidebarHandleState extends State<CollapsedSidebarHandle> {
  double? _dragDownX;
  double _lastDragX = 0.0;
  bool _triggered = false;

  void _triggerExpand() {
    if (_triggered) return;
    _triggered = true;
    unawaited(HapticFeedback.selectionClick().catchError((Object _) {}));
    widget.onExpand();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return SizedBox(
      width: 30,
      child: Material(
        color: Colors.transparent,
        child: Tooltip(
          message: widget.tooltip,
          child: Semantics(
            button: true,
            label: widget.tooltip,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onHorizontalDragDown: (d) {
                _dragDownX = d.globalPosition.dx;
                _lastDragX = d.globalPosition.dx;
                _triggered = false;
              },
              onHorizontalDragStart: (d) {
                _dragDownX ??= d.globalPosition.dx;
                _lastDragX = d.globalPosition.dx;
                if (_lastDragX - _dragDownX! >= 20.0) {
                  _triggerExpand();
                }
              },
              onHorizontalDragUpdate: (d) {
                _lastDragX = d.globalPosition.dx;
                if (_dragDownX != null && _lastDragX - _dragDownX! >= 20.0) {
                  _triggerExpand();
                }
              },
              onHorizontalDragEnd: (d) {
                final vx = d.primaryVelocity ?? 0.0;
                final totalDx =
                    _dragDownX != null ? (_lastDragX - _dragDownX!) : 0.0;
                if (!_triggered && (totalDx > 0.0 || vx > 120.0)) {
                  _triggerExpand();
                }
                _dragDownX = null;
                _lastDragX = 0.0;
                _triggered = false;
              },
              onHorizontalDragCancel: () {
                _dragDownX = null;
                _lastDragX = 0.0;
                _triggered = false;
              },
              child: InkWell(
                key: const Key('toggle_pane_expanded_btn'),
                onTap: widget.onExpand,
                child: Container(
                  decoration: BoxDecoration(
                    border: Border(right: BorderSide(color: c.borderFaint)),
                  ),
                  child: Stack(
                    children: [
                      Positioned(
                        top: 14,
                        left: 0,
                        right: 0,
                        child: Center(
                          child: Icon(Icons.keyboard_double_arrow_right,
                              size: 16, color: c.foregroundSubtle),
                        ),
                      ),
                      // Thumb-zone pill aligned with Android gesture exclusion zone
                      // and matching the exact 112dp vertical anchor of the right handle.
                      Align(
                        alignment: const Alignment(0, 0.22),
                        child: SizedBox(
                          height: 112,
                          child: Center(
                            child: Container(
                              width: 4,
                              height: 44,
                              decoration: BoxDecoration(
                                color:
                                    c.foregroundSubtlest.withValues(alpha: 0.45),
                                borderRadius: BorderRadius.circular(2),
                              ),
                            ),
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
      ),
    );
  }
}

class DualPaneEmptyView extends StatelessWidget {
  const DualPaneEmptyView({
    super.key,
    required this.strings,
    required this.collapsed,
    required this.canCreate,
    this.onExpand,
    required this.onCreateThread,
  });

  final KiteonStrings strings;
  final bool collapsed;
  final bool canCreate;
  final VoidCallback? onExpand;
  final VoidCallback onCreateThread;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              collapsed ? Icons.menu_open : Icons.chat_bubble_outline,
              size: 40,
              color: c.foregroundSubtlest,
            ),
            const SizedBox(height: 12),
            Text(
              collapsed
                  ? strings.sidebarCollapsedHint
                  : strings.selectThreadHint,
              textAlign: TextAlign.center,
              style:
                  TextStyle(color: c.foregroundSubtle, fontSize: AppType.uiSm),
            ),
            if (collapsed) ...[
              const SizedBox(height: 16),
              FilledButton.tonalIcon(
                key: const Key('empty_expand_pane_btn'),
                onPressed: onExpand,
                icon: const Icon(Icons.keyboard_double_arrow_right, size: 18),
                label: Text(strings.expandSidebarTooltip),
              ),
              if (canCreate) ...[
                const SizedBox(height: 8),
                TextButton(
                  key: const Key('create_thread_btn'),
                  onPressed: onCreateThread,
                  child: Text(strings.newThread),
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}

class CompletionAlertBanner extends StatelessWidget {
  const CompletionAlertBanner({
    super.key,
    required this.alert,
    required this.strings,
    required this.onDismiss,
    this.onOpen,
  });

  final ThreadCompletionAlert alert;
  final KiteonStrings strings;
  final VoidCallback onDismiss;
  final VoidCallback? onOpen;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final primaryText = alert.isActiveThread
        ? strings.completionAlertActiveTurn
        : strings.completionAlertTitle(alert.threadTitle);
    final subtitleText = alert.isActiveThread ? null : alert.workspaceTitle;

    return Semantics(
      liveRegion: true,
      label: primaryText,
      child: GestureDetector(
        onVerticalDragEnd: (d) {
          if ((d.primaryVelocity ?? 0.0) < -180.0) {
            onDismiss();
          }
        },
        child: Container(
          key: const Key('completion_alert_banner'),
          decoration: BoxDecoration(
            color: c.card,
            borderRadius: BorderRadius.circular(AppRadius.card),
            border: Border.all(color: c.success.withValues(alpha: AppAlpha.mid)),
            boxShadow: context.shadows.md,
          ),
          child: Material(
            color: Colors.transparent,
            borderRadius: BorderRadius.circular(AppRadius.card),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: onOpen,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(10, 8, 6, 8),
                child: Row(
                  children: [
                    Container(
                      width: 26,
                      height: 26,
                      decoration: BoxDecoration(
                        color: c.success.withValues(alpha: AppAlpha.light),
                        shape: BoxShape.circle,
                      ),
                      alignment: Alignment.center,
                      child: Icon(
                        Icons.check_circle_outline,
                        size: 16,
                        color: c.success,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            primaryText,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: AppType.uiSm,
                              fontWeight: FontWeight.w600,
                              color: c.foreground,
                            ),
                          ),
                          if (subtitleText != null &&
                              subtitleText.isNotEmpty) ...[
                            const SizedBox(height: 1),
                            Text(
                              subtitleText,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: AppType.uiXs,
                                color: c.foregroundSubtle,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    if (onOpen != null) ...[
                      const SizedBox(width: 6),
                      TextButton(
                        key: const Key('completion_alert_open_btn'),
                        style: TextButton.styleFrom(
                          foregroundColor: c.success,
                          backgroundColor:
                              c.success.withValues(alpha: AppAlpha.faint),
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 4),
                          minimumSize: const Size(0, 30),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(AppRadius.pill),
                          ),
                        ),
                        onPressed: onOpen,
                        child: Text(
                          strings.completionAlertOpenAction,
                          maxLines: 1,
                          softWrap: false,
                          style: const TextStyle(
                            fontSize: AppType.uiXs,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                    IconButton(
                      key: const Key('completion_alert_dismiss_btn'),
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints:
                          const BoxConstraints(minWidth: 28, minHeight: 28),
                      tooltip: strings.close,
                      icon: Icon(Icons.close,
                          size: 16, color: c.foregroundSubtle),
                      onPressed: onDismiss,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

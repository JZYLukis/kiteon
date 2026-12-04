import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';
import 'motion.dart';

/// Single source of truth for thread status visual tokens.
({Color color, Color surface, String label}) threadStatusBadge(
  AppColors colors,
  KiteonStrings strings,
  String status,
) {
  final isLight = colors.card.computeLuminance() > 0.5;
  final errorColor = isLight ? const Color(0xFFB71C1C) : colors.destructive;
  final completedUnreadColor =
      isLight ? const Color(0xFF11632D) : colors.success;

  return switch (status) {
    'running' => (
        color: colors.running,
        surface: colors.running.withValues(alpha: AppAlpha.light),
        label: strings.statusRunning,
      ),
    'waiting_permission' => (
        color: colors.interactionAskForeground,
        surface: colors.interactionAskSurface,
        label: strings.statusWaiting,
      ),
    'error' => (
        color: errorColor,
        surface: colors.destructive.withValues(alpha: AppAlpha.light),
        label: strings.statusError,
      ),
    'completed_unread' => (
        color: completedUnreadColor,
        surface: colors.success.withValues(alpha: AppAlpha.light),
        label: strings.statusCompleted,
      ),
    'completed' => (
        color: colors.idleTask,
        surface: colors.idleTaskSurface,
        label: strings.statusCompleted,
      ),
    _ => (
        color: colors.idleTask,
        surface: colors.idleTaskSurface,
        label: strings.statusIdle,
      ),
  };
}

Widget threadStatusIcon(String status, Color color, {double size = 11}) {
  return switch (status) {
    'running' => RunningPulseDot(color: color, size: size),
    'waiting_permission' => Icon(Icons.front_hand_outlined, size: size, color: color),
    'error' => Icon(Icons.error_outline, size: size, color: color),
    'completed_unread' || 'completed' =>
      Icon(Icons.check_circle_outline, size: size, color: color),
    _ => Icon(Icons.schedule, size: size, color: color),
  };
}

class ThreadStatusPill extends StatelessWidget {
  const ThreadStatusPill({
    super.key,
    required this.status,
    required this.strings,
  });

  final String status;
  final KiteonStrings strings;

  @override
  Widget build(BuildContext context) {
    final badge = threadStatusBadge(context.colors, strings, status);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: badge.surface,
        borderRadius: BorderRadius.circular(AppRadius.pill),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          threadStatusIcon(status, badge.color, size: 11),
          const SizedBox(width: 4),
          Text(
            badge.label,
            style: TextStyle(
              fontSize: AppType.uiXs,
              fontWeight: FontWeight.w500,
              color: badge.color,
            ),
          ),
        ],
      ),
    );
  }
}

Color connectionDotColor(AppColors colors, KiteonConnectionState state, {required bool isDemo}) {
  if (isDemo) return colors.brandAccent;
  return switch (state) {
    KiteonConnectionState.connected => colors.success,
    KiteonConnectionState.connecting => colors.linkBlue,
    KiteonConnectionState.error => colors.destructive,
    KiteonConnectionState.disconnected => colors.foregroundSubtlest,
  };
}

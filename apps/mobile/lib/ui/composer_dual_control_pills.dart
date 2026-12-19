import 'package:flutter/material.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/l10n.dart';
import '../core/theme.dart';
import 'conversation_composer.dart';

ConfigOption? findPlanConfigOption(SessionConfigSnapshot? config) {
  if (config == null) return null;
  for (final opt in config.configOptions) {
    if (opt.category == 'plan' || opt.id == 'interactionMode') return opt;
  }
  return null;
}

ConfigOption? findPermissionConfigOption(SessionConfigSnapshot? config) {
  if (config == null) return null;
  for (final opt in config.configOptions) {
    if (opt.category == 'permission' || opt.id == 'permission_mode') return opt;
  }
  return null;
}

bool hasDualPlanPermissionControls(SessionConfigSnapshot? config) =>
    findPlanConfigOption(config) != null &&
    findPermissionConfigOption(config) != null;

/// Computes the next option value when toggling the orthogonal `plan` switch,
/// avoiding a hardcoded `'default'` fallback when the backend exposes another
/// non-plan value (e.g. `'normal'` or `'execute'`).
String nextPlanToggleValue(ConfigOption planOpt) {
  if (planOpt.currentValue.toLowerCase() != 'plan') return 'plan';
  for (final opt in planOpt.options) {
    if (opt.value.toLowerCase() != 'plan') return opt.value;
  }
  return 'default';
}

/// Orthogonal Plan toggle pill + Permission mode pill rendered when a backend
/// exposes independent `plan` and `permission` config axes.
class DualPlanPermissionPills extends StatelessWidget {
  const DualPlanPermissionPills({
    super.key,
    required this.planOption,
    required this.permissionOption,
    required this.strings,
    required this.connected,
    this.onTogglePlan,
    this.onPermissionTap,
  });

  final ConfigOption planOption;
  final ConfigOption permissionOption;
  final KiteonStrings strings;
  final bool connected;
  final VoidCallback? onTogglePlan;
  final VoidCallback? onPermissionTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final isPlan = planOption.currentValue.toLowerCase() == 'plan';
    final permVal = permissionOption.currentValue;
    final permLabel = strings.localizeModeName(permVal);
    final isWarning = permVal.toLowerCase() == 'bypasspermissions' ||
        permVal.toLowerCase() == 'yolo' ||
        permVal.toLowerCase() == 'full_access';

    return Opacity(
      opacity: connected ? 1.0 : 0.55,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final isCompact = constraints.maxWidth.isFinite && constraints.maxWidth < 210;
          final planLabel = (isPlan && !isCompact)
              ? strings.dualControlPlanOn
              : strings.dualControlPlanLabel;
          return Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: ToolbarPill(
                  key: const Key('plan_mode_toggle_btn'),
                  icon: isPlan ? Icons.lightbulb : Icons.lightbulb_outline,
                  iconColor: isPlan ? c.interactionAskForeground : c.foregroundSubtle,
                  label: planLabel,
                  labelColor: isPlan ? c.interactionAskForeground : c.foregroundSubtle,
                  outlined: !isPlan,
                  minHeight: 30,
                  onTap: connected ? onTogglePlan : null,
                ),
              ),
              const SizedBox(width: 6),
              Flexible(
                child: ToolbarPill(
                  key: const Key('mode_picker_btn'),
                  icon: isWarning
                      ? Icons.gpp_maybe_outlined
                      : Icons.verified_user_outlined,
                  iconColor: isWarning ? c.warning : c.foreground,
                  label: permLabel,
                  labelColor: isWarning ? c.warning : null,
                  outlined: true,
                  minHeight: 30,
                  onTap: connected ? onPermissionTap : null,
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

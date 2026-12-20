import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:kiteon_client/kiteon_client.dart';

import '../core/config_option_l10n.dart';
import '../core/l10n.dart';
import '../core/theme.dart';
import 'brand_logo.dart';
import 'composer_dual_control_pills.dart';
import 'motion.dart';
import 'session_controls_sheet.dart';

/// Circular 14x14 context-window progress ring tinted by live connection state.
/// Tapping toggles the inline [ComposerContextDetailsCard] above [ComposerInfoRow].
class ContextUsageRing extends StatelessWidget {
  const ContextUsageRing({
    super.key,
    required this.color,
    required this.progress,
  });

  final Color color;
  final double progress;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      key: const Key('context_usage_ring'),
      size: const Size.square(14),
      painter: _ContextUsageRingPainter(color: color, progress: progress),
    );
  }
}

class _ContextUsageRingPainter extends CustomPainter {
  _ContextUsageRingPainter({required this.color, required this.progress});

  final Color color;
  final double progress;

  @override
  void paint(Canvas canvas, Size size) {
    final stroke = size.width * 4 / 24;
    final radius = (size.width - stroke) / 2;
    final center = Offset(size.width / 2, size.height / 2);
    final rect = Rect.fromCircle(center: center, radius: radius);
    final p = progress.clamp(0.0, 1.0);

    final base = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..color = color.withValues(alpha: 0.25);
    canvas.drawCircle(center, radius, base);

    if (p > 0) {
      final arc = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = stroke
        ..strokeCap = StrokeCap.round
        ..color = color.withValues(alpha: 0.78);
      canvas.drawArc(rect, -math.pi / 2, math.pi * 2 * p, false, arc);
    }
  }

  @override
  bool shouldRepaint(_ContextUsageRingPainter old) =>
      old.color != color || old.progress != progress;
}

/// Compact pill used for both the outlined Mode selector in [ComposerInfoRow]
/// and the transparent Model+Reasoning trigger inside [UnifiedComposerBar].
class ToolbarPill extends StatelessWidget {
  const ToolbarPill({
    super.key,
    this.icon,
    this.iconColor,
    required this.label,
    this.brandAsset,
    this.subLabel,
    this.chevron = false,
    this.outlined = false,
    this.plain = false,
    this.labelColor,
    this.minHeight = 32,
    this.onTap,
  });

  final IconData? icon;
  final Color? iconColor;
  final String label;
  final String? brandAsset;
  final String? subLabel;
  final bool chevron;
  final bool outlined;
  final bool plain;
  final Color? labelColor;
  final double minHeight;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final bg = plain ? Colors.transparent : (outlined ? Colors.transparent : c.sidebar);
    final side = outlined ? BorderSide(color: c.borderHover) : BorderSide.none;

    return Material(
      color: bg,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.pill),
        side: side,
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(AppRadius.pill),
        onTap: onTap,
        child: Container(
          constraints: BoxConstraints(minHeight: minHeight),
          padding: EdgeInsets.symmetric(horizontal: plain ? 3 : 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (brandAsset != null) ...[
                BrandLogo(asset: brandAsset!, size: plain ? 14 : 15),
                if (label.isNotEmpty) SizedBox(width: plain ? 4 : 5),
              ],
              if (icon != null) ...[
                Icon(icon, size: 15, color: iconColor ?? c.foreground),
                if (label.isNotEmpty) const SizedBox(width: 4),
              ],
              if (label.isNotEmpty)
                Flexible(
                  flex: 3,
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textScaler: MediaQuery.textScalerOf(context).clamp(maxScaleFactor: 1.35),
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                      color: labelColor ?? c.foreground,
                    ),
                  ),
                ),
              if (subLabel != null && subLabel!.isNotEmpty) ...[
                SizedBox(width: plain ? 3 : 4),
                Flexible(
                  flex: 2,
                  child: Text(
                    subLabel!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textScaler: MediaQuery.textScalerOf(context).clamp(maxScaleFactor: 1.35),
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                      color: c.foregroundSubtle,
                    ),
                  ),
                ),
              ],
              if (chevron) ...[
                SizedBox(width: plain ? 0 : 2),
                Icon(Icons.keyboard_arrow_down, size: 15, color: c.foregroundSubtle),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Compact context-window meter + Mode selector row sitting cleanly right above
/// [UnifiedComposerBar], keeping the conversation header uncluttered.
class ComposerInfoRow extends StatelessWidget {
  const ComposerInfoRow({
    super.key,
    required this.strings,
    required this.connected,
    this.contextUsed,
    this.contextSize,
    this.modeId,
    this.modeLabel,
    this.onModeTap,
    this.planOption,
    this.permissionOption,
    this.onTogglePlan,
  });

  final KiteonStrings strings;
  final bool connected;
  final int? contextUsed;
  final int? contextSize;
  final String? modeId;
  final String? modeLabel;
  final VoidCallback? onModeTap;
  final ConfigOption? planOption;
  final ConfigOption? permissionOption;
  final VoidCallback? onTogglePlan;

  static IconData _iconForMode(String? raw) =>
      switch (raw == null ? null : normalizeModeKey(raw)) {
        'yolo' || 'full_access' || 'bypasspermissions' =>
          Icons.gpp_maybe_outlined,
        'edit' || 'accept_edits' || 'own' || 'guarded' || 'auto' =>
          Icons.verified_user_outlined,
        'plan' || 'architect' => Icons.lightbulb_outline,
        'ask' || 'read_only' || 'readonly' => Icons.chat_bubble_outline,
        _ => Icons.front_hand_outlined,
      };

  static bool _isWarningMode(String? raw) => isDangerousPermissionMode(raw);

  static bool _isAccentMode(String? raw) {
    final lower = raw == null ? null : normalizeModeKey(raw);
    return lower == 'guarded' || lower == 'auto';
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final used = contextUsed ?? 0;
    final size = contextSize ?? 0;
    final hasUsage = size > 0;
    final ratio = hasUsage ? (used / size).clamp(0.0, 1.0) : 0.0;
    final warn = ratio >= 0.85;
    final isDanger = ratio >= 0.95;
    final barColor = isDanger ? c.destructive : (warn ? c.warning : c.linkBlue);

    final effectiveModeLabel = (modeLabel != null && modeLabel!.trim().isNotEmpty)
        ? modeLabel!.trim()
        : (modeId != null && modeId!.trim().isNotEmpty
            ? strings.localizeModeName(modeId!)
            : '');
    final isYolo = _isWarningMode(modeId);
    final isAccented = _isAccentMode(modeId);
    final modeColor = isYolo ? c.warning : (isAccented ? c.brandAccentBright : c.foreground);

    final hasDualControls = planOption != null && permissionOption != null;
    if (!hasUsage && effectiveModeLabel.isEmpty && !hasDualControls) {
      return const SizedBox.shrink();
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 3, 12, 2),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final maxRowWidth = constraints.maxWidth.isFinite
              ? constraints.maxWidth
              : MediaQuery.sizeOf(context).width;
          final modeMaxWidth = math.min(160.0, math.max(76.0, maxRowWidth * 0.44));
          final clampedScaler = MediaQuery.textScalerOf(context).clamp(maxScaleFactor: 1.35);

          return Row(
            children: [
              if (hasUsage) ...[
                Expanded(
                  child: ClipRRect(
                    key: const Key('context_usage_hairline'),
                    borderRadius: BorderRadius.circular(AppRadius.pill),
                    child: LinearProgressIndicator(
                      value: ratio,
                      minHeight: 4,
                      backgroundColor: c.sidebar,
                      valueColor: AlwaysStoppedAnimation<Color>(barColor),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: math.max(60.0, maxRowWidth * 0.30)),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerRight,
                    child: Text(
                      '${formatCompactTokens(used)}/${formatCompactTokens(size)}',
                      maxLines: 1,
                      textScaler: clampedScaler,
                      style: TextStyle(
                        fontSize: AppType.uiXs,
                        fontFamily: 'monospace',
                        color: warn ? c.warning : c.foregroundSubtlest,
                      ),
                    ),
                  ),
                ),
              ] else
                const Spacer(),
              if (hasDualControls) ...[
                if (hasUsage) const SizedBox(width: 8),
                Flexible(
                  flex: 0,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: math.max(120.0, maxRowWidth * 0.62)),
                    child: DualPlanPermissionPills(
                      planOption: planOption!,
                      permissionOption: permissionOption!,
                      strings: strings,
                      connected: connected,
                      onTogglePlan: onTogglePlan,
                      onPermissionTap: onModeTap,
                    ),
                  ),
                ),
              ] else if (effectiveModeLabel.isNotEmpty) ...[
                if (hasUsage) const SizedBox(width: 8),
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: modeMaxWidth),
                  child: Opacity(
                    opacity: connected ? 1.0 : 0.55,
                    child: ToolbarPill(
                      key: const Key('mode_picker_btn'),
                      icon: _iconForMode(modeId),
                      iconColor: modeColor,
                      label: effectiveModeLabel,
                      labelColor: isYolo ? c.warning : null,
                      outlined: true,
                      minHeight: 30,
                      onTap: connected ? onModeTap : null,
                    ),
                  ),
                ),
              ],
            ],
          );
        },
      ),
    );
  }
}

/// Inline context-capacity & active-session details card toggled by tapping
/// [ContextUsageRing] inside the composer bubble.
class ComposerContextDetailsCard extends StatelessWidget {
  const ComposerContextDetailsCard({
    super.key,
    required this.strings,
    required this.config,
    required this.engineId,
    required this.workspaceCwd,
    this.showContextUsage = true,
    this.showModel = true,
  });

  final KiteonStrings strings;
  final SessionConfigSnapshot config;
  final String engineId;
  final String workspaceCwd;
  final bool showContextUsage;
  final bool showModel;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final used = config.contextUsed ?? 0;
    final size = config.contextSize ?? 0;
    final hasUsage = showContextUsage && size > 0;
    final ratio = hasUsage ? (used / size).clamp(0.0, 1.0) : 0.0;
    final pct = (ratio * 100).round();
    final warn = ratio >= 0.85;
    final modelName = showModel
        ? formatShortModelName(config.currentModelId, config.configOptions)
        : '';

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 2),
      child: Container(
        key: const Key('composer_context_details_card'),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: c.card,
          borderRadius: BorderRadius.circular(AppRadius.card),
          border: Border.all(color: c.border),
          boxShadow: context.shadows.xs,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (hasUsage) ...[
              Row(
                children: [
                  Expanded(
                    child: Text(
                      strings.contextCapacityTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: AppType.uiSm, fontWeight: FontWeight.w600),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Flexible(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerRight,
                      child: Text(
                        '${formatCompactTokens(used)} / ${formatCompactTokens(size)} ($pct%)',
                        maxLines: 1,
                        style: TextStyle(
                          fontSize: AppType.uiSm,
                          fontFamily: 'monospace',
                          fontWeight: FontWeight.w600,
                          color: ratio >= 0.95
                              ? c.destructive
                              : (warn ? c.warning : c.foreground),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              ClipRRect(
                borderRadius: BorderRadius.circular(3),
                child: LinearProgressIndicator(
                  value: ratio,
                  minHeight: 5,
                  backgroundColor: c.sidebar,
                  valueColor: AlwaysStoppedAnimation<Color>(
                    ratio >= 0.95 ? c.destructive : (warn ? c.warning : c.linkBlue),
                  ),
                ),
              ),
              const SizedBox(height: 8),
            ],
            Wrap(
              spacing: 12,
              runSpacing: 4,
              children: [
                Text(
                  '${strings.engineLabel}: $engineId',
                  style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle),
                ),
                if (modelName.isNotEmpty)
                  Text(
                    '${strings.modelLabel}: $modelName',
                    style: TextStyle(fontSize: AppType.uiXs, color: c.foregroundSubtle),
                  ),
              ],
            ),
            if (workspaceCwd.trim().isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                workspaceCwd,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: AppType.uiXs,
                  fontFamily: 'monospace',
                  color: c.foregroundSubtlest,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Grid tile used inside the `+` Add bottom sheet.
class AddActionTile extends StatelessWidget {
  const AddActionTile({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(14),
      child: SizedBox(
        width: 84,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 50,
              height: 50,
              decoration: BoxDecoration(
                color: c.interactionAskSurface,
                borderRadius: BorderRadius.circular(AppRadius.card),
              ),
              child: Icon(icon, color: c.interactionAskForeground, size: 23),
            ),
            const SizedBox(height: 6),
            Text(
              label,
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: AppType.uiSm),
            ),
          ],
        ),
      ),
    );
  }
}

/// Unified floating rounded-bubble composer wrapping pending attachments,
/// borderless multiline input, `+` action menu trigger, connection/context
/// progress ring, transparent model+reasoning selector, and smart circular
/// send/stop/queue buttons inside one cohesive physical card.
class UnifiedComposerBar extends StatelessWidget {
  const UnifiedComposerBar({
    super.key,
    required this.controller,
    required this.focusNode,
    required this.strings,
    required this.connected,
    required this.running,
    required this.sending,
    required this.hasAttachments,
    required this.canQueue,
    required this.statusColor,
    required this.onSend,
    required this.onQueue,
    required this.onStop,
    required this.onAddTap,
    this.canSteer = false,
    this.onSteer,
    this.statusProgress,
    this.onStatusTap,
    this.modelLabel = '',
    this.thoughtSubLabel,
    this.modelBrandAsset,
    this.onModelTap,
    this.attachmentsBar,
    this.maxHeight,
    this.maxContentWidth,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final KiteonStrings strings;
  final bool connected;
  final bool running;
  final bool sending;
  final bool hasAttachments;
  final bool canQueue;
  final Color statusColor;
  final double? statusProgress;
  final VoidCallback? onStatusTap;
  final String modelLabel;
  final String? thoughtSubLabel;
  final String? modelBrandAsset;
  final VoidCallback? onModelTap;
  final Widget? attachmentsBar;
  final VoidCallback onSend;
  final VoidCallback onQueue;
  final VoidCallback onStop;
  final VoidCallback? onAddTap;
  final bool canSteer;
  final VoidCallback? onSteer;
  final double? maxHeight;
  final double? maxContentWidth;

  void _triggerKeyboardSubmit() {
    if (sending) return;
    final hasContent = controller.text.trim().isNotEmpty || hasAttachments;
    if (!hasContent) return;
    if (!connected && canQueue) {
      unawaited(HapticFeedback.mediumImpact().catchError((Object _) {}));
      onQueue();
      return;
    }
    if (connected && running && canQueue) {
      unawaited(HapticFeedback.mediumImpact().catchError((Object _) {}));
      onQueue();
      return;
    }
    if (connected && !running) {
      unawaited(HapticFeedback.mediumImpact().catchError((Object _) {}));
      onSend();
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final outerBg = isDark ? c.background : c.header;

    final innerColumn = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (attachmentsBar != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 0),
            child: attachmentsBar,
          ),
        CallbackShortcuts(
          bindings: <ShortcutActivator, VoidCallback>{
            const SingleActivator(LogicalKeyboardKey.enter, control: true):
                _triggerKeyboardSubmit,
            const SingleActivator(LogicalKeyboardKey.enter, meta: true):
                _triggerKeyboardSubmit,
          },
          child: TextField(
            key: const Key('prompt_input_field'),
            controller: controller,
            focusNode: focusNode,
            keyboardType: TextInputType.multiline,
            textInputAction: TextInputAction.newline,
            minLines: 1,
            maxLines: 5,
            style: const TextStyle(fontSize: AppType.mobileInputSafe),
            decoration: InputDecoration(
              filled: false,
              isCollapsed: true,
              border: InputBorder.none,
              enabledBorder: InputBorder.none,
              focusedBorder: InputBorder.none,
              hintText: running
                  ? strings.promptHintRunning
                  : (sending ? strings.promptHintSending : strings.promptHint),
              hintStyle: TextStyle(color: c.foregroundSubtlest),
              contentPadding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(6, 2, 8, 5),
          child: LayoutBuilder(
            builder: (context, rowConstraints) {
              return ValueListenableBuilder<TextEditingValue>(
                valueListenable: controller,
                builder: (context, val, _) {
                  final hasContent =
                      val.text.trim().isNotEmpty || hasAttachments;
                  final compactTripleActions = connected &&
                      running &&
                      hasContent &&
                      canSteer &&
                      onSteer != null &&
                      canQueue &&
                      rowConstraints.maxWidth < 360;
                  final addBtnSize = compactTripleActions ? 32.0 : 36.0;
                  final statusBtnSize = compactTripleActions ? 28.0 : 36.0;
                  final runActionSize = compactTripleActions ? 30.0 : 34.0;
                  final runActionGap = compactTripleActions ? 3.0 : 4.0;
                  final runActionIconSize = compactTripleActions ? 16.0 : 17.0;

                  Widget trailingButtons() {
                    // Offline with queue enabled and draft content present
                    if (!connected && canQueue && hasContent) {
                      return SizedBox(
                        width: 36,
                        height: 36,
                        child: PressScale(
                          child: IconButton.filled(
                            key: const Key('queue_prompt_btn'),
                            padding: EdgeInsets.zero,
                            tooltip: strings.queuePrompt,
                            style: IconButton.styleFrom(
                              backgroundColor:
                                  hasContent ? c.brand : c.secondary,
                              foregroundColor: hasContent
                                  ? c.onBrand
                                  : c.foregroundSubtlest,
                              shape: const CircleBorder(),
                            ),
                            onPressed: sending
                                ? null
                                : () {
                                    if (controller.text.trim().isEmpty &&
                                        !hasAttachments) {
                                      return;
                                    }
                                    unawaited(HapticFeedback.mediumImpact()
                                        .catchError((Object _) {}));
                                    onQueue();
                                  },
                            icon: const Icon(Icons.schedule_send_outlined,
                                size: 18),
                          ),
                        ),
                      );
                    }

                    // Connected & running with no draft -> single circular Stop button
                    if (connected && running && !hasContent) {
                      return SizedBox(
                        width: 36,
                        height: 36,
                        child: PressScale(
                          child: IconButton.filled(
                            key: const Key('cancel_turn_btn'),
                            padding: EdgeInsets.zero,
                            tooltip: strings.stopTurn,
                            style: IconButton.styleFrom(
                              backgroundColor:
                                  isDark ? c.background : c.destructive,
                              foregroundColor: isDark ? c.brand : Colors.white,
                              side: isDark
                                  ? BorderSide(color: c.borderHover)
                                  : null,
                              shape: const CircleBorder(),
                            ),
                            onPressed: onStop,
                            icon: const Icon(Icons.stop, size: 18),
                          ),
                        ),
                      );
                    }

                    // Connected & running with draft typed -> outlined Stop + optional Steer + Queue send
                    if (connected && running && hasContent) {
                      return Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          SizedBox(
                            width: runActionSize,
                            height: runActionSize,
                            child: IconButton.outlined(
                              key: const Key('cancel_turn_btn'),
                              padding: EdgeInsets.zero,
                              visualDensity: VisualDensity.compact,
                              tooltip: strings.stopTurn,
                              style: IconButton.styleFrom(
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                minimumSize: Size.zero,
                                foregroundColor: c.destructive,
                                side: BorderSide(
                                    color:
                                        c.destructive.withValues(alpha: 0.55)),
                                shape: const CircleBorder(),
                              ),
                              onPressed: onStop,
                              icon: Icon(Icons.stop, size: runActionIconSize),
                            ),
                          ),
                          if (canSteer && onSteer != null) ...[
                            SizedBox(width: runActionGap),
                            SizedBox(
                              width: runActionSize,
                              height: runActionSize,
                              child: PressScale(
                                child: IconButton.outlined(
                                  key: const Key('steer_prompt_btn'),
                                  padding: EdgeInsets.zero,
                                  visualDensity: VisualDensity.compact,
                                  tooltip: strings.steerPromptTooltip,
                                  style: IconButton.styleFrom(
                                    tapTargetSize:
                                        MaterialTapTargetSize.shrinkWrap,
                                    minimumSize: Size.zero,
                                    foregroundColor: c.brandAccent,
                                    side: BorderSide(
                                      color:
                                          c.brandAccent.withValues(alpha: 0.65),
                                    ),
                                    shape: const CircleBorder(),
                                  ),
                                  onPressed: sending
                                      ? null
                                      : () {
                                          unawaited(HapticFeedback.lightImpact()
                                              .catchError((Object _) {}));
                                          onSteer!();
                                        },
                                  icon: Icon(Icons.shortcut_rounded,
                                      size: runActionIconSize),
                                ),
                              ),
                            ),
                          ],
                          if (canQueue) ...[
                            SizedBox(width: runActionGap),
                            SizedBox(
                              width: runActionSize,
                              height: runActionSize,
                              child: PressScale(
                                child: IconButton.filled(
                                  key: const Key('queue_prompt_btn'),
                                  padding: EdgeInsets.zero,
                                  tooltip: strings.queuePrompt,
                                  style: IconButton.styleFrom(
                                    tapTargetSize:
                                        MaterialTapTargetSize.shrinkWrap,
                                    minimumSize: Size.zero,
                                    backgroundColor: c.brand,
                                    foregroundColor: c.onBrand,
                                    shape: const CircleBorder(),
                                  ),
                                  onPressed: sending
                                      ? null
                                      : () {
                                          unawaited(
                                              HapticFeedback.mediumImpact()
                                                  .catchError((Object _) {}));
                                          onQueue();
                                        },
                                  icon: Icon(Icons.schedule_send_outlined,
                                      size: runActionIconSize),
                                ),
                              ),
                            ),
                          ],
                        ],
                      );
                    }

                    // Idle (or offline without queue) -> circular monochrome Send button
                    return SizedBox(
                      width: 36,
                      height: 36,
                      child: PressScale(
                        child: IconButton.filled(
                          key: const Key('send_prompt_btn'),
                          padding: EdgeInsets.zero,
                          tooltip: strings.send,
                          style: IconButton.styleFrom(
                            backgroundColor:
                                hasContent || sending ? c.brand : c.secondary,
                            foregroundColor: hasContent || sending
                                ? c.onBrand
                                : c.foregroundSubtlest,
                            disabledBackgroundColor: c.secondary,
                            disabledForegroundColor: c.foregroundSubtlest,
                            shape: const CircleBorder(),
                          ),
                          onPressed: (sending || !connected)
                              ? null
                              : () {
                                  if (controller.text.trim().isEmpty &&
                                      !hasAttachments) {
                                    return;
                                  }
                                  unawaited(HapticFeedback.mediumImpact()
                                      .catchError((Object _) {}));
                                  onSend();
                                },
                          icon: sending
                              ? SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: c.onBrand,
                                  ),
                                )
                              : const Icon(Icons.arrow_upward, size: 20),
                        ),
                      ),
                    );
                  }

                  return Row(
                    children: [
                      if (onAddTap != null)
                        SizedBox(
                          width: addBtnSize,
                          height: addBtnSize,
                          child: IconButton(
                            key: const Key('composer_add_btn'),
                            padding: EdgeInsets.zero,
                            visualDensity: VisualDensity.compact,
                            tooltip: strings.addTriggerTooltip,
                            onPressed: sending ? null : onAddTap,
                            icon: Icon(Icons.add, size: 20, color: c.foreground),
                          ),
                        ),
                      Expanded(
                        child: Align(
                          alignment: Alignment.centerRight,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              SizedBox(
                                width: statusBtnSize,
                                height: statusBtnSize,
                                child: IconButton(
                                  key: const Key('composer_status_ring'),
                                  padding: EdgeInsets.zero,
                                  visualDensity: VisualDensity.compact,
                                  tooltip: strings.statusRingTooltip(
                                    statusProgress == null
                                        ? null
                                        : (statusProgress! * 100).round(),
                                  ),
                                  onPressed: onStatusTap,
                                  icon: ContextUsageRing(
                                    color: statusColor,
                                    progress: statusProgress ?? 0.0,
                                  ),
                                ),
                              ),
                              if (modelLabel.isNotEmpty)
                                Flexible(
                                  child: Opacity(
                                    opacity: connected ? 1.0 : 0.55,
                                    child: ToolbarPill(
                                      key: const Key('composer_model_chip'),
                                      label: modelLabel,
                                      subLabel: thoughtSubLabel,
                                      brandAsset: modelBrandAsset,
                                      chevron: true,
                                      plain: true,
                                      minHeight: 28,
                                      onTap: connected ? onModelTap : null,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                      SizedBox(width: compactTripleActions ? 2 : 4),
                      trailingButtons(),
                    ],
                  );
                },
              );
            },
          ),
        ),
      ],
    );

    final bubble = Container(
      key: const Key('composer_bubble'),
      decoration: BoxDecoration(
        color: c.inputSurface,
        borderRadius: BorderRadius.circular(AppRadius.card),
        border: Border.all(color: c.border),
        boxShadow: context.shadows.xs,
      ),
      child: maxHeight != null
          ? ConstrainedBox(
              constraints: BoxConstraints(maxHeight: math.max(0.0, maxHeight!)),
              child: SingleChildScrollView(child: innerColumn),
            )
          : innerColumn,
    );

    final centeredBubble = maxContentWidth != null
        ? Center(
            heightFactor: 1.0,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: maxContentWidth!),
              child: bubble,
            ),
          )
        : bubble;

    return ColoredBox(
      color: outerBg,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
          child: centeredBubble,
        ),
      ),
    );
  }
}

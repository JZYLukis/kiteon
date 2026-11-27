import 'package:flutter/material.dart';

import '../core/theme.dart';

/// Meaningful state-only motion primitives.
///
/// Motion is reserved strictly for active state transitions and waiting
/// feedback, never decorative chrome. Every widget respects
/// `MediaQuery.disableAnimationsOf(context)` and degrades cleanly to a static
/// representation when reduced motion is enabled.

/// Subtle rotating sync icon reserved for actively running rows.
/// Non-running items render static icons with zero animation controller cost.
class RunningPulseDot extends StatefulWidget {
  const RunningPulseDot({super.key, required this.color, this.size = 11});

  final Color color;
  final double size;

  @override
  State<RunningPulseDot> createState() => _RunningPulseDotState();
}

class _RunningPulseDotState extends State<RunningPulseDot> with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1600),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final disabled = MediaQuery.disableAnimationsOf(context);
    if (disabled && _controller.isAnimating) {
      _controller.stop();
    } else if (!disabled && !_controller.isAnimating) {
      _controller.repeat();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.disableAnimationsOf(context)) {
      return Icon(Icons.sync, size: widget.size, color: widget.color);
    }
    return RotationTransition(
      turns: _controller,
      child: Icon(Icons.sync, size: widget.size, color: widget.color),
    );
  }
}

/// Soft sweeping highlight for streaming reasoning/tool labels.
///
/// When [minLines] is set, reserves a constant height using
/// `MediaQuery.textScalerOf(context).scale(fontSize) * lineHeight * minLines`
/// so nonlinear OS font scalers do not clip lines or cause vertical layout jitter.
class ShimmerText extends StatefulWidget {
  const ShimmerText({
    super.key,
    required this.text,
    required this.style,
    this.maxLines,
    this.minLines,
  });

  final String text;
  final TextStyle style;
  final int? maxLines;
  final int? minLines;

  @override
  State<ShimmerText> createState() => _ShimmerTextState();
}

class _ShimmerTextState extends State<ShimmerText> with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 4),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final disabled = MediaQuery.disableAnimationsOf(context);
    if (disabled && _controller.isAnimating) {
      _controller.stop();
    } else if (!disabled && !_controller.isAnimating) {
      _controller.repeat();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  TextStyle _resolvedStyle() =>
      widget.minLines == null ? widget.style : widget.style.copyWith(height: widget.style.height ?? 1.45);

  Widget _withFixedLines(BuildContext context, Widget child) {
    final min = widget.minLines;
    if (min == null) return child;
    final size = widget.style.fontSize ?? DefaultTextStyle.of(context).style.fontSize ?? 14;
    final lineHeight = widget.style.height ?? 1.45;
    final scaled = MediaQuery.textScalerOf(context).scale(size) * lineHeight;
    return SizedBox(
      height: scaled * min,
      child: Align(alignment: Alignment.centerLeft, child: child),
    );
  }

  @override
  Widget build(BuildContext context) {
    final fg = widget.style.color ?? context.colors.foreground;
    final label = Text(
      widget.text,
      style: _resolvedStyle(),
      maxLines: widget.maxLines,
      overflow: widget.maxLines != null ? TextOverflow.ellipsis : null,
    );
    if (MediaQuery.disableAnimationsOf(context)) {
      return _withFixedLines(context, label);
    }
    return _withFixedLines(
      context,
      AnimatedBuilder(
        animation: _controller,
        builder: (context, child) {
          final t = _controller.value;
          final s = Curves.easeInOut.transform((t / 0.5).clamp(0.0, 1.0));
          return ShaderMask(
            blendMode: BlendMode.srcIn,
            shaderCallback: (bounds) {
              if (bounds.isEmpty || bounds.width <= 0 || bounds.height <= 0) {
                return LinearGradient(colors: [fg, fg]).createShader(const Rect.fromLTWH(0, 0, 1, 1));
              }
              final w = bounds.width;
              final left = w - s * 4 * w;
              return LinearGradient(
                colors: [
                  fg,
                  fg,
                  fg.withValues(alpha: 0.22),
                  fg,
                  fg,
                ],
                stops: const [0, 0.36, 0.5, 0.60, 1],
              ).createShader(Rect.fromLTWH(left, 0, 3 * w, bounds.height));
            },
            child: child,
          );
        },
        child: label,
      ),
    );
  }
}

/// Companion static fixed-height text box matching [ShimmerText]'s exact height
/// calculation so transitioning from streaming to completed never jumps.
class FixedLinesText extends StatelessWidget {
  const FixedLinesText({
    super.key,
    required this.text,
    required this.lines,
    required this.style,
    this.maxLines,
  });

  final String text;
  final int lines;
  final TextStyle style;
  final int? maxLines;

  @override
  Widget build(BuildContext context) {
    final size = style.fontSize ?? DefaultTextStyle.of(context).style.fontSize ?? 14;
    final lineHeight = style.height ?? 1.45;
    final scaled = MediaQuery.textScalerOf(context).scale(size) * lineHeight;
    return SizedBox(
      height: scaled * lines,
      child: Align(
        alignment: Alignment.centerLeft,
        child: Text(
          text,
          style: style.copyWith(height: lineHeight),
          maxLines: maxLines,
          overflow: maxLines != null ? TextOverflow.ellipsis : null,
        ),
      ),
    );
  }
}

/// One-shot subtle entrance transition for newly appended timeline items.
class EntryFadeSlide extends StatelessWidget {
  const EntryFadeSlide({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.disableAnimationsOf(context)) return child;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 1, end: 0),
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeOut,
      builder: (context, v, child) => Opacity(
        opacity: 1 - v,
        child: Transform.translate(offset: Offset(0, v * 8), child: child),
      ),
      child: child,
    );
  }
}

/// Tactile press scale without swallowing underlying tap gestures.
class PressScale extends StatefulWidget {
  const PressScale({super.key, required this.child});

  final Widget child;

  @override
  State<PressScale> createState() => _PressScaleState();
}

class _PressScaleState extends State<PressScale> {
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.disableAnimationsOf(context)) return widget.child;
    return Listener(
      onPointerDown: (_) => setState(() => _down = true),
      onPointerUp: (_) => setState(() => _down = false),
      onPointerCancel: (_) => setState(() => _down = false),
      child: AnimatedScale(
        scale: _down ? 0.92 : 1.0,
        duration: const Duration(milliseconds: 150),
        curve: Curves.easeOut,
        child: widget.child,
      ),
    );
  }
}

/// Upward slide-in transition for permission banners anchored above the composer.
class SlideIn extends StatelessWidget {
  const SlideIn({super.key, required this.child, this.from = const Offset(0, 0.15)});

  final Widget child;
  final Offset from;

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.disableAnimationsOf(context)) return child;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 1, end: 0),
      duration: const Duration(milliseconds: 250),
      curve: Curves.easeOutCubic,
      builder: (context, v, child) => Opacity(
        opacity: 1 - v,
        child: FractionalTranslation(translation: from * v, child: child),
      ),
      child: child,
    );
  }
}

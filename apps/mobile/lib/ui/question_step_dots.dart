import 'package:flutter/material.dart';

import '../core/theme.dart';

/// Clickable step-dot bar for multi-question structured prompts.
/// Shows answered checkmarks, active highlight, and unanswered hollow dots.
class QuestionStepDots extends StatelessWidget {
  const QuestionStepDots({
    super.key,
    required this.totalSteps,
    required this.currentStep,
    required this.isStepAnswered,
    required this.onSelectStep,
    this.isZh = false,
  });

  final int totalSteps;
  final int currentStep;
  final bool Function(int index) isStepAnswered;
  final ValueChanged<int> onSelectStep;
  final bool isZh;

  @override
  Widget build(BuildContext context) {
    if (totalSteps <= 1) return const SizedBox.shrink();
    final c = context.colors;
    final accent = c.interactionAskForeground;

    return Wrap(
      spacing: 2,
      runSpacing: 2,
      children: [
        for (var i = 0; i < totalSteps; i++)
          _StepDotButton(
            index: i,
            active: i == currentStep,
            answered: isStepAnswered(i),
            accent: accent,
            borderColor: c.border,
            surfaceColor: c.interactionAskSurface,
            isZh: isZh,
            onTap: () => onSelectStep(i),
          ),
      ],
    );
  }
}

class _StepDotButton extends StatelessWidget {
  const _StepDotButton({
    required this.index,
    required this.active,
    required this.answered,
    required this.accent,
    required this.borderColor,
    required this.surfaceColor,
    required this.isZh,
    required this.onTap,
  });

  final int index;
  final bool active;
  final bool answered;
  final Color accent;
  final Color borderColor;
  final Color surfaceColor;
  final bool isZh;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final bg = active
        ? accent
        : answered
            ? surfaceColor
            : Colors.transparent;
    final fg = active
        ? (ThemeData.estimateBrightnessForColor(accent) == Brightness.dark
            ? Colors.white
            : Colors.black)
        : accent;

    return Semantics(
      button: true,
      selected: active,
      label: isZh ? '第 ${index + 1} 步' : 'Step ${index + 1}',
      child: InkWell(
        key: Key('question_step_dot_$index'),
        borderRadius: BorderRadius.circular(AppRadius.pill),
        onTap: onTap,
        child: SizedBox(
          width: 32,
          height: 32,
          child: Center(
            child: Container(
              width: 22,
              height: 22,
              decoration: BoxDecoration(
                color: bg,
                shape: BoxShape.circle,
                border: Border.all(
                  color: (active || answered) ? accent : borderColor,
                  width: active ? 1.5 : 1.0,
                ),
              ),
              child: Center(
                child: answered && !active
                    ? Icon(Icons.check, size: 13, color: accent)
                    : Text(
                        '${index + 1}',
                        style: TextStyle(
                          fontSize: AppType.uiXs,
                          fontWeight: FontWeight.w700,
                          color: active ? fg : accent,
                          height: 1.0,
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

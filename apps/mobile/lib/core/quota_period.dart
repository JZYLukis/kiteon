/// Coarse length class of one subscription quota window.
enum QuotaPeriod { short, weekly, monthly, other }

/// Classifies a quota window so bars of different lengths stay visually distinct.
///
/// Prefers the upstream-reported [durationSeconds] (forwarded when the daemon
/// knows it), then well-known window [id] tokens, then localized [label] hints,
/// so older daemons and unknown sources still classify common 5h / weekly /
/// monthly windows.
QuotaPeriod classifyQuotaWindow({
  required String id,
  required String label,
  int? durationSeconds,
}) {
  const hour = 3600;
  const day = 86400;
  final duration = durationSeconds;
  if (duration != null && duration > 0) {
    if (duration <= 6 * hour) return QuotaPeriod.short;
    if (duration <= 8 * day) return QuotaPeriod.weekly;
    if (duration <= 35 * day) return QuotaPeriod.monthly;
    return QuotaPeriod.other;
  }

  final normalizedId = id.toLowerCase();
  if (_containsAny(normalizedId, const ['5h', 'five-hour', 'five_hour', 'rolling', 'hourly'])) {
    return QuotaPeriod.short;
  }
  if (_containsAny(normalizedId, const ['week', 'seven-day', 'seven_day', '7d', '7-day'])) {
    return QuotaPeriod.weekly;
  }
  if (_containsAny(normalizedId, const ['month', '30d', '30-day'])) return QuotaPeriod.monthly;

  final normalizedLabel = label.toLowerCase();
  if (RegExp(r'5\s*h|小时窗口|小时滚动|hour').hasMatch(normalizedLabel)) return QuotaPeriod.short;
  if (RegExp(r'周|7\s*天|7\s*d|week').hasMatch(normalizedLabel)) return QuotaPeriod.weekly;
  if (RegExp(r'月|month').hasMatch(normalizedLabel)) return QuotaPeriod.monthly;
  return QuotaPeriod.other;
}

bool _containsAny(String value, List<String> tokens) =>
    tokens.any(value.contains);

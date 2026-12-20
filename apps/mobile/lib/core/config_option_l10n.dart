import 'package:kiteon_client/kiteon_client.dart';

import 'l10n.dart';

final RegExp _permissionSuffixRe = RegExp(r'^Permission\s*\(([^)]+)\)\s*$');

/// Normalizes vendor mode/permission keys (`full-access` -> `full_access`).
String normalizeModeKey(String raw) =>
    raw.trim().toLowerCase().replaceAll('-', '_');

/// Whether a permission/mode value reduces confirmation prompts and warrants
/// an amber warning icon and tint in composer pills and sheets.
bool isDangerousPermissionMode(String? raw) {
  if (raw == null || raw.isEmpty) return false;
  final key = normalizeModeKey(raw);
  return key == 'yolo' || key == 'full_access' || key == 'bypasspermissions';
}

/// Localizes config option section titles (`Interaction Mode`,
/// `Permission (<reported>)`, `Fast Mode`, `Effort`) using neutral keys.
String localizeConfigOptionName(ConfigOption opt, KiteonStrings s) {
  final idKey = normalizeModeKey(opt.id);
  final catKey = normalizeModeKey(opt.category ?? '');
  final rawName = opt.name.trim();

  if (idKey == 'interactionmode' ||
      idKey == 'interaction_mode' ||
      (catKey == 'plan' && idKey.contains('mode'))) {
    return s.isZh ? '交互模式' : 'Interaction Mode';
  }
  if (idKey == 'permission_mode' ||
      idKey == 'permission' ||
      catKey == 'permission') {
    final suffixMatch = _permissionSuffixRe.firstMatch(rawName);
    if (suffixMatch != null) {
      final reported = suffixMatch.group(1)!.trim();
      final localized = s.localizeModeName(reported, reported);
      return s.isZh ? '权限模式 ($localized)' : 'Permission ($localized)';
    }
    return s.isZh ? '权限模式' : 'Permission';
  }
  if (idKey == 'fast_mode' || idKey == 'fastmode') {
    return s.isZh ? '快速模式' : 'Fast Mode';
  }
  if (idKey == 'effort' ||
      idKey == 'thought_level' ||
      catKey == 'thought_level') {
    return s.isZh ? '推理深度' : 'Reasoning Effort';
  }
  return rawName;
}

/// Localizes individual config option choice labels safely with fallback to
/// the host-provided label for unknown future values.
String localizeConfigOptionValue(
  ConfigOption opt,
  ConfigOptionValue val,
  KiteonStrings s,
) {
  final idKey = normalizeModeKey(opt.id);
  final catKey = normalizeModeKey(opt.category ?? '');
  final valKey = normalizeModeKey(val.value);

  if (catKey == 'thought_level' ||
      idKey == 'effort' ||
      idKey == 'thought_level') {
    return s.localizeThoughtLevel(val.value, val.name);
  }
  if (valKey == 'default') return s.isZh ? '默认' : 'Default';
  if (valKey == 'plan') return s.isZh ? '计划模式' : 'Plan';
  if (valKey == 'on') return s.isZh ? '开启' : 'On';
  if (valKey == 'off') return s.isZh ? '关闭' : 'Off';

  if (idKey == 'permission_mode' ||
      idKey == 'permission' ||
      catKey == 'permission' ||
      catKey == 'mode' ||
      idKey == 'interactionmode' ||
      idKey == 'interaction_mode') {
    return s.localizeModeName(val.value, val.name);
  }
  return val.name;
}

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/app_lock.dart';
import '../core/l10n.dart';
import '../core/theme.dart';
import '../state/ui_prefs.dart';
import 'kiteon_logo.dart';

const String _kAppVersion = String.fromEnvironment('KITEON_APP_VERSION',
    defaultValue: '1.0.2+2026120501');
const String _kBuildSha = String.fromEnvironment('KITEON_BUILD_SHA');

/// Monochrome grouped Settings page covering appearance, language, syntax
/// highlighting, queue/notification preferences, optional PIN lock, and
/// open-source third-party license notices.
class SettingsPage extends StatelessWidget {
  const SettingsPage({
    super.key,
    required this.prefs,
    required this.appLock,
    this.onOpenUsage,
  });

  final UiPrefsController prefs;
  final AppLockController appLock;
  final VoidCallback? onOpenUsage;

  String _appearanceSummary(KiteonStrings s) {
    final theme = switch (prefs.themeMode) {
      ThemeMode.light => s.themeLight,
      ThemeMode.dark => s.themeDark,
      ThemeMode.system => s.themeSystem,
    };
    final lang = prefs.locale.languageCode == 'zh' ? '中文' : 'EN';
    return '$theme · $lang';
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;

    return ListenableBuilder(
      listenable: Listenable.merge([prefs, appLock]),
      builder: (context, _) {
        final s = KiteonStrings.of(prefs.locale);
        return Scaffold(
          appBar: AppBar(
            title: Text(s.settingsTitle),
            bottom: const PreferredSize(
                preferredSize: Size.fromHeight(1), child: Divider(height: 1)),
          ),
          body: Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: ListView(
                padding: const EdgeInsets.all(14),
                children: [
                  if (onOpenUsage != null) ...[
                    Card(
                      child: ListTile(
                        key: const Key('settings_usage_entry_tile'),
                        leading: Icon(Icons.data_usage_outlined,
                            size: 20, color: c.brandAccentBright),
                        title: Text(
                          s.usageSettingsEntryTitle,
                          style: const TextStyle(
                              fontSize: AppType.uiCaption,
                              fontWeight: FontWeight.w600),
                        ),
                        subtitle: Text(
                          s.usageSettingsEntrySubtitle,
                          style: TextStyle(
                              fontSize: AppType.uiXs,
                              color: c.foregroundSubtle),
                        ),
                        trailing: Icon(Icons.chevron_right,
                            size: 18, color: c.foregroundSubtlest),
                        onTap: onOpenUsage,
                      ),
                    ),
                    const SizedBox(height: 14),
                  ],
                  Row(
                    children: [
                      Expanded(
                          child: _SectionTitle(s.settingsSectionAppearance)),
                      Padding(
                        padding: const EdgeInsets.only(right: 4, bottom: 6),
                        child: Text(
                          _appearanceSummary(s),
                          style: TextStyle(
                              fontSize: AppType.uiXs,
                              color: c.foregroundSubtlest),
                        ),
                      ),
                    ],
                  ),
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(s.themeModeLabel,
                              style: const TextStyle(
                                  fontWeight: FontWeight.w600,
                                  fontSize: AppType.uiCaption)),
                          const SizedBox(height: 8),
                          SegmentedButton<ThemeMode>(
                            key: const Key('settings_theme_segment'),
                            showSelectedIcon: false,
                            segments: [
                              ButtonSegment(
                                  value: ThemeMode.system,
                                  label: Text(s.themeSystem)),
                              ButtonSegment(
                                  value: ThemeMode.light,
                                  label: Text(s.themeLight)),
                              ButtonSegment(
                                  value: ThemeMode.dark,
                                  label: Text(s.themeDark)),
                            ],
                            selected: {prefs.themeMode},
                            onSelectionChanged: (sel) {
                              if (sel.isNotEmpty) prefs.setThemeMode(sel.first);
                            },
                          ),
                          const Divider(height: 22),
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  s.languageLabel,
                                  style: const TextStyle(
                                      fontWeight: FontWeight.w600,
                                      fontSize: AppType.uiCaption),
                                ),
                              ),
                              SegmentedButton<String>(
                                key: const Key('settings_locale_segment'),
                                showSelectedIcon: false,
                                segments: const [
                                  ButtonSegment(value: 'en', label: Text('EN')),
                                  ButtonSegment(value: 'zh', label: Text('中文')),
                                ],
                                selected: {
                                  prefs.locale.languageCode == 'zh'
                                      ? 'zh'
                                      : 'en'
                                },
                                onSelectionChanged: (sel) {
                                  if (sel.isEmpty) return;
                                  prefs.setLocale(
                                    sel.first == 'zh'
                                        ? const Locale('zh', 'CN')
                                        : const Locale('en'),
                                  );
                                },
                              ),
                            ],
                          ),
                          const Divider(height: 20),
                          SwitchListTile.adaptive(
                            key: const Key('settings_code_highlight_switch'),
                            contentPadding: EdgeInsets.zero,
                            title: Text(s.codeHighlightLabel,
                                style: const TextStyle(
                                    fontSize: AppType.uiCaption,
                                    fontWeight: FontWeight.w600)),
                            subtitle: Text(s.codeHighlightSubtitle,
                                style: TextStyle(
                                    fontSize: AppType.uiXs,
                                    color: c.foregroundSubtle)),
                            value: prefs.codeHighlightEnabled,
                            onChanged: prefs.setCodeHighlightEnabled,
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 14),
                  _SectionTitle(s.settingsSectionConversation),
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 4),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          SwitchListTile.adaptive(
                            key: const Key('settings_follow_streaming_switch'),
                            contentPadding: EdgeInsets.zero,
                            title: Text(s.followStreamingSettingLabel,
                                style: const TextStyle(
                                    fontSize: AppType.uiCaption,
                                    fontWeight: FontWeight.w600)),
                            subtitle: Text(s.followStreamingSettingSubtitle,
                                style: TextStyle(
                                    fontSize: AppType.uiXs,
                                    color: c.foregroundSubtle)),
                            value: prefs.followStreamingOutput,
                            onChanged: prefs.setFollowStreamingOutput,
                          ),
                          const Divider(height: 1),
                          Padding(
                            padding: const EdgeInsets.only(top: 12),
                            child: Text(s.toolDetailsSettingLabel,
                                style: const TextStyle(
                                    fontSize: AppType.uiCaption,
                                    fontWeight: FontWeight.w600)),
                          ),
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Text(s.toolDetailsSettingSubtitle,
                                style: TextStyle(
                                    fontSize: AppType.uiXs,
                                    color: c.foregroundSubtle)),
                          ),
                          DropdownButton<ToolDetailsDisplayMode>(
                            key: const Key('settings_tool_details_dropdown'),
                            value: prefs.toolDetailsDisplayMode,
                            isExpanded: true,
                            underline: const SizedBox.shrink(),
                            items: [
                              DropdownMenuItem(
                                  value: ToolDetailsDisplayMode.smart,
                                  child: Text(s.toolDetailsSmart)),
                              DropdownMenuItem(
                                  value: ToolDetailsDisplayMode.collapsed,
                                  child: Text(s.toolDetailsCollapsed)),
                              DropdownMenuItem(
                                  value: ToolDetailsDisplayMode.expanded,
                                  child: Text(s.toolDetailsExpanded)),
                            ],
                            onChanged: (mode) {
                              if (mode != null) {
                                prefs.setToolDetailsDisplayMode(mode);
                              }
                            },
                          ),
                          const Divider(height: 1),
                          SwitchListTile.adaptive(
                            key: const Key('settings_group_tools_switch'),
                            contentPadding: EdgeInsets.zero,
                            title: Text(s.groupToolsSettingLabel,
                                style: const TextStyle(
                                    fontSize: AppType.uiCaption,
                                    fontWeight: FontWeight.w600)),
                            subtitle: Text(s.groupToolsSettingSubtitle,
                                style: TextStyle(
                                    fontSize: AppType.uiXs,
                                    color: c.foregroundSubtle)),
                            value: prefs.groupConsecutiveTools,
                            onChanged: prefs.setGroupConsecutiveTools,
                          ),
                          const Divider(height: 1),
                          SwitchListTile.adaptive(
                            key:
                                const Key('settings_group_failed_tools_switch'),
                            contentPadding: EdgeInsets.zero,
                            title: Text(s.groupFailedToolsSettingLabel,
                                style: TextStyle(
                                    fontSize: AppType.uiCaption,
                                    fontWeight: FontWeight.w600,
                                    color: prefs.groupConsecutiveTools
                                        ? null
                                        : c.foreground
                                            .withValues(alpha: 0.38))),
                            subtitle: Text(s.groupFailedToolsSettingSubtitle,
                                style: TextStyle(
                                    fontSize: AppType.uiXs,
                                    color: prefs.groupConsecutiveTools
                                        ? c.foregroundSubtle
                                        : c.foreground
                                            .withValues(alpha: 0.38))),
                            value: prefs.groupFailedTools,
                            onChanged: prefs.groupConsecutiveTools
                                ? prefs.setGroupFailedTools
                                : null,
                          ),
                          const Divider(height: 1),
                          SwitchListTile.adaptive(
                            key: const Key(
                                'settings_auto_load_remote_images_switch'),
                            contentPadding: EdgeInsets.zero,
                            title: Text(s.autoLoadRemoteImagesSettingLabel,
                                style: const TextStyle(
                                    fontSize: AppType.uiCaption,
                                    fontWeight: FontWeight.w600)),
                            subtitle: Text(
                                s.autoLoadRemoteImagesSettingSubtitle,
                                style: TextStyle(
                                    fontSize: AppType.uiXs,
                                    color: c.foregroundSubtle)),
                            value: prefs.autoLoadRemoteImages,
                            onChanged: prefs.setAutoLoadRemoteImages,
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 14),
                  _SectionTitle(s.settingsSectionBehavior),
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 4),
                      child: Column(
                        children: [
                          SwitchListTile.adaptive(
                            key: const Key('settings_auto_drain_switch'),
                            contentPadding: EdgeInsets.zero,
                            title: Text(s.autoDrainSettingLabel,
                                style: const TextStyle(
                                    fontSize: AppType.uiCaption,
                                    fontWeight: FontWeight.w600)),
                            subtitle: Text(s.autoDrainSettingSubtitle,
                                style: TextStyle(
                                    fontSize: AppType.uiXs,
                                    color: c.foregroundSubtle)),
                            value: prefs.autoDrainQueue,
                            onChanged: prefs.setAutoDrainQueue,
                          ),
                          const Divider(height: 1),
                          SwitchListTile.adaptive(
                            key: const Key('settings_notifications_switch'),
                            contentPadding: EdgeInsets.zero,
                            title: Text(s.notificationsSettingLabel,
                                style: const TextStyle(
                                    fontSize: AppType.uiCaption,
                                    fontWeight: FontWeight.w600)),
                            subtitle: Text(s.notificationsSettingSubtitle,
                                style: TextStyle(
                                    fontSize: AppType.uiXs,
                                    color: c.foregroundSubtle)),
                            value: prefs.notificationsEnabled,
                            onChanged: prefs.setNotificationsEnabled,
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 14),
                  _SectionTitle(s.settingsSectionSecurity),
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Icon(
                                appLock.isEnabled
                                    ? Icons.lock_outline
                                    : Icons.lock_open_outlined,
                                size: 18,
                                color: appLock.isEnabled
                                    ? c.brandAccentBright
                                    : c.foregroundSubtle,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(s.pinLockLabel,
                                        style: const TextStyle(
                                            fontWeight: FontWeight.w600,
                                            fontSize: AppType.uiCaption)),
                                    const SizedBox(height: 2),
                                    Text(
                                      appLock.isEnabled
                                          ? s.pinLockEnabledSub
                                          : s.pinLockDisabledSub,
                                      style: TextStyle(
                                          fontSize: AppType.uiXs,
                                          color: c.foregroundSubtle),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 10),
                          Wrap(
                            spacing: 8,
                            runSpacing: 6,
                            children: [
                              if (!appLock.isEnabled)
                                FilledButton(
                                  key: const Key('settings_enable_pin_btn'),
                                  onPressed: () =>
                                      _showEnablePinDialog(context, s),
                                  child: Text(s.setPinAction),
                                )
                              else ...[
                                OutlinedButton(
                                  key: const Key('settings_change_pin_btn'),
                                  onPressed: () =>
                                      _showChangePinDialog(context, s),
                                  child: Text(s.changePinAction),
                                ),
                                OutlinedButton(
                                  key: const Key('settings_disable_pin_btn'),
                                  onPressed: () =>
                                      _showDisablePinDialog(context, s),
                                  child: Text(s.disablePinAction),
                                ),
                                FilledButton.tonal(
                                  key: const Key('settings_lock_now_btn'),
                                  onPressed: appLock.lockNow,
                                  child: Text(s.lockNowAction),
                                ),
                              ],
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 14),
                  _SectionTitle(s.settingsSectionAbout),
                  Card(
                    child: Column(
                      children: [
                        ListTile(
                          dense: true,
                          leading: const KiteonLogo.appIcon(
                              key: Key('settings_about_logo'), size: 28),
                          title: const Text('Kiteon Mobile',
                              style: TextStyle(
                                  fontWeight: FontWeight.w600,
                                  fontSize: AppType.uiCaption)),
                          subtitle: Text(s.aboutPledge,
                              style: TextStyle(
                                  fontSize: AppType.uiXs,
                                  color: c.foregroundSubtle)),
                        ),
                        const Divider(height: 1),
                        ListTile(
                          key: const Key('settings_licenses_tile'),
                          dense: true,
                          leading: Icon(Icons.description_outlined,
                              size: 18, color: c.foregroundSubtle),
                          title: Text(s.openSourceLicenses,
                              style: const TextStyle(
                                  fontWeight: FontWeight.w600,
                                  fontSize: AppType.uiCaption)),
                          trailing: Icon(Icons.chevron_right,
                              size: 18, color: c.foregroundSubtlest),
                          onTap: () => showLicensePage(
                            context: context,
                            applicationName: 'Kiteon',
                            applicationIcon: const Padding(
                              padding: EdgeInsets.all(8),
                              child: KiteonLogo.appIcon(size: 48),
                            ),
                            applicationVersion: _kBuildSha.isNotEmpty
                                ? '$_kAppVersion ($_kBuildSha)'
                                : _kAppVersion,
                            applicationLegalese: 'Apache License 2.0',
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Future<void> _showEnablePinDialog(
      BuildContext context, KiteonStrings s) async {
    await showDialog<void>(
      context: context,
      builder: (_) => _PinSetupDialog(
        title: s.setPinAction,
        strings: s,
        requireCurrent: false,
        onSubmit: (_, nextPin) async {
          final ok = await appLock.enablePin(nextPin);
          return ok ? null : s.pinInvalidFormat;
        },
      ),
    );
  }

  Future<void> _showChangePinDialog(
      BuildContext context, KiteonStrings s) async {
    await showDialog<void>(
      context: context,
      builder: (_) => _PinSetupDialog(
        title: s.changePinAction,
        strings: s,
        requireCurrent: true,
        onSubmit: (currentPin, nextPin) async {
          final ok = await appLock.changePin(currentPin ?? '', nextPin);
          if (ok) return null;
          if (appLock.isInCooldown) {
            return s.pinCooldownText(
                appLock.remainingCooldown.inSeconds.clamp(1, 999));
          }
          return s.pinIncorrect;
        },
      ),
    );
  }

  Future<void> _showDisablePinDialog(
      BuildContext context, KiteonStrings s) async {
    await showDialog<void>(
      context: context,
      builder: (_) => _DisablePinDialog(appLock: appLock, strings: s),
    );
  }
}

class _DisablePinDialog extends StatefulWidget {
  const _DisablePinDialog({required this.appLock, required this.strings});

  final AppLockController appLock;
  final KiteonStrings strings;

  @override
  State<_DisablePinDialog> createState() => _DisablePinDialogState();
}

class _DisablePinDialogState extends State<_DisablePinDialog> {
  final TextEditingController _pinCtrl = TextEditingController();
  String? _error;
  bool _submitting = false;

  @override
  void dispose() {
    _pinCtrl.dispose();
    super.dispose();
  }

  Future<void> _confirm() async {
    if (_submitting) return;
    setState(() => _submitting = true);
    final ok = await widget.appLock.disablePin(_pinCtrl.text);
    if (!mounted) return;
    if (ok) {
      Navigator.of(context).pop();
      return;
    }
    final s = widget.strings;
    setState(() {
      _submitting = false;
      _error = widget.appLock.isInCooldown
          ? s.pinCooldownText(
              widget.appLock.remainingCooldown.inSeconds.clamp(1, 999))
          : s.pinIncorrect;
    });
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.strings;
    return AlertDialog(
      title: Text(s.disablePinAction),
      content: TextField(
        key: const Key('disable_pin_field'),
        controller: _pinCtrl,
        obscureText: true,
        enableIMEPersonalizedLearning: false,
        keyboardType: TextInputType.number,
        inputFormatters: [
          FilteringTextInputFormatter.digitsOnly,
          LengthLimitingTextInputFormatter(8),
        ],
        decoration:
            InputDecoration(labelText: s.enterCurrentPin, errorText: _error),
        onSubmitted: (_) => _confirm(),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(s.cancel)),
        FilledButton(
          key: const Key('confirm_disable_pin_btn'),
          onPressed: _submitting ? null : _confirm,
          child: Text(s.disablePinAction),
        ),
      ],
    );
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.title);
  final String title;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 0, 4, 6),
      child: Text(
        title,
        style: TextStyle(
          fontSize: AppType.uiXs,
          fontWeight: FontWeight.w700,
          color: context.colors.foregroundSubtlest,
        ),
      ),
    );
  }
}

class _PinSetupDialog extends StatefulWidget {
  const _PinSetupDialog({
    required this.title,
    required this.strings,
    required this.requireCurrent,
    required this.onSubmit,
  });

  final String title;
  final KiteonStrings strings;
  final bool requireCurrent;
  final Future<String?> Function(String? currentPin, String newPin) onSubmit;

  @override
  State<_PinSetupDialog> createState() => _PinSetupDialogState();
}

class _PinSetupDialogState extends State<_PinSetupDialog> {
  final _currentCtrl = TextEditingController();
  final _newCtrl = TextEditingController();
  final _confirmCtrl = TextEditingController();
  String? _error;
  bool _submitting = false;

  @override
  void dispose() {
    _currentCtrl.dispose();
    _newCtrl.dispose();
    _confirmCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_submitting) return;
    final s = widget.strings;
    final nextPin = _newCtrl.text;
    if (!AppLockController.isValidPinFormat(nextPin)) {
      setState(() => _error = s.pinInvalidFormat);
      return;
    }
    if (nextPin != _confirmCtrl.text) {
      setState(() => _error = s.pinMismatch);
      return;
    }
    setState(() {
      _submitting = true;
      _error = null;
    });
    final err = await widget.onSubmit(
        widget.requireCurrent ? _currentCtrl.text : null, nextPin);
    if (!mounted) return;
    if (err != null) {
      setState(() {
        _submitting = false;
        _error = err;
      });
    } else {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.strings;
    final digitsOnly = [
      FilteringTextInputFormatter.digitsOnly,
      LengthLimitingTextInputFormatter(8),
    ];
    return AlertDialog(
      title: Text(widget.title),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (widget.requireCurrent) ...[
              TextField(
                key: const Key('pin_current_field'),
                controller: _currentCtrl,
                obscureText: true,
                enableIMEPersonalizedLearning: false,
                keyboardType: TextInputType.number,
                inputFormatters: digitsOnly,
                decoration: InputDecoration(labelText: s.enterCurrentPin),
              ),
              const SizedBox(height: 10),
            ],
            TextField(
              key: const Key('pin_new_field'),
              controller: _newCtrl,
              obscureText: true,
              enableIMEPersonalizedLearning: false,
              keyboardType: TextInputType.number,
              inputFormatters: digitsOnly,
              decoration: InputDecoration(labelText: s.enterNewPin),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const Key('pin_confirm_field'),
              controller: _confirmCtrl,
              obscureText: true,
              enableIMEPersonalizedLearning: false,
              keyboardType: TextInputType.number,
              inputFormatters: digitsOnly,
              decoration: InputDecoration(
                  labelText: s.confirmNewPin, errorText: _error),
              onSubmitted: (_) => _submit(),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _submitting ? null : () => Navigator.pop(context),
          child: Text(s.cancel),
        ),
        FilledButton(
          key: const Key('pin_save_btn'),
          onPressed: _submitting ? null : _submit,
          child: Text(widget.title),
        ),
      ],
    );
  }
}

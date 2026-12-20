import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/core/config_option_l10n.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/theme.dart';
import 'package:kiteon_mobile/ui/composer_dual_control_pills.dart';
import 'package:kiteon_mobile/ui/conversation_composer.dart';

void main() {
  const sZh = KiteonStrings(true);
  const sEn = KiteonStrings(false);

  test('normalizes hyphenated permission modes and localizes config options',
      () {
    expect(isDangerousPermissionMode('full-access'), isTrue);
    expect(isDangerousPermissionMode('full_access'), isTrue);
    expect(isDangerousPermissionMode('yolo'), isTrue);
    expect(isDangerousPermissionMode('accept-edits'), isFalse);

    expect(sZh.localizeModeName('full-access'), '完全访问');
    expect(sZh.localizeModeName('accept-edits'), '自动接受编辑');
    expect(sZh.localizeModeName('own'), '自主权限');
    expect(sZh.localizeModeName('default'), '默认');
    expect(sEn.localizeModeName('accept-edits'), 'Accept edits');

    const interactionOpt = ConfigOption(
      id: 'interactionMode',
      name: 'Interaction Mode',
      category: 'plan',
      currentValue: 'plan',
      options: [
        ConfigOptionValue(value: 'default', name: 'Default'),
        ConfigOptionValue(value: 'plan', name: 'Plan'),
      ],
    );
    const permOpt = ConfigOption(
      id: 'permission_mode',
      name: 'Permission (full-access)',
      category: 'permission',
      currentValue: 'full-access',
      options: [
        ConfigOptionValue(value: 'full-access', name: 'Full access'),
      ],
    );
    const fastOpt = ConfigOption(
      id: 'fast_mode',
      name: 'Fast Mode',
      currentValue: 'on',
      options: [
        ConfigOptionValue(value: 'on', name: 'On'),
        ConfigOptionValue(value: 'off', name: 'Off'),
      ],
    );

    expect(localizeConfigOptionName(interactionOpt, sZh), '交互模式');
    expect(localizeConfigOptionName(permOpt, sZh), '权限模式 (完全访问)');
    expect(localizeConfigOptionName(fastOpt, sZh), '快速模式');
    expect(
      localizeConfigOptionValue(interactionOpt, interactionOpt.options.first, sZh),
      '默认',
    );
    expect(
      localizeConfigOptionValue(fastOpt, fastOpt.options.first, sZh),
      '开启',
    );
  });

  testWidgets('dual control pill shows amber warning icon for full-access',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      theme: buildKiteonTheme(Brightness.light),
      home: const Scaffold(
        body: DualPlanPermissionPills(
          planOption: ConfigOption(
            id: 'interactionMode',
            name: 'Interaction Mode',
            category: 'plan',
            currentValue: 'default',
            options: [
              ConfigOptionValue(value: 'default', name: 'Default'),
              ConfigOptionValue(value: 'plan', name: 'Plan'),
            ],
          ),
          permissionOption: ConfigOption(
            id: 'permission_mode',
            name: 'Permission',
            category: 'permission',
            currentValue: 'full-access',
            options: [
              ConfigOptionValue(value: 'full-access', name: 'Full access'),
            ],
          ),
          strings: sZh,
          connected: true,
        ),
      ),
    ));

    expect(find.text('完全访问'), findsOneWidget);
    expect(find.byIcon(Icons.gpp_maybe_outlined), findsOneWidget);
  });

  testWidgets('offline composer hides queue icon when input is empty',
      (tester) async {
    final textCtrl = TextEditingController();
    final focusNode = FocusNode();
    addTearDown(textCtrl.dispose);
    addTearDown(focusNode.dispose);

    await tester.pumpWidget(MaterialApp(
      theme: buildKiteonTheme(Brightness.light),
      home: Scaffold(
        body: UnifiedComposerBar(
          controller: textCtrl,
          focusNode: focusNode,
          strings: sEn,
          connected: false,
          running: false,
          sending: false,
          hasAttachments: false,
          canQueue: true,
          statusColor: Colors.grey,
          onSend: () {},
          onStop: () {},
          onQueue: () {},
          onAddTap: () {},
        ),
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('queue_prompt_btn')), findsNothing);
    textCtrl.text = 'Follow up later';
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('queue_prompt_btn')), findsOneWidget);
  });
}

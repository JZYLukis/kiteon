import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/core/external_quota.dart';
import 'package:kiteon_mobile/core/l10n.dart';
import 'package:kiteon_mobile/core/quota_period.dart';
import 'package:kiteon_mobile/core/theme.dart';
import 'package:kiteon_mobile/demo/demo_client.dart';
import 'package:kiteon_mobile/state/file_kv_store.dart';
import 'package:kiteon_mobile/state/host_store.dart';
import 'package:kiteon_mobile/state/session_controller.dart';
import 'package:kiteon_mobile/state/ui_prefs.dart';
import 'package:kiteon_mobile/ui/kiteon_app.dart';
import 'package:kiteon_mobile/ui/task_home_shell.dart';

class _DelayedReadSecureStore extends InMemoryKeyValueStore {
  _DelayedReadSecureStore(this._gate);

  final Completer<void> _gate;

  @override
  Future<String?> read(String key) async {
    await _gate.future;
    return super.read(key);
  }
}

/// Demo client whose host usage reports cover every period class, the id/label
/// fallbacks, low-remaining overrides, and multi-provider harness brand hints.
class _UsageProvidersDemoClient extends DemoKiteonClient {
  _UsageProvidersDemoClient(super.options);

  static UsageWindowMetric _win(
    String id,
    String label,
    double remaining, {
    int? durationSeconds,
    String tone = 'ok',
  }) =>
      UsageWindowMetric(
        id: id,
        label: label,
        usedPercent: 100.0 - remaining,
        remainingPercent: remaining,
        tone: tone,
        durationSeconds: durationSeconds,
      );

  @override
  Future<UsageReportSnapshot> getUsage({bool forceRefresh = false}) async {
    return UsageReportSnapshot(
      fetchedAt: DateTime.now().millisecondsSinceEpoch,
      source: 'demo',
      providers: [
        UsageProviderReport(
          id: 'kimi_main',
          providerId: 'zcode-kimi',
          displayName: 'Kimi Coding (ZCode)',
          planLabel: 'Kimi Coding',
          status: 'available',
          windows: [
            _win('five-hour', '5 hours', 100, durationSeconds: 18000),
            _win('seven-day', '7 days', 100, durationSeconds: 604800),
          ],
        ),
        UsageProviderReport(
          id: 'go_main',
          providerId: 'zcode-opencode-go',
          displayName: 'OpenCode Go (ZCode)',
          planLabel: 'Go',
          status: 'available',
          windows: [
            _win('rolling', 'Rolling', 99),
            _win('weekly', 'Weekly', 74),
            _win('monthly', 'Monthly', 87, durationSeconds: 2592000),
            _win('near-limit', 'Weekly', 24, durationSeconds: 604800, tone: 'warning'),
            _win('exhausted', '5 hours', 8, durationSeconds: 18000),
          ],
        ),
        UsageProviderReport(
          id: 'agy_main',
          providerId: 'agy-subscription',
          displayName: 'Antigravity (AGY)',
          status: 'available',
          windows: [
            _win('gemini-5h', 'Gemini 5h', 100),
            _win('3p-weekly', 'Claude/GPT Weekly', 100),
          ],
        ),
      ],
      localSummary: UsageLocalSummary(activeThreads: 0, totalThreads: 0, byEngine: const {}),
    );
  }
}

void main() {
  group('ExternalQuotaStore & security validation', () {
    test('persists, reloads, toggles, deletes, caps entries, and recovers from corrupt storage', () async {
      final kv = InMemoryKeyValueStore();
      final store = ExternalQuotaStore(kv);
      await store.load();
      expect(store.isLoaded, isTrue);
      expect(store.entries, isEmpty);

      await store.upsert(const ExternalQuotaConfig(
        id: 'kimi_1',
        providerId: 'kimi_coding',
        apiKey: 'sk-kimi-secret-123',
        label: 'Work',
      ));
      expect(store.entries.length, equals(1));
      expect(await kv.read(externalQuotaStorageKey), isNotNull);

      // Reload into a fresh store instance
      final reloaded = ExternalQuotaStore(kv);
      await reloaded.load();
      expect(reloaded.entries.length, equals(1));
      expect(reloaded.entries.first.id, equals('kimi_1'));
      expect(reloaded.entries.first.label, equals('Work'));
      expect(reloaded.entries.first.enabled, isTrue);

      await reloaded.setEnabled('kimi_1', false);
      expect(reloaded.entries.first.enabled, isFalse);

      await reloaded.remove('kimi_1');
      expect(reloaded.entries, isEmpty);
      expect(await kv.read(externalQuotaStorageKey), isNull);

      // Corrupt storage degrades safely to empty list
      await kv.write(externalQuotaStorageKey, '{corrupt json');
      final corruptStore = ExternalQuotaStore(kv);
      await corruptStore.load();
      expect(corruptStore.isLoaded, isTrue);
      expect(corruptStore.entries, isEmpty);

      // Invalid API key rejected
      await expectLater(
        store.upsert(const ExternalQuotaConfig(
          id: 'bad',
          providerId: 'kimi_coding',
          apiKey: 'bad\r\nkey',
        )),
        throwsFormatException,
      );

      store.dispose();
      reloaded.dispose();
      corruptStore.dispose();
    });

    test('resolveExternalQuotaUri enforces strict HTTPS-only URLs and rejects smuggling', () {
      const kimi = KimiCodingQuotaAdapter();
      expect(
        resolveExternalQuotaUri(kimi).toString(),
        equals('https://api.kimi.com/coding/v1/usages'),
      );
      expect(
        resolveExternalQuotaUri(kimi, customBaseUrl: 'https://proxy.example.test/sub/').toString(),
        equals('https://proxy.example.test/sub/v1/usages'),
      );
      expect(resolveExternalQuotaUri(kimi, customBaseUrl: 'http://api.kimi.com'), isNull);
      expect(resolveExternalQuotaUri(kimi, customBaseUrl: 'https://good@evil.example.test'), isNull);
      expect(resolveExternalQuotaUri(kimi, customBaseUrl: 'https://api.kimi.com?x=1'), isNull);
      expect(resolveExternalQuotaUri(kimi, customBaseUrl: 'https://api.kimi.com#frag'), isNull);
      expect(resolveExternalQuotaUri(kimi, customBaseUrl: 'https://api.kimi.com/a b'), isNull);

      expect(isValidExternalApiKey('sk-valid_key.123!'), isTrue);
      expect(isValidExternalApiKey(''), isFalse);
      expect(isValidExternalApiKey('has space'), isFalse);
      expect(isValidExternalApiKey('bad\nheader'), isFalse);
      expect(isValidExternalApiKey('中文key'), isFalse);
    });
  });

  group('ExternalQuotaClient adapters & hardening', () {
    test('makes zero HTTP calls when configs are empty or disabled', () async {
      var calls = 0;
      final client = ExternalQuotaClient(
        httpGet: (uri, headers) async {
          calls += 1;
          return (statusCode: 200, body: '{}');
        },
      );
      expect(await client.fetchAll(const [], isZh: false), isEmpty);
      expect(
        await client.fetchAll(
          const [
            ExternalQuotaConfig(
              id: 'k1',
              providerId: 'kimi_coding',
              apiKey: 'sk-disabled',
              enabled: false,
            ),
          ],
          isZh: false,
        ),
        isEmpty,
      );
      expect(calls, equals(0));
    });

    test('parses all 5 adapters accurately and sends honest Kiteon User-Agent & auth headers', () async {
      final now = DateTime.utc(2026, 11, 28, 12, 0);
      final seenRequests = <(Uri, Map<String, String>)>[];

      final client = ExternalQuotaClient(
        now: () => now,
        httpGet: (uri, headers) async {
          seenRequests.add((uri, headers));
          if (uri.host == 'api.kimi.com') {
            return (
              statusCode: 200,
              body: jsonEncode({
                'usages': {
                  'limit_5h': {'used_ratio': 0.25, 'reset_time': '2026-11-28T15:00:00Z'},
                  'limit_7d': {'used_ratio': 0.60, 'reset_time': '2026-12-03T00:00:00Z'},
                },
                'limits': [
                  {
                    'detail': {'remaining': 80, 'limit': 100},
                  },
                ],
              }),
            );
          }
          if (uri.host == 'opencode.ai') {
            return (
              statusCode: 200,
              body: jsonEncode({
                'usage': {
                  'rolling': {'percent': 40, 'resetsAt': '2026-11-28T16:00:00Z'},
                  'weekly': {'percent': 15},
                  'monthly': {'percent': 10},
                },
              }),
            );
          }
          if (uri.host == 'open.bigmodel.cn') {
            return (
              statusCode: 200,
              body: jsonEncode({
                'success': true,
                'data': {
                  'limits': [
                    {'type': 'TOKENS_LIMIT', 'unit': 3, 'percentage': 30, 'nextResetTime': 1795881600000},
                    {'type': 'TOKENS_LIMIT', 'unit': 6, 'percentage': 55, 'nextResetTime': 1796200000},
                  ],
                },
              }),
            );
          }
          if (uri.host == 'token-plan-cn.xiaomimimo.com') {
            return (
              statusCode: 200,
              body: jsonEncode({
                'quota': {'total_credits': 1000, 'used_credits': 250},
                'period': {'end_at': '2026-12-01 00:00:00'},
              }),
            );
          }
          if (uri.host == 'ollama.com') {
            return (
              statusCode: 200,
              body: jsonEncode({
                'included': {
                  'balance_usd': 15.0,
                  'allowance_usd': 20.0,
                  'period': {'until': '2026-12-01T00:00:00Z'},
                },
              }),
            );
          }
          return (statusCode: 404, body: '{}');
        },
      );

      final snapshots = await client.fetchAll(
        const [
          ExternalQuotaConfig(id: 'a1', providerId: 'kimi_coding', apiKey: 'sk-kimi'),
          ExternalQuotaConfig(id: 'a2', providerId: 'opencode_go', apiKey: 'sk-oc'),
          ExternalQuotaConfig(id: 'a3', providerId: 'zhipu_coding', apiKey: 'raw-zhipu-key'),
          ExternalQuotaConfig(id: 'a4', providerId: 'mimo_token_plan', apiKey: 'tp-mimo'),
          ExternalQuotaConfig(id: 'a5', providerId: 'ollama_cloud', apiKey: 'ol-key'),
        ],
        isZh: false,
      );

      expect(snapshots.length, equals(5));
      for (final s in snapshots) {
        expect(s.ok, isTrue, reason: '${s.providerId}: ${s.error}');
      }
      // Verify honest User-Agent and raw vs Bearer auth header
      for (final req in seenRequests) {
        expect(req.$2['User-Agent'], equals('Kiteon-Mobile/1.0'));
      }
      final zhipuReq = seenRequests.firstWhere((r) => r.$1.host == 'open.bigmodel.cn');
      expect(zhipuReq.$2['Authorization'], equals('raw-zhipu-key'));
      final kimiReq = seenRequests.firstWhere((r) => r.$1.host == 'api.kimi.com');
      expect(kimiReq.$2['Authorization'], equals('Bearer sk-kimi'));

      // Check parsed values
      expect(snapshots[0].windows.map((w) => w.remainingPercent), equals([75.0, 40.0]));
      expect(snapshots[0].notes.single, contains('80 / 100'));
      expect(snapshots[1].windows.length, equals(3));
      expect(snapshots[2].windows.map((w) => w.remainingPercent), equals([70.0, 45.0]));
      expect(snapshots[3].windows.single.remainingPercent, equals(75.0));
      expect(snapshots[3].notes.single, contains('750 / 1000'));
      expect(snapshots[4].windows.single.remainingPercent, equals(75.0));

      // Also verify Ollama window fallback format (when balance_usd is omitted)
      final ollamaWinSnap = const OllamaCloudQuotaAdapter().parseResponse(
        {
          'included': {
            'session': {'remaining_percent': 82, 'resets_at': '2026-11-28T17:00:00Z'},
            'weekly': {'remaining_percent': 60},
          },
        },
        now,
        isZh: true,
      );
      expect(ollamaWinSnap.windows.map((w) => w.remainingPercent), equals([82.0, 60.0]));
    });

    test('blocks redirects, catches Zhipu HTTP-200 401, never leaks API keys in errors, and enforces cache/stale guards',
        () async {
      const secretKey = 'test-token-never-echo-999';
      var mode = 'redirect';
      var callCount = 0;

      final client = ExternalQuotaClient(
        timeout: const Duration(milliseconds: 80),
        httpGet: (uri, headers) async {
          callCount += 1;
          switch (mode) {
            case 'redirect':
              return (statusCode: 302, body: 'Moved to evil?k=$secretKey');
            case 'zhipu_200_401':
              return (statusCode: 200, body: jsonEncode({'success': false, 'code': 401, 'msg': secretKey}));
            case 'http_500':
              return (statusCode: 500, body: 'Error echoing $secretKey');
            case 'timeout':
              await Future<void>.delayed(const Duration(milliseconds: 250));
              return (statusCode: 200, body: '{}');
            case 'ok':
              return (
                statusCode: 200,
                body: jsonEncode({
                  'usages': {
                    'limit_5h': {'used_ratio': 0.1},
                  },
                }),
              );
            default:
              return (statusCode: 200, body: 'not-json $secretKey');
          }
        },
      );

      const kimiCfg = ExternalQuotaConfig(id: 'k1', providerId: 'kimi_coding', apiKey: secretKey);
      const zhipuCfg = ExternalQuotaConfig(id: 'z1', providerId: 'zhipu_coding', apiKey: secretKey);

      final r1 = await client.fetchOne(const KimiCodingQuotaAdapter(), kimiCfg, isZh: false);
      expect(r1.ok, isFalse);
      expect(r1.error, contains('Redirect blocked'));
      expect(r1.error, isNot(contains(secretKey)));

      mode = 'zhipu_200_401';
      final r2 = await client.fetchOne(const ZhipuCodingQuotaAdapter(), zhipuCfg, isZh: false);
      expect(r2.ok, isFalse);
      expect(r2.error, contains('401'));
      expect(r2.error, isNot(contains(secretKey)));

      mode = 'http_500';
      final r3 = await client.fetchOne(const KimiCodingQuotaAdapter(), kimiCfg, isZh: false);
      expect(r3.ok, isFalse);
      expect(r3.error, contains('500'));
      expect(r3.error, isNot(contains(secretKey)));

      mode = 'timeout';
      final r4 = await client.fetchOne(const KimiCodingQuotaAdapter(), kimiCfg, isZh: false);
      expect(r4.ok, isFalse);
      expect(r4.error, contains('timed out'));

      mode = 'bad_json';
      final r5 = await client.fetchOne(const KimiCodingQuotaAdapter(), kimiCfg, isZh: false);
      expect(r5.ok, isFalse);
      expect(r5.error, isNot(contains(secretKey)));

      // Cache hit & clearCache
      mode = 'ok';
      callCount = 0;
      final ok1 = await client.fetchOne(const KimiCodingQuotaAdapter(), kimiCfg, isZh: false);
      final ok2 = await client.fetchOne(const KimiCodingQuotaAdapter(), kimiCfg, isZh: false);
      expect(ok1.ok, isTrue);
      expect(ok2.ok, isTrue);
      expect(callCount, equals(1), reason: 'Second non-forced call within TTL must hit cache');

      client.clearCache();
      await client.fetchOne(const KimiCodingQuotaAdapter(), kimiCfg, isZh: false);
      expect(callCount, equals(2), reason: 'clearCache must force a fresh fetch');
    });
  });

  group('UsageQuickSheet & Settings UI end-to-end', () {
    Future<(SessionController, ExternalQuotaStore, int Function())> pumpDemoApp(
      WidgetTester tester, {
      Key? appKey,
      Size size = const Size(390, 844),
      double textScale = 1.0,
      Locale locale = const Locale('en'),
      ThemeMode themeMode = ThemeMode.light,
    }) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1.0;
      tester.platformDispatcher.textScaleFactorTestValue = textScale;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

      final ctrl = SessionController(hostStore: HostStore(InMemoryKeyValueStore()));
      final extStore = ExternalQuotaStore(InMemoryKeyValueStore());
      var httpCalls = 0;
      final extClient = ExternalQuotaClient(
        httpGet: (uri, headers) async {
          httpCalls += 1;
          return (
            statusCode: 200,
            body: jsonEncode({
              'usages': {
                'limit_5h': {'used_ratio': 0.2, 'reset_time': '2026-11-28T18:00:00Z'},
                'limit_7d': {'used_ratio': 0.5, 'reset_time': '2026-12-03T00:00:00Z'},
              },
              'limits': [
                {
                  'detail': {'remaining': 42, 'limit': 50},
                },
              ],
            }),
          );
        },
      );

      await ctrl.enterDemoMode();
      addTearDown(ctrl.dispose);
      addTearDown(extStore.dispose);

      await tester.pumpWidget(
        KiteonApp(
          key: appKey,
          controller: ctrl,
          initialLocale: locale,
          initialThemeMode: themeMode,
          externalQuotaStore: extStore,
          externalQuotaClient: extClient,
        ),
      );
      await tester.pumpAndSettle();
      return (ctrl, extStore, () => httpCalls);
    }

    testWidgets('shows demo host provider cards with zero external HTTP calls, and supports full customize CRUD',
        (tester) async {
      final (_, extStore, getHttpCalls) = await pumpDemoApp(tester);

      // Tap Home top-right Usage Quick View button
      await tester.tap(find.byKey(const Key('usage_quick_entry_btn')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('usage_quick_sheet')), findsOneWidget);
      expect(find.byKey(const Key('usage_provider_card_demo_claude')), findsOneWidget);
      expect(find.byKey(const Key('usage_provider_card_demo_codex')), findsOneWidget);
      // Strict zero-default silence: no external HTTP call made!
      expect(getHttpCalls(), equals(0));

      // Open inline Customize view
      await tester.tap(find.byKey(const Key('usage_customize_btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('usage_customize_panel')), findsOneWidget);

      // Open Add Account dialog and verify validation on invalid key and http:// URL
      await tester.tap(find.byKey(const Key('usage_add_external_btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('usage_ext_save_btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('usage_ext_form_error')), findsOneWidget);

      await tester.enterText(find.byKey(const Key('usage_ext_apikey_field')), 'sk-demo-kimi');
      await tester.enterText(find.byKey(const Key('usage_ext_baseurl_field')), 'http://insecure.test');
      await tester.tap(find.byKey(const Key('usage_ext_save_btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('usage_ext_form_error')), findsOneWidget);

      // Clear custom URL to default HTTPS and save
      await tester.enterText(find.byKey(const Key('usage_ext_baseurl_field')), '');
      await tester.enterText(find.byKey(const Key('usage_ext_label_field')), 'Personal');
      await tester.tap(find.byKey(const Key('usage_ext_save_btn')));
      await tester.pumpAndSettle();

      expect(extStore.entries.length, equals(1));
      final entryId = extStore.entries.single.id;
      expect(find.byKey(Key('usage_ext_row_$entryId')), findsOneWidget);

      // Return to main Usage Quick View -> external card rendered with live mocked quota!
      await tester.tap(find.byKey(const Key('usage_customize_btn')));
      await tester.pumpAndSettle();
      expect(getHttpCalls(), greaterThanOrEqualTo(1));
      expect(find.byKey(Key('usage_external_card_$entryId')), findsOneWidget);
      expect(find.text('80%'), findsWidgets);

      // Disable entry -> hides external card cleanly
      await tester.tap(find.byKey(const Key('usage_customize_btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(Key('usage_ext_toggle_$entryId')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('usage_customize_btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(Key('usage_external_card_$entryId')), findsNothing);

      // Delete entry -> removes from store
      await tester.tap(find.byKey(const Key('usage_customize_btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(Key('usage_ext_delete_$entryId')));
      await tester.pumpAndSettle();
      expect(extStore.entries, isEmpty);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Settings page includes Usage & Quotas entry and live appearance summary', (tester) async {
      await pumpDemoApp(tester, locale: const Locale('zh', 'CN'), themeMode: ThemeMode.light);

      await tester.tap(find.byKey(const Key('settings_btn')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('settings_usage_entry_tile')), findsOneWidget);
      expect(find.text('浅色 · 中文'), findsOneWidget);

      // Tapping Usage & Quotas opens the sheet right from Settings
      await tester.tap(find.byKey(const Key('settings_usage_entry_tile')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('usage_quick_sheet')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('zero overflow at 320x568 @ 2.0x text scale across UsageQuickSheet & Settings in EN/ZH light/dark',
        (tester) async {
      for (final combo in const [
        (Locale('en'), ThemeMode.light),
        (Locale('zh', 'CN'), ThemeMode.dark),
      ]) {
        final (_, extStore, _) = await pumpDemoApp(
          tester,
          appKey: ValueKey(combo),
          size: const Size(320, 568),
          textScale: 2.0,
          locale: combo.$1,
          themeMode: combo.$2,
        );
        await extStore.upsert(const ExternalQuotaConfig(
          id: 'tight_kimi',
          providerId: 'kimi_coding',
          apiKey: 'sk-tight-test',
          label: 'VeryLongAccountAliasForTightViewportCheck',
        ));
        await tester.pumpAndSettle();

        // Open UsageQuickSheet
        await tester.tap(find.byKey(const Key('usage_quick_entry_btn')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // Open Customize & Add dialog
        await tester.tap(find.byKey(const Key('usage_customize_btn')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        await tester.tap(find.byKey(const Key('usage_add_external_btn')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // Dismiss dialog & sheet
        Navigator.of(tester.element(find.byKey(const Key('usage_ext_save_btn')))).pop();
        await tester.pumpAndSettle();
        Navigator.of(tester.element(find.byKey(const Key('usage_quick_sheet')))).pop();
        await tester.pumpAndSettle();

        // Open Settings at 320x568 @ 2.0x
        await tester.tap(find.byKey(const Key('settings_btn')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }
    });

    testWidgets(
      'Batch 2 audit regressions: strict URI authority/traversal, load-vs-upsert race, in-flight delete no-resurrect, disconnect clears usage, unknown providerId edit safe',
      (tester) async {
        // P1-1: raw authority, port, and path-traversal rejection parity
        const kimi = KimiCodingQuotaAdapter();
        for (final bad in const [
          'https://@api.kimi.com',
          'https://api.kimi.com:0',
          'https://api.kimi.com:',
          'https://api.kimi.com:99999',
          r'https://api.kimi.com\coding',
          'https://.kimi.com',
          'https://kimi.com.',
          'https://proxy.example.test/team/../admin',
          'https://proxy.example.test/./coding',
          'https://proxy.example.test//coding',
          'https://proxy.example.test/%2e%2e/admin',
          'https://proxy.example.test/%2fadmin',
          'https://proxy.example.test/%5cadmin',
        ]) {
          expect(resolveExternalQuotaUri(kimi, customBaseUrl: bad), isNull, reason: 'Must reject $bad');
        }
        expect(
          resolveExternalQuotaUri(kimi, customBaseUrl: 'https://proxy.example.test:8443/v2').toString(),
          equals('https://proxy.example.test:8443/v2/v1/usages'),
        );

        // P1-3: slow load() completing AFTER upsert() must NOT clobber new entry
        final readGate = Completer<void>();
        final delayedKv = _DelayedReadSecureStore(readGate);
        final racingStore = ExternalQuotaStore(delayedKv);
        addTearDown(racingStore.dispose);
        final loadFuture = racingStore.load();
        await racingStore.upsert(const ExternalQuotaConfig(
          id: 'added_mid_load',
          providerId: 'kimi_coding',
          apiKey: 'sk-fresh',
        ));
        readGate.complete();
        await loadFuture;
        expect(racingStore.entries.map((e) => e.id), equals(['added_mid_load']));

        // P3-3a: DemoKiteonClient.getUsage enforces _requireConnected()
        final demoId = await generateIdentityKeyPair();
        final demoClient = DemoKiteonClient(KiteonClientOptions(
          url: 'ws://127.0.0.1:8765/ws',
          clientId: 'demo-test',
          clientIdentity: demoId,
          pinnedDaemonIdentityPub: demoId.publicKeyBase64Url,
        ));
        addTearDown(demoClient.dispose);
        await expectLater(
          demoClient.getUsage(),
          throwsA(isA<KiteonClientException>().having((e) => e.code, 'code', 'NOT_CONNECTED')),
        );

        // P1-2 & P2-1 & P2-3 & P2-4: in-flight fetchAll cannot resurrect deleted card;
        // disconnect clears usageSnapshot; editing unknown providerId never throws Dropdown assertion
        final fetchGate = Completer<void>();
        final extStore = ExternalQuotaStore(InMemoryKeyValueStore());
        await extStore.load();
        await extStore.upsert(const ExternalQuotaConfig(
          id: 'inflight_k1',
          providerId: 'kimi_coding',
          apiKey: 'sk-inflight',
          label: 'SlowAcct',
        ));
        await extStore.upsert(const ExternalQuotaConfig(
          id: 'legacy_unknown',
          providerId: 'removed_legacy_provider',
          apiKey: 'sk-legacy',
          label: 'Old',
          enabled: false,
        ));
        addTearDown(extStore.dispose);

        var extCalls = 0;
        final slowClient = ExternalQuotaClient(
          httpGet: (uri, headers) async {
            extCalls += 1;
            await fetchGate.future;
            return (
              statusCode: 200,
              body: jsonEncode({
                'usages': {
                  'limit_5h': {'used_ratio': 0.2},
                },
              }),
            );
          },
        );

        final ctrl = SessionController(hostStore: HostStore(InMemoryKeyValueStore()));
        await ctrl.enterDemoMode();
        addTearDown(ctrl.dispose);

        await tester.pumpWidget(
          KiteonApp(
            controller: ctrl,
            externalQuotaStore: extStore,
            externalQuotaClient: slowClient,
          ),
        );
        await tester.pumpAndSettle();

        // Open UsageQuickSheet -> starts in-flight fetchAll for inflight_k1
        await tester.tap(find.byKey(const Key('usage_quick_entry_btn')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(extCalls, equals(1));
        expect(ctrl.usageSnapshot, isNotNull);

        // While HTTP call is still pending, open Customize, delete inflight_k1, and test editing unknown providerId
        await tester.tap(find.byKey(const Key('usage_customize_btn')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tap(find.byKey(const Key('usage_ext_delete_inflight_k1')));
        await tester.pump();

        // P2-4: Edit entry with unrecognized providerId -> opens dialog cleanly with zero assertion
        await tester.tap(find.byKey(const Key('usage_ext_edit_legacy_unknown')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.byKey(const Key('usage_ext_provider_dropdown')), findsOneWidget);
        expect(tester.takeException(), isNull);
        Navigator.of(tester.element(find.byKey(const Key('usage_ext_save_btn')))).pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        // Leave Customize and NOW complete the old slow HTTP response -> must NOT resurrect deleted card!
        await tester.tap(find.byKey(const Key('usage_customize_btn')));
        await tester.pump();
        fetchGate.complete();
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('usage_external_card_inflight_k1')), findsNothing);

        // P2-3: disconnect() clears usageSnapshot cleanly
        await ctrl.disconnect();
        expect(ctrl.usageSnapshot, isNull);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('UsageQuickSheet brand marks & period coloring', () {
    test('classifyQuotaWindow prefers duration, then id tokens, then label hints', () {
      // Upstream-reported duration always wins.
      expect(classifyQuotaWindow(id: 'w', label: 'Anything', durationSeconds: 18000), QuotaPeriod.short);
      expect(classifyQuotaWindow(id: 'monthly', label: 'Anything', durationSeconds: 604800), QuotaPeriod.weekly);
      expect(classifyQuotaWindow(id: '5h', label: 'Anything', durationSeconds: 2592000), QuotaPeriod.monthly);
      expect(classifyQuotaWindow(id: '5h', label: 'Anything', durationSeconds: 55 * 86400), QuotaPeriod.other);

      // Id fallback for daemons that do not forward the duration.
      for (final (id, expected) in const [
        ('five-hour', QuotaPeriod.short),
        ('gemini-5h', QuotaPeriod.short),
        ('3p-5h', QuotaPeriod.short),
        ('rolling', QuotaPeriod.short),
        ('seven-day', QuotaPeriod.weekly),
        ('3p-weekly', QuotaPeriod.weekly),
        ('weekly', QuotaPeriod.weekly),
        ('monthly', QuotaPeriod.monthly),
      ]) {
        expect(classifyQuotaWindow(id: id, label: 'Limit'), expected, reason: 'id "$id"');
      }

      // Label fallback for opaque ids (older daemons / unknown sources).
      for (final (label, expected) in const [
        ('5 hours', QuotaPeriod.short),
        ('5h Window', QuotaPeriod.short),
        ('5 小时窗口', QuotaPeriod.short),
        ('5 小时滚动', QuotaPeriod.short),
        ('7 days', QuotaPeriod.weekly),
        ('每周额度', QuotaPeriod.weekly),
        ('Monthly', QuotaPeriod.monthly),
        ('每月额度', QuotaPeriod.monthly),
        ('本期额度', QuotaPeriod.other),
        ('Usage limit', QuotaPeriod.other),
      ]) {
        expect(classifyQuotaWindow(id: 'win_0', label: label), expected, reason: 'label "$label"');
      }
      expect(classifyQuotaWindow(id: '', label: ''), QuotaPeriod.other);
      // A non-positive duration is not trusted and falls through to the id.
      expect(classifyQuotaWindow(id: '5h', label: 'Anything', durationSeconds: 0), QuotaPeriod.short);
    });

    testWidgets('provider cards show the concrete provider mark and color bars by window period',
        (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final prefs = UiPrefsController(InMemoryBlobStore());
      addTearDown(prefs.dispose);
      final hostStore = HostStore(InMemoryKeyValueStore());
      await hostStore.saveHost(const HostProfile(
        daemonId: 'd1',
        daemonName: 'Test Host',
        url: 'ws://127.0.0.1:47821',
        daemonIdentityPub: 'pub1',
        addedAt: 1,
      ));
      final controller = SessionController(
        hostStore: hostStore,
        clientFactory: (opts) => _UsageProvidersDemoClient(opts),
      );
      addTearDown(controller.dispose);
      await controller.initialize(autoConnect: true);

      await tester.pumpWidget(
        MaterialApp(
          theme: KiteonTheme.light(),
          home: TaskHomeShell(
            controller: controller,
            strings: const KiteonStrings(false),
            uiPrefs: prefs,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('usage_quick_entry_btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('usage_quick_sheet')), findsOneWidget);

      // Regression: a `zcode` harness hint must not hijack the concrete provider mark.
      String logoOf(String cardId) {
        final svg = tester.widget<SvgPicture>(
          find.descendant(
            of: find.byKey(Key('usage_provider_card_$cardId')),
            matching: find.byType(SvgPicture),
          ),
        );
        return (svg.bytesLoader as SvgAssetLoader).assetName;
      }

      expect(logoOf('kimi_main'), equals('assets/brand_logos/kimi.svg'));
      expect(logoOf('go_main'), equals('assets/brand_logos/opencode.svg'));
      expect(logoOf('agy_main'), equals('assets/brand_logos/googlegemini.svg'));

      // Healthy bars are colored by window period; low remaining still overrides.
      Color barColorOf(String key) => (tester
              .widget<LinearProgressIndicator>(
                find.descendant(
                  of: find.byKey(Key(key)),
                  matching: find.byType(LinearProgressIndicator),
                ),
              )
              .valueColor as AlwaysStoppedAnimation<Color>)
          .value;
      final light = AppThemeSpec.light.colors;

      expect(barColorOf('usage_quota_bar_kimi_main_five-hour'), light.quotaShort);
      expect(barColorOf('usage_quota_bar_kimi_main_seven-day'), light.success);
      expect(barColorOf('usage_quota_bar_go_main_rolling'), light.quotaShort);
      expect(barColorOf('usage_quota_bar_go_main_weekly'), light.success);
      expect(barColorOf('usage_quota_bar_go_main_monthly'), light.quotaMonthly);
      expect(barColorOf('usage_quota_bar_go_main_near-limit'), light.warning);
      expect(barColorOf('usage_quota_bar_go_main_exhausted'), light.destructive);
      expect(barColorOf('usage_quota_bar_agy_main_gemini-5h'), light.quotaShort);
      expect(barColorOf('usage_quota_bar_agy_main_3p-weekly'), light.success);

      // Cards stay single-line and no layout overflow is introduced.
      expect(find.text('Kimi Coding (ZCode)'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_mobile/core/app_lock.dart';
import 'package:kiteon_mobile/state/file_kv_store.dart';
import 'package:kiteon_mobile/state/host_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('dev.kiteon/security MethodChannel', () {
    const channel = MethodChannel('dev.kiteon/security');
    final recordedCalls = <MethodCall>[];

    setUp(() {
      recordedCalls.clear();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (MethodCall call) async {
        recordedCalls.add(call);
        return null;
      });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('AppLockController invokes setScreenSecure on load, enablePin, and disablePin',
        () async {
      final secureStore = InMemoryKeyValueStore();
      final hintStore = InMemoryBlobStore();
      final lock = AppLockController(secureStore, hintStore: hintStore);
      addTearDown(lock.dispose);

      await lock.load();
      await Future<void>.delayed(Duration.zero);
      expect(recordedCalls.length, 1);
      expect(recordedCalls.last.method, 'setScreenSecure');
      expect(recordedCalls.last.arguments, {'secure': false});

      final enabled = await lock.enablePin('2580');
      expect(enabled, isTrue);
      await Future<void>.delayed(Duration.zero);
      expect(recordedCalls.length, 2);
      expect(recordedCalls.last.method, 'setScreenSecure');
      expect(recordedCalls.last.arguments, {'secure': true});

      // Simulate cold restart with persisted PIN record: load() must re-enable FLAG_SECURE.
      final coldRestartLock = AppLockController(secureStore, hintStore: hintStore);
      addTearDown(coldRestartLock.dispose);
      await coldRestartLock.load();
      await Future<void>.delayed(Duration.zero);
      expect(coldRestartLock.isEnabled, isTrue);
      expect(coldRestartLock.isLocked, isTrue);
      expect(recordedCalls.length, 3);
      expect(recordedCalls.last.method, 'setScreenSecure');
      expect(recordedCalls.last.arguments, {'secure': true});

      final disabled = await lock.disablePin('2580');
      expect(disabled, isTrue);
      await Future<void>.delayed(Duration.zero);
      expect(recordedCalls.length, 4);
      expect(recordedCalls.last.method, 'setScreenSecure');
      expect(recordedCalls.last.arguments, {'secure': false});
    });
  });

  group('Android security & native structural checks', () {
    test('data_extraction_rules.xml excludes sensitive domains from both cloud-backup and device-transfer',
        () {
      final xml = File('android/app/src/main/res/xml/data_extraction_rules.xml')
          .readAsStringSync();
      final cloudMatch =
          RegExp(r'<cloud-backup>([\s\S]*?)</cloud-backup>').firstMatch(xml);
      final d2dMatch =
          RegExp(r'<device-transfer>([\s\S]*?)</device-transfer>').firstMatch(xml);
      expect(cloudMatch, isNotNull);
      expect(d2dMatch, isNotNull);

      final cloudBlock = cloudMatch!.group(1)!;
      final d2dBlock = d2dMatch!.group(1)!;
      for (final domain in const [
        'sharedpref',
        'root',
        'file',
        'database',
        'device_sharedpref',
        'device_root',
        'device_file',
        'device_database',
      ]) {
        final pattern = RegExp('<exclude\\s+domain="$domain"');
        expect(cloudBlock, contains(pattern),
            reason: 'cloud-backup must exclude domain="$domain"');
        expect(d2dBlock, contains(pattern),
            reason: 'device-transfer must exclude domain="$domain"');
      }
    });

    test('AndroidManifest.xml disables backup and wires data_extraction_rules', () {
      final manifest =
          File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
      expect(manifest, contains('android:allowBackup="false"'));
      expect(manifest, contains('android:fullBackupContent="false"'));
      expect(
        manifest,
        contains('android:dataExtractionRules="@xml/data_extraction_rules"'),
      );
    });

    test('MainActivity.kt persists screenSecureEnabled and restores FLAG_SECURE in onCreate and onResume',
        () {
      final mainKt = File(
        'android/app/src/main/kotlin/dev/kiteon/kiteon_mobile/MainActivity.kt',
      ).readAsStringSync();
      expect(mainKt, contains('getSharedPreferences('));
      expect(mainKt, contains('Context.MODE_PRIVATE'));
      expect(mainKt, contains('override fun onCreate('));
      expect(mainKt, contains('override fun onResume('));
      expect(mainKt, contains('WindowManager.LayoutParams.FLAG_SECURE'));
      expect(mainKt, contains('persistScreenSecure('));
      expect(mainKt, contains('readPersistedScreenSecure()'));
    });

    test('QrScanActivity.kt caps MAX_GALLERY_DECODE_DIM to 1200 and decodes primary pass before compositing',
        () {
      final qrKt = File(
        'android/app/src/main/kotlin/dev/kiteon/kiteon_mobile/QrScanActivity.kt',
      ).readAsStringSync();
      expect(qrKt, contains('MAX_GALLERY_DECODE_DIM = 1200'));
      expect(qrKt, contains('reuseBuffer: IntArray? = null'));
      final primaryCallIdx = qrKt.indexOf('extractPixelsComposited(srcBitmap, null)');
      final whiteCallIdx =
          qrKt.indexOf('extractPixelsComposited(srcBitmap, Color.WHITE');
      expect(primaryCallIdx, greaterThan(0));
      expect(whiteCallIdx, greaterThan(primaryCallIdx));
    });
  });

  group('Dart config & breakpoint hygiene', () {
    test('main.dart enables FlutterCryptography right after WidgetsFlutterBinding.ensureInitialized',
        () {
      final mainDart = File('lib/main.dart').readAsStringSync();
      final initIdx = mainDart.indexOf('WidgetsFlutterBinding.ensureInitialized();');
      final cryptoIdx = mainDart.indexOf('FlutterCryptography.enable();');
      expect(initIdx, greaterThan(0));
      expect(cryptoIdx, greaterThan(initIdx));
    });

    test('backend_capability_card.dart uses kiteonTwoColumnSheetBreakpoint without hardcoded 520.0',
        () {
      final cardDart =
          File('lib/ui/backend_capability_card.dart').readAsStringSync();
      expect(cardDart, contains('kiteonTwoColumnSheetBreakpoint'));
      expect(cardDart, isNot(contains('520.0')));
    });
  });
}

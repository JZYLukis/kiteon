import 'package:cryptography_flutter/cryptography_flutter.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'core/app_lock.dart';
import 'core/external_quota.dart';
import 'notify/notification_service.dart';
import 'state/draft_store.dart';
import 'state/file_kv_store.dart';
import 'state/host_store.dart';
import 'state/local_cache.dart';
import 'state/network_monitor.dart';
import 'state/read_state_store.dart';
import 'state/send_queue_store.dart';
import 'state/session_controller.dart';
import 'state/ui_prefs.dart';
import 'ui/kiteon_app.dart';

void _registerNativeOpenSourceLicenses() {
  LicenseRegistry.addLicense(() async* {
    yield const LicenseEntryWithLineBreaks(
      ['AndroidX CameraX (camera-core, camera-camera2, camera-lifecycle, camera-view)'],
      'Licensed under the Apache License, Version 2.0.\n'
      'Copyright The Android Open Source Project.\n'
      'http://www.apache.org/licenses/LICENSE-2.0',
    );
    yield const LicenseEntryWithLineBreaks(
      ['ZXing Core (com.google.zxing:core)'],
      'Licensed under the Apache License, Version 2.0.\n'
      'Copyright 2007-2024 ZXing authors.\n'
      'http://www.apache.org/licenses/LICENSE-2.0',
    );
    yield const LicenseEntryWithLineBreaks(
      ['Google Tink Android (com.google.crypto.tink:tink-android)'],
      'Licensed under the Apache License, Version 2.0.\n'
      'http://www.apache.org/licenses/LICENSE-2.0',
    );
    yield const LicenseEntryWithLineBreaks(
      ['Gson (com.google.code.gson:gson)'],
      'Licensed under the Apache License, Version 2.0.\n'
      'http://www.apache.org/licenses/LICENSE-2.0',
    );
  });
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  if (!kIsWeb) {
    // Freeze native platform crypto (BoringSSL / CryptoKit) when available.
    // ignore: deprecated_member_use
    FlutterCryptography.enable();
  }
  _registerNativeOpenSourceLicenses();
  final secureStore = FlutterSecureKeyValueStore();
  final blobStore = DirectoryBlobStore();
  final localCache = LocalCache(blobStore);
  final draftStore = DraftStore(blobStore);
  final sendQueueStore = SendQueueStore(blobStore);
  final readStateStore = ThreadReadStore(blobStore);
  final uiPrefs = UiPrefsController(blobStore);
  final appLock = AppLockController(secureStore, hintStore: blobStore);
  final externalQuotaStore = ExternalQuotaStore(secureStore);
  final notifications = NotificationService(FlutterLocalNotificationBackend());
  final networkMonitor = PlatformNetworkMonitor();

  final controller = SessionController(
    hostStore: HostStore(secureStore),
    localCache: localCache,
    draftStore: draftStore,
    sendQueueStore: sendQueueStore,
    readStateStore: readStateStore,
    notificationService: notifications,
    networkMonitor: networkMonitor,
    streamNotifyThrottle: const Duration(milliseconds: 32),
    isAutoDrainEnabled: () => uiPrefs.autoDrainQueue,
  );
  runApp(
    KiteonApp(
      controller: controller,
      uiPrefs: uiPrefs,
      appLock: appLock,
      externalQuotaStore: externalQuotaStore,
      localCache: localCache,
      draftStore: draftStore,
      readStateStore: readStateStore,
      notifications: notifications,
      networkMonitor: networkMonitor,
      autoConnectOnStart: true,
    ),
  );
}

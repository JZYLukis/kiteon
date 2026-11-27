import 'package:flutter/material.dart';

import 'core/app_lock.dart';
import 'notify/notification_service.dart';
import 'state/draft_store.dart';
import 'state/file_kv_store.dart';
import 'state/host_store.dart';
import 'state/local_cache.dart';
import 'state/network_monitor.dart';
import 'state/send_queue_store.dart';
import 'state/session_controller.dart';
import 'state/ui_prefs.dart';
import 'ui/kiteon_app.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  final secureStore = FlutterSecureKeyValueStore();
  final blobStore = DirectoryBlobStore();
  final localCache = LocalCache(blobStore);
  final draftStore = DraftStore(blobStore);
  final sendQueueStore = SendQueueStore(blobStore);
  final uiPrefs = UiPrefsController(blobStore);
  final appLock = AppLockController(secureStore, hintStore: blobStore);
  final notifications = NotificationService(FlutterLocalNotificationBackend());

  final controller = SessionController(
    hostStore: HostStore(secureStore),
    localCache: localCache,
    draftStore: draftStore,
    sendQueueStore: sendQueueStore,
    notificationService: notifications,
    isAutoDrainEnabled: () => uiPrefs.autoDrainQueue,
  );
  runApp(
    KiteonApp(
      controller: controller,
      uiPrefs: uiPrefs,
      appLock: appLock,
      localCache: localCache,
      draftStore: draftStore,
      notifications: notifications,
      networkMonitor: PlatformNetworkMonitor(),
      autoConnectOnStart: true,
    ),
  );
}

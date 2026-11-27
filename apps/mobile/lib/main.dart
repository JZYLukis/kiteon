import 'package:flutter/material.dart';

import 'state/host_store.dart';
import 'state/session_controller.dart';
import 'ui/kiteon_app.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  final controller = SessionController(
    hostStore: HostStore(FlutterSecureKeyValueStore()),
  );
  runApp(KiteonApp(controller: controller, autoConnectOnStart: true));
}

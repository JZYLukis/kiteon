import Flutter
import UIKit
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  static let securityChannelName = "dev.kiteon/security"
  static let screenSecureDefaultsKey = "kiteon.screen_secure_enabled"

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    UNUserNotificationCenter.current().delegate = self
    excludeLocalStateFromBackup()
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let messenger = engineBridge.applicationRegistrar.messenger() as? FlutterBinaryMessenger {
      let channel = FlutterMethodChannel(
        name: AppDelegate.securityChannelName,
        binaryMessenger: messenger
      )
      channel.setMethodCallHandler { call, result in
        if call.method == "setScreenSecure" {
          let args = call.arguments as? [String: Any]
          let secure = args?["secure"] as? Bool ?? false
          UserDefaults.standard.set(secure, forKey: AppDelegate.screenSecureDefaultsKey)
          result(nil)
        } else {
          result(FlutterMethodNotImplemented)
        }
      }
    }
  }

  /// Excludes Kiteon's local SWR cache/drafts/queue directory from iCloud backups (Rule 1).
  private func excludeLocalStateFromBackup() {
    let fm = FileManager.default
    guard let supportDir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
      return
    }
    var stateDir = supportDir.appendingPathComponent("kiteon_state", isDirectory: true)
    try? fm.createDirectory(at: stateDir, withIntermediateDirectories: true)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? stateDir.setResourceValues(values)
  }
}

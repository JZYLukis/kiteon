import Flutter
import UIKit

class SceneDelegate: FlutterSceneDelegate {
  private var privacyOverlay: UIView?

  override func sceneWillResignActive(_ scene: UIScene) {
    super.sceneWillResignActive(scene)
    guard UserDefaults.standard.bool(forKey: AppDelegate.screenSecureDefaultsKey),
          let window = self.window,
          privacyOverlay == nil else {
      return
    }
    let veil = UIView(frame: window.bounds)
    veil.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    veil.backgroundColor = UIColor.systemBackground
    window.addSubview(veil)
    privacyOverlay = veil
  }

  override func sceneDidBecomeActive(_ scene: UIScene) {
    super.sceneDidBecomeActive(scene)
    privacyOverlay?.removeFromSuperview()
    privacyOverlay = nil
  }
}

import Flutter
import UIKit

class SceneDelegate: FlutterSceneDelegate {
  override func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
    if let url = URLContexts.first?.url,
       let tid = AppDelegate.parseTerminalDeepLink(url: url),
       let appDelegate = UIApplication.shared.delegate as? AppDelegate {
      appDelegate.deliverTerminalDeepLink(tid)
    }
    super.scene(scene, openURLContexts: URLContexts)
  }

  override func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    if let url = connectionOptions.urlContexts.first?.url,
       let tid = AppDelegate.parseTerminalDeepLink(url: url),
       let appDelegate = UIApplication.shared.delegate as? AppDelegate {
      appDelegate.deliverTerminalDeepLink(tid)
    }
    super.scene(scene, willConnectTo: session, options: connectionOptions)
  }
}

import Flutter
import UIKit

class SceneDelegate: FlutterSceneDelegate {
  override func scene(_ scene: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
    if let url = contexts.first?.url, url.scheme == "com.jamscan.spotify", url.host == "callback" {
      StreamingChannel.channel?.invokeMethod("spotifyCallback", arguments: url.absoluteString)
      return
    }
    super.scene(scene, openURLContexts: contexts)
  }
}

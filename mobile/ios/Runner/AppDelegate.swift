import AVFoundation
import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "JamscanStreaming") {
      StreamingChannel.register(messenger: registrar.messenger())
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "JamscanVideo") {
      VideoFramesChannel.register(messenger: registrar.messenger())
    }
  }
}

enum StreamingChannel {
  static var channel: FlutterMethodChannel?

  static func register(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "jamscan/streaming", binaryMessenger: messenger)
    channel?.setMethodCallHandler { call, result in
      guard call.method == "open" else { return result(FlutterMethodNotImplemented) }
      guard let text = call.arguments as? String, let url = URL(string: text),
            url.scheme == "https", url.user == nil, url.password == nil, url.port == nil,
            let host = url.host,
            ["music.apple.com", "open.spotify.com", "accounts.spotify.com"].contains(host)
      else { return result(false) }
      UIApplication.shared.open(url, options: [:]) { opened in result(opened) }
    }
  }
}

/// Video import: reads exact frames from a video file and keeps the screen
/// awake (`jamscan/video`, see lib/services/video_frames.dart).
enum VideoFramesChannel {
  private static let queue = DispatchQueue(label: "jamscan.video", qos: .userInitiated)

  static func register(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "jamscan/video", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      let args = call.arguments as? [String: Any] ?? [:]
      switch call.method {
      case "duration":
        guard let path = args["path"] as? String else { return result(nil) }
        queue.async {
          let ms = duration(path: path)
          DispatchQueue.main.async { result(ms) }
        }
      case "frameAt":
        guard let path = args["path"] as? String,
              let ms = args["ms"] as? Int,
              let maxSide = args["maxSide"] as? Int
        else { return result(nil) }
        queue.async {
          let data = frame(path: path, ms: ms, maxSide: maxSide)
          DispatchQueue.main.async {
            result(data.map { FlutterStandardTypedData(bytes: $0) })
          }
        }
      case "keepAwake":
        UIApplication.shared.isIdleTimerDisabled = (args["on"] as? Bool) ?? false
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private static func duration(path: String) -> Int? {
    let asset = AVURLAsset(url: URL(fileURLWithPath: path))
    guard !asset.tracks(withMediaType: .video).isEmpty else { return nil }
    let seconds = CMTimeGetSeconds(asset.duration)
    guard seconds.isFinite, seconds > 0 else { return nil }
    return Int((seconds * 1000).rounded())
  }

  private static func frame(path: String, ms: Int, maxSide: Int) -> Data? {
    let asset = AVURLAsset(url: URL(fileURLWithPath: path))
    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
    generator.maximumSize = CGSize(width: maxSide, height: maxSide)
    let time = CMTime(value: CMTimeValue(ms), timescale: 1000)
    guard let image = try? generator.copyCGImage(at: time, actualTime: nil) else {
      return nil
    }
    return UIImage(cgImage: image).jpegData(compressionQuality: 0.9)
  }
}

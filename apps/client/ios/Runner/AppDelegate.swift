import Flutter
import UIKit
import AVKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var appearanceChannel: FlutterMethodChannel?
  private var artworkChannel: FlutterMethodChannel?
  private var shareChannel: FlutterMethodChannel?
  private var remoteTransferChannel: FlutterMethodChannel?
  private let remoteTransfer = RemoteTransferBackground()
  private var cameraBridge: CameraBridge?
  private var sharing = false
  private var transparencyObserver: NSObjectProtocol?
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    guard let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "HyperstreamAppearance") else { return }
    registrar.register(HyperstreamRouteFactory(messenger: registrar.messenger()), withId: "dev.hyperstream/audio_route_picker")
    registrar.register(HyperstreamBroadcastFactory(), withId: "dev.hyperstream/broadcast_picker")
    let audioPlugin = engineBridge.pluginRegistry.valuePublished(byPlugin: "JustAudioPlugin") as? JustAudioPlugin
    cameraBridge = CameraBridge(messenger: registrar.messenger(), textures: registrar.textures()) { [weak audioPlugin] in
      audioPlugin?.hyperstreamPlayer()
    }
    let remote = FlutterMethodChannel(name: "dev.hyperstream/remote_transfer", binaryMessenger: registrar.messenger())
    remoteTransferChannel = remote
    remoteTransfer.onExpired = { [weak self] token in
      self?.remoteTransferChannel?.invokeMethod("expired", arguments: token)
    }
    remote.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(nil); return }
      if call.method == "prepareDirectory", let path = call.arguments as? String {
        do {
          try RemoteTransferBackground.prepareDirectory(path: path)
          result(nil)
        } catch {
          result(FlutterError(code: "file_protection", message: "Could not prepare background audio storage.", details: nil))
        }
        return
      }
      guard let args = call.arguments as? [String: Any], let token = args["token"] as? String else {
        result(FlutterError(code: "invalid_transfer", message: "The transfer is unavailable.", details: nil))
        return
      }
      switch call.method {
      case "begin":
        self.remoteTransfer.begin(token: token, continued: args["continued"] as? Bool ?? false) { result($0) }
      case "notifyResult":
        self.remoteTransfer.notifyResult(token: token, success: args["success"] as? Bool ?? false) { result($0) }
      case "update":
        if let completed = args["completed"] as? NSNumber, let total = args["total"] as? NSNumber,
           let stage = args["stage"] as? String {
          self.remoteTransfer.update(token: token, completed: completed.int64Value, total: total.int64Value, stage: stage)
        }
        result(nil)
      case "finish":
        self.remoteTransfer.finish(token: token, success: args["success"] as? Bool ?? false)
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    let artwork = FlutterMethodChannel(name: "dev.hyperstream/system_artwork", binaryMessenger: registrar.messenger())
    artworkChannel = artwork
    artwork.setMethodCallHandler { call, result in
      guard call.method == "decodePNG" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard let bytes = call.arguments as? FlutterStandardTypedData else {
        result(nil)
        return
      }
      let input = bytes.data
      DispatchQueue.global(qos: .utility).async {
        let png = autoreleasepool { SystemArtwork.pngData(input) }
        DispatchQueue.main.async {
          result(png.map { FlutterStandardTypedData(bytes: $0) })
        }
      }
    }
    let share = FlutterMethodChannel(name: "dev.hyperstream/share", binaryMessenger: registrar.messenger())
    shareChannel = share
    share.setMethodCallHandler { [weak self] call, result in
      guard call.method == "shareFile" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard let self, !self.sharing else {
        result(FlutterError(code: "busy", message: "Sharing is already open.", details: nil))
        return
      }
      guard let path = call.arguments as? String,
            let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
        result(FlutterError(code: "invalid_file", message: "The audio file is unavailable.", details: nil))
        return
      }
      let file = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
      let root = cache.appendingPathComponent("hyperstream-share", isDirectory: true)
        .standardizedFileURL.resolvingSymlinksInPath()
      let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
      guard file.path.hasPrefix(root.path + "/"),
            values?.isRegularFile == true, (values?.fileSize ?? 0) > 0 else {
        result(FlutterError(code: "invalid_file", message: "The audio file is unavailable.", details: nil))
        return
      }
      guard var presenter = UIApplication.shared.connectedScenes
        .compactMap({ $0 as? UIWindowScene })
        .filter({ $0.activationState == .foregroundActive })
        .flatMap({ $0.windows }).first(where: { $0.isKeyWindow })?.rootViewController else {
        result(FlutterError(code: "unavailable", message: "Share is unavailable.", details: nil))
        return
      }
      while let presented = presenter.presentedViewController { presenter = presented }
      guard !(presenter is UIActivityViewController), !presenter.isBeingDismissed else {
        result(FlutterError(code: "busy", message: "Another sheet is closing. Try again.", details: nil))
        return
      }
      // Supply actual bytes for data consumers and a copy for file consumers.
      // dataTypeIdentifierForActivityType must not mislabel a URL as audio data.
      let configuration = UIActivityItemsConfiguration(itemProviders: [AudioShareProvider.make(file: file)])
      let controller = UIActivityViewController(activityItemsConfiguration: configuration)
      self.sharing = true
      controller.completionWithItemsHandler = { [weak self] _, completed, _, error in
        self?.sharing = false
        if error != nil {
          result(FlutterError(code: "share_failed", message: "Audio sharing could not finish.", details: nil))
        } else {
          result(completed)
        }
      }
      // Xcode 26 can expose this controller on iPhone too. Only iPad should
      // enter the anchored popover presentation path.
      if UIDevice.current.userInterfaceIdiom == .pad,
         let popover = controller.popoverPresentationController {
        popover.sourceView = presenter.view
        popover.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 1, height: 1)
        popover.permittedArrowDirections = []
      }
      presenter.present(controller, animated: true)
    }
    let channel = FlutterMethodChannel(name: "dev.hyperstream/appearance", binaryMessenger: registrar.messenger())
    appearanceChannel = channel
    channel.setMethodCallHandler { call, result in
      if call.method == "reduceTransparency" {
        result(UIAccessibility.isReduceTransparencyEnabled)
      } else {
        result(FlutterMethodNotImplemented)
      }
    }
    if let observer = transparencyObserver { NotificationCenter.default.removeObserver(observer) }
    transparencyObserver = NotificationCenter.default.addObserver(
      forName: UIAccessibility.reduceTransparencyStatusDidChangeNotification,
      object: nil, queue: .main
    ) { [weak self] _ in
      self?.appearanceChannel?.invokeMethod("reduceTransparencyChanged", arguments: UIAccessibility.isReduceTransparencyEnabled)
    }
  }

  deinit {
    if let observer = transparencyObserver { NotificationCenter.default.removeObserver(observer) }
  }
}

private class HyperstreamRouteFactory: NSObject, FlutterPlatformViewFactory {
  private let messenger: FlutterBinaryMessenger
  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
    super.init()
  }
  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol { FlutterStandardMessageCodec.sharedInstance() }
  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?) -> FlutterPlatformView {
    HyperstreamRouteView(frame: frame, viewId: viewId, arguments: args, messenger: messenger)
  }
}

private class HyperstreamRouteView: NSObject, FlutterPlatformView {
  private let picker: AVRoutePickerView
  private let channel: FlutterMethodChannel
  init(frame: CGRect, viewId: Int64, arguments: Any?, messenger: FlutterBinaryMessenger) {
    picker = AVRoutePickerView(frame: frame)
    channel = FlutterMethodChannel(name: "dev.hyperstream/audio_route_picker/\(viewId)", binaryMessenger: messenger)
    super.init()
    picker.backgroundColor = .clear
    picker.isOpaque = false
    picker.prioritizesVideoDevices = false
    picker.accessibilityLabel = "Choose audio output"
    apply(arguments as? [String: Any])
    channel.setMethodCallHandler { [weak self] call, result in
      guard call.method == "update" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard let self, let params = call.arguments as? [String: Any] else {
        result(FlutterError(code: "invalid_appearance", message: "The output picker is unavailable.", details: nil))
        return
      }
      self.apply(params)
      result(nil)
    }
  }
  deinit { channel.setMethodCallHandler(nil) }
  func view() -> UIView { picker }
  private func apply(_ params: [String: Any]?) {
    let dark = params?["dark"] as? Bool ?? false
    func color(_ key: String, fallback: UIColor) -> UIColor {
      guard let value = params?[key] as? NSNumber else { return fallback }
      let argb = value.uint32Value
      return UIColor(red: CGFloat((argb >> 16) & 255) / 255,
                     green: CGFloat((argb >> 8) & 255) / 255,
                     blue: CGFloat(argb & 255) / 255,
                     alpha: CGFloat((argb >> 24) & 255) / 255)
    }
    picker.overrideUserInterfaceStyle = dark ? .dark : .light
    picker.tintColor = color("tint", fallback: dark ? .white : .black)
    picker.activeTintColor = color("activeTint", fallback: .systemPurple)
  }
}

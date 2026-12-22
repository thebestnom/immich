import Photos
import PhotosUI
import UIKit
import native_video_player

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // Required for flutter_local_notification
    if #available(iOS 10.0, *) {
      UNUserNotificationCenter.current().delegate = self as UNUserNotificationCenterDelegate
    }

    SwiftNativeVideoPlayerPlugin.cookieStorage = URLSessionManager.cookieStorage
    URLSessionManager.patchBackgroundDownloader()
    BackgroundWorkerApiImpl.registerBackgroundWorkers()

    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let messenger = engineBridge.applicationRegistrar.messenger()
    AppDelegate.registerPlugins(with: engineBridge.pluginRegistry, messenger: messenger)
  }

  public static func registerPlugins(with registry: FlutterPluginRegistry, messenger: FlutterBinaryMessenger) {
    NativeSyncApiImpl.register(with: registry.registrar(forPlugin: NativeSyncApiImpl.name)!)
    PermissionApiSetup.setUp(binaryMessenger: messenger, api: PermissionApiImpl())
    LocalImageApiSetup.setUp(binaryMessenger: messenger, api: LocalImageApiImpl())
    RemoteImageApiSetup.setUp(binaryMessenger: messenger, api: RemoteImageApiImpl())
    BackgroundWorkerFgHostApiSetup.setUp(binaryMessenger: messenger, api: BackgroundWorkerApiImpl())
    ConnectivityApiSetup.setUp(binaryMessenger: messenger, api: ConnectivityApiImpl())
    NetworkApiSetup.setUp(binaryMessenger: messenger, api: NetworkApiImpl())
    registry.registrar(forPlugin: "ImmichLivePhotoPlatformView")?.register(
      ImmichLivePhotoPlatformViewFactory(),
      withId: "immich/live-photo"
    )
  }

  public static func cancelPlugins(with engine: FlutterEngine) {
    (engine.valuePublished(byPlugin: NativeSyncApiImpl.name) as? NativeSyncApiImpl)?.detachFromEngine()
  }
}


private final class ImmichLivePhotoPlatformView: NSObject, FlutterPlatformView {
  private let livePhotoView: PHLivePhotoView
  private var livePhotoRequestID: PHLivePhotoRequestID?

  init(frame: CGRect, arguments: [String: Any]) {
    livePhotoView = PHLivePhotoView(frame: frame)
    super.init()

    livePhotoView.contentMode = .aspectFit
    livePhotoView.backgroundColor = .clear
    livePhotoView.isUserInteractionEnabled = false
    livePhotoView.isMuted = true
    livePhotoView.playbackGestureRecognizer.isEnabled = false
    livePhotoView.autoresizingMask = [.flexibleWidth, .flexibleHeight]

    guard
      let imagePath = arguments["imagePath"] as? String,
      let videoPath = arguments["videoPath"] as? String
    else {
      return
    }

    let imageURL = URL(fileURLWithPath: imagePath)
    let videoURL = URL(fileURLWithPath: videoPath)
    let placeholder = UIImage(contentsOfFile: imagePath)
    let targetSize = PHImageManagerMaximumSize

    livePhotoRequestID = PHLivePhoto.request(
      withResourceFileURLs: [imageURL, videoURL],
      placeholderImage: placeholder,
      targetSize: targetSize,
      contentMode: .aspectFit
    ) { [weak self] livePhoto, info in
      guard
        let self,
        let livePhoto,
        (info[PHLivePhotoInfoIsDegradedKey] as? Bool) != true
      else {
        return
      }

      DispatchQueue.main.async {
        guard self.livePhotoView.livePhoto == nil else {
          return
        }
        self.livePhotoView.livePhoto = livePhoto
        self.livePhotoView.startPlayback(with: .full)
      }
    }
  }

  func view() -> UIView {
    livePhotoView
  }

  deinit {
    if let requestID = livePhotoRequestID {
      PHLivePhoto.cancelRequest(withRequestID: requestID)
    }
    livePhotoView.stopPlayback()
  }
}

private final class ImmichLivePhotoPlatformViewFactory: NSObject, FlutterPlatformViewFactory {
  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }

  func create(
    withFrame frame: CGRect,
    viewIdentifier viewId: Int64,
    arguments args: Any?
  ) -> FlutterPlatformView {
    ImmichLivePhotoPlatformView(frame: frame, arguments: args as? [String: Any] ?? [:])
  }
}

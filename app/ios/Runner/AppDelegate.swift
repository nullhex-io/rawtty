#if canImport(ActivityKit)
import ActivityKit
#endif
import AVFoundation
import CryptoKit
import Flutter
import PhotosUI
import SafariServices
import Security
import UIKit
import UniformTypeIdentifiers
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  /// The session a tap names: `terminal_id`, and `host_id` when it is known.
  typealias TerminalLink = [String: String]

  private static let pushChannelName = "io.nullhex.rawtty/push"
  private static let vaultChannelName = "io.nullhex.rawtty/vault"
  private static let pushKeychainService = "io.nullhex.rawtty.push"
  // Dedicated non-shared Keychain service for SSH private keys (isolated from NSE).
  private static let sshKeychainService = "io.nullhex.rawtty.ssh"
  private static let privKeyAccount = "device_x25519_privkey"
  private static let deviceIdAccount = "device_id"

  private var pushChannel: FlutterMethodChannel?
  private var vaultChannel: FlutterMethodChannel?
  private var apnsTokenHex: String?
  private var pendingLink: TerminalLink?
  private var dartPushReady = false
  private var activePhotoPickerDelegate: RawttyPhotoPickerDelegate?
  private var activeFilePickerDelegate: RawttyFilePickerDelegate?
  private var hostPage: RawttyHostPage?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    try? FileManager.default.removeItem(at: Self.shareFolder)
    UNUserNotificationCenter.current().delegate = self
    UNUserNotificationCenter.current().getNotificationSettings { settings in
      if settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional {
        DispatchQueue.main.async {
          application.registerForRemoteNotifications()
        }
      }
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)

    let messenger = engineBridge.applicationRegistrar.messenger()

    let pChannel = FlutterMethodChannel(name: Self.pushChannelName, binaryMessenger: messenger)
    self.pushChannel = pChannel
    pChannel.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(FlutterError(code: "UNAVAILABLE", message: "AppDelegate released", details: nil))
        return
      }
      switch call.method {
      case "ensurePushIdentity":
        switch self.ensurePushIdentity() {
        case .success(let dict):
          result(dict)
        case .failure(let err):
          result(FlutterError(code: "KEYCHAIN_ERROR", message: err.localizedDescription, details: nil))
        }
      case "requestPushPermission":
        self.requestPushPermission(result: result)
      case "getInitialTerminalId":
        self.dartPushReady = true
        let link = self.pendingLink
        self.pendingLink = nil
        result(link)
      case "updateLiveActivity":
        let args = call.arguments as? [String: Any] ?? [:]
        self.handleUpdateLiveActivity(args: args, result: result)
      case "endLiveActivity":
        let args = call.arguments as? [String: Any] ?? [:]
        self.handleEndLiveActivity(args: args, result: result)
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    let vChannel = FlutterMethodChannel(name: Self.vaultChannelName, binaryMessenger: messenger)
    self.vaultChannel = vChannel
    vChannel.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(FlutterError(code: "UNAVAILABLE", message: "AppDelegate released", details: nil))
        return
      }
      self.handleVaultCall(call, result: result)
    }
  }

  // MARK: - Vault & Native QR Scanner Channel

  private func handleVaultCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    switch call.method {
    case "getAppSupportDir":
      do {
        let base = try FileManager.default.url(
          for: .applicationSupportDirectory,
          in: .userDomainMask,
          appropriateFor: nil,
          create: true
        )
        let dir = base.appendingPathComponent("rawtty", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        result(dir.path)
      } catch {
        result(FlutterError(code: "FS_ERROR", message: error.localizedDescription, details: nil))
      }
    case "excludeFromBackup":
      guard let path = args?["path"] as? String, !path.isEmpty else {
        result(false)
        return
      }
      var url = URL(fileURLWithPath: path)
      var rv = URLResourceValues()
      rv.isExcludedFromBackup = true
      do {
        try url.setResourceValues(rv)
        result(true)
      } catch {
        result(false)
      }
    case "putSecret":
      guard let keyRef = args?["keyRef"] as? String, !keyRef.isEmpty,
            let value = args?["value"] as? String else {
        result(FlutterError(code: "BAD_ARGS", message: "keyRef and value required", details: nil))
        return
      }
      let st = writeSshKeychain(account: keyRef, value: value)
      if st == errSecSuccess {
        result(true)
      } else {
        result(FlutterError(code: "KEYCHAIN_WRITE", message: "OSStatus \(st)", details: nil))
      }
    case "getSecret":
      guard let keyRef = args?["keyRef"] as? String, !keyRef.isEmpty else {
        result(nil)
        return
      }
      switch readSshKeychain(account: keyRef) {
      case .found(let s): result(s)
      case .notFound: result(nil)
      case .failed(let st):
        result(FlutterError(code: "KEYCHAIN_READ", message: "OSStatus \(st)", details: nil))
      }
    case "hasSecret":
      guard let keyRef = args?["keyRef"] as? String, !keyRef.isEmpty else {
        result(false)
        return
      }
      if case .found(let s) = readSshKeychain(account: keyRef), !s.isEmpty {
        result(true)
      } else {
        result(false)
      }
    case "deleteSecret":
      guard let keyRef = args?["keyRef"] as? String, !keyRef.isEmpty else {
        result(true)
        return
      }
      let q: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: Self.sshKeychainService,
        kSecAttrAccount as String: keyRef,
        kSecAttrAccessGroup as String: appPrivateAccessGroup(),
      ]
      let st = SecItemDelete(q as CFDictionary)
      if st == errSecSuccess || st == errSecItemNotFound {
        result(true)
      } else {
        result(FlutterError(code: "KEYCHAIN_DELETE", message: "OSStatus \(st)", details: nil))
      }
    case "purgeAllSecrets":
      let q: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: Self.sshKeychainService,
        kSecAttrAccessGroup as String: appPrivateAccessGroup(),
      ]
      SecItemDelete(q as CFDictionary)
      result(true)
    case "scanQrCode":
      presentNativeQrScanner(result: result)
    case "getClipboardImage":
      readClipboardImage(result: result)
    case "pickImage":
      presentNativePhotoPicker(result: result)
    case "pickFile":
      presentNativeFilePicker(result: result)
    case "shareFile":
      guard let name = args?["name"] as? String, !name.isEmpty,
            let bytes = args?["bytes"] as? FlutterStandardTypedData else {
        result(FlutterError(code: "BAD_ARGS", message: "name and bytes required", details: nil))
        return
      }
      presentShareSheet(name: name, data: bytes.data, result: result)
    case "setKeepScreenOn":
      UIApplication.shared.isIdleTimerDisabled = (args?["on"] as? Bool) ?? false
      result(nil)
    case "openExternalUrl":
      guard let raw = args?["url"] as? String,
            let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
            let scheme = url.scheme?.lowercased(),
            (scheme == "http" || scheme == "https"),
            url.host != nil else {
        result(false)
        return
      }
      DispatchQueue.main.async {
        UIApplication.shared.open(url, options: [:]) { opened in
          result(opened)
        }
      }
    case "openHostPage":
      guard UIApplication.shared.applicationState != .background else {
        result(true)
        return
      }
      guard let raw = args?["url"] as? String, let url = URL(string: raw),
            let rootVc = topViewController() else {
        result(FlutterError(code: "NO_UI", message: "The page could not be shown", details: nil))
        return
      }
      let page = RawttyHostPage(url: url) { [weak self] leftApp in
        self?.hostPage = nil
        result(leftApp)
      }
      hostPage = page
      rootVc.present(page.safari, animated: true)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// Holds the one file being shared.
  private static let shareFolder = FileManager.default.temporaryDirectory
    .appendingPathComponent("share", isDirectory: true)

  private func presentShareSheet(name: String, data: Data, result: @escaping FlutterResult) {
    guard let top = topViewController() else {
      result(FlutterError(code: "NO_UI", message: "No active view controller", details: nil))
      return
    }
    // A second tap while the sheet opens: its file is still needed.
    if top is UIActivityViewController {
      result(nil)
      return
    }
    let files = FileManager.default
    let url = Self.shareFolder.appendingPathComponent(name, isDirectory: false)
    do {
      try? files.removeItem(at: Self.shareFolder)
      try files.createDirectory(at: Self.shareFolder, withIntermediateDirectories: true)
      try data.write(to: url)
    } catch {
      result(FlutterError(code: "SHARE_FAILED", message: error.localizedDescription, details: nil))
      return
    }
    let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
    // Backing out of one app's own screen returns to the sheet, which still needs the file.
    sheet.completionWithItemsHandler = { activity, completed, _, _ in
      if completed || activity == nil {
        try? FileManager.default.removeItem(at: Self.shareFolder)
      }
    }
    // Without a source UIKit throws where it shows the sheet as a popover.
    if let popover = sheet.popoverPresentationController {
      popover.sourceView = top.view
      popover.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 0, height: 0)
      popover.permittedArrowDirections = []
    }
    top.present(sheet, animated: true)
    result(nil)
  }

  private func appPrivateAccessGroup() -> String {
    let prefix = (Bundle.main.object(forInfoDictionaryKey: "AppIdentifierPrefix") as? String)
      ?? "6V5RB8BBLZ."
    return "\(prefix)io.nullhex.rawtty"
  }

  private func readSshKeychain(account: String) -> KeychainReadResult {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: Self.sshKeychainService,
      kSecAttrAccount as String: account,
      kSecAttrAccessGroup as String: appPrivateAccessGroup(),
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var item: AnyObject?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    if status == errSecItemNotFound { return .notFound }
    guard status == errSecSuccess, let data = item as? Data,
          let str = String(data: data, encoding: .utf8) else {
      return .failed(status)
    }
    return .found(str)
  }

  private func writeSshKeychain(account: String, value: String) -> OSStatus {
    guard let data = value.data(using: .utf8) else { return errSecParam }
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: Self.sshKeychainService,
      kSecAttrAccount as String: account,
      kSecAttrAccessGroup as String: appPrivateAccessGroup(),
    ]
    let attrs: [String: Any] = [
      kSecValueData as String: data,
      // Foreground SSH keys stay device-bound, unlocked-only, and strictly isolated from NSE.
      kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
    ]
    let updateStatus = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
    if updateStatus == errSecItemNotFound {
      var add = query
      for (k, v) in attrs { add[k] = v }
      return SecItemAdd(add as CFDictionary, nil)
    }
    return updateStatus
  }

  private func presentNativeQrScanner(result: @escaping FlutterResult) {
    DispatchQueue.main.async {
      let authStatus = AVCaptureDevice.authorizationStatus(for: .video)
      if authStatus == .denied || authStatus == .restricted {
        result(
          FlutterError(
            code: "CAMERA_DENIED",
            message: "Camera access denied. Enable camera permission for rawtty in iOS Settings.",
            details: nil
          )
        )
        return
      }
      guard let rootVc = self.topViewController() else {
        result(FlutterError(code: "NO_UI", message: "No active view controller", details: nil))
        return
      }
      let scanner = RawttyQrScannerViewController { scanned, denied in
        if denied {
          result(
            FlutterError(
              code: "CAMERA_DENIED",
              message: "Camera access denied or unavailable.",
              details: nil
            )
          )
        } else {
          result(scanned)
        }
      }
      scanner.modalPresentationStyle = .fullScreen
      rootVc.present(scanner, animated: true)
    }
  }

  private func readClipboardImage(result: @escaping FlutterResult) {
    DispatchQueue.main.async {
      let pb = UIPasteboard.general
      // Check `hasImages` first so plain-text pastes never trigger an iOS paste prompt.
      guard pb.hasImages else {
        result(nil)
        return
      }
      let pngData = pb.data(forPasteboardType: UTType.png.identifier)
      let jpgData = pngData == nil ? pb.data(forPasteboardType: UTType.jpeg.identifier) : nil
      let rawData = pngData ?? jpgData
      let extHint: String? = pngData != nil ? "png" : (jpgData != nil ? "jpg" : nil)
      let fallbackImage: UIImage? = rawData == nil ? pb.image : nil

      DispatchQueue.global(qos: .userInitiated).async {
        let normalized = Self.normalizeImageForUpload(
          rawData: rawData,
          fallbackImage: fallbackImage,
          preferredStem: "paste",
          preferredExt: extHint
        )
        DispatchQueue.main.async {
          guard let normalized else {
            result(
              FlutterError(
                code: "IMAGE_DECODE_FAILED",
                message: "Clipboard image could not be decoded or exceeds 8 MiB limit",
                details: nil
              )
            )
            return
          }
          result([
            "name": normalized.name,
            "bytes": FlutterStandardTypedData(bytes: normalized.data),
          ])
        }
      }
    }
  }

  private func presentNativePhotoPicker(result: @escaping FlutterResult) {
    DispatchQueue.main.async {
      if self.activePhotoPickerDelegate != nil {
        result(FlutterError(code: "BUSY", message: "Photo picker already open", details: nil))
        return
      }
      guard let rootVc = self.topViewController() else {
        result(FlutterError(code: "NO_UI", message: "No active view controller", details: nil))
        return
      }
      var config = PHPickerConfiguration()
      config.filter = .images
      config.selectionLimit = 1
      config.preferredAssetRepresentationMode = .compatible

      let picker = PHPickerViewController(configuration: config)
      let delegate = RawttyPhotoPickerDelegate { [weak self] payload, errMsg in
        self?.activePhotoPickerDelegate = nil
        if let errMsg {
          result(FlutterError(code: "IMAGE_PICK_FAILED", message: errMsg, details: nil))
        } else if let payload {
          result([
            "name": payload.name,
            "bytes": FlutterStandardTypedData(bytes: payload.data),
          ])
        } else {
          result(nil)
        }
      }
      self.activePhotoPickerDelegate = delegate
      picker.delegate = delegate
      picker.presentationController?.delegate = delegate
      rootVc.present(picker, animated: true)
    }
  }

  private func presentNativeFilePicker(result: @escaping FlutterResult) {
    guard activeFilePickerDelegate == nil else {
      result(FlutterError(code: "BUSY", message: "File picker already open", details: nil))
      return
    }
    guard let rootVc = topViewController() else {
      result(FlutterError(code: "NO_UI", message: "No active view controller", details: nil))
      return
    }
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
    let delegate = RawttyFilePickerDelegate { [weak self] picked in
      self?.activeFilePickerDelegate = nil
      switch picked {
      case .success(let file):
        guard let file else { return result(nil) }
        result(["name": file.name, "bytes": FlutterStandardTypedData(bytes: file.data)] as [String: Any])
      case .failure(let error):
        result(
          FlutterError(code: "FILE_PICK_FAILED", message: error.localizedDescription, details: nil))
      }
    }
    activeFilePickerDelegate = delegate
    picker.delegate = delegate
    picker.presentationController?.delegate = delegate
    rootVc.present(picker, animated: true)
  }

  static func normalizeImageForUpload(
    rawData: Data?,
    fallbackImage: UIImage?,
    preferredStem: String,
    preferredExt: String?
  ) -> (name: String, data: Data)? {
    let maxUploadBytes = 6 * 1024 * 1024
    let hardCapBytes = 8 * 1024 * 1024
    let pngMaxBytes = 2 * 1024 * 1024
    let maxDim: CGFloat = 2048.0

    let stem = preferredStem.isEmpty ? "paste" : preferredStem
    let cleanStem = stem.replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "\\", with: "_")

    // Fast path: sniff actual PNG/JPEG magic bytes (never trust UTType hints for HEIC data),
    // upright orientation, <= 4 MiB, and <= 2048px on longest side.
    if let raw = rawData,
       let sniffedExt = Self.sniffPngOrJpegExt(raw),
       raw.count <= 4 * 1024 * 1024,
       let img = UIImage(data: raw),
       img.imageOrientation == .up {
      let pxW = img.size.width * img.scale
      let pxH = img.size.height * img.scale
      if pxW > 0, pxH > 0, max(pxW, pxH) <= maxDim {
        return ("\(cleanStem).\(sniffedExt)", raw)
      }
    }

    guard let source = fallbackImage ?? rawData.flatMap({ UIImage(data: $0) }) else {
      return nil
    }
    let pxW = source.size.width * source.scale
    let pxH = source.size.height * source.scale
    guard pxW > 0, pxH > 0 else { return nil }

    let ratio = min(1.0, maxDim / max(pxW, pxH))
    let targetSize = CGSize(
      width: max(1.0, floor(pxW * ratio)),
      height: max(1.0, floor(pxH * ratio))
    )

    let rendered: UIImage
    if ratio < 1.0 || source.imageOrientation != .up {
      let fmt = UIGraphicsImageRendererFormat()
      fmt.scale = 1.0
      fmt.opaque = false
      rendered = UIGraphicsImageRenderer(size: targetSize, format: fmt).image { _ in
        source.draw(in: CGRect(origin: .zero, size: targetSize))
      }
    } else {
      rendered = source
    }

    // Prefer lossless PNG for crisp screenshots when compact enough; otherwise JPEG.
    if preferredExt != "jpg", let png = rendered.pngData(), png.count <= pngMaxBytes {
      return ("\(cleanStem).png", png)
    }
    if let jpg = rendered.jpegData(compressionQuality: 0.86), jpg.count <= maxUploadBytes {
      return ("\(cleanStem).jpg", jpg)
    }
    if let smaller = rendered.jpegData(compressionQuality: 0.68), smaller.count <= hardCapBytes {
      return ("\(cleanStem).jpg", smaller)
    }
    return nil
  }

  private static func sniffPngOrJpegExt(_ data: Data) -> String? {
    guard data.count >= 4 else { return nil }
    let i0 = data.startIndex
    let b0 = data[i0]
    let b1 = data[data.index(i0, offsetBy: 1)]
    let b2 = data[data.index(i0, offsetBy: 2)]
    let b3 = data[data.index(i0, offsetBy: 3)]
    if b0 == 0x89 && b1 == 0x50 && b2 == 0x4E && b3 == 0x47 {
      return "png"
    }
    if b0 == 0xFF && b1 == 0xD8 && b2 == 0xFF {
      return "jpg"
    }
    return nil
  }

  private func topViewController() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let keyWindow = scenes.flatMap { $0.windows }.first { $0.isKeyWindow }
      ?? scenes.flatMap { $0.windows }.first
    var vc = keyWindow?.rootViewController
    while let presented = vc?.presentedViewController {
      vc = presented
    }
    return vc
  }

  // MARK: - Live Activities (Dynamic Island & Lock Screen)

  /// Kept on every iOS version: the notification extension reads it for the alert itself.
  private func storeShowDetails(_ args: [String: Any]) {
    if let showDetails = args["show_details"] as? Bool {
      RawttyLockScreenPrivacy.setShowDetailsEnabled(showDetails)
    }
  }

  private func handleUpdateLiveActivity(args: [String: Any], result: @escaping FlutterResult) {
    storeShowDetails(args)
    #if canImport(ActivityKit)
    if #available(iOS 16.2, *) {
      RawttyActivityAttributes.setUserEnabled(true)
      let scope = (args["scope"] as? String) ?? "needs_input"
      RawttyActivityAttributes.setScope(scope)
      guard ActivityAuthorizationInfo().areActivitiesEnabled else {
        result(false)
        return
      }
      let hostId = (args["host_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "default"
      let hostName = (args["host_name"] as? String) ?? "rawtty"
      let workingCount = (args["working_count"] as? NSNumber)?.intValue ?? 0
      let blockedCount = (args["blocked_count"] as? NSNumber)?.intValue ?? 0
      let unreadCount = (args["unread_count"] as? NSNumber)?.intValue ?? 0
      let headlineTitle = (args["headline_title"] as? String) ?? hostName
      let headlineStatus = (args["headline_status"] as? String) ?? "working"
      let headlineDetail = (args["headline_detail"] as? String) ?? ""
      let targetTerminalId = (args["target_terminal_id"] as? String) ?? ""
      let shortChipText = (args["short_chip_text"] as? String) ?? "LIVE"

      let state = RawttyActivityAttributes.ContentState(
        hostName: hostName,
        workingCount: workingCount,
        blockedCount: blockedCount,
        unreadCount: unreadCount,
        headlineTitle: headlineTitle,
        headlineStatus: headlineStatus,
        headlineDetail: headlineDetail,
        targetTerminalId: targetTerminalId,
        shortChipText: shortChipText,
        updatedAt: Date(),
        hostId: hostId,
        blockedIds: args["blocked_ids"] as? [String],
        unreadIds: args["unread_ids"] as? [String]
      )
      let content = ActivityContent(
        state: state,
        staleDate: Date().addingTimeInterval(3600)
      )

      Task {
        let existing = Activity<RawttyActivityAttributes>.activities
        var updatedMatching = false
        for act in existing {
          if act.attributes.hostId == hostId && !updatedMatching {
            await act.update(content)
            updatedMatching = true
          } else {
            await act.end(nil, dismissalPolicy: .immediate)
          }
        }
        if !updatedMatching {
          do {
            _ = try Activity.request(
              attributes: RawttyActivityAttributes(hostId: hostId),
              content: content,
              pushType: nil
            )
          } catch {
            DispatchQueue.main.async { result(false) }
            return
          }
        }
        DispatchQueue.main.async { result(true) }
      }
      return
    }
    #endif
    result(false)
  }

  private func handleEndLiveActivity(args: [String: Any], result: @escaping FlutterResult) {
    storeShowDetails(args)
    #if canImport(ActivityKit)
    if #available(iOS 16.2, *) {
      let disabled = (args["disabled"] as? Bool) ?? false
      if let scope = args["scope"] as? String {
        RawttyActivityAttributes.setScope(scope)
      }
      RawttyActivityAttributes.setUserEnabled(!disabled)
      let existing = Activity<RawttyActivityAttributes>.activities
      guard !existing.isEmpty else {
        result(true)
        return
      }
      Task {
        for act in existing {
          await act.end(nil, dismissalPolicy: .immediate)
        }
        DispatchQueue.main.async { result(true) }
      }
      return
    }
    #endif
    result(true)
  }

  // MARK: - APNs & Deep Links

  override func application(
    _ application: UIApplication,
    didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
  ) {
    let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
    apnsTokenHex = hex
    pushChannel?.invokeMethod("onPushToken", arguments: hex)
    super.application(application, didRegisterForRemoteNotificationsWithDeviceToken: deviceToken)
  }

  override func application(
    _ application: UIApplication,
    didFailToRegisterForRemoteNotificationsWithError error: Error
  ) {
    pushChannel?.invokeMethod("onPushError", arguments: error.localizedDescription)
    super.application(application, didFailToRegisterForRemoteNotificationsWithError: error)
  }

  override func application(
    _ app: UIApplication,
    open url: URL,
    options: [UIApplication.OpenURLOptionsKey: Any] = [:]
  ) -> Bool {
    if let link = Self.parseTerminalDeepLink(url: url) {
      deliverTerminalDeepLink(link)
      return true
    }
    return super.application(app, open: url, options: options)
  }

  override func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    completionHandler([.banner, .sound, .list])
  }

  override func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    let userInfo = response.notification.request.content.userInfo
    if let tid = userInfo["terminal_id"] as? String, !tid.isEmpty {
      var link = ["terminal_id": tid]
      if let host = userInfo["host_id"] as? String, !host.isEmpty {
        link["host_id"] = host
      }
      deliverTerminalDeepLink(link)
    }
    completionHandler()
  }

  func deliverTerminalDeepLink(_ link: TerminalLink) {
    if dartPushReady, let channel = pushChannel {
      channel.invokeMethod("onTerminalDeepLink", arguments: link)
    } else {
      pendingLink = link
    }
  }

  static func parseTerminalDeepLink(url: URL) -> TerminalLink? {
    guard url.scheme?.lowercased() == "rawtty",
          url.host?.lowercased() == "terminal" else {
      return nil
    }
    let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    guard !path.isEmpty else { return nil }
    var link = ["terminal_id": path]
    let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
    if let host = query?.first(where: { $0.name == "host" })?.value, !host.isEmpty {
      link["host_id"] = host
    }
    return link
  }

  private func requestPushPermission(result: @escaping FlutterResult) {
    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
      DispatchQueue.main.async {
        if granted {
          UIApplication.shared.registerForRemoteNotifications()
        }
        if let error {
          result(FlutterError(code: "PUSH_AUTH_ERROR", message: error.localizedDescription, details: nil))
        } else {
          result(granted)
        }
      }
    }
  }

  private func sharedAccessGroup() -> String {
    let prefix = (Bundle.main.object(forInfoDictionaryKey: "AppIdentifierPrefix") as? String)
      ?? "6V5RB8BBLZ."
    return "\(prefix)io.nullhex.rawtty.shared"
  }

  private enum KeychainReadResult {
    case found(String)
    case notFound
    case failed(OSStatus)
  }

  private struct KeychainError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
  }

  private func ensurePushIdentity() -> Result<[String: Any], Error> {
    let group = sharedAccessGroup()

    let deviceId: String
    switch readPushKeychain(account: Self.deviceIdAccount, accessGroup: group) {
    case .found(let existingId) where !existingId.isEmpty:
      // Upgrade accessibility attribute on existing M0 items to AfterFirstUnlockThisDeviceOnly.
      _ = writePushKeychain(account: Self.deviceIdAccount, value: existingId, accessGroup: group)
      deviceId = existingId
    case .notFound, .found:
      let fresh = "ios-\(UUID().uuidString.lowercased())"
      let st = writePushKeychain(account: Self.deviceIdAccount, value: fresh, accessGroup: group)
      guard st == errSecSuccess else {
        return .failure(KeychainError(message: "Failed to persist device_id (OSStatus \(st))"))
      }
      deviceId = fresh
    case .failed(let st):
      return .failure(KeychainError(message: "Keychain read device_id failed (OSStatus \(st))"))
    }

    let privKey: Curve25519.KeyAgreement.PrivateKey
    switch readPushKeychain(account: Self.privKeyAccount, accessGroup: group) {
    case .found(let existingPrivB64):
      guard let existingPrivData = Self.decodeBase64URL(existingPrivB64),
            let loaded = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: existingPrivData) else {
        return .failure(KeychainError(message: "Stored push private key is unreadable"))
      }
      _ = writePushKeychain(account: Self.privKeyAccount, value: existingPrivB64, accessGroup: group)
      privKey = loaded
    case .notFound:
      let freshKey = Curve25519.KeyAgreement.PrivateKey()
      let privB64 = Self.encodeBase64URL(freshKey.rawRepresentation)
      let st = writePushKeychain(account: Self.privKeyAccount, value: privB64, accessGroup: group)
      guard st == errSecSuccess else {
        return .failure(KeychainError(message: "Failed to persist push private key (OSStatus \(st))"))
      }
      privKey = freshKey
    case .failed(let st):
      return .failure(KeychainError(message: "Keychain read privkey failed (OSStatus \(st))"))
    }

    let pubB64 = Self.encodeBase64URL(privKey.publicKey.rawRepresentation)
    var out: [String: Any] = [
      "platform": "ios",
      "device_id": deviceId,
      "public_key_b64": pubB64,
    ]
    if let token = apnsTokenHex {
      out["push_token"] = token
    }
    return .success(out)
  }

  private func readPushKeychain(account: String, accessGroup: String) -> KeychainReadResult {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: Self.pushKeychainService,
      kSecAttrAccount as String: account,
      kSecAttrAccessGroup as String: accessGroup,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var item: AnyObject?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    if status == errSecItemNotFound {
      return .notFound
    }
    guard status == errSecSuccess, let data = item as? Data,
          let str = String(data: data, encoding: .utf8) else {
      return .failed(status)
    }
    return .found(str)
  }

  private func writePushKeychain(account: String, value: String, accessGroup: String) -> OSStatus {
    guard let data = value.data(using: .utf8) else { return errSecParam }
    let baseQuery: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: Self.pushKeychainService,
      kSecAttrAccount as String: account,
      kSecAttrAccessGroup as String: accessGroup,
    ]
    let attrs: [String: Any] = [
      kSecValueData as String: data,
      // Shared with pure-Swift NSE for lock-screen decryption, strictly bound to this device.
      kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
    ]
    let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attrs as CFDictionary)
    if updateStatus == errSecItemNotFound {
      var addQuery = baseQuery
      for (k, v) in attrs { addQuery[k] = v }
      return SecItemAdd(addQuery as CFDictionary, nil)
    }
    return updateStatus
  }

  private static func encodeBase64URL(_ data: Data) -> String {
    data.base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }

  private static func decodeBase64URL(_ input: String) -> Data? {
    var s = input.trimmingCharacters(in: .whitespacesAndNewlines)
      .replacingOccurrences(of: "-", with: "+")
      .replacingOccurrences(of: "_", with: "/")
    let rem = s.count % 4
    if rem == 2 { s += "==" }
    else if rem == 3 { s += "=" }
    else if rem == 1 { return nil }
    return Data(base64Encoded: s)
  }
}

/// Zero-dependency native AVFoundation QR scanner presented modally for `rawtty pair`.
private final class RawttyQrScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
  private let onFinish: (String?, Bool) -> Void
  private var session: AVCaptureSession?
  private var previewLayer: AVCaptureVideoPreviewLayer?
  private var didStartCapture = false
  private var completed = false

  init(onFinish: @escaping (String?, Bool) -> Void) {
    self.onFinish = onFinish
    super.init(nibName: nil, bundle: nil)
  }

  required init?(coder: NSCoder) { nil }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = UIColor(red: 12/255, green: 14/255, blue: 18/255, alpha: 1)

    var btnConfig = UIButton.Configuration.filled()
    btnConfig.title = "Cancel"
    btnConfig.baseBackgroundColor = UIColor(white: 0.15, alpha: 0.85)
    btnConfig.baseForegroundColor = .white
    btnConfig.cornerStyle = .medium
    btnConfig.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 18, bottom: 10, trailing: 18)
    let cancelBtn = UIButton(configuration: btnConfig)
    cancelBtn.translatesAutoresizingMaskIntoConstraints = false
    cancelBtn.addTarget(self, action: #selector(didTapCancel), for: .touchUpInside)

    let hint = UILabel()
    hint.text = "Point at `rawtty pair` QR code"
    hint.textColor = .white
    hint.font = .systemFont(ofSize: 15, weight: .semibold)
    hint.backgroundColor = UIColor(white: 0.1, alpha: 0.75)
    hint.layer.cornerRadius = 8
    hint.clipsToBounds = true
    hint.textAlignment = .center
    hint.translatesAutoresizingMaskIntoConstraints = false

    view.addSubview(cancelBtn)
    view.addSubview(hint)
    NSLayoutConstraint.activate([
      cancelBtn.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 16),
      cancelBtn.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
      hint.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -28),
      hint.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
      hint.widthAnchor.constraint(greaterThanOrEqualToConstant: 240),
      hint.heightAnchor.constraint(equalToConstant: 36),
    ])
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    guard !didStartCapture else { return }
    didStartCapture = true
    startCapture()
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    previewLayer?.frame = view.bounds
  }

  private func startCapture() {
    AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
      DispatchQueue.main.async {
        guard let self, !self.completed else { return }
        guard granted,
              let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device) else {
          self.finish(with: nil, denied: !granted)
          return
        }
        let session = AVCaptureSession()
        if session.canAddInput(input) { session.addInput(input) }
        let output = AVCaptureMetadataOutput()
        if session.canAddOutput(output) {
          session.addOutput(output)
          output.setMetadataObjectsDelegate(self, queue: .main)
          if output.availableMetadataObjectTypes.contains(.qr) {
            output.metadataObjectTypes = [.qr]
          }
        }
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = self.view.bounds
        self.view.layer.insertSublayer(layer, at: 0)
        self.previewLayer = layer
        self.session = session
        DispatchQueue.global(qos: .userInitiated).async {
          session.startRunning()
        }
      }
    }
  }

  func metadataOutput(
    _ output: AVCaptureMetadataOutput,
    didOutput metadataObjects: [AVMetadataObject],
    from connection: AVCaptureConnection
  ) {
    guard !completed,
          let obj = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
          obj.type == .qr,
          let text = obj.stringValue, !text.isEmpty else {
      return
    }
    let feedback = UINotificationFeedbackGenerator()
    feedback.notificationOccurred(.success)
    finish(with: text, denied: false)
  }

  @objc private func didTapCancel() {
    finish(with: nil, denied: false)
  }

  private func finish(with value: String?, denied: Bool) {
    guard !completed else { return }
    completed = true
    let activeSession = session
    session = nil
    DispatchQueue.global(qos: .userInitiated).async {
      activeSession?.stopRunning()
    }
    dismiss(animated: true) {
      self.onFinish(value, denied)
    }
  }
}

/// Shows one page of a dev server on the host, through the tunnel on this phone's loopback. It
/// closes itself when the app goes to the background, because the tunnel closes then.
private final class RawttyHostPage: NSObject, SFSafariViewControllerDelegate {
  let safari: SFSafariViewController
  private let onClosed: (Bool) -> Void
  private var closed = false

  /// `onClosed` runs once; its value: the app went to the background.
  init(url: URL, onClosed: @escaping (Bool) -> Void) {
    safari = SFSafariViewController(url: url)
    self.onClosed = onClosed
    super.init()
    // A `.fullScreen` page takes Flutter's view away, and Flutter then reports `paused`, the same
    // as when the user leaves the app.
    safari.modalPresentationStyle = .overFullScreen
    safari.modalPresentationCapturesStatusBarAppearance = true
    safari.delegate = self
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(appDidEnterBackground),
      name: UIApplication.didEnterBackgroundNotification,
      object: nil
    )
  }

  func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
    close(leftApp: false)
  }

  @objc private func appDidEnterBackground() {
    safari.presentingViewController?.dismiss(animated: false)
    close(leftApp: true)
  }

  private func close(leftApp: Bool) {
    guard !closed else { return }
    closed = true
    if #available(iOS 16.0, *) {
      SFSafariViewController.DataStore.default.clearWebsiteData(completionHandler: nil)
    }
    onClosed(leftApp)
  }
}

private final class RawttyFilePickerDelegate: NSObject,
  UIDocumentPickerDelegate,
  UIAdaptivePresentationControllerDelegate
{
  typealias Picked = Result<(name: String, data: Data)?, Error>

  private static let maxBytes = 8 * 1024 * 1024
  private var onFinish: ((Picked) -> Void)?

  init(onFinish: @escaping (Picked) -> Void) {
    self.onFinish = onFinish
    super.init()
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard let url = urls.first else { return finish(.success(nil)) }
    // `asCopy` leaves the app its own copy, which is no longer needed once it is read.
    DispatchQueue.global(qos: .userInitiated).async {
      let picked = Picked {
        defer { try? FileManager.default.removeItem(at: url) }
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= Self.maxBytes else { throw Self.error("The file is larger than 8 MB") }
        let data = try Data(contentsOf: url)
        guard !data.isEmpty else { throw Self.error("The file is empty") }
        return (name: url.lastPathComponent, data: data)
      }
      DispatchQueue.main.async { self.finish(picked) }
    }
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    finish(.success(nil))
  }

  func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    finish(.success(nil))
  }

  private static func error(_ message: String) -> NSError {
    NSError(domain: "rawtty", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
  }

  private func finish(_ picked: Picked) {
    let done = onFinish
    onFinish = nil
    done?(picked)
  }
}

private final class RawttyPhotoPickerDelegate: NSObject,
  PHPickerViewControllerDelegate,
  UIAdaptivePresentationControllerDelegate
{
  private let onFinish: ((name: String, data: Data)?, String?) -> Void
  private var didReceivePickerCallback = false
  private var completed = false

  init(onFinish: @escaping ((name: String, data: Data)?, String?) -> Void) {
    self.onFinish = onFinish
    super.init()
  }

  func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    if !didReceivePickerCallback {
      finish(payload: nil, error: nil)
    }
  }

  func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
    didReceivePickerCallback = true
    picker.dismiss(animated: true)
    guard let first = results.first else {
      finish(payload: nil, error: nil)
      return
    }
    let provider = first.itemProvider
    let rawStem = (provider.suggestedName ?? "photo")
    let stem = (rawStem as NSString).deletingPathExtension
    let effectiveStem = stem.isEmpty ? "photo" : stem

    if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
      let isPng = provider.hasItemConformingToTypeIdentifier(UTType.png.identifier)
      let isJpg = provider.hasItemConformingToTypeIdentifier(UTType.jpeg.identifier)
      let extHint: String? = isPng ? "png" : (isJpg ? "jpg" : nil)
      provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { [weak self] data, err in
        guard let self else { return }
        guard let data, !data.isEmpty else {
          self.finish(payload: nil, error: err?.localizedDescription ?? "Failed to read selected image")
          return
        }
        DispatchQueue.global(qos: .userInitiated).async {
          if let normalized = AppDelegate.normalizeImageForUpload(
            rawData: data,
            fallbackImage: nil,
            preferredStem: effectiveStem,
            preferredExt: extHint
          ) {
            self.finish(payload: normalized, error: nil)
          } else {
            self.finish(payload: nil, error: "Could not decode selected image")
          }
        }
      }
    } else if provider.canLoadObject(ofClass: UIImage.self) {
      provider.loadObject(ofClass: UIImage.self) { [weak self] object, err in
        guard let self else { return }
        guard let img = object as? UIImage else {
          self.finish(payload: nil, error: err?.localizedDescription ?? "Failed to load image")
          return
        }
        DispatchQueue.global(qos: .userInitiated).async {
          if let normalized = AppDelegate.normalizeImageForUpload(
            rawData: nil,
            fallbackImage: img,
            preferredStem: effectiveStem,
            preferredExt: nil
          ) {
            self.finish(payload: normalized, error: nil)
          } else {
            self.finish(payload: nil, error: "Could not encode selected image")
          }
        }
      }
    } else {
      finish(payload: nil, error: "Selected item is not an image")
    }
  }

  private func finish(payload: (name: String, data: Data)?, error: String?) {
    DispatchQueue.main.async {
      guard !self.completed else { return }
      self.completed = true
      self.onFinish(payload, error)
    }
  }
}

import CryptoKit
import Flutter
import Security
import UIKit
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate, UNUserNotificationCenterDelegate {
  private static let channelName = "io.nullhex.rawtty/push"
  private static let keychainService = "io.nullhex.rawtty.push"
  private static let privKeyAccount = "device_x25519_privkey"
  private static let deviceIdAccount = "device_id"

  private var pushChannel: FlutterMethodChannel?
  private var apnsTokenHex: String?
  private var pendingTerminalId: String?
  private var dartPushReady = false

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    UNUserNotificationCenter.current().delegate = self
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)

    let channel = FlutterMethodChannel(
      name: Self.channelName,
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    self.pushChannel = channel

    channel.setMethodCallHandler { [weak self] call, result in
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
        let tid = self.pendingTerminalId
        self.pendingTerminalId = nil
        result(tid)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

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
    if let tid = Self.parseTerminalDeepLink(url: url) {
      deliverTerminalDeepLink(tid)
      return true
    }
    return super.application(app, open: url, options: options)
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    completionHandler([.banner, .sound, .list])
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    let userInfo = response.notification.request.content.userInfo
    if let tid = userInfo["terminal_id"] as? String, !tid.isEmpty {
      deliverTerminalDeepLink(tid)
    }
    completionHandler()
  }

  func deliverTerminalDeepLink(_ terminalId: String) {
    if dartPushReady, let channel = pushChannel {
      // Dart handler is registered: deliver directly without leaving a duplicate pendingTerminalId.
      channel.invokeMethod("onTerminalDeepLink", arguments: terminalId)
    } else {
      pendingTerminalId = terminalId
    }
  }

  static func parseTerminalDeepLink(url: URL) -> String? {
    guard url.scheme?.lowercased() == "rawtty",
          url.host?.lowercased() == "terminal" else {
      return nil
    }
    let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    return path.isEmpty ? nil : path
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
    switch readKeychain(account: Self.deviceIdAccount, accessGroup: group) {
    case .found(let existingId) where !existingId.isEmpty:
      deviceId = existingId
    case .notFound, .found:
      let fresh = "ios-\(UUID().uuidString.lowercased())"
      let st = writeKeychain(account: Self.deviceIdAccount, value: fresh, accessGroup: group)
      guard st == errSecSuccess else {
        return .failure(KeychainError(message: "Failed to persist device_id (OSStatus \(st))"))
      }
      deviceId = fresh
    case .failed(let st):
      return .failure(KeychainError(message: "Keychain read device_id failed (OSStatus \(st))"))
    }

    let privKey: Curve25519.KeyAgreement.PrivateKey
    switch readKeychain(account: Self.privKeyAccount, accessGroup: group) {
    case .found(let existingPrivB64):
      guard let existingPrivData = Self.decodeBase64URL(existingPrivB64),
            let loaded = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: existingPrivData) else {
        return .failure(KeychainError(message: "Stored push private key is unreadable"))
      }
      privKey = loaded
    case .notFound:
      let freshKey = Curve25519.KeyAgreement.PrivateKey()
      let privB64 = Self.encodeBase64URL(freshKey.rawRepresentation)
      let st = writeKeychain(account: Self.privKeyAccount, value: privB64, accessGroup: group)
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

  private func readKeychain(account: String, accessGroup: String) -> KeychainReadResult {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: Self.keychainService,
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

  private func writeKeychain(account: String, value: String, accessGroup: String) -> OSStatus {
    guard let data = value.data(using: .utf8) else { return errSecParam }
    let baseQuery: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: Self.keychainService,
      kSecAttrAccount as String: account,
      kSecAttrAccessGroup as String: accessGroup,
    ]
    SecItemDelete(baseQuery as CFDictionary)
    var addQuery = baseQuery
    addQuery[kSecValueData as String] = data
    // Required so the Notification Service Extension can decrypt alerts while the phone is locked.
    addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
    return SecItemAdd(addQuery as CFDictionary, nil)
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

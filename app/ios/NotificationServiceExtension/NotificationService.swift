import Foundation
import RawttyPushCrypto
import Security
import UserNotifications

/// Pure-Swift Notification Service Extension.
/// Links ZERO Flutter, Dart, Rust, or libghostty-vt code (<5 MB binary, <24 MB memory cap).
final class NotificationService: UNNotificationServiceExtension {
    private static let fallbackTitle = "rawtty"
    private static let fallbackBody = "Agent needs attention"
    private static let keychainService = "io.nullhex.rawtty.push"
    private static let privKeyAccount = "device_x25519_privkey"
    private static let deviceIdAccount = "device_id"

    private var contentHandler: ((UNNotificationContent) -> Void)?
    private var bestAttemptContent: UNMutableNotificationContent?

    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        self.contentHandler = contentHandler
        let mutable = (request.content.mutableCopy() as? UNMutableNotificationContent)
            ?? UNMutableNotificationContent()
        self.bestAttemptContent = mutable

        let fallback: () -> Void = {
            mutable.title = Self.fallbackTitle
            mutable.body = Self.fallbackBody
            contentHandler(mutable)
        }

        guard let ct = request.content.userInfo["ct"] as? String, !ct.isEmpty else {
            fallback()
            return
        }

        let prefix = (Bundle.main.object(forInfoDictionaryKey: "AppIdentifierPrefix") as? String)
            ?? "6V5RB8BBLZ."
        let accessGroup = "\(prefix)io.nullhex.rawtty.shared"

        guard let privKeyB64 = readKeychainString(account: Self.privKeyAccount, accessGroup: accessGroup),
              let deviceId = readKeychainString(account: Self.deviceIdAccount, accessGroup: accessGroup) else {
            fallback()
            return
        }

        do {
            let alert = try RawttyPushCrypto.decryptAlert(
                devicePrivateKeyB64: privKeyB64,
                deviceId: deviceId,
                ciphertextB64: ct
            )
            mutable.title = alert.title.isEmpty ? Self.fallbackTitle : alert.title
            mutable.body = alert.body.isEmpty ? Self.fallbackBody : alert.body
            var userInfo = mutable.userInfo
            userInfo["terminal_id"] = alert.terminal_id
            userInfo["status"] = alert.status
            mutable.userInfo = userInfo
            contentHandler(mutable)
        } catch {
            fallback()
        }
    }

    override func serviceExtensionTimeWillExpire() {
        if let contentHandler, let bestAttemptContent {
            bestAttemptContent.title = Self.fallbackTitle
            bestAttemptContent.body = Self.fallbackBody
            contentHandler(bestAttemptContent)
        }
    }

    private func readKeychainString(account: String, accessGroup: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: accessGroup,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}

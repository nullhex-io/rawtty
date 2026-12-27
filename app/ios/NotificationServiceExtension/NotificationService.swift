#if canImport(ActivityKit)
import ActivityKit
#endif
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

    private let deliveryLock = NSLock()
    private var hasDelivered = false
    private var contentHandler: ((UNNotificationContent) -> Void)?
    private var bestAttemptContent: UNMutableNotificationContent?

    private func deliverOnce(_ content: UNNotificationContent) {
        deliveryLock.lock()
        let already = hasDelivered
        hasDelivered = true
        let handler = contentHandler
        deliveryLock.unlock()
        if !already {
            handler?(content)
        }
    }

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
            self.deliverOnce(mutable)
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
            let normStatus = alert.status.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            // With details off, the alert itself must not say more than the Live Activity does.
            let showDetails = RawttyLockScreenPrivacy.isShowDetailsEnabled()
            if showDetails {
                mutable.title = alert.title.isEmpty ? Self.fallbackTitle : alert.title
                mutable.body = alert.body.isEmpty ? Self.fallbackBody : alert.body
            } else {
                mutable.title = Self.fallbackTitle
                mutable.body = normStatus == "done" ? "Turn finished" : Self.fallbackBody
            }
            var userInfo = mutable.userInfo
            userInfo["terminal_id"] = alert.terminal_id
            userInfo["status"] = alert.status
            if let host = alert.host_id {
                userInfo["host_id"] = host
            }
            mutable.userInfo = userInfo

            #if canImport(ActivityKit)
            if #available(iOS 16.2, *), RawttyActivityAttributes.isUserEnabled() {
                let scope = RawttyActivityAttributes.scope()
                let isBlocked = normStatus == "blocked" || normStatus == "error"
                let allowUpdate = scope != "pinned"
                let activities = allowUpdate ? Activity<RawttyActivityAttributes>.activities : []
                if !activities.isEmpty {
                    Task {
                        // The same rules as `afterPush` in Android's RawttyLiveActivityManager.
                        for act in activities {
                            let prev = act.content.state
                            let prevHost = prev.hostId ?? act.attributes.hostId
                            let pushHost = alert.host_id ?? ""
                            let otherHost = !pushHost.isEmpty && !prevHost.isEmpty && pushHost != prevHost
                            // Another host's finished turn must not take a wait off the screen.
                            if otherHost && !isBlocked && prev.blockedCount > 0 {
                                continue
                            }
                            var blocked = Set<String>(otherHost ? [] : (prev.blockedIds ?? []))
                            var unread = Set<String>(otherHost ? [] : (prev.unreadIds ?? []))
                            // In needs_input a finished turn matters only when it ends a wait.
                            if scope == "needs_input" && !isBlocked && !blocked.contains(alert.terminal_id) {
                                continue
                            }
                            if isBlocked {
                                blocked.insert(alert.terminal_id)
                            } else {
                                blocked.remove(alert.terminal_id)
                            }
                            if normStatus == "done" && scope != "needs_input" {
                                unread.insert(alert.terminal_id)
                            }
                            let prevWorking = otherHost ? 0 : prev.workingCount
                            let nextWorking: Int
                            if scope == "needs_input" || scope == "alerts" {
                                nextWorking = 0
                            } else if normStatus == "done" {
                                nextWorking = max(0, prevWorking - 1)
                            } else {
                                nextWorking = prevWorking
                            }
                            // A turn that finished while another session waits leaves the wait shown.
                            // With nothing left, the activity stays as done rather than ending, because
                            // this extension could not start another for the next wait.
                            let stillWaiting = !isBlocked && !blocked.isEmpty
                            let chip: String
                            if !blocked.isEmpty {
                                if normStatus == "error" && blocked.count == 1 {
                                    chip = "Error"
                                } else if blocked.count > 99 {
                                    chip = "99+!"
                                } else {
                                    chip = blocked.count > 1 ? "\(blocked.count) wait" : "Action"
                                }
                            } else if nextWorking > 0 {
                                if nextWorking > 99 {
                                    chip = "99+ run"
                                } else {
                                    chip = nextWorking > 1 ? "\(nextWorking) live" : "Active"
                                }
                            } else {
                                if unread.count > 99 {
                                    chip = "99+ ok"
                                } else {
                                    chip = unread.count > 1 ? "\(unread.count) done" : "Done"
                                }
                            }
                            let safeTitle = showDetails && !stillWaiting ? mutable.title : "Active Agents"
                            let safeDetail: String
                            if stillWaiting {
                                safeDetail = "Waiting for your confirmation"
                            } else if showDetails {
                                safeDetail = mutable.body
                            } else {
                                safeDetail = isBlocked ? "Waiting for your confirmation" : "Turn finished"
                            }
                            let headlineStatus: String
                            if stillWaiting {
                                headlineStatus = "blocked"
                            } else {
                                headlineStatus = normStatus.isEmpty ? "done" : normStatus
                            }
                            let updated = RawttyActivityAttributes.ContentState(
                                hostName: showDetails && !otherHost ? prev.hostName : "rawtty",
                                workingCount: nextWorking,
                                blockedCount: blocked.count,
                                unreadCount: unread.count,
                                headlineTitle: safeTitle,
                                headlineStatus: headlineStatus,
                                headlineDetail: safeDetail,
                                targetTerminalId: stillWaiting ? (blocked.min() ?? "") : alert.terminal_id,
                                shortChipText: String(chip.prefix(7)),
                                updatedAt: Date(),
                                hostId: pushHost.isEmpty ? prevHost : pushHost,
                                blockedIds: Array(blocked),
                                unreadIds: Array(unread)
                            )
                            await act.update(
                                ActivityContent(
                                    state: updated,
                                    staleDate: Date().addingTimeInterval(3600)
                                )
                            )
                        }
                        self.deliverOnce(mutable)
                    }
                    return
                }
            }
            #endif

            deliverOnce(mutable)
        } catch {
            fallback()
        }
    }

    override func serviceExtensionTimeWillExpire() {
        if let bestAttemptContent {
            if bestAttemptContent.title.isEmpty {
                bestAttemptContent.title = Self.fallbackTitle
            }
            if bestAttemptContent.body.isEmpty {
                bestAttemptContent.body = Self.fallbackBody
            }
            deliverOnce(bestAttemptContent)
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

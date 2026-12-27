import Foundation
#if canImport(ActivityKit)
import ActivityKit
#endif

/// Whether alerts and the Live Activity may name sessions and quote their agents. Outside
/// `RawttyActivityAttributes` because ordinary alerts need it below iOS 16.2 too.
public enum RawttyLockScreenPrivacy {
    public static let appGroupId = "group.io.nullhex.rawtty"
    private static let showDetailsDefaultsKey = "rawtty_live_activity_show_details"

    /// False also when the app has not stored it or it cannot be read.
    public static func isShowDetailsEnabled() -> Bool {
        UserDefaults(suiteName: appGroupId)?.bool(forKey: showDetailsDefaultsKey) ?? false
    }

    public static func setShowDetailsEnabled(_ show: Bool) {
        UserDefaults(suiteName: appGroupId)?.set(show, forKey: showDetailsDefaultsKey)
    }
}

/// Shared ActivityKit attributes compiled into Runner, NotificationServiceExtension,
/// and RawttyLiveActivityExtension so all three targets share identical type identity.
@available(iOS 16.2, *)
public struct RawttyActivityAttributes: ActivityAttributes {
    public static let appGroupId = RawttyLockScreenPrivacy.appGroupId
    public static let enabledDefaultsKey = "rawtty_live_activity_enabled"
    public static let scopeDefaultsKey = "rawtty_live_activity_scope"

    public struct ContentState: Codable, Hashable {
        public var hostName: String
        public var workingCount: Int
        public var blockedCount: Int
        public var unreadCount: Int
        public var headlineTitle: String
        public var headlineStatus: String
        public var headlineDetail: String
        public var targetTerminalId: String
        public var shortChipText: String
        public var updatedAt: Date
        // Optional so that state saved before they existed still decodes.
        /// Whose host is shown; a push can change it, which the fixed attributes cannot.
        public var hostId: String?
        /// The sessions behind `blockedCount` and `unreadCount`.
        public var blockedIds: [String]?
        public var unreadIds: [String]?

        public init(
            hostName: String,
            workingCount: Int,
            blockedCount: Int,
            unreadCount: Int,
            headlineTitle: String,
            headlineStatus: String,
            headlineDetail: String,
            targetTerminalId: String,
            shortChipText: String,
            updatedAt: Date = Date(),
            hostId: String? = nil,
            blockedIds: [String]? = nil,
            unreadIds: [String]? = nil
        ) {
            self.hostName = hostName
            self.workingCount = workingCount
            self.blockedCount = blockedCount
            self.unreadCount = unreadCount
            self.headlineTitle = headlineTitle
            self.headlineStatus = headlineStatus
            self.headlineDetail = headlineDetail
            self.targetTerminalId = targetTerminalId
            self.shortChipText = shortChipText
            self.updatedAt = updatedAt
            self.hostId = hostId
            self.blockedIds = blockedIds
            self.unreadIds = unreadIds
        }

        public var deepLinkURL: URL? {
            let trimmed = targetTerminalId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                return URL(string: "rawtty://terminal")
            }
            var allowed = CharacterSet.urlPathAllowed
            allowed.remove(charactersIn: "/")
            let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: allowed) ?? trimmed
            var query = ""
            if let host = hostId, !host.isEmpty,
               let value = host.addingPercentEncoding(withAllowedCharacters: .alphanumerics) {
                query = "?host=\(value)"
            }
            return URL(string: "rawtty://terminal/\(encoded)\(query)")
        }
    }

    public var hostId: String

    public init(hostId: String) {
        self.hostId = hostId
    }

    public static func isUserEnabled() -> Bool {
        guard let defaults = UserDefaults(suiteName: appGroupId),
              defaults.object(forKey: enabledDefaultsKey) != nil else {
            return true
        }
        return defaults.bool(forKey: enabledDefaultsKey)
    }

    public static func setUserEnabled(_ enabled: Bool) {
        UserDefaults(suiteName: appGroupId)?.set(enabled, forKey: enabledDefaultsKey)
    }

    public static func scope() -> String {
        guard let defaults = UserDefaults(suiteName: appGroupId),
              let raw = defaults.string(forKey: scopeDefaultsKey) else {
            return "needs_input"
        }
        switch raw {
        case "needs_input", "alerts", "all", "pinned":
            return raw
        default:
            return "needs_input"
        }
    }

    public static func setScope(_ scope: String) {
        let valid: String
        switch scope {
        case "needs_input", "alerts", "all", "pinned":
            valid = scope
        default:
            valid = "needs_input"
        }
        UserDefaults(suiteName: appGroupId)?.set(valid, forKey: scopeDefaultsKey)
    }
}

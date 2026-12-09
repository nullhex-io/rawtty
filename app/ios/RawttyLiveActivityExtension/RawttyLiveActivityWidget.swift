import ActivityKit
import SwiftUI
import WidgetKit

@main
struct RawttyLiveActivityBundle: WidgetBundle {
    var body: some Widget {
        RawttyLiveActivityWidget()
    }
}

struct RawttyLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RawttyActivityAttributes.self) { context in
            RawttyLockScreenCard(state: context.state)
                .widgetURL(context.state.deepLinkURL)
                .activityBackgroundTint(Color(red: 0.08, green: 0.09, blue: 0.12).opacity(0.94))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let state = context.state
            let accent = RawttyLiveStyle.color(for: state.headlineStatus)

            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 10) {
                        RawttyStatusGlyphBadge(
                            status: state.headlineStatus,
                            size: 32,
                            iconSize: 15
                        )
                        VStack(alignment: .leading, spacing: 1) {
                            Text(state.headlineTitle)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text(state.hostName)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(Color.white.opacity(0.58))
                                .lineLimit(1)
                        }
                    }
                    .padding(.leading, 4)
                    .padding(.top, 2)
                }

                DynamicIslandExpandedRegion(.trailing) {
                    Text(RawttyLiveStyle.pillTitle(for: state.headlineStatus))
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(accent)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(accent.opacity(0.18), in: Capsule())
                        .padding(.trailing, 4)
                        .padding(.top, 4)
                }

                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 6) {
                        if !state.headlineDetail.isEmpty {
                            Text(state.headlineDetail)
                                .font(.system(size: 13, weight: .regular))
                                .foregroundStyle(Color.white.opacity(0.86))
                                .lineLimit(2)
                        }
                        if let footer = RawttyLiveStyle.multiSessionSummary(state) {
                            Text(footer)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(Color.white.opacity(0.52))
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 6)
                    .padding(.top, 4)
                    .padding(.bottom, 4)
                }
            } compactLeading: {
                Image(systemName: RawttyLiveStyle.symbol(for: state.headlineStatus))
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(accent)
                    .padding(.leading, 3)
            } compactTrailing: {
                HStack(spacing: 4) {
                    Circle()
                        .fill(accent)
                        .frame(width: 6, height: 6)
                    Text(RawttyLiveStyle.compactLabel(for: state))
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }
                .padding(.trailing, 3)
            } minimal: {
                Image(systemName: RawttyLiveStyle.symbol(for: state.headlineStatus))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(accent)
            }
            .widgetURL(state.deepLinkURL)
            .keylineTint(accent)
        }
    }
}

private struct RawttyLockScreenCard: View {
    let state: RawttyActivityAttributes.ContentState

    var body: some View {
        let accent = RawttyLiveStyle.color(for: state.headlineStatus)
        let subtitle = RawttyLiveStyle.lockScreenSubtitle(state)

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 11) {
                RawttyStatusGlyphBadge(
                    status: state.headlineStatus,
                    size: 36,
                    iconSize: 17
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(state.headlineTitle)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.58))
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
                Text(RawttyLiveStyle.pillTitle(for: state.headlineStatus))
                    .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(accent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4.5)
                    .background(accent.opacity(0.18), in: Capsule())
            }

            if !state.headlineDetail.isEmpty {
                Text(state.headlineDetail)
                    .font(.system(size: 13.5, weight: .regular))
                    .foregroundStyle(Color.white.opacity(0.86))
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }
}

private struct RawttyStatusGlyphBadge: View {
    let status: String
    let size: CGFloat
    let iconSize: CGFloat

    var body: some View {
        let accent = RawttyLiveStyle.color(for: status)
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(accent.opacity(0.18))
            Image(systemName: RawttyLiveStyle.symbol(for: status))
                .font(.system(size: iconSize, weight: .semibold))
                .foregroundStyle(accent)
        }
        .frame(width: size, height: size)
    }
}

private enum RawttyLiveStyle {
    static let amber = Color(red: 0.98, green: 0.68, blue: 0.14)
    static let red = Color(red: 0.98, green: 0.34, blue: 0.42)
    static let cyan = Color(red: 0.28, green: 0.78, blue: 0.98)
    static let green = Color(red: 0.22, green: 0.84, blue: 0.48)
    static let indigo = Color(red: 0.56, green: 0.64, blue: 0.98)

    static func color(for status: String) -> Color {
        switch status.lowercased() {
        case "blocked":
            return amber
        case "error":
            return red
        case "working":
            return cyan
        case "done":
            return green
        default:
            return indigo
        }
    }

    static func symbol(for status: String) -> String {
        switch status.lowercased() {
        case "blocked":
            return "exclamationmark.circle.fill"
        case "error":
            return "xmark.circle.fill"
        case "working":
            return "terminal.fill"
        case "done":
            return "checkmark.circle.fill"
        default:
            return "pin.circle.fill"
        }
    }

    static func pillTitle(for status: String) -> String {
        switch status.lowercased() {
        case "blocked":
            return "Needs Input"
        case "error":
            return "Error"
        case "working":
            return "Running"
        case "done":
            return "Done"
        default:
            return "Pinned"
        }
    }

    static func compactLabel(for state: RawttyActivityAttributes.ContentState) -> String {
        let clean = state.shortChipText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !clean.isEmpty {
            return clean
        }
        switch state.headlineStatus.lowercased() {
        case "blocked":
            return state.blockedCount > 1 ? "\(state.blockedCount) wait" : "Action"
        case "error":
            return "Error"
        case "working":
            return state.workingCount > 1 ? "\(state.workingCount) live" : "Active"
        case "done":
            return state.unreadCount > 1 ? "\(state.unreadCount) done" : "Done"
        default:
            return "Pinned"
        }
    }

    static func multiSessionSummary(_ state: RawttyActivityAttributes.ContentState) -> String? {
        var parts: [String] = []
        if state.blockedCount > 0 {
            parts.append("\(state.blockedCount) waiting")
        }
        if state.workingCount > 0 {
            parts.append("\(state.workingCount) running")
        }
        if state.blockedCount == 0 && state.workingCount == 0 && state.unreadCount > 1 {
            parts.append("\(state.unreadCount) finished")
        }
        let totalActive = state.blockedCount + state.workingCount
        if totalActive <= 1 && parts.count <= 1 && state.unreadCount <= 1 {
            return nil
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func lockScreenSubtitle(_ state: RawttyActivityAttributes.ContentState) -> String {
        if let summary = multiSessionSummary(state) {
            return "\(state.hostName) · \(summary)"
        }
        return state.hostName
    }
}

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
            RawttyLockScreenLiveView(state: context.state)
                .widgetURL(context.state.deepLinkURL)
                .activityBackgroundTint(Color(red: 0.06, green: 0.08, blue: 0.11).opacity(0.94))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let state = context.state
            let accent = RawttyLivePalette.color(for: state.headlineStatus)

            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 5) {
                        Text(">_")
                            .font(.system(size: 12, weight: .heavy, design: .monospaced))
                            .foregroundStyle(accent)
                        Text(state.hostName)
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
                    .padding(.leading, 4)
                }

                DynamicIslandExpandedRegion(.trailing) {
                    HStack(spacing: 4) {
                        if state.blockedCount > 0 {
                            RawttyCountPill(
                                text: "\(state.blockedCount)!",
                                color: RawttyLivePalette.amber
                            )
                        }
                        if state.workingCount > 0 {
                            RawttyCountPill(
                                text: "\(state.workingCount)▶",
                                color: RawttyLivePalette.cyan
                            )
                        }
                        if state.blockedCount == 0 && state.workingCount == 0 && state.unreadCount > 0 {
                            RawttyCountPill(
                                text: "\(state.unreadCount)✓",
                                color: RawttyLivePalette.green
                            )
                        }
                    }
                    .padding(.trailing, 4)
                }

                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(accent)
                                .frame(width: 7, height: 7)
                            Text(state.headlineTitle)
                                .font(.system(size: 13.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            Text(RawttyLivePalette.badgeText(for: state.headlineStatus))
                                .font(.system(size: 9.5, weight: .heavy, design: .monospaced))
                                .foregroundStyle(accent)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(accent.opacity(0.18), in: Capsule())
                        }
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(state.headlineDetail)
                                .font(.system(size: 12, weight: .regular))
                                .foregroundStyle(Color(white: 0.78))
                                .lineLimit(2)
                            Spacer(minLength: 4)
                            Text(state.updatedAt, style: .relative)
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(Color(white: 0.55))
                                .multilineTextAlignment(.trailing)
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.top, 2)
                    .padding(.bottom, 4)
                }
            } compactLeading: {
                Image(systemName: RawttyLivePalette.symbol(for: state.headlineStatus))
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(accent)
                    .padding(.leading, 2)
            } compactTrailing: {
                Text(state.shortChipText.isEmpty ? "LIVE" : state.shortChipText)
                    .font(.system(size: 11.5, weight: .heavy, design: .monospaced))
                    .foregroundStyle(accent)
                    .lineLimit(1)
                    .padding(.trailing, 2)
            } minimal: {
                Image(systemName: RawttyLivePalette.symbol(for: state.headlineStatus))
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(accent)
            }
            .widgetURL(state.deepLinkURL)
            .keylineTint(accent)
        }
    }
}

private struct RawttyLockScreenLiveView: View {
    let state: RawttyActivityAttributes.ContentState

    var body: some View {
        let accent = RawttyLivePalette.color(for: state.headlineStatus)

        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text(">_")
                    .font(.system(size: 12, weight: .heavy, design: .monospaced))
                    .foregroundStyle(accent)
                Text(state.hostName)
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if state.blockedCount > 0 {
                    RawttyCountPill(text: "\(state.blockedCount) blocked", color: RawttyLivePalette.amber)
                }
                if state.workingCount > 0 {
                    RawttyCountPill(text: "\(state.workingCount) working", color: RawttyLivePalette.cyan)
                }
                Text(state.updatedAt, style: .relative)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color(white: 0.6))
            }

            HStack(alignment: .top, spacing: 8) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(accent)
                    .frame(width: 3, height: 32)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(state.headlineTitle)
                            .font(.system(size: 14, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text(RawttyLivePalette.badgeText(for: state.headlineStatus))
                            .font(.system(size: 9.5, weight: .heavy, design: .monospaced))
                            .foregroundStyle(accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(accent.opacity(0.18), in: Capsule())
                    }
                    Text(state.headlineDetail)
                        .font(.system(size: 12.5, weight: .regular))
                        .foregroundStyle(Color(white: 0.80))
                        .lineLimit(2)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }
}

private struct RawttyCountPill: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .heavy, design: .monospaced))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.18), in: Capsule())
    }
}

private enum RawttyLivePalette {
    static let amber = Color(red: 0.96, green: 0.62, blue: 0.04)
    static let red = Color(red: 0.96, green: 0.25, blue: 0.37)
    static let cyan = Color(red: 0.22, green: 0.74, blue: 0.97)
    static let green = Color(red: 0.13, green: 0.77, blue: 0.37)
    static let slate = Color(red: 0.58, green: 0.64, blue: 0.72)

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
            return slate
        }
    }

    static func symbol(for status: String) -> String {
        switch status.lowercased() {
        case "blocked":
            return "exclamationmark.triangle.fill"
        case "error":
            return "xmark.octagon.fill"
        case "working":
            return "bolt.fill"
        case "done":
            return "checkmark.circle.fill"
        default:
            return "terminal.fill"
        }
    }

    static func badgeText(for status: String) -> String {
        switch status.lowercased() {
        case "blocked":
            return "ACTION"
        case "error":
            return "ERROR"
        case "working":
            return "WORKING"
        case "done":
            return "DONE"
        default:
            return "PINNED"
        }
    }
}

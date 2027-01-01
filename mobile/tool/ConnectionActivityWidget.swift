import ActivityKit
import SwiftUI
import WidgetKit

@main
struct StelluneConnectionWidget: Widget {
    private let reconnect = URL(string: "stellune://connection/reconnect")!

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ConnectionActivityAttributes.self) { context in
            HStack(spacing: 12) {
                Image(systemName: "sparkle").foregroundStyle(.purple)
                VStack(alignment: .leading, spacing: 3) {
                    Text("星汐").font(.headline)
                    status(context)
                }
                Spacer()
                reconnectLink(context)
            }
            .padding()
            .activityBackgroundTint(Color(red: 0.10, green: 0.08, blue: 0.15))
            .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label("星汐", systemImage: "sparkle").foregroundStyle(.purple)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    reconnectLink(context)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    status(context)
                }
            } compactLeading: {
                Image(systemName: "sparkle").foregroundStyle(.purple)
            } compactTrailing: {
                Image(systemName: symbol(context))
                    .foregroundStyle(context.state.state == "connected" && !context.isStale ? .green : .orange)
                    .accessibilityLabel(Text(label(context)))
            } minimal: {
                Image(systemName: symbol(context))
                    .foregroundStyle(.purple)
                    .accessibilityLabel(Text(label(context)))
            }
        }
    }

    private func reconnectLink(_ context: ActivityViewContext<ConnectionActivityAttributes>) -> some View {
        Link(destination: reconnect) {
            Label(context.state.language == "zh" ? "重连" : "Reconnect", systemImage: "arrow.clockwise")
                .font(.caption.bold())
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.purple.opacity(0.20), in: Capsule())
        }
        .foregroundStyle(.white)
    }

    private func status(_ context: ActivityViewContext<ConnectionActivityAttributes>) -> some View {
        let route = context.state.route
        return Label(
            context.isStale || context.state.state != "connected" || route.isEmpty
                ? label(context) : "\(label(context)) · \(route)",
            systemImage: symbol(context)
        )
        .font(.caption.weight(.medium))
        .foregroundStyle(.white)
    }

    private func label(_ context: ActivityViewContext<ConnectionActivityAttributes>) -> String {
        if context.state.language != "zh" {
            if context.isStale { return "Checking connection" }
            switch context.state.state {
            case "connected": return "Connected"
            case "connecting": return "Connecting"
            case "lost": return "Connection lost"
            default: return "Disconnected"
            }
        }
        if context.isStale { return "等待确认" }
        switch context.state.state {
        case "connected": return "已连接"
        case "connecting": return "正在连接"
        case "lost": return "连接中断"
        default: return "已断开"
        }
    }

    private func symbol(_ context: ActivityViewContext<ConnectionActivityAttributes>) -> String {
        if context.isStale { return "ellipsis" }
        switch context.state.state {
        case "connected": return "link"
        case "connecting": return "ellipsis"
        default: return "link.badge.plus"
        }
    }
}

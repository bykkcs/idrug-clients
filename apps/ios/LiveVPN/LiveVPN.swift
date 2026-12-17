import ActivityKit
import SwiftUI
import WidgetKit

@main struct LiveVPN: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: VPNActivity.self) { context in
            HStack(spacing: 12) {
                Image(systemName: context.isStale ? "shield" : "checkmark.shield.fill")
                    .font(.title).foregroundStyle(context.isStale ? Color.secondary : Color(red: 137.0 / 255, green: 210.0 / 255, blue: 122.0 / 255))
                VStack(alignment: .leading) {
                    Text("iDrug Connections").font(.headline)
                    Text(context.isStale ? "Откройте для проверки VPN" : "VPN подключён")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                if !context.isStale {
                    Text(context.state.started, style: .timer)
                        .monospacedDigit().multilineTextAlignment(.trailing)
                }
            }.padding()
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label("iDrug", systemImage: "shield.fill").font(.headline)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if !context.isStale {
                        Text(context.state.started, style: .timer).monospacedDigit()
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    Text(context.isStale ? "Откройте для проверки VPN" : "VPN подключён")
                        .foregroundStyle(context.isStale ? Color.secondary : Color(red: 137.0 / 255, green: 210.0 / 255, blue: 122.0 / 255))
                }
            } compactLeading: {
                Image(systemName: context.isStale ? "shield" : "checkmark.shield.fill")
                    .foregroundStyle(context.isStale ? Color.secondary : Color(red: 137.0 / 255, green: 210.0 / 255, blue: 122.0 / 255))
            } compactTrailing: {
                if context.isStale {
                    Text("VPN")
                } else {
                    Text(context.state.started, style: .timer)
                        .monospacedDigit().frame(width: 56).minimumScaleFactor(0.65)
                }
            } minimal: {
                Image(systemName: context.isStale ? "shield" : "checkmark.shield.fill")
            }
        }
    }
}

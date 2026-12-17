import ActivityKit
import SwiftUI
import WidgetKit

@main struct LiveVPN: Widget {
    private var mark: some View {
        Image("VPNMark").resizable().scaledToFit().frame(width: 19, height: 19)
    }
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: VPNActivity.self) { _ in
            HStack(spacing: 8) {
                mark
                Text("VPN подключён").font(.subheadline.weight(.medium))
            }.padding(10)
        } dynamicIsland: { _ in
            DynamicIsland {
                DynamicIslandExpandedRegion(.center) {
                    HStack { mark; Text("VPN подключён").font(.caption) }
                }
            } compactLeading: {
                mark
            } compactTrailing: {
                Image(systemName: "checkmark").font(.caption2.bold()).foregroundStyle(.green)
            } minimal: {
                mark
            }
        }
    }
}

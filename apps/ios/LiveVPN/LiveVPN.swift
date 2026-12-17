import ActivityKit
import SwiftUI
import WidgetKit

@main struct LiveVPN: Widget {
    private var mark: some View {
        Image("VPNMark")
            .resizable()
            .scaledToFit()
            .frame(width: 20, height: 20)
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
    }

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: VPNActivity.self) { context in
            HStack(spacing: 10) {
                mark
                VStack(alignment: .leading, spacing: 2) {
                    Text("iDrug VPN")
                        .font(.subheadline.weight(.semibold))
                    Text("Подключено")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(context.state.started, style: .timer)
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.green)
                    .multilineTextAlignment(.trailing)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 6) {
                        mark
                        Text("iDrug VPN")
                            .font(.caption.weight(.semibold))
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(context.state.started, style: .timer)
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.green)
                        .multilineTextAlignment(.trailing)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    Text("Защищённое соединение активно")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } compactLeading: {
                mark
            } compactTrailing: {
                Text(context.state.started, style: .timer)
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.green)
                    .frame(maxWidth: 44)
            } minimal: {
                mark
            }
        }
    }
}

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
            .accessibilityLabel("iDrug VPN")
    }

    private func isStale(_ context: ActivityViewContext<VPNActivity>) -> Bool {
        if #available(iOS 16.2, *) { return context.isStale }
        return true
    }

    @ViewBuilder private func status(_ context: ActivityViewContext<VPNActivity>) -> some View {
        if isStale(context) {
            Text("Проверьте статус VPN в приложении")
        } else {
            Text("VPN подключён")
        }
    }

    @ViewBuilder private func elapsed(_ context: ActivityViewContext<VPNActivity>) -> some View {
        if isStale(context) {
            Image(systemName: "clock")
                .accessibilityLabel("Статус устарел")
        } else {
            Text(context.state.started, style: .timer)
                .monospacedDigit()
                .lineLimit(1)
                .accessibilityLabel("Время подключения")
                .accessibilityValue(Text(context.state.started, style: .timer))
        }
    }

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: VPNActivity.self) { context in
            HStack(alignment: .top, spacing: 10) {
                mark.accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("iDrug VPN")
                            .font(.headline)
                        Spacer(minLength: 0)
                        if !isStale(context) {
                            elapsed(context)
                                .font(.subheadline.weight(.semibold))
                                .fixedSize()
                        }
                    }
                    status(context)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 6) {
                        mark.accessibilityHidden(true)
                        Text("iDrug VPN")
                            .font(.caption.weight(.semibold))
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    elapsed(context)
                        .font(.caption.weight(.semibold))
                        .multilineTextAlignment(.trailing)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    status(context)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } compactLeading: {
                mark
            } compactTrailing: {
                elapsed(context)
                    .font(.caption2.weight(.semibold))
                    .minimumScaleFactor(0.8)
                    .frame(maxWidth: 44)
            } minimal: {
                mark
                    .accessibilityValue(isStale(context) ? Text("Статус устарел") : Text("VPN подключён"))
            }
        }
    }
}

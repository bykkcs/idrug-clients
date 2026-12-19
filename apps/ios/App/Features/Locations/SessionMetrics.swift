import SwiftUI

/// Periodic samples update only this strip.
@MainActor final class SessionTraffic: ObservableObject {
    @Published private(set) var labels: TrafficSampling.Labels?
    private(set) var sampling = TrafficSampling()
    private var visible = false

    func setVisible(_ visible: Bool) {
        self.visible = visible
        if visible { publish() }
    }

    func record(sent: UInt64, received: UInt64) {
        sampling.record(sent: sent, received: received)
        if visible { publish() }
    }

    func reset() {
        sampling = TrafficSampling()
        if labels != nil { labels = nil }
    }

    private func publish() {
        let next = sampling.render(using: Usage.displayBytes)
        if labels != next { labels = next }
    }
}

struct SessionMetrics: View {
    let start: Date
    @ObservedObject var traffic: SessionTraffic
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewBuilder private var values: some View {
        Label {
            Text(start, style: .timer).fixedSize(horizontal: false, vertical: true)
        } icon: { Image(systemName: "clock") }
        .accessibilityLabel("Время подключения")
        .accessibilityValue(Text(start, style: .timer))
        if let labels = traffic.labels {
            Label(labels.sent, systemImage: "arrow.up")
                .accessibilityLabel("Отправлено \(labels.sent)")
            Label(labels.received, systemImage: "arrow.down")
                .accessibilityLabel("Получено \(labels.received)")
        }
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) { values }
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 4)
            VStack(alignment: .leading, spacing: 8) { values }
                .padding(.horizontal, 4)
        }
        .font(.subheadline.monospacedDigit())
        .foregroundStyle(.secondary)
        .numericTextTransition(reduceMotion: reduceMotion)
    }
}

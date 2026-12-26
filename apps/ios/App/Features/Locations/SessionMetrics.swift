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
    let start: Date?
    @ObservedObject var traffic: SessionTraffic
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    private var stacked: Bool { typeSize >= .xxLarge }

    var body: some View {
        // Give the live timer a share of the actual list width. Its ideal
        // width is not a reliable measurement for a fixed-size Label.
        let layout = stacked
            ? AnyLayout(VStackLayout(spacing: 8))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 8))
        let elapsed = start.map { Text($0, style: .timer) } ?? Text(verbatim: "—")
        layout {
            metric("clock", elapsed)
                .accessibilityLabel("Время подключения")
                .accessibilityValue(elapsed)
                .accessibilityIdentifier("vpn.elapsed")
            if let labels = traffic.labels {
                metric("arrow.up", Text(verbatim: labels.sent))
                    .accessibilityLabel("Отправлено \(labels.sent)")
                    .accessibilityIdentifier("vpn.sent")
                metric("arrow.down", Text(verbatim: labels.received))
                    .accessibilityLabel("Получено \(labels.received)")
                    .accessibilityIdentifier("vpn.received")
            }
        }
        .font(.subheadline.monospacedDigit())
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity)
    }

    private func metric(_ symbol: String, _ value: Text) -> some View {
        let layout = stacked
            ? AnyLayout(HStackLayout(spacing: 8))
            : AnyLayout(VStackLayout(spacing: 4))
        return layout {
            Image(systemName: symbol)
                .accessibilityHidden(true)
            value
                .multilineTextAlignment(stacked ? .leading : .center)
                .fixedSize(horizontal: false, vertical: true)
                .numericTextTransition(reduceMotion: reduceMotion)
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: stacked ? .leading : .center)
        .accessibilityElement(children: .ignore)
    }
}

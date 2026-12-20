#if DEBUG && targetEnvironment(simulator)
import SwiftUI

/// Isolated UI test. No session restoration, sign-in or tunnel requests.
struct RowLayoutFixture: View {
    @StateObject private var traffic = SessionTraffic()
    @State private var start = Date().addingTimeInterval(-3723)
    @State private var large = false

    var body: some View {
        List {
            Section {
                SessionMetrics(start: start, traffic: traffic)
                    .listRowBackground(Color.clear)
            }
            Section {
                AccountDeviceButton(summary: "4 of 5") {}
                LinkedServiceRow(name: "Telegram")
                LinkedServiceRow(name: "Google")
            }
            Button("Dynamic Type") { large.toggle() }
                .accessibilityIdentifier("fixture.type")
        }
        .listStyle(.insetGrouped)
        .dynamicTypeSize(large ? .accessibility1 : .large)
        .preferredColorScheme(.dark)
        .onAppear {
            traffic.record(sent: 4 * 1024, received: 10 * 1024 * 1024)
            traffic.setVisible(true)
        }
    }
}
#endif

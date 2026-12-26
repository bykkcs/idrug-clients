#if DEBUG && targetEnvironment(simulator)
import SwiftUI

/// Isolated UI test. No session restoration, sign-in or tunnel requests.
struct RowLayoutFixture: View {
    @StateObject private var traffic = SessionTraffic()
    @State private var start = Date().addingTimeInterval(-3723)
    @State private var missingStart = false
    @State private var large = false

    var body: some View {
        List {
            Section {
                SessionMetrics(start: missingStart ? nil : start, traffic: traffic)
                    .listRowBackground(Color.clear)
            }
            Section {
                AccountDeviceButton(summary: "4 of 5") {}
                LinkedServiceRow(name: "Telegram")
                LinkedServiceRow(name: "Google")
            }
            Button("Dynamic Type") { large.toggle() }
                .accessibilityIdentifier("fixture.type")
            Button("Toggle connection date") { missingStart.toggle() }
                .accessibilityIdentifier("fixture.time")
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

/// Exercise the actual tile, its independent Menu and the incomplete last
/// row without importing a subscription, probing a server or starting a VPN.
struct GridLayoutFixture: View {
    @Environment(\.dynamicTypeSize) private var systemTypeSize
    @StateObject private var client = Client()
    @StateObject private var readings = LocationLatency.Readings()
    @State private var selected = "0"
    @State private var columns = 2
    @State private var large = false
    private let rows: [LocationRow] = {
        let long = ProcessInfo.processInfo.environment["IOS_GRID_LONG_NAMES"] == "1"
        let names = long
            ? ["🇷🇺 Москва · Тестовая локация с длинным именем · Южный маршрут",
               "🇷🇺 Москва · Тестовая локация с длинным именем · Северный маршрут", "🇯🇵 Токио"]
            : ["🇩🇪 Берлин", "🇷🇺 Москва", "🇯🇵 Токио"]
        return names.enumerated().map { index, name in
            let server = Server(id: String(index), name: name, kind: "VLESS", config: Data(), favorite: index == 0)
            return LocationRow(server, at: index)
        }
    }()

    var body: some View {
        List {
            Button("Dynamic Type") { large.toggle() }
                .accessibilityIdentifier("fixture.type")
            Section {
                LocationRows(client: client, servers: rows, gridColumns: large || systemTypeSize >= .xxLarge ? 1 : columns,
                             selectedID: selected, activeID: "2", generation: nil, canSelect: true,
                             removalBlocked: true, testing: false, reserveLatency: true, readings: readings,
                             pendingRemoval: .constant(nil), inspectingServer: .constant(nil),
                             select: { selected = $0 }, measure: { _ in })
            }
        }
        .listStyle(.insetGrouped)
        .locationGridCapacity($columns)
        .dynamicTypeSize(large ? .accessibility1 : systemTypeSize)
        .tint(Color.drugLeaf)
        .onAppear { readings.replace(["0": 1234, "1": -1]) }
    }
}
#endif

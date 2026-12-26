import Foundation
import XCTest

final class LocationCatalogTests: XCTestCase {
    private func node(_ id: String, kind: String = "VLESS · XHTTP", favorite: Bool = false) -> Server {
        Server(id: id, name: "🇩🇪 \(id)", kind: kind, config: Data(id.utf8), favorite: favorite)
    }

    func testManualSelectionKeepsOriginalOrderAndExcludesSubscriptions() throws {
        var state = LibraryState()
        let link = try XCTUnwrap(URL(string: "https://example.org/a"))
        let custom = StoredSubscription(id: UUID(), official: false, source: link)
        XCTAssertFalse(LibrarySummary(state).hasRefreshSource)
        try state.install([node("fromProvider")], archive: nil, subscription: custom)
        XCTAssertTrue(LibrarySummary(state).hasRefreshSource)
        let manual = [node("last", kind: "WireGuard"), node("first", favorite: true)]
        state.servers.insert(manual[0], at: 0)
        state.servers.append(manual[1])
        let snapshot = ManualLocationList(state, catalogue: LocationCatalogue(state.servers, favoritesOnly: false))
        XCTAssertEqual(snapshot.rows.map(\.id), manual.map(\.id))
        XCTAssertEqual(snapshot.rows.map(\.title), manual.map(\.title))
        XCTAssertEqual(snapshot.rows.map(\.protocolSummary), manual.map(\.protocolSummary))
        let filtered = ManualLocationList(state, catalogue: LocationCatalogue(state.servers, favoritesOnly: true))
        XCTAssertEqual(filtered.rows.map(\.id), manual.map(\.id))
        state.generation = UUID()
        XCTAssertNotEqual(snapshot.revision, state.revision)
    }

    func testManualSelectionKeepsExpiryNoticeButNeverIncludesProviderRows() throws {
        var state = LibraryState()
        let provider = StoredSubscription(id: UUID(), official: true, source: URL(string: "https://example.org/a"))
        try state.install([node("managed")], archive: nil, subscription: provider)
        func manualList() -> ManualLocationList {
            ManualLocationList(state, catalogue: LocationCatalogue(state.servers, favoritesOnly: false))
        }
        XCTAssertTrue(manualList().rows.isEmpty)
        let names = ["Подписка закончилась · idrug.pw", "Продлите подписку", "Обновите подписку"]
        state.servers.append(contentsOf: names.map { node($0) })
        XCTAssertEqual(manualList().rows.map(\.id), names)
        state.servers.removeLast()
        XCTAssertEqual(manualList().rows.map(\.id), Array(names.prefix(2)))
    }

    func testStarUpdatesDoNotChangeEarlierSnapshotsOrTheOtherSubscription() throws {
        let own = StoredSubscription(id: UUID(), official: true, source: URL(string: "https://example.org/a"))
        let other = StoredSubscription(id: UUID(), official: false, source: URL(string: "https://example.org/b"))
        var state = LibraryState()
        try state.install([node("same")], archive: nil, subscription: own)
        try state.install([node("same")], archive: nil, subscription: other)
        var cache = LocationCatalogCache()
        let before = cache.snapshot(state.servers, favoritesOnly: false)
        XCTAssertFalse(cache.snapshot(state.servers, favoritesOnly: true).hasFavorites)

        state.servers[1].favorite = true
        cache.updateFavorite(at: 1, in: state.servers)
        let updated = cache.snapshot(state.servers, favoritesOnly: true)
        XCTAssertTrue(updated.hasFavorites)
        XCTAssertEqual(updated.groups[other.id]?.sections.first?.servers.first?.offset, 1)
        XCTAssertTrue(updated.groups[own.id]?.sections.isEmpty == true)
        XCTAssertFalse(before.hasFavorites)
        XCTAssertEqual(before.groups[other.id]?.sections.first?.servers.first?.favorite, false)
        state.servers[1].favorite = false
        cache.updateFavorite(at: 1, in: state.servers)
        XCTAssertFalse(cache.snapshot(state.servers, favoritesOnly: true).hasFavorites)
        XCTAssertTrue(updated.hasFavorites)
    }

    func testCachedFavoritesFollowFirstVisibleSourceOrderForEqualPriorities() throws {
        var servers = [
            node("first"), node("second", kind: "WireGuard", favorite: true), node("third", favorite: true),
            node("fourth", kind: "AmneziaWG"), node("fifth", kind: "TROJAN · TCP")
        ]
        var cache = LocationCatalogCache()
        for index in servers.indices {
            let actual = try XCTUnwrap(cache.snapshot(servers, favoritesOnly: true).groups[nil]?.sections)
            let expected = LocationSection.catalogue(servers, favoritesOnly: true)
            XCTAssertEqual(actual.map(\.id), expected.map(\.id))
            XCTAssertEqual(actual.map { $0.servers.map(\.id) }, expected.map { $0.servers.map(\.id) })
            servers[index].favorite.toggle()
            cache.updateFavorite(at: index, in: servers)
        }
    }

    func testLatencyTargetsUseOnlyVisibleTCPRowsAndRejectStaleOffsets() throws {
        let nodes = [node("a"), node("b", favorite: true), node("c", kind: "WireGuard", favorite: true)]
        var cache = LocationCatalogCache()
        let full = cache.snapshot(nodes, favoritesOnly: false)
        let starred = cache.snapshot(nodes, favoritesOnly: true)
        let first = try XCTUnwrap(full.groups[nil]?.sections.first?.servers.first)
        let second = try XCTUnwrap(starred.groups[nil]?.sections.first?.servers.first)
        XCTAssertEqual(full.probeTargets(nodes, only: nil), [0, 1])
        XCTAssertEqual(starred.probeTargets(nodes, only: nil), [1])
        XCTAssertEqual(starred.probeTargets(nodes, only: second), [1])
        XCTAssertTrue(starred.probeTargets(nodes, only: first).isEmpty)
        XCTAssertTrue(starred.probeTargets([nodes[0]], only: second).isEmpty)
        XCTAssertTrue(full.probeTargets([nodes[1], nodes[0], nodes[2]], only: second).isEmpty)
    }

    func testExpiredGroupDoesNotOfferStarOrLatencyActions() {
        let names = ["Подписка закончилась · idrug.pw", "Продлите подписку", "Обновите подписку"]
        var nodes = names.map { node($0) }
        var cache = LocationCatalogCache()
        XCTAssertTrue(cache.snapshot(nodes, favoritesOnly: false).allExpired)
        nodes[2].favorite = true
        cache.updateFavorite(at: 2, in: nodes)
        let filtered = cache.snapshot(nodes, favoritesOnly: true)
        XCTAssertTrue(filtered.allExpired)
        XCTAssertFalse(filtered.hasFavorites)
        XCTAssertFalse(filtered.canMeasure)
        XCTAssertTrue(filtered.probeTargets(nodes, only: nil).isEmpty)
        XCTAssertFalse(LocationCatalogue([], favoritesOnly: false).allExpired)
    }

    func testGridAdaptsToUsableWidthInBothDirections() {
        let widths: [CGFloat] = [0, 320, 329, 330, 375, 430, 479, 480, 640, 1024, 390, 280]
        XCTAssertEqual(widths.map { LocationGridRows.columnCount(for: $0) },
                       [1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 2, 1])
    }

    func testGridKeepsIncompleteRowsAndStableIdentities() throws {
        let nodes = (0..<7).map { node(String($0)) }
        let rows = try XCTUnwrap(LocationSection.catalogue(nodes).first?.servers)
        XCTAssertTrue(LocationGridRows([], columns: 2).isEmpty)
        XCTAssertEqual(LocationGridRows(rows, columns: 2).map(\.index), [0, 2, 4, 6])
        XCTAssertEqual(LocationGridRows(rows, columns: 3).map(\.id), ["0", "3", "6"])
        for row in rows {
            XCTAssertEqual(row.protocolSummary, nodes[row.offset].protocolSummary)
            XCTAssertEqual(row.displayName.icon, "🇩🇪")
        }
    }

    func testProbeQueueDropsOldGenerationAndStopsScheduling() async {
        await Self.checkProbeQueue()
    }

    @MainActor private static func checkProbeQueue() async {
        let server = Server(id: "probe", name: "probe", kind: "VLESS", config: Data())
        var accepted = LocationProbeQueue.Batch()
        var scheduled = [Int]()
        await LocationProbeQueue.run(
            targets: Array(0..<50),
            isCurrent: { false },
            server: { scheduled.append($0); return server },
            measure: { _ in 100 },
            publish: { accepted.merge($0) { _, last in last } }
        )
        XCTAssertTrue(scheduled.isEmpty)
        XCTAssertTrue(accepted.isEmpty)

        await LocationProbeQueue.run(
            targets: Array(0..<50),
            isCurrent: { scheduled.count < 5 },
            server: { scheduled.append($0); return server },
            measure: { _ in 100 },
            publish: { accepted.merge($0) { _, last in last } }
        )
        XCTAssertEqual(scheduled, [0, 1, 2, 3, 4])
        XCTAssertTrue(accepted.isEmpty)

        await LocationProbeQueue.run(
            targets: [0],
            isCurrent: { true },
            server: { _ in server },
            measure: { _ in 17 },
            publish: { accepted.merge($0) { _, last in last } }
        )
        XCTAssertEqual(accepted, [LocationProbeSection(server): ["probe": 17]])
    }

    func testLatencyBatchOnlyTouchesItsOwnerAndItsProtocol() async throws {
        try await Self.checkProbeBatches()
    }

    @MainActor private static func checkProbeBatches() async throws {
        var state = LibraryState()
        for index in 0..<12 {
            let item = StoredSubscription(id: UUID(), official: index == 0,
                                          source: URL(string: "https://example.org/\(index)"))
            let nodes = [
                Server(id: "a", name: "Regular", kind: "VLESS", config: Data()),
                Server(id: "b", name: "Smart", kind: "VLESS", config: Data(), locationKind: .smart)
            ]
            try state.install(nodes, archive: nil, subscription: item)
        }
        let catalog = LocationCatalogue(state.servers, favoritesOnly: false)
        let expected = try XCTUnwrap(catalog.groups[state.subscriptions[4].id]?.sections.first)
        let targets = catalog.probeTargets(state.servers, only: expected.servers.first)
        var touched = Set<LocationProbeSection>()
        await LocationProbeQueue.run(
            targets: targets, isCurrent: { true },
            server: { state.servers[$0] }, measure: { _ in 55 },
            publish: { touched.formUnion($0.keys) }
        )
        XCTAssertEqual(catalog.groups.values.reduce(0) { $0 + $1.sections.count }, 24)
        XCTAssertEqual(touched, [LocationProbeSection(expected)])
    }

    func testCancellationBoundsActiveProbesAndAllowsImmediateRestart() async throws {
        try await Self.checkProbeCancellation()
    }

    @MainActor private static func checkProbeCancellation() async throws {
        let server = Server(id: "s", name: "test", kind: "VLESS", config: Data())
        var published: [LocationProbeQueue.Batch] = []
        var scheduled = [Int]()
        let job = Task {
            await LocationProbeQueue.run(
                targets: Array(0..<500),
                isCurrent: { true },
                server: { i in scheduled.append(i); return server },
                measure: { _ in
                    try await Task.sleep(for: .seconds(10))
                    return 44
                },
                publish: { published.append($0) }
            )
        }
        defer { job.cancel() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while scheduled.count < 5, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        job.cancel()
        await job.value
        XCTAssertTrue(published.isEmpty)
        XCTAssertEqual(scheduled, [0, 1, 2, 3, 4])
        await LocationProbeQueue.run(
            targets: [32], isCurrent: { true },
            server: { i in scheduled.append(i); return server },
            measure: { _ in 12 },
            publish: { published.append($0) }
        )
        XCTAssertEqual(scheduled, [0, 1, 2, 3, 4, 32])
        XCTAssertEqual(published, [[LocationProbeSection(server): ["s": 12]]])
    }

    func testTrafficCancellationReachesRequest() async {
        let request = Task<Void, Never> { try? await Task.sleep(for: .seconds(1)) }
        let owner = Task { await TrafficSampling.waitForRequest(request) }
        owner.cancel()
        await owner.value
        XCTAssertTrue(request.isCancelled)
    }

    func testTrafficCancellationReleasesQueueAndOnlyReplaysManualTapsInForeground() {
        var queue = TunnelPollQueue()
        for foreground in [false, true] {
            for cancelled in [false, true] {
                for manual in [false, true] {
                    for pending in [false, true] {
                        XCTAssertTrue(queue.enqueue(diagnostics: false))
                        if manual { XCTAssertFalse(queue.enqueue(diagnostics: true)) }
                        let included = queue.takeSampleRequest()
                        if pending { XCTAssertFalse(queue.enqueue(diagnostics: true)) }
                        let result = TrafficSampling.finishRequest(
                            &queue, foreground: foreground, cancelled: cancelled, includedManual: included
                        )
                        if !foreground {
                            XCTAssertEqual(result, .discard)
                        } else if pending || (manual && cancelled) {
                            XCTAssertEqual(result, .refresh)
                        } else {
                            XCTAssertEqual(result, cancelled ? .discard : .apply)
                        }
                    }
                }
            }
        }
        XCTAssertTrue(queue.enqueue(diagnostics: false))
        XCTAssertFalse(queue.takeSampleRequest())
        XCTAssertFalse(queue.finishAndNeedsRefresh())
    }

    func testTrafficCadenceRestoresAfterIdleAndKeepsDiagnostics() throws {
        var sampling = TrafficSampling()
        let now = Date(timeIntervalSince1970: 3600)
        let due = now.addingTimeInterval(-57)
        XCTAssertNil(TrafficSampling.Mode.stopped.firstDelay(now: now, lastMemory: due, lastJournal: now))
        XCTAssertEqual(TrafficSampling.Mode.visible.firstDelay(now: now, lastMemory: due, lastJournal: now), .milliseconds(250))
        XCTAssertEqual(TrafficSampling.Mode.diagnostics.firstDelay(now: now, lastMemory: due, lastJournal: now), .seconds(3))
        XCTAssertEqual(TrafficSampling.Mode.diagnostics.firstDelay(now: now, lastMemory: now, lastJournal: due), .seconds(3))
        XCTAssertEqual(TrafficSampling.Mode.diagnostics.firstDelay(now: now, lastMemory: .distantPast, lastJournal: now), .seconds(60))
        var elapsed = Duration.zero
        var requests = 0
        while elapsed < .seconds(600) {
            requests += 1
            sampling.record(sent: 42, received: 99)
            elapsed += try XCTUnwrap(sampling.interval(mode: .visible, lowPower: false))
        }
        XCTAssertEqual(requests, 152) // Fixed 2-second cadence would issue 300 queries.
        XCTAssertEqual(sampling.interval(mode: .visible, lowPower: false), .seconds(4))
        sampling.record(sent: 42, received: 100)
        XCTAssertEqual(sampling.interval(mode: .visible, lowPower: false), .seconds(2))
        XCTAssertEqual(sampling.interval(mode: .visible, lowPower: true), .seconds(5))
        XCTAssertEqual(sampling.interval(mode: .diagnostics, lowPower: false), .seconds(60))
        XCTAssertNil(sampling.interval(mode: .stopped, lowPower: false))
    }

    func testTrafficRestoresLatestHiddenSampleAndFormatsOnlyChanges() {
        var sampling = TrafficSampling()
        var formats = 0
        func format(_ n: UInt64) -> String {
            formats += 1
            return Usage.formatBytes(n)
        }
        XCTAssertNil(sampling.render(using: format))
        sampling.record(sent: 0, received: 0)
        _ = sampling.render(using: format)
        XCTAssertEqual(formats, 2)
        for i in 1...100 {
            sampling.record(sent: 0, received: UInt64(i))
            _ = sampling.render(using: format)
        }
        XCTAssertEqual(formats, 102)
        for i in 101...200 {
            sampling.record(sent: 0, received: UInt64(i))
        }
        XCTAssertEqual(formats, 102)
        let labels = sampling.render(using: format)
        XCTAssertEqual(labels?.sent, Usage.formatBytes(0))
        XCTAssertEqual(labels?.received, Usage.formatBytes(200))
        XCTAssertEqual(sampling.render(using: format), labels)
        XCTAssertEqual(formats, 103)
        sampling = TrafficSampling()
        XCTAssertNil(sampling.render(using: format))
    }
}

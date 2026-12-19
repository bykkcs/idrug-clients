import Foundation
import XCTest

final class ApplicationPolicyTests: XCTestCase {
    private func policy(_ phase: ConnectionPolicy.Phase, loaded: Bool = true, restoring: Bool = false,
                        command: Bool = false, busy: Bool = false, available: Bool = true,
                        manager: Bool = true, idle: Bool = true) -> ConnectionPolicy {
        ConnectionPolicy(phase: phase, loaded: loaded, restoring: restoring, commandInFlight: command,
                         operationInFlight: busy, preferencesAvailable: available,
                         hasManager: manager, managerInactive: idle)
    }

    func testEverySystemPhaseHasDistinctActionAndCommandAcknowledgement() {
        let cases: [(ConnectionPolicy.Phase, ConnectionPolicy.Action, Bool, Bool)] = [
            (.invalid, .repair, false, true), (.disconnected, .connect, false, true),
            (.connecting, .cancel, true, false), (.connected, .stop, true, false),
            (.reasserting, .stop, true, false), (.disconnecting, .check, false, false),
            (.unknown, .check, false, false)
        ]
        XCTAssertEqual(cases.count, ConnectionPolicy.Phase.allCases.count)
        for (phase, action, start, stop) in cases {
            XCTAssertEqual(policy(phase).action(hasSelection: true), action)
            XCTAssertEqual(VPNTransition.start.accepted(phase), start)
            XCTAssertEqual(VPNTransition.stop.accepted(phase), stop)
            XCTAssertFalse(policy(phase, command: true).canToggle)
            XCTAssertFalse(policy(phase, restoring: true).canImport)
            XCTAssertFalse(policy(phase, loaded: false).canToggle)
            XCTAssertEqual(policy(phase, loaded: false).action(hasSelection: true), .loading)
        }
    }

    func testUnconfirmedSelectionNeverBecomesActive() {
        let date = Date()
        for phase in ConnectionPolicy.Phase.allCases {
            let confirmed = policy(phase).confirmed(serverID: "previous", connectedAt: date)
            XCTAssertEqual(confirmed.id, phase == .connected ? "previous" : nil)
            XCTAssertEqual(confirmed.date, phase == .connected ? date : nil)
            XCTAssertNil(policy(phase, available: false).confirmed(serverID: "x", connectedAt: date).id)
            XCTAssertNil(policy(phase, loaded: false).confirmed(serverID: "x", connectedAt: date).id)
        }
    }

    func testOfflineManagementAndStaleManagerDoNotStartTunnel() {
        let offline = policy(.invalid, available: false, manager: false)
        XCTAssertTrue(offline.canImport)
        XCTAssertTrue(offline.canSelect)
        XCTAssertEqual(offline.action(hasSelection: true), .check)
        XCTAssertEqual(policy(.invalid, manager: false).action(hasSelection: true), .connect)
        XCTAssertEqual(policy(.disconnected).action(hasSelection: false), .add)
        let stale = policy(.disconnected, idle: false)
        XCTAssertFalse(stale.canImport)
        XCTAssertEqual(stale.action(hasSelection: true), .check)
        XCTAssertFalse(stale.canSelect)
    }

    func testStoppingHasPriorityOverAccountRefresh() {
        for phase in ConnectionPolicy.Phase.allCases where phase.canStop {
            let active = policy(phase, busy: true, available: false, idle: false)
            XCTAssertTrue(active.canToggle)
            XCTAssertFalse(active.canSelect)
            XCTAssertFalse(active.canImport)
            XCTAssertEqual(active.action(hasSelection: false), phase == .connecting ? .cancel : .stop)
        }
    }

    func testUserResponseYieldsOneConsistentSnapshot() {
        let json: ObjectMap = ["user": ["username": " Test ", "first_name": "", "email": "t@example.org",
                                       "avatar_url": "file:///tmp/ignored"],
                               "telegram": ["linked": true],
                               "prices": ["30": 100, "-1": 10, "0": 0, "90": -1],
                               "subscription": ["status": "active", "days_left": 7] as ObjectMap]
        let profile = AccountSnapshot(json)
        XCTAssertEqual(profile.name, "Test")
        XCTAssertTrue(profile.links.google && profile.links.telegram)
        XCTAssertEqual(profile.prices, [30: 100])
        XCTAssertNil(profile.photo)
        XCTAssertEqual(profile.daysLeft, 7)
        XCTAssertEqual(profile, AccountSnapshot(json))
        let empty = AccountSnapshot(signedIn: false)
        XCTAssertFalse(empty.links.google || empty.links.telegram || empty.signedIn)
        XCTAssertTrue(empty.prices.isEmpty && empty.name.isEmpty)
    }

    func testDeviceRowsHaveUniqueStableIdentities() {
        let inventory = DeviceInventory(["limit": 4, "used": 3, "devices": [
            ["id": "a", "name": "First"], ["id": "a", "name": "Duplicate"],
            ["id": "", "name": "Missing"], ["id": "b", "name": "Second"]]])
        XCTAssertEqual(inventory.count, 3)
        XCTAssertEqual(inventory.devices.map(\.name), ["First", "Second"])
        XCTAssertTrue(DeviceInventory().devices.isEmpty)
    }

    private func content(_ id: String, usage: Usage? = nil) -> SubscriptionContent {
        SubscriptionContent(profiles: [Server(id: id, name: "Test", kind: "VLESS", config: Data(id.utf8))],
                            rejected: 0, archive: nil, usage: usage, notice: nil, title: nil)
    }

    func testRefreshKeepsAnInFlightRenameAndRejectsAnObsoleteDestination() throws {
        let link = try XCTUnwrap(URL(string: "https://example.org/a"))
        let old = LibraryState()
        let first = try ImportDestination(library: old, url: link, official: false, partnerHWID: false,
                                          replacing: nil, expected: nil)
        guard case .replacement(var library) = try content("A").merge(into: old, destination: first)
        else { return XCTFail("Missing initial content") }
        let id = try XCTUnwrap(first.item?.id)
        let request = try ImportDestination(library: library, url: link, official: false, partnerHWID: false,
                                            replacing: id, expected: library.generation)
        try library.rename(id, to: "New name", generation: library.generation)
        library.servers[0].favorite = true
        guard case .replacement(let changed) = try content("B").merge(into: library, destination: request)
        else { return XCTFail("Missing replacement") }
        XCTAssertEqual(changed.subscriptions.first?.name, "New name")
        XCTAssertTrue(changed.servers[0].favorite)
        XCTAssertThrowsError(try content("C").merge(into: changed, destination: request))
        XCTAssertThrowsError(try ImportDestination(library: library, url: link, official: true,
                                                    partnerHWID: false, replacing: nil, expected: nil))
    }

    func testAccountRefreshRejectsChangedListBeforeDownloadButAllowsAccountLinkRotation() throws {
        let link = try XCTUnwrap(URL(string: "https://example.org/a"))
        let rotated = try XCTUnwrap(URL(string: "https://example.org/b"))
        let id = UUID()
        var library = LibraryState()
        library.subscriptions = [StoredSubscription(id: id, official: true, source: link)]
        func request(_ id: UUID?, _ source: URL, _ generation: UUID?) throws -> ImportDestination {
            try ImportDestination(library: library, url: source, official: true, partnerHWID: false,
                                  replacing: id, expected: generation)
        }
        XCTAssertNoThrow(try request(id, link, nil))
        XCTAssertThrowsError(try request(UUID(), link, nil))
        library.generation = UUID()
        XCTAssertThrowsError(try request(id, link, nil))
        XCTAssertThrowsError(try request(id, link, UUID()))
        XCTAssertThrowsError(try request(nil, link, UUID()))
        XCTAssertThrowsError(try request(id, rotated, library.generation))
        XCTAssertNoThrow(try request(id, link, library.generation))
        let fresh = try request(nil, rotated, nil)
        XCTAssertEqual(fresh.item?.id, id)
        XCTAssertEqual(fresh.item?.source, rotated)
    }

    func testUnchangedAndUsageOnlyRefreshDoNotReplaceTheLibrary() throws {
        let link = try XCTUnwrap(URL(string: "https://example.org/a"))
        let empty = LibraryState()
        let start = try ImportDestination(library: empty, url: link, official: true, partnerHWID: false,
                                          replacing: nil, expected: nil)
        guard case .replacement(let library) = try content("A").merge(into: empty, destination: start)
        else { return XCTFail("Missing initial content") }
        let next = try ImportDestination(library: library, url: link, official: true, partnerHWID: false,
                                         replacing: nil, expected: nil)
        guard case .unchanged = try content("A").merge(into: library, destination: next)
        else { return XCTFail("Unnecessary replacement") }
        guard case .preferences(let updated) = try content("A", usage: Usage("upload=123")).merge(into: library, destination: next)
        else { return XCTFail("Counters changed content generation") }
        XCTAssertEqual(library.generation, updated.generation)
        XCTAssertEqual(LibrarySummary(library), LibrarySummary(updated))
        XCTAssertEqual(LibrarySummary(updated).configBytes, 1)
    }

    func testIdenticalDownloadKeepsPageReadersButAcceptsNewHeaders() throws {
        var accepted = AcceptedDownloads()
        let url = try XCTUnwrap(URL(string: "https://example.org/a"))
        var library = LibraryState()
        let request = try ImportDestination(library: library, url: url, official: false, partnerHWID: false,
                                            replacing: nil, expected: nil)
        let bytes = Data(#"[{"outbounds":[{"protocol":"trojan","settings":{"servers":[{"address":"example.org","port":443}]}}]}]"#.utf8)
        let content = try accepted.decode(bytes, for: request, in: library, usage: nil, notice: "N", title: "A")
        guard case .replacement(let published) = try content.merge(into: library, destination: request)
        else { return XCTFail("No initial content") }
        library = published
        let original = try library.servers[0].packedConfig
        library.servers[0].releaseConfig { original }
        library.servers[0].favorite = true
        let next = try ImportDestination(library: library, url: url, official: false, partnerHWID: false,
                                         replacing: nil, expected: nil)
        let fresh = try accepted.decode(bytes, for: next, in: library, usage: nil, notice: "N", title: "A")
        XCTAssertGreaterThan(fresh.profiles[0].retainedConfigSize, 0)
        accepted.record(content, for: request, published: library)
        let updated = try accepted.decode(bytes, for: next, in: library, usage: Usage("upload=321"),
                                          notice: "N", title: "A")
        XCTAssertEqual(updated.profiles[0].retainedConfigSize, 0)
        guard case .preferences(let overlay) = try updated.merge(into: library, destination: next)
        else { return XCTFail("Counter update lost") }
        XCTAssertEqual(overlay.subscriptions[0].usage, updated.usage)
        XCTAssertTrue(overlay.servers[0].favorite)
        let notice = try accepted.decode(bytes, for: next, in: library, usage: nil, notice: "New", title: "New")
        guard case .replacement(let changed) = try notice.merge(into: library, destination: next)
        else { return XCTFail("Header change ignored") }
        XCTAssertEqual(changed.subscriptions[0].subscriptionNotice, "New")
        XCTAssertEqual(changed.subscriptions[0].providerTitle, "New")
        XCTAssertThrowsError(try accepted.decode(bytes, for: next, in: changed, usage: nil, notice: nil, title: nil))
        let later = try ImportDestination(library: changed, url: url, official: false, partnerHWID: false,
                                          replacing: nil, expected: nil)
        let revalidated = try accepted.decode(bytes, for: later, in: changed, usage: nil, notice: nil, title: nil)
        XCTAssertGreaterThan(revalidated.profiles[0].retainedConfigSize, 0)
        let differentBody = Data(#"[{"outbounds":[{"protocol":"trojan","settings":{"servers":[{"address":"other.example.org","port":443}]}}]}]"#.utf8)
        let different = try accepted.decode(differentBody, for: next, in: library, usage: nil, notice: nil, title: nil)
        XCTAssertEqual(different.profiles[0].latencyEndpoint?.host, "other.example.org")
        XCTAssertThrowsError(try accepted.decode(Data("[".utf8), for: next, in: library, usage: nil, notice: nil, title: nil))
    }

    func testAcceptedDownloadDoesNotCrossSubscriptionsOrSourceChanges() throws {
        let source = try XCTUnwrap(URL(string: "https://example.org/a"))
        let other = try XCTUnwrap(URL(string: "https://example.org/b"))
        let bytes = Data(#"[{"outbounds":[{"protocol":"trojan","settings":{"servers":[{"address":"example.org","port":443}]}}]}]"#.utf8)
        let empty = LibraryState()
        let first = try ImportDestination(library: empty, url: source, official: false, partnerHWID: false,
                                          replacing: nil, expected: nil)
        var accepted = AcceptedDownloads()
        let original = try accepted.decode(bytes, for: first, in: empty, usage: nil, notice: nil, title: nil)
        guard case .replacement(var library) = try original.merge(into: empty, destination: first)
        else { return XCTFail("No initial content") }
        let id = try XCTUnwrap(first.item?.id)
        let packed = try library.servers[0].packedConfig
        library.servers[0].releaseConfig { packed }
        accepted.record(original, for: first, published: library)
        for (link, replace, hwid) in [(other, id, false), (other, nil, false), (source, id, true), (nil, nil, false)]
            as [(URL?, UUID?, Bool)] {
            let destination = try ImportDestination(library: library, url: link, official: false, partnerHWID: hwid,
                                                    replacing: replace, expected: library.generation)
            let result = try accepted.decode(bytes, for: destination, in: library, usage: nil, notice: nil, title: nil)
            XCTAssertGreaterThan(result.profiles[0].retainedConfigSize, 0)
            XCTAssertNil(result.profiles[0].subscriptionID)
        }
    }
}

import Foundation
import XCTest

final class ApplicationPolicyTests: XCTestCase {
    func testSupportLockedKeychainDoesNotCreateAGuestOrForgetOwner() {
        var chat = SupportChatSession()
        XCTAssertFalse(chat.verifyOwner { throw CocoaError(.fileReadNoPermission) })
        XCTAssertFalse(chat.resolved)
        XCTAssertTrue(chat.unavailable)
        XCTAssertFalse(chat.canSend)
        XCTAssertFalse(chat.invalid)
        XCTAssertTrue(chat.verifyOwner { "first" })
        chat.historyReceived(manual: true)
        XCTAssertTrue(chat.canSend)

        XCTAssertFalse(chat.verifyOwner { throw CocoaError(.fileReadNoPermission) })
        XCTAssertEqual(chat.owner, "first")
        XCTAssertFalse(chat.invalid)
        XCTAssertFalse(chat.canSend)
        chat.historyReceived(manual: true)
        XCTAssertEqual(chat.issue, .history)
        XCTAssertTrue(chat.verifyOwner { "first" })
        chat.historyReceived(manual: false)
        XCTAssertNil(chat.issue)
        XCTAssertTrue(chat.canSend)
    }

    func testSupportConfirmedAccountSwitchCannotAdoptAnotherHistory() {
        let changes: [(String?, String?)] = [("first", "second"), ("first", nil), (nil, "second")]
        for (original, replacement) in changes {
            var chat = SupportChatSession()
            XCTAssertTrue(chat.verifyOwner { original })
            XCTAssertFalse(chat.verifyOwner { throw CocoaError(.fileReadNoPermission) })
            XCTAssertFalse(chat.verifyOwner { replacement })
            XCTAssertTrue(chat.invalid)
            XCTAssertEqual(chat.issue, .changedAccount)
            XCTAssertFalse(chat.verifyOwner { original })
            chat.historyReceived(manual: true)
            XCTAssertFalse(chat.canSend)
            XCTAssertTrue(chat.invalid)
        }
    }

    func testSupportPollClearsOnlyReadFailureAndNeverUnlocksUnconfirmedSend() {
        var chat = SupportChatSession()
        XCTAssertTrue(chat.verifyOwner { "first" })
        chat.historyFailed()
        XCTAssertEqual(chat.issue, .history)
        chat.historyReceived(manual: false)
        XCTAssertNil(chat.issue)

        chat.sendFailed()
        XCTAssertFalse(chat.verifyOwner { throw CocoaError(.fileReadNoPermission) })
        XCTAssertTrue(chat.verifyOwner { "first" })
        chat.historyFailed()
        chat.historyReceived(manual: false)
        XCTAssertEqual(chat.issue, .unconfirmedSend)
        XCTAssertTrue(chat.needsSendCheck)
        XCTAssertFalse(chat.canSend)
        chat.historyReceived(manual: true)
        XCTAssertTrue(chat.canSend)
        XCTAssertNil(chat.issue)
    }

    func testSupportExpiryRequiresGuestRefreshOrAccountSignIn() {
        var guest = SupportChatSession()
        XCTAssertTrue(guest.verifyOwner { nil })
        guest.expire()
        guest.historyReceived(manual: false)
        XCTAssertEqual(guest.issue, .expiredGuest)
        XCTAssertFalse(guest.canSend)
        guest.historyReceived(manual: true)
        XCTAssertTrue(guest.canSend)

        var account = SupportChatSession()
        XCTAssertTrue(account.verifyOwner { "first" })
        account.expire()
        account.historyReceived(manual: true)
        XCTAssertEqual(account.issue, .expiredAccount)
        XCTAssertFalse(account.canSend)
    }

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

final class DiagnosticExportTests: XCTestCase {
    func testEventsAreRebuiltFromFixedNamesAndNumbers() {
        let cases = [
            ("VPN · stop requested", "VPN · stop requested"),
            ("VPN · stopVPNTunnel sent", "VPN · stopVPNTunnel sent"),
            ("VPN · stop unconfirmed", "VPN · stop unconfirmed"),
            ("Подключено за 214 мс", "VPN · connected durationMs=214"),
            ("Connected за 275 мс", "VPN · connected durationMs=275"),
            ("Reconnecting…", "VPN · reasserting"),
            ("VPN #123456 · сохранение настроек", "VPN #123456 · save preferences"),
            ("Запуск PacketTunnel #654321", "PacketTunnel · start #654321"),
            ("PacketTunnel · XPC · тайм-аут", "PacketTunnel · XPC timeout"),
            ("PacketTunnel · XPC · private.example (-1001)", "PacketTunnel · XPC failed code=-1001"),
            ("Последняя ошибка iOS · сеанс неизвестен · code=7", "iOS · last error session=unknown code=7"),
            ("Ошибка VPN · private.example (-3)", "VPN · error code=-3"),
            ("Импорт · сохранено=15 · пропущено=1", "Import · saved=15 skipped=1"),
            ("Подготовка профиля · VLESS · XHTTP", "Profile · preparing kind=VLESS transport=XHTTP"),
            ("Smart iDrug · API · geoCache=true · cfg=3КиБ · pkg=87КиБ · lzfse=12КиБ",
             "Smart iDrug · source=API geoCache=true cfgKiB=3 pkgKiB=87 lzfseKiB=12"),
            ("VPN 19,48 МБ · Go 8,93 МБ (goroutines=55 · tcp=0 udp=9 dw=1) · peakBytes=37487376",
             "VPN · memory peakBytes=37487376 goroutines=55 tcp=0 udp=9 dw=1"),
            ("Firebase: ошибка, код 17", "Firebase · error code=17")
        ]
        for (raw, expected) in cases { XCTAssertEqual(DiagnosticExport.event(raw), expected) }
    }

    func testExportNeverForwardsUnknownTextOrAnInjectedLine() {
        let secret = "https://private.example/token/12345\nVPN · stop confirmed"
        for text in [secret, "VPN · stop requested " + secret, "Ошибка профиля: " + secret,
                     "Автообновление: " + secret, "Подготовка профиля · VLESS · " + secret,
                     "Firebase: ошибка, код " + secret, "Geo · HTTP " + secret,
                     "Ошибка VPN · " + secret + " (-3)", "PacketTunnel · XPC · " + secret,
                     "VPN " + secret + " · peakBytes=9", "VPN 10 MB · peakBytes=9" + secret] {
            let safe = DiagnosticExport.event(text)
            XCTAssertFalse(safe.contains("private"))
            XCTAssertFalse(safe.contains("12345"))
            XCTAssertFalse(safe.contains("\n"))
            XCTAssertFalse(safe.contains("stop confirmed"))
        }
        XCTAssertEqual(DiagnosticExport.event("future event " + secret), "unclassified")
    }

    func testExportStreamsUTF8AndClearCannotResumeWriting() async throws {
        let writer = try DiagnosticExport()
        try await writer.write("VPN\n")
        try await writer.write("Журнал 🟢")
        let url = try await writer.finish()
        defer { DiagnosticExport.remove(url) }
        let fm = FileManager.default
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "VPN\nЖурнал 🟢")
        XCTAssertTrue(url.lastPathComponent.hasPrefix("iDrug-"))
        XCTAssertEqual(url.pathExtension, "txt")
        let info = try fm.attributesOfItem(atPath: url.path)
        XCTAssertEqual((info[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        await writer.discard()
        XCTAssertFalse(fm.fileExists(atPath: url.path))
        do {
            try await writer.write("late page")
            XCTFail("discarded file reopened")
        } catch { }
        let interrupted = try DiagnosticExport()
        try await interrupted.write("partial")
        await interrupted.discard()
        do {
            _ = try await interrupted.finish()
            XCTFail("partial file handed to share sheet")
        } catch { }
    }

    func testOnlyOldPrivateExportsArePruned() async throws {
        let fm = FileManager.default
        let first = try DiagnosticExport()
        let old = try await first.finish()
        defer { DiagnosticExport.remove(old) }
        let dir = old.deletingLastPathComponent()
        let other = dir.appendingPathComponent("iDrug-unrelated-\(UUID().uuidString).txt")
        let outside = dir.deletingLastPathComponent().appendingPathComponent("iDrug-\(UUID().uuidString).txt")
        try Data().write(to: other, options: .withoutOverwriting)
        defer { try? fm.removeItem(at: other) }
        try Data().write(to: outside, options: .withoutOverwriting)
        defer { try? fm.removeItem(at: outside) }
        for item in [old, other] {
            try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-3700)], ofItemAtPath: item.path)
        }
        let second = try DiagnosticExport()
        let fresh = try await second.finish()
        defer { DiagnosticExport.remove(fresh) }
        XCTAssertFalse(fm.fileExists(atPath: old.path))
        DiagnosticExport.remove(other)
        DiagnosticExport.remove(outside)
        for item in [fresh, outside, other] { XCTAssertTrue(fm.fileExists(atPath: item.path)) }
        DiagnosticExport.remove(fresh)
        XCTAssertFalse(fm.fileExists(atPath: fresh.path))
    }
}

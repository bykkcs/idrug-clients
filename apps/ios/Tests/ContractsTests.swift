import XCTest

final class ContractsTests: XCTestCase {
    func testSessionExchangeRejectsUnusableBearerCredentials() throws {
        for token in ["", " ", "a b", "a\r\nb", "é", String(repeating: "a", count: 16_385)] {
            let direct = try JSONSerialization.data(withJSONObject: ["jwt": token])
            XCTAssertNil(SessionExchange.token(direct))
        }
        let duplicated = Data(#"{"redirect":"idrug://auth?jwt=first&jwt=second"}"#.utf8)
        let whitespace = Data(#"{"redirect":"idrug://auth?jwt=a%20b"}"#.utf8)
        XCTAssertNil(SessionExchange.token(duplicated))
        XCTAssertNil(SessionExchange.token(whitespace))
        XCTAssertEqual(SessionExchange.token(Data(#"{"jwt":"token.one"}"#.utf8)), "token.one")
        XCTAssertEqual(SessionExchange.token(Data(#"{"redirect":"idrug://auth?jwt=two"}"#.utf8)), "two")
    }

    func testSubscriptionURLAndLocalFileHaveDifferentBudgets() throws {
        let base = "https://example.org/"
        let limit = SubscriptionInput.maxURLBytes
        let valid = base + String(repeating: "a", count: limit - base.utf8.count)
        XCTAssertNotNil(try SubscriptionInput(valid).url)
        XCTAssertThrowsError(try SubscriptionInput(valid + "a"))
        XCTAssertThrowsError(try SubscriptionInput(base + String(repeating: "ф", count: limit / 3)))
        XCTAssertNil(try SubscriptionInput(String(repeating: "a", count: limit + 1)).url)
    }

    func testExpiredAccountListCannotMoveToAnotherLogin() throws {
        let source = try XCTUnwrap(URL(string: "https://example.org/one"))
        let old = StoredSubscription(id: UUID(), official: true, source: source)
        XCTAssertTrue(AccountResponse.canAdoptList(nil, source: nil))
        XCTAssertTrue(AccountResponse.canAdoptList(old, source: source.absoluteString))
        XCTAssertFalse(AccountResponse.canAdoptList(old, source: nil))
        XCTAssertFalse(AccountResponse.canAdoptList(old, source: "https://example.org/two"))
    }

    func testPromoRequiresNonnegativeWholeNumbers() throws {
        func quote(_ price: String) -> PromoQuote? {
            let data = Data(#"{"promo":{"final_price_rub":\#(price),"discount_rub":10,"bonus_days":1}}"#.utf8)
            return AccountResponse.quote(data, duration: 30, code: "TEST")
        }
        XCTAssertEqual(try XCTUnwrap(quote("0")).finalPriceRub, 0)
        XCTAssertEqual(try XCTUnwrap(quote("100")).discountRub, 10)
        for invalid in ["-1", "false", "1.5", "18446744073709551616", "null"] {
            XCTAssertNil(quote(invalid))
        }
    }

    func testAccountWebLinksRequireHTTPSHostAndNoUserInfo() {
        let valid = "https://pay.example.org/order?code=abc"
        XCTAssertEqual(AccountResponse.webURL(valid)?.absoluteString, valid)
        for invalid in ["", "http://example.org/", "https:/order", "https://", "https://name@example.org",
                        "https://name:password@example.org/", "https://example.org/\nnext"] {
            XCTAssertNil(AccountResponse.webURL(invalid))
        }
    }

    func testLibraryReadDoesNotTurnFailuresIntoAnEmptyDatabase() throws {
        let missing = try LibraryState.load { name in
            XCTAssertEqual(name, "library")
            return nil
        }
        XCTAssertEqual(missing, LibraryState())
        XCTAssertThrowsError(try LibraryState.load { _ in throw CocoaError(.fileReadNoPermission) })
        XCTAssertThrowsError(try LibraryState.load { _ in Data("broken".utf8) })
        var original = LibraryState()
        original.generation = UUID()
        let bytes = try JSONEncoder().encode(original)
        XCTAssertThrowsError(try LibraryState.load { name in
            if name == "library" { return bytes }
            throw CocoaError(.fileReadNoPermission)
        })
        XCTAssertEqual(try LibraryState.load { $0 == "library" ? bytes : nil }, original)
        XCTAssertEqual(try LibraryState.load { $0 == "library" ? bytes : Data("obsolete".utf8) }, original)
    }

    func testLibraryDoesNotRequireProviderPermissionOrAnInstalledProfile() {
        for mask in 0..<32 {
            let allowed = ProfileImportPolicy.allows(vpnLoaded: mask & 1 != 0, restoring: mask & 2 != 0,
                                                     inactive: mask & 4 != 0, vpnBusy: mask & 8 != 0,
                                                     managerInactive: mask & 16 != 0)
            XCTAssertEqual(allowed, mask == 21)
        }
    }

    func testOfflineRemovalRequiresNoSystemProfileOrOwner() {
        for mask in 0..<16 {
            let allowed = ProfileImportPolicy.canRemoveProfiles(
                preferencesAvailable: mask & 1 != 0, hasManager: mask & 2 != 0,
                inactive: mask & 4 != 0, hasFingerprint: mask & 8 != 0
            )
            XCTAssertEqual(allowed, mask & 1 != 0 || mask == 4)
        }
    }

    func testOnDemandWaitsForConnectionAndNeverStartsTwice() {
        var policy = DeferredOnDemand()
        policy.request("a")
        XCTAssertFalse(policy.begin(nonce: "a", connected: false, stopping: false))
        XCTAssertFalse(policy.begin(nonce: "b", connected: true, stopping: false))
        XCTAssertTrue(policy.begin(nonce: "a", connected: true, stopping: false))
        policy.request("b")
        XCTAssertFalse(policy.begin(nonce: "b", connected: true, stopping: false))
        policy.finish(nonce: "b")
        XCTAssertEqual(policy.writing, "a")
        policy.finish(nonce: "a")
        XCTAssertTrue(policy.begin(nonce: "b", connected: true, stopping: false))
        policy.finish(nonce: "b")
        XCTAssertFalse(policy.begin(nonce: "b", connected: true, stopping: false))
    }

    func testStopCancelsPendingOnDemandBeforeItCanArm() {
        var policy = DeferredOnDemand()
        policy.request("a")
        XCTAssertFalse(policy.begin(nonce: "a", connected: true, stopping: true))
        policy.request(nil)
        XCTAssertFalse(policy.begin(nonce: "a", connected: true, stopping: false))
    }

    func testNoClockDriftAcrossRepeatedStatusReads() {
        let start = Date(timeIntervalSince1970: 100)
        let smallChange = start.addingTimeInterval(0.005)
        XCTAssertEqual(VPNConnectionTime.normalized(smallChange, previous: start), start)
        XCTAssertEqual(VPNConnectionTime.normalized(nil, previous: start), start)
        XCTAssertEqual(VPNConnectionTime.normalized(smallChange, previous: nil), smallChange)
        let newSession = start.addingTimeInterval(0.2)
        XCTAssertEqual(VPNConnectionTime.normalized(newSession, previous: start), newSession)
    }

    func testStopCanFollowProgressButCannotTargetAReplacementSession() {
        let start = Date(timeIntervalSince1970: 100)
        let id = UUID()
        let connecting = VPNStopIntent(nonce: "a", connectedAt: nil, sessionID: id)
        XCTAssertTrue(connecting.matches(nonce: "a", connectedAt: start, sessionID: id))
        XCTAssertFalse(connecting.matches(nonce: "b", connectedAt: nil, sessionID: id))
        XCTAssertFalse(connecting.matches(nonce: "a", connectedAt: nil, sessionID: UUID()))
        let active = VPNStopIntent(nonce: "a", connectedAt: start, sessionID: id)
        XCTAssertTrue(active.matches(nonce: "a", connectedAt: nil, sessionID: id))
        XCTAssertTrue(active.matches(nonce: "a", connectedAt: start, sessionID: id))
        XCTAssertTrue(active.matches(nonce: "a", connectedAt: start.addingTimeInterval(0.005), sessionID: id))
        XCTAssertFalse(active.matches(nonce: "a", connectedAt: start.addingTimeInterval(0.005), sessionID: UUID()))
        XCTAssertFalse(active.matches(nonce: "b", connectedAt: start, sessionID: id))
        XCTAssertFalse(active.matches(nonce: "a", connectedAt: start.addingTimeInterval(1), sessionID: id))
        XCTAssertFalse(active.matches(nonce: "a", connectedAt: start, sessionID: nil))
    }

    func testPreferenceDeadlineForwardsResultAndIgnoresLateCallback() async throws {
        try await Self.checkPreferenceDeadline()
    }

    @MainActor private static func checkPreferenceDeadline() async throws {
        let value = try await VPNPreferenceDeadline.run { 42 }
        XCTAssertEqual(value, 42)
        do {
            try await VPNPreferenceDeadline.run { throw URLError(.noPermissionsToReadFile) }
            XCTFail("Missing error")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .noPermissionsToReadFile)
        }

        var pending: CheckedContinuation<Void, Never>?
        do {
            try await VPNPreferenceDeadline.run(timeout: .milliseconds(20)) {
                await withCheckedContinuation { pending = $0 }
            }
            XCTFail("Missing timeout")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }
        let late = try XCTUnwrap(pending)
        late.resume()
        await Task.yield()
        let retry = try await VPNPreferenceDeadline.run { 123 }
        XCTAssertEqual(retry, 123)
    }

    func testSubscriptionNoticePreservesProviderOrderAndParagraphs() {
        let announcement = "📣 Обновление\nВторая строка"
        let encoded = Data("  \(announcement)\n".utf8).base64EncodedString()
        let header = "  BaSe64:\(encoded)  "
        XCTAssertEqual(SubscriptionNotice.text(announce: header, description: "  Тариф  "),
                       announcement + "\n\nТариф")
        XCTAssertEqual(SubscriptionNotice.text(announce: announcement, description: header), announcement)
        XCTAssertEqual(SubscriptionNotice.text(announce: nil, description: "base64:SGVsbG8"), "Hello")
        XCTAssertEqual(SubscriptionNotice.text(announce: "  Текст ", description: " \t "), "Текст")
        XCTAssertNil(SubscriptionNotice.text(announce: nil, description: nil))
        XCTAssertNil(SubscriptionNotice.text(announce: "\r\n", description: "base64:ICA="))
    }

    func testSubscriptionNoticeRejectsInvalidOrOversizedFieldsIndependently() {
        let longText = String(repeating: "я", count: 2048)
        XCTAssertEqual(SubscriptionNotice.text(announce: longText, description: nil), longText)
        for invalid in ["base64:%%%", "base64:/w==", "base64:", "A\u{0}B", longText + "!",
                        "base64:" + Data((longText + "!").utf8).base64EncodedString(),
                        String(repeating: " ", count: 8192) + "x"] {
            XCTAssertEqual(SubscriptionNotice.text(announce: invalid, description: "Описание"), "Описание")
            XCTAssertEqual(SubscriptionNotice.text(announce: "Новость", description: invalid), "Новость")
        }
    }

    func testImportConsentIsBoundToOneOrigin() throws {
        let trusted = try SubscriptionInput("  https://idrug.pw/sub/test\n")
        XCTAssertFalse(trusted.external)
        XCTAssertEqual(trusted.origin, "idrug.pw:443")
        let partner = try SubscriptionInput("https://PARTNER.example.org:8443/sub/example?code=test")
        XCTAssertTrue(partner.external)
        XCTAssertEqual(partner.origin, "partner.example.org:8443")
        XCTAssertTrue(try SubscriptionInput("https://idrug.pw:8443/example").external)
        XCTAssertThrowsError(try SubscriptionInput("https://user@example.org/path"))
        XCTAssertThrowsError(try SubscriptionInput("https://example.org/a\nhttps://other.example.org/b"))
        XCTAssertThrowsError(try SubscriptionInput("https://"))
        XCTAssertThrowsError(try SubscriptionInput("  \n"))
    }

    func testLocalImportPreservesMultilineInput() throws {
        for value in ["vless://first\nvless://second", "{\n  \"profiles\": []\n}", "[Interface]\nAddress = 192.0.2.1"] {
            let input = try SubscriptionInput(value)
            XCTAssertEqual(input.text, value)
            XCTAssertNil(input.origin)
            XCTAssertFalse(input.external)
        }
    }

    func testIdleMemoryDoesNotRequestUnlimitedRelief() {
        XCTAssertEqual(IdleMemoryBudget.excess(0), 0)
        XCTAssertEqual(IdleMemoryBudget.excess(60_000_000), 0)
        XCTAssertEqual(IdleMemoryBudget.excess(110_000_000), 50_000_000)
        XCTAssertEqual(IdleMemoryBudget.excess(.max), Int.max)
    }

    func testProcessCPUTimeIsCumulative() throws {
        let start = try XCTUnwrap(AppCPU.milliseconds())
        XCTAssertGreaterThanOrEqual(start, 0)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(AppCPU.milliseconds()), start)
    }

    func testForegroundRefreshSupersedesAnOlderDetailedReplyOnlyOnce() {
        var queue = TunnelPollQueue()
        XCTAssertTrue(queue.enqueue(diagnostics: true))
        XCTAssertTrue(queue.takeSampleRequest())
        // Home → foreground while the first IPC call is outstanding.
        XCTAssertFalse(queue.enqueue(diagnostics: true))
        XCTAssertFalse(queue.enqueue(diagnostics: true))
        XCTAssertFalse(queue.enqueue(diagnostics: false))
        XCTAssertTrue(queue.finishAndNeedsRefresh())
        XCTAssertTrue(queue.enqueue(diagnostics: true))
        XCTAssertTrue(queue.takeSampleRequest())
        XCTAssertFalse(queue.finishAndNeedsRefresh())
    }

    func testClearingJournalDropsPendingRefreshAndKeepsSingleFlight() {
        var queue = TunnelPollQueue()
        XCTAssertTrue(queue.enqueue(diagnostics: false))
        XCTAssertFalse(queue.enqueue(diagnostics: true))
        XCTAssertTrue(queue.takeSampleRequest())
        XCTAssertFalse(queue.enqueue(diagnostics: true))
        queue.clearPending()
        XCTAssertFalse(queue.enqueue(diagnostics: false))
        XCTAssertFalse(queue.finishAndNeedsRefresh())
        XCTAssertTrue(queue.enqueue(diagnostics: false))
        XCTAssertFalse(queue.takeSampleRequest())
        XCTAssertFalse(queue.finishAndNeedsRefresh())
    }

    func testCombinedMemoryUsesPairedReadingsOnly() {
        var samples = CombinedFootprint()
        samples.record(app: 0, tunnel: 20_000_000)
        XCTAssertNil(samples.current)
        samples.record(app: 40_000_000, tunnel: 20_000_000)
        samples.record(app: 30_000_000, tunnel: 25_000_000)
        samples.record(app: UInt64.max, tunnel: 1)
        XCTAssertEqual(samples.maximum, CombinedFootprint.target)
        XCTAssertEqual(samples.current, 55_000_000)
        XCTAssertNil(CombinedFootprint().maximum)
    }

    func testSubscriptionSleepsUntilDueAndRespectsRetryWindow() {
        let now = Date(timeIntervalSinceReferenceDate: 1_000_000)
        func delay(_ age: TimeInterval?, attempt: TimeInterval = 600, hours: Int = 6) -> TimeInterval {
            SubscriptionRefreshPolicy.checkDelay(now: now, lastRefresh: age.map { now.addingTimeInterval(-$0) },
                lastAttempt: now.addingTimeInterval(-attempt), hours: hours)
        }
        XCTAssertEqual(delay(0), 21600)
        XCTAssertEqual(delay(60, hours: 1), 3540)
        XCTAssertEqual(delay(21599), 60)
        XCTAssertEqual(delay(nil), 60)
        XCTAssertEqual(delay(86400, attempt: 20), 280)
        XCTAssertEqual(delay(0, hours: Int.max), 86400)
    }

    func testSubscriptionRefreshInterval() {
        let now = Date(timeIntervalSinceReferenceDate: 1_000_000)
        func due(_ age: TimeInterval?, attempt: TimeInterval = 600, enabled: Bool = true, lowPower: Bool = false) -> Bool {
            SubscriptionRefreshPolicy.isDue(now: now, lastRefresh: age.map { now.addingTimeInterval(-$0) },
                lastAttempt: now.addingTimeInterval(-attempt), hours: 6, enabled: enabled, deferForPower: lowPower)
        }
        XCTAssertFalse(due(21599))
        XCTAssertTrue(due(21600))
        XCTAssertTrue(due(nil))
        XCTAssertFalse(due(nil, attempt: 299))
        XCTAssertFalse(due(86400, enabled: false))
        XCTAssertFalse(due(86400, lowPower: true))
    }

    func testServerDisplayName() {
        for name in ["🇪🇺 🧠 Лучший для вас", "🇩🇪 Германия 🍏", "🧑‍💻 Home", "🏳️‍🌈", "1️⃣ Test"] {
            let display = ServerDisplayName(name) { "🌐" }
            XCTAssertEqual(display.icon, String(name.first!))
            XCTAssertEqual(display.title, name)
        }
        XCTAssertEqual(ServerDisplayName("12 Berlin") { "🇩🇪" }.body, "12 Berlin")
        XCTAssertEqual(ServerDisplayName("Berlin 🇩🇪") { "🇩🇪" }.body, "Berlin 🇩🇪")
    }

    let flow = BrowserLogin(port:53022,state:"a1b2c3")
    func testLastMemoryContainsOnlyTypedMeasurements() throws {
        let data = Data(#"{"currentBytes":10,"peakBytes":14,"systemPeak":true,"tcp":2,"udp":1,"note":"private"}"#.utf8)
        let sample = try JSONDecoder().decode(TunnelMemorySnapshot.self, from: data)
        XCTAssertEqual(sample.description, "currentBytes=10 peakBytes=14 systemPeak=true tcp=2 udp=1")
        let stored = try JSONEncoder().encode(sample)
        XCTAssertFalse(String(decoding: stored, as: UTF8.self).contains("private"))
        XCTAssertThrowsError(try JSONDecoder().decode(TunnelMemorySnapshot.self, from: Data("old log".utf8)))
    }

    func testLogin() throws {
        let query = URLComponents(url:flow.address(),resolvingAgainstBaseURL:false)?.queryItems
        let target = try XCTUnwrap(query?.first?.value)
        XCTAssertEqual(target,"http://127.0.0.1:53022/auth?state=a1b2c3")
        let fixture = "GET /auth?state=a1b2c3&jwt=mock.value.test&id=3 HTTP/1.1\r\nHost: 127.0.0.1:53022\r\n\r\n"
        XCTAssertEqual(flow.parse(fixture),"mock.value.test")
        for (a,b) in [("53022","53023"),("a1b2c3","bad"),("GET","POST"),("jwt=","jwt=a&jwt="),("/auth?","/wrong?"),("jwt=","state=a1b2c3&jwt=")] {
            XCTAssertNil(flow.parse(fixture.replacingOccurrences(of:a,with:b)))
        }
        XCTAssertEqual(flow.token(from:URL(string:"idrug://auth?state=a1b2c3&jwt=mock")!),"mock")
        XCTAssertNil(flow.token(from:URL(string:"idrug://auth?jwt=mock")!))
    }

    func testReinstallPreservesSubscriptionModeAndHeaderWithoutDefaults() throws {
        typealias Mode = SubscriptionIdentity.Mode
        let official = try XCTUnwrap(URL(string: "https://idrug.pw/api/v1/example"))
        let external = try XCTUnwrap(URL(string: "https://example.org/feed"))
        for mode in Mode.allCases {
            var keychain: Data?
            let before = try Mode.restore(saved: nil, legacy: mode.rawValue) { keychain = $0 }
            let saved = try XCTUnwrap(keychain)
            let after = try Mode.restore(saved: saved, legacy: nil) { _ in XCTFail("Unexpected overwrite") }
            XCTAssertEqual(before, mode)
            XCTAssertEqual(after, mode)
            XCTAssertEqual(try Mode.restore(saved: saved, legacy: 1) { _ in XCTFail() }, mode)
            func hwid(_ url: URL, _ value: Mode, consent: Bool = false) -> String? {
                SubscriptionIdentity.headers(url: url, installation: "existing", os: "16",
                                             partnerHWID: consent, mode: value)["X-Hwid"]
            }
            XCTAssertEqual(hwid(official, before), hwid(official, after))
            XCTAssertNil(hwid(external, after))
            switch mode {
            case .disabled:
                XCTAssertNil(hwid(official, after))
                XCTAssertNil(hwid(external, after, consent: true))
            case .installation:
                XCTAssertEqual(hwid(official, after), "existing")
            case .domain:
                XCTAssertEqual(hwid(official, after), SubscriptionIdentity.scopedID(official, "existing"))
                XCTAssertNotEqual(hwid(official, after), hwid(external, after, consent: true))
            }
        }
    }

    func testHWIDModeFailsClosedOnDamagedRecordOrMigrationFailure() throws {
        typealias Mode = SubscriptionIdentity.Mode
        XCTAssertEqual(try Mode.restore(saved: nil, legacy: nil) { _ in XCTFail() }, .installation)
        for bytes in [Data(), Data([3]), Data([1, 0])] {
            XCTAssertThrowsError(try Mode.restore(saved: bytes, legacy: 1) { _ in XCTFail() })
        }
        XCTAssertThrowsError(try Mode.restore(saved: nil, legacy: -1) { _ in XCTFail() })
        XCTAssertThrowsError(try Mode.restore(saved: nil, legacy: 0) { _ in throw CocoaError(.fileWriteNoPermission) })
    }

    func testHWIDReusesStoredValueAndNeverCreatesOnReadError() throws {
        var stored: Data?
        let created = try SubscriptionIdentity.installationID(read: { stored }) { stored = $0; return true }
        XCTAssertNotNil(UUID(uuidString: created))
        func unexpectedAdd(_: Data) -> Bool { XCTFail("Must not create a replacement ID"); return false }
        XCTAssertEqual(try SubscriptionIdentity.installationID(read: { stored }, add: unexpectedAdd), created)
        for bytes in [Data(), Data([0xff])] {
            XCTAssertThrowsError(try SubscriptionIdentity.installationID(read: { bytes }, add: unexpectedAdd))
        }
        XCTAssertThrowsError(try SubscriptionIdentity.installationID(read: {
            throw CocoaError(.fileReadNoPermission)
        }, add: unexpectedAdd))
    }

    func testHWIDCreationRaceUsesOnlyThePersistedWinner() throws {
        var stored: Data?
        let id = try SubscriptionIdentity.installationID(read: { stored }) { _ in
            stored = Data("winner".utf8)
            return false
        }
        XCTAssertEqual(id, "winner")
        XCTAssertThrowsError(try SubscriptionIdentity.installationID(read: { nil }, add: { _ in false }))
        XCTAssertThrowsError(try SubscriptionIdentity.installationID(read: { nil }, add: { _ in
            throw CocoaError(.fileWriteNoPermission)
        }))
    }

    func testIdentity() {
        func headers(_ name: String,_ consent: Bool = false) -> [String:String] {
            SubscriptionIdentity.headers(url:URL(string:"https://"+name)!,installation:"stored",os:"26",partnerHWID:consent)
        }
        let api = headers("idrug.pw/api/v1/example")
        XCTAssertEqual(api["X-Hwid"],"stored")
        XCTAssertTrue(api["User-Agent"]!.hasPrefix("Incy (compatible;"))
        XCTAssertNil(api["X-iDrug-Capabilities"])
        XCTAssertNil(api["Authorization"])
        XCTAssertEqual(headers("sub.idrug.pw/link")["X-Hwid"],"stored")
        XCTAssertNil(headers("idrug.pw.example.com")["X-Hwid"])
        XCTAssertNil(headers("idrug.pw:8443")["X-Hwid"])
        XCTAssertNotEqual(headers("example.com",true)["X-Hwid"],headers("other.example.com",true)["X-Hwid"])
        XCTAssertEqual(headers("example.com/a",true)["X-Hwid"],headers("example.com/b",true)["X-Hwid"])
    }
    func testSubscriptionAndTunnelByteCounts() {
        let usage = Usage("upload=512; download=512; total=1048576")
        XCTAssertEqual(usage.used.map(Usage.formatBytes), "1.0 КБ")
        XCTAssertEqual(usage.total.map(Usage.formatBytes), "1.0 МБ")
        let counters: [UInt64] = [0, 1024, 1048576]
        XCTAssertEqual(counters.map(Usage.formatBytes), ["0 Б", "1.0 КБ", "1.0 МБ"])
        XCTAssertEqual(Usage.formatBytes(Int64.min), "0 Б")
        XCTAssertTrue(Usage.formatBytes(UInt64.max).hasSuffix(" ТБ"))
        XCTAssertEqual(Usage.formatBytes(1024) { $0 == "КБ" ? "KB" : $0 }, "1.0 KB")
        XCTAssertEqual(Usage.formatBytes(0) { _ in "B" }, "0 B")
    }

    func testSubscriptionTimestampsAndTrafficBounds() {
        let seconds = Usage("upload=23; download=57; total=100; expire=1924992000")
        XCTAssertEqual(seconds.until, Usage("expire=1924992000000").until)
        XCTAssertEqual(seconds.until?.timeIntervalSince1970, 1_924_992_000)
        XCTAssertNil(Usage("expire=0").until)
        XCTAssertNil(Usage("expire=9223372036854775807").until)
        XCTAssertNil(Usage("upload=9223372036854775807; download=12").used)
        XCTAssertNil(Usage("expire=1550000000").used)
        XCTAssertNil(Usage("total=0").total)
    }

    func testUsage() {
        let usage = Usage("upload=23; download=57; total=100; expire=1924992000")
        XCTAssertEqual(usage.used,80)
        XCTAssertEqual(usage.total,100)
        XCTAssertNotNil(SubscriptionIdentity.problem(headers:["hwid_limit"],data:Data()))
        XCTAssertNotNil(SubscriptionIdentity.problem(headers:[],data:Data("hwid_required".utf8).base64EncodedData()))
        XCTAssertNil(SubscriptionIdentity.problem(headers:["active"],data:Data()))
    }
}

final class SupportResponseTests: XCTestCase {
    func testReplyShapes() throws {
        let reply: ObjectMap = ["id":4,"messages":[["id":"3","body":"Ответ"],["id":"2","body":"Тест"],["id":"2","body":"Тест"]]]
        for obj: ObjectMap in [reply,["conversation":reply],["ticket":reply]] {
            let ticket = try XCTUnwrap(SupportPayload.history(obj))
            XCTAssertEqual(ticket.id,4)
            XCTAssertEqual(ticket.messages.map(\.id),[2,3])
        }
        XCTAssertNil(try SupportPayload.history(["conversation": NSNull()]))
        XCTAssertNil(SupportPayload.ticket([:]), "An empty POST response requires a history read.")
    }

    func testInvalidHistoryDoesNotConfirmAnUncertainSend() throws {
        let invalid: [ObjectMap] = [
            [:], ["conversation": "bad"], ["ticket": [:]],
            ["id": 0, "messages": []], ["id": NSNumber(value: true), "messages": []],
            ["id": 4], ["id": 4, "messages": NSNull()],
            ["id": 4, "messages": [["id": 1, "body": "first"], ["id": 2]]]
        ]
        for bad in invalid {
            XCTAssertThrowsError(try SupportPayload.history(bad))
        }
        let empty = try XCTUnwrap(SupportPayload.history(["id": "4", "status": "open", "messages": []]))
        XCTAssertTrue(empty.messages.isEmpty)
    }

    func testLegacySupportIndexAndDetailMustMatch() throws {
        let closed: ObjectMap = ["id": 3, "status": "closed"]
        let open: ObjectMap = ["id": "4", "status": "open"]
        XCTAssertNil(try SupportPayload.openTicketID(["tickets": []]))
        XCTAssertNil(try SupportPayload.openTicketID(["tickets": [closed]]))
        for bad: ObjectMap in [[:], ["tickets": NSNull()], ["tickets": [["id": 4]]], ["tickets": [["status": "open"]]]] {
            XCTAssertThrowsError(try SupportPayload.openTicketID(bad))
        }
        let id = try XCTUnwrap(SupportPayload.openTicketID(["tickets": [closed, open]]))
        XCTAssertEqual(id, 4)
        let full: ObjectMap = ["ticket": open, "messages": [["id": 1, "body": "first"]]]
        XCTAssertEqual(try SupportPayload.history(full, expectedID: id)?.messages.first?.body, "first")
        XCTAssertThrowsError(try SupportPayload.history(full, expectedID: 3))
        XCTAssertThrowsError(try SupportPayload.history(["conversation": NSNull()], expectedID: id))
        XCTAssertThrowsError(try SupportPayload.history(open, expectedID: id))
    }
}

final class DiagnosticSummaryTests: XCTestCase {
    func testBackgroundEventTimesStayInCurrentSession() throws {
        let epoch = Date(timeIntervalSince1970: 1_767_225_600)
        var session = TunnelDiagnosticSession(token: "private-token", attempt: 9, requestedAt: epoch)
        session.connectedAt = epoch.addingTimeInterval(1)
        let payload = Data(#"""
        {"managedBytes":15,"limitBytes":20,"liveBytes":5,"allocBytes":1000,"gcCycles":100,
         "gcCpuMs":95,"trims":1,"trimUs":123,"inFull":2,"outFull":3,"shortDrop":1,"tcpTimeouts":1,
         "lastInMs":1767225600000,"lastOutMs":1767225602001,"lastShortMs":1767225602000,
         "lastRtoMs":1767225603000,"lastTrimMs":1767225607000}
        """#.utf8)
        let metrics = try JSONDecoder().decode(TunnelPerformance.self, from: payload)
        let receipt = epoch.addingTimeInterval(5)
        session.performance.record(metrics, at: receipt, physical: 25, heap: 10, sent: 5, received: 80, xpc: true)
        XCTAssertEqual(session.performanceLines.last,
                       "PacketTunnel last events · UTC outFull=2026-01-01T00:00:02.001Z shortDrop=2026-01-01T00:00:02.000Z tcpTimeout=2026-01-01T00:00:03.000Z")
        let cutoff = epoch.addingTimeInterval(3)
        XCTAssertEqual(session.performanceLines(after: cutoff).count, 2)
        XCTAssertTrue(session.performanceLines(after: receipt).isEmpty)
        XCTAssertTrue(metrics.archiveFields.contains("gcCycles=100 gcCpuMs=95"))
        XCTAssertTrue(metrics.archiveFields.contains("inFull=2 outFull=3 shortDrop=1 tcpTimeouts=1"))
        session.clear(at: cutoff)
        session.performance.record(metrics, at: receipt, physical: 25, heap: 10, sent: 5, received: 80, xpc: true)
        XCTAssertEqual(session.performanceLines.count, 2)
        var reopened = TunnelDiagnosticSession(token: "private-token", attempt: 9, logCutoff: cutoff)
        reopened.performance.record(metrics, at: epoch.addingTimeInterval(8), physical: 25, heap: 10,
                                    sent: 5, received: 80, xpc: true)
        XCTAssertEqual(reopened.performanceLines.last, "PacketTunnel last events · UTC trim=2026-01-01T00:00:07.000Z")
    }

    func testPressureIncludesOnlyCanonicalTimeAndCounters() {
        let summary = DiagnosticSummary([
            "2026-01-02T03:04:05.125Z #45 memoryPressure 23001 KiB code=0 · private",
            "private #45 memoryEmergency 31001 KiB code=2 · hidden",
            TunnelCheckpoint.coreBoundary,
            "2026-01-02T09:10:11Z #45 memoryPressure 99001 KiB code=1"
        ])
        XCTAssertEqual(summary.stages, [
            "2026-01-02T03:04:05.125Z memoryPressure 23001 KiB code=0",
            "memoryEmergency 31001 KiB code=2"
        ])
    }

    func testPerformanceDeltasAndClear() throws {
        let first = Data(#"{"managedBytes":15,"limitBytes":20,"liveBytes":5,"allocBytes":1000,"gcCycles":100,"gcCpuMs":95,"trims":1,"trimUs":123,"inFull":2,"outFull":3,"shortDrop":1,"tcpTimeouts":1,"private":"ignored"}"#.utf8)
        let metrics = try JSONDecoder().decode(TunnelPerformance.self, from: first)
        var session = TunnelDiagnosticSession(token: "private-token", attempt: 9)
        let date = Date(timeIntervalSince1970: 1_767_225_600)
        session.performance.record(metrics, at: date, physical: 25, heap: 10, sent: 5, received: 80, xpc: true)
        let next = TunnelPerformance(managedBytes: 16, limitBytes: 17, liveBytes: 4, allocBytes: 1150, gcCycles: 108, gcCpuMs: 99,
                                     trims: 2, trimUs: 150, inFull: 4, outFull: 7, shortDrop: 2, tcpTimeouts: 3)
        session.performance.record(next, at: date.addingTimeInterval(60), physical: 26, heap: 9,
                                   sent: 7, received: 100, xpc: true)
        let lines = session.performance.lines
        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(lines[1].contains("gcCycles=100 gcCpuMs=95"))
        XCTAssertTrue(lines[2].contains("managedBytes=16 limitBytes=17 deltaMs=60000 txBytes=2 rxBytes=20"))
        XCTAssertTrue(lines[2].contains("allocBytes=150 gcCycles=8 gcCpuMs=4 trims=1 trimUs=27 inFull=2 outFull=4 shortDrop=1 tcpTimeouts=2"))
        XCTAssertFalse(lines.joined().contains("private"))
        session.performance.record(next, at: date.addingTimeInterval(61), physical: 26, heap: 9,
                                   sent: 10, received: 101, xpc: false)
        XCTAssertFalse(try XCTUnwrap(session.performance.lines.last).contains("rxBytes"))
        session.clear()
        XCTAssertTrue(session.performance.lines.isEmpty)
    }

    func testGCPacingGaugesAndCounterDeltas() throws {
        let payload = Data(#"{"managedBytes":15,"limitBytes":20,"liveBytes":5,"allocBytes":1000,"gcCycles":100,"gcCpuMs":95,"trims":1,"trimUs":123,"inFull":2,"outFull":3,"shortDrop":1,"tcpTimeouts":1,"goalBytes":10,"freeBytes":1,"gcForced":4,"gcAssistMs":9}"#.utf8)
        var sample = try JSONDecoder().decode(TunnelPerformance.self, from: payload)
        var history = TunnelPerformanceHistory()
        func append(_ second: Double) {
            history.record(sample, at: Date(timeIntervalSince1970: second), physical: 25, heap: 6,
                           sent: 0, received: 0, xpc: true)
        }
        append(1)
        sample.goalBytes = 12
        sample.freeBytes = 0
        sample.gcForced = 5
        sample.gcAssistMs = 12
        append(2)
        XCTAssertTrue(history.lines[1].contains("goalBytes=10 freeBytes=1 gcForced=4 gcAssistMs=9"))
        XCTAssertTrue(history.lines[2].contains("goalBytes=12 freeBytes=0 gcForced=1 gcAssistMs=3"))
        sample.gcAssistMs = 1
        append(3)
        XCTAssertFalse(history.lines[3].contains("gcAssistMs="))
    }

    func testPerformanceHistoryBoundAndCounterReset() {
        var history = TunnelPerformanceHistory()
        func append(_ second: Int, drops: UInt64) {
            let values = TunnelPerformance(managedBytes: 16, limitBytes: 17, liveBytes: 2, allocBytes: 50, gcCycles: 100, gcCpuMs: 99,
                                           trims: 0, trimUs: 0, inFull: 0, outFull: drops, shortDrop: 0, tcpTimeouts: 0)
            history.record(values, at: Date(timeIntervalSince1970: Double(second)), physical: 26, heap: 9,
                           sent: 0, received: 0, xpc: true)
        }
        for i in 1...10 { append(i, drops: UInt64(i)) }
        XCTAssertEqual(history.lines.count, 9)
        XCTAssertTrue(history.lines[1].contains("outFull=3"))
        append(11, drops: 0)
        XCTAssertEqual(history.lines.count, 2)
        append(10, drops: 4)
        XCTAssertEqual(history.lines.count, 2)
        XCTAssertFalse(history.lines[1].contains("deltaMs"))
    }

    func testOnlyRecognizedMetricsLeaveJournal() {
        let lines = [
            "Test profile · 192.0.2.1 · peakBytes=12400000",
            "VPN · peakBytes=500",
            "https://example.invalid/path?secret=hidden",
            "2026-01-01T10:00:00Z #123456 coreReady 111 KiB · user@example.invalid",
            "2026-01-01T10:00:01Z #123456 secret 222 KiB · test",
            "VPN · peakBytes=42 token"
        ]
        XCTAssertEqual(DiagnosticSummary(lines).description, "events=6\npeakBytes=12400000\ncoreReady 111 KiB")
    }

    func testOnlyKnownStopStagesLeaveJournal() {
        let summary = DiagnosticSummary([
            "private  VPN · stop requested", "time  VPN · On Demand save failed",
            "time  VPN · stopVPNTunnel sent", "time  VPN · stop confirmed",
            "time  VPN · stop confirmed https://example.invalid", "time  VPN · secret"
        ])
        XCTAssertEqual(summary.description, "events=6\nVPN · stop requested\nVPN · On Demand save failed\nVPN · stopVPNTunnel sent\nVPN · stop confirmed")
    }

    func testLimitsSummaryToRecentStages() {
        XCTAssertEqual(DiagnosticSummary([]).description, "events=0")
        let older = ["time #1 ready 22 KiB · peakBytes=50000"]
        let summary = DiagnosticSummary(older + (0..<20).map { "time #1 ready \($0) KiB" })
        XCTAssertEqual(summary.stages.count, 12)
        XCTAssertEqual(summary.stages.first, "ready 8 KiB")
        XCTAssertEqual(summary.peakBytes, 50000)
    }
}

final class TunnelDisconnectTests: XCTestCase {
    private let epoch = Date(timeIntervalSince1970: 1_767_225_600) // 2026-01-01 00:00:00 UTC

    private func event(_ offset: Int, attempt: Int = 7, stage: String = "start", note: String = "") -> String {
        let stamp = TunnelJournal.timestamp(epoch.addingTimeInterval(Double(offset)))
        return "\(stamp) #\(attempt) \(stage) \(100 + offset) KiB" + note
    }

    func testDatedJournalAfterMidnight() throws {
        XCTAssertEqual(TunnelJournal.timestamp(epoch), "2026-01-01T00:00:00.000Z")
        XCTAssertNil(TunnelCheckpoint.date("00:00:00.000 #7 ready 123 KiB"))
        let events = [event(-1), event(0, stage: "memoryPressure"), event(1, stage: "memoryEmergency", note: " code=2 · peakBytes=32000000")]
        let run = TunnelCheckpoint.latestRun(events, attempt: 7, during: epoch.addingTimeInterval(-2)...epoch.addingTimeInterval(2))
        XCTAssertEqual(run.map(\.name), ["start", "memoryPressure", "memoryEmergency"])
        XCTAssertEqual(run.last?.peakBytes, 32_000_000)
        XCTAssertEqual(run.last?.description, "memoryEmergency 101 KiB code=2")
    }

    func testLegacyCheckpointCacheStripsFreeTextAndExpiredOrUndatedRows() {
        let safe = event(1, stage: "memoryPressure", note: " code=1 · peakBytes=81234")
        let lines = [event(-1), event(0), "12:01:02 #7 ready 123 KiB",
                     safe + " private-note", TunnelCheckpoint.coreBoundary, event(2)]
        let migrated = TunnelCheckpoint.reportable(lines, after: epoch)
        XCTAssertEqual(migrated, [safe])
        XCTAssertEqual(TunnelCheckpoint.reportable(migrated, after: epoch), migrated)
        XCTAssertEqual(TunnelCheckpoint.reportable(migrated, after: epoch.addingTimeInterval(1)), [])
    }

    func testIncidentKeepsOnlyRecentCountersAndFixedCoreCategories() throws {
        var session = TunnelDiagnosticSession(token: "secret", attempt: 7, requestedAt: epoch)
        session.phase = .connected
        let captured = epoch.addingTimeInterval(3)
        let ended = epoch.addingTimeInterval(5)
        session.memory = TunnelMemorySnapshot(currentBytes: 234, peakBytes: 567, systemPeak: true,
                                              heapBytes: nil, goroutines: nil, tcp: 1, udp: 0,
                                              capturedAt: epoch.addingTimeInterval(1))
        session.capture([event(0), event(2, stage: "coreReady"), TunnelCheckpoint.coreBoundary,
                         "connection refused 127.0.0.1 secret", "secret", "timeout https://private.invalid"],
                        receivedAt: captured)
        let incident = try XCTUnwrap(session.incident(at: ended, errorCode: 12))
        let saved = try XCTUnwrap(incident.retained(after: epoch.addingTimeInterval(1)))
        XCTAssertEqual(saved.checkpoints.map(\.name), ["coreReady"])
        XCTAssertNil(saved.memory)
        XCTAssertEqual(saved.localCoreEvents, ["connection refused", "timeout"])
        XCTAssertTrue(saved.lines.contains("coreCategories=connection refused, timeout"))
        let data = String(decoding: try JSONEncoder().encode(saved), as: UTF8.self)
        for value in ["secret", "127.0.0.1", "private.invalid"] { XCTAssertFalse(data.contains(value)) }
        XCTAssertTrue(try XCTUnwrap(saved.retained(after: captured)).localCoreEvents.isEmpty)
        XCTAssertNil(saved.retained(after: ended))
    }

    func testDatedRunCanCompleteAnOlderCheckpointWithoutTimestamp() throws {
        let legacy = Data(#"{"attempt":7,"name":"start","kib":100}"#.utf8)
        let checkpoint = try JSONDecoder().decode(TunnelCheckpoint.self, from: legacy)
        var incident = TunnelDisconnect(phase: .connecting, attempt: 7, requestedAt: epoch,
                                        endedAt: epoch.addingTimeInterval(2), elapsedMs: 2000, memory: nil,
                                        checkpoints: [checkpoint])
        XCTAssertFalse(incident.recover(from: [event(1), event(2, stage: "ready")]))
        XCTAssertTrue(incident.recover(from: [event(0), event(1, stage: "coreFailed")]))
        XCTAssertEqual(incident.checkpoints.first?.recordedAt, epoch)
    }

    func testMissingErrorAndMetricsStillProduceIncident() throws {
        var session = TunnelDiagnosticSession(token: "private-token", attempt: 7, requestedAt: epoch)
        session.phase = .connected
        session.connectedAt = epoch.addingTimeInterval(1)
        let incident = try XCTUnwrap(session.incident(at: epoch.addingTimeInterval(3)))
        XCTAssertEqual(incident.phase, .connected)
        XCTAssertEqual(incident.elapsedMs, 2_000)
        XCTAssertNil(incident.errorCode)
        XCTAssertNil(incident.memory)
        XCTAssertTrue(incident.lines.contains("peakBytes=unavailable"))
        XCTAssertTrue(incident.lines.contains("checkpoints=unavailable"))
        XCTAssertTrue(incident.lines.contains("coreEvents=unavailable"))
        session.stopRequested = true
        XCTAssertNil(session.incident(at: epoch.addingTimeInterval(4)))
    }

    func testLocalSnapshotIsBoundedAndReportContainsOnlyTypedValues() throws {
        var session = TunnelDiagnosticSession(token: "private-token", attempt: 7, requestedAt: epoch)
        session.phase = .connected
        session.memory = TunnelMemorySnapshot(
            currentBytes: 123, peakBytes: 500, systemPeak: true, heapBytes: 90,
            goroutines: 8, tcp: 2, udp: 1, dw: 7
        )
        let stages = [
            event(-4), event(-3, stage: "ready"), event(0),
            event(1, stage: "coreReady", note: " code=12 · peakBytes=600 private-note")
        ]
        let local = (1...200).map { "local-event-\($0)" }
        session.capture(stages + [TunnelCheckpoint.coreBoundary] + local, receivedAt: epoch.addingTimeInterval(2))
        let incident = try XCTUnwrap(session.incident(at: epoch.addingTimeInterval(3), errorCode: 12))
        let data = try JSONEncoder().encode(incident)
        let stored = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(stored.contains("private-token"))
        XCTAssertFalse(stored.contains("private-note"))
        let restored = try JSONDecoder().decode(TunnelDisconnect.self, from: data)
        XCTAssertEqual(restored.localCoreEvents, Array(local.suffix(90)))
        XCTAssertEqual(restored.checkpoints.map(\.name), ["start", "coreReady"])
        XCTAssertEqual(restored.errorCode, 12)
        let report = restored.lines.joined(separator: "\n")
        XCTAssertTrue(report.contains("checkpointPeakBytes=600"))
        XCTAssertTrue(report.contains("tcp=2 udp=1 dw=7"))
        XCTAssertFalse(report.contains("local-event-"))
        XCTAssertFalse(report.contains("private"))
    }

    func testRepeatedAttemptAfterOnDemandAndSessionBoundaries() throws {
        var session = TunnelDiagnosticSession(token: "unchanged", attempt: 7)
        let events = [
            event(-4), event(-3, stage: "ready"), event(-2, stage: "stop"),
            event(0), event(1, stage: "coreReady"), TunnelCheckpoint.coreBoundary, event(2)
        ]
        session.capture(events, receivedAt: epoch.addingTimeInterval(3))
        XCTAssertTrue(session.checkpoints.isEmpty)
        session.phase = .connected
        session.capture(events, receivedAt: epoch.addingTimeInterval(3))
        XCTAssertEqual(session.checkpoints.map(\.kib), [100, 101])
        let unrelated = [event(-4), event(0, attempt: 8), event(1, attempt: 8, stage: "ready")]
        XCTAssertTrue(TunnelCheckpoint.latestRun(unrelated, attempt: 7).isEmpty)
        XCTAssertTrue(TunnelCheckpoint.latestRun(events, attempt: nil).isEmpty)
        let replacement = TunnelDiagnosticSession(token: "unchanged", attempt: 7)
        XCTAssertNotEqual(session.id, replacement.id)
        XCTAssertTrue(replacement.checkpoints.isEmpty)
        XCTAssertTrue(replacement.coreEvents.isEmpty)
    }

    func testOnlyMatchingColdStartRecoveredFromNextJournal() throws {
        var session = TunnelDiagnosticSession(token: "opaque", attempt: 7, requestedAt: epoch)
        session.phase = .startUnconfirmed
        var incident = try XCTUnwrap(session.incident(at: epoch.addingTimeInterval(2)))
        XCTAssertFalse(incident.recover(from: [event(-4), event(-3, stage: "ready"), event(3)]))
        XCTAssertFalse(incident.recover(from: [event(0, attempt: 8)]))
        let log = [
            event(-5), event(0), event(1, stage: "coreFailed", note: " code=2 · peakBytes=999 private"),
            event(3), event(4, stage: "ready"), TunnelCheckpoint.coreBoundary, "new private event"
        ]
        XCTAssertTrue(incident.recover(from: log))
        XCTAssertEqual(incident.checkpoints.map(\.name), ["start", "coreFailed"])
        XCTAssertEqual(incident.checkpoints.last?.peakBytes, 999)
        XCTAssertFalse(incident.recover(from: log))
        XCTAssertTrue(incident.localCoreEvents.isEmpty)
        XCTAssertFalse(incident.lines.joined().contains("private"))
        session.phase = .startRejected
        let rejected = try XCTUnwrap(session.incident(at: epoch, errorCode: 3))
        XCTAssertEqual(rejected.errorCode, 3)
        XCTAssertEqual(rejected.phase, .startRejected)
    }

    func testClearDoesNotRestoreOldDiskJournalOrPreviousSample() throws {
        var session = TunnelDiagnosticSession(token: "opaque", attempt: 7, requestedAt: epoch)
        session.phase = .connected
        session.memory = TunnelMemorySnapshot(
            currentBytes: 100, peakBytes: 200, systemPeak: false, heapBytes: nil, goroutines: nil, tcp: nil, udp: nil
        )
        session.capture([event(0), TunnelCheckpoint.coreBoundary, "before clear"], receivedAt: epoch)
        session.clear()
        let incident = try XCTUnwrap(session.incident(at: epoch.addingTimeInterval(1)))
        XCTAssertNil(incident.memory)
        XCTAssertTrue(incident.checkpoints.isEmpty)
        XCTAssertTrue(incident.localCoreEvents.isEmpty)
        let after = [event(2), TunnelCheckpoint.coreBoundary, "new volatile event"]
        let filtered = TunnelCheckpoint.afterClear([event(0), event(1, stage: "ready")] + after,
                                                   cutoff: epoch.addingTimeInterval(1))
        XCTAssertEqual(filtered, after)
        XCTAssertTrue(TunnelCheckpoint.afterClear([event(0)], cutoff: epoch).isEmpty)
    }
}

final class AppEventArchiveTests: XCTestCase, @unchecked Sendable {
    private let epoch = Date(timeIntervalSince1970: 1_700_000_000)

    private func temporaryRoot() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    func testOrderedPaginationAcrossInsertsAndRestart() async throws {
        let root = try temporaryRoot()
        let fixed = epoch
        let archive = AppEventArchive(base: root, now: { fixed })
        for i in 0..<250 { archive.append("entry \(i)") }
        let first = try await archive.page(before: nil)
        let prefix = "2023-11-14T22:13:20.000Z  entry "
        XCTAssertEqual(first.lines, (150..<250).reversed().map { prefix + String($0) })
        let cursor = try XCTUnwrap(first.next)
        archive.append("newer")
        let older = try await archive.page(before: cursor)
        XCTAssertEqual(older.lines, (50..<150).reversed().map { prefix + String($0) })
        let reopened = AppEventArchive(base: root, now: { fixed })
        let last = try await reopened.page(before: older.next)
        XCTAssertEqual(last.lines, (0..<50).reversed().map { prefix + String($0) })
        XCTAssertNil(last.next)
        reopened.append("after restart")
        let fresh = try await reopened.page(before: nil)
        XCTAssertTrue(fresh.lines[0].hasSuffix("after restart"))
        XCTAssertTrue(fresh.lines[1].hasSuffix("newer"))
    }

    func testExpirationInsideChunkAndClearAreOrdered() async throws {
        let root = try temporaryRoot()
        let fixed = epoch
        let archive = AppEventArchive(base: root, now: { fixed })
        try await archive.clearAndWait()
        archive.append("expired")
        _ = try await archive.page(before: nil)
        let later = AppEventArchive(base: root, now: { fixed.addingTimeInterval(1) })
        later.append("fresh Журнал")
        _ = try await later.page(before: nil)
        let tomorrow = AppEventArchive(base: root, now: { fixed.addingTimeInterval(86_400) })
        let page = try await tomorrow.page(before: nil)
        XCTAssertEqual(page.lines.count, 1)
        XCTAssertTrue(page.lines.first?.hasSuffix("fresh Журнал") == true)
        tomorrow.append("clear this")
        tomorrow.clear()
        tomorrow.append("keep this")
        let kept = try await tomorrow.page(before: nil)
        XCTAssertEqual(kept.lines.count, 1)
        XCTAssertTrue(kept.lines.first?.hasSuffix("keep this") == true)
        try await tomorrow.clearAndWait()
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        let empty = try await tomorrow.page(before: nil)
        XCTAssertTrue(empty.lines.isEmpty)
        XCTAssertNil(empty.next)
    }

    func testDiskBudgetAndRecoveryAfterPartialWrite() async throws {
        let root = try temporaryRoot()
        let fixed = epoch
        let archive = AppEventArchive(base: root, now: { fixed })
        let text = String(repeating: "э", count: 1_900)
        for i in 0..<600 { archive.append("\(text) \(i)") }
        let page = try await archive.page(before: nil)
        XCTAssertTrue(page.lines.first?.hasSuffix(" 599") == true)
        let fm = FileManager.default
        let dir = root.appendingPathComponent("AppEvents", isDirectory: true)
        let files = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])
        let size = try files.reduce(0) { partial, url in
            partial + (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        }
        XCTAssertGreaterThan(size, 1_500_000)
        XCTAssertLessThanOrEqual(size, 2_000_000)
        let last = try XCTUnwrap(files.max {
            $0.lastPathComponent.compare($1.lastPathComponent, options: .numeric) == .orderedAscending
        })
        let handle = try FileHandle(forWritingTo: last)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"line\":\"partial".utf8))
        try handle.close()
        let reopened = AppEventArchive(base: root, now: { fixed })
        reopened.append("recovered")
        var cursor: UInt64?
        var order = [Int]()
        repeat {
            let portion = try await reopened.page(before: cursor)
            if cursor == nil { XCTAssertTrue(portion.lines.first?.hasSuffix("recovered") == true) }
            XCTAssertLessThanOrEqual(portion.lines.count, 100)
            order += portion.lines.compactMap { $0.split(separator: " ").last.flatMap { Int($0) } }
            cursor = portion.next
        } while cursor != nil
        XCTAssertGreaterThan(order.count, 300)
        XCTAssertLessThan(order.count, 600)
        XCTAssertEqual(order, Array((600-order.count..<600).reversed()))
    }

    func testFailedAppendIsReportedToExporter() async throws {
        let root = try temporaryRoot()
        let file = root.appendingPathComponent("not-a-directory")
        try Data([1]).write(to: file)
        let archive = AppEventArchive(base: file)
        archive.append("unsaved")
        do {
            _ = try await archive.page(before: nil)
            XCTFail("failed write must not appear as an empty successful export")
        } catch { return }
    }
}

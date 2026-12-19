import Foundation
import XCTest
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

final class LibraryStoreTests: XCTestCase {
    private final class ReadCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        private var nextRead: (@Sendable () -> Void)?

        func onNextRead(_ action: @escaping @Sendable () -> Void) { lock.withLock { nextRead = action } }

        func record() {
            let action = lock.withLock {
                value += 1
                defer { nextRead = nil }
                return nextRead
            }
            action?()
        }
        var count: Int { lock.withLock { value } }
    }

    private final class Session {
        let reads = ReadCounter()
        let files: LibraryFiles
        var store: LibraryStore
        var documents = [String: Data]()
        var state = LibraryState()

        init() throws {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let key = SymmetricKey(size: .bits256)
            files = LibraryFiles(directory: directory, key: key)
            store = Self.open(files, reads: reads)
        }

        private static func open(_ files: LibraryFiles, reads: ReadCounter) -> LibraryStore {
            let directory = files.directory
            // Ephemeral per-test key. The app resolves its device key in Vault.
            let raw = files.key.withUnsafeBytes { Data($0) }
            return LibraryStore {
                reads.record()
                return LibraryFiles(directory: directory, key: SymmetricKey(data: raw))
            }
        }

        deinit { try? FileManager.default.removeItem(at: files.directory) }

        func reopen() throws {
            var fresh = Self.open(files, reads: reads)
            let restored = try fresh.load(read: { documents[$0] }, open: { files })
            state = restored
            store = fresh
        }

        func pages() throws -> Set<URL> {
            Set(try FileManager.default.contentsOfDirectory(at: files.directory, includingPropertiesForKeys: nil))
        }

        func save(_ value: LibraryState) throws {
            var next = value
            next.generation = value.servers.isEmpty ? nil : UUID()
            let pending = try store.prepare(next, replacing: state, in: files)
            try store.publish(pending) { documents[$0] = $1 }
            state = pending.state
        }
    }

    private let a = StoredSubscription(id: UUID(), official: true, source: URL(string: "https://example.org/a"))
    private let b = StoredSubscription(id: UUID(), official: false, source: URL(string: "https://example.org/b"))

    private func server(_ id: String, size: Int = 150) -> Server {
        Server(id: id, name: "Test \(id)", kind: "VLESS", config: Data(repeating: 65, count: size))
    }

    private func library() throws -> LibraryState {
        var state = LibraryState()
        let archive = try ResourceArchive(["domain": ["test": ["domain:example.org"]]])
        try state.install([server("same")], archive: archive, subscription: a)
        try state.install([server("manual")], archive: archive, subscription: nil)
        try state.install([server("same")], archive: nil, subscription: b)
        state.generation = UUID()
        return state
    }

    func testMigrationKeepsSelectionManualArchivesAndIndependentLists() throws {
        let session = try Session()
        var original = try library()
        let originalJSON = try JSONEncoder().encode(original)
        session.documents["library"] = originalJSON
        original.servers[2].favorite = true
        original.selected = original.servers[1].id
        try original.rename(b.id, to: "Custom", generation: original.generation)
        session.documents["library-choices"] = try JSONEncoder().encode(XCTUnwrap(LibraryChoices(original)))
        try session.reopen()
        XCTAssertEqual(session.state, original)
        XCTAssertEqual(session.documents["library"], originalJSON)
        XCTAssertTrue(try session.pages().isEmpty)
        try session.save(original)
        let saved = session.state
        XCTAssertNil(session.documents["library"])
        XCTAssertTrue(try XCTUnwrap(session.documents["library-v2"]).starts(with: "bplist00".utf8))
        XCTAssertEqual(try session.pages().count, 5)
        try session.reopen()
        XCTAssertEqual(session.state, saved)
        XCTAssertEqual(try session.state.resourceArchive?.table()["domain"]?["test"], ["domain:example.org"])
        var revised = saved
        try revised.removeCustom(b.id, generation: saved.generation)
        try session.save(revised)
        XCTAssertEqual(try session.pages().count, 4)
        revised = session.state
        revised.removeAccount()
        try session.save(revised)
        XCTAssertEqual(try session.pages().count, 2)
        let manual = session.state
        try session.reopen()
        XCTAssertEqual(session.state, manual)
        try session.save(LibraryState())
        try session.reopen()
        XCTAssertEqual(session.state, LibraryState())
        XCTAssertTrue(try session.pages().isEmpty)
    }

    func testOnlyChangedSubscriptionIsRewrittenAndFavoritesSurvive() throws {
        let session = try Session()
        try session.save(library())
        let initial = try session.pages()
        session.state.servers[0].favorite = true
        session.state.selected = session.state.servers[0].id
        var updated = session.state
        try updated.install([server("new"), server("more")], archive: nil, subscription: b)
        try session.save(updated)
        let saved = session.state
        let current = try session.pages()
        XCTAssertEqual(initial.intersection(current).count, 4)
        XCTAssertEqual(current.subtracting(initial).count, 1)
        try session.reopen()
        XCTAssertEqual(session.state, saved)
        XCTAssertTrue(session.state.servers[0].favorite)
    }

    func testFailedPublicationAndCrashLeaveOriginalReadable() throws {
        let session = try Session()
        try session.save(library())
        let initial = session.state
        let oldFiles = try session.pages()
        var next = initial
        try next.install([server("new")], archive: nil, subscription: b)
        next.generation = UUID()
        let staged = try session.store.prepare(next, replacing: initial, in: session.files)
        XCTAssertThrowsError(try session.store.publish(staged) { _, _ in
            throw CocoaError(.fileWriteOutOfSpace)
        })
        XCTAssertEqual(try session.pages(), oldFiles)
        // Simulate process death between writing a page and replacing the index.
        _ = try session.store.prepare(next, replacing: initial, in: session.files)
        XCTAssertEqual(try session.pages().count, oldFiles.count + 1)
        try session.reopen()
        XCTAssertEqual(session.state, initial)
        XCTAssertEqual(try session.pages(), oldFiles)
    }

    func testOlderBuildWritesCannotReplaceNewIndexOrChoices() throws {
        let session = try Session()
        try session.save(library())
        var state = session.state
        state.selected = state.servers[2].id
        state.servers[2].favorite = true
        session.documents[session.store.choicesKey] = try JSONEncoder().encode(XCTUnwrap(LibraryChoices(state)))
        session.documents["library"] = try JSONEncoder().encode(LibraryState())
        session.documents["library-choices"] = Data("different generation".utf8)
        try session.reopen()
        XCTAssertEqual(session.state, state)
        let oldFiles = try session.pages()
        session.documents["library-v2"] = nil
        XCTAssertThrowsError(try session.reopen())
        session.documents["library-v2"] = Data("damaged".utf8)
        XCTAssertThrowsError(try session.reopen())
        XCTAssertEqual(try session.pages(), oldFiles)
    }

    func testFailedFirstMigrationAndMissingArchivePreserveLegacyData() throws {
        let session = try Session()
        let old = try library()
        let original = try JSONEncoder().encode(old)
        session.documents["library"] = original
        try session.reopen()
        let pending = try session.store.prepare(library(), replacing: old, in: session.files)
        XCTAssertThrowsError(try session.store.publish(pending) { _, _ in throw CocoaError(.fileWriteOutOfSpace) })
        XCTAssertEqual(session.documents, ["library": original])
        XCTAssertTrue(try session.pages().isEmpty)
        try session.reopen()
        XCTAssertEqual(session.state, old)
        var incomplete = old
        incomplete.manualArchives = [:]
        XCTAssertThrowsError(try session.save(incomplete))
        XCTAssertTrue(try session.pages().isEmpty)
        session.documents["library"] = try JSONEncoder().encode(incomplete)
        XCTAssertThrowsError(try session.reopen())
    }

    func testFailedMarkerWriteKeepsLegacyAndRetriesAfterColdStart() throws {
        let session = try Session()
        let legacy = try library()
        let original = try JSONEncoder().encode(legacy)
        let choices = try JSONEncoder().encode(XCTUnwrap(LibraryChoices(legacy)))
        session.documents = ["library": original, "library-choices": choices]
        try session.reopen()
        var updated = session.state
        try updated.install([server("new")], archive: nil, subscription: b)
        updated.generation = UUID()
        let pending = try session.store.prepare(updated, replacing: session.state, in: session.files)
        try session.store.publish(pending) { key, data in
            if key == "library-v2-ready" { throw CocoaError(.fileWriteOutOfSpace) }
            session.documents[key] = data
        }
        XCTAssertEqual(session.documents["library"], original)
        XCTAssertEqual(session.documents["library-choices"], choices)
        XCTAssertEqual(session.store.choicesKey, "library-v2-choices")
        try session.reopen()
        XCTAssertEqual(session.state, updated)
        try session.save(updated)
        XCTAssertNotNil(session.documents["library-v2-ready"])
        XCTAssertNil(session.documents["library"])
        XCTAssertNil(session.documents["library-choices"])
        session.documents.removeValue(forKey: "library-v2")
        XCTAssertThrowsError(try session.reopen())
    }

    func testCancellationAndPublicationHaveOneOwner() throws {
        let session = try Session()
        let next = try library()
        let cancelled = try session.store.prepare(next, replacing: session.state, in: session.files)
        cancelled.abandon()
        XCTAssertTrue(try session.pages().isEmpty)
        XCTAssertThrowsError(try session.store.publish(cancelled) { _, _ in XCTFail("abandoned index") })
        let committed = try session.store.prepare(next, replacing: session.state, in: session.files)
        let copy = committed
        try session.store.publish(committed) { session.documents[$0] = $1 }
        copy.abandon()
        XCTAssertThrowsError(try session.store.publish(copy) { _, _ in XCTFail("already committed") })
        try session.reopen()
        XCTAssertEqual(session.state, next)
    }

    func testSwappedOrMissingPagesDoNotYieldAPartialLibrary() throws {
        let session = try Session()
        try session.save(library())
        let urls = Array(try session.pages())
        let data = try Data(contentsOf: urls[0])
        try data.write(to: urls[1])
        XCTAssertThrowsError(try session.reopen())
        XCTAssertEqual(try session.pages().count, urls.count)
        try FileManager.default.removeItem(at: urls[1])
        XCTAssertThrowsError(try session.reopen())
    }

    func testStalePublicationCannotReplaceOrDeleteNewGeneration() throws {
        let session = try Session()
        try session.save(library())
        var racing = session.state
        try racing.install([server("racing")], archive: nil, subscription: b)
        racing.generation = UUID()
        let pending = try session.store.prepare(racing, replacing: session.state, in: session.files)
        var latest = session.state
        try latest.install([server("latest")], archive: nil, subscription: b)
        try session.save(latest)
        let expected = session.state
        XCTAssertThrowsError(try session.store.publish(pending) { _, _ in XCTFail("stale index") })
        try session.reopen()
        XCTAssertEqual(session.state, expected)
    }

    func testRefreshLargeLibraryWritesOnlyOnePageAndSmallIndex() throws {
        let session = try Session()
        var state = LibraryState()
        let rows = (0..<128).map { server("node-\($0)", size: 32 * 1024) }
        try state.install(rows, archive: nil, subscription: a)
        try state.install([server("small")], archive: nil, subscription: b)
        try session.save(state)
        let original = try session.pages()
        var update = session.state
        try update.install([server("small-new")], archive: nil, subscription: b)
        let legacySize = try JSONEncoder().encode(update).count
        try session.save(update)
        let changed = try session.pages().subtracting(original)
        XCTAssertEqual(changed.count, 1)
        let bytes = try Data(contentsOf: XCTUnwrap(changed.first)).count
        let index = try XCTUnwrap(session.documents["library-v2"]).count
        let retained = session.state.servers.reduce(0) { $0 + $1.retainedConfigSize }
        print("Fixture refresh legacyJSON=\(legacySize) index=\(index) sealedPage=\(bytes) retainedConfigBytes=\(retained)")
        XCTAssertLessThan(index + bytes, 16 * 1024)
        #if !os(iOS)
        // iOS also compresses the repeating test input with LZ4.
        XCTAssertEqual(retained, 150)
        XCTAssertEqual(original.count, 33)
        #endif
        let saved = session.state
        try session.reopen()
        XCTAssertEqual(session.state, saved)
        XCTAssertEqual(try session.state.servers.first?.config.count, 32 * 1024)
    }

    func testGroupedConfigsRespectOwnerAndReadOncePerPageInOrder() throws {
        let session = try Session()
        var state = LibraryState()
        let random = Data((0..<(32 * 1024)).map { _ in UInt8.random(in: 0...255) })
        let nodes = (0..<8).map { index in
            var payload = random
            payload[0] = UInt8(index)
            return Server(id: "node-\(index)", name: "Test", kind: "VLESS", config: payload)
        }
        try state.install(Array(nodes.prefix(5)), archive: nil, subscription: a)
        try state.install(Array(nodes.suffix(3)), archive: nil, subscription: b)
        try session.save(state)
        // The last A and the first B would fit together, but must be independent.
        XCTAssertEqual(try session.pages().count, 3)
        try session.reopen()
        XCTAssertEqual(session.reads.count, 0)
        for (index, row) in session.state.servers.enumerated() {
            XCTAssertEqual(row.retainedConfigSize, 0)
            XCTAssertEqual(try row.config, try nodes[index].config)
        }
        XCTAssertEqual(session.reads.count, 3)
        // Sequential access ends with the page. A seek must resolve the
        // requested location, including seeks within the same encrypted file.
        for index in [3, 0, 2, 1, 7] {
            XCTAssertEqual(try session.state.servers[index].config, try nodes[index].config)
        }
        // The four different rows of the first page share a single read.
        XCTAssertEqual(session.reads.count, 5)
        let initial = try session.pages()
        var replacement = session.state
        try replacement.install([server("new")], archive: nil, subscription: b)
        try session.save(replacement)
        XCTAssertEqual(try session.pages().intersection(initial).count, 2)
        try session.reopen()
        XCTAssertEqual(try session.state.servers[4].config, try nodes[4].config)
    }

    func testLargeConfigurationsAreReadOnlyWhenRequested() throws {
        let session = try Session()
        let raw = Data((0..<(80 * 1024)).map { _ in UInt8.random(in: 0...255) })
        let large = Server(id: "large", name: "Large", kind: "VLESS", config: raw)
        var state = LibraryState()
        try state.install([server("before"), large, server("after")], archive: nil, subscription: a)
        try session.save(state)
        XCTAssertEqual(session.state.servers[1].retainedConfigSize, 0)
        XCTAssertEqual(try session.state.servers[1].config, raw)
        try session.reopen()
        XCTAssertEqual(session.state.servers[1].retainedConfigSize, 0)
        XCTAssertEqual(try session.state.servers[1].config, raw)
        let identity = session.state.servers[1].id
        let exported = try JSONEncoder().encode(session.state)
        let decoded = try JSONDecoder().decode(LibraryState.self, from: exported)
        XCTAssertEqual(try decoded.servers[1].config, raw)
        XCTAssertEqual(decoded, session.state)
        var modified = session.state
        try modified.install([server("elsewhere")], archive: nil, subscription: b)
        try session.save(modified)
        XCTAssertEqual(session.state.servers[1].id, identity)
        XCTAssertEqual(try session.state.servers[1].config, raw)
        let largePage = try XCTUnwrap(try session.pages().first { url in
            try (url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) > 32 * 1024
        })
        let root = session.documents["library-v2"]
        try Data().write(to: largePage)
        var replacement = session.state
        try replacement.install([server("change-b")], archive: nil, subscription: b)
        XCTAssertThrowsError(try session.save(replacement))
        XCTAssertEqual(session.documents["library-v2"], root)
        for file in try session.pages() { try FileManager.default.removeItem(at: file) }
        XCTAssertThrowsError(try session.state.servers[1].config)
        XCTAssertThrowsError(try session.save(session.state))
    }

    func testEvictedRulesKeepTheirCacheIdentityAndOnlyReadWhenNeeded() throws {
        let session = try Session()
        let rules = (0..<8192).map { "domain:node-\($0).example.org" }
        let source: ResourceTable = ["domain": ["test": rules]]
        let archive = try XCTUnwrap(ResourceArchive(source))
        var state = LibraryState()
        try state.install([server("A")], archive: archive, subscription: a)
        try state.install([server("B")], archive: archive, subscription: nil)
        let before = LibrarySummary(state)
        let key = SmartGeo.Inputs(archive: archive, api: nil, bundleDigest: Data([1])).key
        try session.save(state)
        let after = LibrarySummary(session.state)
        XCTAssertEqual(before.archiveBytes, after.archiveBytes)
        #if !os(iOS)
        XCTAssertGreaterThan(before.retainedArchiveBytes, 400_000)
        #endif
        if archive.storedSize >= 32 * 1024 {
            XCTAssertEqual(after.retainedArchiveBytes, 0)
        }
        try session.reopen()
        let loaded = try XCTUnwrap(session.state.resourceArchive)
        XCTAssertEqual(loaded, archive)
        XCTAssertEqual(SmartGeo.Inputs(archive: loaded, api: nil, bundleDigest: Data([1])).key, key)
        XCTAssertEqual(session.reads.count, 0)
        var next = session.state
        try next.install([server("C")], archive: nil, subscription: b)
        try session.save(next)
        XCTAssertEqual(session.reads.count, 0)
        XCTAssertTrue(try loaded.table() == source)
        XCTAssertTrue(try session.state.manualArchives.values.first?.table() == source)
        if archive.storedSize >= 32 * 1024 { XCTAssertEqual(session.reads.count, 2) }
        let exported = try JSONEncoder().encode(session.state)
        let roundTrip = try JSONDecoder().decode(LibraryState.self, from: exported)
        XCTAssertEqual(roundTrip, session.state)
        print("Rule archives stored=\(after.archiveBytes) retainedBefore=\(before.retainedArchiveBytes) retainedAfter=\(after.retainedArchiveBytes)")
        if archive.storedSize >= 32 * 1024 {
            for file in try session.pages() { try FileManager.default.removeItem(at: file) }
            XCTAssertThrowsError(try loaded.table())
            XCTAssertThrowsError(try JSONEncoder().encode(session.state))
        }
    }

    func testUsageRefreshDoesNotPinTheDownloadedRulesOrProfiles() throws {
        let session = try Session()
        let rules = (0..<8192).map { "domain:node-\($0).example.org" }
        let archive = try XCTUnwrap(ResourceArchive(["domain": ["test": rules]]))
        let data = Data((0..<65536).map { _ in UInt8.random(in: 0...255) })
        let row = Server(id: "A", name: "Test", kind: "VLESS", config: data)
        let initial = try ImportDestination(library: session.state, url: a.source, official: true,
                                            partnerHWID: false, replacing: nil, expected: nil)
        let download = SubscriptionContent(profiles: [row], rejected: 0, archive: archive,
                                           usage: nil, notice: nil, title: nil)
        guard case .replacement(let original) = try download.merge(into: session.state, destination: initial)
        else { return XCTFail("Expected initial library") }
        try session.save(original)
        let destination = try ImportDestination(library: session.state, url: a.source, official: true,
                                                partnerHWID: false, replacing: nil, expected: nil)
        let content = SubscriptionContent(profiles: [row], rejected: 0, archive: archive,
                                          usage: Usage("upload=123"), notice: nil, title: nil)
        guard case .preferences(let updated) = try content.merge(into: session.state, destination: destination)
        else { return XCTFail("Expected a counter update") }
        XCTAssertEqual(updated.subscriptions.first?.usage, content.usage)
        XCTAssertEqual(LibrarySummary(updated), LibrarySummary(session.state))
        XCTAssertEqual(updated.servers.first?.retainedConfigSize, 0)
        if archive.storedSize >= 32 * 1024 {
            XCTAssertEqual(updated.resourceArchive?.retainedSize, 0)
        }
        XCTAssertEqual(session.reads.count, 0)
        XCTAssertEqual(try updated.resourceArchive?.table()["domain"]?["test"], rules)
    }

    func testLatencyTargetsSurviveReopenWithoutAnyPageReads() throws {
        let session = try Session()
        var state = LibraryState()
        let rows = try (0..<128).map { i in
            let server = "edge-\(i).example.org"
            let node: ObjectMap = ["address": server, "port": 8443, "users": [["id": "test"]]]
            let padding = (0..<256).map { _ in UUID().uuidString }.joined()
            let settings: ObjectMap = ["vnext": [node], "fixture": padding]
            let outbound: ObjectMap = ["protocol": "vless", "settings": settings]
            let source = try ConfigParser.inspect(document: ["outbounds": [outbound]], index: i)
            return try Server.xray(source)
        }
        try state.install(rows, archive: nil, subscription: a)
        try session.save(state)
        try session.reopen()
        XCTAssertTrue(session.state.servers.contains { $0.retainedConfigSize == 0 })
        for (i, server) in session.state.servers.enumerated() {
            let target = try XCTUnwrap(server.resolveLatencyEndpoint())
            XCTAssertEqual(target.host, "edge-\(i).example.org")
            XCTAssertEqual(target.port, 8443)
        }
        XCTAssertEqual(session.reads.count, 0)
        XCTAssertEqual(session.store.readWindowBytes, 0)
        // A real connection still requires the complete authenticated payload.
        let evicted = try XCTUnwrap(session.state.servers.first { $0.retainedConfigSize == 0 })
        XCTAssertFalse(try evicted.config.isEmpty)
        XCTAssertEqual(session.reads.count, 1)
    }

    func testLegacyLatencyFallbackAndUnchangedExportSchema() throws {
        let input = Data(#"{"outbounds":[{"protocol":"trojan","settings":{"servers":[{"address":"2001:db8::1","port":443}]}}]}"#.utf8)
        let row = try XCTUnwrap(Server.parseBundle(input).servers.first)
        let endpoint = try XCTUnwrap(row.latencyEndpoint)
        XCTAssertEqual(endpoint.host, "2001:db8::1")
        let json = try JSONEncoder().encode(row)
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? ObjectMap)
        XCTAssertNil(raw["endpoint"])
        XCTAssertNotNil(raw["config"] as? String)
        let legacy = try JSONDecoder().decode(Server.self, from: json)
        XCTAssertNil(legacy.latencyEndpoint)
        XCTAssertEqual(legacy.resolveLatencyEndpoint(), endpoint)
        XCTAssertEqual(legacy, row)
        let wg = Server(id: "wire", name: "Test", kind: "AmneziaWG", config: input)
        XCTAssertNil(wg.resolveLatencyEndpoint())
        let invalid = Data(#"{"outbounds":[{"settings":{"vnext":[{"address":"example.org","port":65536}]}}]}"#.utf8)
        XCTAssertNil(Server(id: "bad", name: "Test", kind: "VLESS", config: invalid).resolveLatencyEndpoint())
    }

    func testLatencyFallbackRejectsMalformedHostsAndNonIntegralPorts() throws {
        func check(_ host: String, _ port: Any) throws {
            let target: ObjectMap = ["address": host, "port": port]
            let outbound: ObjectMap = ["settings": ["vnext": [target]]]
            let json = try JSONSerialization.data(withJSONObject: ["outbounds": [outbound]])
            let server = Server(id: "old", name: "Test", kind: "VLESS", config: json)
            XCTAssertNil(server.resolveLatencyEndpoint())
        }
        for host in ["a b", "a@b", "host/other", "host\u{0}ignored", String(repeating: "a", count: 256)] {
            try check(host, 443)
        }
        for port in [443.9, true, 0, -1, 65536] as [Any] {
            try check("host.example.org", port)
        }
    }

    func testMemoryWarningDropsOnlyTheSequentialReadWindow() throws {
        let session = try Session()
        var state = LibraryState()
        let random = Data((0..<(32 * 1024)).map { _ in UInt8.random(in: 0...255) })
        let rows = ["one", "two"].map { Server(id: $0, name: $0, kind: "VLESS", config: random) }
        try state.install(rows, archive: nil, subscription: a)
        try session.save(state)
        XCTAssertTrue(try session.state.servers[0].config == random)
        XCTAssertGreaterThan(session.store.readWindowBytes, 0)
        session.store.dropReadWindow()
        XCTAssertEqual(session.store.readWindowBytes, 0)
        XCTAssertTrue(try session.state.servers[1].config == random)
        XCTAssertEqual(session.reads.count, 2)
    }

    private func compactRows(_ count: Int, kib: Int) -> [Server] {
        // Keep individual profiles incompressible on iOS, including the 16 KiB group.
        let payload = Data((0..<(kib * 1024)).map { _ in UInt8.random(in: 0...255) })
        return (0..<count).map { index in
            var data = payload
            data[0] = UInt8(index)
            return Server(id: "compact-\(index)", name: "Row \(index)", kind: "VLESS", config: data)
        }
    }

    func testCompactBudgetIsSharedAcrossProvidersAndReverseScansReadEachPageOnce() throws {
        let session = try Session()
        var state = LibraryState()
        for (index, kib) in [2, 4, 8, 16].enumerated() {
            let owner = StoredSubscription(id: UUID(), official: index == 0,
                                           source: URL(string: "https://example.org/\(index)"))
            try state.install(compactRows(192, kib: kib), archive: nil, subscription: owner)
        }
        try session.save(state)
        let pages = try session.pages()
        XCTAssertEqual(pages.count, 48)
        let summary = LibrarySummary(session.state)
        XCTAssertEqual(summary.storedBytes, 192 * 30 * 1024)
        XCTAssertEqual(summary.retainedBytes, LibraryStore.residentConfigLimit)
        try session.reopen()
        XCTAssertEqual(LibrarySummary(session.state), summary)
        var revised = session.state
        try revised.install([server("small")], archive: nil, subscription: b)
        try session.save(revised)
        XCTAssertTrue(try pages.isSubset(of: session.pages()))
        XCTAssertEqual(session.reads.count, 0)
        XCTAssertLessThanOrEqual(LibrarySummary(session.state).retainedBytes, LibraryStore.residentConfigLimit)
        for i in state.servers.indices.reversed() {
            XCTAssertEqual(try session.state.servers[i].config, try state.servers[i].config)
            XCTAssertLessThanOrEqual(session.store.readWindowBytes, LibraryStore.pageByteLimit)
        }
        XCTAssertEqual(session.reads.count, 44)
        XCTAssertEqual(session.store.readWindowBytes, 0)
    }

    func testPreviouslyEvictedCompactRowsRebindAfterDeletingAnEarlierList() throws {
        let session = try Session()
        var state = LibraryState()
        try state.install(compactRows(16, kib: 16), archive: nil, subscription: a)
        let other = compactRows(32, kib: 8)
        try state.install(other, archive: nil, subscription: b)
        try session.save(state)
        let prior = session.store
        var reduced = session.state
        reduced.removeAccount()
        try session.save(reduced)
        XCTAssertEqual(session.reads.count, 0)
        XCTAssertEqual(try session.state.servers[0].config, try other[0].config)
        XCTAssertEqual(prior.readWindowBytes, 0)
        XCTAssertGreaterThan(session.store.readWindowBytes, 0)
        session.store.dropReadWindow()
        XCTAssertEqual(try session.state.servers[1].config, try other[1].config)
        XCTAssertEqual(session.reads.count, 2)
        try session.reopen()
        XCTAssertEqual(LibrarySummary(session.state).retainedBytes, 256 * 1024)
        XCTAssertEqual(try session.state.servers[1].config, try other[1].config)
        XCTAssertEqual(session.reads.count, 2)
    }

    func testMemoryWarningDuringReadCannotRepopulateAnEvictedWindow() throws {
        let session = try Session()
        var state = LibraryState()
        try state.install(compactRows(64, kib: 8), archive: nil, subscription: a)
        try session.save(state)
        let store = session.store
        session.reads.onNextRead { store.dropReadWindow() }
        XCTAssertEqual(try session.state.servers[32].config, try state.servers[32].config)
        XCTAssertEqual(store.readWindowBytes, 0)
        XCTAssertEqual(try session.state.servers[33].config, try state.servers[33].config)
        XCTAssertEqual(session.reads.count, 2)
    }

    func testConcurrentReadersOfOneCompactPageShareTheDecryption() throws {
        let session = try Session()
        var state = LibraryState()
        try state.install(compactRows(160, kib: 2), archive: nil, subscription: a)
        try session.save(state)
        let rows = Array(session.state.servers.suffix(32))
        let matches = ReadCounter()
        DispatchQueue.concurrentPerform(iterations: rows.count) { i in
            if let bytes = try? rows[i].config, bytes.first == UInt8(128 + i) { matches.record() }
        }
        XCTAssertEqual(matches.count, 32)
        XCTAssertEqual(session.reads.count, 1)
        XCTAssertEqual(session.store.readWindowBytes, 0)
    }

    func testExisting512KiBPageStillLoadsAndAuthenticatesEveryRow() throws {
        let session = try Session()
        var state = LibraryState()
        try state.install(compactRows(32, kib: 16), archive: nil, subscription: a)
        try session.save(state)
        // Recreate a pre-budget v2 page without changing any production write limits.
        let id = UUID()
        try session.files.write(state.servers, id: id)
        let bytes = try XCTUnwrap(session.documents["library-v2"])
        var index = try XCTUnwrap(try PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any])
        var layout = try XCTUnwrap(index["layout"] as? [String: Any])
        layout["pages"] = [["file": id.uuidString, "count": 32]]
        index["layout"] = layout
        session.documents["library-v2"] = try PropertyListSerialization.data(fromPropertyList: index, format: .binary, options: 0)
        try session.reopen()
        XCTAssertEqual(try session.pages().count, 1)
        XCTAssertEqual(LibrarySummary(session.state).retainedBytes, 0)
        for i in state.servers.indices {
            XCTAssertEqual(try session.state.servers[i].config, try state.servers[i].config)
        }
        XCTAssertEqual(session.reads.count, 1)
        XCTAssertEqual(session.store.readWindowBytes, 0)
        let file = try XCTUnwrap(try session.pages().first)
        try Data([1]).write(to: file)
        XCTAssertThrowsError(try session.state.servers[0].config)
        XCTAssertThrowsError(try session.reopen())
    }
}

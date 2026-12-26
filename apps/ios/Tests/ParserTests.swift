import Foundation
import XCTest
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

final class ParserTests: XCTestCase {
    private func fixtureLocation(_ id: String = "same", name: String = "Berlin") -> Server {
        Server(id: id, name: name, kind: "VLESS", config: Data(id.utf8), supportsLocalSmart: true)
    }

    private func subscription(_ url: String, official: Bool = false) throws -> StoredSubscription {
        StoredSubscription(id: UUID(), official: official, source: try XCTUnwrap(URL(string: url)))
    }

    func testSelectedSourceOwnsRulesAndArchiveAcrossRestart() throws {
        let local = try XCTUnwrap(ResourceArchive(["domain": ["manual": ["domain:m.test"]]]))
        let provider = try XCTUnwrap(ResourceArchive(["domain": ["account": ["domain:a.test"]]]))
        let custom = try XCTUnwrap(ResourceArchive(["domain": ["custom": ["domain:c.test"]]]))
        let account = try subscription("https://example.org/account", official: true)
        let imported = try subscription("https://sub.idrug.pw/path")
        var other = try subscription("https://idrug.pw.example.org/path")
        other.subscriptionNotice = "План\nДоступен до конца месяца"
        other.usage = Usage("upload=500; download=600; total=10000; expire=1924992000")
        other.partnerHWID = true

        var state = LibraryState()
        try state.install([fixtureLocation()], archive: local, subscription: nil)
        let manualID = state.selected
        try state.install([fixtureLocation()], archive: custom, subscription: other)
        try state.install([fixtureLocation()], archive: nil, subscription: imported)
        try state.install([fixtureLocation()], archive: provider, subscription: account)
        XCTAssertEqual(state.subscriptions.map(\.id), [account.id, other.id, imported.id])
        XCTAssertEqual(state.selected, manualID)
        XCTAssertEqual(Set(state.servers.map(\.id)).count, 4)
        XCTAssertEqual(state.archiveBytes, local.storedSize + provider.storedSize + custom.storedSize)
        XCTAssertTrue(imported.isCustom)
        XCTAssertFalse(account.isCustom)

        var restored = try JSONDecoder().decode(LibraryState.self, from: JSONEncoder().encode(state))
        XCTAssertEqual(restored, state)
        func check(_ id: UUID?, archive: ResourceArchive?, managed: Bool) throws {
            let server = try XCTUnwrap(restored.servers.first { $0.subscriptionID == id })
            restored.selected = server.id
            XCTAssertEqual(restored.selectedSubscription?.id, id)
            XCTAssertEqual(restored.usesIDrugRules, managed)
            XCTAssertEqual(restored.resourceArchive, archive)
            XCTAssertEqual(SitePolicy().resolved(for: server, managed: restored.usesIDrugRules).smart, !managed)
            XCTAssertEqual(SitePolicy(global: true).resolved(for: server, managed: restored.usesIDrugRules).global, !managed)
        }
        try check(nil, archive: local, managed: false)
        try check(account.id, archive: provider, managed: true)
        try check(other.id, archive: custom, managed: false)
        try check(imported.id, archive: nil, managed: true)
    }

    func testRefreshTransfersSelectionAndFavoritesOnlyWithinOneSource() throws {
        let account = try subscription("https://idrug.pw/account", official: true)
        let other = try subscription("https://example.org/list")
        var state = LibraryState()
        try state.install([fixtureLocation()], archive: nil, subscription: other)
        state.servers[0].favorite = true
        let previous = state.selected
        try state.install([fixtureLocation()], archive: nil, subscription: account)
        try state.install([fixtureLocation()], archive: nil, subscription: nil)
        try state.install([fixtureLocation()], archive: nil, subscription: nil)
        XCTAssertEqual(state.manualServers.count, 1)
        XCTAssertEqual(state.selected, previous)
        let untouched = state.servers.filter { $0.subscriptionID != other.id }

        try state.install([fixtureLocation("new", name: "Paris"), fixtureLocation("rotated")],
                          archive: nil, subscription: other)
        XCTAssertNotEqual(state.selected, previous)
        let current = try XCTUnwrap(state.servers.first { $0.id == state.selected })
        XCTAssertEqual(current.subscriptionID, other.id)
        XCTAssertEqual(current.name, "Berlin")
        XCTAssertEqual(state.servers.filter(\.favorite), [current])
        XCTAssertEqual(state.servers.filter { $0.subscriptionID != other.id }, untouched)
        try state.install([fixtureLocation("rotated")], archive: nil, subscription: account)
        XCTAssertEqual(state.selected, current.id)
        XCTAssertEqual(state.servers.filter(\.favorite), [current])
        state.removeAccount()
        XCTAssertNil(state.accountSubscription)
        XCTAssertEqual(state.selected, current.id)
        XCTAssertEqual(state.manualServers.count, 1)
        XCTAssertEqual(state.servers.count, 3)
    }

    func testCustomActionsRejectProtectedDuplicateAndStaleListsWithoutMutation() throws {
        let account = try subscription("https://idrug.pw/account", official: true)
        let other = try subscription("https://example.org/list")
        let generation = UUID()
        var state = LibraryState()
        try state.install([fixtureLocation()], archive: nil, subscription: account)
        try state.install([fixtureLocation()], archive: nil, subscription: other)
        state.generation = generation
        let before = state
        XCTAssertThrowsError(try state.removeCustom(account.id, generation: generation))
        XCTAssertThrowsError(try state.rename(account.id, to: "A", generation: generation))
        XCTAssertThrowsError(try state.removeCustom(other.id, generation: UUID()))
        XCTAssertThrowsError(try state.rename(other.id, to: "Old", generation: nil))
        for value in ["  ", "x\ny", String(repeating: "а", count: 81)] {
            XCTAssertThrowsError(try state.rename(other.id, to: value, generation: generation))
        }
        for item in [
            StoredSubscription(id: UUID(), official: false, source: other.source),
            StoredSubscription(id: other.id, official: false, source: account.source),
            StoredSubscription(id: account.id, official: false, source: account.source),
            try subscription("https://idrug.pw/another", official: true)
        ] {
            XCTAssertThrowsError(try state.install([fixtureLocation("replacement")], archive: nil, subscription: item))
        }
        XCTAssertThrowsError(try state.install([], archive: nil, subscription: other))
        state.removeManual(Set(state.servers.map(\.id)))
        XCTAssertEqual(state, before)
    }

    func testRenameURLChangeAndDeleteAffectOnlyOneCustomList() throws {
        let account = try subscription("https://idrug.pw/account", official: true)
        let first = try subscription("https://example.org/list")
        let second = try subscription("https://example.org/another")
        var state = LibraryState()
        try state.install([fixtureLocation()], archive: nil, subscription: first)
        try state.install([fixtureLocation()], archive: nil, subscription: second)
        try state.install([fixtureLocation()], archive: nil, subscription: account)
        try state.install([fixtureLocation()], archive: nil, subscription: nil)
        let untouched = state.servers.filter { $0.subscriptionID != first.id }
        let generation = UUID()
        state.generation = generation
        try state.rename(first.id, to: "  Работа  ", generation: generation)
        var changed = try state.custom(first.id, generation: generation)
        changed.source = try XCTUnwrap(URL(string: "https://sub.idrug.pw/new"))
        try state.install([fixtureLocation("new")], archive: nil, subscription: changed)
        XCTAssertEqual(state.selectedSubscription?.name, "Работа")
        XCTAssertEqual(state.selectedSubscription?.source, changed.source)
        XCTAssertTrue(state.usesIDrugRules)
        XCTAssertEqual(state.subscriptions.map(\.id), [account.id, first.id, second.id])
        try state.removeCustom(first.id, generation: generation)
        XCTAssertEqual(state.servers, untouched)
        XCTAssertEqual(state.selectedSubscription?.id, account.id)
        XCTAssertEqual(state.subscriptions, [account, second])
        XCTAssertThrowsError(try state.removeCustom(first.id, generation: generation))
        let manualID = try XCTUnwrap(state.manualServers.first?.id)
        state.removeManual([manualID, state.selected])
        XCTAssertTrue(state.manualServers.isEmpty)
        XCTAssertEqual(state.servers.count, 2)
        XCTAssertEqual(state.selectedSubscription?.id, account.id)
    }

    func testUnchangedRefreshKeepsOrderAndDoesNotTriggerVaultRewrite() throws {
        let own = try subscription("https://idrug.pw/current", official: true)
        let other = try subscription("https://example.org/new")
        var state = LibraryState()
        try state.install([fixtureLocation()], archive: nil, subscription: own)
        try state.install([fixtureLocation()], archive: nil, subscription: other)
        state.generation = UUID()
        state.servers[1].favorite = true
        let saved = state
        for list in [own, other] {
            try state.install([fixtureLocation()], archive: nil, subscription: list)
            XCTAssertEqual(state, saved)
        }
    }

    func testUsageOnlyChangesUseSmallOverlayButChangedPayloadMustCommit() throws {
        var subscription = try subscription("https://example.org/plan")
        subscription.subscriptionNotice = "Notice https://example.org/plan"
        var initial = LibraryState()
        try initial.install([fixtureLocation()], archive: nil, subscription: subscription)
        XCTAssertEqual(initial.subscriptions.first?.subscriptionNotice, "Notice …")
        initial.generation = UUID()
        var next = initial
        subscription.usage = Usage("upload=17; download=22; total=100")
        try next.install([fixtureLocation()], archive: nil, subscription: subscription)
        XCTAssertTrue(next.onlyUsageChanged(from: initial, id: subscription.id))
        let encoded = try JSONEncoder().encode(XCTUnwrap(LibraryChoices(next)))
        XCTAssertLessThan(encoded.count, 512)
        var restored = initial
        try JSONDecoder().decode(LibraryChoices.self, from: encoded).apply(to: &restored)
        XCTAssertEqual(restored, next)
        try next.install([fixtureLocation("new")], archive: nil, subscription: subscription)
        XCTAssertFalse(next.onlyUsageChanged(from: initial, id: subscription.id))
    }

    func testRenameOverlaySurvivesRelaunchWithoutConfigurationOrURL() throws {
        let list = try subscription("https://example.org/secret")
        var state = LibraryState()
        let server = Server(id: "A", name: "One", kind: "Test", config: Data(repeating: 3, count: 65536))
        try state.install([server], archive: nil, subscription: list)
        state.generation = UUID()
        let original = state
        try state.rename(list.id, to: "В пути", generation: state.generation)
        let data = try JSONEncoder().encode(XCTUnwrap(LibraryChoices(state)))
        XCTAssertLessThan(data.count, 512)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("secret"))
        var loaded = original
        try JSONDecoder().decode(LibraryChoices.self, from: data).apply(to: &loaded)
        XCTAssertEqual(loaded, state)
        loaded.generation = UUID()
        loaded.subscriptions[0].name = "Другое"
        try JSONDecoder().decode(LibraryChoices.self, from: data).apply(to: &loaded)
        XCTAssertEqual(loaded.subscriptions.first?.name, "Другое")
    }

    func testReimportUpdatesManualLocationInPlaceWithoutReorderingOrLosingFavorites() throws {
        let own = try subscription("https://example.org/account", official: true)
        let archive = try XCTUnwrap(ResourceArchive(["domain": ["manual": ["domain:m.test"]]]))
        let first = fixtureLocation("a")
        var state = LibraryState()
        try state.install([first, fixtureLocation("b")], archive: archive, subscription: nil)
        try state.install([first], archive: nil, subscription: own)
        state.generation = UUID()
        state.servers[0].favorite = true
        let saved = state

        try state.install([first], archive: archive, subscription: nil)
        XCTAssertEqual(state.servers.map(\.id), saved.servers.map(\.id))
        XCTAssertTrue(state == saved, "A duplicate must not cause a full vault rewrite")

        try state.install([fixtureLocation("a", name: "Paris"), fixtureLocation("c")], archive: nil, subscription: nil)
        XCTAssertEqual(state.manualServers.map(\.name), ["Paris", "Berlin", "Berlin"])
        XCTAssertEqual(state.selected, saved.selected)
        XCTAssertEqual(state.servers.filter(\.favorite).map(\.id), [state.selected])
        XCTAssertNil(state.resourceArchive)
        XCTAssertEqual(state.servers.first { $0.subscriptionID == own.id }, saved.servers.last)
        state.selected = saved.servers[1].id
        XCTAssertEqual(state.resourceArchive, archive)
    }

    func testManualArchivesAreIndependentOfOtherImports() throws {
        let one = try XCTUnwrap(ResourceArchive(["domain": ["one": ["domain:a.test"]]]))
        let two = try XCTUnwrap(ResourceArchive(["domain": ["two": ["domain:b.test"]]]))
        var state = LibraryState()
        try state.install([fixtureLocation("a")], archive: one, subscription: nil)
        try state.install([fixtureLocation("b")], archive: two, subscription: nil)
        try state.install([fixtureLocation("c")], archive: nil, subscription: nil)
        state = try JSONDecoder().decode(LibraryState.self, from: JSONEncoder().encode(state))
        XCTAssertEqual(state.resourceArchive, one)
        state.selected = state.servers[1].id
        XCTAssertEqual(state.resourceArchive, two)
        state.selected = state.servers[2].id
        XCTAssertNil(state.resourceArchive)
        state.removeManual([state.servers[0].id])
        XCTAssertEqual(state.archiveBytes, two.storedSize)
    }

    func testLightweightCatalogueSeparatesSourcesAndFiltersFavorites() throws {
        let a = try subscription("https://example.org/a")
        let b = try subscription("https://example.org/b")
        var state = LibraryState()
        try state.install([fixtureLocation()], archive: nil, subscription: a)
        try state.install([fixtureLocation()], archive: nil, subscription: b)
        state.servers[1].favorite = true
        let index = LocationCatalogue(state.servers, favoritesOnly: false)
        XCTAssertEqual(index.groups.count, 2)
        XCTAssertNotEqual(index.groups[a.id]?.sections.first?.accessibilityID, index.groups[b.id]?.sections.first?.accessibilityID)
        let row = try XCTUnwrap(index.groups[b.id]?.sections.first?.servers.first)
        XCTAssertEqual(row.displayName.icon, "🇩🇪")
        XCTAssertTrue(row.favorite)
        XCTAssertFalse(Mirror(reflecting: row).children.contains { $0.value is Server || $0.value is Data })
        let starred = LocationCatalogue(state.servers, favoritesOnly: true)
        XCTAssertTrue(starred.groups[a.id]?.sections.isEmpty == true)
        XCTAssertEqual(starred.groups[b.id]?.sections.first?.servers.first?.id, row.id)
    }

    func testExpiredPlaceholdersNeverEnableMeasurementOrFavorites() throws {
        let own = try subscription("https://example.org/account", official: true)
        let active = try subscription("https://example.org/custom")
        var state = LibraryState()
        let messages = ["Подписка закончилась · idrug.pw", "Продлите подписку", "Обновите подписку"]
        let expired = messages.map { fixtureLocation($0, name: $0) }
        try state.install(expired, archive: nil, subscription: own)
        state.servers[0].favorite = true
        let alone = LocationCatalogue(state.servers, favoritesOnly: false)
        XCTAssertEqual(alone.groups[own.id]?.expired, true)
        XCTAssertEqual(alone.groups[own.id]?.sections.count, 0)
        XCTAssertFalse(alone.hasFavorites)
        XCTAssertFalse(alone.canMeasure)

        try state.install([fixtureLocation()], archive: nil, subscription: active)
        XCTAssertTrue(LocationCatalogue(state.servers, favoritesOnly: false).canMeasure)
        let filtered = LocationCatalogue(state.servers, favoritesOnly: true)
        XCTAssertFalse(filtered.hasFavorites)
        XCTAssertFalse(filtered.canMeasure)
        state.servers[3].favorite = true
        let current = LocationCatalogue(state.servers, favoritesOnly: true)
        XCTAssertTrue(current.hasFavorites)
        XCTAssertTrue(current.canMeasure)
        XCTAssertEqual(current.groups[active.id]?.sections.first?.servers.count, 1)
    }

    func testProviderTitleAcceptsPlainAndEncodedWithoutURL() {
        let title = "IDRUG 4.0"
        XCTAssertEqual(SubscriptionNotice.title(title), title)
        XCTAssertEqual(SubscriptionNotice.title("base64:" + Data(title.utf8).base64EncodedString()), title)
        XCTAssertNil(SubscriptionNotice.title("https://example.org/token"))
        XCTAssertNil(SubscriptionNotice.title("a\nb"))
        XCTAssertNil(SubscriptionNotice.title(String(repeating: "x", count: 81)))
    }

    func testLegacySubscriptionKeepsRawIDsForChoicesThenScopesOnRefresh() throws {
        let generation = UUID()
        let old = try JSONSerialization.data(withJSONObject: [
            "generation": generation.uuidString, "selected": "a",
            "source": "https://example.org/list", "partnerHWID": true, "subscriptionNotice": "Notice",
            "servers": [
                ["id": "a", "kind": "VLESS", "name": "Paris", "config": "AQ=="],
                ["id": "b", "kind": "VLESS", "name": "Berlin", "config": "Ag=="]
            ]
        ] as ObjectMap)
        let overlay = try JSONSerialization.data(withJSONObject: [
            "generation": generation.uuidString, "selected": "b", "favorites": ["b"]
        ] as ObjectMap)
        var state = try JSONDecoder().decode(LibraryState.self, from: old)
        let item = try XCTUnwrap(state.subscriptions.first)
        XCTAssertTrue(item.isCustom)
        XCTAssertEqual(item.partnerHWID, true)
        XCTAssertEqual(item.subscriptionNotice, "Notice")
        XCTAssertTrue(state.manualServers.isEmpty)
        try JSONDecoder().decode(LibraryChoices.self, from: overlay).apply(to: &state)
        XCTAssertEqual(state.selected, "b")
        XCTAssertEqual(state.servers.filter(\.favorite).map(\.id), ["b"])
        try state.install([fixtureLocation("b")], archive: nil, subscription: nil)
        XCTAssertEqual(state.selected, "b")
        XCTAssertNotEqual(state.manualServers.first?.id, "b")
        try state.install([fixtureLocation("a", name: "Paris"), fixtureLocation("b")], archive: nil, subscription: item)
        XCTAssertNotEqual(state.selected, "b")
        XCTAssertEqual(state.selectedSubscription?.id, item.id)
        XCTAssertEqual(state.servers.filter(\.favorite).map(\.id), [state.selected])
        XCTAssertEqual(state.servers.first(where: { $0.id == state.selected })?.name, "Berlin")
        XCTAssertEqual(try JSONDecoder().decode(LibraryState.self, from: JSONEncoder().encode(state)), state)
        XCTAssertTrue(try JSONDecoder().decode(LibraryState.self, from: Data("{}".utf8)).subscriptions.isEmpty)
    }

    func testMappedGeoKeysAreBoundToCompleteFileAndCacheMissChecksIntegrity() throws {
        let rows: ResourceTable = ["domain": ["ru-direct": ["domain:x.test"]]]
        let json = try JSONEncoder().encode(rows)
        let asset = try SmartGeo.Asset(ipHash: "a", siteHash: "b", json: json)
        let bytes = try PropertyListEncoder().encode(asset)
        let inputs = SmartGeo.Inputs(archive: nil, mappedAPI: bytes)
        let direct = SmartGeo.Inputs(archive: nil, api: asset)
        let config = Data("private".utf8)
        let binary = Data("iDrugGeo2".utf8) + Data(repeating: 1, count: 8)
        let package = Data("iDrugPkg2\0".utf8) + Data([1, 0, 0, 0, 1]) + binary
        let entry = try XCTUnwrap(inputs.makeEntry(package: package, config: config))
        XCTAssertEqual(SmartGeo.Inputs(archive: nil, mappedAPI: bytes).cachedGeo(entry), binary)
        XCTAssertNil(SmartGeo.Inputs(archive: nil, mappedAPI: bytes, bundleDigest: Data([9])).cachedGeo(entry))
        let archive = try XCTUnwrap(ResourceArchive(rows))
        XCTAssertNil(SmartGeo.Inputs(archive: archive, mappedAPI: bytes).cachedGeo(entry))
        let fromFile = try JSONDecoder().decode(ResourceTable.self, from: inputs.resources())
        XCTAssertEqual(fromFile, try JSONDecoder().decode(ResourceTable.self, from: direct.resources()))
        var modified = try XCTUnwrap(PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any])
        modified["json"] = Data("{}".utf8)
        let changed = try PropertyListSerialization.data(fromPropertyList: modified, format: .binary, options: 0)
        let invalid = SmartGeo.Inputs(archive: nil, mappedAPI: changed)
        XCTAssertNil(invalid.cachedGeo(entry))
        XCTAssertThrowsError(try invalid.resources())
    }

    func testLocationKindMatchesAndroidLabelsAndExplicitMetadata() throws {
        for title in ["🇪🇺 Лучший для вас | iDrug", "🔀 Best FOR you!", "🧠 Лучший для вас"] {
            XCTAssertEqual(LocationKind.classify(name: title), .auto)
        }
        XCTAssertEqual(LocationKind.classify(name: "🇩🇪 🧠 Германия"), .smart)
        for title in ["🇩🇪 🍏 Германия", "Smart", "Automatic", "CDN | 🧠", "Лучший для вас резерв"] {
            XCTAssertEqual(LocationKind.classify(name: title), .standard)
        }
        func classify(_ raw: String) throws -> LocationKind {
            let metadata = try JSONSerialization.jsonObject(with: Data(raw.utf8), options: [.fragmentsAllowed])
            return .classify(name: "🧠 Berlin", source: ["meta": ["idrug": metadata]])
        }
        XCTAssertEqual(try classify(#"{"schemaVersion":1,"locationKind":"auto"}"#), .auto)
        XCTAssertEqual(try classify(#"{"schemaVersion":1,"locationKind":"standard"}"#), .standard)
        XCTAssertEqual(try classify(#"{"schemaVersion":1,"locationKind":"future"}"#), .standard)
        for version in ["true", "1.0", "2", "\"1\"", "null"] {
            XCTAssertEqual(try classify("{\"schemaVersion\":\(version),\"locationKind\":\"smart\"}"), .standard)
        }
        XCTAssertEqual(try classify("null"), .standard)
    }

    func testCatalogueKindDoesNotChangeTunnelOrOldPreferences() throws {
        let link = "vless://11111111-1111-4111-8111-111111111111@example.org:443?security=tls&type=tcp#Paris"
        let batch = try SubscriptionParser.parseSubscription(data: Data(link.utf8))
        guard case .json(let original) = batch.profiles.first else { return XCTFail("Missing profile") }
        var document = original.document
        document["meta"] = ["idrug": ["schemaVersion": 1, "locationKind": "smart"] as ObjectMap]
        let normal = try Server.xray(original)
        let presented = try XCTUnwrap(Server.parseBundle(JSONSerialization.data(withJSONObject: document)).servers.first)
        XCTAssertEqual(presented.locationKind, .smart)
        XCTAssertEqual(presented.isSmart, normal.isSmart)
        XCTAssertEqual(try presented.config, try normal.config)
        let encoded = try JSONEncoder().encode(presented)
        XCTAssertEqual(try JSONDecoder().decode(Server.self, from: encoded), presented)
        let legacy = Data(#"{"id":"old","name":"🇩🇪 🍏 Germany","kind":"VLESS · Smart","config":"AQ==","isSmart":true,"favorite":true}"#.utf8)
        let restored = try JSONDecoder().decode(Server.self, from: legacy)
        XCTAssertEqual(restored.locationKind, .standard)
        XCTAssertTrue(restored.isSmart && restored.favorite)
        let unknown = Data(#"{"id":"new","name":"🧠 Berlin","kind":"VLESS","config":"AQ==","locationKind":"unseen"}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(Server.self, from: unknown).locationKind, .standard)
        XCTAssertNil(restored.transport)
    }

    func testCatalogueSeparatesGroupsAndKeepsSourceOrder() {
        func row(_ id: String, _ name: String, _ kind: String, star: Bool = false) -> Server {
            Server(id: id, name: name, kind: kind, config: Data(), favorite: star)
        }
        let servers = [
            row("1", "🇩🇪 🍏 Berlin", "VLESS · TCP", star: true),
            row("2", "🧠 Berlin", "TROJAN · TCP"),
            row("3", "Paris", "SHADOWSOCKS · TCP"),
            row("4", "🧠 🛟 Berlin", "VLESS · XHTTP", star: true),
            row("5", "Oslo", "TROJAN · TCP"),
            row("6", "Best for you", "VLESS · Smart"),
            row("7", "Riga", "VLESS · XHTTP")
        ]
        let all = LocationSection.catalogue(servers)
        XCTAssertEqual(all.map(\.title), ["Smart", "VLESS", "Trojan", "Shadowsocks"])
        XCTAssertEqual(all.map { $0.servers.map(\.id) }, [["2","4","6"], ["1","7"], ["5"], ["3"]])
        XCTAssertEqual(LocationSection.catalogue(servers, favoritesOnly: true).map { $0.servers.map(\.id) }, [["4"],["1"]])
    }

    func testStoredConfigurationKeepsOriginalLibraryFormatAndByteBudget() throws {
        for size in [0, 64, 8191, 8192, 128 * 1024] {
            let raw = Data(repeating: 65, count: size)
            let server = Server(id: "test", name: "Berlin", kind: "VLESS", config: raw)
            XCTAssertEqual(server.configSize, raw.count)
            XCTAssertEqual(try server.config, raw)
            #if os(iOS)
            if size >= 8192 { XCTAssertLessThan(server.storedConfigSize, size) }
            #endif
            let data = try JSONEncoder().encode(server)
            let document = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? ObjectMap)
            XCTAssertNil(document["storedConfig"])
            XCTAssertEqual(document["config"] as? String, raw.base64EncodedString())
            let decoded = try JSONDecoder().decode(Server.self, from: data)
            XCTAssertEqual(try decoded.config, raw)
            XCTAssertEqual(decoded.configSize, raw.count)
        }
    }

    func testChoicesAreSmallAndBoundToOneSavedLibrary() throws {
        let payload = Data(repeating: 42, count: 128 * 1024)
        let a = Server(id: "a", name: "One", kind: "Test", config: payload, favorite: true)
        let b = Server(id: "b", name: "Two", kind: "Test", config: payload)
        var state = LibraryState(servers: [a, b], selected: a.id)
        XCTAssertNil(LibraryChoices(state))
        state.generation = UUID()
        let persisted = try JSONEncoder().encode(state)
        state.selected = b.id
        state.servers[0].favorite = false
        state.servers[1].favorite = true
        let data = try JSONEncoder().encode(XCTUnwrap(LibraryChoices(state)))
        XCTAssertLessThan(data.count, 256)
        let overlay = try JSONDecoder().decode(LibraryChoices.self, from: data)
        var restored = try JSONDecoder().decode(LibraryState.self, from: persisted)
        overlay.apply(to: &restored)
        XCTAssertEqual(restored.selected, b.id)
        XCTAssertEqual(restored.servers, state.servers)
        var replaced = try JSONDecoder().decode(LibraryState.self, from: persisted)
        replaced.generation = UUID()
        overlay.apply(to: &replaced)
        XCTAssertEqual(replaced.selected, a.id)
        XCTAssertEqual(replaced.servers, [a, b])
        replaced.generation = state.generation
        replaced.servers = [a]
        overlay.apply(to: &replaced)
        XCTAssertEqual(replaced.selected, a.id)
        XCTAssertEqual(replaced.servers, [a])
    }

    func testTransferOnlyUnambiguousRotatedChoices() {
        func server(_ id: String, _ name: String, smart: Bool = false, favorite: Bool = false) -> Server {
            Server(id: id, name: name, kind: "Test", config: Data(), favorite: favorite, isSmart: smart)
        }
        let state = LibraryState(servers: [
            server("1", "Finland"), server("2", "Finland", smart: true, favorite: true),
            server("3", "France", favorite: true), server("4", "France"),
            server("5", "Canada", favorite: true), server("6", "Singapore"), server("7", "Italy", favorite: true)
        ], selected: "1")
        let updated = [
            server("a", "Finland"), server("b", "Finland", smart: true),
            server("c", "France"), server("d", "Canada"), server("e", "Canada"), server("f", "Canada"),
            server("g", "Singapore"), server("7", "Italy")
        ]
        let moves = state.rotatedChoices(in: updated, ids: Set(updated.map(\.id)))
        XCTAssertEqual(moves, ["1": "a", "2": "b"])
    }

    func testLibraryWithoutSelectionRestoresFavorites() throws {
        let server = Server(id: "legacy", name: "Test", kind: "Test", config: Data())
        var state = LibraryState(servers: [server])
        state.generation = UUID()
        var edited = state
        edited.servers[0].favorite = true
        try XCTUnwrap(LibraryChoices(edited)).apply(to: &state)
        XCTAssertTrue(state.servers[0].favorite)
        XCTAssertTrue(state.selected.isEmpty)
        edited.selected = "missing"
        edited.servers[0].favorite = false
        try XCTUnwrap(LibraryChoices(edited)).apply(to: &state)
        XCTAssertTrue(state.servers[0].favorite)
        XCTAssertTrue(state.selected.isEmpty)
    }

    func testResourceArchiveMigratesAndRoundTripsLibrary() throws {
        let rows = (0..<1200).map { "domain:host-\($0).example.org" }
        let table: ResourceTable = ["domain": ["ru-proxy": rows], "ip": ["private": ["10.0.0.0/8"]]]
        let old = try JSONSerialization.data(withJSONObject: [
            "resources": table, "selected": "keep", "official": true
        ] as ObjectMap)
        let decoder = JSONDecoder()
        let library = try decoder.decode(LibraryState.self, from: old)
        let encoded = try JSONEncoder().encode(library)
        let restored = try decoder.decode(LibraryState.self, from: encoded)
        XCTAssertEqual(try restored.accountSubscription?.resourceArchive?.table(), table)
        XCTAssertEqual(restored.accountSubscription?.official, true)
        XCTAssertEqual(restored.selected, "keep")
        XCTAssertNil(try decoder.decode(LibraryState.self, from: Data("{}".utf8)).resourceArchive)
        XCTAssertNil(try ResourceArchive([:]))
        #if os(iOS)
        XCTAssertLessThan(try XCTUnwrap(restored.accountSubscription?.resourceArchive).storedSize, old.count)
        #endif
    }

    func testGeoReuseRequiresIdenticalSourcesExcludesCredentials() throws {
        let archive = try ResourceArchive(["domain": ["custom": ["domain:x.test"], "ru-proxy": ["domain:old.test"]]])
        let legacy = try JSONEncoder().encode(SmartGeo.Snapshot(ipHash: "a", siteHash: "b",
            table: ["domain": ["ru-proxy": ["domain:new.test"]]]))
        let asset = try SmartGeo.Asset.migrate(legacy)
        let encoded = try PropertyListEncoder().encode(asset)
        let api = try SmartGeo.Asset.read(encoded)
        XCTAssertEqual(api.count, 1)
        XCTAssertEqual(api.groups, ["domain": ["ru-proxy"]])
        var broken = try XCTUnwrap(PropertyListSerialization.propertyList(from: encoded, format: nil) as? ObjectMap)
        broken["count"] = 0
        XCTAssertThrowsError(try SmartGeo.Asset.read(PropertyListSerialization.data(fromPropertyList: broken, format: .binary, options: 0)))
        broken["count"] = 1
        broken["json"] = Data("{}".utf8)
        XCTAssertThrowsError(try SmartGeo.Asset.read(PropertyListSerialization.data(fromPropertyList: broken, format: .binary, options: 0)))
        let inputs = SmartGeo.Inputs(archive: archive, api: api)
        let table = try JSONDecoder().decode(ResourceTable.self, from: inputs.resources())
        XCTAssertEqual(table["domain"]?["custom"], ["domain:x.test"])
        XCTAssertEqual(table["domain"]?["ru-proxy"], ["domain:new.test"])
        let config = Data("private-server-key".utf8)
        let binary = Data("iDrugGeo2".utf8) + Data(repeating: 0, count: 8)
        let header = Data("iDrugPkg1\0".utf8) + Data([UInt8(config.count), 0, 0, 0])
        let compiled = Data("iDrugPkg2\0".utf8) + Data([2, 0, 0, 0, 8, 1]) + binary
        let compiledEntry = try XCTUnwrap(inputs.makeEntry(package: compiled, config: config))
        XCTAssertEqual(inputs.cachedGeo(compiledEntry), binary)
        XCTAssertNil(inputs.makeEntry(package: compiled.dropLast(binary.count), config: config))
        let pkg = header + config + binary
        let entry = try XCTUnwrap(inputs.makeEntry(package: pkg, config: config))
        XCTAssertNil(entry.range(of: config))
        XCTAssertEqual(inputs.cachedGeo(entry), binary)
        XCTAssertNil(SmartGeo.Inputs(archive: nil, api: api).cachedGeo(entry))
        XCTAssertNil(SmartGeo.Inputs(archive: archive, api: nil).cachedGeo(entry))
        XCTAssertNil(SmartGeo.Inputs(archive: archive, api: api, bundleDigest: Data([1])).cachedGeo(entry))
        XCTAssertNil(inputs.cachedGeo(entry.dropLast(binary.count)))
        XCTAssertNil(inputs.makeEntry(package: pkg, config: Data("wrong".utf8)))
        XCTAssertNil(inputs.makeEntry(package: header, config: config))
        XCTAssertNil(inputs.makeEntry(package: header + config + config, config: config))
    }

    let sample = "vless://11111111-1111-4111-8111-111111111111@example.org:443?security=tls&type=tcp#Paris"

    func testGeoUpdate() throws {
        let data = Data("rules".utf8)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        try SmartGeo.verify(data, digest: digest)
        XCTAssertThrowsError(try SmartGeo.verify(Data("broken".utf8), digest: digest))
        XCTAssertThrowsError(try SmartGeo.verify(data, digest: ""))
        let table: ResourceTable = ["domain": ["ru-proxy": ["domain:example.org"]],
                                    "ip": ["ru-country": ["192.0.2.0/24"]]]
        var doc: ObjectMap = ["routing": ["rules": [["ip": ["geoip:RU-COUNTRY"]]]],
                              "dns": ["servers": [["domains": ["geosite:ru-proxy"]]]]]
        var archived = doc
        try Server.expand(&archived, resources: [:], archive: ResourceArchive(table))
        try Server.expand(&doc, resources: table)
        XCTAssertEqual(try JSONSerialization.data(withJSONObject: archived, options: .sortedKeys),
                       try JSONSerialization.data(withJSONObject: doc, options: .sortedKeys))
        let text = String(decoding: try JSONSerialization.data(withJSONObject: doc), as: UTF8.self)
        XCTAssertTrue(text.contains("example.org"))
        XCTAssertTrue(text.contains("192.0.2.0"))
    }

    func testImport() throws {
        for data in [Data(sample.utf8), Data(sample.utf8).base64EncodedData()] {
            let servers = try Server.parse(data).0
            XCTAssertEqual(servers.count, 1)
            XCTAssertFalse(servers[0].isSmart)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: servers[0].config) as? [String: Any])
            XCTAssertEqual((json["inbounds"] as? [[String: Any]])?.first?["protocol"] as? String, "tun")
            XCTAssertEqual((json["outbounds"] as? [[String: Any]])?.count, 1)
        }
    }

    func testReject() {
        for value in ["", "{}", "bad", #"{"outbounds":[{"protocol":"freedom"}]}"#] {
            XCTAssertThrowsError(try Server.parse(Data(value.utf8)))
        }
    }
}

final class CoreTests: XCTestCase {
    #if canImport(ObjectiveC)
    func testNativeRoundTripAndRestart() throws {
        let config = Data(#"{"inbounds":[{"protocol":"tun","settings":{"name":"packetFlow","mtu":1400}}],"outbounds":[{"protocol":"blackhole"}],"log":{"loglevel":"none"}}"#.utf8)
        let packet: [UInt8] = [69, 0, 0, 28, 0, 0, 0, 0, 64, 1, 242, 204, 198, 18, 0, 1, 192, 0, 2, 1, 8, 0, 247, 253, 0, 1, 0, 1]
        for cycle in 0..<2 {
            let code = config.withUnsafeBytes { DrugStart($0.baseAddress, Int32($0.count), 0) }
            XCTAssertEqual(code, 0)
            guard code == 0 else { return }
            defer { DrugStop() }
            XCTAssertEqual(packet.withUnsafeBytes { DrugFeed($0.baseAddress, Int32($0.count)) }, 28)
            let read = expectation(description: "Xray userspace ICMP reply \(cycle)")
            DispatchQueue.global().async {
                if cycle == 0 {
                    var response = [UInt8](repeating: 0, count: 1500)
                    let size = response.withUnsafeMutableBytes { DrugRead($0.baseAddress, Int32($0.count)) }
                    XCTAssertEqual(size, 28)
                    XCTAssertEqual(Array(response[12..<20]), [192, 0, 2, 1, 198, 18, 0, 1])
                    XCTAssertEqual(response[20], 0)
                } else {
                    var response = [UInt8](repeating: 0, count: 4096)
                    var sizes = [UInt16](repeating: 0, count: 8)
                    let count = response.withUnsafeMutableBytes { bufPtr in
                        sizes.withUnsafeMutableBufferPointer { sizePtr in
                            DrugReadBatch(bufPtr.baseAddress, Int32(bufPtr.count), sizePtr.baseAddress, 8)
                        }
                    }
                    XCTAssertEqual(count, 1)
                    XCTAssertEqual(sizes[0], 28)
                    XCTAssertEqual(Array(response[12..<20]), [192, 0, 2, 1, 198, 18, 0, 1])
                }
                read.fulfill()
            }
            wait(for: [read], timeout: 4)
        }
        // Exercise DrugLastError & DrugRecentLogs on invalid config.
        let broken = Data("{bad json".utf8)
        XCTAssertEqual(broken.withUnsafeBytes { DrugStart($0.baseAddress, Int32($0.count), 0) }, -2)
        var errBuf = [UInt8](repeating: 0, count: 512)
        let errLen = errBuf.withUnsafeMutableBytes { DrugLastError($0.baseAddress, Int32($0.count)) }
        XCTAssertGreaterThan(errLen, 0)
        var logBuf = [UInt8](repeating: 0, count: 4096)
        let logLen = logBuf.withUnsafeMutableBytes { DrugRecentLogs($0.baseAddress, Int32($0.count)) }
        XCTAssertGreaterThan(logLen, 0)
        DrugClearLogs()
        XCTAssertEqual(logBuf.withUnsafeMutableBytes { DrugRecentLogs($0.baseAddress, Int32($0.count)) }, 0)
    }
    #endif

    func testTransports() throws {
        let base = "vless://11111111-1111-4111-8111-111111111111@example.org:443?"
        for link in [
            "trojan://test@example.org:443",
            "socks5://example.org:1080",
            "ss://YWVzLTI1Ni1nY206dGVzdA@example.org:443",
            base + "security=reality&type=tcp&sni=example.org&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
            base + "security=tls&type=ws",
            base + "security=tls&type=grpc&serviceName=test",
            base + "security=tls&type=xhttp&path=%2F"
        ] {
            XCTAssertEqual(try Server.parse(Data(link.utf8)).0.count, 1)
        }
    }
}

final class ExtendedTests: XCTestCase {
    func testPaths() throws {
        let response = Data(#"{"redirect":"idrug://auth?jwt=app.token.value"}"#.utf8)
        XCTAssertEqual(SessionExchange.token(response), "app.token.value")
        XCTAssertEqual(SessionExchange.token(Data(#"{"jwt":"abc"}"#.utf8)), "abc")
        XCTAssertNil(SessionExchange.token(Data(#"{"redirect":"idrug://auth?jwt=a&jwt=b"}"#.utf8)))

        let smartProfile = #"{"remarks":"🧠 Smart Europe","outbounds":[{"protocol":"vless","tag":"a","settings":{"vnext":[{"address":"example.org","port":443,"users":[{"id":"11111111-1111-4111-8111-111111111111"}]}]}},{"protocol":"trojan","tag":"b","settings":{"servers":[{"address":"example.net","port":443,"password":"p"}]}},{"protocol":"freedom","tag":"direct"}],"observatory":{"subjectSelector":["a","b"],"probeInterval":"15s","enableConcurrency":true},"routing":{"balancers":[{"tag":"lab","selector":["a","b"]}],"rules":[{"type":"field","domain":["domain:openai.com"],"balancerTag":"lab"},{"type":"field","network":"tcp,udp","outboundTag":"direct"}]}}"#
        let parsed = try Server.parse(Data(smartProfile.utf8)).0
        XCTAssertEqual(parsed.count, 1)
        XCTAssertTrue(parsed[0].isSmart)
        let runtimeData = try parsed[0].preparedConfig(dns: "1.1.1.1")
        let runtimeDoc = try XCTUnwrap(JSONSerialization.jsonObject(with: runtimeData) as? [String: Any])
        let obs = try XCTUnwrap(runtimeDoc["observatory"] as? [String: Any])
        XCTAssertEqual(obs["probeInterval"] as? String, "300s")
        XCTAssertEqual(obs["enableConcurrency"] as? Bool, false)

        var burstDoc: ObjectMap = ["burstObservatory": ["pingConfig": ["interval": "30s", "sampling": 10]]]
        Server.clampMobileObservatory(&burstDoc)
        let burstPing = try XCTUnwrap((burstDoc["burstObservatory"] as? ObjectMap)?["pingConfig"] as? ObjectMap)
        XCTAssertEqual(burstPing["interval"] as? String, "300s")
        XCTAssertEqual(burstPing["sampling"] as? Int, 2)
    }

    func testProbeIntervalsFitNativeDurationAndRespectMinimum() throws {
        for (input, expected) in [
            ("4m", "300s"), ("5m", "5m"), ("1h", "1h"), ("360s", "360s"), ("300001ms", "300001ms"),
            ("\(Int.max)m", "300s"), ("\(Int.min)m", "300s"), ("\(Int.max)h", "300s"),
            ("\(Int.max)s", "300s"), ("\(Int.max)ms", "300s")
        ] {
            var doc: ObjectMap = [
                "observatory": ["probeInterval": input],
                "burstObservatory": ["pingConfig": ["interval": input]]
            ]
            Server.clampMobileObservatory(&doc)
            let obs = try XCTUnwrap(doc["observatory"] as? ObjectMap)
            let burst = try XCTUnwrap((doc["burstObservatory"] as? ObjectMap)?["pingConfig"] as? ObjectMap)
            XCTAssertEqual(obs["probeInterval"] as? String, expected, input)
            XCTAssertEqual(burst["interval"] as? String, expected, input)
        }
    }

    func testWire() throws {
        let key = Data(repeating: 1, count: 32).base64EncodedString()
        let ini = "[Interface]\nPrivateKey = \(key)\nAddress = 10.1.0.2/32\n[Peer]\nPublicKey = \(key)\nAllowedIPs = 0.0.0.0/1, 128.0.0.0/1\nEndpoint = 192.0.2.1:51820"
        for awg in [false, true] {
            let raw = awg ? ini.replacingOccurrences(of: "[Peer]", with: "Jc = 4\nJmin = 10\nJmax = 50\n[Peer]") : ini
            let server = try XCTUnwrap(Server.parse(Data(raw.utf8)).0.first)
            XCTAssertEqual(server.kind, awg ? "AmneziaWG" : "WireGuard")
            XCTAssertTrue(String(decoding: try server.config, as: UTF8.self).contains("private_key=0101"))
            XCTAssertFalse(server.canUseLocalSmart())
            XCTAssertEqual(try server.preparedConfig(dns: "1.1.1.1", policy: SitePolicy(smart: true)), try server.config)
            XCTAssertThrowsError(try server.compactConfig(dns: "1.1.1.1", policy: SitePolicy(smart: true)))
        }
    }

    func testSubscriptionTextDetectionKeepsURITitlesAndEncodedBOM() throws {
        let link = "vless://11111111-1111-4111-8111-111111111111@example.org:443?security=tls#proxies:Berlin"
        let direct = try Server.parseBundle(Data(link.utf8))
        XCTAssertEqual(direct.servers.first?.name, "proxies:Berlin")
        let json = #"{"outbounds":[{"type":"trojan","server":"example.org","server_port":443,"password":"test"}]}"#
        let encoded = Data(("\u{feff}" + json).utf8).base64EncodedData()
        XCTAssertEqual(try Server.parseBundle(encoded).servers, try Server.parseBundle(Data(json.utf8)).servers)
    }

    func testCancelledImportDoesNotContinueConversion() async throws {
        try await Self.checkCancelledImport()
    }

    @MainActor private static func checkCancelledImport() async throws {
        let data = Data("trojan://test@example.org:443".utf8)
        let task = Task { @MainActor in try Server.parseBundle(data) }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled work must never deliver a profile")
        } catch is CancellationError {}
    }

    func testLineBudgetRejectsExtraRowsAndKeepsBoundary() throws {
        let comments = String(repeating: "# ignored\r\n", count: 1999)
        let link = "trojan://test@example.org:443"
        XCTAssertEqual(try Server.parseBundle(Data((comments + link).utf8)).servers.count, 1)
        XCTAssertThrowsError(try Server.parseBundle(Data((comments + link + "\n# extra").utf8))) { error in
            guard case SubscriptionError.tooLarge = error else { return XCTFail("Unexpected error \(error)") }
        }
    }

    func testMalformedConvertedNodeDoesNotDiscardOtherLocations() throws {
        let yaml = """
        proxies:
          - {name: bad, type: vless, server: example.org, port: 443, uuid: test, flow: [invalid]}
          - {name: broken, type: ss, server: example.org, port: 443, password: test, cipher: [invalid]}
          - {name: optional, type: vless, server: example.org, port: 443, uuid: test, flow: null}
          - {name: valid, type: trojan, server: example.org, port: 443, password: test}
        """
        #if canImport(Yams)
        let parsed = try Server.parseBundle(Data(yaml.utf8))
        XCTAssertEqual(parsed.rejected, 2)
        XCTAssertEqual(parsed.servers.map(\.name), ["optional", "valid"])
        #else
        XCTAssertThrowsError(try Server.parseBundle(Data(yaml.utf8)))
        #endif
    }

    func testFormats() throws {
        let raw = #"{"add":"example.org","port":"443","id":"11111111-1111-4111-8111-111111111111","net":"ws","tls":"tls","ps":"Sample"}"#
        let vm = "vmess://" + Data(raw.utf8).base64EncodedString()
        XCTAssertEqual(try Server.parse(Data(vm.utf8).base64EncodedData()).0.first?.kind, "VMESS · WS")
        let sb = #"{"outbounds":[{"type":"trojan","server":"example.org","server_port":443,"password":"test"}]}"#
        XCTAssertEqual(try Server.parse(Data(sb.utf8)).0.count, 1)
        #if canImport(Yams)
        let yaml = "proxies:\n  - {name: sample, type: trojan, server: example.org, port: 443, password: test}"
        XCTAssertEqual(try Server.parse(Data(yaml.utf8)).0.count, 1)
        #endif
    }
}

final class AndroidFixtures: XCTestCase {
    private func checkManagedDNS(_ doc: ObjectMap, host: String = "dns.adguard-dns.com") throws {
        if let probe = doc["observatory"] as? ObjectMap {
            XCTAssertEqual(probe["probeURL"] as? String, "https://captive.apple.com/hotspot-detect.html")
            XCTAssertEqual(probe["probeInterval"] as? String, "300s")
            XCTAssertEqual(probe["enableConcurrency"] as? Bool, false)
        }
        let dns = try XCTUnwrap(doc["dns"] as? ObjectMap)
        let servers = try XCTUnwrap(dns["servers"] as? [Any])
        let resolver = "https://\(host)/dns-query"
        XCTAssertEqual(servers.compactMap { $0 as? String }, [resolver])
        let scoped = servers.compactMap { $0 as? ObjectMap }
        guard !scoped.isEmpty else { return }
        XCTAssertEqual(scoped.compactMap { $0["address"] as? String }, ["77.88.8.8", resolver, "77.88.8.8"])
        XCTAssertTrue(scoped.allSatisfy { !($0["domains"] as? [String] ?? []).isEmpty })
        XCTAssertEqual(scoped.filter { $0["skipFallback"] as? Bool == true }.count, 2)
        let rules = try XCTUnwrap((doc["routing"] as? ObjectMap)?["rules"] as? [ObjectMap])
        XCTAssertTrue(rules.contains { $0["ip"] as? [String] == ["77.88.8.8/32"] && $0["port"] as? String == "53" })
        XCTAssertTrue(rules.contains { $0["domain"] as? [String] == ["full:" + host]
            && $0["port"] as? String == "443" && $0["ip"] == nil
            && ($0["outboundTag"] != nil || $0["balancerTag"] != nil) })
    }

    func testDeviceSmartPipeline() throws {
        let env = ProcessInfo.processInfo.environment
        guard let directory = env["IOS_SMART_OUTPUT"], let geo = env["IOS_SMART_GEO"],
              let path = env["IOS_MIXED_FIXTURE"] else { throw XCTSkip("Device fixtures not provided") }
        let items = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path)))
        let tables = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: geo)))
        let envelope: ObjectMap = ["profiles": items, "type": "idrug-full-profiles", "version": 1, "resources": tables]
        let parsed = try Server.parseBundle(JSONSerialization.data(withJSONObject: envelope))
        let archive = try XCTUnwrap(ResourceArchive(parsed.resources))
        let asset = try SmartGeo.Asset(ipHash: "fixture", siteHash: "fixture", json: Data(contentsOf: URL(fileURLWithPath: geo)))
        for api in [nil, asset] {
            let inputs = SmartGeo.Inputs(archive: archive, api: api)
            let restored = try JSONDecoder().decode(ResourceTable.self, from: inputs.resources())
            XCTAssertEqual(restored, parsed.resources)
        }
        let smart = parsed.servers.filter { $0.name.contains("🧠") }
        XCTAssertEqual(smart.count, 6)
        for (index, item) in smart.enumerated() {
            let policy = SitePolicy().resolved(for: item, managed: true)
            let data = try item.preparedConfig(dns: DNSPolicy.defaultAddress, resources: parsed.resources, policy: policy)
            let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? ObjectMap)
            try checkManagedDNS(doc)
            if doc["observatory"] != nil || doc["burstObservatory"] != nil {
                XCTAssertNotNil(doc["stats"])
            }
            try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("smart-\(index).json"))
            let compact = try item.preparedCompactPackage(dns: DNSPolicy.defaultAddress, resources: parsed.resources, policy: policy)
            try checkManagedDNS(XCTUnwrap(JSONSerialization.jsonObject(with: compact.config) as? ObjectMap))
            XCTAssertLessThan(compact.config.count, 32 * 1024)
            try compact.config.write(to: URL(fileURLWithPath: directory).appendingPathComponent("compact-\(index).json"))
            let yandex = try item.compactConfig(dns: DNSPolicy.yandex, policy: policy)
            try checkManagedDNS(XCTUnwrap(JSONSerialization.jsonObject(with: yandex) as? ObjectMap),
                                host: "common.dot.dns.yandex.net")
            try yandex.write(to: URL(fileURLWithPath: directory).appendingPathComponent("yandex-\(index).json"))
            if index == 0 {
                try compact.resources.write(to: URL(fileURLWithPath: directory).appendingPathComponent("compact-resources.json"))
            }
        }
    }

    func testMixedDelivery() throws {
        let path = ProcessInfo.processInfo.environment["IOS_MIXED_FIXTURE"]
        let url = path.map { URL(fileURLWithPath: $0) } ?? Bundle(for: Self.self).url(forResource: "mixed", withExtension: "json")
        let bytes = try Data(contentsOf: XCTUnwrap(url))
        let items = try JSONSerialization.jsonObject(with: bytes)
        let resources: [String: Any] = [
            "domain": [
                "ru-proxy": ["domain:example.org"],
                "ru-direct": ["domain:example.net"],
                "private": ["domain:localhost"]
            ],
            "ip": [
                "ru-proxy": ["192.0.2.0/24"],
                "ru-direct": ["198.51.100.0/24"],
                "private": ["10.0.0.0/8"]
            ]
        ]
        let envelope: ObjectMap = [
            "profiles": items,
            "type": "idrug-full-profiles",
            "version": 1,
            "resources": resources
        ]
        let bundle = try Server.parseBundle(JSONSerialization.data(withJSONObject: envelope))
        XCTAssertEqual(bundle.rejected, 0)
        XCTAssertEqual(bundle.servers.count, 12)
        let catalogue = LocationSection.catalogue(bundle.servers)
        XCTAssertEqual(catalogue.map(\.title), ["Smart", "VLESS", "WireGuard"])
        XCTAssertEqual(catalogue.map { $0.servers.count }, [6, 5, 1])
        XCTAssertTrue(bundle.servers.contains(where: \.wire))
        XCTAssertEqual(bundle.servers.filter { $0.name.contains("🧠") }.count, 6)
        XCTAssertEqual(bundle.servers.filter { $0.name.contains("🍏") }.count, 4)

        for item in bundle.servers where !item.wire {
            let prepared = try item.preparedConfig(dns: "1.1.1.1", resources: bundle.resources)
            let preparedText = String(decoding: prepared, as: UTF8.self)
            XCTAssertFalse(preparedText.contains("geosite:"))
            XCTAssertFalse(preparedText.contains("geoip:"))

            let root = try XCTUnwrap(JSONSerialization.jsonObject(with: prepared) as? ObjectMap)
            if item.name.contains("🧠") {
                XCTAssertTrue(item.isSmart)
                let outs = try XCTUnwrap(root["outbounds"] as? [ObjectMap])
                XCTAssertTrue(outs.contains { ($0["protocol"] as? String) == "dns" })
                let rules = ((root["routing"] as? ObjectMap)?["rules"] as? [ObjectMap]) ?? []
                XCTAssertEqual(rules.first?["port"] as? String, "53")
            }
        }
    }
}

final class SecurityValidationTests: XCTestCase {
    let source = #"{"outbounds":[{"protocol":"vless","tag":"a"}]}"#

    func testInvalidInputsRejected() throws {
        for key in ["masterKeyLog", "certificateFile", "webhook", "script", "keyFile", "unixSocket"] {
            let raw = source.replacingOccurrences(of: "\"tag\":\"a\"", with: "\"tag\":\"a\",\"\(key)\":\"file\"")
            XCTAssertThrowsError(try Server.parse(Data(raw.utf8)))
        }
        let insecure = #"{"outbounds":[{"protocol":"vless","tag":"a","streamSettings":{"tlsSettings":{"allowInsecure":true}}}]}"#
        XCTAssertThrowsError(try Server.parse(Data(insecure.utf8)))

        let extGeo = #"{"outbounds":[{"protocol":"vless","tag":"a"}],"routing":{"rules":[{"domain":["ext:custom.dat:cn"],"outboundTag":"a"}]}}"#
        XCTAssertThrowsError(try Server.parse(Data(extGeo.utf8)))
    }
}

final class MobilePolicyTests: XCTestCase {
    func testManagedTraceProbePreservesSubscriptionAndExistingIntervals() throws {
        let legacy = "https://1.1.1.1/cdn-cgi/trace"
        let replacement = "https://captive.apple.com/hotspot-detect.html"
        let custom = "https://example.org/health"
        let original: ObjectMap = [
            "inbounds": [["tag": "packet", "protocol": "tun"]],
            "outbounds": [["tag": "vpn", "protocol": "vless"]],
            "observatory": ["probeURL": legacy, "probeInterval": "600s", "subjectSelector": ["vpn"]] as ObjectMap
        ]
        let raw = try JSONSerialization.data(withJSONObject: original)
        let server = Server(id: "test", name: "test", kind: "VLESS", config: raw)
        for managed in [true, false, true] {
            let policy = SitePolicy().resolved(for: server, managed: managed)
            let data = try server.compactConfig(dns: DNSPolicy.defaultAddress, policy: policy)
            let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? ObjectMap)
            let probe = try XCTUnwrap(doc["observatory"] as? ObjectMap)
            XCTAssertEqual(probe["probeURL"] as? String, managed ? replacement : legacy)
            XCTAssertEqual(probe["probeInterval"] as? String, "600s")
            XCTAssertEqual(probe["subjectSelector"] as? [String], ["vpn"])
            XCTAssertEqual(probe["enableConcurrency"] as? Bool, false)
            XCTAssertNil(doc["burstObservatory"])
        }
        XCTAssertEqual(try server.config, raw)
        var doc: ObjectMap = [
            "observatory": ["probeUrl": custom],
            "burstObservatory": ["pingConfig": ["destination": legacy, "connectivity": custom]]
        ]
        Server.clampMobileObservatory(&doc, managed: true)
        let ping = try XCTUnwrap((doc["burstObservatory"] as? ObjectMap)?["pingConfig"] as? ObjectMap)
        XCTAssertEqual((doc["observatory"] as? ObjectMap)?["probeUrl"] as? String, custom)
        XCTAssertEqual(ping["destination"] as? String, replacement)
        XCTAssertEqual(ping["connectivity"] as? String, custom)
    }

    func testBurstSamplingCannotRevertToTenProbes() throws {
        let cases: [(ObjectMap, Int)] = [
            ([:], 2), (["sampling": 0], 2), (["sampling": -1], 2),
            (["sampling": 1], 1), (["sampling": 2], 2), (["sampling": 10], 2),
            (["samplingCount": 1], 1), (["samplingCount": -2], 2),
            (["sampling": 1, "samplingCount": 20], 1)
        ]
        for (settings, expected) in cases {
            var doc: ObjectMap = ["burstObservatory": ["pingConfig": settings]]
            for _ in 0..<2 {
                Server.clampMobileObservatory(&doc, managed: true)
                let ping = try XCTUnwrap((doc["burstObservatory"] as? ObjectMap)?["pingConfig"] as? ObjectMap)
                XCTAssertEqual(ping["sampling"] as? Int, expected)
                XCTAssertEqual(ping["interval"] as? String, "300s")
                XCTAssertNil(ping["samplingCount"])
                XCTAssertNil(ping["connectivity"])
                XCTAssertNil(doc["observatory"])
            }
        }
    }

    func testDoHRouteWithLabelOrTCPKeepsTheOriginalTargetAndOrder() throws {
        let adGuard = "https://dns.adguard-dns.com/dns-query"
        let yandex = "https://common.dot.dns.yandex.net/dns-query"
        let variants: [ObjectMap] = [
            ["ruleTag": "resolver"], ["network": "tcp"],
            ["ruleTag": "resolver", "network": "tcp,udp"], ["network": ["tcp"]]
        ]
        for variant in variants {
            for selected in [DNSPolicy.adGuard, DNSPolicy.yandex] {
                let endpoint = selected == DNSPolicy.adGuard ? adGuard : yandex
                let host = try XCTUnwrap(URL(string: endpoint)?.host)
                var legacy: ObjectMap = ["type": "field", "port": "443", "ip": ["1.1.1.1/32"], "outboundTag": "vpn"]
                legacy.merge(variant) { _, value in value }
                let direct: ObjectMap = ["type": "field", "port": "53", "ip": ["77.88.8.8/32"], "outboundTag": "local"]
                let config: ObjectMap = [
                    "inbounds": [["tag": "packet", "protocol": "tun"]],
                    "outbounds": [["tag": "vpn", "protocol": "vless"], ["tag": "local", "protocol": "freedom"]],
                    "routing": ["rules": [direct, legacy]],
                    "dns": ["servers": ["https://1.1.1.1/dns-query"]]
                ]
                let server = Server(id: "test", name: "test", kind: "VLESS", config: try JSONSerialization.data(withJSONObject: config))
                let policy = SitePolicy().resolved(for: server, managed: true)
                let bytes = try server.compactConfig(dns: selected, policy: policy)
                let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? ObjectMap)
                let dns = try XCTUnwrap(doc["dns"] as? ObjectMap)
                XCTAssertEqual(dns["servers"] as? [String], [endpoint])
                let rules = try XCTUnwrap((doc["routing"] as? ObjectMap)?["rules"] as? [ObjectMap])
                let target = try XCTUnwrap(rules.last)
                XCTAssertEqual(rules.dropLast().last?["ip"] as? [String], ["77.88.8.8/32"])
                XCTAssertEqual(target["domain"] as? [String], ["full:" + host])
                XCTAssertNil(target["ip"])
                XCTAssertEqual(target["outboundTag"] as? String, "vpn")
                XCTAssertEqual(target["ruleTag"] as? String, variant["ruleTag"] as? String)
                XCTAssertEqual(target["network"] as? String, variant["network"] as? String)
                XCTAssertEqual(target["network"] as? [String], variant["network"] as? [String])
            }
        }
    }

    func testDNSPresetDefaultsAndManualAddresses() {
        XCTAssertEqual(DNSPolicy.defaultAddress, "94.140.14.14")
        XCTAssertEqual(DNSPolicy.yandex, "77.88.8.8")
        for custom in ["192.0.2.3", "2001:db8::1"] {
            XCTAssertEqual(DNSPolicy.resolver(for: custom), custom)
        }
    }

    func testManagedDNSMatchesOnlyResolverRoutes() throws {
        let adGuard = "https://dns.adguard-dns.com/dns-query"
        let yandex = "https://common.dot.dns.yandex.net/dns-query"
        XCTAssertEqual(DNSPolicy.resolver(for: ""), adGuard)
        XCTAssertEqual(DNSPolicy.resolver(for: " 94.140.14.14 "), adGuard)
        XCTAssertEqual(DNSPolicy.resolver(for: "77.88.8.8"), yandex)
        XCTAssertEqual(DNSPolicy.resolver(for: "2001:db8::1"), "2001:db8::1")
        let outs: [ObjectMap] = [["protocol": "vless", "tag": "proxy"], ["protocol": "blackhole", "tag": "reject"]]
        for old in ["1.1.1.1", "8.8.8.8"] {
            let legacy = "https://\(old)/dns-query"
            var servers: [Any] = [["address": legacy, "domains": ["domain:example.org"],
                                   "skipFallback": true] as ObjectMap, old]
            var rules: [ObjectMap] = [
                ["ip": [old + "/32"], "port": "443", "balancerTag": "auto"],
                ["ip": [old, "192.0.2.1"], "port": "443", "outboundTag": "other"],
                ["ip": [old], "port": "853", "outboundTag": "other"],
                ["ip": [old], "port": 443, "outboundTag": "reject"],
                ["ip": [old], "port": "443", "network": "udp", "outboundTag": "proxy"]
            ]
            DNSPolicy.applyManaged(&servers, rules: &rules, outbounds: outs, preferred: yandex)
            let scoped = try XCTUnwrap(servers.first as? ObjectMap)
            XCTAssertEqual(scoped["address"] as? String, yandex)
            XCTAssertEqual(scoped["domains"] as? [String], ["domain:example.org"])
            XCTAssertEqual(scoped["skipFallback"] as? Bool, true)
            XCTAssertEqual(servers.last as? String, yandex)
            XCTAssertEqual(rules[0]["domain"] as? [String], ["full:common.dot.dns.yandex.net"])
            XCTAssertNil(rules[0]["ip"])
            XCTAssertEqual(rules[0]["balancerTag"] as? String, "auto")
            XCTAssertEqual(rules[1]["ip"] as? [String], [old, "192.0.2.1"])
            XCTAssertEqual(rules[2]["ip"] as? [String], [old])
            XCTAssertEqual(rules[3]["ip"] as? [String], [old])
            XCTAssertEqual(rules[4]["ip"] as? [String], [old])
        }
    }

    func testManagedResolverChangeFollowsTheNamedRoute() throws {
        let adGuard = DNSPolicy.resolver(for: DNSPolicy.adGuard)
        let yandex = DNSPolicy.resolver(for: DNSPolicy.yandex)
        var servers: [Any] = [adGuard]
        var rules: [ObjectMap] = [
            ["domain": ["full:dns.adguard-dns.com"], "port": 443, "outboundTag": "proxy"],
            ["domain": ["domain:dns.adguard-dns.com"], "port": 443, "outboundTag": "proxy"],
            ["domain": ["full:example.org"], "port": 443, "outboundTag": "proxy"]
        ]
        for (endpoint, host) in [(yandex, "common.dot.dns.yandex.net"), (adGuard, "dns.adguard-dns.com")] {
            DNSPolicy.applyManaged(&servers, rules: &rules, outbounds: [["protocol": "vless", "tag": "proxy"]],
                                   preferred: endpoint)
            XCTAssertEqual(servers as? [String], [endpoint])
            XCTAssertEqual(rules[0]["domain"] as? [String], ["full:" + host])
            XCTAssertEqual(rules[1]["domain"] as? [String], ["domain:dns.adguard-dns.com"])
            XCTAssertEqual(rules[2]["domain"] as? [String], ["full:example.org"])
        }
    }

    func testManagedDNSCombinesCommonResolversAndAcceptsStandardPort() throws {
        let endpoint = DNSPolicy.resolver(for: DNSPolicy.adGuard)
        let custom = "https://8.8.8.8:8443/dns-query"
        let scope: ObjectMap = ["address": "https://8.8.8.8:443/dns-query", "domains": ["domain:example.org"]]
        var servers: [Any] = ["https://1.1.1.1:443/dns-query", custom, scope, "8.8.8.8", endpoint, "1.1.1.1", custom]
        var rules: [ObjectMap] = [
            ["ip": ["1.1.1.1"], "port": "443", "balancerTag": "auto"],
            ["ip": ["8.8.8.8/32"], "port": "443", "ruleTag": "backup", "outboundTag": "vpn"]
        ]
        for _ in 0..<2 {
            DNSPolicy.applyManaged(&servers, rules: &rules, outbounds: [["tag": "vpn", "protocol": "vless"]],
                                          preferred: endpoint)
            XCTAssertEqual(servers.count, 4)
            XCTAssertEqual(servers.compactMap { $0 as? String }, [endpoint, custom, custom])
            let scoped = try XCTUnwrap(servers[2] as? ObjectMap)
            XCTAssertEqual(scoped["address"] as? String, endpoint)
            XCTAssertEqual(scoped["domains"] as? [String], ["domain:example.org"])
            XCTAssertEqual(rules.compactMap { $0["domain"] as? [String] },
                           [["full:dns.adguard-dns.com"], ["full:dns.adguard-dns.com"]])
            XCTAssertEqual(rules[1]["ruleTag"] as? String, "backup")
        }
    }

    func testEmbeddedDNSPreservesExternalProfilesAndExistingProviderRules() throws {
        let adGuard = "https://dns.adguard-dns.com/dns-query"
        let legacy = "https://8.8.8.8/dns-query"
        func resolvers(_ servers: [Any], managed: Bool, selected: String) throws -> [Any] {
            let config: ObjectMap = [
                "inbounds": [["tag": "packet", "protocol": "tun"]],
                "outbounds": [["tag": "vpn", "protocol": "vless"]],
                "dns": ["servers": servers]
            ]
            let server = Server(id: "test", name: "test", kind: "VLESS", config: try JSONSerialization.data(withJSONObject: config))
            let policy = SitePolicy().resolved(for: server, managed: managed)
            let bytes = try server.compactConfig(dns: selected, policy: policy)
            let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? ObjectMap)
            return try XCTUnwrap((doc["dns"] as? ObjectMap)?["servers"] as? [Any])
        }
        let external = try resolvers([legacy, "192.0.2.3"], managed: false, selected: DNSPolicy.adGuard)
        XCTAssertEqual(external as? [String], [legacy, "192.0.2.3"])
        let current = try resolvers([adGuard], managed: true, selected: DNSPolicy.adGuard)
        XCTAssertEqual(current as? [String], [adGuard])
        let dedicated = "https://resolver.example.org/dns-query"
        let unchanged = try resolvers([dedicated], managed: true, selected: DNSPolicy.adGuard)
        XCTAssertEqual(unchanged as? [String], [dedicated])
        let protected = try resolvers([legacy, ["address": "8.8.8.8", "port": 5300] as ObjectMap],
                                      managed: true, selected: "192.0.2.3")
        XCTAssertEqual(protected.first as? String, adGuard)
        XCTAssertEqual((protected.last as? ObjectMap)?["port"] as? Int, 5300)
        let empty = try resolvers([], managed: true, selected: DNSPolicy.yandex)
        XCTAssertEqual(empty as? [String], ["https://common.dot.dns.yandex.net/dns-query"])
        let scoped: ObjectMap = ["address": "77.88.8.8", "port": 53, "domains": ["domain:example.org"], "skipFallback": true]
        let upgraded = try resolvers([scoped, legacy], managed: true, selected: DNSPolicy.adGuard)
        XCTAssertEqual(upgraded.count, 2)
        XCTAssertEqual((upgraded.first as? ObjectMap)?["port"] as? Int, 53)
        XCTAssertEqual(upgraded.last as? String, adGuard)
    }

    func testAllowedNetworks() {
        XCTAssertEqual(AllowedNetwork("0.0.0.0/0")?.mask, "0.0.0.0")
        XCTAssertEqual(AllowedNetwork("192.168.11.44/23")?.address, "192.168.10.0")
        XCTAssertEqual(AllowedNetwork("128.0.0.0/1")?.mask, "128.0.0.0")
        XCTAssertEqual(AllowedNetwork("192.0.2.1/32")?.mask, "255.255.255.255")
        XCTAssertEqual(AllowedNetwork("2001:db8::17/64")?.address, "2001:db8::")
        XCTAssertEqual(AllowedNetwork("::/0")?.prefix, 0)
        for invalid in ["::/129", "10.0.0.1/33", "foo/24", "10.0.0.1/-1", "10.0.0.1"] {
            XCTAssertNil(AllowedNetwork(invalid))
        }
    }

    func testDomainEditorAndCompilerEnforceTheSameLimits() throws {
        let many = (1...512).map { "site\($0).example" }.joined(separator: ", ")
        let repeated = many + "\nSITE1.EXAMPLE"
        let full = repeated + String(repeating: " ", count: 32768 - repeated.utf8.count)
        XCTAssertEqual(full.utf8.count, 32768)
        XCTAssertNoThrow(try SitePolicy.validateDomains(full))
        XCTAssertEqual(try SitePolicy.domains(full).count, 512)
        XCTAssertEqual(try SitePolicy.domains(" ,,,b.Example\n A.EXAMPLE,\tB.example,, "),
                       ["domain:a.example", "domain:b.example"])
        for invalid in [full + " ", many + ",new.example", "bad..example", String(repeating: ".", count: 32768)] {
            XCTAssertThrowsError(try SitePolicy.validateDomains(invalid))
            XCTAssertThrowsError(try SitePolicy.domains(invalid))
        }
    }

    func testSiteRules() throws {
        XCTAssertThrowsError(try SitePolicy.domains("https://example.com"))
        XCTAssertThrowsError(try SitePolicy.domains("192.0.2.1"))
        var outs: [ObjectMap] = [["protocol": "vless", "tag": "vpn"], ["protocol": "freedom", "tag": "local"]]
        var rules: [ObjectMap] = [["outboundTag": "local", "domain": ["domain:example.org"]],
                                  ["balancerTag": "auto", "network": "tcp,udp"]]
        try SitePolicy(direct: "example.com", proxy: "CHAT.example.com,chat.example.com").apply(to: &rules, outbounds: &outs)
        XCTAssertEqual(rules.first?["domain"] as? [String], ["domain:chat.example.com"])
        XCTAssertEqual(rules.first?["balancerTag"] as? String, "auto")
        XCTAssertEqual(rules[1]["outboundTag"] as? String, outs.last?["tag"] as? String)
        try SitePolicy(global: true).apply(to: &rules, outbounds: &outs)
        XCTAssertFalse(rules.contains { $0["outboundTag"] != nil })
        XCTAssertEqual(rules.last?["balancerTag"] as? String, "auto")
    }
}

final class SubscriptionNoticeTests: XCTestCase {
    func testExpiredNoticeRequiresCompleteSet() {
        let messages = ["⚠ Подписка закончилась · idrug.pw", "Продлите подписку в ЛК", "Затем обновите подписку"]
        let rows = messages.map { Server(id: $0, name: $0, kind: "VLESS · RAW", config: Data()) }
        XCTAssertFalse(Array(rows.prefix(2)).isExpiryNotice)
        XCTAssertTrue(rows.isExpiryNotice)
        XCTAssertFalse((rows + [Server(id: "fi", name: "FI", kind: "VLESS · RAW", config: Data())]).isExpiryNotice)
    }
}

final class LocalSmartTests: XCTestCase {
    private func runtime(_ server: Server, _ policy: SitePolicy) throws -> ObjectMap {
        let data = try server.compactConfig(dns: "1.1.1.1", policy: policy)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? ObjectMap)
    }

    func testManagedSubscriptionIgnoresSavedModeAndManualRules() throws {
        let link = "vless://11111111-1111-4111-8111-111111111111@example.org:443?security=tls&type=tcp#Paris"
        let server = try XCTUnwrap(Server.parse(Data(link.utf8)).0.first)
        for global in [true, false] {
            let preferences = SitePolicy(global: global, direct: "one.example", proxy: "two.example")
            let managed = preferences.resolved(for: server, managed: true)
            XCTAssertFalse(managed.global)
            XCTAssertFalse(managed.smart)
            XCTAssertTrue(managed.proxy.isEmpty && managed.direct.isEmpty)
            let external = preferences.resolved(for: server, managed: false)
            XCTAssertEqual(external.smart, !global)
            XCTAssertEqual(external.global, global)
            XCTAssertEqual(external.direct, global ? "" : "one.example")
            XCTAssertEqual(SitePolicy.WebsiteMode.resolve(managed: true, eligible: true, global: global), .profile)
            XCTAssertEqual(SitePolicy.WebsiteMode.resolve(managed: false, eligible: false, global: global), .profile)
            XCTAssertEqual(SitePolicy.WebsiteMode.resolve(managed: false, eligible: true, global: global),
                           global ? .direct : .smart)
        }
    }

    func testPlainLinkKeepsVPNForDNSForcedDomainsAndFallback() throws {
        let url = "vless://11111111-1111-4111-8111-111111111111@example.org:443?security=tls&type=tcp#Paris"
        let server = try XCTUnwrap(Server.parse(Data(url.utf8)).0.first)
        let saved = try server.config
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? ObjectMap)
        XCTAssertTrue(Server.supportsLocalSmart(original))
        XCTAssertEqual(server.supportsLocalSmart, true)
        let legacy = Server(id: server.id, name: server.name, kind: server.kind, config: saved)
        XCTAssertTrue(legacy.canUseLocalSmart())
        let policy = SitePolicy(direct: "example.ru", proxy: "secure.example.ru", smart: true)
        let doc = try runtime(server, policy)
        XCTAssertNil(doc["dns"])
        let outs = try XCTUnwrap(doc["outbounds"] as? [ObjectMap])
        let vpn = try XCTUnwrap(outs.first { $0["protocol"] as? String == "vless" }?["tag"] as? String)
        let direct = try XCTUnwrap(outs.first { $0["protocol"] as? String == "freedom" }?["tag"] as? String)
        XCTAssertNotEqual(vpn, direct)
        XCTAssertEqual(outs.filter { $0["protocol"] as? String == "freedom" }.count, 1)
        let routing = try XCTUnwrap(doc["routing"] as? ObjectMap)
        XCTAssertEqual(routing["domainStrategy"] as? String, "IPIfNonMatch")
        // The independent QUIC toggle can insert an earlier UDP/443 block.
        let rules = try XCTUnwrap(routing["rules"] as? [ObjectMap]).filter { $0["port"] as? String != "443" }
        guard rules.count == 8 else { return XCTFail("Unexpected routing rule count: \(rules.count)") }
        XCTAssertEqual(rules.compactMap { $0["outboundTag"] as? String },
                       [vpn, vpn, direct, vpn, vpn, direct, direct, vpn])
        XCTAssertEqual(rules[0]["inboundTag"] as? [String], ["packet"])
        XCTAssertEqual(rules[0]["port"] as? String, "53")
        XCTAssertEqual(rules[0]["network"] as? String, "tcp,udp")
        XCTAssertNil(rules[0]["domain"])
        XCTAssertEqual(rules[1]["domain"] as? [String], ["domain:secure.example.ru"])
        XCTAssertEqual(rules[2]["domain"] as? [String], ["domain:example.ru"])
        XCTAssertEqual(rules[3]["domain"] as? [String], ["geosite:ru-proxy"])
        XCTAssertEqual(rules[4]["ip"] as? [String], ["geoip:ru-proxy"])
        XCTAssertEqual(rules[5]["domain"] as? [String], ["geosite:ru-direct", "geosite:private", "domain:ru", "domain:xn--p1ai"])
        XCTAssertEqual(rules[6]["ip"] as? [String], ["geoip:ru-direct", "geoip:private"])
        XCTAssertEqual(rules[7]["network"] as? String, "tcp,udp")
        XCTAssertTrue(rules.allSatisfy { $0["domain"] == nil || $0["ip"] == nil })
        if Bundle.main.url(forResource: "Routing", withExtension: "json") != nil {
            var validation = doc
            try Server.expand(&validation, resources: [:], validateOnly: true)
        }
        XCTAssertEqual(try server.config, saved)
        XCTAssertFalse(server.isSmart)
    }

    func testLocalSmartAvoidsTagCollisionsAndGlobalWins() throws {
        for tag in [nil, "", "idrug-local"] as [String?] {
            var proxy: ObjectMap = ["protocol": "trojan"]
            proxy["tag"] = tag
            let raw = try JSONSerialization.data(withJSONObject: ["outbounds": [proxy]])
            let server = try XCTUnwrap(Server.parse(raw).0.first)
            let smart = try runtime(server, SitePolicy(smart: true))
            let outs = try XCTUnwrap(smart["outbounds"] as? [ObjectMap])
            let tags = outs.compactMap { $0["tag"] as? String }
            XCTAssertEqual(tags.count, outs.count)
            XCTAssertFalse(tags.contains(""))
            XCTAssertEqual(Set(tags).count, outs.count)
            let global = try runtime(server, SitePolicy(global: true, smart: true))
            let expected = try runtime(server, SitePolicy(global: true))
            XCTAssertEqual(global as NSDictionary, expected as NSDictionary)
        }
    }

    func testReadyProfilesAndChainsRemainUnchanged() throws {
        let base: ObjectMap = ["protocol": "vless", "tag": "vpn"]
        let cases: [ObjectMap] = [
            ["routing": ["rules": [["type": "field", "network": "tcp,udp", "outboundTag": "vpn"]]]],
            ["routing": ["balancers": [["tag": "auto", "selector": ["vpn"]] as ObjectMap]]],
            ["dns": ["servers": ["1.1.1.1"]]],
            ["fakedns": []], ["observatory": ObjectMap()], ["burstObservatory": ObjectMap()],
            ["outbounds": [base, ["protocol": "trojan", "tag": "next"]]],
            ["outbounds": [["protocol": "wireguard"]]],
            ["outbounds": [["protocol": "vless", "proxySettings": ["tag": "next"]] as ObjectMap]],
            ["outbounds": [["protocol": "vless", "streamSettings": ["sockopt": ["dialerProxy": "next"]]] as ObjectMap]]
        ]
        for (index, extra) in cases.enumerated() {
            var doc: ObjectMap = ["outbounds": [base], "inbounds": [["protocol": "tun", "tag": "packet"]]]
            doc.merge(extra) { _, value in value }
            XCTAssertFalse(Server.supportsLocalSmart(doc), "Case \(index)")
            let server = Server(id: "test", name: "Test", kind: "Xray",
                                config: try JSONSerialization.data(withJSONObject: doc), supportsLocalSmart: true)
            let expected = try runtime(server, SitePolicy())
            let smart = try runtime(server, SitePolicy(smart: true))
            XCTAssertEqual(smart as NSDictionary, expected as NSDictionary, "Case \(index)")
        }
    }
}

final class SmartResourceTests: XCTestCase {
    func testValidationPrefersSuppliedGroupsAndAccountsForBundledAliases() throws {
        let rule: ObjectMap = ["ip": ["geoip:RU"]]
        var doc: ObjectMap = ["routing": ["rules": [rule]]]
        let exact: ResourceTable = ["ip": ["ru": ["192.0.2.0/24"],
                                           "ru-country": Array(repeating: "198.51.100.0/24", count: Server.maxExpandedRuleEntries + 1)]]
        try Server.expand(&doc, resources: exact, validateOnly: true)
        let aliasOnly: ResourceTable = ["ip": ["ru-country": ["192.0.2.0/24"]]]
        try Server.expand(&doc, resources: aliasOnly, validateOnly: true)

        guard let url = Bundle.main.url(forResource: "Routing", withExtension: "json") else {
            // Portable tests also exercise installations without a bundled fallback.
            XCTAssertThrowsError(try Server.expand(&doc, resources: [:], validateOnly: true))
            try Server.expand(&doc, resources: [:], allowUnresolvedWhenNoBundle: true, validateOnly: true)
            return
        }
        let bundle = try JSONDecoder().decode(ResourceTable.self, from: Data(contentsOf: url))
        let count = try XCTUnwrap(bundle["ip"]?["ru"]?.count ?? bundle["ip"]?["ru-country"]?.count)
        guard count > 0, count <= Server.maxExpandedRuleEntries else { return XCTFail("Unexpected RU group size") }
        let remaining = Server.maxExpandedRuleEntries - count
        doc["dns"] = ["servers": [["domains": ["geosite:fixture"]]]]
        for extra in [0, 1] {
            let table: ResourceTable = ["domain": ["fixture": Array(repeating: "full:example.org", count: remaining + extra)]]
            if extra == 0 {
                try Server.expand(&doc, resources: table, validateOnly: true)
            } else {
                XCTAssertThrowsError(try Server.expand(&doc, resources: table, validateOnly: true)) { error in
                    guard case SubscriptionError.tooLarge = error else { return XCTFail("Expected size limit") }
                }
            }
        }
    }

    func testValidationDoesNotMaterializeOrMutateRules() throws {
        let table: ResourceTable = [
            "domain": ["test-a": ["domain:example.org"]],
            "ip": ["test-b": ["192.0.2.0/24"]]
        ]
        let entry: ObjectMap = ["domain": ["geosite:test-a"], "ip": ["geoip:test-b"]]
        let dns: ObjectMap = ["domains": ["geosite:test-a"], "expectIPs": ["geoip:test-b"]]
        var doc: ObjectMap = ["routing": ["rules": [entry]], "dns": ["servers": [dns]]]
        let original = try JSONSerialization.data(withJSONObject: doc, options: .sortedKeys)
        try Server.expand(&doc, resources: table, validateOnly: true)
        XCTAssertEqual(try JSONSerialization.data(withJSONObject: doc, options: .sortedKeys), original)
        try Server.expand(&doc, resources: table)
        let expanded = String(decoding: try JSONSerialization.data(withJSONObject: doc), as: UTF8.self)
        XCTAssertFalse(expanded.contains("geosite:"))
        XCTAssertFalse(expanded.contains("geoip:"))
    }

    func testValidationStillEnforcesDNSAndRoutingLimits() {
        let rows = Array(repeating: "full:example.org", count: Server.maxExpandedRuleEntries)
        let table: ResourceTable = ["domain": ["test": rows]]
        for mode in [true, false] {
            var doc: ObjectMap = ["routing": ["rules": [["domain": ["geosite:test"]]]],
                                  "dns": ["servers": [["domains": ["geosite:test"]]]]]
            XCTAssertThrowsError(try Server.expand(&doc, resources: table, validateOnly: mode))
            for bad in ["ext:local.dat:test", "geosite:missing-test-group"] {
                var invalid: ObjectMap = ["dns": ["servers": [["domains": [bad]]]]]
                XCTAssertThrowsError(try Server.expand(&invalid, resources: table, validateOnly: mode))
            }
        }
    }

    func testSmartEnvelopeBase64AndJSONAgree() throws {
        let data = Data(sampleEnvelope.utf8)
        let plain = try Server.parseBundle(data)
        let encoded = try Server.parseBundle(data.base64EncodedData())
        XCTAssertEqual(plain.resources["domain"]?["test"], ["full:example.org"])
        XCTAssertEqual(plain.resources, encoded.resources)
        XCTAssertEqual(plain.servers, encoded.servers)
        XCTAssertEqual(plain.servers.count, 1)
    }

    func testJSONFastPathAndLegacyEnvelopeAgree() throws {
        let source = sampleEnvelope.replacingOccurrences(of: "\"Smart\"", with: "\"🇩🇪 🧠 Smart 🍏\"")
        let reference = try Server.parseBundle(Data(source.utf8))
        XCTAssertEqual(reference.servers.first?.name, "🇩🇪 🧠 Smart 🍏")
        for text in ["  \r\n" + source, "\u{feff}" + source, Data(source.utf8).base64EncodedString()] {
            let parsed = try Server.parseBundle(Data(text.utf8))
            XCTAssertEqual(parsed.servers, reference.servers)
            XCTAssertEqual(parsed.resources, reference.resources)
        }
        let invalid = source.replacingOccurrences(of: "\"version\":1", with: "\"version\":2")
        XCTAssertThrowsError(try Server.parseBundle(Data(invalid.utf8)))
    }

    private var sampleEnvelope: String {
        """
        {"type":"idrug-full-profiles","version":1,"resources":{"domain":{"test":["full:example.org"]}},
        "profiles":[{"remarks":"Smart","outbounds":[{"protocol":"vless","tag":"proxy","settings":{"vnext":[
        {"address":"example.org","port":443,"users":[{"id":"11111111-1111-4111-8111-111111111111"}]}]}}],
        "routing":{"rules":[{"type":"field","domain":["geosite:test"],"outboundTag":"proxy"}]}}]}
        """
    }
}

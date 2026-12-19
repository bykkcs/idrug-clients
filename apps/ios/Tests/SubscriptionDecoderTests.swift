import Foundation
import XCTest

/// Both import paths use synthetic connections and the bundled catalogue.
/// Compare the actual tunnel payload without printing it on failure.
final class SubscriptionDecoderTests: XCTestCase {
    private static func decoded(_ data: Data) throws -> ParsedSubscription {
        let actual = try SubscriptionDecoder.decode(data)
        return try ParsedSubscription(servers: actual.servers, rejected: actual.rejected,
                                      resources: actual.archive?.table() ?? [:])
    }

    private let vless = "vless://11111111-1111-4111-8111-111111111111@example.org:443?"
    private let resources: ResourceTable = [
        "domain": ["ru-proxy": ["domain:example.org"], "ru-direct": ["domain:example.net"],
                   "private": ["domain:localhost"]],
        "ip": ["ru-proxy": ["192.0.2.0/24"], "ru-direct": ["198.51.100.0/24"], "private": ["10.0.0.0/8"]]
    ]

    private var wire: String {
        let key = Data(repeating: 1, count: 32).base64EncodedString()
        return """
        [Interface]
        PrivateKey = \(key)
        Address = 10.1.0.2/32
        [Peer]
        PublicKey = \(key)
        AllowedIPs = 0.0.0.0/1, 128.0.0.0/1
        Endpoint = 192.0.2.1:51820
        """
    }

    private func xray(_ number: Int) -> ObjectMap {
        let user = ["id": "11111111-1111-4111-8111-111111111111"]
        let host: ObjectMap = ["address": "node-\(number).example.org", "port": 443, "users": [user]]
        let node: ObjectMap = ["protocol": "vless", "tag": "proxy", "settings": ["vnext": [host]]]
        return ["outbounds": [node]]
    }

    private func encode(_ input: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: input, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private func envelope(_ entries: Any) throws -> Data {
        try encode(["type": "idrug-full-profiles", "profiles": entries, "version": 1, "resources": resources] as ObjectMap)
    }

    @discardableResult
    private func compare(_ data: Data, file: StaticString = #filePath, line: UInt = #line) throws -> ParsedSubscription {
        let reference = try Server.parseBundle(data)
        let actual = try Self.decoded(data)
        XCTAssertEqual(actual.resources, reference.resources, file: file, line: line)
        XCTAssertEqual(actual.rejected, reference.rejected, file: file, line: line)
        XCTAssertEqual(actual.servers.count, reference.servers.count, file: file, line: line)
        for (index, pair) in zip(actual.servers, reference.servers).enumerated() {
            let (row, old) = pair
            XCTAssertTrue(row == old, "Different server at index \(index)", file: file, line: line)
            XCTAssertTrue(try row.config == old.config, "Different configuration at index \(index)", file: file, line: line)
        }
        return actual
    }

    private func reject(_ data: Data, as failure: SubscriptionError,
                        file: StaticString = #filePath, line: UInt = #line) {
        for parse in [Server.parseBundle, Self.decoded] {
            XCTAssertThrowsError(try parse(data), file: file, line: line) {
                XCTAssertEqual($0 as? SubscriptionError, failure, file: file, line: line)
            }
        }
    }

    func testBundledSmartAndWireProfilesKeepTheirPayloadAndResourceTables() throws {
        let path = ProcessInfo.processInfo.environment["IOS_MIXED_FIXTURE"]
        let url = path.map { URL(fileURLWithPath: $0) } ?? Bundle(for: Self.self).url(forResource: "mixed", withExtension: "json")
        let bytes = try Data(contentsOf: XCTUnwrap(url))
        let rows = try JSONSerialization.jsonObject(with: bytes)
        let input = try envelope(rows)
        let bundle = try compare(input)
        XCTAssertEqual(bundle.servers.count, 12)
        XCTAssertEqual(bundle.rejected, 0)
        XCTAssertEqual(bundle.resources, resources)
        XCTAssertEqual(LocationSection.catalogue(bundle.servers).map(\.title), ["Smart", "VLESS", "WireGuard"])
        try compare(bytes)
        try compare(input.base64EncodedData())
    }

    func testMixedEscapesMalformedEntriesAndDuplicatesKeepSourceNumbering() throws {
        var named = xray(1)
        named["remarks"] = #"🧠 Символы ],[ },{ \" и \\ "profiles":["#
        named["routing"] = ["rules": [["type": "field", "domain": ["geosite:ru-proxy"], "outboundTag": "proxy"] as ObjectMap]]
        let bad: ObjectMap = ["outbounds": [["protocol": "unsupported"]]]
        let rows: [Any] = [named, 1, true, NSNull(), [1, 2], "broken", named, ObjectMap(), bad, bad, xray(2)]
        let data = try envelope(rows)
        let result = try compare(data)
        XCTAssertEqual(result.servers.count, 2)
        XCTAssertEqual(result.servers.last?.name, "Xray · 5")
        XCTAssertEqual(result.rejected, 3)
        let padded = Data([0, 0, 0]) + Data("\u{feff}\r\n ".utf8) + data + Data("\n".utf8)
        try compare(padded.dropFirst(3))
        try compare(Data("\t  ".utf8) + data)
    }

    func testTopLevelArrayUsesOriginalDataIndicesAndPreservesEscapedURIs() throws {
        let links = [
            vless + "security=tls&type=xhttp&path=%2Fa%2Cb#%F0%9F%87%A9%F0%9F%87%AA",
            vless + "security=reality&type=tcp&sni=example.org&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
            vless + "security=tls&type=grpc&serviceName=test",
            "ss://YWVzLTI1Ni1nY206dGVzdA@example.org:443",
            "socks5://example.org:1080",
            "trojan://test@example.org:443"
        ]
        let data = try encode(links + [links[0], "not a connection"])
        let framed = Data("discard".utf8) + data + Data([0])
        let result = try compare(framed.dropFirst(7).dropLast())
        XCTAssertEqual(result.servers.count, links.count)
        XCTAssertEqual(result.rejected, 1)
        try compare(Data(links.joined(separator: "\r\n").utf8))
    }

    func testWireDeviceAndBase64NormalizeBeforeDuplicateElimination() throws {
        let enhanced = wire.replacingOccurrences(of: "[Peer]", with: "Jc = 4\nJmin = 10\nJmax = 50\n[Peer]")
        let device = wire.replacingOccurrences(of: "[Interface]", with: "[Device]")
        let group: ObjectMap = [
            "type": "WireGuard",
            "servers": [["name": "First", "config": Data(wire.utf8).base64EncodedString()],
                        ["name": "Repeated", "config": device], ["config": "invalid"]]
        ]
        let other: ObjectMap = ["type": "AmneziaWG", "servers": [["config": enhanced]]]
        let result = try compare(encode([group, xray(0), other, group]))
        XCTAssertEqual(result.servers.map(\.family), ["WireGuard", "VLESS", "AmneziaWG"])
        XCTAssertEqual(result.servers.prefix(2).map(\.name), ["First", "Xray · 3"])
        XCTAssertEqual(result.rejected, 2)
        for input in [wire, device, enhanced] { try compare(Data(input.utf8)) }
    }

    func testSingBoxExpansionSkipsSelectorsAndRejectsBadEndpoints() throws {
        let proxy: ObjectMap = ["type": "trojan", "name": "A", "server": "example.org",
                                "server_port": 443, "password": "test"]
        let blocked: ObjectMap = ["type": "socks", "server": "example.org", "server_port": 0]
        let sing: ObjectMap = ["outbounds": [["type": "selector"], ["type": "direct"], proxy, blocked]]
        let result = try compare(encode([sing, xray(0), sing]))
        XCTAssertEqual(result.servers.count, 2)
        XCTAssertEqual(result.rejected, 1)
        try compare(encode(sing))
    }

    func testFallbackForSingleDocumentsYAMLAndEncodedVMess() throws {
        let raw = #"{"add":"example.org","port":"443","id":"11111111-1111-4111-8111-111111111111","net":"ws","tls":"tls","ps":"Sample"}"#
        let vm = "vmess://" + Data(raw.utf8).base64EncodedString()
        let input = Data(("\u{feff}" + vm).utf8)
        try compare(input)
        try compare(input.base64EncodedData())
        var single = xray(0)
        single["profiles"] = [String](repeating: "metadata", count: SubscriptionParser.maxProfiles + 1)
        try compare(encode(single))
        #if canImport(Yams)
        let yaml = """
        proxies:
          - {name: bad, type: ss, server: example.org, port: 443, cipher: [invalid], password: test}
          - {name: valid, type: trojan, server: example.org, port: 443, password: test}
        """
        XCTAssertEqual(try compare(Data(yaml.utf8)).rejected, 1)
        #endif
    }

    func testPaddedArraysPreserveLegacyTextTrimming() throws {
        let array = try encode([xray(1)])
        let bom = Data("\u{feff}".utf8)
        try compare(bom + array + bom)
        try compare(array + Data("\u{00a0}".utf8))
    }

    func testMalformedUTF8InALabelPreservesLegacyTextRepair() throws {
        var row = xray(1)
        row["remarks"] = "Example Label"
        for var input in [try encode([row]), try envelope([row])] {
            let label = try XCTUnwrap(input.range(of: Data("Label".utf8)))
            input[label.lowerBound] = 0xff
            let result = try compare(input)
            XCTAssertEqual(result.servers.count, 1)
        }
    }

    func testMalformedOrTruncatedJSONNeverPublishesEarlierRows() throws {
        let good = try encode([xray(1)])
        for suffix in [",", ",,{}]", ",\"unterminated]", ",{\"outbounds\":}]", ",[1,2}}]", "] trailing"] {
            reject(good.dropLast() + Data(suffix.utf8), as: .invalid)
        }
        for text in [
            #"{"type":"idrug-full-profiles","version":2,"resources":{},"profiles":[]}"#,
            #"{"type":"idrug-full-profiles","version":1,"profiles":[]}"#,
            #"{"type":"idrug-full-profiles","version":1,"resources":{},"profiles":null}"#
        ] { reject(Data(text.utf8), as: .invalid) }
        reject(Data("[]".utf8), as: .unsupported)
        reject(Data("[null,{},1]".utf8), as: .unsupported)
    }

    func testRawAndExpandedProfileLimitsApplyBeforeDeduplication() throws {
        let count = SubscriptionParser.maxProfiles
        let rows = (0..<count).map(xray)
        XCTAssertEqual(try compare(encode(rows)).servers.count, count)
        reject(try encode(rows + [rows[0]]), as: .tooLarge)
        let repeated = Array(repeating: ["config": wire], count: count)
        let group: ObjectMap = ["type": "wireguard", "servers": repeated]
        XCTAssertEqual(try compare(encode([group])).servers.count, 1)
        reject(try encode([group, xray(1)]), as: .tooLarge)
        let nodes: [ObjectMap] = (0...count).map {
            ["type": "trojan", "server": "node-\($0).example.org", "server_port": 443, "password": "test"]
        }
        reject(try encode([["outbounds": nodes]]), as: .tooLarge)
    }

    func testImportByteLimitRejectsBeforeParsing() {
        reject(Data(count: SubscriptionParser.maxImportBytes + 1), as: .tooLarge)
    }

    func testCancelledTasksCannotReturnAnImportedSubscription() async throws {
        try await Self.checkCancelled()
    }

    @MainActor private static func checkCancelled() async throws {
        let line = "trojan://test@example.org:443"
        let array = try JSONSerialization.data(withJSONObject: [line])
        for bytes in [array, Data(line.utf8), Data("[".utf8)] {
            for parse in [Server.parseBundle, Self.decoded] {
                let task = Task { @MainActor in try parse(bytes) }
                task.cancel()
                do {
                    _ = try await task.value
                    XCTFail("Cancelled work returned a subscription")
                } catch is CancellationError {}
            }
        }
    }

    func testEscapedProfilesKeyAndAmbiguousLists() throws {
        let row = String(decoding: try encode(xray(1)), as: UTF8.self)
        let header = #"{"type":"idrug-full-profiles","version":1,"resources":{},"prof\u0069les":["#
        let valid = Data((header + row + "]}").utf8)
        try compare(valid)
        try compare(valid.base64EncodedData())
        for other in ["[]", "false", "null", "[\(row)]"] {
            let duplicate = Data((header + row + "],\"profiles\":" + other + "}").utf8)
            XCTAssertThrowsError(try SubscriptionDecoder.decode(duplicate))
            XCTAssertThrowsError(try SubscriptionDecoder.decode(duplicate.base64EncodedData()))
        }
    }

    func testCompactIndexKeepsCanonicalBytesEscapesAndArchiveIdentity() throws {
        let rows: ResourceTable = [
            "ip": ["ru-country": ["192.0.2.0/24", "2001:db8::/32"]],
            "domain": ["empty": [], "other": ["", "regexp:^a\\.b\\s+$", "\"quoted\"", "a,b{}[]"]]
        ]
        let bytes = try encode(rows)
        let padded = Data([1, 2]) + bytes + Data([3])
        let index = try XCTUnwrap(GeoResourceIndex(padded.dropFirst(2).dropLast()))
        XCTAssertEqual(index.counts, rows.mapValues { $0.mapValues(\.count) })
        XCTAssertEqual(try JSONDecoder().decode(ResourceTable.self, from: index.json()), rows)
        let archive = try XCTUnwrap(ResourceArchive(rows))
        let indexed = ResourceArchive(index: index)
        XCTAssertEqual(archive, indexed)
        XCTAssertEqual(try archive.json(), try indexed.json())
    }

    func testBundledRulesAndMixedProfilesUseTheSameGeoCacheKey() throws {
        let env = ProcessInfo.processInfo.environment
        let routing = env["IOS_SMART_GEO"].map { URL(fileURLWithPath: $0) }
            ?? Bundle.main.url(forResource: "Routing", withExtension: "json")
        guard let routing else { throw XCTSkip("No bundled Routing.json in this test host") }
        let rules = try Data(contentsOf: routing)
        let mixed = env["IOS_MIXED_FIXTURE"].map { URL(fileURLWithPath: $0) }
            ?? Bundle(for: Self.self).url(forResource: "mixed", withExtension: "json")
        var input = Data(#"{"type":"idrug-full-profiles","version":1,"profiles":"#.utf8)
        input.append(try Data(contentsOf: XCTUnwrap(mixed)))
        input.append(contentsOf: #","resources":"#.utf8)
        input.append(rules)
        input.append(0x7d)
        let expected = try Server.parseBundle(input)
        let actual = try SubscriptionDecoder.decode(input)
        XCTAssertTrue(expected.servers == actual.servers)
        XCTAssertEqual(expected.rejected, actual.rejected)
        let prior = try XCTUnwrap(ResourceArchive(expected.resources))
        let current = try XCTUnwrap(actual.archive)
        XCTAssertEqual(SmartGeo.Inputs(archive: prior, api: nil).key, SmartGeo.Inputs(archive: current, api: nil).key)
        XCTAssertTrue(try prior.json() == current.json())
        let api = try SmartGeo.Asset(ipHash: "fixture", siteHash: "fixture", json: rules)
        let partial = try ResourceArchive(["domain": ["custom": ["domain:x.test"], "ru-proxy": ["old"]]])
        let merged = try SmartGeo.Inputs(archive: partial, api: api).resources()
        var reference = expected.resources
        reference["domain"]?["custom"] = ["domain:x.test"]
        XCTAssertTrue(try JSONDecoder().decode(ResourceTable.self, from: merged) == reference)
    }

    func testPartialResourceUpdatesReplaceWholeGroupsAndRetainCustomOnes() throws {
        let base: ResourceTable = ["ip": ["old": ["192.0.2.0/24"]], "domain": ["test": ["old"], "extra": ["X"]]]
        let overrides: ResourceTable = ["domain": ["test": [], "new": ["Y"]]]
        var index = try XCTUnwrap(GeoResourceIndex(encode(base)))
        index.overlay(try XCTUnwrap(GeoResourceIndex(encode(overrides))))
        let combined = try JSONDecoder().decode(ResourceTable.self, from: index.json())
        XCTAssertEqual(combined["ip"], base["ip"])
        XCTAssertEqual(combined["domain"], ["test": [], "extra": ["X"], "new": ["Y"]])
        for value in ["Y", "домен", "a\nb"] {
            let api = try SmartGeo.Asset(ipHash: "", siteHash: "",
                                         json: encode(["domain": ["test": [], "new": [value]]]))
            let inputs = SmartGeo.Inputs(archive: try ResourceArchive(base), api: api)
            let merged = try JSONDecoder().decode(ResourceTable.self, from: inputs.resources())
            XCTAssertEqual(merged["domain"]?["test"], [])
            XCTAssertEqual(merged["domain"]?["new"], [value])
            XCTAssertEqual(merged["domain"]?["extra"], ["X"])
            XCTAssertEqual(merged["ip"]?["old"], ["192.0.2.0/24"])
        }
    }

    func testInvalidOrUncommonTablesCannotBypassFoundation() throws {
        for text in [#"{"ip":{"a":[1]}}"#, #"{"ip":{"a":[true]}}"#, #"{"ip":{"a":[{}]}}"#,
                     #"{"ip":{"a":["\x"]}}"#, #"{"ip":{"a":["x",]}}"#, #"{"ip":{"a":[],"a":[]}}"#,
                     #"{"ip":{}}"#, #"{"ip":{"a":[]}}junk"#, #"{"ip":{"a":[]}"#,
                     #"{"ip":{"a":["\u0061"]}}"#, #"{"domain":{"a":["пример"]}}"#] {
            XCTAssertNil(GeoResourceIndex(Data(text.utf8)), text)
        }
        let row = String(decoding: try encode(xray(1)), as: UTF8.self)
        for text in [#"{"ip":{"a":["\u0061"]}}"#, #"{"domain":{"a":["пример"]}}"#,
                     #"{"ip":{"a":[1],"b":["x"]}}"#, #"{"ip": { "a" : [ "x" ] } }"#] {
            let input = "{\"type\":\"idrug-full-profiles\",\"version\":1,\"profiles\":[\(row)],\"resources\":\(text)}"
            try compare(Data(input.utf8))
        }
    }

    func testLargeIndexedRulesRespectAliasAndExpansionBudget() throws {
        var row = xray(1)
        let table = ["ip": ["ru-country": Array(repeating: "192.0.2.0/24", count: 75_001)]]
        func input(_ entries: [String]) throws -> Data {
            row["routing"] = ["rules": [["ip": entries]]]
            return try encode(["type": "idrug-full-profiles", "profiles": [row], "version": 1, "resources": table] as ObjectMap)
        }
        let valid = try SubscriptionDecoder.decode(input(["geoip:ru"]))
        XCTAssertEqual(valid.servers.count, 1)
        XCTAssertEqual(try valid.archive?.table()["ip"]?["ru-country"]?.count, 75_001)
        let excessive = try input(["geoip:ru", "geoip:ru-country"])
        reject(excessive, as: .unsupported)
    }

    func testDuplicateResourceSectionsAreRejected() throws {
        let row = String(decoding: try encode(xray(1)), as: UTF8.self)
        let header = #"{"type":"idrug-full-profiles","version":1,"res\u006furces":{},"resources":{},"profiles":["#
        let input = Data((header + row + "]}").utf8)
        XCTAssertThrowsError(try SubscriptionDecoder.decode(input))
        XCTAssertThrowsError(try SubscriptionDecoder.decode(input.base64EncodedData()))
    }
}

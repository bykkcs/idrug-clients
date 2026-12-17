import Foundation
import XCTest
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

final class ParserTests: XCTestCase {
    let sample = "vless://11111111-1111-4111-8111-111111111111@example.org:443?security=tls&type=tcp#Paris"

    func testGeoUpdate() throws {
        let rules: ObjectMap = ["domainSuffixes": (0..<1000).map { "s\($0).example.org" },
                                "domainKeywords": ["test"],
                                "ipv4Cidrs": (0..<100).map { "192.0.2.\($0)/32" },
                                "ipv6Cidrs": ["2001:db8::/32"]]
        let bytes = try JSONSerialization.data(withJSONObject: ["version": "unit", "proxyCurrent": rules])
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        XCTAssertThrowsError(try SmartGeo.decode(bytes, digest: nil))
        XCTAssertThrowsError(try SmartGeo.decode(bytes, digest: String(repeating: "0", count: 64)))
        let tables = try SmartGeo.decode(bytes, digest: digest)
        XCTAssertEqual(tables["ip"]?["ru-proxy"]?.count, 101)
        XCTAssertEqual(tables["domain"]?["ru-proxy"]?.count, 1001)
    }

    func testSmartTransfer509KiB() throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let source = Data(repeating: 0x37, count: 509 * 1024)
        let upload = try SmartTransfer.Upload(source)
        let prefs: [String: Any] = ["smartDigest": upload.digest, "smartKey": upload.key, "wire": false, "dns": "1.1.1.1"]
        let size = try PropertyListSerialization.data(fromPropertyList: prefs, format: .binary, options: 0).count
        print("Smart preference bytes: \(size)")
        XCTAssertLessThan(size, 512)
        XCTAssertThrowsError(try SmartTransfer.receive(upload.message(at: SmartTransfer.chunk), in: temp))
        for offset in stride(from: 0, to: upload.sealed.count, by: SmartTransfer.chunk) {
            let ack = try SmartTransfer.receive(upload.message(at: offset), in: temp)
            XCTAssertEqual(ack, offset + SmartTransfer.chunk >= upload.sealed.count ? upload.digest : Data([SmartTransfer.command]))
        }
        XCTAssertEqual(try SmartTransfer.read(key: upload.key, digest: upload.digest, in: temp), source)
        let other = try SmartTransfer.Upload(Data([1, 2, 3]))
        XCTAssertThrowsError(try SmartTransfer.read(key: other.key, digest: upload.digest, in: temp))
        var bad = other.message(at: 0)
        bad[41] ^= 1
        XCTAssertThrowsError(try SmartTransfer.receive(bad, in: temp))
        XCTAssertEqual(try SmartTransfer.read(key: upload.key, digest: upload.digest, in: temp), source)
        XCTAssertEqual(try SmartTransfer.read(key: other.key, digest: other.digest, in: temp, fallback: other.sealed), Data([1, 2, 3]))
        XCTAssertEqual(try SmartTransfer.read(key: other.key, digest: other.digest, in: temp), Data([1, 2, 3]))
    }

    func testLargeGeoReused() throws {
        var names = (0..<80000).map { "s\($0).example.org" }
        names += ["a.s0.example.org", "includeds0.example.org"]
        let rules: ObjectMap = ["domainSuffixes": names, "ipv4Cidrs": (0..<120).map { "192.0.2.\($0)/32" }]
        let bytes = try JSONSerialization.data(withJSONObject: ["version": "large", "proxyCurrent": rules])
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let table = try SmartGeo.decode(bytes, digest: digest)
        var doc: ObjectMap = ["routing": ["rules": [["domain": ["geosite:ru-proxy"]]]],
                              "dns": ["servers": [["domains": ["geosite:ru-proxy"]]]]]
        try Server.expand(&doc, resources: table)
        let rows = try XCTUnwrap(((doc["routing"] as? ObjectMap)?["rules"] as? [ObjectMap])?.first?["domain"] as? [String])
        XCTAssertEqual(rows.count, 80001)
        XCTAssertTrue(rows.contains("domain:includeds0.example.org"))
        XCTAssertFalse(rows.contains("domain:a.s0.example.org"))
        let dns = try XCTUnwrap(((doc["dns"] as? ObjectMap)?["servers"] as? [ObjectMap])?.first?["domains"] as? [String])
        XCTAssertEqual(rows, dns)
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
        XCTAssertEqual(obs["probeInterval"] as? String, "180s")
        XCTAssertEqual(obs["enableConcurrency"] as? Bool, false)
    }

    func testWire() throws {
        let key = Data(repeating: 1, count: 32).base64EncodedString()
        let ini = "[Interface]\nPrivateKey = \(key)\nAddress = 10.1.0.2/32\n[Peer]\nPublicKey = \(key)\nAllowedIPs = 0.0.0.0/1, 128.0.0.0/1\nEndpoint = 192.0.2.1:51820"
        for awg in [false, true] {
            let raw = awg ? ini.replacingOccurrences(of: "[Peer]", with: "Jc = 4\nJmin = 10\nJmax = 50\n[Peer]") : ini
            let server = try XCTUnwrap(Server.parse(Data(raw.utf8)).0.first)
            XCTAssertEqual(server.kind, awg ? "AmneziaWG" : "WireGuard")
            XCTAssertTrue(String(decoding: server.config, as: UTF8.self).contains("private_key=0101"))
        }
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
    func testDeviceSmartPipeline() throws {
        let env = ProcessInfo.processInfo.environment
        guard let directory = env["IOS_SMART_OUTPUT"], let geo = env["IOS_SMART_GEO"],
              let path = env["IOS_MIXED_FIXTURE"] else { throw XCTSkip("Device fixtures not provided") }
        let items = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path)))
        let tables = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: geo)))
        let envelope: ObjectMap = ["profiles": items, "type": "idrug-full-profiles", "version": 1, "resources": tables]
        let parsed = try Server.parseBundle(JSONSerialization.data(withJSONObject: envelope))
        let smart = parsed.servers.filter { $0.name.contains("🧠") }
        XCTAssertEqual(smart.count, 6)
        for (index, item) in smart.enumerated() {
            let data = try item.preparedConfig(dns: "1.1.1.1", resources: parsed.resources)
            let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? ObjectMap)
            if doc["observatory"] != nil || doc["burstObservatory"] != nil {
                XCTAssertNotNil(doc["stats"])
            }
            try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("smart-\(index).json"))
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

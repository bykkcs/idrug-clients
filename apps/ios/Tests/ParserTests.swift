import XCTest

final class ParserTests: XCTestCase {
    let sample = "vless://11111111-1111-4111-8111-111111111111@example.org:443?security=tls&type=tcp#Paris"
    func testImport() throws {
        for data in [Data(sample.utf8), Data(sample.utf8).base64EncodedData()] {
            let servers = try Server.parse(data).0
            XCTAssertEqual(servers.count, 1)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: servers[0].config) as? [String:Any])
            XCTAssertEqual((json["inbounds"] as? [[String:Any]])?.first?["protocol"] as? String, "tun")
            XCTAssertEqual((json["outbounds"] as? [[String:Any]])?.count, 1)
        }
    }
    func testReject() {
        for value in ["", "{}", "bad", #"{"outbounds":[{"protocol":"freedom"}]}"#] {
            XCTAssertThrowsError(try Server.parse(Data(value.utf8)))
        }
    }
}

final class CoreTests: XCTestCase {
    func testNativeRoundTripAndRestart() throws {
        let config = Data(#"{"inbounds":[{"protocol":"tun","settings":{"name":"packetFlow","mtu":1400}}],"outbounds":[{"protocol":"blackhole"}],"log":{"loglevel":"none"}}"#.utf8)
        let packet: [UInt8] = [69,0,0,28,0,0,0,0,64,1,242,204,198,18,0,1,192,0,2,1,8,0,247,253,0,1,0,1]
        for _ in 0..<2 {
            let code = config.withUnsafeBytes { DrugStart($0.baseAddress,Int32($0.count)) }
            XCTAssertEqual(code,0)
            guard code == 0 else { return }
            defer { DrugStop() }
            XCTAssertEqual(packet.withUnsafeBytes { DrugFeed($0.baseAddress,Int32($0.count)) },28)
            let read = expectation(description:"Xray userspace ICMP reply")
            DispatchQueue.global().async {
                var response = [UInt8](repeating:0,count:1500)
                let size = response.withUnsafeMutableBytes { DrugRead($0.baseAddress,Int32($0.count)) }
                XCTAssertEqual(size,28)
                XCTAssertEqual(Array(response[12..<20]), [192,0,2,1,198,18,0,1])
                XCTAssertEqual(response[20],0)
                read.fulfill()
            }
            wait(for:[read],timeout:4)
        }
    }

    func testTransports() throws {
        let base = "vless://11111111-1111-4111-8111-111111111111@example.org:443?"
        for link in ["trojan://test@example.org:443","socks5://example.org:1080","ss://YWVzLTI1Ni1nY206dGVzdA@example.org:443",
                     base+"security=reality&type=tcp&sni=example.org&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", base+"security=tls&type=ws",base+"security=tls&type=grpc&serviceName=test",
                     base+"security=tls&type=xhttp&path=%2F"] {
            XCTAssertEqual(try Server.parse(Data(link.utf8)).0.count,1)
        }
    }
}

final class ExtendedTests: XCTestCase {
    func testPaths() throws {
        let response = Data(#"{"redirect":"idrug://auth?jwt=app.token.value"}"#.utf8)
        XCTAssertEqual(SessionExchange.token(response),"app.token.value")
        XCTAssertEqual(SessionExchange.token(Data(#"{"jwt":"abc"}"#.utf8)),"abc")
        XCTAssertNil(SessionExchange.token(Data(#"{"redirect":"idrug://auth?jwt=a&jwt=b"}"#.utf8)))
        let proxy = #"{"remarks":"Smart","outbounds":[{"protocol":"vless","tag":"a","proxySettings":{"tag":"b"}},{"protocol":"trojan","tag":"b"}],"routing":{"balancers":[{"tag":"lab","selector":["a"]}],"rules":[{"type":"field","network":"tcp,udp","balancerTag":"lab"}]}}"#
        let server = try XCTUnwrap(Server.parse(Data(proxy.utf8)).0.first)
        let data = try server.routed(mode:3,domains:"",sniff:true)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with:data) as? ObjectMap)
        XCTAssertEqual((root["outbounds"] as? [ObjectMap])?.count,2)
        XCTAssertNotNil((root["routing"] as? ObjectMap)?["balancers"])
        XCTAssertThrowsError(try server.routed(mode:1,domains:"",sniff:true))
        let custom = try server.routed(mode:2,domains:"example.org",sniff:true)
        XCTAssertTrue(String(decoding:custom,as:UTF8.self).contains("domain:example.org"))
    }
    func testWire() throws {
        let key = Data(repeating:1,count:32).base64EncodedString()
        let ini = "[Interface]\nPrivateKey = \(key)\nAddress = 10.1.0.2/32\n[Peer]\nPublicKey = \(key)\nAllowedIPs = 0.0.0.0/0\nEndpoint = 192.0.2.1:51820"
        for awg in [false,true] {
            let raw = awg ? ini.replacingOccurrences(of:"[Peer]",with:"Jc = 4\nJmin = 10\nJmax = 50\n[Peer]") : ini
            let server = try XCTUnwrap(Server.parse(Data(raw.utf8)).0.first)
            XCTAssertEqual(server.kind,awg ? "AmneziaWG" : "WireGuard")
            XCTAssertTrue(String(decoding:server.config,as:UTF8.self).contains("private_key=0101"))
        }
    }
    func testFormats() throws {
        let raw = #"{"add":"example.org","port":"443","id":"11111111-1111-4111-8111-111111111111","net":"ws","tls":"tls","ps":"Sample"}"#
        let vm = "vmess://" + Data(raw.utf8).base64EncodedString()
        XCTAssertEqual(try Server.parse(Data(vm.utf8).base64EncodedData()).0.first?.kind,"VMESS · WS")
        let sb = #"{"outbounds":[{"type":"trojan","server":"example.org","server_port":443,"password":"test"}]}"#
        XCTAssertEqual(try Server.parse(Data(sb.utf8)).0.count,1)
        #if canImport(Yams)
        let yaml = "proxies:\n  - {name: sample, type: trojan, server: example.org, port: 443, password: test}"
        XCTAssertEqual(try Server.parse(Data(yaml.utf8)).0.count,1)
        #endif
    }
}

final class AndroidFixtures: XCTestCase {
    func testMixedDelivery() throws {
        let path = ProcessInfo.processInfo.environment["IOS_MIXED_FIXTURE"]
        let url = path.map { URL(fileURLWithPath:$0) } ?? Bundle(for:Self.self).url(forResource:"mixed",withExtension:"json")
        let bytes = try Data(contentsOf:XCTUnwrap(url))
        let items = try JSONSerialization.jsonObject(with:bytes)
        let resources = ["domain":["ru-proxy":["domain:example.org"],"ru-direct":["domain:example.net"],"private":["domain:localhost"]],"ip":["ru-proxy":["192.0.2.0/24"],"ru-direct":["198.51.100.0/24"],"private":["10.0.0.0/8"]]]
        let envelope: ObjectMap = ["profiles":items,"type":"idrug-full-profiles","version":1,"resources":resources]
        let (servers,bad) = try Server.parse(JSONSerialization.data(withJSONObject:envelope))
        XCTAssertEqual(bad,0)
        XCTAssertEqual(servers.count,12)
        XCTAssertTrue(servers.contains(where:{$0.wire}))
        for item in servers where !item.wire {
            let config = try item.routed(mode:3,domains:"",sniff:true)
            let json = String(decoding:config,as:UTF8.self)
            XCTAssertFalse(json.contains("geosite:"))
            XCTAssertFalse(json.contains("geoip:"))
        }
    }
}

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

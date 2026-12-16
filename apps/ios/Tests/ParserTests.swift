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

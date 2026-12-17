import XCTest

final class ContractsTests: XCTestCase {
    let flow = BrowserLogin(port:53022,state:"a1b2c3")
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
            let ticket = try XCTUnwrap(SupportPayload.ticket(obj))
            XCTAssertEqual(ticket.id,4)
            XCTAssertEqual(ticket.messages.map(\.id),[2,3])
        }
        XCTAssertNil(SupportPayload.ticket(["conversation":NSNull()]))
    }
}

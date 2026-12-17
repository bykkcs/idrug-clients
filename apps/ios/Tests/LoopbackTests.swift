import Foundation
import XCTest

final class LoopbackTests: XCTestCase {
    @MainActor func testReturnViaLoopback() async throws {
        let session = Loopback()
        defer { session.cancel() }
        var target: URL?
        var tokens: [String] = []
        session.onFinish = { value in tokens.append(value ?? "") }
        try session.start { loginURL in
            let redirect = URLComponents(url:loginURL,resolvingAgainstBaseURL:false)?.queryItems?.first?.value
            target = redirect.flatMap { URL(string:$0) }
        }
        for _ in 0..<100 where target == nil { try await Task.sleep(for:.milliseconds(50)) }
        let base = try XCTUnwrap(target)
        XCTAssertEqual(base.host,"127.0.0.1")
        let browser = URLSession(configuration:.ephemeral)
        defer { browser.invalidateAndCancel() }
        let invalid = try XCTUnwrap(URL(string:base.absoluteString + "&state=duplicate&jwt=test"))
        let (_,bad) = try await browser.data(from:invalid)
        XCTAssertEqual((bad as? HTTPURLResponse)?.statusCode,400)
        XCTAssertTrue(tokens.isEmpty)
        let valid = try XCTUnwrap(URL(string:base.absoluteString + "&jwt=unit.value.test&id=42"))
        let (body,ok) = try await browser.data(from:valid)
        XCTAssertEqual((ok as? HTTPURLResponse)?.statusCode,200)
        XCTAssertFalse(String(decoding:body,as:UTF8.self).contains("unit.value.test"))
        XCTAssertEqual(tokens,["unit.value.test"])
        session.open(valid)
        XCTAssertEqual(tokens.count,1)
    }
}

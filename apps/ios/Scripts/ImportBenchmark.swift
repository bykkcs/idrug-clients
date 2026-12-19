import Foundation
import Glibc

/// Run each mode as a fresh process. Refresh modes first install the same fixture.
@main
struct ImportBenchmark {
    static func fixture() -> Data {
        var input = Data(#"{"type":"idrug-full-profiles","version":1,"resources":{},"profiles":["#.utf8)
        let domains = (0..<800).map { "\"domain:site-\($0).example.org\"" }.joined(separator: ",")
        for index in 0..<128 {
            if index != 0 { input.append(44) }
            let json = """
            {"remarks":"Node \(index)","outbounds":[{"protocol":"vless","tag":"proxy","settings":{"vnext":[{"address":"s\(index).example.org","port":443}]}}],
             "routing":{"rules":[{"type":"field","outboundTag":"proxy","domain":[\(domains)]}]}}
            """
            input.append(contentsOf: json.utf8)
        }
        input.append(contentsOf: "]}".utf8)
        return input
    }

    private static func refresh(_ data: Data, reuse: Bool) throws -> Double {
        var accepted = AcceptedDownloads()
        let url = URL(string: "https://example.org/list")!
        let empty = LibraryState()
        let first = try ImportDestination(library: empty, url: url, official: true, partnerHWID: false,
                                          replacing: nil, expected: nil)
        let content = try accepted.decode(data, for: first, in: empty, usage: nil, notice: nil, title: nil)
        guard case .replacement(let library) = try content.merge(into: empty, destination: first)
        else { throw SubscriptionError.invalid }
        if reuse { accepted.record(content, for: first, published: library) }
        let next = try ImportDestination(library: library, url: url, official: true, partnerHWID: false,
                                         replacing: nil, expected: nil)
        let start = clock()
        let result = try accepted.decode(data, for: next, in: library, usage: Usage("upload=321"),
                                         notice: nil, title: nil)
        guard case .preferences(let updated) = try result.merge(into: library, destination: next)
        else { throw SubscriptionError.invalid }
        let cpu = Double(clock() - start) * 1000 / Double(CLOCKS_PER_SEC)
        precondition(updated.servers.count == 128 && updated.subscriptions.first?.usage == result.usage)
        return cpu
    }

    static func main() throws {
        let data = fixture()
        let mode = CommandLine.arguments[1]
        let cpu: Double
        if mode == "full-refresh" || mode == "reuse" {
            cpu = try refresh(data, reuse: mode == "reuse")
        } else {
            precondition(["whole", "bounded"].contains(mode))
            let start = clock()
            let profiles = try mode == "whole" ? SubscriptionDecoder.Result(Server.parseBundle(data)) : SubscriptionDecoder.decode(data)
            cpu = Double(clock() - start) * 1000 / Double(CLOCKS_PER_SEC)
            precondition(profiles.servers.count == 128 && profiles.rejected == 0)
        }
        let status = try String(contentsOfFile: "/proc/self/status", encoding: .utf8)
        let peak = status.split(separator: "\n").first { $0.hasPrefix("VmHWM:") }!
        print(mode, data.count, peak.split(whereSeparator: \.isWhitespace)[1], cpu)
    }
}

import Foundation
import Glibc

/// One local fixture, one operation per process. The output contains no rules or credentials.
@main
struct GeoBenchmark {
    private static func run(_ operation: String, data: Data) throws -> (Int, Double) {
        switch operation {
        case "import":
            var input = Data(#"{"type":"idrug-full-profiles","version":1,"resources":"#.utf8)
            input.append(data)
            input.append(contentsOf: #","profiles":[{"remarks":"Smart","outbounds":[{"protocol":"vless","tag":"proxy"}],"routing":{"rules":[{"type":"field","outboundTag":"proxy","domain":["geosite:ru-proxy"],"ip":["geoip:ru-country"]}]}}]}"#.utf8)
            let start = clock()
            let result = try SubscriptionDecoder.decode(input)
            guard result.servers.count == 1, result.rejected == 0,
                  let archive = result.archive else { throw SubscriptionError.invalid }
            return (archive.storedSize, elapsed(start))
        case "merge":
            let archive = try ResourceArchive(["domain": ["custom": ["domain:test.example"]]])
            let api = try SmartGeo.Asset(ipHash: "fixture", siteHash: "fixture", json: data)
            let inputs = SmartGeo.Inputs(archive: archive, api: api)
            let start = clock()
            let merged = try inputs.resources()
            return (merged.count, elapsed(start))
        default: throw SubscriptionError.unsupported
        }
    }

    private static func elapsed(_ start: clock_t) -> Double {
        Double(clock() - start) * 1000 / Double(CLOCKS_PER_SEC)
    }

    static func main() throws {
        let operation = CommandLine.arguments[1]
        let data = try Data(contentsOf: URL(fileURLWithPath: "Routing.json"))
        let (size, cpu) = try run(operation, data: data)
        precondition(size >= data.count / 2)
        let status = try String(contentsOfFile: "/proc/self/status", encoding: .utf8)
        let peak = status.split(separator: "\n").first { $0.hasPrefix("VmHWM:") }!
        print(operation, data.count, size, peak.split(whereSeparator: \.isWhitespace)[1], cpu)
    }
}

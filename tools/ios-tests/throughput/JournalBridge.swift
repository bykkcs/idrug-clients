// Linux integration test. Uses the real Swift decoder, checkpoint store,
// writer, C declarations and Go static library. No provider is started.
import Foundation
private let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
private let checkpoints = TunnelJournal(file: root.appendingPathComponent("checkpoint.log"))

@main struct Smoke {
    static func main() async throws {
        let directory = root.appendingPathComponent("history", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try checkpoints.append(.start, attempt: 9, memory: 100)
        directory.path.withCString { path in
            DrugOpenHistory(path, { @Sendable milliseconds in
                do {
                    try checkpoints.clear(throughMilliseconds: milliseconds)
                    return 1
                } catch { return 0 }
            })
        }
        let read: (Int32, UInt64) -> Data = { action, cursor in
            var page = Data(count: action == 7 ? 65_600 : 16)
            let n = page.withUnsafeMutableBytes { raw in
                DrugHistoryPage(action, cursor, raw.baseAddress, Int32(raw.count))
            }
            precondition(n > 0)
            return Data(page.prefix(Int(n)))
        }
        let writer = try DiagnosticExport()
        let count = 2200
        for i in 1...count {
            "ready".withCString { DrugHistoryStage($0, Int32(clamping: i), 12000000, 0) }
            if i.isMultiple(of: 100) { _ = read(7, 0) }
        }
        var cursor: UInt64 = 0
        var pages = 0
        repeat {
            guard let page = TunnelHistoryPage(read(7, cursor), before: cursor) else { fatalError("page") }
            cursor = page.next
            pages += 1
            try await writer.write(page.body)
        } while cursor != 0
        let url = try await writer.finish()
        let rows = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
        precondition(rows.count == count && pages >= 2)
        for (i,item) in rows.enumerated() {
            precondition(item.contains("stage=ready attempt=\(count - i) phys=12000000 code=0"))
        }
        DiagnosticExport.remove(url)
        precondition(!FileManager.default.fileExists(atPath: url.path))
        let through = UInt64(Date().timeIntervalSince1970 * 1000)
        precondition(read(8, through) == Data("ok".utf8))
        precondition(checkpoints.lines().isEmpty && !FileManager.default.fileExists(atPath: checkpoints.file.path))
        precondition(read(7, 0) == Data("0\n".utf8))
        print("Swift 6 -> C -> Go -> Swift, \(pages) pages, \(rows.count) rows. Export, removal and callback OK")
    }
}

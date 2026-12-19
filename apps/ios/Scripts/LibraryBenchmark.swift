import Foundation
import Crypto
import Glibc

// Synthetic config bytes only. No Keychain, VPN, network, or Apple compression.
@main
struct LibraryBenchmark {
    private final class ReadCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var reads = 0
        func record() { lock.withLock { reads += 1 } }
        var count: Int { lock.withLock { reads } }
    }

    // Run ./run-bench compact in build/PortableTests after benchmark-library.sh.
    // The second process measures cold RSS without retaining the import allocator's pages.
    static func main() throws {
        let mode = CommandLine.arguments[1]
        precondition(["legacy", "pages", "compact", "compact-cold"].contains(mode))
        let cold = mode == "compact-cold"
        let base: URL
        let key: SymmetricKey
        if cold {
            base = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
            let bytes = FileHandle.standardInput.readDataToEndOfFile()
            precondition(bytes.count == 32)
            key = SymmetricKey(data: bytes)
        } else {
            base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
            key = SymmetricKey(size: .bits256)
        }
        defer { if !cold { try? FileManager.default.removeItem(at: base) } }
        let rawKey = key.withUnsafeBytes { Data($0) }
        let reads = ReadCounter()
        var storage = LibraryStore {
            reads.record()
            return LibraryFiles(directory: base, key: SymmetricKey(data: rawKey))
        }
        let files = LibraryFiles(directory: base, key: key)
        func write(_ name: String, _ bytes: Data?) throws {
            let path = base.appendingPathComponent(name + ".enc")
            guard let bytes else { try? FileManager.default.removeItem(at: path); return }
            guard let encrypted = try AES.GCM.seal(bytes, using: key).combined else { throw SubscriptionError.invalid }
            try encrypted.write(to: path, options: .atomic)
        }
        let a = StoredSubscription(id: UUID(), official: true, source: URL(string:"https://example.org/a"))
        let b = StoredSubscription(id: UUID(), official: false, source: URL(string:"https://example.org/b"))
        var state = LibraryState()
        func commit(_ new: LibraryState) throws {
            if mode == "legacy" {
                try write("library", JSONEncoder().encode(new))
                state = new
            } else {
                let pending = try storage.prepare(new, replacing: state, in: files)
                try storage.publish(pending, write: write)
                state = pending.state
            }
        }
        func update(_ n: Int) throws {
            var next = state
            if n == 0 && mode == "compact" {
                for (group, size) in [2, 4, 8, 16].enumerated() {
                    let owner = StoredSubscription(id: UUID(), official: group == 0,
                        source: URL(string: "https://example.org/list-\(group)"))
                    let rows = (0..<192).map { i in
                        Server(id: "row-\(i)", name: "Row \(i)", kind: "VLESS",
                               config: Data(repeating: UInt8(i), count: size * 1024))
                    }
                    try next.install(rows, archive: nil, subscription: owner)
                }
            } else if n == 0 {
                let nodes = (0..<128).map { i in
                    Server(id: "node-\(i)", name: "Node \(i)", kind: "VLESS",
                           config: Data(repeating: UInt8(i), count: 32 * 1024))
                }
                try next.install(nodes, archive: nil, subscription: a)
            }
            let small = Server(id:"small-\(n)", name:"Example", kind:"VLESS", config: Data(repeating: UInt8(n), count:150))
            try next.install([small], archive:nil, subscription:b)
            next.generation = UUID()
            try commit(next)
        }
        func stat(_ name: String) throws -> Int {
            let status = try String(contentsOfFile: "/proc/self/status", encoding:.utf8)
            let field = status.split(separator:"\n").first { $0.hasPrefix(name + ":") }!
            return Int(field.split(whereSeparator:\.isWhitespace)[1])!
        }
        if cold {
            let start = clock()
            let loaded = try storage.load(read: { name in
                let path = base.appendingPathComponent(name + ".enc")
                guard FileManager.default.fileExists(atPath: path.path) else { return nil }
                let box = try AES.GCM.SealedBox(combined: Data(contentsOf: path))
                return try AES.GCM.open(box, using: key)
            }, open: { files })
            let loadCPU = Double(clock() - start) * 1000 / Double(CLOCKS_PER_SEC)
            let coldRSS = try stat("VmRSS")
            let retained = loaded.servers.reduce(0) { $0 + $1.retainedConfigSize }
            precondition(loaded.servers.count == 769)
            let sequential = clock()
            var window = 0
            for (i, row) in loaded.servers.prefix(768).enumerated() {
                let config = try row.config
                precondition(config.first == UInt8(i % 192) && config.count == 2048 << (i / 192))
                window = max(window, storage.readWindowBytes)
            }
            let scanCPU = Double(clock() - sequential) * 1000 / Double(CLOCKS_PER_SEC)
            print("compact-cold rssKiB=\(coldRSS) retainedBytes=\(retained) openCPUms=\(loadCPU) scanCPUms=\(scanCPU) reads=\(reads.count) maxWindowBytes=\(window)")
            return
        }
        try update(0)
        let before = try stat("VmRSS")
        let start = clock()
        for iteration in 1...5 { try update(iteration) }
        let cpu = Double(clock() - start) * 1000 / Double(CLOCKS_PER_SEC)
        let after = try stat("VmRSS")
        let high = try stat("VmHWM")
        if mode == "compact" {
            let total = state.servers.reduce(0) { $0 + $1.storedConfigSize }
            let retained = state.servers.reduce(0) { $0 + $1.retainedConfigSize }
            print("compact storedBytes=\(total) retainedBytes=\(retained) fiveUpdatesCPUms=\(cpu) reads=\(reads.count)")
            let pipe = Pipe()
            let child = Process()
            child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            child.arguments = ["compact-cold", base.path]
            child.standardInput = pipe
            try child.run()
            try pipe.fileHandleForWriting.write(contentsOf: rawKey)
            try pipe.fileHandleForWriting.close()
            child.waitUntilExit()
            precondition(child.terminationStatus == 0)
            return
        }
        let first = try state.servers[0].config
        precondition(first.count == 32768 && state.servers.last?.id.hasSuffix("small-5") == true)
        print(mode, before, after, high, cpu)
    }
}

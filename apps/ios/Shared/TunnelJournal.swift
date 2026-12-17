import Foundation

/// PacketTunnel is the only writer. Atomic replacement keeps the last completed
/// checkpoint readable even if iOS terminates the extension during startup.
struct TunnelJournal: Sendable {
    enum Stage: String {
        case start, invalidConfig, checksumFailed, readFailed
        case loaded, coreStart, coreFailed, coreReady, settingsStart, settingsFailed
        case ready, cancelled, outputStopped, stop
    }
    let file: URL
    private static let lock = NSLock()
    static let capacity = 60

    #if os(iOS)
    static var local: Self {
        Self(file: URL.applicationSupportDirectory.appendingPathComponent("tunnel-events-v1.log"))
    }
    #endif

    private func readLinesUnlocked() -> [String] {
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= 131_072, let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").suffix(Self.capacity).map(String.init)
    }

    func lines() -> [String] {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        return readLinesUnlocked()
    }

    func append(_ stage: Stage, attempt: Int, memory: UInt64, code: Int? = nil, note: String? = nil) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        var events = readLinesUnlocked()
        let timestamp = Date().formatted(.iso8601.time(includingFractionalSeconds: true))
        let detail = code.map { " code=\($0)" } ?? ""
        let extra: String
        if let rawNote = note {
            let clean = rawNote
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if clean.isEmpty {
                extra = ""
            } else if clean.count > 240 {
                extra = " · " + clean.prefix(237) + "..."
            } else {
                extra = " · " + clean
            }
        } else {
            extra = ""
        }
        events.append("\(timestamp) #\(attempt) \(stage.rawValue) \(memory / 1024) KiB\(detail)\(extra)")
        let data = Data(events.suffix(Self.capacity).joined(separator: "\n").utf8)
        #if os(iOS)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: file, options: .atomic)
        #endif
    }

    func clear() throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
    }
}

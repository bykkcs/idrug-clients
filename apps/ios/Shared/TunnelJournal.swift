import Foundation

/// PacketTunnel is the only writer. Atomic replacement keeps the last completed
/// checkpoint readable even if iOS terminates the extension during startup.
struct TunnelJournal: Sendable {
    enum Stage: String {
        case start, invalidConfig, checksumFailed, readFailed
        case loaded, coreStart, coreFailed, coreReady, settingsStart, settingsFailed
        case ready, memoryPressure, memoryEmergency, cancelled, outputStopped, stop
    }
    // Selecting only .time(...) omits the calendar day and zone. A new
    // session can reuse an attempt number after midnight or On Demand.
    static func timestamp(_ date: Date) -> String {
        Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(date)
    }

    let file: URL
    private static let lock = NSLock()
    static let capacity = 60
    static let byteLimit = 65_536

    #if os(iOS)
    static var local: Self {
        Self(file: URL.applicationSupportDirectory.appendingPathComponent("tunnel-events-v1.log"))
    }
    #endif

    private func readLinesUnlocked() -> [String] {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
              let size = (attrs[.size] as? NSNumber)?.intValue,
              size <= Self.byteLimit,
              let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        let cutoff = Self.timestamp(Date().addingTimeInterval(-86_400))
        return text.split(separator: "\n").suffix(Self.capacity).compactMap { line in
            guard line.utf8.count > 24, line.prefix(24).last == "Z", line.prefix(24) > cutoff[...] else { return nil }
            return String(line)
        }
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
        let timestamp = Self.timestamp(Date())
        let detail = code.map { " code=\($0)" } ?? ""
        let extra: String
        if let rawNote = note {
            let clean = rawNote
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if clean.isEmpty {
                extra = ""
            } else if clean.count > 240 || clean.utf8.count > 960 {
                var prefix = clean.prefix(237)
                while prefix.utf8.count > 957 { prefix = prefix.dropLast() }
                extra = " · " + prefix + "..."
            } else {
                extra = " · " + clean
            }
        } else {
            extra = ""
        }
        events.append("\(timestamp) #\(attempt) \(stage.rawValue) \(memory / 1024) KiB\(detail)\(extra)")
        // Bound total UTF-8 bytes as well as line count so multibyte notes never exceed read cap.
        var retained = events.suffix(Self.capacity)
        var totalBytes = retained.reduce(0) { $0 + $1.utf8.count + 1 } - 1
        while totalBytes > Self.byteLimit, let oldest = retained.first {
            totalBytes -= oldest.utf8.count + 1
            retained = retained.dropFirst()
        }
        try writeUnlocked(Data(retained.joined(separator: "\n").utf8))
    }

    private func writeUnlocked(_ data: Data) throws {
        #if os(iOS)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var target = file
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try target.setResourceValues(values)
        #else
        try data.write(to: file, options: .atomic)
        #endif
    }

    func clear(throughMilliseconds: UInt64? = nil) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        if let throughMilliseconds {
            // Compare integer milliseconds, independent of Date rounding.
            let retained = readLinesUnlocked().filter { line in
                guard let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true)
                    .parse(String(line.prefix(24))) else { return false }
                return (date.timeIntervalSince1970 * 1000).rounded() > Double(throughMilliseconds)
            }
            if !retained.isEmpty {
                try writeUnlocked(Data(retained.joined(separator: "\n").utf8))
                return
            }
        }
        try FileManager.default.removeItem(at: file)
    }
}

import Foundation
import CryptoKit

/// Immutable snapshots. Only PacketTunnel writes to its own sandbox.
struct SmartSnapshot: Sendable {
    enum Failure: Error { case invalid, corrupt }
    let directory: URL
    private static let limit = 32 << 20

    #if os(iOS)
    static var local: Self {
        Self(directory: URL.applicationSupportDirectory.appendingPathComponent("Smart-v1", isDirectory: true))
    }
    #endif

    static func identifier(_ bytes: Data) -> Data { Data(SHA256.hash(data: bytes)) }

    func resolve(_ digest: Data, incoming: Data?) throws -> Data {
        guard let incoming else { return try read(digest) }
        guard (1...Self.limit).contains(incoming.count) else { throw Failure.invalid }
        guard Self.identifier(incoming) == digest else { throw Failure.corrupt }
        let file = try location(digest)
        if let existingSize = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
           existingSize == incoming.count, matches(file, digest: digest) {
            return incoming
        }
        _ = try publish(incoming, expected: digest)
        return incoming
    }

    // Repair same-size damaged snapshots before a system On-Demand restart.
    // Hash in 64 KiB chunks so PacketTunnel never allocates a second launch buffer.
    private func matches(_ file: URL, digest: Data) -> Bool {
        do {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            var hash = SHA256()
            while true {
                #if canImport(ObjectiveC)
                let chunk: Data? = try autoreleasepool {
                    try handle.read(upToCount: 64 * 1024)
                }
                #else
                let chunk = try handle.read(upToCount: 64 * 1024)
                #endif
                guard let chunk, !chunk.isEmpty else { break }
                hash.update(data: chunk)
            }
            return Data(hash.finalize()) == digest
        } catch {
            return false
        }
    }

    private func location(_ digest: Data) throws -> URL {
        guard digest.count == SHA256.Digest.byteCount else { throw Failure.invalid }
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name + ".bin")
    }

    func publish(_ bytes: Data, expected: Data? = nil) throws -> Data {
        guard (1...Self.limit).contains(bytes.count) else { throw Failure.invalid }
        let digest = Self.identifier(bytes)
        if let expected, digest != expected { throw Failure.corrupt }
        let file = try location(digest)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        var folder = directory
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try? folder.setResourceValues(flags)
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        try bytes.write(to: file, options: options)
        return digest
    }

    func read(_ digest: Data) throws -> Data {
        let file = try location(digest)
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard (1...Self.limit).contains(size) else { throw Failure.invalid }
        let bytes = try Data(contentsOf: file, options: .mappedIfSafe)
        guard bytes.count == size, Data(SHA256.hash(data: bytes)) == digest else { throw Failure.corrupt }
        return bytes
    }

    func prune(keeping digest: Data?) throws {
        let keep = try digest.map { try location($0).lastPathComponent }
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return }
        for file in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            let name = file.lastPathComponent
            guard name != keep, name.count == 68, name.hasSuffix(".bin"),
                  name.prefix(64).allSatisfy({ $0.isHexDigit }) else { continue }
            try fm.removeItem(at: file)
        }
    }
}

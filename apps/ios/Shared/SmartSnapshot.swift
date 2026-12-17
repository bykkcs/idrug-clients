import Foundation
import CryptoKit

/// Immutable snapshots. Only the host publishes and prunes, after iOS confirms the new reference.
struct SmartSnapshot: Sendable {
    enum Failure: Error { case unavailable, invalid, corrupt }
    let directory: URL
    private static let limit = 32 << 20

    #if os(iOS)
    static func shared() throws -> Self {
        guard let root = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "group.pw.idrug.connections"
        ) else { throw Failure.unavailable }
        return Self(directory: root.appendingPathComponent("Smart-v1", isDirectory: true))
    }
    #endif

    private func location(_ digest: Data) throws -> URL {
        guard digest.count == SHA256.Digest.byteCount else { throw Failure.invalid }
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name + ".bin")
    }

    func publish(_ bytes: Data) throws -> Data {
        guard (1...Self.limit).contains(bytes.count) else { throw Failure.invalid }
        let digest = Data(SHA256.hash(data: bytes))
        let file = try location(digest)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        var folder = directory
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try folder.setResourceValues(flags)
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

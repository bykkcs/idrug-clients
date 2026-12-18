import Foundation
#if canImport(Compression)
import Compression
#endif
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
        // Validate the on-disk copy in bounded chunks while the launch payload is pinned.
        if let file = try? location(digest), let handle = try? FileHandle(forReadingFrom: file) {
            defer { try? handle.close() }
            do {
                var hash = SHA256()
                var size = 0
                while let chunk = try handle.read(upToCount: 65536), !chunk.isEmpty {
                    size += chunk.count
                    if size > incoming.count { break }
                    hash.update(data: chunk)
                }
                if size == incoming.count, Data(hash.finalize()) == digest { return incoming }
            } catch { /* Replace an unreadable snapshot with the verified input. */ }
        }
        try write(incoming, digest: digest)
        return incoming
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
        try write(bytes, digest: digest)
        return digest
    }

    private func write(_ bytes: Data, digest: Data) throws {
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


#if canImport(Compression)
extension SmartSnapshot {
    static func decodeProfile(_ input: Data, limit: Int) throws -> Data {
        guard !input.isEmpty, input.count <= Self.limit, limit > 0, limit <= Self.limit else {
            throw Failure.invalid
        }
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_LZFSE) != COMPRESSION_STATUS_ERROR else {
            throw Failure.invalid
        }
        defer { compression_stream_destroy(stream) }
        let chunk = UnsafeMutablePointer<UInt8>.allocate(capacity: 65536)
        defer { chunk.deallocate() }
        return try input.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Data in
            stream.pointee.src_ptr = bytes.bindMemory(to: UInt8.self).baseAddress!
            stream.pointee.src_size = bytes.count
            var result = Data()
            while true {
                let remaining = stream.pointee.src_size
                stream.pointee.dst_ptr = chunk
                stream.pointee.dst_size = 65536
                let status = compression_stream_process(stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = 65536 - stream.pointee.dst_size
                guard status != COMPRESSION_STATUS_ERROR, produced <= limit - result.count else {
                    throw Failure.invalid
                }
                result.append(chunk, count: produced)
                if status == COMPRESSION_STATUS_END {
                    guard stream.pointee.src_size == 0, !result.isEmpty else { throw Failure.invalid }
                    return result
                }
                guard produced > 0 || stream.pointee.src_size < remaining else { throw Failure.invalid }
            }
        }
    }
}
#endif

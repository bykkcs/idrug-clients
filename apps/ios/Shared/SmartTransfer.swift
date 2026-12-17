import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// Only a fresh per-profile key and a digest are stored in VPN preferences.
// The extension can be relaunched between any two messages.
enum SmartTransfer {
    enum Failure: Error { case invalid, incomplete }
    static let chunk = 32 * 1024
    static let limit = 16 * 1024 * 1024
    static let command: UInt8 = 0x53

    struct Upload: Sendable {
        let key: Data
        let sealed: Data
        let digest: Data

        init(_ compressed: Data) throws {
            guard !compressed.isEmpty, compressed.count <= limit - 28 else { throw Failure.invalid }
            let secret = SymmetricKey(size: .bits256)
            key = secret.withUnsafeBytes { Data($0) }
            guard let box = try AES.GCM.seal(compressed, using: secret).combined else { throw Failure.invalid }
            sealed = box
            digest = Data(SHA256.hash(data: box))
        }

        func message(at offset: Int) -> Data {
            var frame = Data([command])
            frame.append(digest)
            for value in [offset, sealed.count] {
                withUnsafeBytes(of: UInt32(value).bigEndian) { frame.append(contentsOf: $0) }
            }
            frame.append(sealed[offset..<min(offset + chunk, sealed.count)])
            return frame
        }
    }

    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VPNProfile", isDirectory: true)
    }

    static func receive(_ frame: Data, in folder: URL) throws -> Data {
        guard frame.count > 41, frame.count <= chunk + 41, frame.first == command else { throw Failure.invalid }
        let digest = Data(frame.dropFirst().prefix(32))
        let offset = frame.dropFirst(33).prefix(4).reduce(0) { $0 * 256 + Int($1) }
        let total = frame.dropFirst(37).prefix(4).reduce(0) { $0 * 256 + Int($1) }
        let body = frame.dropFirst(41)
        guard total <= limit, offset.isMultiple(of: chunk), offset < total,
              body.count == min(chunk, total - offset) else { throw Failure.invalid }
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let part = folder.appendingPathComponent("pending")
        let name = folder.appendingPathComponent("expected")
        if offset == 0 {
            try digest.write(to: name, options: .atomic)
            try body.write(to: part, options: .atomic)
        } else {
            guard try Data(contentsOf: name) == digest else { throw Failure.invalid }
            let file = try FileHandle(forWritingTo: part)
            defer { try? file.close() }
            guard try file.seekToEnd() == UInt64(offset) else { throw Failure.incomplete }
            try file.write(contentsOf: body)
        }
        if offset + body.count == total {
            let bytes = try Data(contentsOf: part, options: .mappedIfSafe)
            guard bytes.count == total, Data(SHA256.hash(data: bytes)) == digest else { throw Failure.invalid }
            try bytes.write(to: folder.appendingPathComponent("active"), options: .atomic)
            try? fm.removeItem(at: part)
            try? fm.removeItem(at: name)
            return digest
        }
        return Data([command])
    }

    static func read(key: Data, digest: Data, in folder: URL, fallback: Data? = nil) throws -> Data {
        guard key.count == 32, digest.count == 32 else { throw Failure.invalid }
        let url = folder.appendingPathComponent("active")
        let bytes = try fallback ?? Data(contentsOf: url, options: .mappedIfSafe)
        guard bytes.count <= limit, Data(SHA256.hash(data: bytes)) == digest else { throw Failure.invalid }
        let data = try AES.GCM.open(AES.GCM.SealedBox(combined: bytes), using: SymmetricKey(data: key))
        if fallback != nil {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try bytes.write(to: url, options: .atomic)
        }
        return data
    }
}

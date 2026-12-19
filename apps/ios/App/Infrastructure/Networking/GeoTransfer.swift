import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Only the two database bodies use a file. Their short SHA-256 sidecars
/// follow the same HTTPS/redirect policy but stay in the bounded memory path.
enum GeoAsset: String, Sendable {
    case ip = "geoip.dat"
    case site = "geosite.dat"

    func request(checksum: Bool) -> URLRequest {
        let base = URL(string: "https://idrug.pw/api/v1/routing/incy-direct/")!
        let url = base.appendingPathComponent(rawValue + (checksum ? ".sha256" : ""))
        var request = URLRequest(url: url, timeoutInterval: 25)
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        return request
    }
}

enum TransferOutput: Sendable {
    case memory(limit: Int)
    case geoChecksum
    case geoFile(GeoTransfer)

    var file: GeoTransfer? {
        if case .geoFile(let file) = self { return file }
        return nil
    }

    var limit: Int {
        switch self {
        case .memory(let limit): limit
        case .geoChecksum: 256
        case .geoFile: GeoTransfer.limit
        }
    }

    var allowsRedirects: Bool {
        if case .memory = self { return true }
        return false
    }
}

/// One writer per download. The URLSession delegate appends on its serial
/// queue; cancellation can discard the file concurrently from another task.
final class GeoTransfer: @unchecked Sendable {
    static let limit = 4 * 1024 * 1024
    enum Failure: Error { case tooLarge, invalid }

    private let lock = NSLock()
    private let file: URL
    private var handle: FileHandle?
    private var received = 0

    init(directory: URL = FileManager.default.temporaryDirectory) throws {
        let url = directory.appendingPathComponent("idrug-geo-\(UUID().uuidString).tmp")
        var options: Data.WritingOptions = [.withoutOverwriting]
        #if os(iOS)
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        try Data().write(to: url, options: options)
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            handle = try FileHandle(forWritingTo: url)
            file = url
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    deinit { discard() }

    func append(_ chunk: Data) throws {
        try lock.withLock {
            guard let handle else { throw Failure.invalid }
            do {
                guard chunk.count <= Self.limit - received else { throw Failure.tooLarge }
                try handle.write(contentsOf: chunk)
                received += chunk.count
            } catch {
                cleanUp()
                throw error
            }
        }
    }

    func finish() throws -> Data {
        try lock.withLock {
            guard let handle else { throw Failure.invalid }
            defer { cleanUp() }
            try handle.close()
            self.handle = nil
            guard received > 0, try file.resourceValues(forKeys: [.fileSizeKey]).fileSize == received else {
                throw Failure.invalid
            }
            // The mapping remains valid after unlink. Data may copy instead
            // on a filesystem where Foundation cannot safely map the file.
            let bytes = try Data(contentsOf: file, options: .mappedIfSafe)
            guard bytes.count == received else { throw Failure.invalid }
            return bytes
        }
    }

    func discard() {
        lock.withLock {
            guard handle != nil else { return }
            cleanUp()
        }
    }

    private func cleanUp() {
        try? handle?.close()
        handle = nil
        try? FileManager.default.removeItem(at: file)
    }
}

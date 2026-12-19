import CryptoKit
import Foundation

extension ApiClient {
    nonisolated private static func geoAsset(_ asset: GeoAsset, checksum: Bool = false) async throws -> Data {
        try Task.checkCancellation()
        let request = asset.request(checksum: checksum)
        let output: TransferOutput = checksum ? .geoChecksum : .geoFile(try GeoTransfer())
        defer { output.file?.discard() }
        let (data, response) = try await bounded(request, cookies: false, output: output)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, http.url == request.url else { throw ApiError.invalidResponse }
        guard http.statusCode == 200 else { throw ApiError.serverError(http.statusCode) }
        return try output.file?.finish() ?? data
    }

    nonisolated private static func geoHash(_ asset: GeoAsset) async throws -> String {
        let data = try await geoAsset(asset, checksum: true)
        guard let raw = String(data: data, encoding: .ascii),
              let hash = raw.split(whereSeparator: \.isWhitespace).first.map(String.init),
              hash.count == 64, hash.allSatisfy({ $0.isHexDigit }) else { throw SubscriptionError.invalid }
        return hash.lowercased()
    }

    nonisolated static func fetchGeo() async throws -> (count: Int, changed: Bool) {
        async let ipDigest = geoHash(.ip)
        async let siteDigest = geoHash(.site)
        let (ipHash, siteHash) = try await (ipDigest, siteDigest)
        let currentCount = try await ProfileWork.shared.perform { () throws -> Int? in
            try Task.checkCancellation()
            guard let old = SmartGeo.cached(), old.ipHash == ipHash, old.siteHash == siteHash else { return nil }
            return old.count
        }
        if let currentCount { return (currentCount, false) }
        try Task.checkCancellation()
        let downloads = try await downloadGeo()
        let count = try await ProfileWork.shared.saveGeo(consume downloads, ipHash: ipHash, siteHash: siteHash)
        return (count, true)
    }

    // End both child tasks before the index and binary plist are built.
    nonisolated private static func downloadGeo() async throws -> GeoDownloads {
        async let ipDownload = geoAsset(.ip)
        async let siteDownload = geoAsset(.site)
        return try await GeoDownloads(ip: ipDownload, site: siteDownload)
    }
}

private struct GeoDownloads: Sendable {
    let ip: Data
    let site: Data
}

private extension ProfileWork {
    // Keep conversion and cache replacement on the same actor without a suspension point.
    func saveGeo(_ files: consuming GeoDownloads, ipHash: String, siteHash: String) throws -> Int {
        // Only the native output needs to survive into indexing and serialization.
        let decoded = try autoreleasepool { [files = consume files] in
            try Task.checkCancellation()
            try SmartGeo.verify(files.ip, digest: ipHash)
            try SmartGeo.verify(files.site, digest: siteHash)
            try Task.checkCancellation()
            var size: Int32 = 0
            let pointer = files.ip.withUnsafeBytes { a in
                files.site.withUnsafeBytes { b in
                    DrugGeoTables(a.baseAddress, Int32(a.count), b.baseAddress, Int32(b.count), &size)
                }
            }
            guard let pointer, size > 0 else { throw SubscriptionError.invalid }
            return Data(bytesNoCopy: pointer, count: Int(size), deallocator: .free)
        }
        return try perform {
            try Task.checkCancellation()
            let snapshot = try autoreleasepool {
                try SmartGeo.Asset(ipHash: ipHash, siteHash: siteHash, json: decoded)
            }
            try Task.checkCancellation()
            try SmartGeo.save(snapshot)
            return snapshot.count
        }
    }
}

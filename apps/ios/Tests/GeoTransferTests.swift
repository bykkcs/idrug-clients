import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest

final class GeoTransferTests: XCTestCase {
    private func inDirectory(_ operation: (URL) throws -> Void) throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: directory) }
        try operation(directory)
        XCTAssertTrue(try files.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    func testBothChecksumsAndAssetsRequireDirectHTTPS() throws {
        for item in [GeoAsset.ip, .site] {
            for checksum in [false, true] {
                let request = item.request(checksum: checksum)
                let url = try XCTUnwrap(request.url)
                XCTAssertEqual(url.scheme, "https")
                XCTAssertEqual(url.host, "idrug.pw")
                XCTAssertEqual(url.lastPathComponent, item.rawValue + (checksum ? ".sha256" : ""))
                XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-cache")
            }
        }
        XCTAssertTrue(TransferOutput.memory(limit: 512).allowsRedirects)
        XCTAssertFalse(TransferOutput.geoChecksum.allowsRedirects)
        XCTAssertEqual(TransferOutput.geoChecksum.limit, 256)
        try inDirectory { directory in
            let file = TransferOutput.geoFile(try GeoTransfer(directory: directory))
            XCTAssertFalse(file.allowsRedirects)
            XCTAssertEqual(file.limit, 4 * 1024 * 1024)
            file.file?.discard()
        }
    }

    func testExactLimitAndReadAfterUnlink() throws {
        try inDirectory { directory in
            let file = try GeoTransfer(directory: directory)
            let path = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
            let attributes = try FileManager.default.attributesOfItem(atPath: path.path)
            XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
            #if os(iOS)
            let protection = (attributes[.protectionKey] as? FileProtectionType)?.rawValue
                ?? attributes[.protectionKey] as? String
            XCTAssertEqual(protection, FileProtectionType.completeUntilFirstUserAuthentication.rawValue)
            #endif
            for n in 0..<64 { try file.append(Data(repeating: UInt8(n), count: 65536)) }
            let bytes = try file.finish()
            XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
            XCTAssertEqual(bytes.count, 4 * 1024 * 1024)
            XCTAssertEqual(bytes.first, 0)
            XCTAssertEqual(bytes.last, 63)
            XCTAssertThrowsError(try file.finish())
        }
    }

    func testRejectsOversizeEvenAcrossChunks() throws {
        try inDirectory { directory in
            let file = try GeoTransfer(directory: directory)
            try file.append(Data(repeating: 3, count: GeoTransfer.limit - 1))
            XCTAssertThrowsError(try file.append(Data([1, 2]))) { error in
                XCTAssertEqual(error as? GeoTransfer.Failure, .tooLarge)
            }
            XCTAssertThrowsError(try file.finish())
        }
    }

    func testCancellationAndFailedReadCannotAffectOtherTransfer() throws {
        try inDirectory { directory in
            let cancelled = try GeoTransfer(directory: directory)
            let other = try GeoTransfer(directory: directory)
            try cancelled.append(Data([9]))
            try other.append(Data([1]))
            cancelled.discard()
            cancelled.discard()
            XCTAssertThrowsError(try cancelled.append(Data([2])))
            XCTAssertThrowsError(try cancelled.finish())
            try other.append(Data([2]))
            XCTAssertEqual(try other.finish(), Data([1, 2]))
            let empty = try GeoTransfer(directory: directory)
            XCTAssertThrowsError(try empty.finish())
        }
    }

    func testChangedDiskLengthFailsClosed() throws {
        try inDirectory { directory in
            let file = try GeoTransfer(directory: directory)
            try file.append(Data([1, 2]))
            let path = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
            try Data([1]).write(to: path)
            XCTAssertThrowsError(try file.finish())
        }
    }
}

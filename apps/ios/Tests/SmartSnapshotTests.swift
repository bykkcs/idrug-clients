import Foundation
import XCTest

final class SmartSnapshotTests: XCTestCase {
    func testCommitAndCorruption() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = SmartSnapshot(directory: folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        XCTAssertThrowsError(try store.publish(Data()))
        let first = Data(repeating: 3, count: 2 << 20)
        let a = try store.publish(first)
        let b = try store.publish(Data([1, 2]))
        XCTAssertEqual(a.count, 32)
        XCTAssertEqual(try store.read(a), first)
        XCTAssertThrowsError(try store.read(Data([1])))
        try store.prune(keeping: b)
        XCTAssertThrowsError(try store.read(a))
        XCTAssertEqual(try store.read(b), Data([1, 2]))
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
        try Data([2, 1]).write(to: file, options: .atomic)
        XCTAssertThrowsError(try store.read(b))
        try store.prune(keeping: nil)
        XCTAssertThrowsError(try store.read(b))
    }
}

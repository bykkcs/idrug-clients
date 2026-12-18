import Foundation
import XCTest

final class SmartSnapshotTests: XCTestCase {
    func testLaunchAndSystemRestart() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = SmartSnapshot(directory: folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let profile = Data(repeating: 47, count: 800_000)
        let id = SmartSnapshot.identifier(profile)
        XCTAssertThrowsError(try store.resolve(id, incoming: nil))
        XCTAssertEqual(try store.resolve(id, incoming: profile), profile)
        XCTAssertThrowsError(try store.resolve(id, incoming: Data([1])))
        XCTAssertEqual(try SmartSnapshot(directory: folder).resolve(id, incoming: nil), profile)
    }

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
        XCTAssertThrowsError(try store.resolve(b, incoming: Data([1])))
        XCTAssertEqual(try store.resolve(b, incoming: Data([1, 2])), Data([1, 2]))
        XCTAssertEqual(try store.resolve(b, incoming: nil), Data([1, 2]))
        try store.prune(keeping: nil)
        XCTAssertThrowsError(try store.read(b))
    }
}

final class TunnelJournalTests: XCTestCase {
    func testBoundedAndPersistent() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let journal = TunnelJournal(file: file)
        defer { try? journal.clear() }
        XCTAssertTrue(journal.lines().isEmpty)
        for id in 0...TunnelJournal.capacity {
            try journal.append(.coreStart, attempt: id, memory: 2048)
        }
        try journal.append(.coreFailed, attempt: 99, memory: 3072, code: -2)
        let reopened = TunnelJournal(file: file)
        let lines = reopened.lines()
        XCTAssertEqual(lines.count, TunnelJournal.capacity)
        XCTAssertTrue(lines.first?.contains("#2 coreStart 2 KiB") == true)
        XCTAssertTrue(lines.last?.contains("#99 coreFailed 3 KiB code=-2") == true)
        try reopened.append(.coreFailed, attempt: 100, memory: 4096, code: -2, note: "bad\nconfig")
        XCTAssertTrue(reopened.lines().last?.contains("#100 coreFailed 4 KiB code=-2 · bad config") == true)
        try reopened.clear()
        XCTAssertTrue(journal.lines().isEmpty)
    }

    func testMultibyteNotesRemainReadableUnderByteLimit() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let journal = TunnelJournal(file: file)
        defer { try? journal.clear() }
        let note = String(repeating: "ж", count: 600)
        for attempt in 1...TunnelJournal.capacity {
            try journal.append(.coreFailed, attempt: attempt, memory: 4096, code: -2, note: note)
        }
        let data = try Data(contentsOf: file)
        XCTAssertLessThanOrEqual(data.count, TunnelJournal.byteLimit)
        let lines = TunnelJournal(file: file).lines()
        XCTAssertFalse(lines.isEmpty)
        XCTAssertTrue(lines.last?.contains("#\(TunnelJournal.capacity) coreFailed") == true)
    }
}

extension SmartSnapshotTests {
    #if canImport(Compression) && os(iOS)
    func testBoundedDecode() throws {
        let input = Data(repeating: 47, count: 131073)
        let compressed = try (input as NSData).compressed(using: .lzfse) as Data
        XCTAssertEqual(try SmartSnapshot.decodeProfile(compressed, limit: input.count), input)
        XCTAssertThrowsError(try SmartSnapshot.decodeProfile(compressed, limit: input.count - 1))
        XCTAssertThrowsError(try SmartSnapshot.decodeProfile(Data([1, 2, 3]), limit: input.count))
    }
    #endif

    func testDeferredClearKeepsNewConnection() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let journal = TunnelJournal(file: file)
        try "2025-01-01T00:00:00.000Z #1 stop\n2025-01-03T00:00:00.000Z #2 start".write(to: file, atomically: true, encoding: .utf8)
        try journal.clear(through: Date.ISO8601FormatStyle().parse("2025-01-02T00:00:00Z"))
        XCTAssertEqual(journal.lines(), ["2025-01-03T00:00:00.000Z #2 start"])
        try journal.clear()
        try journal.clear()
        XCTAssertTrue(journal.lines().isEmpty)
    }
}

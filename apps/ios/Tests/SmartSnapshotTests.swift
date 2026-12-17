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
        XCTAssertEqual(try store.resolve(b, incoming: Data([1, 2])), Data([1, 2]))
        XCTAssertEqual(try store.read(b), Data([1, 2]))
        try store.prune(keeping: nil)
        XCTAssertThrowsError(try store.read(b))
        XCTAssertEqual(try store.resolve(b, incoming: Data([1, 2])), Data([1, 2]))
        XCTAssertEqual(try store.read(b), Data([1, 2]))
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

    func testMultibyteNotesStayReadableAndClearAcrossReopens() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let journal = TunnelJournal(file: file)
        defer { try? journal.clear() }
        let note = String(repeating: "🧭", count: 240)
        for id in 1...TunnelJournal.capacity {
            try journal.append(.coreFailed, attempt: id, memory: 1024, note: note)
            let data = try Data(contentsOf: file)
            XCTAssertLessThanOrEqual(data.count, 32 * 1024)
            XCTAssertNotNil(String(data: data, encoding: .utf8))
            let lines = TunnelJournal(file: file).lines()
            XCTAssertTrue(lines.last?.contains("#\(id) coreFailed") == true)
            if id > 1 {
                XCTAssertTrue(lines.dropLast().last?.contains("#\(id - 1) coreFailed") == true)
            }
        }
        let reopened = TunnelJournal(file: file)
        try reopened.clear()
        try reopened.clear()
        XCTAssertTrue(journal.lines().isEmpty)
        try journal.append(.start, attempt: 101, memory: 1024)
        XCTAssertEqual(reopened.lines().count, 1)
        XCTAssertTrue(reopened.lines().first?.contains("#101 start") == true)
    }
}

final class DiagnosticPrivacyTests: XCTestCase {
    func testRedactionBeforeExport() {
        for value in ["https://service.invalid/secret", "10.1.2.3:1234", "[2001:db8::1]",
                      "Bearer abc123", "token=abc123", "user@example.org", "PrivateKey=abc123"] {
            let line = DiagnosticPrivacy.clean("connection failed\n" + value)
            XCTAssertTrue(line.hasPrefix("connection failed "))
            XCTAssertTrue(line.contains("[redacted]"))
            XCTAssertFalse(line.contains("abc123"))
            XCTAssertFalse(line.contains("\n"))
            XCTAssertFalse(line.contains(value))
        }
    }

    func testBoundedDiagnosticsRetainCodes() {
        let line = DiagnosticPrivacy.clean("coreFailed code=-2 " + String(repeating: "🧭", count: 800))
        XCTAssertTrue(line.contains("code=-2"))
        XCTAssertLessThanOrEqual(line.utf8.count, 512)
    }
}

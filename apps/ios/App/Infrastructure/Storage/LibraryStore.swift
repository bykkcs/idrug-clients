import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Each immutable file has an opaque name authenticated alongside its contents.
/// Only the versioned Vault index publishes a new generation.
struct LibraryFiles {
    let directory: URL
    let key: SymmetricKey
    private let pathPrefix: String

    init(directory: URL, key: SymmetricKey) {
        self.directory = directory
        self.key = key
        // A refresh verifies every reused file. Normalize the parent once per
        // transaction instead of constructing a Foundation URL for every lstat.
        let path = directory.path
        pathPrefix = path.hasSuffix("/") ? path : path + "/"
    }

    private static func filename(_ id: UUID) -> String { "profiles-" + id.uuidString + ".enc" }

    private func url(_ id: UUID) -> URL { directory.appendingPathComponent(Self.filename(id)) }

    // A changed file cannot be reused on the strength of the in-memory rows.
    // This is a cheap invalidation check. GCM authenticates actual reads.
    struct Stamp: Equatable, Sendable {
        let length: off_t
        let modifiedSeconds: time_t
        let modifiedNanoseconds: Int
        let inode: ino_t
    }

    func stamp(_ id: UUID) throws -> Stamp {
        // Avoid materializing the full Foundation attributes dictionary per file.
        // lstat also prevents a symlink from masquerading as a profile page.
        var attributes = stat()
        guard lstat(pathPrefix + Self.filename(id), &attributes) == 0,
              attributes.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              attributes.st_size > 0 else { throw SubscriptionError.invalid }
        #if canImport(Darwin)
        let modified = attributes.st_mtimespec
        #else
        let modified = attributes.st_mtim
        #endif
        return Stamp(length: attributes.st_size, modifiedSeconds: modified.tv_sec,
                     modifiedNanoseconds: modified.tv_nsec, inode: attributes.st_ino)
    }

    func read<T: Decodable>(_ type: T.Type, id: UUID) throws -> T {
        let file = url(id)
        let ciphertext = try Data(contentsOf: file, options: .mappedIfSafe)
        let box = try AES.GCM.SealedBox(combined: ciphertext)
        let data = try AES.GCM.open(box, using: key, authenticating: Data(file.lastPathComponent.utf8))
        let decoder = PropertyListDecoder()
        decoder.userInfo[.packedProfile] = true
        return try decoder.decode(type, from: data)
    }

    // The full page is authenticated and decoded on load. Later payload reads
    // authenticate it again, but need no names, UUIDs, endpoints or UI flags.
    // StoredConfiguration also checks the length and digest of the actual slice.
    private struct PayloadRow: Decodable {
        struct Payload: Decodable { let bytes: Data }
        let config: Payload
    }

    func readProfile(_ id: UUID) throws -> Data {
        let rows = try read([PayloadRow].self, id: id)
        guard let first = rows.first, rows.count <= UInt32.bitWidth else { throw SubscriptionError.invalid }
        if rows.count == 1 { return first.config.bytes }
        var packed = Data(capacity: rows.reduce(0) { $0 + $1.config.bytes.count })
        for row in rows { packed.append(row.config.bytes) }
        return packed
    }

    func write<T: Encodable>(_ value: T, id: UUID) throws {
        let file = url(id)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        encoder.userInfo[.packedProfile] = true
        let data = try encoder.encode(value)
        guard let ciphertext = try AES.GCM.seal(data, using: key,
                authenticating: Data(file.lastPathComponent.utf8)).combined else { throw SubscriptionError.invalid }
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        try ciphertext.write(to: file, options: options)
    }

    static func discard(_ ids: Set<UUID>, in directory: URL) {
        for id in ids { try? FileManager.default.removeItem(at: directory.appendingPathComponent(filename(id))) }
    }

    /// Only after a successful cold read. A crash may leave unpublished pages
    /// or pages from the last generation. Never touch other Vault documents.
    func prune(keeping ids: Set<UUID>) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names where name.hasPrefix("profiles-") && name.hasSuffix(".enc") {
            guard let id = UUID(uuidString: String(name.dropFirst(9).dropLast(4))),
                  name == Self.filename(id), !ids.contains(id) else { continue }
            try? FileManager.default.removeItem(at: url(id))
        }
    }
}

/// One window per generation. Latency probes can visit rows out of order.
/// Keep the current immutable page until all its rows have been consumed.
private final class ProfilePageReader: @unchecked Sendable {
    private struct Window {
        let file: UUID
        let bytes: Data
        var unread: UInt32
    }

    private let lock = NSLock()
    // Serialize only payload delivery. A memory warning can clear the window
    // without waiting for Keychain, decryption or disk I/O.
    private let access = NSLock()
    private let read: @Sendable (UUID) throws -> Data
    private var window: Window?
    private var epoch: UInt64 = 0

    init(read: @escaping @Sendable (UUID) throws -> Data) {
        self.read = read
    }

    var retainedSize: Int { lock.withLock { window?.bytes.count ?? 0 } }

    func clear() {
        lock.withLock {
            epoch &+= 1
            window = nil
        }
    }

    func bind(_ rows: inout [Server], range: Range<Int>, file: UUID, remaining: inout Int) {
        let payloadSize = rows[range].reduce(0) { $0 + $1.storedConfigSize }
        // Never reopen an evicted page just to fill a newly available slot.
        // Even when a previous generation released these rows, rebind all
        // their readers to the current file and window before publication.
        if payloadSize <= remaining && rows[range].allSatisfy({
            $0.storedConfigSize < Server.externalThreshold && $0.retainedConfigSize == $0.storedConfigSize
        }) {
            remaining -= payloadSize
            return
        }
        if range.count == 1 {
            rows[range.lowerBound].releaseConfig { [read] in try read(file) }
            return
        }

        let all = UInt32.max >> (UInt32.bitWidth - range.count)
        var offset = 0
        for index in range {
            let size = rows[index].storedConfigSize
            let slice = offset..<(offset + size)
            offset += size
            let bit = UInt32(1) << (index - range.lowerBound)
            rows[index].releaseConfig { [self] in
                let bytes = try page(file, consumed: bit, all: all)
                guard bytes.count == payloadSize else { throw SubscriptionError.invalid }
                return bytes.subdata(in: slice)
            }
        }
    }

    private func page(_ file: UUID, consumed bit: UInt32, all: UInt32) throws -> Data {
        try access.withLock {
            let (cached, revision) = lock.withLock { () -> (Data?, UInt64) in
                guard var current = window, current.file == file else {
                    window = nil
                    return (nil, epoch)
                }
                current.unread &= ~bit
                window = current.unread == 0 ? nil : current
                return (current.bytes, epoch)
            }
            if let cached { return cached }
            let bytes = try read(file)
            lock.withLock {
                if epoch == revision { window = Window(file: file, bytes: bytes, unread: all & ~bit) }
            }
            return bytes
        }
    }
}

struct LibraryStore: Sendable {
    // Across all subscriptions, excluding metadata and the single read window.
    static let residentConfigLimit = 256 * 1024
    static let pageByteLimit = 128 * 1024

    private struct Page: Codable, Sendable {
        let file: UUID
        let count: Int
    }

    private struct Layout: Codable, Sendable {
        var pages = [Page]()
        var subscriptions = [UUID: UUID]()
        var manual = [UUID: UUID]()

        var files: Set<UUID> {
            Set(pages.map(\.file)).union(subscriptions.values).union(manual.values)
        }
    }

    private struct Index: Codable {
        let version: Int
        var metadata: LibraryState
        let favorites: [Int]
        let layout: Layout
    }

    private var layout = Layout()
    private var stamps = [UUID: LibraryFiles.Stamp]()
    private var revision = UUID()
    private var generation: UUID?
    private enum Format: Sendable { case legacy, needsMarker, indexed }
    private var format = Format.legacy
    private let openFiles: @Sendable () throws -> LibraryFiles
    private let reader: ProfilePageReader
    var readWindowBytes: Int { reader.retainedSize }
    func dropReadWindow() { reader.clear() }
    var choicesKey: String { format == .legacy ? "library-choices" : "library-v2-choices" }

    init(openFiles: @escaping @Sendable () throws -> LibraryFiles) {
        self.openFiles = openFiles
        reader = ProfilePageReader { file in try openFiles().readProfile(file) }
    }

    private func bind(_ archive: ResourceArchive, file: UUID) -> ResourceArchive {
        var result = archive
        result.release { [openFiles] in try openFiles().read(ResourceArchive.self, id: file) }
        return result
    }

    private func validateReferences(_ state: LibraryState) throws {
        let owners = Set(state.subscriptions.map(\.id))
        guard owners.count == state.subscriptions.count,
              state.subscriptions.filter(\.official).count <= 1,
              state.servers.allSatisfy({ row in
                  (row.subscriptionID.map(owners.contains) ?? true) &&
                  (row.manualArchiveID.map { state.manualArchives[$0] != nil } ?? true)
              }) else { throw SubscriptionError.invalid }
    }

    // Keep temporary Foundation objects from accumulating across a large import.
    private static func scoped<T>(_ body: () throws -> T) rethrows -> T {
        #if canImport(ObjectiveC)
        return try autoreleasepool(invoking: body)
        #else
        return try body()
        #endif
    }

    mutating func load(read: (String) throws -> Data?, open: () throws -> LibraryFiles) throws -> LibraryState {
        guard let root = try read("library-v2") else {
            // A missing published index is not permission to reinitialize.
            guard try read("library-v2-ready") == nil else { throw SubscriptionError.invalid }
            // Legacy JSON stays untouched until the next successful content edit.
            let state = try LibraryState.load(read: read)
            try validateReferences(state)
            layout = Layout()
            stamps = [:]
            revision = UUID()
            generation = state.generation
            format = .legacy
            return state
        }
        let index = try PropertyListDecoder().decode(Index.self, from: root)
        let map = index.layout
        let ids = map.files
        var state = index.metadata
        let owners = Set(state.subscriptions.map(\.id))
        guard index.version == 1, state.servers.isEmpty, state.manualArchives.isEmpty,
              state.subscriptions.allSatisfy({ $0.resourceArchive == nil }),
              owners.isSuperset(of: map.subscriptions.keys),
              ids.count == map.pages.count + map.subscriptions.count + map.manual.count else {
            throw SubscriptionError.invalid
        }
        let files = try open()
        var verified = Dictionary<UUID, LibraryFiles.Stamp>(minimumCapacity: ids.count)
        for id in ids { verified[id] = try files.stamp(id) }
        var remaining = Self.residentConfigLimit
        for page in map.pages {
            try Task.checkCancellation()
            var rows = try Self.scoped { try files.read([Server].self, id: page.file) }
            // Existing v2 compact pages can hold up to 32 rows and 512 KiB.
            guard (1...UInt32.bitWidth).contains(page.count), rows.count == page.count,
                  rows.count == 1 || rows.reduce(0, { $0 + $1.storedConfigSize }) <= 512 * 1024
            else { throw SubscriptionError.invalid }
            reader.bind(&rows, range: rows.indices, file: page.file, remaining: &remaining)
            state.servers.append(contentsOf: rows)
        }
        let favorites = Set(index.favorites)
        guard favorites.isSubset(of: state.servers.indices),
              state.servers.isEmpty == (state.generation == nil) else { throw SubscriptionError.invalid }
        for i in state.servers.indices { state.servers[i].favorite = favorites.contains(i) }
        for i in state.subscriptions.indices {
            if let file = map.subscriptions[state.subscriptions[i].id] {
                state.subscriptions[i].resourceArchive = try Self.scoped { try bind(files.read(ResourceArchive.self, id: file), file: file) }
            }
        }
        for (id, file) in map.manual {
            state.manualArchives[id] = try Self.scoped { try bind(files.read(ResourceArchive.self, id: file), file: file) }
        }
        try validateReferences(state)
        try state.restoreChoices { _ in try read("library-v2-choices") }
        let marker = try read("library-v2-ready")
        layout = map
        stamps = verified
        revision = UUID()
        generation = state.generation
        format = marker == nil ? .needsMarker : .indexed
        files.prune(keeping: ids)
        return state
    }

    /// Staging may run off the main actor while other requests compete to
    /// replace the current generation. Only newly created files belong to it.
    private struct Staging {
        let files: LibraryFiles
        let previous: [UUID: LibraryFiles.Stamp]
        private(set) var created = Set<UUID>()
        private(set) var verified = [UUID: LibraryFiles.Stamp]()

        mutating func reuse(_ id: UUID) -> Bool {
            guard let stamp = previous[id], (try? files.stamp(id)) == stamp else { return false }
            verified[id] = stamp
            return true
        }

        mutating func store<T: Encodable>(_ value: T) throws -> UUID {
            let id = UUID()
            try LibraryStore.scoped { try files.write(value, id: id) }
            created.insert(id)
            verified[id] = try files.stamp(id)
            return id
        }
    }

    /// A pending value can be copied across executors. Exactly one of publish
    /// and abandon takes ownership, so a late cancellation cannot delete pages
    /// referenced by an index that has already been published.
    fileprivate final class Claim: @unchecked Sendable {
        private let lock = NSLock()
        private var open = true

        func take() -> Bool {
            lock.withLock {
                defer { open = false }
                return open
            }
        }
    }

    struct Pending: Sendable {
        let state: LibraryState
        fileprivate let next: LibraryStore
        fileprivate let root: Data
        fileprivate let created: Set<UUID>
        fileprivate let base: UUID
        fileprivate let directory: URL
        fileprivate let claim = Claim()

        func abandon() {
            if claim.take() { LibraryFiles.discard(created, in: directory) }
        }
    }

    /// Group adjacent external configs, keeping random access bounded. A single
    /// oversize config still lives by itself. Never cross an owner boundary.
    private static func endOfPage(in rows: [Server], from start: Int) -> Int {
        let first = rows[start]
        let external = first.storedConfigSize >= Server.externalThreshold
        let rowLimit = external ? 4 : UInt32.bitWidth
        var end = start + 1
        var size = first.storedConfigSize
        while end < rows.count, end - start < rowLimit, rows[end].subscriptionID == first.subscriptionID {
            let bytes = rows[end].storedConfigSize
            guard (bytes >= Server.externalThreshold) == external, size + bytes <= pageByteLimit else { break }
            size += bytes
            end += 1
        }
        return end
    }

    private func stageRows(_ state: inout LibraryState, old: LibraryState, reader: ProfilePageReader, staging: inout Staging) throws -> [Page] {
        var existing = [String: (Page, Range<Int>)]()
        var offset = 0
        for page in layout.pages {
            let range = offset..<(offset + page.count)
            guard range.upperBound <= old.servers.count else { throw SubscriptionEditError.stale }
            existing[old.servers[offset].id] = (page, range)
            offset = range.upperBound
        }
        var pages = [Page]()
        var remaining = Self.residentConfigLimit
        var start = 0
        while start < state.servers.count {
            try Task.checkCancellation()
            let page: Page
            // Preserve a previously committed page shape, including legacy
            // one-row pages, when only another subscription has changed.
            if let (prior, range) = existing.removeValue(forKey: state.servers[start].id),
               start + prior.count <= state.servers.count,
               state.servers[start..<(start + prior.count)].elementsEqual(old.servers[range]),
               staging.reuse(prior.file) {
                page = prior
            } else {
                let end = Self.endOfPage(in: state.servers, from: start)
                page = Page(file: try staging.store(Array(state.servers[start..<end])), count: end - start)
            }
            pages.append(page)
            let end = start + page.count
            reader.bind(&state.servers, range: start..<end, file: page.file, remaining: &remaining)
            start = end
        }
        return pages
    }

    private func stageIndex(_ state: inout LibraryState, pages: [Page], old: LibraryState, staging: inout Staging) throws -> Index {
        var metadata = state
        metadata.servers = []
        metadata.manualArchives = [:]
        var next = Layout(pages: pages)
        let previous = Dictionary(old.subscriptions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for i in metadata.subscriptions.indices {
            let item = metadata.subscriptions[i]
            guard let archive = item.resourceArchive else { continue }
            if let file = layout.subscriptions[item.id], previous[item.id]?.resourceArchive == archive,
               staging.reuse(file) {
                next.subscriptions[item.id] = file
            } else {
                next.subscriptions[item.id] = try staging.store(archive)
            }
            guard let file = next.subscriptions[item.id] else { throw SubscriptionError.invalid }
            state.subscriptions[i].resourceArchive = bind(archive, file: file)
            metadata.subscriptions[i].resourceArchive = nil
        }
        for (id, archive) in state.manualArchives {
            if let file = layout.manual[id], old.manualArchives[id] == archive, staging.reuse(file) {
                next.manual[id] = file
            } else {
                next.manual[id] = try staging.store(archive)
            }
            guard let file = next.manual[id] else { throw SubscriptionError.invalid }
            state.manualArchives[id] = bind(archive, file: file)
        }
        let favorites = state.servers.indices.filter { state.servers[$0].favorite }
        return Index(version: 1, metadata: metadata, favorites: favorites, layout: next)
    }

    func prepare(_ state: LibraryState, replacing old: LibraryState, in files: LibraryFiles) throws -> Pending {
        guard generation == old.generation, state.servers.isEmpty == (state.generation == nil) else {
            throw SubscriptionEditError.stale
        }
        try validateReferences(state)
        try Task.checkCancellation()
        var staging = Staging(files: files, previous: stamps)
        do {
            var saved = state
            var published = LibraryStore(openFiles: openFiles)
            let pages = try stageRows(&saved, old: old, reader: published.reader, staging: &staging)
            let index = try stageIndex(&saved, pages: pages, old: old, staging: &staging)
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            let root = try encoder.encode(index)
            published.layout = index.layout
            published.stamps = staging.verified
            published.generation = state.generation
            published.format = .indexed
            return Pending(state: saved, next: published,
                           root: root, created: staging.created, base: revision, directory: files.directory)
        } catch {
            LibraryFiles.discard(staging.created, in: files.directory)
            throw error
        }
    }

    mutating func publish(_ pending: Pending, write: (String, Data?) throws -> Void) throws {
        guard pending.claim.take() else { throw SubscriptionEditError.stale }
        do {
            guard pending.base == revision else { throw SubscriptionEditError.stale }
            try write("library-v2", pending.root)
        } catch {
            LibraryFiles.discard(pending.created, in: pending.directory)
            throw error
        }
        var published = pending.next
        if format != .indexed {
            // The new index is committed. Never remove the legacy fallback
            // before its replacement has a durable missing-index guard.
            do {
                try write("library-v2-ready", Data([2]))
                try? write("library", nil)
                try? write("library-choices", nil)
            } catch {
                published.format = .needsMarker
            }
        }
        if format != .legacy, generation != nil { try? write(choicesKey, nil) }
        let retired = layout.files.subtracting(published.layout.files)
        self = published
        LibraryFiles.discard(retired, in: pending.directory)
    }
}

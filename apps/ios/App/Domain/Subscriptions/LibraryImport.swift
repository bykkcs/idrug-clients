import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// A download is tied to a library generation and the exact source the
/// user approved. Re-resolve the display name after an in-flight rename.
struct ImportDestination: Sendable {
    let generation: UUID?
    private(set) var item: StoredSubscription?

    init(library: LibraryState, url: URL?, official: Bool, partnerHWID: Bool,
         replacing id: UUID?, expected: UUID?) throws {
        generation = library.generation
        guard let url else {
            guard id == nil, !official else { throw SubscriptionEditError.invalid }
            return
        }
        let previous: StoredSubscription?
        if official {
            previous = library.accountSubscription
            // A refresh refers to a specific existing list, even for legacy
            // libraries with no generation. A fresh login may create one.
            if (id != nil || expected != nil) && expected != generation { throw SubscriptionEditError.stale }
            if let id, previous?.id != id || previous?.source != url {
                throw SubscriptionEditError.stale
            }
        } else if let id {
            previous = try library.custom(id, generation: expected)
        } else {
            previous = library.subscriptions.first { $0.isCustom && $0.source == url }
        }
        guard !library.subscriptions.contains(where: { $0.id != previous?.id && $0.source == url }) else {
            throw SubscriptionEditError.duplicate
        }
        var target = previous ?? StoredSubscription(id: UUID(), official: official, source: url)
        target.source = url
        target.partnerHWID = partnerHWID
        // References to the previous archive must not outlive the download.
        target.resourceArchive = nil
        item = target
    }

    func resolve(in library: LibraryState, content: SubscriptionContent) throws -> StoredSubscription? {
        guard generation == library.generation else { throw SubscriptionEditError.stale }
        guard var item else { return nil }
        if let latest = library.subscriptions.first(where: { $0.id == item.id }) { item.name = latest.name }
        item.usage = content.usage
        item.subscriptionNotice = content.notice
        item.providerTitle = content.title
        return item
    }
}

struct SubscriptionContent: Sendable {
    let profiles: [Server]
    let rejected: Int
    let archive: ResourceArchive?
    let usage: Usage?
    let notice: String?
    let title: String?
    fileprivate(set) var bodyDigest: Data? = nil

    enum Change: Sendable {
        case unchanged
        case preferences(LibraryState)
        case replacement(LibraryState)
    }

    func merge(into library: LibraryState, destination: ImportDestination) throws -> Change {
        try Task.checkCancellation()
        let item = try destination.resolve(in: library, content: self)
        var next = library
        try next.install(profiles, archive: archive, subscription: item)
        let bytes = next.payloadBytes
        guard bytes <= 48 * 1024 * 1024 || bytes <= library.payloadBytes else { throw SubscriptionError.tooLarge }
        if let id = item?.id, next.onlyUsageChanged(from: library, id: id),
           let index = library.subscriptions.firstIndex(where: { $0.id == id }) {
            // Equal rule archives can have different storage. Keep the existing
            // page readers instead of pinning the downloaded payload in memory.
            var overlay = library
            overlay.subscriptions[index].usage = usage
            return .preferences(overlay)
        }
        guard next != library else { return .unchanged }
        next.generation = UUID()
        return .replacement(next)
    }
}

/// Successful HTTP responses only. Receipts never leave this process or
/// retain URLs, credentials, response bodies, or copies of the profile list.
struct AcceptedDownloads: Sendable {
    private struct Receipt: Sendable {
        let digest: Data
        let count: Int
    }

    private var generation: UUID?
    private var receipts = [UUID: Receipt]()

    mutating func record(_ content: SubscriptionContent, for destination: ImportDestination,
                         published library: LibraryState) {
        guard let item = destination.item, let digest = content.bodyDigest,
              content.rejected == 0, library.generation != nil else { return }
        if generation != library.generation {
            receipts.removeAll()
            generation = library.generation
        }
        receipts[item.id] = Receipt(digest: digest, count: content.profiles.count)
    }

    /// Call after normal response, HWID and subscription status validation.
    /// Fresh headers always go through the normal owner and transaction checks.
    func decode(_ data: Data, for destination: ImportDestination, in library: LibraryState,
                usage: Usage?, notice: String?, title: String?) throws -> SubscriptionContent {
        try Task.checkCancellation()
        guard destination.generation == library.generation else { throw SubscriptionEditError.stale }
        guard data.count <= SubscriptionParser.maxImportBytes else { throw SubscriptionError.tooLarge }
        let digest = destination.item == nil ? nil : Data(SHA256.hash(data: data))
        if let item = destination.item, let generation, generation == library.generation,
           let previous = receipts[item.id], previous.digest == digest,
           let saved = library.subscriptions.first(where: { $0.id == item.id }),
           saved.source == item.source, saved.official == item.official, saved.partnerHWID == item.partnerHWID {
            let rows = library.servers.filter { $0.subscriptionID == item.id }
            if !rows.isEmpty, rows.count == previous.count {
                try Task.checkCancellation()
                return SubscriptionContent(profiles: rows, rejected: 0, archive: saved.resourceArchive,
                                           usage: usage, notice: notice, title: title, bodyDigest: digest)
            }
        }
        let parsed = try SubscriptionDecoder.decode(data)
        try Task.checkCancellation()
        return SubscriptionContent(profiles: parsed.servers, rejected: parsed.rejected,
                                   archive: parsed.archive, usage: usage, notice: notice, title: title,
                                   bodyDigest: digest)
    }
}

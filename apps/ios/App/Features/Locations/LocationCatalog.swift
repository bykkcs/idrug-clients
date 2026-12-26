import Foundation

/// Keep only a lightweight index for selection. Names, including inferred flags,
/// have already been resolved by the unfiltered catalogue.
struct ManualLocationList {
    struct Row: Identifiable {
        let id: String
        let displayName: ServerDisplayName
        let protocolSummary: String
        var title: String { displayName.title }

        init(_ row: LocationRow) {
            id = row.id
            displayName = row.displayName
            protocolSummary = row.protocolSummary
        }
    }

    let revision: LibraryState.Revision
    let rows: [Row]

    init(_ library: LibraryState, catalogue: LocationCatalogue) {
        revision = library.revision
        // Even a three-line expiry notice has to remain removable.
        if catalogue.favoritesOnly || catalogue.groups[nil]?.expired == true {
            rows = library.servers.enumerated().compactMap { offset, server in
                server.subscriptionID == nil ? Row(LocationRow(server, at: offset)) : nil
            }
            return
        }
        let sections = catalogue.groups[nil]?.sections ?? []
        if sections.count == 1 {
            rows = sections[0].servers.map(Row.init)
        } else {
            rows = sections.flatMap(\.servers).sorted { $0.offset < $1.offset }.map(Row.init)
        }
    }
}

/// Two projections share immutable strings and unchanged row buffers. Both
/// are discarded on replacement of the library or memory pressure.
struct LocationCatalogCache {
    private var all: LocationCatalogue?
    private var starred: LocationCatalogue?

    mutating func snapshot(_ servers: [Server], favoritesOnly: Bool) -> LocationCatalogue {
        if favoritesOnly, let starred { return starred }
        if !favoritesOnly, let all { return all }
        let catalog = all ?? LocationCatalogue(servers, favoritesOnly: false)
        if all == nil { all = catalog }
        guard favoritesOnly else { return catalog }
        let subset = catalog.favorites()
        starred = subset
        return subset
    }

    mutating func updateFavorite(at offset: Int, in servers: [Server]) {
        starred = nil
        if all?.updateFavorite(at: offset, in: servers) == false { all = nil }
    }
}

/// List can query row IDs without allocating a fresh array of (offset, id)
/// pairs each time the selected server, VPN state or latency changes.
struct LocationGridRows: RandomAccessCollection {
    static let spacing: CGFloat = 10

    /// The caller supplies the list's width inside the safe area. Reserve space
    /// for the inset groups, then fit a readable label and its own menu in
    /// each tile. A single column uses the full list row, without a new setting.
    static func columnCount(for width: CGFloat) -> Int {
        let content = width - 40
        let minimumTile: CGFloat = 140
        if content >= 3 * minimumTile + 2 * spacing { return 3 }
        if content >= 2 * minimumTile + spacing { return 2 }
        return 1
    }

    struct Element: Identifiable {
        let index: Int
        let id: String
    }

    private let servers: [LocationRow]
    private let columns: Int
    let startIndex = 0
    var endIndex: Int { servers.isEmpty ? 0 : (servers.count - 1) / columns + 1 }

    init(_ servers: [LocationRow], columns: Int) {
        precondition(columns > 0)
        self.servers = servers
        self.columns = columns
    }

    subscript(position: Int) -> Element {
        let index = position * columns
        return Element(index: index, id: servers[index].id)
    }
}

extension LocationCatalogue {
    // Single-server probes use the offset embedded in the visible row. Reject
    // an outdated context menu if the subscription order or filter changed.
    func probeTargets(_ servers: [Server], only row: LocationRow?) -> [Int] {
        func allowed(_ server: Server) -> Bool {
            !server.wire && (!favoritesOnly || server.favorite) && groups[server.subscriptionID]?.expired == false
        }
        if let row {
            guard servers.indices.contains(row.offset), servers[row.offset].id == row.id,
                  allowed(servers[row.offset]) else { return [] }
            return [row.offset]
        }
        guard canMeasure else { return [] }
        return servers.indices.filter { allowed(servers[$0]) }
    }
}

/// Protocol names repeat across subscriptions. The source and visible section
/// together identify exactly which rows should receive a batch.
struct LocationProbeSection: Hashable, Sendable {
    let source: UUID?
    let name: String

    init(_ section: LocationSection) {
        source = section.servers.first?.subscriptionID
        name = section.id
    }

    init(_ server: Server) {
        source = server.subscriptionID
        name = server.locationKind.inSmartSection ? "Smart" : server.family
    }
}

/// A batch owns only offsets and the five in-flight profiles. Fetching the
/// next profile and publishing a batch both require a current library.
enum LocationProbeQueue {
    typealias Batch = [LocationProbeSection: [String: Int]]

    @MainActor static func run(
        targets: [Int],
        isCurrent: () -> Bool,
        server: (Int) -> Server,
        measure: @escaping @Sendable (Server) async throws -> Int,
        publish: (Batch) -> Void
    ) async {
        var iterator = targets.makeIterator()
        var results = Batch()
        var lastUpdate = ContinuousClock.now
        await withTaskGroup(of: (LocationProbeSection, String, Int).self) { group in
            var running = 0
            while !Task.isCancelled, isCurrent() {
                while running < 5, let index = iterator.next() {
                    let next = server(index)
                    guard group.addTaskUnlessCancelled(operation: {
                        (LocationProbeSection(next), next.id, (try? await measure(next)) ?? -1)
                    }) else { return }
                    running += 1
                }
                guard let (section, id, ms) = await group.next() else { return }
                guard !Task.isCancelled, isCurrent() else { break }
                running -= 1
                results[section, default: [:]][id] = ms
                if lastUpdate.duration(to: .now) >= .milliseconds(150) {
                    publish(results)
                    results.removeAll(keepingCapacity: true)
                    lastUpdate = .now
                }
            }
            group.cancelAll()
        }
        if !Task.isCancelled, isCurrent(), !results.isEmpty {
            publish(results)
        }
    }
}

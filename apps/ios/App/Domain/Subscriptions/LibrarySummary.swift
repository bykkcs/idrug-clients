/// Only content replacement changes these totals. Reading the diagnostics
/// sheet or returning to the foreground should never walk the library.
struct LibrarySummary: Equatable, Sendable {
    private(set) var configBytes = 0
    private(set) var storedBytes = 0
    private(set) var retainedBytes = 0
    private(set) var archiveBytes = 0
    private(set) var retainedArchiveBytes = 0
    private(set) var hasSmart = false
    private(set) var hasRefreshSource = false

    init(_ library: LibraryState = LibraryState()) {
        archiveBytes = library.archiveBytes
        retainedArchiveBytes = library.manualArchives.values.reduce(0) { $0 + $1.retainedSize }
        for item in library.subscriptions {
            retainedArchiveBytes += item.resourceArchive?.retainedSize ?? 0
            hasRefreshSource = hasRefreshSource || item.source != nil
        }
        for row in library.servers {
            configBytes += row.configSize
            storedBytes += row.storedConfigSize
            retainedBytes += row.retainedConfigSize
            hasSmart = hasSmart || row.isSmart
        }
    }
}

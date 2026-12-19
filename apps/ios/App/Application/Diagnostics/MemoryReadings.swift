import Darwin
import Foundation
@preconcurrency import NetworkExtension

// A single pass after the screen has settled. Reclaim only free allocator pages
// above the idle budget. Passing zero to libmalloc would request an unlimited trim.
struct IdleReading: Sendable {
    let before: UInt64
    let current: UInt64
    let mallocInUse: Int
    let released: Int
}

@concurrent
private func sampleIdleFootprint() async throws -> IdleReading? {
    try Task.checkCancellation()
    let before = UInt64(DrugReadMemory().current)
    guard before > 0 else { return nil }
    let excess = IdleMemoryBudget.excess(before)
    let released = excess > 0 ? malloc_zone_pressure_relief(nil, excess) : 0
    var stats = malloc_statistics_t()
    malloc_zone_statistics(nil, &stats)
    try Task.checkCancellation()
    let current = UInt64(DrugReadMemory().current)
    guard current > 0 else { return nil }
    return IdleReading(before: before, current: current, mallocInUse: Int(clamping: stats.size_in_use), released: Int(clamping: released))
}

@MainActor final class DiagnosticState {
    var idleReading: IdleReading?
    var needsIdleReading = true

    var combinedFootprint = CombinedFootprint()
    // One point per phase, replaced on the next import. No polling, disk writes or view updates.
    enum AppPhase: String, CaseIterable {
        case startup, libraryReady, vpnRestored, importStart, importParsed, importSaved
        case smartGeoReady, prepared, connected, latestReading
    }
    var memoryPoints: [AppPhase: (current: UInt64, peak: UInt64, cpuMS: Int?)] = [:]

    var lastLoggedMemory = Date.distantPast
    var lastJournalMemoryAt = Date.distantPast
    var lastJournalMemoryBytes: UInt64 = 0
    var lastJournalPeakBytes: UInt64 = 0
    var lastJournalSnapshot = Date.distantPast

    var pollQueue = TunnelPollQueue()
    var diagnosticSession: TunnelDiagnosticSession?

    var journalRequest = 0
    // A concurrent journal refresh does not invalidate a valid memory sample.
    var journalClearRevision = 0
}

extension Client {
    var canMeasureIdle: Bool {
        vpnLoaded && inactive && restoreTask == nil && !vpnBusy && !busy && !loginActive && !geoBusy
    }

    var idleMemorySummary: String? {
        guard inactive, let idleReading = measurements.idleReading else { return nil }
        return memoryText(idleReading.current)
    }

    var idleAllocatorSummary: String? {
        guard inactive, let bytes = measurements.idleReading?.mallocInUse, bytes > 0 else { return nil }
        return memoryText(bytes)
    }

    func measureIdleIfNeeded() async {
        guard measurements.needsIdleReading, canMeasureIdle else { return }
        // Wait for dismissal, temporary buffers and the autorelease pool to drain.
        // A pending automatic Geo refresh starts after two seconds on devices.
        let delay: Duration = shouldRefreshGeo ? .seconds(3) : .milliseconds(1500)
        do { try await Task.sleep(for: delay) } catch { return }
        guard !Task.isCancelled, canMeasureIdle, measurements.needsIdleReading else { return }
        let revision = measurements.journalClearRevision
        let generation = library.generation
        guard let reading = try? await sampleIdleFootprint(), !Task.isCancelled,
              canMeasureIdle, revision == measurements.journalClearRevision, library.generation == generation else { return }
        measurements.idleReading = reading
        measurements.needsIdleReading = false
    }

    func requestIdleReading() {
        measurements.idleReading = nil
        measurements.needsIdleReading = true
    }

    func captureFootprint(_ point: DiagnosticState.AppPhase) {
        let reading = DrugReadMemory()
        guard reading.current > 0 else { measurements.memoryPoints[point] = nil; return }
        measurements.memoryPoints[point] = (UInt64(reading.current), UInt64(reading.peak), AppCPU.milliseconds())
    }

    func memoryText<T: BinaryInteger>(_ bytes: T) -> String {
        let amount = (Double(bytes) / 1e6).formatted(.number.precision(.fractionLength(2)))
        return String(localized: "\(amount) МБ")
    }

    @discardableResult
    func sampleAppMemory(tunnel: UInt64? = nil, display: Bool = true) -> Bool {
        let host = DrugReadMemory()
        guard host.current > 0 else {
            // Keep the last dated reading if task_info is temporarily unavailable.
            return false
        }
        measurements.memoryPoints[.latestReading] = (UInt64(host.current), UInt64(host.peak), AppCPU.milliseconds())
        if let tunnel { measurements.combinedFootprint.record(app: UInt64(host.current), tunnel: tunnel) }
        if display {
            log.appMemorySample = .init(current: memoryText(host.current),
                                        peak: host.peak >= host.current ? memoryText(host.peak) : nil)
        }
        return true
    }
}

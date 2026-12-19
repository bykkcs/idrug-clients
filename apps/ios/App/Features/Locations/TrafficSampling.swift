import Foundation

/// IPC returns cumulative counters. Slowing down after three identical replies
/// cannot discard bytes. A new counter value restores the active cadence.
struct TrafficSampling {
    enum Mode: Equatable {
        case stopped, visible, diagnostics

        func firstDelay(now: Date, lastMemory: Date, lastJournal: Date) -> Duration? {
            switch self {
            case .stopped:
                return nil
            case .visible:
                return .milliseconds(250)
            case .diagnostics:
                // Tab changes must not restart a full minute before a due snapshot.
                // Immediately after connection the journal is already scheduled,
                // but the first memory sample can still have no timestamp.
                let anchor = lastMemory == .distantPast || lastJournal == .distantPast
                    ? max(lastMemory, lastJournal) : min(lastMemory, lastJournal)
                let elapsed = now.timeIntervalSince(anchor)
                return .seconds(max(0.25, 60 - max(0, elapsed)))
            }
        }
    }

    /// The periodic request belongs to SwiftUI's task even though a manual
    /// request uses the same queue and can outlive a tab switch.
    static func waitForRequest(_ request: Task<Void, Never>) async {
        await withTaskCancellationHandler {
            await request.value
        } onCancel: {
            request.cancel()
        }
    }

    enum Completion { case discard, refresh, apply }

    static func finishRequest(_ queue: inout TunnelPollQueue, foreground: Bool, cancelled: Bool,
                              includedManual: Bool) -> Completion {
        // Release the slot on every path. A cancelled automatic request can
        // have coalesced a manual tap just before it started.
        let pending = queue.finishAndNeedsRefresh()
        guard foreground else { return .discard }
        if pending || (cancelled && includedManual) { return .refresh }
        return cancelled ? .discard : .apply
    }

    struct Counters: Equatable {
        let sent: UInt64
        let received: UInt64
    }

    struct Labels: Equatable {
        let sent: String
        let received: String
    }

    private var latest: Counters?
    private var unchanged = 0
    private var rendered: Counters?
    private var labels: Labels?

    mutating func record(sent: UInt64, received: UInt64) {
        let next = Counters(sent: sent, received: received)
        unchanged = next == latest ? min(unchanged + 1, 3) : 0
        latest = next
    }

    func interval(mode: Mode, lowPower: Bool) -> Duration? {
        switch mode {
        case .stopped: nil
        case .diagnostics: .seconds(60)
        case .visible: .seconds(lowPower ? 5 : unchanged == 3 ? 4 : 2)
        }
    }

    // Keep the last raw sample while hidden. On return, only format directions
    // whose counters changed since the last visible sample.
    mutating func render(using format: (UInt64) -> String) -> Labels? {
        guard let latest, latest != rendered else { return labels }
        let sent = latest.sent == rendered?.sent ? labels?.sent : nil
        let received = latest.received == rendered?.received ? labels?.received : nil
        labels = Labels(sent: sent ?? format(latest.sent), received: received ?? format(latest.received))
        rendered = latest
        return labels
    }
}

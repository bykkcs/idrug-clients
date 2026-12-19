/// Process footprint in bytes and monotonic uptime in seconds.
/// The provider drives this policy from traffic and system pressure, never a timer.
struct PacketMemoryPolicy: Sendable {
    enum Signal { case sample, warning, critical }
    enum Action: Equatable {
        case limit(report: Bool)
        case emergency(report: Bool)
        case healthy(restoreBudget: Bool, heartbeat: Bool)
    }

    private(set) var constrained = false
    private var emergencyReported = false
    private var lastTrim = -Double.infinity
    private var lastEmergency = -Double.infinity
    private var previousBytes: UInt64 = 0
    private var lastBeat = -Double.infinity

    mutating func evaluate(bytes: UInt64, at now: Double, signal: Signal = .sample) -> Action? {
        let grew = bytes >= previousBytes && bytes - previousBytes >= 2_000_000
        if signal == .critical || bytes >= 32_000_000 {
            let escalating = !emergencyReported || signal == .critical
            let elapsed = now - lastEmergency
            let due = escalating ? elapsed >= 10 : (elapsed >= 20 && grew) || elapsed >= 45
            guard due else { return nil }
            lastEmergency = now
            lastTrim = now
            previousBytes = bytes
            constrained = true
            let report = !emergencyReported
            emergencyReported = true
            return .emergency(report: report)
        }
        if signal == .warning || bytes >= 24_000_000 {
            let elapsed = now - lastTrim
            let due = signal == .warning ? elapsed >= 10 : (elapsed >= 30 && grew) || elapsed >= 60
            guard !constrained || due else { return nil }
            lastTrim = now
            previousBytes = bytes
            let report = !constrained
            constrained = true
            return .limit(report: report)
        }
        let restore = constrained && bytes > 0 && bytes < 20_000_000 && now - lastTrim >= 10
        if restore {
            constrained = false
            // A new pressure episode must be able to escalate immediately,
            // even if the previous episode already logged an emergency.
            emergencyReported = false
            previousBytes = 0
        }
        let beat = now - lastBeat >= 60
        if beat { lastBeat = now }
        return (restore || beat) ? .healthy(restoreBudget: restore, heartbeat: beat) : nil
    }
}

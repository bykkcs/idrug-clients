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
    private(set) var restrictFlows = false
    private var recoverySince: Double?
    private var emergencyReported = false
    private var lastAction = -Double.infinity
    private var lastForced = -Double.infinity
    private var lastSystemPressure = -Double.infinity

    // A warning can arrive just after a soft crossing that reclaimed nothing.
    // Keep its cooldown separate, and do not grow the Go limit on the next poll.
    func holdingPressure(at now: Double) -> Bool { now - lastSystemPressure < 10 }

    private var lastEmergency = -Double.infinity
    private var previousBytes: UInt64 = 0
    private var lastBeat = -Double.infinity

    mutating func evaluate(bytes: UInt64, at now: Double, signal: Signal = .sample) -> Action? {
        // Do not keep admission halved indefinitely if the steady working
        // set after a burst is above the ordinary 24 MB observation threshold.
        // Go independently blocks growth at 32 MB. Once a local spike
        // recedes, re-evaluate the live set on the next traffic sample.
        // Only a real OS warning needs a further ten-second hold.
        if signal != .sample { lastSystemPressure = now }
        if signal != .sample || bytes >= 32_000_000 {
            restrictFlows = true
            recoverySince = nil
        } else if restrictFlows {
            if bytes == 0 || bytes >= 26_000_000 {
                recoverySince = nil
            } else if let recoverySince {
                if now - recoverySince >= 30 {
                    restrictFlows = false
                    self.recoverySince = nil
                }
            } else {
                recoverySince = now
            }
        }
        let grew = bytes >= previousBytes && bytes - previousBytes >= 2_000_000
        if signal == .critical || bytes >= 32_000_000 {
            let escalating = !emergencyReported || signal != .sample
            let elapsed = now - lastEmergency
            let due = escalating ? elapsed >= 10 : (elapsed >= 20 && grew) || elapsed >= 45
            guard due else { return nil }
            lastEmergency = now
            lastForced = now
            lastAction = now
            previousBytes = bytes
            constrained = true
            let report = !emergencyReported
            emergencyReported = true
            return .emergency(report: report)
        }
        if signal == .warning || bytes >= 24_000_000 {
            let elapsed = now - lastAction
            let due = signal == .warning ? now - lastForced >= 10 : (elapsed >= 30 && grew) || elapsed >= 60
            guard !constrained || due else { return nil }
            if signal == .warning { lastForced = now }
            lastAction = now
            previousBytes = bytes
            let report = !constrained
            constrained = true
            return .limit(report: report)
        }
        // Restore admission after a sustained recovery even when the working
        // set never reaches 20 MB again. Leave hysteresis below the 24 MB edge.
        let elapsed = now - lastAction
        let recovered = (bytes < 20_000_000 && elapsed >= 10) || (bytes < 23_000_000 && elapsed >= 20)
        let restore = constrained && bytes > 0 && recovered && !holdingPressure(at: now)
        if restore {
            constrained = false
            restrictFlows = false
            recoverySince = nil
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

/// All transitions are serialized by the provider's state lock. They transfer
/// callback ownership to the caller. Never invoke a completion under the lock.
struct PacketLifecycle: Sendable {
    typealias Start = @Sendable (Error?) -> Void
    typealias Stop = @Sendable () -> Void

    private enum Phase: Sendable {
        case idle
        case preparing(Start)
        case configuring(Start)
        case connected
        case reportingFailure
        case stopping(expired: Bool)

        var pending: Start? {
            switch self {
            case .preparing(let done), .configuring(let done): done
            default: nil
            }
        }

        var ownsCore: Bool {
            switch self {
            case .configuring, .connected: true
            default: false
            }
        }
    }

    struct Teardown: Sendable {
        let generation: Int
        let pending: Start?
        let stopCore: Bool
        var cancelStart: Bool { pending != nil || stopCore }
    }

    private var phase = Phase.idle
    private var generation = 0
    private var waiting = [Stop]()
    private var sleeping = false
    private var appliedSleep = false
    private var sleepQueued = false
    private var uplink: PacketBatch?
    private var lastBatch: UInt64?
    private var discardOnReturn = false
    private var nextSample: UInt64?
    private(set) var sent: UInt64 = 0
    private(set) var received: UInt64 = 0
    private(set) var highWater: UInt64 = 0

    mutating func reserve(_ done: @escaping Start, footprint: UInt64) -> Int? {
        guard case .idle = phase else { return nil }
        generation &+= 1
        phase = .preparing(done)
        sleeping = false
        appliedSleep = false
        sleepQueued = false
        discardOnReturn = false
        lastBatch = nil
        sent = 0
        received = 0
        highWater = footprint
        return generation
    }

    func isStarting(_ id: Int) -> Bool { generation == id && phase.pending != nil }
    func isRunning(_ id: Int) -> Bool { generation == id && phase.ownsCore }

    // nil means stop took the start callback while the core was launching.
    // The launcher alone owns the just-created core in that case.
    mutating func coreStarted(_ id: Int, footprint: UInt64) -> Bool? {
        guard id == generation, case .preparing(let done) = phase else { return nil }
        highWater = max(highWater, footprint)
        phase = .configuring(done)
        uplink = PacketBatch()
        appliedSleep = sleeping
        return sleeping
    }

    mutating func ready(_ id: Int) -> Start? {
        guard id == generation, case .configuring(let done) = phase else { return nil }
        phase = .connected
        return done
    }

    /// Keep a failed session reserved during shutdown and error reporting.
    /// A late cancelTunnelWithError must never target a replacement tunnel.
    mutating func fail(_ id: Int) -> Teardown? {
        guard id == generation, phase.pending != nil || phase.ownsCore else { return nil }
        return transition(to: .reportingFailure)
    }

    func isReporting(_ id: Int) -> Bool {
        guard id == generation, case .reportingFailure = phase else { return false }
        return true
    }

    mutating func finishReporting(_ id: Int) {
        guard isReporting(id) else { return }
        phase = .idle
    }

    enum StopPlan: Sendable {
        case begin(Teardown)
        case joined
        case completeNow
    }

    /// The first stop reserves one two-second deadline. Later requests inherit
    /// that earlier deadline, including an immediate reply if it already fired.
    mutating func stop(_ done: @escaping Stop) -> StopPlan {
        if case .stopping(expired: true) = phase { return .completeNow }
        waiting.append(done)
        if case .stopping = phase { return .joined }
        return .begin(transition(to: .stopping(expired: false)))
    }

    mutating func expired(_ id: Int) -> [Stop] {
        guard generation == id, case .stopping(expired: false) = phase else { return [] }
        phase = .stopping(expired: true)
        defer { waiting = [] }
        return waiting
    }

    private mutating func transition(to next: Phase) -> Teardown {
        let owner = Teardown(generation: generation, pending: phase.pending, stopCore: phase.ownsCore)
        phase = next
        // A system readPackets callback can outlive its tunnel indefinitely.
        // Leave no session scratch buffer in the outstanding closure.
        uplink = nil
        nextSample = nil
        return owner
    }

    // Called only after both control and output have drained. A stop timeout
    // can release a callback but must not permit a new start any earlier.
    mutating func drained(_ id: Int) -> [Stop] {
        guard generation == id, case .stopping = phase else { return [] }
        generation &+= 1
        phase = .idle
        defer { waiting = [] }
        return waiting
    }

    /// During preparation the core inherits the latest request. A blocked
    /// control queue needs one wake-up, however many transitions arrive.
    mutating func requestSleep(_ value: Bool) -> Int? {
        guard phase.ownsCore || phase.pending != nil, value != sleeping else { return nil }
        sleeping = value
        guard phase.ownsCore, !sleepQueued else { return nil }
        sleepQueued = true
        return generation
    }

    mutating func takeSleep(_ id: Int, now: UInt64) -> Bool? {
        guard isRunning(id), sleepQueued else { return nil }
        sleepQueued = false
        trimIdleBatch(now: now)
        guard sleeping != appliedSleep else { return nil }
        appliedSleep = sleeping
        return sleeping
    }

    /// Ignore short sleep/wake cycles. Returning a buffer after pressure
    /// should release its storage without mutating an in-flight packet.
    private mutating func trimIdleBatch(now: UInt64) {
        guard let lastBatch, now >= lastBatch, now - lastBatch >= 20_000_000_000 else { return }
        releaseScratch()
    }

    mutating func releaseScratch() {
        guard phase.ownsCore else { return }
        lastBatch = nil
        if uplink != nil { uplink = PacketBatch() }
        else { discardOnReturn = true }
    }

    mutating func takeUplink(_ id: Int) -> PacketBatch? {
        guard isRunning(id) else { return nil }
        defer { uplink = nil }
        return uplink
    }

    enum Traffic: Sendable { case inactive, counted, checkBudget }

    mutating func record(_ id: Int, sent: UInt64 = 0, received: UInt64 = 0,
                         returning buffer: PacketBatch? = nil, now: UInt64) -> Traffic {
        guard isRunning(id) else { return .inactive }
        if let buffer {
            if discardOnReturn {
                uplink = PacketBatch()
                discardOnReturn = false
            } else {
                if buffer.usedScratch { lastBatch = now }
                uplink = buffer
            }
        }
        self.sent &+= sent
        self.received &+= received
        guard let nextSample, now >= nextSample else { return .counted }
        // Coalesce both directions even if control is blocked for several seconds.
        self.nextSample = nil
        return .checkBudget
    }

    mutating func sampled(_ id: Int, now: UInt64) {
        guard isRunning(id) else { return }
        trimIdleBatch(now: now)
        nextSample = now &+ 2_000_000_000
    }

    mutating func snapshot(current: UInt64, peak: UInt64) -> [UInt64] {
        highWater = max(highWater, current, peak)
        return [sent, received, current, highWater, peak]
    }
}

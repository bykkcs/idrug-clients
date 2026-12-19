/// Only physical network identity belongs here. Neither tunnel addresses, DNS
/// settings, nor the interface identifiers of temporary IPv6 addresses do.
struct PhysicalLink: Equatable, Sendable {
    let name: String
    private let ipv4: Set<UInt32>
    private let gateways: Set<[UInt8]>
    private let prefixes: Set<UInt64>

    // Integers represent network-order octets, most significant octet first.
    init(name: String, ipv4: Set<UInt32> = [], gateways: Set<[UInt8]> = [], prefixes: Set<UInt64> = []) {
        self.name = name
        let usable = ipv4.filter { ip in
            ip != 0 && ip >> 24 != 127 && ip >> 16 != 0xa9fe &&
                ip >> 3 != 0xc0000000 >> 3 // 464XLAT's shared IPv4 is not a network identity.
        }
        self.ipv4 = usable
        self.gateways = gateways
        self.prefixes = usable.isEmpty ? prefixes.filter { $0 >> 61 == 1 } : []
    }

    static func permitsInterface(_ name: String) -> Bool {
        !name.isEmpty && !["utun", "ipsec", "awdl", "llw", "p2p", "lo"].contains { name.hasPrefix($0) }
    }

    // Ignore order and alias additions. When old and new addresses coexist,
    // keep the common identity until the old address actually disappears.
    // Missing data from an incomplete snapshot must not erase known evidence.
    func matching(_ other: Self) -> Self? {
        guard name == other.name else { return nil }
        func shared<T>(_ first: Set<T>, _ second: Set<T>) -> Set<T>? {
            if first.isEmpty { return second }
            if second.isEmpty { return first }
            let common = first.intersection(second)
            return common.isEmpty ? nil : common
        }
        guard let addresses = shared(ipv4, other.ipv4),
              let networks = shared(prefixes, other.prefixes) else { return nil }
        if !addresses.isEmpty && !networks.isEmpty { return nil } // IPv4 to/from IPv6-only
        // Match the gateway family to the address we use as network identity.
        // A shared fe80::1 must not hide a changed IPv4 router on dual stack.
        let ipv4RouteOnly = addresses.isEmpty && networks.isEmpty &&
            (gateways.contains { $0.count == 4 } || other.gateways.contains { $0.count == 4 })
        let width = !addresses.isEmpty || ipv4RouteOnly ? 4 : 16
        guard let routes = shared(gateways.filter { $0.count == width },
                                  other.gateways.filter { $0.count == width }) else { return nil }
        return Self(name: name, ipv4: addresses, gateways: routes, prefixes: networks)
    }
}

/// Times are monotonic milliseconds. The caller confirms the latest physical
/// path at the deadline. No background polling and no delayed replay of flaps.
struct PhysicalPathPolicy: Sendable {
    enum Sample: Sendable {
        case online(PhysicalLink)
        case offline
        case indeterminate

        fileprivate func matching(_ sample: Sample) -> Sample? {
            switch (self, sample) {
            case (.offline, .offline): return .offline
            case let (.online(first), .online(second)): return first.matching(second).map(Self.online)
            default: return nil
            }
        }
    }

    struct Confirmation: Equatable, Sendable {
        let sequence: UInt64
        var deadline: Int
    }

    private struct Pending: Sendable {
        var sample: Sample
        var confirmation: Confirmation
        let limit: Int
    }

    private var accepted: Sample?
    private var pending: Pending?
    private var sequence: UInt64 = 0
    private var latest = Int.min
    private static let quiet = 350
    private static let burst = 1_500
    private let handover: Int

    init(isWire: Bool) {
        handover = isWire ? Self.quiet : 700
    }

    var confirmation: Confirmation? { pending?.confirmation }
    var deadline: Int? { confirmation?.deadline }

    mutating func observe(_ sample: Sample, at time: Int) {
        guard time >= latest else { return }
        latest = time
        if case .indeterminate = sample {
            // A satisfied utun-only update does not establish physical connectivity.
            pending = nil
            return
        }
        if let stable = accepted?.matching(sample) {
            accepted = stable
            pending = nil
            return
        }
        if accepted == nil, case .online = sample {
            // The core starts with netAvailable=true. Seed without resetting it.
            accepted = sample
            pending = nil
            return
        }
        if var candidate = pending {
            if let same = candidate.sample.matching(sample) {
                candidate.sample = same
                pending = candidate
                return
            }
            if case .online = candidate.sample, case .online = sample {
                candidate.sample = sample
                // After a confirmed outage AmneziaWG needs a rebind as soon as
                // a physical path has been available for the original 350 ms.
                if case .online = accepted {
                    candidate.confirmation.deadline = min(time + handover, candidate.limit)
                }
                pending = candidate
                return
            }
        }
        let delay: Int
        if case .online = accepted, case .online = sample {
            delay = handover
        } else {
            delay = Self.quiet
        }
        sequence &+= 1
        let request = Confirmation(sequence: sequence, deadline: time + delay)
        pending = Pending(sample: sample, confirmation: request, limit: time + Self.burst)
    }

    /// nil means no core call. true denotes a handover or restoration, false an outage.
    mutating func confirm(_ sample: Sample, at time: Int) -> Bool? {
        guard let due = deadline, time >= due, time >= latest else { return nil }
        observe(sample, at: time)
        guard let candidate = pending, time >= candidate.confirmation.deadline else { return nil }
        accepted = candidate.sample
        pending = nil
        if case .online = candidate.sample { return true }
        return false
    }
}

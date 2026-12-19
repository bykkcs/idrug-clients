import Darwin
import Dispatch
import Foundation
import Network

/// Capture the original physical path even if core startup blocks the lifecycle
/// queue. Only the immutable sample crosses queues. All decisions and callbacks
/// run on control, serialized with starting and stopping the core.
final class PhysicalPathMonitor: @unchecked Sendable {
    private let network = NWPathMonitor()
    private let capture = DispatchQueue(label: "pw.idrug.physical-path")
    private let control: DispatchQueue
    private let notify: @Sendable (Bool) -> Void
    private var policy: PhysicalPathPolicy
    private var active = false
    private var cancelled = false
    private var scheduled: PhysicalPathPolicy.Confirmation?
    private var check: DispatchWorkItem?

    init(control: DispatchQueue, isWire: Bool, notify: @escaping @Sendable (Bool) -> Void) {
        self.control = control
        self.policy = PhysicalPathPolicy(isWire: isWire)
        self.notify = notify
    }

    private static var now: Int { Int(DispatchTime.now().uptimeNanoseconds / 1_000_000) }

    func start() {
        network.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let time = Self.now
            let sample = Self.read(path)
            self.control.async { [weak self] in
                guard let self, !self.cancelled else { return }
                self.policy.observe(sample, at: time)
                self.schedule()
            }
        }
        network.start(queue: capture)
    }

    func activate() {
        guard !cancelled else { return }
        active = true
        schedule()
    }

    func cancel() {
        cancelled = true
        active = false
        check?.cancel()
        check = nil
        scheduled = nil
        network.cancel()
    }

    private func schedule() {
        guard active, scheduled != policy.confirmation else { return }
        check?.cancel()
        check = nil
        scheduled = policy.confirmation
        guard let request = scheduled else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // Both getifaddrs snapshots run on capture, in the same order as
            // their timestamps and deliveries to control.
            let time = Self.now
            let latest = Self.read(self.network.currentPath)
            self.control.async { [weak self] in
                // Cancellation can race with a read. Even a new candidate
                // with the same millisecond deadline must get its own check.
                guard let self, self.active, self.scheduled == request else { return }
                self.scheduled = nil
                self.check = nil
                if let up = self.policy.confirm(latest, at: time) {
                    self.notify(up)
                }
                self.schedule()
            }
        }
        check = work
        capture.asyncAfter(deadline: .now() + .milliseconds(max(0, request.deadline - Self.now)), execute: work)
    }

    private static func read(_ path: NWPath) -> PhysicalPathPolicy.Sample {
        guard path.status == .satisfied else { return .offline }
        let selected = path.availableInterfaces.first { interface in
            switch interface.type {
            case .wifi, .wiredEthernet, .cellular:
                return path.usesInterfaceType(interface.type) && PhysicalLink.permitsInterface(interface.name)
            default:
                return false
            }
        }
        guard let name = selected?.name else { return .indeterminate }
        var gateways = Set<[UInt8]>()
        for endpoint in path.gateways {
            guard case let .hostPort(host, _) = endpoint else { continue }
            switch host {
            case .ipv4(let address): gateways.insert(Array(address.rawValue))
            case .ipv6(let address): gateways.insert(Array(address.rawValue))
            default: break
            }
        }

        var ipv4 = Set<UInt32>()
        var prefixes = Set<UInt64>()
        var head: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&head) == 0, let first = head {
            defer { freeifaddrs(first) }
            var cursor = head
            while let item = cursor?.pointee {
                cursor = item.ifa_next
                guard let raw = item.ifa_addr, let interface = item.ifa_name,
                      String(cString: interface) == name else { continue }
                switch Int32(raw.pointee.sa_family) {
                case AF_INET:
                    let value = raw.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                        $0.pointee.sin_addr.s_addr
                    }
                    ipv4.insert(UInt32(bigEndian: value))
                case AF_INET6:
                    let address = raw.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                        $0.pointee.sin6_addr
                    }
                    let prefix = withUnsafeBytes(of: address) {
                        $0.prefix(8).reduce(UInt64.zero) { ($0 << 8) | UInt64($1) }
                    }
                    prefixes.insert(prefix)
                default: break
                }
            }
        }
        return .online(PhysicalLink(name: name, ipv4: ipv4, gateways: gateways, prefixes: prefixes))
    }
}

import Foundation
import Glibc

// Synthetic Swift packing and delivery only. Pass --downlink to isolate output,
// and --reverse on alternate runs to counteract benchmark ordering effects.
@inline(never)
private func consume(_ data: UnsafeRawBufferPointer, _ sizes: UnsafeBufferPointer<UInt16>) -> Int32 {
    precondition(!data.isEmpty && !sizes.isEmpty)
    return Int32(data.count)
}

private final class PreviousBatch {
    var bytes = [UInt8]()
    var lengths = [UInt16]()

    @inline(never)
    private func send() -> Int32 {
        bytes.withUnsafeBytes { data in
            lengths.withUnsafeBufferPointer { consume(data, $0) }
        }
    }

    @inline(never)
    func feed(_ packets: [Data]) -> UInt64 {
        bytes.removeAll(keepingCapacity: true)
        lengths.removeAll(keepingCapacity: true)
        var total: UInt64 = 0
        for packet in packets {
            let length = packet.count
            guard length >= 1, length <= 65535 else { continue }
            if bytes.count + length > 65536 && !lengths.isEmpty {
                let sent = send()
                guard sent >= 0 else { return total }
                total += UInt64(sent)
                bytes.removeAll(keepingCapacity: true)
                lengths.removeAll(keepingCapacity: true)
            }
            bytes.append(contentsOf: packet)
            lengths.append(UInt16(length))
        }
        if !lengths.isEmpty { total += UInt64(max(0, send())) }
        return total
    }
}

private struct PreviousDownlink {
    let ipv4 = NSNumber(value: AF_INET)
    let ipv6 = NSNumber(value: AF_INET6)
    var packets = [Data]()
    var families = [NSNumber]()

    init() {
        packets.reserveCapacity(32)
        families.reserveCapacity(32)
    }

    mutating func deliver(_ buffer: [UInt8], lengths: [UInt16], count: Int) -> UInt64 {
        defer {
            packets.removeAll(keepingCapacity: true)
            families.removeAll(keepingCapacity: true)
        }
        var offset = 0
        buffer.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            for index in 0..<count {
                let length = Int(lengths[index])
                guard length > 0, offset + length <= buffer.count else { break }
                let firstByte = buffer[offset]
                packets.append(Data(bytes: base.advanced(by: offset), count: length))
                families.append(firstByte >> 4 == 6 ? ipv6 : ipv4)
                offset += length
            }
        }
        return observe(packets, families) ? UInt64(offset) : 0
    }
}

// Read bytes from every packet so both paths must materialize the output.
@inline(never)
private func observe(_ packets: [Data], _ families: [NSNumber]) -> Bool {
    guard families.count == packets.count else { return false }
    for i in packets.indices {
        guard packets[i].first == (i.isMultiple(of: 2) ? 0x45 : 0x60),
              packets[i].last == UInt8(i) else { return false }
    }
    return true
}

@main
struct PacketBenchmark {
    @inline(never)
    private static func measure(_ n: Int, _ operation: () -> UInt64) -> (Double, UInt64) {
        var sum: UInt64 = 0
        let start = clock()
        for _ in 0..<n { sum += operation() }
        return (Double(clock() - start) * 1000 / Double(CLOCKS_PER_SEC), sum)
    }

    private static func downlink() {
        for (size, count) in [(1400, 32), (60, 32), (1400, 8), (1400, 1)] {
            let lengths = [UInt16](repeating: UInt16(size), count: count)
            var buffer = [UInt8](repeating: 0, count: 65536)
            for i in 0..<count {
                buffer[i * size] = i.isMultiple(of: 2) ? 0x45 : 0x60
                buffer[(i + 1) * size - 1] = UInt8(i)
            }
            var previous = PreviousDownlink()
            var current = PacketDownlink()
            let runs = 320_000 / count
            let before = { previous.deliver(buffer, lengths: lengths, count: count) }
            let after = {
                current.deliver(buffer, lengths: lengths, count: count, active: { true },
                                pause: { preconditionFailure("unexpected retry") }, write: observe)!
            }
            let a, b: (Double, UInt64)
            if CommandLine.arguments.contains("--reverse") {
                b = measure(runs, after)
                a = measure(runs, before)
            } else {
                a = measure(runs, before)
                b = measure(runs, after)
            }
            precondition(a.1 == b.1 && b.1 == UInt64(runs * size * count))
            print("downlink", size, count, runs, a.0, b.0)
        }
    }

    static func main() {
        if CommandLine.arguments.contains("--downlink") {
            downlink()
            return
        }
        let packets = (0..<64).map { Data(repeating: UInt8($0), count: 1500) }
        let previous = PreviousBatch()
        var state = PacketLifecycle()
        let id = state.reserve({ _ in }, footprint: 0)!
        _ = state.coreStarted(id, footprint: 0)
        _ = state.ready(id)
        let repeats = 20_000
        let old = measure(repeats) { previous.feed(packets) }
        let new = measure(repeats) {
            var buffer = state.takeUplink(id)!
            let sent = buffer.feed(packets, single: { Int32($0.count) }, batch: consume)
            _ = state.record(id, sent: sent, returning: buffer, now: 0)
            return sent
        }
        precondition(old.1 == new.1 && new.1 == UInt64(repeats * 64 * 1500))
        let oldBytes = previous.bytes.capacity + previous.lengths.capacity * MemoryLayout<UInt16>.stride
        print("previous", oldBytes, old.0)
        print("current", state.takeUplink(id)!.allocationCapacity, new.0)
    }
}

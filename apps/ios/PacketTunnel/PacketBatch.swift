import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Scratch space for a single sequential packetFlow reader. The Go bridge
/// consumes both pointers synchronously, including any directly borrowed Data.
struct PacketBatch: Sendable {
    private static let byteLimit = 65_536
    private static let packetLimit = 64 // bounded bridge batch; the core may queue several batches
    private var bytes = [UInt8]()
    private(set) var usedScratch = false
    var capacity: Int { bytes.count }
    // The allocator may round the array storage up beyond the usable count.
    var allocationCapacity: Int { bytes.capacity }

    mutating func feed(_ packets: [Data],
                       single: (UnsafeRawBufferPointer) -> Int32,
                       batch: (UnsafeRawBufferPointer, UnsafeBufferPointer<UInt16>) -> Int32) -> UInt64 {
        usedScratch = false
        guard !packets.isEmpty else { return 0 }
        if packets.count == 1 {
            let packet = packets[0]
            guard !packet.isEmpty, packet.count < Self.byteLimit else { return 0 }
            return UInt64(max(0, packet.withUnsafeBytes(single)))
        }
        return withUnsafeTemporaryAllocation(of: UInt16.self, capacity: Self.packetLimit) { lengths in
            var start = 0
            var total: UInt64 = 0
            while start < packets.count {
                var count = 0
                var size = 0
                while count < Self.packetLimit && start + count < packets.count {
                    let length = packets[start + count].count
                    guard length > 0, length < Self.byteLimit, size + length <= Self.byteLimit else { break }
                    lengths[count] = UInt16(length)
                    size += length
                    count += 1
                }
                // A zero length or an out-of-range element never traps or stalls the batch.
                guard count > 0 else {
                    start += 1
                    continue
                }
                let accepted: Int32
                if count == 1 {
                    accepted = packets[start].withUnsafeBytes(single)
                } else {
                    usedScratch = true
                    if size > bytes.count {
                        // Size the first allocation to the actual batch. Grow by
                        // half on later bursts, never beyond the bridge window.
                        let growth = min(Self.byteLimit, bytes.count + bytes.count / 2)
                        bytes = [UInt8](repeating: 0, count: max(size, growth))
                    }
                    accepted = bytes.withUnsafeMutableBytes { raw in
                        var offset = 0
                        for index in start..<(start + count) {
                            let packet = packets[index]
                            packet.copyBytes(to: raw.baseAddress!.advanced(by: offset)
                                .assumingMemoryBound(to: UInt8.self), count: packet.count)
                            offset += packet.count
                        }
                        return batch(UnsafeRawBufferPointer(start: raw.baseAddress, count: size),
                                     UnsafeBufferPointer(start: lengths.baseAddress, count: count))
                    }
                }
                guard accepted >= 0 else { break }
                total += UInt64(accepted)
                start += count
            }
            return total
        }
    }
}

/// Each packet owns one private copy of its payload, so retaining one
/// small ACK can never pin another packet or the bridge's 64 KiB window.
/// Only the arrays and the last protocol mask survive between reads.
struct PacketDownlink {
    static let maxPackets = UInt32.bitWidth
    private let ipv4 = NSNumber(value: AF_INET)
    private let ipv6 = NSNumber(value: AF_INET6)
    private var packets = [Data]()
    private var families = [NSNumber]()
    private var ipv6Mask: UInt32 = 0

    init() {
        packets.reserveCapacity(Self.maxPackets)
        families.reserveCapacity(Self.maxPackets)
    }

    /// nil stops a stale or malformed stream. Backpressure gets one retry
    /// with the same immutable bytes and contributes no traffic on failure.
    mutating func deliver(_ buffer: [UInt8], lengths: [UInt16], count: Int,
                          active: () -> Bool, pause: () -> Void,
                          write: ([Data], [NSNumber]) -> Bool) -> UInt64? {
        guard count > 0, count <= Self.maxPackets, count <= lengths.count else { return nil }
        defer { packets.removeAll(keepingCapacity: true) }
        var mask: UInt32 = 0
        let bytes = buffer.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return 0 }
            var offset = 0
            for index in 0..<count {
                let length = Int(lengths[index])
                guard length > 0, offset + length <= raw.count else { return 0 }
                if raw[offset] >> 4 == 6 { mask |= 1 &<< index }
                packets.append(Data(bytes: base.advanced(by: offset), count: length))
                offset += length
            }
            return offset
        }
        guard bytes > 0, active() else { return nil }
        // Avoid retaining and releasing the same NSNumber for each packet.
        if mask != ipv6Mask || families.count != count {
            families.removeAll(keepingCapacity: true)
            for index in 0..<count {
                families.append(mask & (1 &<< index) == 0 ? ipv4 : ipv6)
            }
            ipv6Mask = mask
        }
        if write(packets, families) { return UInt64(bytes) }
        guard active() else { return nil }
        pause()
        guard active() else { return nil }
        return write(packets, families) ? UInt64(bytes) : 0
    }
}

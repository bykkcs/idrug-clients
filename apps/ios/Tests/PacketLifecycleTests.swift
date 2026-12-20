import Foundation
#if canImport(Darwin)
import Darwin
#endif
import XCTest

final class PacketLifecycleTests: XCTestCase {
    private func reserve(_ state: inout PacketLifecycle) throws -> Int {
        try XCTUnwrap(state.reserve({ _ in }, footprint: 10))
    }

    private func connect(_ state: inout PacketLifecycle) throws -> Int {
        let id = try reserve(&state)
        XCTAssertEqual(state.coreStarted(id, footprint: 20), false)
        XCTAssertNotNil(state.ready(id))
        return id
    }

    private func stopOwner(_ state: inout PacketLifecycle) -> PacketLifecycle.Teardown? {
        guard case .begin(let owner) = state.stop({}) else { return nil }
        return owner
    }

    func testOneStopDeadlineCoversAllWaitersAndDoesNotReleaseTheStartGate() throws {
        var state = PacketLifecycle()
        let id = try connect(&state)
        XCTAssertNotNil(stopOwner(&state))
        for _ in 0..<100 {
            guard case .joined = state.stop({}) else { return XCTFail("Extra teardown") }
        }
        XCTAssertTrue(state.expired(id + 1).isEmpty)
        XCTAssertEqual(state.expired(id).count, 101)
        XCTAssertTrue(state.expired(id).isEmpty)
        guard case .completeNow = state.stop({}) else { return XCTFail("Late reply delayed") }
        XCTAssertNil(state.reserve({ _ in }, footprint: 0))
        XCTAssertTrue(state.drained(id).isEmpty)
        let next = try connect(&state)
        XCTAssertNotNil(stopOwner(&state))
        XCTAssertTrue(state.expired(id).isEmpty)
        XCTAssertEqual(state.drained(next).count, 1)
        XCTAssertTrue(state.expired(next).isEmpty)
    }

    func testBlockedControlQueueCollapsesWakeStormAndKeepsLatestDesiredState() throws {
        var state = PacketLifecycle()
        let id = try connect(&state)
        let scheduled = (0..<1000).compactMap { state.requestSleep($0.isMultiple(of: 2)) }
        XCTAssertEqual(scheduled, [id])
        XCTAssertNil(state.takeSleep(id, now: 0))
        XCTAssertEqual(state.requestSleep(true), id)
        XCTAssertEqual(state.takeSleep(id, now: 1), true)
        XCTAssertNil(state.takeSleep(id, now: 1))
        XCTAssertEqual(state.requestSleep(false), id)
        XCTAssertNil(state.requestSleep(true))
        XCTAssertNil(state.requestSleep(false))
        XCTAssertEqual(state.takeSleep(id, now: 2), false)
        XCTAssertEqual(state.requestSleep(true), id)
        XCTAssertNotNil(stopOwner(&state))
        XCTAssertNil(state.takeSleep(id, now: 3))
        XCTAssertEqual(state.drained(id).count, 1)
        let next = try connect(&state)
        XCTAssertEqual(state.requestSleep(true), next)
        XCTAssertNil(state.takeSleep(id, now: 4))
        XCTAssertEqual(state.takeSleep(next, now: 4), true)
    }

    func testIdleSamplingAndPressureReleaseScratchWithoutChangingCounters() throws {
        var state = PacketLifecycle()
        let id = try connect(&state)
        let packets = [Data](repeating: Data(repeating: 1, count: 32_768), count: 2)
        var scratch = try XCTUnwrap(state.takeUplink(id))
        let sent = scratch.feed(packets, single: { _ in -1 }, batch: { data, _ in Int32(data.count) })
        XCTAssertEqual(state.record(id, sent: sent, returning: scratch, now: 0), .counted)
        state.sampled(id, now: 19_999_999_999)
        scratch = try XCTUnwrap(state.takeUplink(id))
        XCTAssertEqual(scratch.capacity, 65_536)
        // Directly borrowed singletons do not extend the lifetime of the old batch.
        _ = scratch.feed([Data([1])], single: { _ in 1 }, batch: { _, _ in -1 })
        _ = state.record(id, sent: 1, returning: scratch, now: 19_999_999_999)
        state.sampled(id, now: 20_000_000_000)
        scratch = try XCTUnwrap(state.takeUplink(id))
        XCTAssertEqual(scratch.capacity, 0)
        _ = scratch.feed(packets, single: { _ in -1 }, batch: { data, _ in Int32(data.count) })
        state.releaseScratch()
        XCTAssertEqual(scratch.capacity, 65_536)
        _ = state.record(id, sent: sent, returning: scratch, now: 21_000_000_000)
        XCTAssertEqual(state.takeUplink(id)?.capacity, 0)
        _ = state.record(id, returning: scratch, now: 22_000_000_000)
        state.releaseScratch()
        XCTAssertEqual(state.takeUplink(id)?.capacity, 0)
        XCTAssertEqual(state.sent, 131_073)
    }

    func testInvalidTransitionsCannotLoseOrRepeatStart() throws {
        var state = PacketLifecycle()
        let id = try reserve(&state)
        XCTAssertTrue(state.isStarting(id))
        XCTAssertFalse(state.isRunning(id))
        XCTAssertNil(state.ready(id))
        XCTAssertNil(state.reserve({ _ in }, footprint: 900))
        XCTAssertNil(state.coreStarted(id + 1, footprint: 90))
        XCTAssertEqual(state.coreStarted(id, footprint: 20), false)
        XCTAssertNil(state.coreStarted(id, footprint: 30))
        XCTAssertTrue(state.isRunning(id))
        XCTAssertTrue(state.isStarting(id))
        XCTAssertNotNil(state.ready(id))
        XCTAssertFalse(state.isStarting(id))
        XCTAssertNil(state.ready(id))
        XCTAssertNil(state.reserve({ _ in }, footprint: 100))
        XCTAssertEqual(state.highWater, 20)
    }

    func testStopBeforeCoreReturnsCancelsPendingStartAndWaitsForDrain() throws {
        var state = PacketLifecycle()
        let id = try reserve(&state)
        let teardown = try XCTUnwrap(stopOwner(&state))
        XCTAssertNotNil(teardown.pending)
        XCTAssertTrue(teardown.cancelStart)
        XCTAssertFalse(teardown.stopCore)
        XCTAssertNil(state.coreStarted(id, footprint: 123))
        XCTAssertNil(state.ready(id))
        XCTAssertNil(state.fail(id))
        XCTAssertNil(stopOwner(&state))
        XCTAssertNil(state.reserve({ _ in }, footprint: 0))
        XCTAssertTrue(state.drained(id + 1).isEmpty)
        XCTAssertEqual(state.drained(id).count, 2)
        XCTAssertTrue(state.drained(id).isEmpty)
        let next = try connect(&state)
        XCTAssertNotEqual(id, next)
        XCTAssertNil(state.fail(id))
        XCTAssertTrue(state.isRunning(next))
    }

    func testStopDuringSettingsOwnsCoreAndStartExactlyOnce() throws {
        var state = PacketLifecycle()
        let id = try reserve(&state)
        XCTAssertEqual(state.coreStarted(id, footprint: 0), false)
        let owner = try XCTUnwrap(stopOwner(&state))
        XCTAssertTrue(owner.stopCore)
        XCTAssertNotNil(owner.pending)
        XCTAssertNil(state.ready(id))
        XCTAssertNil(state.fail(id))
        XCTAssertNil(stopOwner(&state))
        XCTAssertNil(state.requestSleep(true))
        XCTAssertFalse(state.isRunning(id))
        XCTAssertEqual(state.drained(id).count, 2)
    }

    func testFailedLaunchAndFailedSettingsHaveDifferentCleanupObligations() throws {
        for started in [false, true] {
            var state = PacketLifecycle()
            let id = try reserve(&state)
            if started { XCTAssertEqual(state.coreStarted(id, footprint: 0), false) }
            let failure = try XCTUnwrap(state.fail(id))
            XCTAssertNotNil(failure.pending)
            XCTAssertEqual(failure.stopCore, started)
            XCTAssertNil(state.fail(id))
            XCTAssertNil(state.ready(id))
            XCTAssertNil(state.reserve({ _ in }, footprint: 0))
            state.finishReporting(id)
            XCTAssertNotEqual(try reserve(&state), id)
        }
    }

    func testOutputFailureCannotCancelAReplacementDuringReporting() throws {
        var state = PacketLifecycle()
        let id = try connect(&state)
        let failure = try XCTUnwrap(state.fail(id))
        XCTAssertTrue(failure.stopCore)
        XCTAssertNil(failure.pending)
        XCTAssertFalse(state.isRunning(id))
        XCTAssertTrue(state.isReporting(id))
        XCTAssertNil(state.reserve({ _ in }, footprint: 0))
        let stop = try XCTUnwrap(stopOwner(&state))
        XCTAssertFalse(stop.cancelStart)
        XCTAssertFalse(stop.stopCore)
        XCTAssertFalse(state.isReporting(id))
        state.finishReporting(id)
        XCTAssertNil(state.reserve({ _ in }, footprint: 0))
        XCTAssertEqual(state.drained(id).count, 1)
        let next = try connect(&state)
        state.finishReporting(id)
        XCTAssertFalse(state.isReporting(id))
        XCTAssertTrue(state.isRunning(next))
    }

    func testSleepBeforeActivationIsInheritedAndRepeatedRequestsAreIgnored() throws {
        var state = PacketLifecycle()
        XCTAssertNil(state.requestSleep(true))
        let id = try reserve(&state)
        XCTAssertNil(state.requestSleep(true))
        XCTAssertNil(state.requestSleep(false))
        XCTAssertNil(state.requestSleep(true))
        XCTAssertEqual(state.coreStarted(id, footprint: 12), true)
        XCTAssertNil(state.requestSleep(true))
        XCTAssertEqual(state.requestSleep(false), id)
        XCTAssertEqual(state.takeSleep(id, now: 1), false)
        XCTAssertNotNil(state.ready(id))
        XCTAssertNil(state.requestSleep(false))
        XCTAssertEqual(state.requestSleep(true), id)
        XCTAssertNotNil(stopOwner(&state))
        XCTAssertNil(state.requestSleep(false))
        XCTAssertEqual(state.drained(id).count, 1)
        _ = try connect(&state)
    }

    func testTrafficSharesOnePendingCheckAndCountsOnlyAcceptedBytes() throws {
        var state = PacketLifecycle()
        let id = try connect(&state)
        state.sampled(id, now: 0)
        XCTAssertEqual(state.record(id, sent: 30, now: 1), .counted)
        XCTAssertEqual(state.record(id, received: 10, now: 1_999_999_999), .counted)
        XCTAssertEqual(state.record(id, received: 20, now: 2_000_000_000), .checkBudget)
        XCTAssertEqual(state.record(id, sent: 5, now: 12_000_000_000), .counted)
        state.sampled(id, now: 13_000_000_000)
        XCTAssertEqual(state.record(id, sent: 1, now: 14_000_000_000), .counted)
        XCTAssertEqual(state.record(id, sent: 2, now: 15_000_000_000), .checkBudget)
        XCTAssertEqual(state.snapshot(current: 10, peak: 15), [38, 30, 10, 20, 15])
        XCTAssertEqual(state.snapshot(current: 11, peak: 85), [38, 30, 11, 85, 85])
        XCTAssertNotNil(stopOwner(&state))
        XCTAssertEqual(state.record(id, sent: 50, now: 20_000_000_000), .inactive)
        XCTAssertEqual(state.drained(id).count, 1)
        let next = try connect(&state)
        state.sampled(next, now: 0)
        state.sampled(id, now: 20_000_000_000)
        XCTAssertEqual(state.record(next, sent: 1, now: 2_000_000_000), .checkBudget)
        XCTAssertEqual(state.snapshot(current: 10, peak: 15), [1, 0, 10, 20, 15])
    }

    func testUplinkCapacityFollowsTheSessionAndCannotLeakAcrossGenerations() throws {
        var state = PacketLifecycle()
        let id = try connect(&state)
        var staging = try XCTUnwrap(state.takeUplink(id))
        XCTAssertNil(state.takeUplink(id))
        let pair = [Data(repeating: 1, count: 32_768), Data(repeating: 2, count: 32_768)]
        let sent = staging.feed(pair, single: { _ in -1 }, batch: { data, _ in Int32(data.count) })
        XCTAssertEqual(sent, 65_536)
        XCTAssertEqual(state.record(id, sent: sent, returning: staging, now: 0), .counted)
        XCTAssertEqual(state.takeUplink(id)?.capacity, 65_536)
        XCTAssertNotNil(stopOwner(&state))
        XCTAssertEqual(state.drained(id).count, 1)
        let next = try connect(&state)
        XCTAssertEqual(state.record(id, sent: sent, returning: staging, now: 0), .inactive)
        XCTAssertNil(state.takeUplink(id))
        XCTAssertEqual(state.takeUplink(next)?.capacity, 0)
        XCTAssertEqual(state.sent, 0)
    }
}

final class PacketMemoryPolicyTests: XCTestCase {
    func testLocalSpikeDoesNotFreezeGCAllowanceAfterRecovery() {
        var policy = PacketMemoryPolicy()
        XCTAssertEqual(policy.evaluate(bytes: 32_473_088, at: 0), .emergency(report: true))
        XCTAssertNil(policy.evaluate(bytes: 30_851_856, at: 2))
        XCTAssertFalse(policy.holdingPressure(at: 2))
        XCTAssertTrue(policy.restrictFlows)
        // A system warning must take effect even if cleanup is rate-limited.
        XCTAssertNil(policy.evaluate(bytes: 30_851_856, at: 3, signal: .warning))
        _ = policy.evaluate(bytes: 32_500_000, at: 6)
        XCTAssertTrue(policy.holdingPressure(at: 12.9))
        XCTAssertFalse(policy.holdingPressure(at: 13))
    }

    func testRecoveryRearmsEmergencyEvenDuringThePreviousCooldown() {
        var policy = PacketMemoryPolicy()
        XCTAssertEqual(policy.evaluate(bytes: 32_000_000, at: 0), .emergency(report: true))
        XCTAssertTrue(policy.constrained)
        XCTAssertEqual(policy.evaluate(bytes: 19_000_000, at: 10), .healthy(restoreBudget: true, heartbeat: true))
        XCTAssertFalse(policy.constrained)
        XCTAssertEqual(policy.evaluate(bytes: 32_000_000, at: 11), .emergency(report: true))
        XCTAssertTrue(policy.constrained)
        XCTAssertNil(policy.evaluate(bytes: 33_000_000, at: 12))
    }

    func testHeartbeatsRequireTrafficAndDoNotReleaseOnUnknownFootprint() {
        var policy = PacketMemoryPolicy()
        XCTAssertEqual(policy.evaluate(bytes: 8, at: 0), .healthy(restoreBudget: false, heartbeat: true))
        XCTAssertEqual(policy.evaluate(bytes: 24_000_000, at: 1), .limit(report: true))
        XCTAssertNil(policy.evaluate(bytes: 0, at: 12))
        XCTAssertNil(policy.evaluate(bytes: 20_000_000, at: 14))
        XCTAssertTrue(policy.constrained)
        XCTAssertEqual(policy.evaluate(bytes: 19_999_999, at: 15), .healthy(restoreBudget: true, heartbeat: false))
        XCTAssertFalse(policy.constrained)
        XCTAssertNil(policy.evaluate(bytes: 15, at: 59.9))
        XCTAssertEqual(policy.evaluate(bytes: 15, at: 60), .healthy(restoreBudget: false, heartbeat: true))
    }

    func testWarningCriticalAndRepeatedTrimsKeepTheirIndependentIntervals() {
        var policy = PacketMemoryPolicy()
        XCTAssertEqual(policy.evaluate(bytes: 1, at: 0, signal: .warning), .limit(report: true))
        XCTAssertNil(policy.evaluate(bytes: 1, at: 1, signal: .warning))
        XCTAssertEqual(policy.evaluate(bytes: 10, at: 2, signal: .critical), .emergency(report: true))
        XCTAssertNil(policy.evaluate(bytes: 12, at: 11, signal: .critical))
        XCTAssertEqual(policy.evaluate(bytes: 10, at: 12, signal: .critical), .emergency(report: false))
        XCTAssertNil(policy.evaluate(bytes: 33_000_000, at: 31))
        XCTAssertEqual(policy.evaluate(bytes: 33_000_000, at: 32), .emergency(report: false))
        XCTAssertNil(policy.evaluate(bytes: 33_000_000, at: 76))
        XCTAssertEqual(policy.evaluate(bytes: 33_000_000, at: 77), .emergency(report: false))
    }

    func testThresholdDoesNotConsumeTheFirstSystemWarning() {
        var policy = PacketMemoryPolicy()
        XCTAssertEqual(policy.evaluate(bytes: 25_330_000, at: 0), .limit(report: true))
        XCTAssertFalse(policy.holdingPressure(at: 0))
        XCTAssertEqual(policy.evaluate(bytes: 25_330_000, at: 2, signal: .warning), .limit(report: false))
        XCTAssertTrue(policy.holdingPressure(at: 4))
        XCTAssertNil(policy.evaluate(bytes: 25_330_000, at: 8, signal: .warning))
        XCTAssertTrue(policy.holdingPressure(at: 17))
        XCTAssertFalse(policy.holdingPressure(at: 18))
    }

    func testStableWorkingSetCanRecoverFromEmergencyAboveTwentyMB() {
        var policy = PacketMemoryPolicy()
        XCTAssertEqual(policy.evaluate(bytes: 33_000_000, at: 0), .emergency(report: true))
        XCTAssertEqual(policy.evaluate(bytes: 22_500_000, at: 10), .healthy(restoreBudget: false, heartbeat: true))
        XCTAssertNil(policy.evaluate(bytes: 23_000_000, at: 20))
        XCTAssertNil(policy.evaluate(bytes: 0, at: 21))
        XCTAssertEqual(policy.evaluate(bytes: 22_500_000, at: 22), .healthy(restoreBudget: true, heartbeat: false))
        XCTAssertFalse(policy.constrained)
        XCTAssertEqual(policy.evaluate(bytes: 32_000_000, at: 23), .emergency(report: true))
    }

    func testStableRecoveryRestoresFlowsIndependentlyOfPressureReporting() {
        var policy = PacketMemoryPolicy()
        _ = policy.evaluate(bytes: 25_330_000, at: 0)
        XCTAssertFalse(policy.restrictFlows)
        _ = policy.evaluate(bytes: 33_000_000, at: 1)
        XCTAssertTrue(policy.restrictFlows)
        _ = policy.evaluate(bytes: 25_330_000, at: 3)
        _ = policy.evaluate(bytes: 26_000_000, at: 30)
        _ = policy.evaluate(bytes: 25_330_000, at: 32)
        _ = policy.evaluate(bytes: 25_330_000, at: 61)
        XCTAssertTrue(policy.restrictFlows)
        _ = policy.evaluate(bytes: 25_330_000, at: 62)
        XCTAssertFalse(policy.restrictFlows)
        XCTAssertTrue(policy.constrained)
        _ = policy.evaluate(bytes: 25_330_000, at: 63, signal: .warning)
        XCTAssertTrue(policy.restrictFlows)
    }

    func testLowPressureRequiresGrowthOrAPeriodicTrim() {
        var policy = PacketMemoryPolicy()
        XCTAssertEqual(policy.evaluate(bytes: 24_000_000, at: 0), .limit(report: true))
        XCTAssertNil(policy.evaluate(bytes: 25_999_999, at: 30))
        XCTAssertEqual(policy.evaluate(bytes: 26_000_000, at: 30), .limit(report: false))
        XCTAssertNil(policy.evaluate(bytes: 26_000_000, at: 89))
        XCTAssertEqual(policy.evaluate(bytes: 26_000_000, at: 90), .limit(report: false))
    }
}

final class PacketBatchTests: XCTestCase {
    func testSingletonBorrowsBytesAndInvalidLengthsCannotTrap() {
        var batch = PacketBatch()
        for invalid in [[], [Data()], [Data(repeating: 1, count: 65_536)]] {
            let sent = batch.feed(invalid, single: { _ in XCTFail(); return -1 },
                                  batch: { _, _ in XCTFail(); return -1 })
            XCTAssertEqual(sent, 0)
        }
        let packet = Data(repeating: 3, count: 65_535)
        let sent = batch.feed([packet], single: { bytes in Int32(bytes.count) },
                              batch: { _, _ in XCTFail(); return -1 })
        XCTAssertEqual(sent, 65_535)
        XCTAssertEqual(batch.capacity, 0)
    }

    func testBatchSplitsByBytesAndPacketCountPreservingOrderAndDataSlices() {
        var batch = PacketBatch()
        let packets = (0..<140).map { Data(repeating: UInt8($0), count: 60) }
        let large = Data(repeating: 200, count: 65_536)
        let mixed = packets + [Data(), large, large.dropFirst(1), Data([2])]
        var received = [Data]()
        var counts = [Int]()
        let sent = batch.feed(mixed, single: { packet in
            received.append(Data(packet))
            counts.append(1)
            return Int32(packet.count)
        }, batch: { data, sizes in
            XCTAssertLessThanOrEqual(data.count, 65_536)
            XCTAssertLessThanOrEqual(sizes.count, 64)
            counts.append(sizes.count)
            var cursor = 0
            for n in sizes {
                received.append(Data(data[cursor..<(cursor + Int(n))]))
                cursor += Int(n)
            }
            XCTAssertEqual(data.count, cursor)
            return Int32(cursor)
        })
        XCTAssertEqual(counts, [64, 64, 12, 2])
        XCTAssertEqual(received, packets + [large.dropFirst(1), Data([2])])
        XCTAssertEqual(sent, UInt64(140 * 60 + 65_536))
        XCTAssertLessThanOrEqual(batch.capacity, 65_536)
    }

    func testBackpressureAndClosedPortDoNotReplayOrOvercount() {
        var batch = PacketBatch()
        let packets = [Data](repeating: Data(repeating: 1, count: 1400), count: 140)
        var calls = 0
        let sent = batch.feed(packets, single: { _ in XCTFail(); return -1 }, batch: { _, _ in
            calls += 1
            return [0, 1400, -1, 1400][calls - 1]
        })
        XCTAssertEqual(calls, 3)
        XCTAssertEqual(sent, 1400)
    }
}

final class PacketDownlinkTests: XCTestCase {
    func testDelayedConsumerKeepsIndependentBytesAcrossBridgeRefills() {
        var output = PacketDownlink()
        var bridge = [UInt8](repeating: 0, count: 65_536)
        let lengths: [UInt16] = [1500, 60, 8192, 1024]
        var held: Data?
        var protocols: [NSNumber] = []
        for iteration in 0..<100 {
            var offset = 0
            for i in lengths.indices {
                let next = offset + Int(lengths[i])
                bridge.replaceSubrange(offset..<next, with: repeatElement(UInt8(iteration), count: Int(lengths[i])))
                bridge[offset] = (iteration + i).isMultiple(of: 2) ? 0x45 : 0x60
                offset = next
            }
            let accepted = output.deliver(bridge, lengths: lengths, count: lengths.count,
                                          active: { true }, pause: { XCTFail() }) { packets, kinds in
                XCTAssertEqual(packets.map(\.count), lengths.map(Int.init))
                XCTAssertTrue(packets.allSatisfy { $0.startIndex == 0 })
                XCTAssertEqual(packets[1].last, UInt8(iteration))
                XCTAssertEqual(kinds[1].intValue, iteration.isMultiple(of: 2) ? Int(AF_INET6) : Int(AF_INET))
                if iteration == 0 {
                    held = packets[1]
                    protocols = kinds
                }
                return true
            }
            XCTAssertEqual(accepted, UInt64(offset))
        }
        XCTAssertEqual(held, Data([0x60]) + Data(count: 59))
        XCTAssertEqual(protocols.map(\.intValue), [Int(AF_INET), Int(AF_INET6), Int(AF_INET), Int(AF_INET6)])
    }

    func testProtocolMaskTracksCountAndLastBitAndIgnoresStaleLengths() {
        var output = PacketDownlink()
        let lengths = [UInt16](repeating: 60, count: 32)
        var buffer = [UInt8](repeating: 0x45, count: 32 * 60)
        for count in [1, 32, 32, 31, 32, 1] {
            buffer[31 * 60] = buffer[31 * 60] == 0x45 ? 0x60 : 0x45
            let bytes = output.deliver(buffer, lengths: lengths, count: count,
                                       active: { true }, pause: { XCTFail() }) { packets, kinds in
                XCTAssertEqual(packets.count, count)
                XCTAssertEqual(kinds.count, count)
                for i in packets.indices {
                    let expected = buffer[i * 60] == 0x45 ? Int(AF_INET) : Int(AF_INET6)
                    XCTAssertEqual(kinds[i].intValue, expected)
                }
                return true
            }
            XCTAssertEqual(bytes, UInt64(count * 60))
        }
    }

    func testRetryPreservesPayloadAndAccountsAcceptedBytesOnly() {
        var output = PacketDownlink()
        let bridge: [UInt8] = [0x45, 1, 2, 0x60, 3]
        for succeeds in [true, false] {
            var writes = 0
            var pauses = 0
            let bytes = output.deliver(bridge, lengths: [3, 2], count: 2,
                                       active: { true }, pause: { pauses += 1 }) { packets, families in
                XCTAssertEqual(packets, [Data([0x45, 1, 2]), Data([0x60, 3])])
                XCTAssertEqual(families.map(\.intValue), [Int(AF_INET), Int(AF_INET6)])
                writes += 1
                return writes == 2 && succeeds
            }
            XCTAssertEqual(writes, 2)
            XCTAssertEqual(pauses, 1)
            XCTAssertEqual(bytes, succeeds ? 5 : 0)
        }
    }

    func testStoppingDuringBackpressureDoesNotRetryOrRecordTheOldStream() {
        var output = PacketDownlink()
        var running = true
        var writes = 0
        let sent = output.deliver([0x45], lengths: [1], count: 1,
                                  active: { running }, pause: { running = false }) { _, _ in
            writes += 1
            return false
        }
        XCTAssertNil(sent)
        XCTAssertEqual(writes, 1)
        XCTAssertNil(output.deliver([0x45], lengths: [1], count: 1, active: { false },
                                    pause: { XCTFail() }, write: { _, _ in XCTFail(); return false }))
    }

    func testInvalidLengthsNeverPublishAPartialFrameOrPolluteTheNextRead() {
        var output = PacketDownlink()
        let invalid: [([UInt16], Int)] = [([], 0), ([1], 2), ([1, 0], 2), ([1, 2], 2),
                                           ([UInt16](repeating: 1, count: 33), 33)]
        for (lengths, count) in invalid {
            XCTAssertNil(output.deliver([0x45, 0x60], lengths: lengths, count: count, active: { true },
                                        pause: { XCTFail() }, write: { _, _ in XCTFail(); return false }))
        }
        XCTAssertEqual(output.deliver([0x60], lengths: [1], count: 1, active: { true }, pause: { XCTFail() }) {
            packets, kinds in
            XCTAssertEqual(packets, [Data([0x60])])
            XCTAssertEqual(kinds.map(\.intValue), [Int(AF_INET6)])
            return true
        }, 1)
    }
}

final class HistoryPageTests: XCTestCase {
    func testBoundedAndStrictlyDecreasingCursors() {
        let page = TunnelHistoryPage(Data("100\n2026-12-20T12:00:00.000Z core timeout\n".utf8), before: 101)
        XCTAssertEqual(page?.next, 100)
        XCTAssertTrue(page?.body.hasSuffix("core timeout\n") == true)
        XCTAssertEqual(TunnelHistoryPage(Data("0\n".utf8), before: 0)?.next, 0)
        for text in ["", "100\n", "200\n", "0\ntruncated", "[1,2,3]\n", "0\n" + String(repeating: "a", count: 65599) + "\n"] {
            XCTAssertNil(TunnelHistoryPage(Data(text.utf8), before: 100))
        }
    }
}

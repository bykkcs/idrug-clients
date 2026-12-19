import XCTest

final class PhysicalPathTests: XCTestCase {
    private typealias Sample = PhysicalPathPolicy.Sample
    private let gateway: [UInt8] = [192, 168, 0, 1]
    private let prefix: UInt64 = 0x2001_0db8_0010_0012
    private let cellular = Sample.online(PhysicalLink(name: "pdp_ip0", ipv4: [0x0a00_0001]))
    private var wifi: Sample { .online(PhysicalLink(name: "en0", ipv4: [0xc0a8_0002], gateways: [gateway])) }

    func testInitialOnlinePathIsSilentAndAnEarlyHandoverSurvivesStartup() {
        var policy = PhysicalPathPolicy(isWire: true)
        policy.observe(wifi, at: 0)
        XCTAssertNil(policy.deadline)
        policy.observe(cellular, at: 40)
        // The lifecycle queue is occupied by core startup and applying settings.
        XCTAssertEqual(policy.confirm(cellular, at: 2_000), true)
        XCTAssertNil(policy.confirm(cellular, at: 2_001))
        policy.observe(cellular, at: 2_002)
        XCTAssertNil(policy.deadline)
    }

    func testOfflineLaunchAndRecoveryNeedExactlyOneNotificationEach() {
        var policy = PhysicalPathPolicy(isWire: true)
        policy.observe(.offline, at: 100)
        policy.observe(.offline, at: 200)
        XCTAssertNil(policy.confirm(.offline, at: 449))
        XCTAssertEqual(policy.confirm(.offline, at: 450), false)
        policy.observe(.offline, at: 500)
        XCTAssertNil(policy.deadline)
        policy.observe(cellular, at: 700)
        policy.observe(wifi, at: 900)
        XCTAssertEqual(policy.confirm(wifi, at: 1_050), true)
        XCTAssertNil(policy.deadline)
    }

    func testShortOutageOrDetourBackToSameWiFiDoesNotDiscardLiveSockets() {
        var policy = PhysicalPathPolicy(isWire: true)
        policy.observe(wifi, at: 0)
        for (index, sample) in [Sample.offline, cellular, .indeterminate].enumerated() {
            let time = 1_000 * (index + 1)
            policy.observe(sample, at: time)
            policy.observe(wifi, at: time + 349)
            XCTAssertNil(policy.deadline)
            XCTAssertNil(policy.confirm(wifi, at: time + 350))
        }
    }

    func testIPv4LeaseAndGatewayCanChangeIndependentlyOnEn0() {
        var policy = PhysicalPathPolicy(isWire: true)
        policy.observe(wifi, at: 0)
        let lease = Sample.online(PhysicalLink(name: "en0", ipv4: [0xc0a8_002a], gateways: [gateway]))
        policy.observe(lease, at: 10)
        XCTAssertEqual(policy.confirm(lease, at: 360), true)
        let router = Sample.online(PhysicalLink(name: "en0", ipv4: [0xc0a8_002a], gateways: [[192, 168, 0, 254]]))
        policy.observe(router, at: 500)
        XCTAssertEqual(policy.confirm(router, at: 850), true)
        policy.observe(router, at: 900)
        XCTAssertNil(policy.deadline)
    }

    func testLearningMissingInformationAndTransientAliasDoNotTriggerRecovery() {
        var policy = PhysicalPathPolicy(isWire: true)
        let incomplete = Sample.online(PhysicalLink(name: "en0"))
        policy.observe(incomplete, at: 0)
        policy.observe(wifi, at: 10)
        policy.observe(.online(PhysicalLink(name: "en0", ipv4: [0xc0a8_0002, 0xc0a8_0003])), at: 20)
        policy.observe(incomplete, at: 30)
        policy.observe(wifi, at: 40)
        XCTAssertNil(policy.deadline)
        let changed = Sample.online(PhysicalLink(name: "en0", ipv4: [0xc0a8_0003]))
        policy.observe(changed, at: 50)
        XCTAssertEqual(policy.confirm(changed, at: 400), true)
    }

    func testIPv6OnlyAnd464XLATRecognizeGlobalPrefixChange() {
        for addresses: Set<UInt32> in [[], [0xc000_0004]] {
            var policy = PhysicalPathPolicy(isWire: true)
            let start = PhysicalLink(name: "pdp_ip0", ipv4: addresses, prefixes: [prefix, 0xfe80_0000_0000_0000])
            let local = PhysicalLink(name: "pdp_ip0", ipv4: addresses, prefixes: [prefix, 0xfd71_6472_7567_0000])
            let next = Sample.online(PhysicalLink(name: "pdp_ip0", ipv4: addresses, prefixes: [prefix + 1]))
            policy.observe(.online(start), at: 0)
            policy.observe(.online(local), at: 20)
            XCTAssertNil(policy.deadline)
            policy.observe(next, at: 100)
            XCTAssertEqual(policy.confirm(next, at: 450), true)
        }
    }

    func testDualStackIgnoresIPv6AddressChurn() {
        var policy = PhysicalPathPolicy(isWire: true)
        policy.observe(wifi, at: 0)
        for index in 1...32 {
            policy.observe(.online(PhysicalLink(name: "en0", ipv4: [0xc0a8_0002],
                                                prefixes: [prefix + UInt64(index)])), at: index * 400)
            XCTAssertNil(policy.deadline)
        }
    }

    func testVirtualInterfacesAreNotPhysicalEvidence() {
        for name in ["utun5", "ipsec0", "awdl0", "llw0", "p2p0", "lo0", ""] {
            XCTAssertFalse(PhysicalLink.permitsInterface(name))
        }
        for name in ["en0", "en3", "pdp_ip0"] {
            XCTAssertTrue(PhysicalLink.permitsInterface(name))
        }
        var policy = PhysicalPathPolicy(isWire: true)
        policy.observe(wifi, at: 0)
        policy.observe(.offline, at: 10)
        XCTAssertNil(policy.confirm(.indeterminate, at: 360))
        XCTAssertNil(policy.deadline)
    }

    func testBurstOfDifferentOnlinePathsHasFiniteDeadline() {
        for isWire in [true, false] {
            var policy = PhysicalPathPolicy(isWire: isWire)
            policy.observe(wifi, at: 0)
            for time in stride(from: 100, through: 1_500, by: 100) {
                let next = PhysicalLink(name: "pdp_ip0", ipv4: [UInt32(0x0a00_0000 + time)])
                policy.observe(.online(next), at: time)
            }
            XCTAssertEqual(policy.deadline, 1_600)
            XCTAssertNil(policy.confirm(cellular, at: 1_599))
            XCTAssertEqual(policy.confirm(cellular, at: 1_600), true)
            XCTAssertNil(policy.deadline)
        }
    }

    func testDualStackGatewayChangesUseIPv4Identity() {
        var policy = PhysicalPathPolicy(isWire: false)
        func path(_ v4: [UInt8], _ v6: UInt8) -> Sample {
            let router: [UInt8] = [0xfe, 0x80] + Array(repeating: 0, count: 13) + [v6]
            return .online(PhysicalLink(name: "en0", ipv4: [0xc0a8_0002], gateways: [v4, router]))
        }
        policy.observe(path(gateway, 1), at: 0)
        policy.observe(path(gateway, 2), at: 100)
        XCTAssertNil(policy.deadline)
        let changed = path([192, 168, 0, 254], 2)
        policy.observe(changed, at: 200)
        XCTAssertEqual(policy.deadline, 900)
        XCTAssertEqual(policy.confirm(changed, at: 900), true)
        XCTAssertNil(policy.deadline)
    }

    func testIPv6OnlyUsesIPv6GatewayEvenWithCLAT() {
        var policy = PhysicalPathPolicy(isWire: false)
        func path(_ last: UInt8) -> Sample {
            let router: [UInt8] = [0xfe, 0x80] + Array(repeating: 0, count: 13) + [last]
            return .online(PhysicalLink(name: "pdp_ip0", ipv4: [0xc000_0004],
                                        gateways: [gateway, router], prefixes: [prefix]))
        }
        policy.observe(path(1), at: 0)
        policy.observe(path(2), at: 1)
        XCTAssertEqual(policy.confirm(path(2), at: 701), true)
    }

    func testMissingInterfaceAddressesDoNotEraseKnownIPv4Gateway() {
        var policy = PhysicalPathPolicy(isWire: false)
        policy.observe(.online(PhysicalLink(name: "en0", gateways: [gateway])), at: 0)
        policy.observe(.online(PhysicalLink(name: "en0")), at: 100)
        XCTAssertNil(policy.deadline)
        let changed = Sample.online(PhysicalLink(name: "en0", gateways: [[192, 168, 0, 254]]))
        policy.observe(changed, at: 200)
        XCTAssertEqual(policy.confirm(changed, at: 900), true)
    }

    func testXraySuppressesHalfSecondFlapsAndConfirmsOneSustainedHandover() {
        var policy = PhysicalPathPolicy(isWire: false)
        policy.observe(wifi, at: 0)
        for (index, sample) in [cellular, wifi, cellular, wifi].enumerated() {
            let time = (index + 1) * 500
            policy.observe(sample, at: time)
            XCTAssertNil(policy.confirm(sample, at: time + 499))
        }
        XCTAssertNil(policy.deadline)
        policy.observe(cellular, at: 2_500)
        policy.observe(cellular, at: 2_999)
        XCTAssertNil(policy.confirm(cellular, at: 3_199))
        XCTAssertEqual(policy.confirm(cellular, at: 3_200), true)
        XCTAssertNil(policy.deadline)
    }

    func testWireHandoverAndBothCoresLossAndRecoveryKeep350Milliseconds() {
        for isWire in [true, false] {
            var policy = PhysicalPathPolicy(isWire: isWire)
            policy.observe(wifi, at: 0)
            policy.observe(cellular, at: 1)
            XCTAssertNil(policy.confirm(cellular, at: 350))
            XCTAssertEqual(policy.confirm(cellular, at: 351), isWire ? true : nil)
            policy.observe(.offline, at: 400)
            XCTAssertNil(policy.confirm(.offline, at: 749))
            XCTAssertEqual(policy.confirm(.offline, at: 750), false)
            policy.observe(wifi, at: 800)
            policy.observe(cellular, at: 1_000)
            XCTAssertNil(policy.confirm(cellular, at: 1_149))
            XCTAssertEqual(policy.confirm(cellular, at: 1_150), true)
        }
    }

    func testSameMillisecondReplacementInvalidatesInFlightCheck() throws {
        var policy = PhysicalPathPolicy(isWire: false)
        policy.observe(wifi, at: 0)
        policy.observe(cellular, at: 100)
        let first = try XCTUnwrap(policy.confirmation)
        policy.observe(wifi, at: 100)
        policy.observe(cellular, at: 100)
        let second = try XCTUnwrap(policy.confirmation)
        XCTAssertEqual(first.deadline, second.deadline)
        XCTAssertNotEqual(first, second)
        // A path callback queued behind a live snapshot is still processed
        // even if its capture began in the same millisecond.
        XCTAssertEqual(policy.confirm(cellular, at: second.deadline), true)
        policy.observe(.offline, at: second.deadline)
        XCTAssertEqual(policy.confirm(.offline, at: second.deadline + 350), false)
        XCTAssertNil(policy.deadline)
    }

    func testStaleCallbacksAndRevalidationAfterRecovery() {
        var policy = PhysicalPathPolicy(isWire: true)
        policy.observe(wifi, at: 0)
        policy.observe(cellular, at: 100)
        policy.observe(.offline, at: 70)
        XCTAssertEqual(policy.deadline, 450)
        // The callback said LTE but the live route has already returned to Wi-Fi.
        XCTAssertNil(policy.confirm(wifi, at: 450))
        policy.observe(cellular, at: 400)
        XCTAssertNil(policy.deadline)
    }

    func testLastMinuteOutageDoesNotDeliverStaleUpOrSkipDownDebounce() {
        var policy = PhysicalPathPolicy(isWire: true)
        policy.observe(wifi, at: 0)
        policy.observe(cellular, at: 100)
        XCTAssertNil(policy.confirm(.offline, at: 450))
        XCTAssertEqual(policy.deadline, 800)
        XCTAssertEqual(policy.confirm(.offline, at: 800), false)
        policy.observe(wifi, at: 1_000)
        XCTAssertEqual(policy.confirm(wifi, at: 1_350), true)
    }
}

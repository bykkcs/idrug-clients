package tun

import (
	"sync/atomic"
	"testing"
	"testing/synctest"

	"github.com/xtls/xray-core/common/buf"
	"github.com/xtls/xray-core/common/net"
)

func mobileTestDatagram(h *udpConnectionHandler, index int, port net.Port) {
	src := net.UDPDestination(net.LocalHostIP, net.Port(10000+index))
	dst := net.UDPDestination(net.ParseAddress("192.0.2.1"), port)
	h.HandlePacket(src, dst, buf.FromBytes([]byte{0, 0, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0}))
}

// Keep callbacks alive even after the flow disappears from the source map.
func TestMobileUDPAdmission(t *testing.T) {
	for _, test := range []struct {
		name             string
		retire, pressure bool
	}{
		{"AtCapacity", false, false},
		{"RetiredButRunning", true, false},
		{"LoweredLimit", false, true},
	} {
		t.Run(test.name, func(t *testing.T) {
			defer SetMobilePressure(mobilePressure.Load())
			SetMobilePressure(false)
			before := mobileUDPBytes.Load()
			synctest.Test(t, func(t *testing.T) {
				done := make(chan struct{})
				defer close(done)
				var starts atomic.Int32
				h := newUdpConnectionHandler(func(c net.Conn, _ net.Destination) {
					starts.Add(1)
					if test.retire {
						_ = c.Close()
					}
					<-done
					_ = c.Close()
				}, nil)
				for i := 0; i < mobileMaxUDPFlows; i++ {
					mobileTestDatagram(h, i, 53)
				}
				synctest.Wait()
				SetMobilePressure(test.pressure)
				mobileTestDatagram(h, mobileMaxUDPFlows, 53)
				synctest.Wait()
				_, udp := FlowCounts()
				if got := starts.Load(); got != mobileMaxUDPFlows || udp != mobileMaxUDPFlows {
					t.Fatalf("started=%d live=%d limit=%d", got, udp, mobileMaxUDPFlows)
				}
			})
			if _, udp := FlowCounts(); udp != 0 || mobileUDPBytes.Load() != before {
				t.Fatalf("after drain: live=%d bytes=%d", udp, mobileUDPBytes.Load()-before)
			}
		})
	}
}

func TestMobileUDPDNSReserve(t *testing.T) {
	defer SetMobilePressure(mobilePressure.Load())
	for _, pressure := range []bool{false, true} {
		SetMobilePressure(pressure)
		limit := mobileUDPCap()
		synctest.Test(t, func(t *testing.T) {
			done := make(chan struct{})
			defer close(done)
			var ordinary, dns atomic.Int32
			h := newUdpConnectionHandler(func(c net.Conn, dst net.Destination) {
				if dst.Port == 53 {
					dns.Add(1)
				} else {
					ordinary.Add(1)
				}
				<-done
				_ = c.Close()
			}, nil)
			for i := 0; i < limit; i++ {
				mobileTestDatagram(h, i, 443)
			}
			for i := 0; i < mobileDNSHotFlows; i++ {
				mobileTestDatagram(h, limit+i, 53)
			}
			synctest.Wait()
			if int(ordinary.Load()) != limit-mobileDNSHotFlows || dns.Load() != mobileDNSHotFlows {
				t.Fatalf("ordinary=%d DNS=%d limit=%d", ordinary.Load(), dns.Load(), limit)
			}
		})
	}
}

func TestMobileUDPRejectedPacketReleasesSlot(t *testing.T) {
	if !reserveUDP(mobileUDPBudget-128, true) {
		t.Fatal("cannot simulate full budget")
	}
	defer releaseUDP(mobileUDPBudget - 128)
	h := newUdpConnectionHandler(nil, nil)
	mobileTestDatagram(h, 0, 443)
	if _, udp := FlowCounts(); udp != 0 || len(h.udpConns) != 0 {
		t.Fatalf("rejected first packet retained a slot: %d", udp)
	}
}

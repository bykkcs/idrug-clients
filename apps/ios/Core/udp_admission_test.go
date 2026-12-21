package tun

import (
	"sync"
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

func checkUDPRejections(t *testing.T, p *PacketPort, want [4]uint64) {
	t.Helper()
	ad, ao, qd, qo := p.UDPRejections()
	if got := [4]uint64{ad, ao, qd, qo}; got != want {
		t.Fatalf("admission DNS/other, queue DNS/other = %v, want %v", got, want)
	}
	if in, out, short := p.QueueDrops(); in|out|short != 0 {
		t.Fatalf("UDP rejection counted as FIFO overflow: %d %d %d", in, out, short)
	}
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
				h.mobilePort = &PacketPort{}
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
				checkUDPRejections(t, h.mobilePort, [4]uint64{1, 0, 0, 0})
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
			h.mobilePort = &PacketPort{}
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
			checkUDPRejections(t, h.mobilePort, [4]uint64{0, mobileDNSHotFlows, 0, 0})
		})
	}
}

func TestMobileUDPRejectedPacketReleasesSlot(t *testing.T) {
	if !reserveUDP(mobileUDPBudget-128, true) {
		t.Fatal("cannot simulate full budget")
	}
	defer releaseUDP(mobileUDPBudget - 128)
	h := newUdpConnectionHandler(nil, nil)
	h.mobilePort = &PacketPort{}
	mobileTestDatagram(h, 0, 443)
	mobileTestDatagram(h, 1, 53)
	checkUDPRejections(t, h.mobilePort, [4]uint64{0, 0, 1, 1})
	if _, udp := FlowCounts(); udp != 0 || len(h.udpConns) != 0 {
		t.Fatalf("rejected first packet retained a slot: %d", udp)
	}
}

func TestMobileUDPQueueRejections(t *testing.T) {
	// A single full-cone source switches destinations. DNS attribution must
	// follow the current packet even if the flow was created for port 443.
	p := &PacketPort{}
	st, err := NewStack(t.Context(), StackOptions{Tun: p, MTU: 1400}, handler(func(net.Conn, net.Destination) {}))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	h := st.(*stack).udp
	src := net.UDPDestination(net.LocalHostIP, 10000)
	dst := net.UDPDestination(net.ParseAddress("192.0.2.1"), 443)
	q := newPacketQueue(1)
	h.udpConns[src] = &udpConn{handler: h, queue: q, src: src, dst: dst}
	mobileTestDatagram(h, 0, 443)
	checkUDPRejections(t, p, [4]uint64{})
	// Xray's process-wide debug logger outlives queue overflow events.
	// Wait for our own writers, not the logger's background goroutine.
	var writes sync.WaitGroup
	for range 16 {
		writes.Go(func() { mobileTestDatagram(h, 0, 53) })
		writes.Go(func() { mobileTestDatagram(h, 0, 443) })
	}
	writes.Wait()
	checkUDPRejections(t, p, [4]uint64{0, 0, 16, 16})
	checkUDPRejections(t, &PacketPort{}, [4]uint64{})
	if len(q.items) != 1 || q.items[0].UDP.Port != 443 {
		t.Fatal("a rejected datagram displaced the queued packet")
	}
}

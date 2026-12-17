package tun

import (
	"sync"
	"testing"

	"github.com/xtls/xray-core/common/buf"
	"github.com/xtls/xray-core/common/net"
)

func TestMobileUDPBudget(t *testing.T) {
	before := mobileUDPBytes.Load()
	queues := make([]*packetQueue, 64)
	var accepted int
	for i := range queues {
		q := newPacketQueue(udpQueueLimit)
		queues[i] = q
		for j := 0; j < 256; j++ {
			b := buf.NewWithSize(1400)
			b.WriteByte(byte(j))
			if !q.push(b) {
				b.Release()
				break
			}
			accepted++
		}
	}
	held := mobileUDPBytes.Load()
	if held > mobileUDPBudget || held < mobileUDPBudget-mobileUDPReserve-4096 {
		t.Fatalf("unexpected accounting %d", held)
	}
	for i, q := range queues {
		if len(q.items) == 0 {
			t.Fatalf("flow %d starved despite reserved space", i)
		}
		b, ok := q.pop()
		if !ok || b.Byte(0) != 0 {
			t.Fatalf("flow %d lost FIFO order", i)
		}
		b.Release()
		q.discard()
		q.discard()
	}
	if got := mobileUDPBytes.Load(); got != before {
		t.Fatalf("leaked UDP reservations: %d", got-before)
	}
	t.Logf("64 stalled flows: accepted=%d peak charged bytes=%d released=%d", accepted, held, held-before)
}

func TestMobileUDPBudgetConcurrent(t *testing.T) {
	before := mobileUDPBytes.Load()
	var group sync.WaitGroup
	for i := 0; i < 64; i++ {
		q := newPacketQueue(udpQueueLimit)
		group.Add(2)
		go func() {
			defer group.Done()
			defer q.discard()
			for j := 0; j < 256; j++ {
				b := buf.NewWithSize(1400)
				if !q.push(b) {
					b.Release()
				}
			}
		}()
		go func() {
			defer group.Done()
			for {
				b, ok := q.pop()
				if !ok {
					return
				}
				b.Release()
			}
		}()
	}
	group.Wait()
	if got := mobileUDPBytes.Load(); got != before {
		t.Fatalf("reservation imbalance: %d", got-before)
	}
}

func TestMobileDNSRetirement(t *testing.T) {
	src := net.UDPDestination(net.ParseAddress("198.18.0.1"), 32001)
	dst := net.UDPDestination(net.ParseAddress("192.0.2.1"), 53)
	for _, reuse := range []bool{false, true} {
		h := newUdpConnectionHandler(nil, nil)
		c := &udpConn{handler: h, src: src, dst: dst, queue: newPacketQueue(udpQueueLimit)}
		h.udpConns[src] = c
		query := []byte{0, 0, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0}
		c.trackDNS(buf.FromBytes(query), mobileDNSHotFlows-1)
		if c.singleDNS.Load() != 0 {
			t.Fatal("hot flow armed")
		}
		c.trackDNS(buf.FromBytes(query), mobileDNSHotFlows)
		c.retireAnsweredDNS(query)
		response := []byte{0, 1, 129, 0, 0, 1, 0, 0, 0, 0, 0, 0}
		c.retireAnsweredDNS(response)
		if h.udpConns[src] != c {
			t.Fatal("retired on non-reply or unmatched id")
		}
		if reuse {
			h.HandlePacket(src, dst, buf.FromBytes(query))
		}
		response[1] = 0
		c.retireAnsweredDNS(response)
		if (h.udpConns[src] == c) != reuse {
			t.Fatal("incorrect retirement of single or reused port")
		}
		c.Close()
	}
}

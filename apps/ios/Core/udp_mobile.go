package tun

import (
	"encoding/binary"
	"sync/atomic"

	"github.com/xtls/xray-core/common/buf"
)

// Limit retained UDP buffers across flows, not just the packet count per flow.
// Leave space for new flows (including DNS) when existing flows are backlogged.
const (
	mobileUDPBudget  = 2_000_000
	mobileUDPReserve = 256_000
	// Beyond this point a one-shot resolver flow need not wait for UDP idle timeout.
	mobileDNSHotFlows = 64
)

var mobileUDPBytes atomic.Int64

func reserveUDP(capacity int32, first bool) bool {
	limit := int64(mobileUDPBudget)
	if !first {
		limit -= mobileUDPReserve
	}
	cost := int64(capacity) + 128 // buffer header, destination and queue slot
	for {
		n := mobileUDPBytes.Load()
		if n+cost > limit {
			return false
		}
		if mobileUDPBytes.CompareAndSwap(n, n+cost) {
			return true
		}
	}
}

func releaseUDP(capacity int32) {
	mobileUDPBytes.Add(-int64(capacity) - 128)
}

func (q *packetQueue) discard() {
	q.close()
	q.mu.Lock()
	pending := q.items
	q.items = nil
	q.mu.Unlock()
	for _, b := range pending {
		releaseUDP(b.Cap())
		b.Release()
	}
}

// Only one-shot requests above the reusable hot set qualify for early retirement.
func (c *udpConn) trackDNS(data *buf.Buffer, flows int) {
	if c.dst.Port != 53 || flows < mobileDNSHotFlows {
		return
	}
	b := data.Bytes()
	if len(b) >= 12 && b[2]&0xf8 == 0 && binary.BigEndian.Uint16(b[4:]) == 1 {
		c.singleDNS.Store(65536 | uint32(binary.BigEndian.Uint16(b)))
	}
}

func (c *udpConn) retireAnsweredDNS(b []byte) {
	if c.dst.Port != 53 || len(b) < 12 || b[2]&0xf8 != 0x80 {
		return
	}
	token := uint32(65536) | uint32(binary.BigEndian.Uint16(b))
	if c.singleDNS.Load() != token {
		return
	}
	u := c.handler
	u.Lock()
	// HandlePacket holds at least RLock from lookup through push. A second
	// datagram disarms retirement, including if it races this reply.
	if u.udpConns[c.src] == c && c.singleDNS.Load() == token {
		delete(u.udpConns, c.src)
		c.queue.discard()
	}
	u.Unlock()
}

package tun

import (
	"encoding/binary"
	"sync/atomic"

	"github.com/xtls/xray-core/common/buf"
)

// Limit retained UDP buffers and concurrent flows across the 50 MiB iOS NE.
// Leave space for new flows (including DNS) when existing flows are backlogged.
const (
	mobileUDPBudget   = 768_000
	mobileUDPReserve  = 160_000
	// Beyond this small hot set, retire single-shot DNS flows immediately on reply.
	mobileDNSHotFlows = 8
	// Hard ceiling on concurrent full-cone UDP entries so QUIC/UDP storms cannot leak RAM.
	mobileMaxUDPFlows = 192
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

// evictIfFull enforces mobileMaxUDPFlows under u.Lock(), preferring DNS flows first.
func (u *udpConnectionHandler) evictIfFull(isDNS bool) bool {
	if len(u.udpConns) < mobileMaxUDPFlows {
		return true
	}
	// First try to retire any single-shot DNS or idle DNS flow.
	for k, existing := range u.udpConns {
		if existing.singleDNS.Load() != 0 || existing.dst.Port == 53 {
			delete(u.udpConns, k)
			existing.queue.discard()
			return true
		}
	}
	// Reserve room for DNS queries by evicting one arbitrary non-DNS flow if needed.
	if isDNS {
		for k, existing := range u.udpConns {
			delete(u.udpConns, k)
			existing.queue.discard()
			return true
		}
	}
	return false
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

package tun

import (
	"encoding/binary"
	"net/netip"
	"sync/atomic"

	"github.com/xtls/xray-core/common/buf"
)

// Limit retained UDP buffers and concurrent TCP/UDP flows across the 50 MiB iOS NE.
// Leave space for new flows (including DNS) when existing flows are backlogged.
const (
	mobileUDPBudget          = 512_000
	mobileUDPReserve         = 160_000
	// Beyond this small hot set, retire single-shot DNS flows immediately on reply.
	mobileDNSHotFlows        = 8
	// Hard ceilings on concurrent flows so reconnect storms cannot spawn 1000+ goroutines.
	mobileMaxUDPFlows        = 128
	mobileDefaultMaxTCPFlows = 192
)

var (
	mobileUDPBytes    atomic.Int64
	mobilePressure    atomic.Bool
	mobileMaxTCPFlows atomic.Int32
	activeTCPFlows    atomic.Int32
	activeUDPFlows    atomic.Int32
)

func init() {
	mobileMaxTCPFlows.Store(mobileDefaultMaxTCPFlows)
}

func SetMobilePressure(active bool) {
	mobilePressure.Store(active)
}

func SetMobileMaxTCPFlows(limit int) {
	if limit <= 0 {
		mobileMaxTCPFlows.Store(mobileDefaultMaxTCPFlows)
		return
	}
	mobileMaxTCPFlows.Store(int32(limit))
}

func FlowCounts() (tcp, udp int) {
	return int(activeTCPFlows.Load()), int(activeUDPFlows.Load())
}

func mobileTCPCap() int {
	limit := int(mobileMaxTCPFlows.Load())
	if limit <= 0 {
		limit = mobileDefaultMaxTCPFlows
	}
	if mobilePressure.Load() && limit > 96 {
		return limit / 2
	}
	return limit
}

func mobileUDPCap() int {
	if mobilePressure.Load() {
		return mobileMaxUDPFlows / 2
	}
	return mobileMaxUDPFlows
}

func isMobileIPCAddr(dst netip.AddrPort) bool {
	cfg := mobileIPC.Load()
	if cfg == nil || dst.Port() != cfg.port {
		return false
	}
	return dst.Addr().String() == cfg.addr
}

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

// evictIfFull enforces mobileUDPCap() under u.Lock(), preferring DNS flows first.
func (u *udpConnectionHandler) evictIfFull(isDNS bool) bool {
	if len(u.udpConns) < mobileUDPCap() {
		return true
	}
	// First try to retire any single-shot DNS or idle DNS flow.
	for k, existing := range u.udpConns {
		if existing.singleDNS.Load() != 0 || existing.dst.Port == 53 {
			delete(u.udpConns, k)
			activeUDPFlows.Store(int32(len(u.udpConns)))
			existing.queue.discard()
			return true
		}
	}
	// Reserve room for DNS queries by evicting one arbitrary non-DNS flow if needed.
	if isDNS {
		for k, existing := range u.udpConns {
			delete(u.udpConns, k)
			activeUDPFlows.Store(int32(len(u.udpConns)))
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
		activeUDPFlows.Store(int32(len(u.udpConns)))
		c.queue.discard()
	}
	u.Unlock()
}

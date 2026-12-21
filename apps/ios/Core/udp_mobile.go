package tun

import (
	"encoding/binary"
	"io"
	"net/netip"
	"sync"
	"sync/atomic"

	"github.com/xtls/xray-core/common/buf"
)

// Limit retained UDP buffers and concurrent TCP/UDP flows across the 50 MiB iOS NE.
// Leave space for new flows (including DNS) when existing flows are backlogged.
const (
	mobileUDPBudget  = 512_000
	mobileUDPReserve = 160_000
	// Beyond this small hot set, retire single-shot DNS flows immediately on reply.
	mobileDNSHotFlows = 8
	// Hard ceilings on concurrent flows so reconnect storms cannot spawn 1000+ goroutines.
	mobileMaxUDPFlows        = 128
	mobileDefaultMaxTCPFlows = 192
)

var (
	mobileUDPBytes    atomic.Int64
	mobilePressure    atomic.Bool
	mobileMaxTCPFlows atomic.Int32
	activeTCPFlows    atomic.Int32
	udpHandlers       struct {
		sync.Mutex
		live, nonDNS int
	}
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
	udpHandlers.Lock()
	udp = udpHandlers.live
	udpHandlers.Unlock()
	return int(activeTCPFlows.Load()), udp
}

// Unlike the process-wide flow budget, rejection counters belong to one
// PacketPort. An old dispatcher cannot charge its replacement after a restart.
type mobileUDPRejections struct {
	admission, queue mobileUDPRejectCount
}

type mobileUDPRejectCount struct {
	dns, other atomic.Uint64
}

func (c *mobileUDPRejectCount) add(dns bool) {
	if dns {
		c.dns.Add(1)
	} else {
		c.other.Add(1)
	}
}

// UDPRejections counts uplink datagrams discarded after the PacketPort FIFO.
// Admission means no slot for a new flow. Queue includes the first datagram
// and failures of either the per-flow queue or the shared buffer budget.
// Classify each destination by port 53: a full-cone flow can mix destinations.
func (p *PacketPort) UDPRejections() (admissionDNS, admissionOther, queueDNS, queueOther uint64) {
	r := &p.udpRejections
	return r.admission.dns.Load(), r.admission.other.Load(), r.queue.dns.Load(), r.queue.other.Load()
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

// Reserve an inbound slot across stack generations. Diagnostic IPC stays
// reachable at the cap. Outgoing DialTCP sockets do not own inbound slots.
func reserveMobileTCP(ipc bool) bool {
	for {
		n := activeTCPFlows.Load()
		if !ipc && int(n) >= mobileTCPCap() {
			return false
		}
		if activeTCPFlows.CompareAndSwap(n, n+1) {
			return true
		}
	}
}

// c.mu is held. A slot has one reference until abort and a second one
// from accept until the dispatch callback returns, in either order.
func (c *tcpConn) releaseMobileTCP() {
	if c.mobileRefs == 0 {
		return
	}
	c.mobileRefs--
	if c.mobileRefs == 0 {
		activeTCPFlows.Add(-1)
	}
}

func (c *tcpConn) handleMobileTCP() {
	defer func() {
		c.mu.Lock()
		c.releaseMobileTCP()
		c.mu.Unlock()
	}()
	c.stack.handle(c, c.dst)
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

// PacketPort counts a full FIFO and returns ErrShortWrite. Propagating it
// through buf.Copy would tear down the association for one lost datagram.
func (u *udpConnectionHandler) mobileDatagramLost(err error) bool {
	return u.mobilePort != nil && err == io.ErrShortWrite
}

// Called with q.mu held. Keep the first slot in the queue itself. A second
// datagram moves both pointers to normal slice storage. Drop the old reference
// immediately so a drained queue never pins a packet or its destination.
func (q *packetQueue) appendMobilePacket(b *buf.Buffer) {
	if len(q.items) == 0 {
		q.items = q.first[:]
		q.items[0] = b
		return
	}
	if q.first[0] != nil {
		q.items = []*buf.Buffer{q.first[0], b}
		q.first[0] = nil
		return
	}
	q.items = append(q.items, b)
}

func (q *packetQueue) discard() {
	q.close()
	q.mu.Lock()
	pending := q.items
	q.items = nil
	q.mu.Unlock()
	for i, b := range pending {
		pending[i] = nil // The single pending slot may belong to q.first.
		releaseUDP(b.Cap())
		b.Release()
	}
}

// A retired source can still be dispatching. Charge it until the callback exits,
// even across stack shutdown. Keep room for DNS without evicting live sessions.
func reserveUDPHandler(isDNS bool) bool {
	udpHandlers.Lock()
	defer udpHandlers.Unlock()
	limit := mobileUDPCap()
	if udpHandlers.live >= limit || (!isDNS && udpHandlers.nonDNS >= limit-mobileDNSHotFlows) {
		return false
	}
	udpHandlers.live++
	if !isDNS {
		udpHandlers.nonDNS++
	}
	return true
}

func releaseUDPHandler(isDNS bool) {
	udpHandlers.Lock()
	udpHandlers.live--
	if !isDNS {
		udpHandlers.nonDNS--
	}
	udpHandlers.Unlock()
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

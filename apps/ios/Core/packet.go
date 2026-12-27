package tun

import (
	"io"
	stdnet "net"
	"runtime"
	"sync"
	"sync/atomic"
	"time"

	xnet "github.com/xtls/xray-core/common/net"
)

// ACKs with IPv4/IPv6 + TCP timestamps fit in 96 bytes. Larger DNS
// replies can still share the short-packet admission reserve.
// Keep pool entries discardable under GC pressure.
const (
	ackCap   = 96
	shortCap = 256
	frameCap = 1536

	// Separate per-direction burst limits. The additional slots accept
	// ordinary MTU-sized packets only; jumbo packets keep the old cap.
	legacyQueueDepth = 64
	inputQueueDepth  = 128
	packetQueueDepth = 192
	shortReserve     = 16
)

var ackPool = sync.Pool{New: func() any { return new([ackCap]byte) }}
var shortPool = sync.Pool{New: func() any { return new([shortCap]byte) }}
var framePool = sync.Pool{New: func() any { return new([frameCap]byte) }}

// In-band TUN IPC hook so the iOS host app can always reach PacketTunnel over
// the active virtual TUN route (198.18.0.10:<port>) even when Apple's XPC
// sendProviderMessage or cross-process 127.0.0.1 loopback is blocked.
type mobileIPCConfig struct {
	addr    string
	port    uint16
	handler func(stdnet.Conn)
}

var mobileIPC atomic.Pointer[mobileIPCConfig]

func SetMobileIPC(addr string, port uint16, handler func(stdnet.Conn)) {
	if addr == "" || port == 0 || handler == nil {
		mobileIPC.Store(nil)
		return
	}
	mobileIPC.Store(&mobileIPCConfig{addr: addr, port: port, handler: handler})
}

func ClearMobileIPC() {
	mobileIPC.Store(nil)
}

func tryHandleMobileIPC(conn stdnet.Conn, src, dst xnet.Destination) bool {
	cfg := mobileIPC.Load()
	if cfg == nil || dst.Network != xnet.Network_TCP || uint16(dst.Port) != cfg.port {
		return false
	}
	if dst.Address == nil || dst.Address.String() != cfg.addr {
		return false
	}
	// Restrict in-band IPC strictly to the local iOS TUN endpoint (198.18.0.1).
	if src.Address == nil || src.Address.String() != "198.18.0.1" {
		return false
	}
	cfg.handler(conn)
	return true
}

func AcquirePacket(n int) []byte {
	switch {
	case n <= ackCap:
		return ackPool.Get().(*[ackCap]byte)[:n]
	case n <= shortCap:
		return shortPool.Get().(*[shortCap]byte)[:n]
	case n <= frameCap:
		return framePool.Get().(*[frameCap]byte)[:n]
	default:
		return make([]byte, n)
	}
}

func ReleasePacket(b []byte) {
	switch cap(b) {
	case ackCap:
		ackPool.Put((*[ackCap]byte)(b[:ackCap]))
	case shortCap:
		shortPool.Put((*[shortCap]byte)(b[:shortCap]))
	case frameCap:
		framePool.Put((*[frameCap]byte)(b[:frameCap]))
	}
}

type PacketPort struct {
	fragments mobileReassembly
	in, out   chan []byte
	inMu      sync.Mutex
	outMu     sync.Mutex
	closed    bool

	inFull                     uint64 // inMu
	outFull                    uint64 // outMu
	shortDrop                  uint64 // outMu, subset of outFull
	udpRejections              mobileUDPRejections
	tcpTimeouts                atomic.Uint64
	lastIn, lastOut, lastShort int64 // protected by the respective queue lock
	lastRTO                    atomic.Int64

	// Both bridge read APIs consume the same FIFO, including a partial batch.
	readMu     sync.Mutex
	pendingOut []byte
}

var Active atomic.Pointer[PacketPort]

func NewTun(*Config) (Tun, error) {
	p := &PacketPort{
		in:  make(chan []byte, inputQueueDepth),
		out: make(chan []byte, packetQueueDepth+shortReserve),
	}
	if !Active.CompareAndSwap(nil, p) {
		return nil, io.ErrClosedPipe
	}
	return p, nil
}

func (p *PacketPort) Start() error          { return nil }
func (p *PacketPort) PruneFragments()       { p.fragments.prune() }
func (p *PacketPort) Name() (string, error) { return "packetFlow", nil }
func (p *PacketPort) Index() (int, error)   { return 0, nil }

func (p *PacketPort) Close() error {
	p.inMu.Lock()
	p.outMu.Lock()
	if p.closed {
		p.outMu.Unlock()
		p.inMu.Unlock()
		return nil
	}
	p.closed = true
	Active.CompareAndSwap(p, nil)
	// Wake a blocked reader before waiting for it to release readMu.
	close(p.in)
	close(p.out)
	p.outMu.Unlock()
	p.inMu.Unlock()
	p.fragments.close()
	for v := range p.in {
		ReleasePacket(v)
	}
	for v := range p.out {
		ReleasePacket(v)
	}
	p.readMu.Lock()
	ReleasePacket(p.pendingOut)
	p.pendingOut = nil
	p.readMu.Unlock()
	return nil
}

// QueueDrops counts rejected packets over this port's lifetime. Read each
// direction separately so diagnostics never block both sides at once.
func (p *PacketPort) QueueDrops() (inFull, outFull, shortDrop uint64) {
	p.inMu.Lock()
	inFull = p.inFull
	p.inMu.Unlock()
	p.outMu.Lock()
	outFull, shortDrop = p.outFull, p.shortDrop
	p.outMu.Unlock()
	return
}

// The app may be suspended during a stall. Only the loss paths sample
// wall time, never ordinary sends. Timestamps are Unix milliseconds.
func (p *PacketPort) LastLossMillis() (in, out, short, rto int64) {
	p.inMu.Lock()
	in = p.lastIn
	p.inMu.Unlock()
	p.outMu.Lock()
	out, short = p.lastOut, p.lastShort
	p.outMu.Unlock()
	return in, out, short, p.lastRTO.Load()
}

func (p *PacketPort) TCPTimeouts() uint64 { return p.tcpTimeouts.Load() }

func (p *PacketPort) recordTCPTimeout() {
	p.lastRTO.Store(time.Now().UnixMilli())
	p.tcpTimeouts.Add(1)
}

func packetAdmissionLimit(capacity, size int) int {
	if size > frameCap {
		return min(capacity, legacyQueueDepth)
	}
	if size > shortCap {
		return min(capacity, packetQueueDepth)
	}
	return capacity
}

func (p *PacketPort) enqueue(mu *sync.Mutex, q chan []byte, h, b []byte) error {
	mu.Lock()
	if p.closed {
		mu.Unlock()
		return io.ErrClosedPipe
	}
	// All producers for this direction hold mu through the send. Keep a
	// single FIFO so short packets cannot overtake older segments. Only
	// downlink has the short-packet reserve.
	size := len(h) + len(b)
	limit := packetAdmissionLimit(cap(q), size)
	depth := len(q)
	if depth >= limit {
		// A burst may fill the FIFO before a runnable consumer gets a
		// turn. Consumers drain without the producer lock, so yield once
		// in either direction and preserve order. Never block a TCP lock.
		runtime.Gosched()
		depth = len(q)
	}
	if depth >= limit {
		if q == p.in {
			p.inFull++
			p.lastIn = time.Now().UnixMilli()
		} else {
			p.outFull++
			p.lastOut = time.Now().UnixMilli()
			if size <= shortCap {
				p.shortDrop++
				p.lastShort = p.lastOut
			}
		}
		mu.Unlock()
		return io.ErrShortWrite
	}
	v := AcquirePacket(size)
	copy(v, h)
	copy(v[len(h):], b)
	q <- v
	mu.Unlock()
	return nil
}

func (p *PacketPort) FeedPacket(b []byte) error {
	return p.enqueue(&p.inMu, p.in, nil, b)
}

// FeedBatch enqueues multiple uplink packets under a single lock acquisition.
func (p *PacketPort) FeedBatch(src []byte, sizes []uint16) (accepted int, totalBytes uint64, closed bool) {
	p.inMu.Lock()
	defer p.inMu.Unlock()
	if p.closed {
		return 0, 0, true
	}
	off := 0
	dropped, yielded := false, false
	for _, sz := range sizes {
		n := int(sz)
		if n < 1 || off+n > len(src) {
			break
		}
		limit := packetAdmissionLimit(cap(p.in), n)
		if len(p.in) >= limit && !yielded {
			yielded = true
			runtime.Gosched()
		}
		if len(p.in) >= limit {
			p.inFull++
			dropped = true
			off += n
			continue
		}
		v := AcquirePacket(n)
		copy(v, src[off:off+n])
		p.in <- v
		off += n
		accepted++
		totalBytes += uint64(n)
	}
	if dropped {
		p.lastIn = time.Now().UnixMilli()
	}
	return accepted, totalBytes, false
}

func (p *PacketPort) WritePacket(h, b []byte) error {
	return p.enqueue(&p.outMu, p.out, h, b)
}

func copyPacket(dst, v []byte) ([]byte, error) {
	if v == nil {
		return nil, io.EOF
	}
	defer ReleasePacket(v)
	if len(v) > len(dst) {
		return nil, io.ErrShortBuffer
	}
	return dst[:copy(dst, v)], nil
}

func (p *PacketPort) ReadPacket(b []byte) ([]byte, error) {
	return copyPacket(b, <-p.in)
}

// nextOutput requires readMu. Closing the queue wakes the first blocking receive.
func (p *PacketPort) nextOutput() []byte {
	if v := p.pendingOut; v != nil {
		p.pendingOut = nil
		return v
	}
	return <-p.out
}

func (p *PacketPort) ReadOutput(dst []byte) ([]byte, error) {
	p.readMu.Lock()
	defer p.readMu.Unlock()
	return copyPacket(dst, p.nextOutput())
}

// ReadBatch waits for one packet and drains immediately available packets.
// A packet that does not fit remains first in line for the next read.
func (p *PacketPort) ReadBatch(dst []byte, sizes []uint16) int {
	if len(dst) == 0 || len(sizes) == 0 {
		return -1
	}
	p.readMu.Lock()
	defer p.readMu.Unlock()
	v := p.nextOutput()
	if v == nil {
		return -1
	}
	count := 0
	for v != nil {
		n := len(v)
		if n > 0 && n <= 65535 {
			if n > len(dst) {
				p.pendingOut = v
				return count
			}
			copy(dst[:n], v)
			dst = dst[n:]
			sizes[count] = uint16(n)
			count++
		}
		ReleasePacket(v)
		if count == len(sizes) {
			break
		}
		select {
		case v = <-p.out:
		default:
			return count
		}
	}
	return count
}

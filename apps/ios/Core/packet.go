package tun

import (
	"io"
	stdnet "net"
	"sync"
	"sync/atomic"

	xnet "github.com/xtls/xray-core/common/net"
)

// Short ACK/DNS packets should not pin a full MTU buffer.
// Keep pool entries discardable under GC pressure.
const (
	shortCap = 256
	frameCap = 1536
)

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
	case shortCap:
		shortPool.Put((*[shortCap]byte)(b[:shortCap]))
	case frameCap:
		framePool.Put((*[frameCap]byte)(b[:frameCap]))
	}
}

type PacketPort struct {
	in, out chan []byte
	inMu    sync.Mutex
	outMu   sync.Mutex
	closed  bool

	// Both bridge read APIs consume the same FIFO, including a partial batch.
	readMu     sync.Mutex
	pendingOut []byte
}

var Active atomic.Pointer[PacketPort]

func NewTun(*Config) (Tun, error) {
	p := &PacketPort{
		in:  make(chan []byte, 64),
		out: make(chan []byte, 64),
	}
	if !Active.CompareAndSwap(nil, p) {
		return nil, io.ErrClosedPipe
	}
	return p, nil
}

func (p *PacketPort) Start() error          { return nil }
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

func (p *PacketPort) enqueue(mu *sync.Mutex, q chan []byte, h, b []byte) error {
	mu.Lock()
	if p.closed {
		mu.Unlock()
		return io.ErrClosedPipe
	}
	// All producers for this direction hold mu, so this slot stays available through the send.
	if len(q) == cap(q) {
		mu.Unlock()
		return io.ErrShortWrite
	}
	v := AcquirePacket(len(h) + len(b))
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
	for _, sz := range sizes {
		n := int(sz)
		if n < 1 || off+n > len(src) {
			break
		}
		if len(p.in) == cap(p.in) {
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

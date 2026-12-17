package tun

import (
	"io"
	"sync"
	"sync/atomic"
)

// Short ACK/DNS packets should not pin a full MTU buffer.
// Keep pool entries discardable under GC pressure.
const (
	shortCap = 256
	frameCap = 1536
)

var shortPool = sync.Pool{New: func() any { return new([shortCap]byte) }}
var framePool = sync.Pool{New: func() any { return new([frameCap]byte) }}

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
	In, Out    chan []byte
	Done       chan struct{}
	PendingOut []byte
	once       sync.Once
}

var Active atomic.Pointer[PacketPort]

func NewTun(*Config) (Tun, error) {
	p := &PacketPort{
		In:   make(chan []byte, 128),
		Out:  make(chan []byte, 128),
		Done: make(chan struct{}),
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
	p.once.Do(func() {
		Active.CompareAndSwap(p, nil)
		close(p.Done)
		if p.PendingOut != nil {
			ReleasePacket(p.PendingOut)
			p.PendingOut = nil
		}
	})
	return nil
}

func (p *PacketPort) ReadPacket(b []byte) ([]byte, error) {
	select {
	case <-p.Done:
		return nil, io.EOF
	case v := <-p.In:
		if len(v) > len(b) {
			ReleasePacket(v)
			return nil, io.ErrShortBuffer
		}
		n := copy(b, v)
		ReleasePacket(v)
		return b[:n], nil
	}
}

func (p *PacketPort) WritePacket(h, b []byte) error {
	total := len(h) + len(b)
	v := AcquirePacket(total)
	copy(v, h)
	copy(v[len(h):], b)
	select {
	case <-p.Done:
		ReleasePacket(v)
		return io.ErrClosedPipe
	case p.Out <- v:
		return nil
	default:
		ReleasePacket(v)
		return io.ErrShortWrite
	}
}

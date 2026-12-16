package tun

import (
	"io"
	"sync"
	"sync/atomic"
)

const pooledPacketCap = 2048

var packetPool = sync.Pool{
	New: func() any {
		return new([pooledPacketCap]byte)
	},
}

func AcquirePacket(n int) []byte {
	if n <= pooledPacketCap {
		buf := packetPool.Get().(*[pooledPacketCap]byte)
		return buf[:n:pooledPacketCap]
	}
	return make([]byte, n)
}

func ReleasePacket(b []byte) {
	if cap(b) == pooledPacketCap {
		full := b[:pooledPacketCap]
		packetPool.Put((*[pooledPacketCap]byte)(full))
	}
}

type PacketPort struct {
	In, Out chan []byte
	Done    chan struct{}
	once    sync.Once
}

var Active atomic.Pointer[PacketPort]

func NewTun(*Config) (Tun, error) {
	p := &PacketPort{
		In:   make(chan []byte, 256),
		Out:  make(chan []byte, 256),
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

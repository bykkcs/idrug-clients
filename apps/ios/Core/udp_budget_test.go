package tun

import (
	"bytes"
	"io"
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

// Exercise only the queue. A reused packet keeps payload pool churn separate.
func BenchmarkMobileUDPQueue(b *testing.B) {
	for _, tc := range []struct {
		name  string
		burst int
	}{{"single", 1}, {"four", 4}, {"sixteen", 16}} {
		b.Run(tc.name, func(b *testing.B) {
			q := newPacketQueue(udpQueueLimit)
			defer q.discard()
			packets := make([]*buf.Buffer, tc.burst)
			for i := range packets {
				packets[i] = buf.FromBytes(make([]byte, 1200))
			}
			b.ReportAllocs()
			for b.Loop() {
				for _, packet := range packets {
					if !q.push(packet) {
						b.Fatal("packet rejected")
					}
				}
				for _, packet := range packets {
					if got, ok := q.pop(); !ok || got != packet {
						b.Fatal("packet lost")
					}
				}
			}
		})
	}
}

func BenchmarkMobileUDPEmptyQueue(b *testing.B) {
	var sink *packetQueue
	b.ReportAllocs()
	for b.Loop() {
		sink = newPacketQueue(udpQueueLimit)
	}
	sink.discard()
}

func TestMobileUDPQueueStorage(t *testing.T) {
	before := mobileUDPBytes.Load()
	for _, n := range []int{1, 2, 4, 16} {
		for _, drain := range []bool{false, true} {
			q := newPacketQueue(udpQueueLimit)
			for i := range n {
				if !q.push(buf.FromBytes([]byte{byte(i)})) {
					t.Fatal("push failed")
				}
			}
			if n > 1 && q.first[0] != nil {
				t.Fatal("queue retained first packet after growing")
			}
			if drain {
				for i := range n {
					b, ok := q.pop()
					if !ok || b.Byte(0) != byte(i) {
						t.Fatal("out of order")
					}
					b.Release()
				}
			}
			q.discard()
			q.discard()
			if q.items != nil || q.first[0] != nil || mobileUDPBytes.Load() != before {
				t.Fatalf("queue did not release storage after %d packets, drain=%v", n, drain)
			}
		}
	}
}

type mobileUDPReplies buf.MultiBuffer

func (m mobileUDPReplies) ReadMultiBuffer() (buf.MultiBuffer, error) {
	return buf.MultiBuffer(m), io.EOF
}

func TestMobileUDPDownlinkLoss(t *testing.T) {
	raw, err := NewTun(&Config{MTU: 1400})
	if err != nil {
		t.Fatal(err)
	}
	p := raw.(*PacketPort)
	defer p.Close()
	conn := func(tun Tun, dest net.Port) *udpConn {
		st, err := NewStack(t.Context(), StackOptions{Tun: tun, MTU: 1400}, handler(func(net.Conn, net.Destination) {}))
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = st.Close() })
		h := st.(*stack).udp
		c := &udpConn{handler: h, queue: newPacketQueue(udpQueueLimit),
			src: net.UDPDestination(net.ParseAddress("198.18.0.1"), 32001),
			dst: net.UDPDestination(net.ParseAddress("192.0.2.1"), dest)}
		h.udpConns[c.src] = c
		return c
	}
	c := conn(p, 443)
	large := make([]byte, 1200)
	for range packetQueueDepth {
		if _, err := c.Write(large); err != nil {
			t.Fatal(err)
		}
	}
	// A loss on the way to iOS must not abort buf.Copy or discard
	// another datagram in the same batch that still fits the reserve.
	a, b := buf.New(), buf.New()
	a.Write(large)
	b.WriteByte(42)
	if err := buf.Copy(mobileUDPReplies{a, b}, buf.NewWriter(c)); err != nil {
		t.Fatalf("local drop terminated UDP copy: %v", err)
	}
	if a.Bytes() != nil || b.Bytes() != nil || len(p.out) != packetQueueDepth+1 {
		t.Fatal("incorrect release or lost batch tail")
	}
	for len(p.out) < cap(p.out) {
		if err := p.WritePacket(nil, []byte{7}); err != nil {
			t.Fatal(err)
		}
	}
	dns := conn(p, 53)
	query := []byte{0, 7, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0}
	reply := bytes.Clone(query)
	reply[2] = 0x81
	dns.trackDNS(buf.FromBytes(query), mobileDNSHotFlows)
	if n, err := dns.Write(reply); n != len(reply) || err != nil {
		t.Fatalf("full FIFO interrupted DNS: %d %v", n, err)
	}
	if dns.handler.udpConns[dns.src] != dns {
		t.Fatal("dropped answer retired DNS")
	}
	if _, out, short := p.QueueDrops(); out != 2 || short != 1 {
		t.Fatalf("drops=%d short=%d", out, short)
	}
	// The same error from any other Tun remains fatal.
	other := conn(struct{ Tun }{p}, 443)
	if _, err := other.Write(large); err != io.ErrShortWrite {
		t.Fatalf("other tun short write: %v", err)
	}
	if err := other.WriteMultiBuffer(buf.MultiBuffer{buf.FromBytes(large)}); err != io.ErrShortWrite {
		t.Fatalf("other tun batch: %v", err)
	}
	scratch := make([]byte, 1500)
	for i := range cap(p.out) {
		packet, err := p.ReadOutput(scratch)
		if err != nil || i == packetQueueDepth && !bytes.HasSuffix(packet, []byte{42}) {
			t.Fatal("incorrect batch tail")
		}
	}
	if _, err := dns.Write(reply); err != nil || dns.handler.udpConns[dns.src] != nil {
		t.Fatal("DNS did not recover")
	}
	if err := c.WriteMultiBuffer(buf.MultiBuffer{buf.FromBytes(large)}); err != nil || len(p.out) != 2 {
		t.Fatal("UDP did not resume")
	}
	if err := p.Close(); err != nil {
		t.Fatal(err)
	}
	if _, err := c.Write(large); err != io.ErrClosedPipe {
		t.Fatalf("lost close signal: %v", err)
	}
	if err := c.WriteMultiBuffer(buf.MultiBuffer{buf.FromBytes(large)}); err != io.ErrClosedPipe {
		t.Fatalf("batch close: %v", err)
	}
}

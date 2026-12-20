package tun

import (
	"bytes"
	"encoding/binary"
	"net/netip"
	"testing"

	"github.com/xtls/xray-core/common/buf"
)

func mobileSendConn(port *PacketPort, number uint16) *tcpConn {
	c := newTCPConn(&stack{tun: port, mtu: 1400, window: 32 << 10}, flow{
		netip.AddrPortFrom(netip.MustParseAddr("198.18.0.1"), number),
		netip.MustParseAddrPort("192.0.2.1:443"),
	})
	c.synchronize(segment{window: 65535})
	c.established = true
	c.sndBase, c.sndUna = c.sndNxt, c.sndNxt
	c.armed = true // no real timer, ACKs and retransmissions are driven explicitly
	return c
}

// Use the actual packet port, including the copy and release on the read side.
// No socket or interface is opened. Timers stay disarmed during the loop.
func BenchmarkMobilePacketTCP(b *testing.B) {
	for _, payload := range []int{0, 1200} {
		name := "ack"
		if payload > 0 {
			name = "data"
		}
		b.Run(name, func(b *testing.B) {
			raw, err := NewTun(nil)
			if err != nil {
				b.Fatal(err)
			}
			port := raw.(*PacketPort)
			defer port.Close()
			c := mobileSendConn(port, 31000)
			data := make([]byte, payload)
			dst := make([]byte, 1500)
			b.ReportAllocs()
			for b.Loop() {
				if payload == 0 {
					c.sendAck()
				} else {
					if _, err := c.Write(data); err != nil {
						b.Fatal(err)
					}
					c.acknowledge(segment{ack: c.sndNxt, window: 65535})
				}
				if v, err := port.ReadOutput(dst); err != nil || len(v) != 40+payload {
					b.Fatal(len(v), err)
				}
			}
		})
	}
}

// Keep the total payload below the initial cwnd and drain PacketPort
// without ACKs to isolate the storage of data awaiting acknowledgment.
func TestAuditTCPRetention(t *testing.T) {
	raw, err := NewTun(nil)
	if err != nil {
		t.Fatal(err)
	}
	port := raw.(*PacketPort)
	defer port.Close()
	var conns [13]*tcpConn
	for i := range conns {
		conns[i] = mobileSendConn(port, uint16(31000+i))
	}
	var data [40]byte
	var frame [1500]byte
	for i := range 300 {
		binary.BigEndian.PutUint16(data[:], uint16(i))
		for j, c := range conns {
			data[2] = byte(j)
			if _, err := c.Write(data[:]); err != nil {
				t.Fatal(err)
			}
			p, err := port.ReadOutput(frame[:])
			if err != nil || len(p) != 80 || !bytes.Equal(p[40:], data[:]) {
				t.Fatalf("packet %d/%d changed", i, j)
			}
		}
	}
	retained := 0
	for _, c := range conns {
		if c.sndQueue.Len() != 12000 || len(c.sndQueue) != 2 {
			t.Fatalf("queued %d bytes in %d buffers", c.sndQueue.Len(), len(c.sndQueue))
		}
		for _, b := range c.sndQueue {
			retained += int(b.Cap())
		}
		c.acknowledge(segment{ack: c.sndNxt, window: 65535})
		if len(c.sndQueue) != 0 || c.sndBase != c.sndNxt {
			t.Fatal("cumulative ACK did not release all buffers")
		}
	}
	t.Logf("13 flows, 156000 bytes awaiting ACK, combined buffer capacity %d", retained)
}

func TestAuditTCPReplay(t *testing.T) {
	raw, err := NewTun(nil)
	if err != nil {
		t.Fatal(err)
	}
	port := raw.(*PacketPort)
	defer port.Close()
	c := mobileSendConn(port, 31000)
	// Force sequence wrap, then replay from the middle of a packed buffer.
	const start = ^uint32(0) - 63
	c.sndBase, c.sndUna, c.sndNxt = start, start, start
	var original []byte
	var frame [1500]byte
	consume := func(from int) {
		t.Helper()
		for from < len(original) {
			if len(port.out) == 0 {
				t.Fatalf("missing bytes at %d", from)
			}
			p, err := port.ReadOutput(frame[:])
			if err != nil || len(p) <= 40 || binary.BigEndian.Uint32(p[24:]) != start+uint32(from) {
				t.Fatalf("bad segment at %d", from)
			}
			end := from + len(p) - 40
			if end > len(original) || !bytes.Equal(p[40:], original[from:end]) {
				t.Fatalf("changed data at %d", from)
			}
			from = end
		}
		if len(port.out) != 0 {
			t.Fatal("extra segment")
		}
	}
	send := func(sizes ...int) {
		t.Helper()
		var mb buf.MultiBuffer
		from := len(original)
		for _, n := range sizes {
			data := bytes.Repeat([]byte{byte(len(original) % 251)}, n)
			original = append(original, data...)
			mb = append(mb, buf.MergeBytes(nil, data)...)
		}
		if err := c.WriteMultiBuffer(mb); err != nil {
			t.Fatal(err)
		}
		consume(from)
	}
	send(120, 40, 100, 60)
	c.acknowledge(segment{ack: start + 35, window: 65535})
	send(76, 80, 6500, 1200, 64, 900, 600)
	c.retransmit(c.sndUna, c.sndNxt)
	consume(35)
	c.acknowledge(segment{ack: c.sndNxt, window: 65535})
	if len(c.sndQueue) != 0 || c.sndBase != c.sndNxt {
		t.Fatal("replay storage not released")
	}
}

func BenchmarkMobilePacketUDP(b *testing.B) {
	raw, err := NewTun(nil)
	if err != nil {
		b.Fatal(err)
	}
	port := raw.(*PacketPort)
	defer port.Close()
	s := &stack{tun: port, mtu: 1400}
	src, dst := netip.MustParseAddrPort("192.0.2.1:443"), netip.MustParseAddrPort("198.18.0.1:31000")
	data := make([]byte, 1200)
	dstBuf := make([]byte, 1500)
	b.ReportAllocs()
	for b.Loop() {
		if err := s.sendUDP(data, src, dst); err != nil {
			b.Fatal(err)
		}
		if v, err := port.ReadOutput(dstBuf); err != nil || len(v) != 28+len(data) {
			b.Fatal(len(v), err)
		}
	}
}

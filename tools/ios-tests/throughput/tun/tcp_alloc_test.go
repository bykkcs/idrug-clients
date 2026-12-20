package tun

import (
	"net/netip"
	"testing"
)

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
			c := newTCPConn(&stack{tun: port, mtu: 1400, window: 32 << 10}, flow{netip.MustParseAddrPort("198.18.0.1:31000"), netip.MustParseAddrPort("192.0.2.1:443")})
			c.synchronize(segment{window: 65535})
			c.established = true
			c.sndBase, c.sndUna = c.sndNxt, c.sndNxt
			c.armed = true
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

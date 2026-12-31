package tun

import (
	"bytes"
	"fmt"
	"io"
	"testing"
	"testing/synctest"
	"time"
)

// Study control only: never installed on a real packet path. Once, after
// a full queue, give a short packet another chance on the same connection.
type auditRetry struct{ Tun }

func (q auditRetry) WritePacket(h, p []byte) error {
	err := q.Tun.WritePacket(h, p)
	if err == io.ErrShortWrite && len(h)+len(p) <= 256 {
		time.Sleep(2 * time.Millisecond)
		return q.Tun.WritePacket(h, p)
	}
	return err
}

func TestAuditShortResponse(t *testing.T) {
	for _, tc := range []struct {
		n     int
		mode  string
		drain time.Duration
	}{
		{63, "original", time.Millisecond}, {64, "original", time.Millisecond},
		{64, "clean-between", time.Millisecond},
		{64, "retry", time.Millisecond}, {64, "retry", 3 * time.Millisecond},
		{63, "production", time.Millisecond},
		{64, "production", time.Millisecond}, {64, "production", 3 * time.Millisecond},
		{packetQueueDepth - 1, "production", time.Millisecond},
		{packetQueueDepth, "production", time.Millisecond}, {packetQueueDepth, "production", 3 * time.Millisecond},
	} {
		synctest.Test(t, func(t *testing.T) {
			raw, e := NewTun(&Config{MTU: 1400})
			if e != nil {
				t.Fatal(e)
			}
			port := raw.(*PacketPort)
			defer port.Close()
			acc := make(chan accepted, 1)
			// Reproduce both the old depth and the generic TCP loss path
			// in controls. Only production exposes *PacketPort to the stack.
			if tc.mode != "production" {
				port.out = make(chan []byte, 64)
				raw = struct{ Tun }{raw}
			}
			if tc.mode == "retry" {
				raw = auditRetry{raw}
			}
			st, err := NewStack(t.Context(), StackOptions{Tun: raw, MTU: 1400}, handler(accept(acc)))
			if err != nil {
				t.Fatal(err)
			}
			defer st.Close()
			if tc.mode == "production" {
				if st.(*stack).window != 32<<10 {
					t.Fatal("unexpected mobile window")
				}
			} else {
				// Keep the baseline window unchanged when using wrappers.
				st.(*stack).window = 32 << 10
			}
			var peers []*peer
			var conns []accepted
			buf := make([]byte, 1500)
			receive := func(p *peer) segment {
				b, e := port.ReadOutput(buf)
				if e != nil {
					t.Fatal(e)
				}
				return p.segment(b)
			}
			ack := func(p *peer) { st.Input(p.bytes(p.seq, tcpAck, nil, nil)) }
			bulk := 4
			if tc.n > 64 {
				// Keep the original burst per TCP window, and fill the actual
				// production queue without stalling a writer on its own credit.
				bulk = (tc.n + 15) / 16
			}
			for i := range bulk + 1 {
				p, _ := newPeer(t, fmt.Sprintf("198.18.0.1:%d", 31000+i), "192.0.2.1:443")
				st.Input(p.bytes(p.seq, tcpSyn, nil, nil))
				p.seq++
				syn := receive(p)
				if syn.flags != tcpSyn|tcpAck {
					t.Fatal("handshake")
				}
				p.ack = syn.seq + 1
				ack(p)
				conns = append(conns, take(t, acc))
				peers = append(peers, p)
			}
			data := make([]byte, 1200)
			// Grow the four data windows with ordinary cumulative ACKs before
			// filling the FIFO. The fifth connection carries the short reply.
			for i := range bulk {
				p := peers[i]
				for range 8 {
					write(t, conns[i].conn, data)
				}
				time.Sleep(time.Millisecond)
				for range 8 {
					s := receive(p)
					if s.seq != p.ack || !bytes.Equal(s.payload, data) {
						t.Fatal("bad warmup response")
					}
					p.ack += uint32(len(s.payload))
				}
				ack(p)
			}
			reply := []byte("short response")
			for round := 1; round <= 5; round++ {
				time.Sleep(2 * time.Second)
				// Interpose one loss-free sample on the same connection.
				if tc.mode == "clean-between" && round > 1 {
					p := peers[bulk]
					write(t, conns[bulk].conn, reply)
					time.Sleep(time.Millisecond)
					s := receive(p)
					if s.seq != p.ack || !bytes.Equal(s.payload, reply) {
						t.Fatal("bad clean response")
					}
					p.ack += uint32(len(s.payload))
					ack(p)
				}
				for j := range tc.n {
					write(t, conns[j%bulk].conn, data)
				}
				if len(port.out) != tc.n {
					t.Fatalf("expected %d packets, got %d", tc.n, len(port.out))
				}
				if tc.mode == "production" && tc.n == packetQueueDepth && raw.WritePacket(nil, data) != io.ErrShortWrite {
					t.Fatal("bulk packet entered reserve")
				}
				start := time.Now()
				result := make(chan error, 1)
				go func() { _, err := conns[bulk].conn.Write(reply); result <- err }()
				synctest.Wait()
				time.Sleep(tc.drain)
				for j := range tc.n {
					p := peers[j%bulk]
					s := receive(p)
					if s.seq != p.ack || !bytes.Equal(s.payload, data) {
						t.Fatal("out of order")
					}
					p.ack += uint32(len(s.payload))
					ack(p)
				}
				if err := <-result; err != nil {
					t.Fatal(err)
				}
				p := peers[bulk]
				s := receive(p)
				if s.seq != p.ack || !bytes.Equal(s.payload, reply) {
					t.Fatal("bad recovery")
				}
				p.ack += uint32(len(s.payload))
				ack(p)
				if tc.mode == "production" {
					if time.Since(start) != tc.drain || len(port.out) != 0 {
						t.Fatal("reserve did not preserve FIFO delivery")
					}
					if _, _, short := port.QueueDrops(); short != 0 {
						t.Fatalf("short packet losses with reserve: %d", short)
					}
				} else if tc.mode == "original" && tc.n == 64 {
					if _, _, short := port.QueueDrops(); short != uint64(round) {
						t.Fatalf("control did not reproduce the loss: %d at round %d", short, round)
					}
				}
				t.Logf("ahead=%d mode=%s drain=%s burst=%d received=%s", tc.n, tc.mode, tc.drain, round, time.Since(start))
			}
		})
	}
}

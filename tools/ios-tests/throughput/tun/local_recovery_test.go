package tun

import (
	"bytes"
	"testing"
	"testing/synctest"
	"time"
)

// Saturate even the short reserve. A full local queue should incur only
// one early retry per loss. A missing ACK after that must still back off.
func TestAuditLocalRecovery(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		raw, err := NewTun(nil)
		if err != nil {
			t.Fatal(err)
		}
		port := raw.(*PacketPort)
		defer port.Close()
		acc := make(chan accepted, 1)
		st, err := NewStack(t.Context(), StackOptions{Tun: raw, MTU: 1400}, handler(accept(acc)))
		if err != nil {
			t.Fatal(err)
		}
		defer st.Close()
		p, _ := newPeer(t, "198.18.0.1:31000", "192.0.2.1:443")
		buf := make([]byte, 1500)
		readFrame := func() []byte {
			v, e := port.ReadOutput(buf)
			if e != nil {
				t.Fatal(e)
			}
			return v
		}
		st.Input(p.bytes(p.seq, tcpSyn, nil, nil))
		p.seq++
		p.ack = p.segment(readFrame()).seq + 1
		ack := func() { st.Input(p.bytes(p.seq, tcpAck, nil, nil)) }
		ack()
		conn := take(t, acc).conn
		data := []byte("short response")
		check := func() {
			s := p.segment(readFrame())
			if s.seq != p.ack || !bytes.Equal(s.payload, data) {
				t.Fatal("bad recovery segment")
			}
		}
		for i := 1; i <= 5; i++ {
			time.Sleep(time.Second)
			for range cap(port.out) {
				if err := port.WritePacket(nil, []byte{7}); err != nil {
					t.Fatal(err)
				}
			}
			start := time.Now()
			write(t, conn, data)
			time.Sleep(time.Millisecond)
			for range cap(port.out) {
				if v := readFrame(); len(v) != 1 || v[0] != 7 {
					t.Fatal("out of order")
				}
			}
			check()
			if delay := time.Since(start); delay > tcpTick || port.TCPTimeouts() != uint64(i) {
				t.Fatalf("burst %d waited %s timers=%d", i, delay, port.TCPTimeouts())
			}
			if i == 5 {
				// Withhold the ACK even though this retry made it through.
				start = time.Now()
				check()
				if delay := time.Since(start); delay < tcpRetransmitTicks*tcpTick {
					t.Fatalf("backoff lost: %v", delay)
				}
			}
			p.ack += uint32(len(data))
			ack()
		}
		if _, full, short := port.QueueDrops(); full != 5 || short != 5 || port.TCPTimeouts() != 6 {
			t.Fatalf("full=%d short=%d timers=%d", full, short, port.TCPTimeouts())
		}
		// An early retransmit via duplicate ACKs before the timer expires
		// must not give the next unrelated segment the shortened timer.
		time.Sleep(time.Second)
		for range cap(port.out) {
			if err := port.WritePacket(nil, []byte{7}); err != nil {
				t.Fatal(err)
			}
		}
		write(t, conn, data)
		for range cap(port.out) {
			readFrame()
		}
		for range 3 {
			ack()
		}
		if len(port.out) == 0 {
			t.Fatal("no fast retransmit")
		}
		check()
		p.ack += uint32(len(data))
		ack()
		write(t, conn, data)
		check()
		time.Sleep(2 * tcpTick)
		if port.TCPTimeouts() != 6 || len(port.out) != 0 {
			t.Fatal("early timer leaked to next segment")
		}
		p.ack += uint32(len(data))
		ack()
	})
}

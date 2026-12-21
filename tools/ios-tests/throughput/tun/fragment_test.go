package tun

import (
	"bytes"
	"net/netip"
	"strconv"
	"sync"
	"testing"
	"testing/synctest"
	"time"
)

func mobileTestFragment(id uint32, offset, n int, more bool) packet {
	return packet{
		proto: protoUDP, id: id, src: netip.MustParseAddr("192.0.2.1"), dst: netip.MustParseAddr("192.0.2.2"),
		fragment: true, offset: offset, more: more, payload: bytes.Repeat([]byte{byte(id)}, n),
	}
}

func retainedFragmentBytes(r *mobileReassembly) int {
	n := 0
	for _, f := range r.packets {
		for _, page := range f.pages {
			if page != nil {
				n += len(page)
			}
		}
	}
	return n
}

func TestMobileFragmentRetention(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		raw, err := NewTun(nil)
		if err != nil {
			t.Fatal(err)
		}
		port := raw.(*PacketPort)
		defer port.Close()
		st, err := NewStack(t.Context(), StackOptions{Tun: port, MTU: 1400}, nil)
		if err != nil {
			t.Fatal(err)
		}
		defer st.Close()
		r := &port.fragments
		src, dst := netip.MustParseAddrPort("192.0.2.1:1234"), netip.MustParseAddrPort("192.0.2.2:53")
		whole := summed(udpPacket(src, dst, make([]byte, (60<<10)-udpHeaderSize)))
		// 64 large UDP datagrams, each missing one fragment. No IDs are reused.
		for id := range uint32(fragmentsMost) {
			for i, part := range split(whole, 1376, id) {
				if i != 1 {
					st.Input(part)
				}
			}
		}
		if n := retainedFragmentBytes(r); len(r.packets) != fragmentsMost || n != fragmentsMost*(60<<10) {
			t.Fatalf("pending=%d data=%d", len(r.packets), n)
		}
		time.Sleep(fragmentsTime)
		port.PruneFragments()
		if len(r.packets) != 0 || r.oldest != nil || r.newest != nil {
			t.Fatal("sampling after idle did not release all expired datagrams")
		}
		first := split(whole, 1376, 9)[0]
		st.Input(first)
		if len(r.packets) != 1 {
			t.Fatal("fresh packet was not queued")
		}
		port.Close()
		st.Input(first)
		if !r.closed || len(r.packets) != 0 || r.oldest != nil || r.newest != nil {
			t.Fatal("close retained or readmitted a fragment")
		}
	})
}

func TestMobileFragmentSparse(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var r mobileReassembly
		for id := range uint32(fragmentsMost + 1) {
			r.add(mobileTestFragment(id, 65504, 8, false))
		}
		if n := retainedFragmentBytes(&r); len(r.packets) != fragmentsMost || r.oldest.key.id != 1 || n != fragmentsMost*frameCap {
			t.Fatalf("pending=%d data=%d", len(r.packets), n)
		}
		time.Sleep(fragmentsTime - time.Second)
		r.add(mobileTestFragment(2, 0, 8, true)) // late progress does not extend the deadline
		r.add(mobileTestFragment(100, 0, 8, true))
		time.Sleep(time.Second)
		r.add(mobileTestFragment(101, 0, 8, true))
		if len(r.packets) != 2 || r.oldest.key.id != 100 || r.newest.key.id != 101 {
			t.Fatal("unrelated fragment did not prune only expired datagrams")
		}
	})
}

func TestMobileFragmentDelivery(t *testing.T) {
	for _, addr := range [][2]string{{"192.0.2.1:1234", "192.0.2.2:53"}, {"[fd00::1]:1234", "[fd00::2]:53"}} {
		src, dst := netip.MustParseAddrPort(addr[0]), netip.MustParseAddrPort(addr[1])
		limit := 65535
		if src.Addr().Is4() {
			limit -= ipv4HeaderSize
		}
		for _, n := range []int{1501, frameCap, frameCap + 1, 49153, limit} {
			var r mobileReassembly
			body := make([]byte, n-udpHeaderSize)
			for i := range body {
				body[i] = byte(i * 19)
			}
			whole := summed(udpPacket(src, dst, body))
			parts := split(whole, 1216, 42)
			order := []int{len(parts) - 1, len(parts) - 1} // last first, then a duplicate
			// Leave disjoint ranges, then bridge all their gaps.
			for parity := range 2 {
				for i := parity; i < len(parts)-1; i += 2 {
					order = append(order, i)
				}
			}
			for step, i := range order {
				frame := bytes.Clone(parts[i])
				p, ok := parsePacket(frame, 0)
				if !ok {
					t.Fatal("invalid fixture")
				}
				got, complete := r.add(p)
				clear(frame) // the reader can immediately reuse its packet buffer
				if complete != (step == len(order)-1) {
					t.Fatalf("%s size=%d step=%d complete=%t", src, n, step, complete)
				}
				if complete && (got.fragment || !got.verified() || !bytes.Equal(got.payload[udpHeaderSize:], body) || len(r.packets) != 0) {
					t.Fatalf("%s size=%d damaged datagram or retained fragments", src, n)
				}
			}
		}
	}
}

func TestMobileFragmentInvalid(t *testing.T) {
	for _, pair := range [][2]packet{
		{mobileTestFragment(1, 0, 16, true), mobileTestFragment(1, 8, 16, true)},
		{mobileTestFragment(1, 8, 8, false), mobileTestFragment(1, 16, 8, true)},
		{mobileTestFragment(1, 8, 8, false), mobileTestFragment(1, 0, 8, false)},
		{mobileTestFragment(1, 24, 8, true), mobileTestFragment(1, 8, 8, false)},
	} {
		var r mobileReassembly
		r.add(pair[0])
		if _, ok := r.add(pair[1]); ok || len(r.packets) != 0 {
			t.Fatal("inconsistent fragments retained")
		}
	}
	var r mobileReassembly
	for _, p := range []packet{
		mobileTestFragment(1, 0, 0, true), mobileTestFragment(1, 65512, 4, false),
		mobileTestFragment(1, 1, 8, true), mobileTestFragment(1, 0, 9, true),
	} {
		if _, ok := r.add(p); ok || len(r.packets) != 0 {
			t.Fatal("invalid fragment retained")
		}
	}
}

func TestMobileFragmentConcurrentClose(t *testing.T) {
	var r mobileReassembly
	var wg sync.WaitGroup
	for id := range uint32(8) {
		wg.Go(func() {
			for range 100 {
				r.add(mobileTestFragment(id, 0, 8, true))
				r.prune()
				r.add(mobileTestFragment(id, 8, 1, false))
			}
		})
	}
	wg.Go(r.close)
	wg.Wait()
	if !r.closed || len(r.packets) != 0 || r.oldest != nil || r.newest != nil {
		t.Fatal("port shutdown raced with fragment admission")
	}
}

func TestMobileFragmentIPv6Atomic(t *testing.T) {
	var r mobileReassembly
	first := mobileTestFragment(1, 0, 8, true)
	first.src = netip.MustParseAddr("fd00::1")
	first.dst = netip.MustParseAddr("fd00::2")
	r.add(first)
	atomic := first
	atomic.more = false
	atomic.payload = []byte("atomic")
	if got, ok := r.add(atomic); !ok || got.fragment || !bytes.Equal(got.payload, atomic.payload) {
		t.Fatal("atomic IPv6 fragment interfered with a pending datagram")
	}
	last := first
	last.offset, last.more = 8, false
	if got, ok := r.add(last); !ok || !bytes.Equal(got.payload, bytes.Repeat(first.payload, 2)) {
		t.Fatal("pending datagram damaged by atomic fragment")
	}
}

// Compare allocation traffic per complete datagram on the same in-memory
// frames. No sockets or tunnel are required.
func BenchmarkMobileFragment(b *testing.B) {
	for _, size := range []int{1496, 2900, 4000, 8000, 16 << 10, 60 << 10} {
		var parts []packet
		for i := 0; i < size; i += 1376 {
			parts = append(parts, mobileTestFragment(4, i, min(size-i, 1376), size-i > 1376))
		}
		run := func(b *testing.B, add func(packet) (packet, bool)) {
			b.ReportAllocs()
			b.SetBytes(int64(size))
			for b.Loop() {
				for i, p := range parts {
					if _, ok := add(p); ok != (i == len(parts)-1) {
						b.Fatal("unexpected completion")
					}
				}
			}
		}
		b.Run("upstream/"+strconv.Itoa(size), func(b *testing.B) { run(b, new(reassembly).add) })
		b.Run("mobile/"+strconv.Itoa(size), func(b *testing.B) { run(b, new(mobileReassembly).add) })
	}
}

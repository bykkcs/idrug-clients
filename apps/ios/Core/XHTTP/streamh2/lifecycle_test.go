package streamh2

import (
	"bytes"
	"context"
	"errors"
	"net"
	"net/http"
	"os"
	"testing"
	"testing/synctest"
	"time"

	"github.com/xtls/xray-core/common/idrugpath"
	"github.com/xtls/xray-core/common/mobilebudget"
	"github.com/xtls/xray-core/common/mobileevents"
	"golang.org/x/net/http2"
)

func TestMobileH2StreamDeadlines(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var d downloadFixture
		defer d.pool.Close()
		neighbor := d.open(t)
		peer := d.peers[0]
		peer.headers(t, neighbor, "200")
		if err := peer.w.WriteSettings(http2.Setting{ID: http2.SettingInitialWindowSize, Val: 0}); err != nil {
			t.Fatal(err)
		}
		synctest.Wait()
		req, _ := http.NewRequestWithContext(t.Context(), http.MethodPost, "https://peer.invalid/data", nil)
		tr := &http.Transport{DialTLSContext: func(context.Context, string, string) (net.Conn, error) {
			return nil, errors.New("unexpected connection")
		}}
		s, err := d.pool.Open(t.Context(), req, Duplex, tr)
		if err != nil {
			t.Fatal(err)
		}
		defer s.Close()
		synctest.Wait()
		until := time.Now().Add(time.Second)
		if err := s.SetReadDeadline(until); err != nil {
			t.Fatal(err)
		}
		if err := s.SetWriteDeadline(until); err != nil {
			t.Fatal(err)
		}
		done := make(chan error, 2)
		go func() { _, err := s.Read(make([]byte, 1)); done <- err }()
		go func() { _, err := s.Write([]byte("blocked")); done <- err }()
		synctest.Wait()
		if len(done) != 0 {
			t.Fatal("request did not block")
		}
		peer.finish(t, neighbor, 1024)
		time.Sleep(time.Second)
		synctest.Wait()
		if len(done) != 2 {
			t.Fatal("deadline failed to wake both callers")
		}
		for range 2 {
			if err := <-done; !errors.Is(err, os.ErrDeadlineExceeded) {
				t.Fatal(err)
			}
		}
		if err := s.SetReadDeadline(time.Time{}); err != nil {
			t.Fatal(err)
		}
		if err := s.SetWriteDeadline(time.Time{}); err != nil {
			t.Fatal(err)
		}
		if err := peer.w.WriteWindowUpdate(s.id, 1); err != nil {
			t.Fatal(err)
		}
		synctest.Wait()
		if n, err := s.Write([]byte{1}); n != 1 || err != nil {
			t.Fatalf("write after reset = %d, %v", n, err)
		}
		peer.headers(t, s, "200")
		peer.finish(t, s, 1)
		if err := s.SetWriteDeadline(time.Now()); !errors.Is(err, net.ErrClosed) {
			t.Fatal(err)
		}
	})
}

func TestMobileH2OfflineAndJournal(t *testing.T) {

	_, _, online := idrugpath.Physical.Snapshot()
	defer idrugpath.Physical.Set(online)
	old := mobileevents.H2
	defer func() { mobileevents.H2 = old }()
	wire, peer := net.Pipe()
	defer peer.Close()
	c := newSocket(wire, "peer.invalid", 0)
	defer c.stop(net.ErrClosed)
	rotations := 0
	mobileevents.H2 = func(event mobileevents.H2Event, id uint64, pending, unread, size int, age int64) {
		if event != mobileevents.Rotate || id != c.id || pending != 3 || unread != 1 || size != frameBytes || age < 4000 {
			t.Fatalf("unexpected event %d id=%d pending=%d unread=%d bytes=%d elapsed=%d", event, id, pending, unread, size, age)
		}
		rotations++
	}
	for i := range 3 {
		s := c.openLocked([]byte{1}, 1, Duplex)
		s.firstWrite = time.Now().Add(-4 * time.Second)
		if i != 0 {
			c.watchHeaders(s)
			s.stagedAt = s.firstWrite
		}
	}
	c.openLocked([]byte{1}, 1, Upload).firstWrite = time.Now()
	c.openLocked([]byte{1}, 1, Duplex) // no bytes to send

	idrugpath.Physical.Set(false)
	if c.shouldDrain(time.Time{}) {
		t.Fatal("replaced a connection offline")
	}
	idrugpath.Physical.Set(true)
	if c.shouldDrain(time.Now()) {
		t.Fatal("ignored rotation cooldown")
	}
	c.lastHeader = time.Now()
	if c.shouldDrain(time.Time{}) {
		t.Fatal("ignored recent progress")
	}
	c.lastHeader = time.Time{}
	if !c.shouldDrain(time.Time{}) || rotations != 1 {
		t.Fatal("missed rotation")
	}
}

func TestMobileH2StalledPreface(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var pool Pool
		defer pool.Close()
		client, peer := net.Pipe()
		defer peer.Close()
		dials := 0
		tr := &http.Transport{DialTLSContext: func(context.Context, string, string) (net.Conn, error) {
			dials++
			if dials > 1 {
				return nil, errors.New("unexpected dial")
			}
			return client, nil
		}}
		req, _ := http.NewRequestWithContext(t.Context(), http.MethodGet, "https://peer.invalid/stuck", nil)
		s, err := pool.Open(t.Context(), req, Download, tr)
		if err != nil {
			t.Fatal(err)
		}
		defer s.Close()
		pending := make(chan error, 8)
		for range cap(pending) {
			go func() { _, err := pool.Open(t.Context(), req, Download, tr); pending <- err }()
		}
		synctest.Wait()
		if len(pending) > 0 {
			t.Fatal("accepted a second request without server settings")
		}
		time.Sleep(prefaceTimeout)
		synctest.Wait()
		if dials != 1 || len(pending) != cap(pending) {
			t.Fatalf("dial count %d returns %d", dials, len(pending))
		}
		for range cap(pending) {
			if err := <-pending; err == nil {
				t.Fatal("expected a preface failure")
			}
		}
	})
}

// Promotion is based on actual reads, not bytes delivered to the socket.
// The larger stream allowance must never inflate the connection window.
func TestMobileH2BulkCredit(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var d downloadFixture
		defer d.pool.Close()
		a, b := d.open(t), d.open(t)
		peer := d.peers[0]
		readWindow := func(s *Stream) {
			t.Helper()
			peer.data(t, s, make([]byte, streamWindow), false)
			var buf [streamWindow]byte
			n, err := s.Read(buf[:])
			if err != nil || n != len(buf) {
				t.Fatalf("read returned %d and %v", n, err)
			}
			synctest.Wait()
		}
		peer.headers(t, a, "200")
		peer.headers(t, b, "200")
		readWindow(a)
		readWindow(b)
		if peer.credit[a.id] != bulkWindow || peer.credit[b.id] != streamWindow || initialWindow+peer.credit[0] != connectionWindow+2*streamWindow {
			t.Fatalf("duplicate connection or bulk credit: %v", peer.credit)
		}
		a.Close()
		readWindow(b)
		if peer.credit[b.id] != streamWindow+bulkWindow || initialWindow+peer.credit[0] != connectionWindow+3*streamWindow {
			t.Fatalf("bulk credit not transferred: %v", peer.credit)
		}
		b.Close()
	})
}

// Compare emitted bytes against the public encoder, including 24-bit lengths.
// The peer can lower its advertised maximum during an outstanding write.
func TestMobileH2SendFrameSize(t *testing.T) {
	client, peer := net.Pipe()
	defer peer.Close()
	c := newSocket(client, "peer.invalid", 0)
	defer c.stop(net.ErrClosed)
	c.nextID = 1<<31 - 1
	s := c.openLocked([]byte{1}, 1, Duplex)
	var scratch dataBuffer
	if h, ok := c.next(&scratch); !ok || h.kind != http2.FrameHeaders {
		t.Fatal("missing initial headers")
	}
	if scratch != nil {
		t.Fatal("allocated DATA on a header-only stream")
	}
	data := make([]byte, 512<<10)
	for i := range data {
		data[i] = byte(i*31 + i/128)
	}
	s.out = data
	c.enqueue(s)
	c.sendWindow = int64(len(data))
	s.sendWindow = c.sendWindow
	var got, want bytes.Buffer
	writer, ref := http2.NewFramer(&got, nil), http2.NewFramer(&want, nil)
	for _, cfg := range [][2]int{{0, 16384}, {524288, 65536}, {24576, 24576}, {16384, 16384}, {32768, 32768}} {
		if cfg[0] != 0 {
			if err := c.setting(http2.Setting{ID: http2.SettingMaxFrameSize, Val: uint32(cfg[0])}); err != nil {
				t.Fatal(err)
			}
		}
		before := s.out
		frame, ok := c.next(&scratch)
		if !ok || len(before)-len(s.out) != cfg[1] {
			t.Fatalf("incorrect DATA length after %d", cfg[0])
		}
		if err := frame.write(writer, &got); err != nil {
			t.Fatal(err)
		}
		if err := ref.WriteData(s.id, false, before[:cfg[1]]); err != nil {
			t.Fatal(err)
		}
		if !bytes.Equal(got.Bytes(), want.Bytes()) {
			t.Fatal("DATA differs from HTTP/2 encoder")
		}
		if cap(scratch) > maxSendFrame+9 {
			t.Fatal("excess staging capacity")
		}
	}
}

func TestMobileH2BatchBoundaries(t *testing.T) {
	client, peer := net.Pipe()
	defer peer.Close()
	c := newSocket(client, "peer.invalid", 0)
	defer c.stop(net.ErrClosed)
	var scratch dataBuffer
	var streams [6]*Stream
	for i := range streams {
		streams[i] = c.openLocked([]byte{1}, 1, Duplex)
		if frame, ok := c.next(&scratch); !ok || frame.id != streams[i].id {
			t.Fatal("opening streams out of order")
		}
	}
	var expected, got bytes.Buffer
	reference := http2.NewFramer(&expected, nil)
	for i, s := range streams {
		s.out = bytes.Repeat([]byte{byte(i)}, 8192)
		c.enqueue(s)
		if err := reference.WriteData(s.id, false, s.out); err != nil {
			t.Fatal(err)
		}
	}
	// The fifth writer has no credit. The sixth can still make progress.
	streams[4].sendWindow = 0
	first, ok := c.next(&scratch)
	if !ok || len(first.payload) != 4*(dataPrefix+8192) {
		t.Fatal("incorrect batch size")
	}
	got.Write(first.payload)
	next, ok := c.next(&scratch)
	if !ok || next.id != streams[5].id || len(next.payload) != dataPrefix+8192 {
		t.Fatal("blocked stream prevented a sibling write")
	}
	last := bytes.Clone(next.payload)
	streams[4].sendWindow = 8192
	resumed, ok := c.next(&scratch)
	if !ok || resumed.id != streams[4].id {
		t.Fatal("missing resumed stream")
	}
	got.Write(resumed.payload)
	got.Write(last)
	if !bytes.Equal(got.Bytes(), expected.Bytes()) || c.ready != nil || c.sendWindow != initialWindow-6*8192 {
		t.Fatal("incorrect payload, outstanding credit or queue")
	}
}

// A large burst of new requests cannot delay an established writer behind
// every opening HEADERS. When that writer has no credit, HEADERS still flow.
func TestMobileH2HeaderBurstFairness(t *testing.T) {
	client, peer := net.Pipe()
	defer peer.Close()
	c := newSocket(client, "peer.invalid", 0)
	defer c.stop(net.ErrClosed)
	var scratch dataBuffer
	active := c.openLocked([]byte{1}, 1, Duplex)
	if frame, ok := c.next(&scratch); !ok || frame.id != active.id || frame.kind != http2.FrameHeaders {
		t.Fatal("missing active header")
	}
	active.out = []byte{1}
	c.enqueue(active)
	var pending [12]*Stream
	for i := range pending {
		pending[i] = c.openLocked([]byte{1}, 1, Duplex)
	}
	sent := 0
	for {
		frame, ok := c.next(&scratch)
		if !ok {
			t.Fatal("writer stopped")
		}
		if frame.kind == http2.FrameData {
			if frame.id != active.id || sent >= maxHeaderBurst {
				t.Fatal("existing DATA starved by HEADERS")
			}
			break
		}
		if frame.kind != http2.FrameHeaders || frame.id != pending[sent].id {
			t.Fatal("opening HEADERS reordered")
		}
		sent++
		if sent >= maxHeaderBurst {
			t.Fatal("header burst exceeded limit")
		}
	}
	// A zero-window writer stays queued but must never prevent the rest
	// of the increasing-ID HEADERS from being sent.
	active.out = []byte{2}
	active.sendWindow = 0
	c.enqueue(active)
	for _, s := range pending[sent:] {
		frame, ok := c.next(&scratch)
		if !ok || frame.kind != http2.FrameHeaders || frame.id != s.id {
			t.Fatal("blocked writer prevented an opening HEADERS")
		}
	}
}

// Wider windows are a global, lazy credit allowance. Repeated socket
// termination cannot leak or double-release a slot, and pressure must
// prevent new enlarged windows without altering existing wire settings.
func TestMobileH2WideWindowBudget(t *testing.T) {
	mobilebudget.ObserveTransportPressure(16_000_000, false)
	defer mobilebudget.ObserveTransportPressure(16_000_000, false)
	if wideSockets.Load() != 0 {
		t.Fatal("a prior socket leaked a wide-window reservation")
	}
	makeSocket := func() *socket {
		wire, peer := net.Pipe()
		c := newSocket(wire, "peer.invalid", 0)
		t.Cleanup(func() {
			c.stop(net.ErrClosed)
			peer.Close()
		})
		return c
	}
	var wide [wideWindowSlots]*socket
	for i := range wide {
		wide[i] = makeSocket()
		if wide[i].receiveLimit != connectionWindow || wide[i].streamLimit != streamWindow {
			t.Fatalf("slot %d did not obtain wider window", i)
		}
	}
	extra := makeSocket()
	if extra.receiveLimit != baseConnectionWindow || extra.streamLimit != baseStreamWindow || wideSockets.Load() != wideWindowSlots {
		t.Fatal("global limit did not retain the original window")
	}
	wide[0].stop(net.ErrClosed)
	wide[0].stop(net.ErrClosed)
	replacement := makeSocket()
	if replacement.receiveLimit != connectionWindow || wideSockets.Load() != wideWindowSlots {
		t.Fatal("wide-window reservation was not recycled")
	}
	wide[1].stop(net.ErrClosed)
	mobilebudget.ObserveTransportPressure(24_000_000, false)
	limited := makeSocket()
	if limited.receiveLimit != baseConnectionWindow || wide[2].receiveLimit != connectionWindow {
		t.Fatal("pressure changed existing credit or admitted a wider window")
	}
	mobilebudget.ObserveTransportPressure(19_000_000, false)
	recovered := makeSocket()
	if recovered.receiveLimit != connectionWindow || wideSockets.Load() != wideWindowSlots {
		t.Fatal("headroom not restored after pressure recovery")
	}
}

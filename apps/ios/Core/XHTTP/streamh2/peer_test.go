package streamh2

import (
	"bytes"
	"context"
	"io"
	"net"
	"net/http"
	"slices"
	"sync"
	"testing"
	"testing/synctest"

	"github.com/xtls/xray-core/common/mobilebudget"
	"golang.org/x/net/http2"
	"golang.org/x/net/http2/hpack"
)

func TestMobileH2LongDownload(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		payload := make([]byte, 2<<20+317)
		for i := range payload {
			payload[i] = byte(i*29 + i/251)
		}
		var pool Pool
		defer pool.Close()
		tr := &http.Transport{DialTLSContext: func(context.Context, string, string) (net.Conn, error) {
			client, peer := net.Pipe()
			h := http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				if n, err := w.Write(payload); n != len(payload) || err != nil {
					t.Errorf("download write: %d bytes, %v", n, err)
				}
			})
			go new(http2.Server).ServeConn(peer, &http2.ServeConnOpts{Handler: h})
			return client, nil
		}}
		s := openDownload(t, &pool, tr)
		defer s.Close()
		done := make(chan error, 1)
		go func() {
			var buf [3067]byte // straddles both 4 KiB pages and 16 KiB frames
			remaining := payload
			for len(remaining) > 0 {
				n, err := s.Read(buf[:])
				if n == 0 && err == nil {
					done <- io.ErrNoProgress
					return
				}
				if n > len(remaining) || !bytes.Equal(remaining[:n], buf[:n]) {
					done <- io.ErrUnexpectedEOF
					return
				}
				remaining = remaining[n:]
				if err != nil && !(err == io.EOF && len(remaining) == 0) {
					done <- err
					return
				}
			}
			n, err := s.Read(buf[:])
			if n != 0 || err != io.EOF {
				done <- io.ErrUnexpectedEOF
				return
			}
			done <- nil
		}()
		synctest.Wait()
		select {
		case err := <-done:
			if err != nil {
				t.Fatalf("download payload or EOF: %v", err)
			}
		default:
			t.Fatal("download stalled waiting for receive credit")
		}
	})
}

func openDownload(t *testing.T, p *Pool, tr *http.Transport) *Stream {
	t.Helper()
	req, err := http.NewRequestWithContext(t.Context(), http.MethodGet, "https://peer.invalid/data", nil)
	if err != nil {
		t.Fatal(err)
	}
	s, err := p.Open(t.Context(), req, Download, tr)
	if err != nil {
		t.Fatal(err)
	}
	synctest.Wait()
	return s
}

// Count actual wire frames. Only the peer reader updates the counters and
// tests inspect them after synctest.Wait, without a wall-clock timeout.
type downloadPeer struct {
	w              *http2.Framer
	credit, resets map[uint32]int
	requests       []uint32
	initialStream  uint32
	probes         [][8]byte
	resume         <-chan struct{}
	closed         bool
}

func (p *downloadPeer) serve(t *testing.T, conn net.Conn) {
	defer conn.Close()
	defer func() { p.closed = true }()
	var preface [len(http2.ClientPreface)]byte
	if _, err := io.ReadFull(conn, preface[:]); err != nil || string(preface[:]) != http2.ClientPreface {
		t.Errorf("client preface: %v", err)
		return
	}
	if err := p.w.WriteSettings(); err != nil {
		t.Error(err)
		return
	}
	r := http2.NewFramer(nil, conn)
	for {
		frame, err := r.ReadFrame()
		if err != nil {
			return
		}
		switch f := frame.(type) {
		case *http2.SettingsFrame:
			if !f.IsAck() {
				if err := f.ForeachSetting(func(v http2.Setting) error {
					if v.ID == http2.SettingInitialWindowSize {
						p.initialStream = v.Val
					}
					return nil
				}); err != nil {
					t.Error(err)
					return
				}
				if err := p.w.WriteSettingsAck(); err != nil {
					return
				}
			}
		case *http2.HeadersFrame:
			p.requests = append(p.requests, f.StreamID)
		case *http2.PingFrame:
			if !f.IsAck() {
				p.probes = append(p.probes, f.Data)
			}
			if p.resume != nil && f.IsAck() && f.Data[0] == 1 {
				<-p.resume
			}
		case *http2.WindowUpdateFrame:
			p.credit[f.StreamID] += int(f.Increment)
		case *http2.RSTStreamFrame:
			p.resets[f.StreamID]++
		}
	}
}

type downloadFixture struct {
	pool  Pool
	peers []*downloadPeer
}

func (d *downloadFixture) open(t *testing.T) *Stream {
	t.Helper()
	return openDownload(t, &d.pool, d.transport(t))
}

func (d *downloadFixture) transport(t *testing.T) *http.Transport {
	t.Helper()
	return &http.Transport{DialTLSContext: func(context.Context, string, string) (net.Conn, error) {
		client, peer := net.Pipe()
		p := &downloadPeer{w: http2.NewFramer(peer, nil), credit: map[uint32]int{}, resets: map[uint32]int{}}
		d.peers = append(d.peers, p)
		go p.serve(t, peer)
		return client, nil
	}}
}

func (p *downloadPeer) headers(t *testing.T, s *Stream, status string) {
	t.Helper()
	var block bytes.Buffer
	if err := hpack.NewEncoder(&block).WriteField(hpack.HeaderField{Name: ":status", Value: status}); err != nil {
		t.Fatal(err)
	}
	if err := p.w.WriteHeaders(http2.HeadersFrameParam{StreamID: s.id, BlockFragment: block.Bytes(), EndHeaders: true}); err != nil {
		t.Fatal(err)
	}
	synctest.Wait()
}

func (p *downloadPeer) data(t *testing.T, s *Stream, payload []byte, end bool) {
	t.Helper()
	for len(payload) > 0 {
		n := min(frameBytes, len(payload))
		if err := p.w.WriteData(s.id, end && n == len(payload), payload[:n]); err != nil {
			t.Fatal(err)
		}
		payload = payload[n:]
	}
	synctest.Wait()
}

func (p *downloadPeer) finish(t *testing.T, s *Stream, n int) {
	t.Helper()
	payload := bytes.Repeat([]byte{byte(s.id)}, n)
	p.data(t, s, payload, true)
	data, err := io.ReadAll(io.LimitReader(s, int64(n+1)))
	if err != nil || !bytes.Equal(data, payload) {
		t.Fatalf("stream %d got %d bytes, %v", s.id, len(data), err)
	}
	s.Close()
	synctest.Wait()
}

// Fill one stream window per request, consuming no application bytes.
func (d *downloadFixture) stall(t *testing.T, count int) *Stream {
	t.Helper()
	var first *Stream
	for range count {
		s := d.open(t)
		if first == nil {
			first = s
		}
		if len(d.peers) != 1 {
			t.Fatal("split streams before exhausting the window")
		}
		p := d.peers[0]
		p.headers(t, s, "200")
		p.data(t, s, make([]byte, streamWindow), false)
	}
	return first
}

func TestMobileH2FullReceiveWindowUsesNewSocket(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var d downloadFixture
		defer d.pool.Close()
		const stalled = connectionWindow / streamWindow
		first := d.stall(t, stalled)
		old := d.peers[0]
		next := d.open(t)
		if len(d.peers) != 2 || old.closed || len(old.requests) != stalled || len(d.peers[1].requests) != 1 {
			t.Fatalf("new request parked on a full window or displaced a live stream: sockets=%d old requests=%d", len(d.peers), len(old.requests))
		}
		fresh := d.peers[1]
		fresh.headers(t, next, "200")
		fresh.finish(t, next, streamWindow)
		first.Close()
		synctest.Wait()
		if old.closed || initialWindow+old.credit[0] != connectionWindow+streamWindow {
			t.Fatal("old connection cannot resume")
		}
	})
}

func TestMobileH2UnreadCancelRestoresConnection(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var d downloadFixture
		defer d.pool.Close()
		neighbor := d.open(t)
		p := d.peers[0]
		p.headers(t, neighbor, "200")
		victim := d.stall(t, connectionWindow/streamWindow)
		if initialWindow+p.credit[0] != connectionWindow {
			t.Fatal("unread data released credit")
		}
		victim.Close()
		victim.Close()
		synctest.Wait()
		if p.resets[victim.id] != 1 || initialWindow+p.credit[0] != connectionWindow+streamWindow {
			t.Fatalf("cancel resets=%v credit=%v", p.resets, p.credit)
		}
		p.finish(t, neighbor, streamWindow)
		if len(d.peers) != 1 {
			t.Fatal("cancel replaced the connection")
		}
	})
}

func TestMobileH2PartialCreditAtZeroWindow(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var d downloadFixture
		defer d.pool.Close()
		const partial = 4096
		first, next := d.open(t), d.open(t)
		p := d.peers[0]
		p.headers(t, next, "200")
		p.headers(t, first, "200")
		p.data(t, first, make([]byte, partial), false)
		if _, err := io.ReadFull(first, make([]byte, partial)); err != nil {
			t.Fatal(err)
		}
		synctest.Wait()
		// The initial short read was below the update threshold. While the
		// app is no longer reading, DATA exhausts both receive windows.
		p.data(t, first, make([]byte, streamWindow-partial), false)
		d.stall(t, connectionWindow/streamWindow-1)
		if p.credit[first.id] != partial || initialWindow+p.credit[0] != connectionWindow+partial {
			t.Fatalf("partial credit stranded: stream=%d connection=%d", p.credit[first.id], initialWindow+p.credit[0]-connectionWindow)
		}
		p.finish(t, next, partial)
	})
}

func TestMobileH2StatusOnlyFailsOneStream(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var d downloadFixture
		defer d.pool.Close()
		ok, bad := d.open(t), d.open(t)
		p := d.peers[0]
		p.headers(t, ok, "200")
		p.headers(t, bad, "503")
		if n, err := bad.Read(make([]byte, 1)); n != 0 || err == nil || err == io.EOF {
			t.Fatalf("503 read: %d, %v", n, err)
		}
		bad.Close()
		// DATA already in flight at RST_STREAM still uses connection credit.
		p.data(t, bad, make([]byte, frameBytes), true)
		if p.resets[bad.id] != 1 || initialWindow+p.credit[0] != connectionWindow+frameBytes {
			t.Fatalf("503 resets=%v credit=%v", p.resets, p.credit)
		}
		p.finish(t, ok, frameBytes)
		if len(d.peers) != 1 || p.closed {
			t.Fatal("503 invalidated another stream")
		}
	})
}

func TestMobileH2GoAwayDrainsAccepted(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var d downloadFixture
		defer d.pool.Close()
		accepted, rejected := d.open(t), d.open(t)
		old := d.peers[0]
		old.headers(t, accepted, "200")
		if err := old.w.WriteGoAway(accepted.id, http2.ErrCodeNo, nil); err != nil {
			t.Fatal(err)
		}
		synctest.Wait()
		if n, err := rejected.Read(make([]byte, 1)); n != 0 || err == nil || err == io.EOF {
			t.Fatalf("GOAWAY read: %d, %v", n, err)
		}
		fresh := d.open(t)
		if len(d.peers) != 2 || old.closed || len(old.requests) != 2 || len(d.peers[1].requests) != 1 {
			t.Fatal("GOAWAY caused replay, reuse, or premature closure")
		}
		next := d.peers[1]
		next.headers(t, fresh, "200")
		old.finish(t, accepted, frameBytes)
		if !old.closed {
			t.Fatal("drained GOAWAY socket left open")
		}
		next.finish(t, fresh, frameBytes)
	})
}

// A busy writer can accumulate two new HEADERS with an existing stream's
// WINDOW_UPDATE between them. Reducing the stream limit must not reorder
// the two new IDs when the writer skips over a blocked request.
func TestMobileH2SettingsKeepHeaderOrder(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var d downloadFixture
		defer d.pool.Close()
		first := d.open(t)
		p := d.peers[0]
		p.headers(t, first, "200")
		p.data(t, first, make([]byte, frameBytes), false)
		// Stop reading after the first PING ACK. The socket writer then
		// blocks on the second ACK while the inbound direction stays live.
		gate := make(chan struct{})
		p.resume = gate
		resume := sync.OnceFunc(func() { close(gate) })
		defer resume()
		for _, n := range []byte{1, 2} {
			if err := p.w.WritePing(false, [8]byte{n}); err != nil {
				t.Fatal(err)
			}
			synctest.Wait()
		}
		second := d.open(t)
		if _, err := io.ReadFull(first, make([]byte, frameBytes)); err != nil {
			t.Fatal(err)
		}
		third := d.open(t)
		canceled := d.open(t)
		canceled.Close() // its HEADERS never reached the peer
		limit := func(n uint32) {
			t.Helper()
			if err := p.w.WriteSettings(http2.Setting{ID: http2.SettingMaxConcurrentStreams, Val: n}); err != nil {
				t.Fatal(err)
			}
			synctest.Wait()
		}
		limit(1)
		resume()
		synctest.Wait()
		if len(p.requests) != 1 || p.credit[first.id] != frameBytes {
			t.Fatalf("limit bypass or blocked credit: requests=%v, credit=%v", p.requests, p.credit)
		}
		limit(3)
		if !slices.Equal(p.requests, []uint32{first.id, second.id, third.id}) {
			t.Fatalf("invalid stream ID order after SETTINGS: %v", p.requests)
		}
		p.headers(t, second, "200")
		p.headers(t, third, "200")
		p.finish(t, third, 1)
		p.finish(t, second, 1)
		if len(p.requests) != 3 || p.resets[canceled.id] != 0 {
			t.Fatal("canceled pending stream produced HEADERS or RST_STREAM")
		}
	})
}

// Replenish an already consumed partial grant while one frame remains,
// instead of forcing the peer to hit zero and wait for another round trip.
func TestMobileH2CreditBeforeZeroWindow(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var d downloadFixture
		defer d.pool.Close()
		const partial = 4096
		first := d.open(t)
		peer := d.peers[0]
		peer.headers(t, first, "200")
		peer.data(t, first, make([]byte, partial), false)
		if _, err := io.ReadFull(first, make([]byte, partial)); err != nil {
			t.Fatal(err)
		}
		synctest.Wait()
		if peer.credit[first.id] != 0 {
			t.Fatal("partial credit was not coalesced with ample window")
		}
		peer.data(t, first, make([]byte, streamWindow-frameBytes-partial), false)
		if peer.credit[first.id] != partial {
			t.Fatal("partial stream credit retained until zero")
		}
		d.stall(t, connectionWindow/streamWindow-1)
		if initialWindow+peer.credit[0] != connectionWindow+partial {
			t.Fatal("partial connection credit retained until zero")
		}
	})
}

// Verify the actual frames on the wire, not only the socket fields.
func TestMobileH2WindowProfilesOnWire(t *testing.T) {
	defer mobilebudget.ObserveTransportPressure(16_000_000, false)
	for _, tc := range []struct {
		name      string
		footprint uint64
		conn      int
		stream    int
	}{
		{"wide", 16_000_000, connectionWindow, streamWindow},
		{"pressure", 24_000_000, baseConnectionWindow, baseStreamWindow},
	} {
		t.Run(tc.name, func(t *testing.T) {
			mobilebudget.ObserveTransportPressure(tc.footprint, false)
			synctest.Test(t, func(t *testing.T) {
				var d downloadFixture
				defer d.pool.Close()
				s := d.open(t)
				defer s.Close()
				peer := d.peers[0]
				if peer.initialStream != uint32(tc.stream) || initialWindow+peer.credit[0] != tc.conn {
					t.Fatalf("wire credit stream=%d connection=%d", peer.initialStream, initialWindow+peer.credit[0])
				}
				peer.headers(t, s, "200")
				peer.finish(t, s, tc.stream)
			})
		})
	}
}

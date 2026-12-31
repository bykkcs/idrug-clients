package splithttp

import (
	"context"
	"errors"
	"io"
	stdnet "net"
	"net/http"
	"os"
	"sync"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"

	xerrors "github.com/xtls/xray-core/common/errors"
	"github.com/xtls/xray-core/common/net"
	"github.com/xtls/xray-core/transport/internet"
	"github.com/xtls/xray-core/transport/internet/reality"
	"golang.org/x/net/http2"
)

// Arm only after the handshake and a successful exchange.
type mobileH2WriteGate struct {
	stdnet.Conn
	armed, blocked atomic.Bool
	release        <-chan struct{}
}

func (g *mobileH2WriteGate) Write(p []byte) (int, error) {
	if g.armed.Load() {
		g.blocked.Store(true)
		<-g.release
	}
	return g.Conn.Write(p)
}

type mobileH2Scenario struct {
	t                *testing.T
	dest             net.Destination
	cfg              *internet.MemoryStreamConfig
	client           *DefaultDialerClient
	clients, sockets atomic.Int32
	gate             mobileH2WriteGate
	peers            [4]stdnet.Conn // physical socket IDs start at 1
	closed           [4]atomic.Bool
	release          [4]chan struct{}
	unblock          [4]func()
	streams          [13]stdnet.Conn // marker is the first payload byte
	arrived          [13]atomic.Int32
	written          [13]atomic.Bool
	hold             [13]bool
}

func runMobileH2Scenario(t *testing.T, hold []byte, run func(*mobileH2Scenario)) {
	t.Helper()
	// Keep Xray's asynchronous process logger outside the virtual clock.
	xerrors.LogInfo(t.Context(), "testing XHTTP stalled headers over net.Pipe")
	synctest.Test(t, func(t *testing.T) {
		s := &mobileH2Scenario{t: t, dest: net.TCPDestination(net.LocalHostIP, 443),
			cfg: &internet.MemoryStreamConfig{SecuritySettings: &reality.Config{}, ProtocolSettings: &Config{Mode: "stream-one", Host: "local.invalid"}},
		}
		for _, marker := range hold {
			s.hold[marker] = true
		}
		for id := range s.release {
			s.release[id] = make(chan struct{})
			s.unblock[id] = sync.OnceFunc(func() { close(s.release[id]) })
		}
		s.gate.release = s.release[1]
		manager := NewMobileXmuxManager(nil, func() XmuxConn {
			s.clients.Add(1)
			c := createHTTPClient(s.dest, s.cfg).(*DefaultDialerClient)
			c.client.Transport.(*http.Transport).DialTLSContext = func(context.Context, string, string) (stdnet.Conn, error) {
				id := s.sockets.Add(1)
				if id >= int32(len(s.peers)) {
					t.Errorf("physical socket budget exceeded: %d", id)
					return nil, stdnet.ErrClosed
				}
				local, peer := stdnet.Pipe()
				s.peers[id] = peer
				// This hook bypasses the production dialer's socket ownership.
				context.AfterFunc(c.lifetime, func() { local.Close() })
				go s.serve(id, peer)
				if id == 1 {
					s.gate.Conn = local
					return &s.gate, nil
				}
				return local, nil
			}
			return c
		})
		globalDialerMap = map[dialerConf]*XmuxManager{{s.dest, s.cfg}: manager}
		defer CloseRuntimeDialers()
		s.client = manager.newXmuxClient().XmuxConn.(*DefaultDialerClient)
		defer func() {
			for _, unblock := range s.unblock {
				unblock()
			}
			synctest.Wait()
			for i := range s.streams {
				s.stop(byte(i))
			}
		}()
		run(s)
	})
}

func (s *mobileH2Scenario) serve(id int32, peer stdnet.Conn) {
	defer s.closed[id].Store(true)
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var b [1]byte
		if _, err := io.ReadFull(r.Body, b[:]); err != nil {
			return
		}
		marker := b[0]
		if int(marker) >= len(s.arrived) || !s.arrived[marker].CompareAndSwap(0, id) {
			s.t.Errorf("unexpected or repeated marker %d on socket %d", marker, id)
			return
		}
		if s.hold[marker] {
			select {
			case <-s.release[id]:
			case <-r.Context().Done():
				return
			}
		}
		for {
			if _, err := w.Write(b[:]); err != nil {
				return
			}
			w.(http.Flusher).Flush()
			if _, err := io.ReadFull(r.Body, b[:]); err != nil {
				return
			}
		}
	})
	(&http2.Server{}).ServeConn(peer, &http2.ServeConnOpts{Handler: handler})
}

func (s *mobileH2Scenario) stop(marker byte) {
	if conn := s.streams[marker]; conn != nil {
		conn.Close()
		s.streams[marker] = nil
	}
}

func (s *mobileH2Scenario) open(marker byte, socket int32) {
	s.t.Helper()
	conn, err := Dial(s.t.Context(), s.dest, s.cfg)
	if err != nil {
		s.t.Fatal(err)
	}
	s.streams[marker] = conn
	go func() {
		if n, err := conn.Write([]byte{marker}); err != nil || n != 1 {
			s.t.Errorf("stream %d write: n=%d err=%v", marker, n, err)
			return
		}
		s.written[marker].Store(true)
	}()
	synctest.Wait()
	if got := s.arrived[marker].Load(); got != socket || s.written[marker].Load() != (socket != 0) {
		s.t.Fatalf("stream %d expected socket %d, got %d, write completed=%v", marker, socket, got, s.written[marker].Load())
	}
}

// A follow-up byte checks an existing stream without opening a new request.
func (s *mobileH2Scenario) echo(marker, payload byte) {
	s.t.Helper()
	conn := s.streams[marker]
	var b [1]byte
	done := make(chan error, 1)
	go func() {
		if payload != marker {
			if _, err := conn.Write([]byte{payload}); err != nil {
				done <- err
				return
			}
		}
		_, err := io.ReadFull(conn, b[:])
		done <- err
	}()
	synctest.Wait()
	select {
	case err := <-done:
		if err != nil || b[0] != payload {
			s.t.Fatalf("stream %d expected %d, got %d, error %v", marker, payload, b[0], err)
		}
	default:
		s.t.Fatalf("stream %d stalled waiting for %d", marker, payload)
	}
}

func (s *mobileH2Scenario) drain(id int32, first, last byte) {
	s.t.Helper()
	s.unblock[id]()
	synctest.Wait()
	for marker := first; marker <= last; marker++ {
		if s.arrived[marker].Load() != id || !s.written[marker].Load() {
			s.t.Fatalf("stream %d failed to drain on socket %d", marker, id)
		}
		s.echo(marker, marker)
		s.stop(marker)
	}
	synctest.Wait()
}

func (s *mobileH2Scenario) checkPool(want int32) {
	s.t.Helper()
	if s.clients.Load() != 1 || s.sockets.Load() != want || s.client.IsClosed() {
		s.t.Fatalf("expected one live client and %d socket dials, clients=%d sockets=%d closed=%v", want, s.clients.Load(), s.sockets.Load(), s.client.IsClosed())
	}
}

func TestMobileH2StalledHeadersRotateOnceAndDrain(t *testing.T) {
	// Delayed responses on socket 1 are isolated at admission. Once
	// healthy again, that socket may serve new requests; it is not retired.
	runMobileH2Scenario(t, []byte{1, 2, 3}, func(s *mobileH2Scenario) {
		for i := byte(1); i <= 3; i++ {
			s.open(i, 1)
		}
		time.Sleep(2*time.Second + time.Millisecond)
		synctest.Wait()
		s.checkPool(1) // no speculative connection without a new request
		s.open(4, 2)
		s.echo(4, 4)
		s.open(5, 2)
		s.echo(5, 5)
		if s.closed[1].Load() {
			t.Fatal("closed previously admitted streams")
		}
		s.drain(1, 1, 3)
		s.open(7, 1)
		s.echo(7, 7)
		s.echo(4, 100)
		s.checkPool(2)
	})
}

func TestMobileH2BlockedHeaderWriteRotateOnceAndDrain(t *testing.T) {
	runMobileH2Scenario(t, nil, func(s *mobileH2Scenario) { s.blockedWriteRotation() })
}

func (s *mobileH2Scenario) blockedWriteRotation() {
	s.open(0, 1)
	s.echo(0, 0)
	s.gate.armed.Store(true)
	const want = 0 // The transport cannot consume request bodies before HEADERS.
	for i := byte(1); i <= 3; i++ {
		s.open(i, want)
	}
	if !s.gate.blocked.Load() {
		s.t.Fatal("no HEADERS write on the first socket")
	}
	time.Sleep(2 * time.Second)
	s.open(4, want)
	time.Sleep(2 * time.Second)
	synctest.Wait()
	s.checkPool(1)
	s.open(5, 2)
	s.echo(5, 5)
	s.open(6, 2)
	s.echo(6, 6)
	if s.closed[1].Load() {
		s.t.Fatal("old socket closed with active streams")
	}
	s.drain(1, 1, 4)
	s.stop(0)
	synctest.Wait()
	if !s.closed[1].Load() {
		s.t.Fatal("old socket still open after its last stream closed")
	}
	s.open(7, 2)
	s.echo(7, 7)
	s.checkPool(2)
}

// A timed-out stream must fail only once, without resubmitting its body
// or terminating the working streams on the same connection.
func (s *mobileH2Scenario) expired(first, last byte) {
	s.t.Helper()
	for marker := first; marker <= last; marker++ {
		if _, err := s.streams[marker].Read(make([]byte, 1)); !errors.Is(err, os.ErrDeadlineExceeded) {
			s.t.Fatalf("expected stream %d to expire, got %v", marker, err)
		}
		s.stop(marker)
	}
}

func TestMobileH2RepeatedStall(t *testing.T) {
	for _, old := range []string{"pending", "live", "peer_closed"} {
		t.Run(old, func(t *testing.T) {
			runMobileH2Scenario(t, []byte{1, 2, 3, 5, 6, 7}, func(s *mobileH2Scenario) {
				s.open(0, 1)
				s.echo(0, 0)
				for i := byte(1); i <= 3; i++ {
					s.open(i, 1)
				}
				time.Sleep(4 * time.Second)
				s.echo(0, 100) // Body progress alone doesn't unblock new requests.
				s.open(4, 2)
				s.echo(4, 4)

				switch old {
				case "live":
					s.drain(1, 1, 3)
					s.echo(0, 101)
				case "peer_closed":
					s.peers[1].Close()
					synctest.Wait()
					for i := byte(0); i <= 3; i++ {
						s.stop(i)
					}
					s.echo(4, 104)
				}
				s.checkPool(2)
				if old == "live" {
					// Recovered socket 1 is preferred to another handshake.
					for i := byte(5); i <= 7; i++ {
						s.open(i, 1)
						s.echo(i, i)
					}
					s.echo(0, 102)
					s.echo(4, 105)
					s.checkPool(2)
					return
				}
				for i := byte(5); i <= 7; i++ {
					s.open(i, 2)
				}
				time.Sleep(4 * time.Second)
				synctest.Wait()
				s.checkPool(2)
				// Both candidates are delayed (or the old peer is gone). A
				// new open can create a third socket after bounded expansion.
				s.open(8, 3)
				s.echo(8, 8)
				s.echo(4, 104)
				s.open(11, 3)
				s.echo(11, 11)
				s.checkPool(3)
				time.Sleep(11 * time.Second)
				synctest.Wait()
				if old == "pending" {
					s.expired(1, 3)
					s.echo(0, 102)
					s.stop(0)
				}
				s.expired(5, 7)
				s.echo(4, 105)
				s.echo(8, 108)
				s.checkPool(3)
			})
		})
	}
}

//go:build tunnel

package splithttp

import (
	"context"
	"io"
	stdnet "net"
	"net/http"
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

// Arm only after the handshake and a successful exchange. The first blocked
// HEADERS write holds HTTP/2's request lock before any of the new body reads.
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

func TestMobileH2StalledHeadersRotateOnceAndDrain(t *testing.T) {
	testMobileH2Stall(t, false)
}

func TestMobileH2BlockedHeaderWriteRotateOnceAndDrain(t *testing.T) {
	testMobileH2Stall(t, true)
}

func testMobileH2Stall(t *testing.T, blockWrite bool) {
	t.Helper()
	// Start Xray's process logger outside the virtual clock.
	xerrors.LogInfo(t.Context(), "testing XHTTP stalled headers over net.Pipe")
	synctest.Test(t, func(t *testing.T) {
		dest := net.TCPDestination(net.LocalHostIP, 443)
		cfg := &internet.MemoryStreamConfig{SecuritySettings: &reality.Config{}, ProtocolSettings: &Config{
			Mode: "stream-one", Host: "local.invalid",
		}}
		release := make(chan struct{})
		unblock := sync.OnceFunc(func() { close(release) })
		gate := &mobileH2WriteGate{release: release}
		var clients, sockets atomic.Int32
		var firstClosed atomic.Bool
		var arrived [8]atomic.Int32
		manager := NewMobileXmuxManager(nil, func() XmuxConn {
			clients.Add(1)
			c := createHTTPClient(dest, cfg).(*DefaultDialerClient)
			c.client.Transport.(*http.Transport).DialTLSContext = func(context.Context, string, string) (stdnet.Conn, error) {
				id := sockets.Add(1)
				local, peer := stdnet.Pipe()
				// This hook bypasses the production dialer's socket ownership.
				context.AfterFunc(c.lifetime, func() { local.Close() })
				handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					var b [1]byte
					if _, err := io.ReadFull(r.Body, b[:]); err != nil {
						t.Error(err)
						return
					}
					if int(b[0]) >= len(arrived) || !arrived[b[0]].CompareAndSwap(0, id) {
						t.Errorf("unexpected or repeated marker %d on socket %d", b[0], id)
						return
					}
					if id == 1 && !blockWrite {
						// GotConn and upload succeeded, but no response headers.
						select {
						case <-release:
						case <-r.Context().Done():
							return
						}
					}
					w.Write(b[:])
					w.(http.Flusher).Flush()
					<-r.Context().Done()
				})
				go func() {
					(&http2.Server{}).ServeConn(peer, &http2.ServeConnOpts{Handler: handler})
					if id == 1 {
						firstClosed.Store(true)
					}
				}()
				if id == 1 && blockWrite {
					gate.Conn = local
					return c.mobileConn(gate), nil
				}
				return c.mobileConn(local), nil
			}
			return c
		})
		globalDialerMap = map[dialerConf]*XmuxManager{{dest, cfg}: manager}
		defer CloseRuntimeDialers()
		client := manager.newXmuxClient().XmuxConn.(*DefaultDialerClient)
		var streams [8]stdnet.Conn
		var written [8]atomic.Bool
		defer func() {
			unblock()
			synctest.Wait()
			for _, conn := range streams {
				if conn != nil {
					conn.Close()
				}
			}
		}()
		open := func(marker byte) {
			t.Helper()
			conn, err := Dial(t.Context(), dest, cfg)
			if err != nil {
				t.Fatal(err)
			}
			streams[marker] = conn
			go func() {
				if n, err := conn.Write([]byte{marker}); err != nil || n != 1 {
					t.Errorf("stream %d write: n=%d err=%v", marker, n, err)
					return
				}
				written[marker].Store(true)
			}()
			synctest.Wait()
		}
		checkArrival := func(marker byte, socket int32) {
			t.Helper()
			if got := arrived[marker].Load(); got != socket || written[marker].Load() != (socket != 0) {
				t.Fatalf("stream %d expected socket %d, got %d, write completed=%v", marker, socket, got, written[marker].Load())
			}
		}
		readEcho := func(marker byte, socket int32) {
			t.Helper()
			checkArrival(marker, socket)
			var b [1]byte
			done := make(chan error, 1)
			go func() {
				_, err := io.ReadFull(streams[marker], b[:])
				done <- err
			}()
			synctest.Wait()
			select {
			case err := <-done:
				if err != nil || b[0] != marker {
					t.Fatalf("stream %d received %d, error %v", marker, b[0], err)
				}
			default:
				t.Fatalf("stream %d still waiting for the response", marker)
			}
		}

		want := int32(1)
		if blockWrite {
			open(0)
			readEcho(0, 1)
			gate.armed.Store(true)
			want = 0 // No body can be consumed while writing HEADERS.
		}
		for marker := byte(1); marker <= 3; marker++ {
			open(marker)
			checkArrival(marker, want)
		}
		if blockWrite && !gate.blocked.Load() {
			t.Fatal("first socket never attempted to write HEADERS")
		}
		time.Sleep(2 * time.Second)
		open(4)
		checkArrival(4, want)
		time.Sleep(2 * time.Second)
		synctest.Wait()
		if sockets.Load() != 1 {
			t.Fatal("transport dialed before the next request")
		}
		open(5)
		readEcho(5, 2)
		open(6)
		readEcho(6, 2)
		if firstClosed.Load() {
			t.Fatal("retired socket closed while it still had live streams")
		}

		// New streams succeed even before the old socket recovers.
		unblock()
		synctest.Wait()
		for marker := byte(1); marker <= 4; marker++ {
			readEcho(marker, 1)
			streams[marker].Close()
			streams[marker] = nil
		}
		if blockWrite {
			streams[0].Close()
			streams[0] = nil
		}
		synctest.Wait()
		if !firstClosed.Load() {
			t.Fatal("retired socket still open after its last stream closed")
		}
		open(7)
		readEcho(7, 2)
		if clients.Load() != 1 || sockets.Load() != 2 || client.IsClosed() {
			t.Fatalf("expected one live client and two sockets, clients=%d sockets=%d closed=%v", clients.Load(), sockets.Load(), client.IsClosed())
		}
	})
}

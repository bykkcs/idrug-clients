//go:build tunnel

package splithttp

import (
	"bytes"
	"context"
	"io"
	"net"
	"net/http"
	"runtime"
	"sync"
	"sync/atomic"
	"testing"
	"testing/synctest"

	xerrors "github.com/xtls/xray-core/common/errors"
	xnet "github.com/xtls/xray-core/common/net"
	"github.com/xtls/xray-core/transport/internet"
	"github.com/xtls/xray-core/transport/internet/reality"
	"golang.org/x/net/http2"
)

// Answer HEADERS immediately but don't consume DATA. Exercise backpressure
// separately for exhausted stream credit and exhausted connection credit.
func TestMobileH2BlockedUpload(t *testing.T) {
	xerrors.LogInfo(t.Context(), "testing XHTTP flow control over net.Pipe")
	t.Run("stream55", func(t *testing.T) { testBlockedUpload(t, 55, false) })
	t.Run("connection192", func(t *testing.T) { testBlockedUpload(t, 192, true) })
}

func testBlockedUpload(t *testing.T, streams int, connection bool) {
	synctest.Test(t, func(t *testing.T) {
		const prefix, size = 8 << 10, 64 << 10
		// Different slices of one immutable input isolate transport allocations
		// from application buffers, and detect cross-stream corruption.
		input := make([]byte, size+streams)
		for i := range input {
			input[i] = byte(i*13 + i/137)
		}
		release := make(chan struct{})
		unblock := sync.OnceFunc(func() { close(release) })
		var dials, requests, delivered atomic.Int32
		handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			requests.Add(1)
			// Confirm SETTINGS and HEADERS without consuming even one byte of
			// the initial credit or generating a premature WINDOW_UPDATE.
			w.Write([]byte{1})
			w.(http.Flusher).Flush()
			select {
			case <-r.Context().Done():
				return
			case <-release:
			}
			var marker [prefix]byte
			if _, err := io.ReadFull(r.Body, marker[:]); err != nil {
				t.Errorf("prefix: %v", err)
				return
			}
			i := int(marker[0])
			got := make([]byte, size)
			if _, err := io.ReadFull(r.Body, got); i >= streams || err != nil || !bytes.Equal(got, input[i:i+size]) {
				t.Errorf("stream %d invalid payload: %v", i, err)
				return
			}
			delivered.Add(1)
			w.Write(marker[:1])
			w.(http.Flusher).Flush()
			<-r.Context().Done()
		})
		server := &http2.Server{
			MaxConcurrentStreams:         256,
			MaxReadFrameSize:             size,
			MaxUploadBufferPerStream:     prefix,
			MaxUploadBufferPerConnection: int32(streams * prefix * 2),
		}
		if connection {
			server.MaxUploadBufferPerStream = prefix + size
			server.MaxUploadBufferPerConnection = int32(streams * prefix)
		}
		dest := xnet.TCPDestination(xnet.LocalHostIP, 443)
		cfg := &internet.MemoryStreamConfig{
			SecuritySettings: &reality.Config{}, ProtocolSettings: &Config{Mode: "stream-one", Host: "local.invalid"},
		}
		manager := NewMobileXmuxManager(nil, func() XmuxConn {
			c := createHTTPClient(dest, cfg).(*DefaultDialerClient)
			c.client.Transport.(*http.Transport).DialTLSContext = func(context.Context, string, string) (net.Conn, error) {
				dials.Add(1)
				local, peer := net.Pipe()
				context.AfterFunc(c.lifetime, func() { local.Close() })
				go server.ServeConn(peer, &http2.ServeConnOpts{Handler: handler})
				return local, nil
			}
			return c
		})
		globalDialerMap = map[dialerConf]*XmuxManager{{dest, cfg}: manager}
		defer CloseRuntimeDialers()
		lease := manager.newXmuxClient()
		type result struct {
			n   int
			err error
		}
		conns := make([]net.Conn, streams)
		done := make([]chan result, streams)
		defer func() {
			for _, conn := range conns {
				if conn != nil {
					conn.Close()
				}
			}
			synctest.Wait()
			unblock()
		}()
		var marker [prefix]byte
		for i := range streams {
			conn, err := Dial(t.Context(), dest, cfg)
			if err != nil {
				t.Fatal(err)
			}
			conns[i], done[i] = conn, make(chan result, 1)
			marker[0] = byte(i)
			if n, err := conn.Write(marker[:]); n != prefix || err != nil {
				t.Fatalf("stream %d priming: %d, %v", i, n, err)
			}
			var ready [1]byte
			if _, err := io.ReadFull(conn, ready[:]); err != nil || ready[0] != 1 {
				t.Fatalf("stream %d not ready: %v, %v", i, ready, err)
			}
		}
		sample := func() int64 {
			synctest.Wait()
			runtime.GC()
			runtime.GC()
			var stats runtime.MemStats
			runtime.ReadMemStats(&stats)
			return int64(stats.HeapAlloc)
		}
		before := sample()
		if dials.Load() != 1 || int(requests.Load()) != streams || int(lease.Running.Load()) != streams {
			t.Fatalf("dials=%d requests=%d reservations=%d", dials.Load(), requests.Load(), lease.Running.Load())
		}
		for i, conn := range conns {
			go func() {
				n, err := conn.Write(input[i : i+size])
				done[i] <- result{n, err}
			}()
		}
		after := sample()
		early := 0
		for _, ch := range done {
			early += len(ch)
		}
		t.Logf("streams=%d blockedPayloadBytes=%d earlyWrites=%d heapDelta=%d", streams, streams*size, early, after-before)
		if early != 0 {
			t.Fatalf("%d uploads completed without flow-control credit", early)
		}
		first := 0
		if connection {
			// A reset must wake one waiting writer without opening the gate.
			conns[0].Close()
			conns[0].Close()
			conns[0] = nil
			synctest.Wait()
			select {
			case got := <-done[0]:
				if got.n != 0 || got.err == nil {
					t.Fatalf("reset returned %+v", got)
				}
			default:
				t.Fatal("canceled writer still waiting for flow control")
			}
			first = 1
			if int(lease.Running.Load()) != streams-first {
				t.Fatalf("repeated close released the wrong number of reservations: %d", lease.Running.Load())
			}
		}
		unblock()
		synctest.Wait()
		if int(delivered.Load()) != streams-first {
			t.Fatalf("resume delivered %d of %d uploads", delivered.Load(), streams-first)
		}
		for i := first; i < streams; i++ {
			got := <-done[i]
			if got.err != nil || got.n != size {
				t.Fatalf("stream %d write: %+v", i, got)
			}
			var ack [1]byte
			if _, err := io.ReadFull(conns[i], ack[:]); err != nil || ack[0] != byte(i) {
				t.Fatalf("stream %d invalid acknowledgement %v: %v", i, ack, err)
			}
			conns[i].Close()
			conns[i].Close()
			conns[i] = nil
		}
		synctest.Wait()
		if dials.Load() != 1 || lease.Running.Load() != 0 {
			t.Fatalf("dials=%d outstanding reservations=%d", dials.Load(), lease.Running.Load())
		}
	})
}

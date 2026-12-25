package splithttp

import (
	"bytes"
	"context"
	"io"
	"net"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"

	xerrors "github.com/xtls/xray-core/common/errors"
	xnet "github.com/xtls/xray-core/common/net"
	"github.com/xtls/xray-core/transport/internet"
	"github.com/xtls/xray-core/transport/internet/reality"
	"github.com/xtls/xray-core/transport/internet/stat"
	"golang.org/x/net/http2"
)

// Exercise Dial against the pinned Xray requestHandler, including its upload
// queue. Only the physical dial is replaced: no listener, DNS or TLS handshake.
func TestMobileH2Interop(t *testing.T) {
	xerrors.LogInfo(t.Context(), "testing XHTTP interoperability over net.Pipe")
	for _, mode := range []string{"stream-one", "stream-up"} {
		for _, placement := range []string{PlacementPath, PlacementHeader} {
			for _, method := range []string{http.MethodPost, http.MethodOptions} {
				t.Run(mode+"/"+placement+"/"+method, func(t *testing.T) {
					synctest.Test(t, func(t *testing.T) { testXrayH2Interop(t, mode, placement, method) })
				})
			}
		}
	}
}

func testXrayH2Interop(t *testing.T, mode, placement, method string) {
	const padding = 128
	cfg := &Config{
		Mode: mode, Host: "edge.invalid", Path: "/mobile/client path?group=alpha%2Fbeta",
		Headers:              map[string]string{"User-Agent": "XHTTP test/1", "X-Profile": "ios"},
		XPaddingBytes:        &RangeConfig{From: padding, To: padding},
		ScStreamUpServerSecs: &RangeConfig{From: 1, To: 1},
		SessionIDPlacement:   placement,
	}
	// Keep the default POST path and check that OPTIONS reaches the Xray
	// uplink handler instead of being consumed as a CORS preflight.
	if method != http.MethodPost {
		cfg.UplinkHTTPMethod = method
	}
	if placement == PlacementHeader {
		cfg.XPaddingObfsMode = true
		cfg.XPaddingMethod = string(PaddingMethodRepeatX)
		cfg.XPaddingPlacement = PlacementHeader
		cfg.XPaddingHeader = "X-Padding"
	}
	accepted := make(chan stat.Connection, 2)
	server := &requestHandler{
		config: cfg, host: cfg.Host, path: cfg.GetNormalizedPath(), sessionMu: new(sync.Mutex),
		ln: &Listener{config: cfg, addConn: func(conn stat.Connection) { accepted <- conn }},
	}
	type meta struct{ method, session string }
	requests := make(chan meta, 4)
	var active, dials atomic.Int32
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		active.Add(1)
		defer active.Add(-1)
		if r.ProtoMajor != 2 || r.Host != cfg.Host || !strings.HasPrefix(r.URL.Path, server.path) || r.URL.Query().Get("group") != "alpha/beta" {
			t.Errorf("unexpected XHTTP target: %s %s %s", r.Proto, r.Host, r.URL)
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		session, seq := cfg.ExtractMetaFromRequest(r, server.path)
		path := server.path
		if placement == PlacementPath {
			path += session
		}
		if r.URL.Path != path || seq != "" || r.UserAgent() != "XHTTP test/1" || r.Header.Get("X-Profile") != "ios" {
			t.Errorf("invalid XHTTP path or metadata for %s", r.Method)
		}
		if grpc := r.Header.Get("Content-Type") == "application/grpc"; grpc != (r.Method == method) {
			t.Errorf("wrong content type for %s", r.Method)
		}
		pad, _ := cfg.ExtractXPaddingFromRequest(r, cfg.XPaddingObfsMode)
		if pad != strings.Repeat("X", padding) || (cfg.XPaddingObfsMode && r.Header.Get("X-Padding") != pad) || (!cfg.XPaddingObfsMode && r.Referer() == "") {
			t.Errorf("invalid XHTTP padding for %s", r.Method)
		}
		requests <- meta{r.Method, session}
		// The handler parses RemoteAddr as a TCP endpoint. Supply a numeric
		// address instead of net.Pipe's non-address string.
		r.RemoteAddr = "127.0.0.1:49152"
		server.ServeHTTP(w, r)
	})
	dest := xnet.TCPDestination(xnet.LocalHostIP, 443)
	settings := &internet.MemoryStreamConfig{SecuritySettings: &reality.Config{}, ProtocolSettings: cfg}
	manager := NewMobileXmuxManager(nil, func() XmuxConn {
		c := createHTTPClient(dest, settings).(*DefaultDialerClient)
		c.client.Transport.(*http.Transport).DialTLSContext = func(context.Context, string, string) (net.Conn, error) {
			dials.Add(1)
			client, peer := net.Pipe()
			context.AfterFunc(c.lifetime, func() { client.Close() })
			go new(http2.Server).ServeConn(peer, &http2.ServeConnOpts{Handler: handler})
			return client, nil
		}
		return c
	})
	globalDialerMap = map[dialerConf]*XmuxManager{{dest, settings}: manager}
	if mode == "stream-up" {
		// Xray's server starts a 30-second reaper even when a session
		// immediately connects. Let it and the padding worker exit after
		// shutdown on synctest's virtual clock.
		defer time.Sleep(31 * time.Second)
	}
	defer CloseRuntimeDialers()
	lease := manager.newXmuxClient()
	client, err := Dial(t.Context(), dest, settings)
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	synctest.Wait()
	want := 1
	if mode == "stream-up" {
		want = 2
	}
	if dials.Load() != 1 || len(accepted) != 1 || len(requests) != want || int(active.Load()) != want {
		t.Fatalf("dials=%d accepted=%d requests=%d active=%d", dials.Load(), len(accepted), len(requests), active.Load())
	}
	peer := <-accepted
	defer peer.Close()
	a := <-requests
	if mode == "stream-one" {
		if a.method != method || a.session != "" {
			t.Fatal("stream-one must use a single sessionless uplink")
		}
	} else {
		b := <-requests
		if a.method == method {
			a, b = b, a
		}
		if a.method != http.MethodGet || b.method != method || a.session == "" || a.session != b.session {
			t.Fatal("download and upload did not share the same session")
		}
		if _, ok := server.sessions.Load(a.session); !ok {
			t.Fatal("missing active Xray session")
		}
		// The upload response periodically sends padding. It must not be
		// delivered to the consumer of the download stream.
		time.Sleep(2 * time.Second)
	}
	// Both directions exceed a stream window and run concurrently.
	done := make(chan error, 4)
	transfer := func(from, to net.Conn, seed byte) {
		data := make([]byte, 128<<10+137)
		for i := range data {
			data[i] = seed + byte(i*29+i/257)
		}
		go func() {
			n, err := from.Write(data)
			if err == nil && n != len(data) {
				err = io.ErrShortWrite
			}
			done <- err
		}()
		go func() {
			got := make([]byte, len(data))
			_, err := io.ReadFull(to, got)
			if err == nil && !bytes.Equal(data, got) {
				err = io.ErrUnexpectedEOF
			}
			done <- err
		}()
	}
	transfer(client, peer, 0x15)
	transfer(peer, client, 0x8e)
	synctest.Wait()
	if len(done) != 4 {
		t.Fatalf("transfers completed %d/4", len(done))
	}
	for range 4 {
		if err := <-done; err != nil {
			t.Fatal(err)
		}
	}
	client.Close()
	synctest.Wait()
	if _, ok := server.sessions.Load(a.session); ok || active.Load() != 0 || lease.Running.Load() != 0 || lease.XmuxConn.IsClosed() {
		t.Fatalf("close: session=%t active=%d reservations=%d retired=%t", ok, active.Load(), lease.Running.Load(), lease.XmuxConn.IsClosed())
	}
}

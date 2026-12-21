package splithttp

import (
	"bytes"
	"context"
	"io"
	"net"
	"net/http"
	"os"
	"runtime"
	"strconv"
	"sync/atomic"
	"testing"
	"time"

	xnet "github.com/xtls/xray-core/common/net"
	"github.com/xtls/xray-core/transport/internet"
	"github.com/xtls/xray-core/transport/internet/reality"
	"github.com/xtls/xray-core/transport/internet/splithttp/streamh2"
	"golang.org/x/net/http2"
)

// Measure live heap after all streams have exchanged their first bytes.
// Both endpoints of the one net.Pipe are included. AUDIT_H2_BLOCK varies
// the later writes at fixed total bytes; no DNS or system sockets are used.
func TestAuditStreamScratch(t *testing.T) {
	if raw := os.Getenv("AUDIT_H2_SCRATCH"); raw == "" {
		t.Skip("set AUDIT_H2_SCRATCH=1 to measure idle streams and verify uploads")
	} else if raw != "1" {
		t.Fatalf("invalid AUDIT_H2_SCRATCH=%q, expected 1", raw)
	}
	defer runtime.GOMAXPROCS(runtime.GOMAXPROCS(1))
	const streams = 55
	const perStream = 2 << 20
	const total = streams * perStream
	chunk := 64 << 10
	if block := os.Getenv("AUDIT_H2_BLOCK"); block != "" {
		n, err := strconv.Atoi(block)
		if err != nil || n < 8192 || n > 65536 || perStream%n != 0 {
			t.Fatalf("invalid AUDIT_H2_BLOCK=%q, expected 8192, 16384, 32768 or 65536", block)
		}
		chunk = n
	}
	rounds := perStream / chunk
	content := make([]byte, chunk)
	for i := range content {
		content[i] = byte(i*31 + i/211)
	}
	start := make(chan struct{})
	c := createHTTPClient(xnet.TCPDestination(xnet.LocalHostIP, 443), &internet.MemoryStreamConfig{
		SecuritySettings: &reality.Config{}, ProtocolSettings: &Config{Mode: "stream-one"},
	}).(*DefaultDialerClient)
	defer c.Close()
	tr := c.client.Transport.(*http.Transport)
	var dials atomic.Int32
	var accepted, delivered atomic.Int64
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.ProtoMajor != 2 {
			t.Errorf("unexpected HTTP version %d", r.ProtoMajor)
			return
		}
		var tag [1]byte
		if _, err := io.ReadFull(r.Body, tag[:]); err != nil {
			t.Errorf("stream marker: %v", err)
			return
		}
		w.WriteHeader(http.StatusOK)
		// Reading this echo proves the stream is beyond the response-header wait.
		if _, err := w.Write(tag[:]); err != nil {
			t.Error(err)
			return
		}
		w.(http.Flusher).Flush()
		select {
		case <-start:
		case <-r.Context().Done():
			return
		}
		// Allocate the receiver's verification buffer only after the idle sample.
		buf := make([]byte, chunk)
		for j := range rounds {
			n, err := io.ReadFull(r.Body, buf)
			if err != nil || !bytes.Equal(content, buf) {
				t.Errorf("corrupt upload stream %d chunk %d: %v", tag[0], j, err)
				return
			}
			delivered.Add(int64(n))
		}
		var last [1]byte
		if n, err := io.ReadFull(r.Body, last[:]); n != 0 || err != io.EOF {
			t.Errorf("stream %d invalid EOF: n=%d err=%v", tag[0], n, err)
			return
		}
		accepted.Add(1)
		if _, err := w.Write(tag[:]); err != nil {
			t.Error(err)
		}
	})
	tr.DialTLSContext = func(context.Context, string, string) (net.Conn, error) {
		dials.Add(1)
		local, peer := net.Pipe()
		context.AfterFunc(c.lifetime, func() { local.Close() })
		// With Go 1.27 x/net/http2 delegates ServeConn to net/http.Server.
		// Leave the peer's advertised max frame size at its default.
		go new(http2.Server).ServeConn(peer, &http2.ServeConnOpts{Handler: handler})
		return local, nil
	}
	const url = "https://local.invalid/"
	sample := func() runtime.MemStats {
		runtime.GC()
		runtime.GC()
		var m runtime.MemStats
		runtime.ReadMemStats(&m)
		return m
	}
	before := sample()
	var links [streams]*streamh2.Stream
	for i := range streams {
		link, err := c.openH2(t.Context(), url, "", streamh2.Duplex)
		if err != nil {
			t.Fatalf("open stream %d: %v", i, err)
		}
		defer link.Close()
		if n, err := link.Write([]byte{byte(i)}); n != 1 || err != nil {
			t.Fatalf("stream %d marker: n=%d err=%v", i, n, err)
		}
		var echo [1]byte
		if _, err := io.ReadFull(link, echo[:]); err != nil || echo[0] != byte(i) {
			t.Fatalf("missing echo for %d: %v", i, err)
		}
		links[i] = link
	}
	idle := sample()
	delta := int64(idle.HeapAlloc) - int64(before.HeapAlloc)
	const maxIdleHeap = 5 << 20
	if delta > maxIdleHeap {
		t.Fatalf("%d idle streams grew live heap by %d bytes, limit %d", streams, delta, maxIdleHeap)
	}
	started := time.Now()
	close(start)
	complete := make(chan error, streams)
	for _, link := range links {
		go func() {
			for range rounds {
				n, err := link.Write(content)
				if err != nil || n != len(content) {
					if err == nil {
						err = io.ErrShortWrite
					}
					complete <- err
					return
				}
			}
			complete <- link.CloseWrite()
		}()
	}
	for range streams {
		if err := <-complete; err != nil {
			t.Fatal(err)
		}
	}
	for i, link := range links {
		data, err := io.ReadAll(io.LimitReader(link, 2))
		if err != nil || len(data) != 1 || data[0] != byte(i) {
			t.Fatalf("bad stream acknowledgement %d: %v", i, err)
		}
	}
	elapsed := time.Since(started)
	var end runtime.MemStats
	runtime.ReadMemStats(&end)
	if dials.Load() != 1 || accepted.Load() != streams || delivered.Load() != total {
		t.Fatalf("connections=%d EOFs=%d bytes=%d", dials.Load(), accepted.Load(), delivered.Load())
	}
	t.Logf("streams=%d blockBytes=%d heapDelta=%d heapPerStream=%d verifiedBytes=%d elapsedMs=%.1f MiB/s=%.2f gc=%d",
		streams, chunk, delta, delta/streams, total, elapsed.Seconds()*1e3,
		total/(1<<20)/elapsed.Seconds(), end.NumGC-idle.NumGC)
	runtime.KeepAlive(content)
}

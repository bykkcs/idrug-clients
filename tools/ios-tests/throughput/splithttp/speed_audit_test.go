package splithttp

import (
	"context"
	"io"
	"net"
	"net/http"
	"testing"
	"testing/synctest"
	"time"

	xnet "github.com/xtls/xray-core/common/net"
	"github.com/xtls/xray-core/transport/internet"
	"github.com/xtls/xray-core/transport/internet/reality"
	"golang.org/x/net/http2"
)

// A one-way delay on the client's writes models the whole RTT for HTTP/2
// flow control. Do not sleep in Write: frames in flight must overlap.
type auditFrame struct {
	at time.Time
	p  []byte
}
type auditWire struct {
	net.Conn
	queue chan auditFrame
	delay time.Duration
	done  chan struct{}
}

func (w *auditWire) Write(p []byte) (int, error) {
	select {
	case w.queue <- auditFrame{time.Now().Add(w.delay), append([]byte(nil), p...)}:
		return len(p), nil
	case <-w.done:
		return 0, net.ErrClosed
	}
}

func (w *auditWire) relay() {
	for {
		select {
		case f := <-w.queue:
			time.Sleep(time.Until(f.at))
			if _, err := w.Conn.Write(f.p); err != nil {
				return
			}
		case <-w.done:
			return
		}
	}
}

func TestAuditH2(t *testing.T) {
	for _, delay := range []time.Duration{40 * time.Millisecond, 100 * time.Millisecond} {
		for _, size := range []int{32 << 10, 0, 128 << 10} {
			synctest.Test(t, func(t *testing.T) {
				c := createHTTPClient(xnet.TCPDestination(xnet.LocalHostIP, 443), &internet.MemoryStreamConfig{SecuritySettings: &reality.Config{}, ProtocolSettings: &Config{}}).(*DefaultDialerClient)
				tr := c.client.Transport.(*http.Transport)
				if tr.HTTP2.MaxReceiveBufferPerStream != 64<<10 || tr.HTTP2.MaxReceiveBufferPerConnection != 256<<10 {
					t.Fatal("unexpected mobile receive windows")
				}
				if size > 0 {
					tr.HTTP2.MaxReceiveBufferPerStream = size
				}
				done := make(chan struct{})
				defer func() { close(done); time.Sleep(2 * delay); synctest.Wait() }()
				defer c.Close()
				payload := make([]byte, 1024*1024)
				dialed := 0
				tr.DialTLSContext = func(context.Context, string, string) (net.Conn, error) {
					dialed++
					client, server := net.Pipe()
					w := &auditWire{client, make(chan auditFrame, 512), delay, done}
					go w.relay()
					go new(http2.Server).ServeConn(server, &http2.ServeConnOpts{Handler: http.HandlerFunc(func(rw http.ResponseWriter, r *http.Request) {
						if r.URL.Path == "/small" {
							rw.Write(payload[:8192])
							return
						}
						rw.Write(payload)
					})})
					return mobileH2Conn{Conn: w}, nil
				}
				get := func(path string, n int) time.Duration {
					start := time.Now()
					resp, err := c.client.Get("https://local.invalid/" + path)
					if err != nil {
						t.Error(err)
						return 0
					}
					defer resp.Body.Close()
					count, err := io.Copy(io.Discard, resp.Body)
					if err != nil || count != int64(n) || resp.ProtoMajor != 2 {
						t.Errorf("status %d bytes %d error %v", resp.StatusCode, count, err)
					}
					return time.Since(start)
				}
				get("small", 8192)
				ch := make(chan time.Duration, 1)
				go func() { ch <- get("large", len(payload)) }()
				time.Sleep(delay*2 + time.Millisecond)
				small := get("small", 8192)
				large := <-ch
				if size == 0 && (large > 17*delay || small > 2*delay) {
					t.Errorf("production transport stalled: large=%v small=%v", large, small)
				}
				if dialed != 1 {
					t.Errorf("expected 1 transport, got %d", dialed)
				}
				t.Logf("RTT=%s window=%d KiB video=%s small=%s speed=%.2f Mbps", delay, tr.HTTP2.MaxReceiveBufferPerStream>>10, large, small, float64(len(payload)*8)/large.Seconds()/1e6)
			})
		}
	}
}

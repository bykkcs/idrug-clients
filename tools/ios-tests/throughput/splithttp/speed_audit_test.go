package splithttp

import (
	"bytes"
	"context"
	"io"
	"net"
	"net/http"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"

	xnet "github.com/xtls/xray-core/common/net"
	"github.com/xtls/xray-core/transport/internet"
	"github.com/xtls/xray-core/transport/internet/reality"
	"github.com/xtls/xray-core/transport/internet/splithttp/streamh2"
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

// Exercise the actual streaming transport alongside TestAuditH2's net/http
// baseline. Only the client-to-peer direction incurs the artificial delay,
// so the first DATA and a short download should each cost exactly one RTT.
func TestMobileH2Video(t *testing.T) {
	for _, delay := range []time.Duration{40 * time.Millisecond, 100 * time.Millisecond} {
		synctest.Test(t, func(t *testing.T) {
			c := createHTTPClient(xnet.TCPDestination(xnet.LocalHostIP, 443), &internet.MemoryStreamConfig{
				SecuritySettings: &reality.Config{}, ProtocolSettings: &Config{},
			}).(*DefaultDialerClient)
			done := make(chan struct{})
			defer func() { close(done); time.Sleep(2 * delay); synctest.Wait() }()
			defer c.Close()
			video := make([]byte, 1<<20)
			for i := range video {
				video[i] = byte(i*29 + i/251)
			}
			small := video[:8<<10]
			var dials atomic.Int32
			c.client.Transport.(*http.Transport).DialTLSContext = func(context.Context, string, string) (net.Conn, error) {
				dials.Add(1)
				client, server := net.Pipe()
				w := &auditWire{client, make(chan auditFrame, 512), delay, done}
				go w.relay()
				go new(http2.Server).ServeConn(server, &http2.ServeConnOpts{Handler: http.HandlerFunc(func(rw http.ResponseWriter, r *http.Request) {
					if r.URL.Path == "/small" {
						rw.Write(small)
						return
					}
					rw.Write(video)
				})})
				return w, nil
			}

			type measurement struct {
				first, total time.Duration
				err          error
			}
			get := func(path string, want []byte) <-chan measurement {
				result := make(chan measurement, 1)
				start := time.Now()
				go func() {
					stream, err := c.openH2(t.Context(), "https://local.invalid/"+path, "", streamh2.Download)
					if err != nil {
						result <- measurement{err: err}
						return
					}
					defer stream.Close()
					var buf [8192]byte
					var first time.Duration
					for {
						n, err := stream.Read(buf[:])
						if n > 0 && first == 0 {
							first = time.Since(start)
						}
						if n > len(want) || !bytes.Equal(buf[:n], want[:n]) {
							result <- measurement{err: io.ErrUnexpectedEOF}
							return
						}
						want = want[n:]
						if err != nil {
							if err == io.EOF && len(want) == 0 {
								err = nil
							}
							result <- measurement{first: first, total: time.Since(start), err: err}
							return
						}
					}
				}()
				return result
			}
			wait := func(result <-chan measurement, limit time.Duration) measurement {
				t.Helper()
				select {
				case m := <-result:
					if m.err != nil || m.first != delay || m.total > limit {
						t.Fatalf("RTT=%s first=%s total=%s limit=%s error=%v", delay, m.first, m.total, limit, m.err)
					}
					return m
				case <-time.After(limit + delay):
					t.Fatal("HTTP/2 download stalled")
					return measurement{}
				}
			}
			wait(get("small", small), delay)
			large := get("large", video)
			time.Sleep(2*delay + time.Millisecond)
			short := wait(get("small", small), delay)
			if len(large) != 0 {
				t.Fatal("small request did not complete during the video download")
			}
			// One initial 64 KiB window, then five full 192 KiB windows.
			// Leave room for non-aligned reads and WINDOW_UPDATE batching.
			m := wait(large, 8*delay)
			if dials.Load() != 1 {
				t.Fatalf("expected one shared connection, got %d", dials.Load())
			}
			t.Logf("RTT=%s first=%s video=%s small=%s speed=%.2f Mbps", delay, m.first, m.total, short.total, float64(len(video)*8)/m.total.Seconds()/1e6)
		})
	}
}

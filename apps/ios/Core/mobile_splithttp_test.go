package splithttp

import (
	"bufio"
	"context"
	"errors"
	"io"
	stdnet "net"
	"net/http"
	"net/http/httptrace"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"

	"github.com/xtls/xray-core/common/buf"
	xerrors "github.com/xtls/xray-core/common/errors"
	"github.com/xtls/xray-core/common/net"
	"github.com/xtls/xray-core/transport/internet"
	"github.com/xtls/xray-core/transport/internet/reality"
	"golang.org/x/net/http2"
)

type mobileMuxConn struct{ closed bool }

func (c *mobileMuxConn) Close() error   { c.closed = true; return nil }
func (c *mobileMuxConn) IsClosed() bool { return c.closed }

func TestMobileTrimIdleXMUX(t *testing.T) {
	a, b := &mobileMuxConn{}, &mobileMuxConn{}
	active, idle := &XmuxClient{XmuxConn: a}, &XmuxClient{XmuxConn: b}
	active.AddRunning()
	clients := []*XmuxClient{idle, active}
	m := &XmuxManager{xmuxClients: clients}
	globalDialerMap = map[dialerConf]*XmuxManager{{}: m}
	defer CloseRuntimeDialers()
	if TrimIdleRuntimeDialers() != 1 || a.closed || !b.closed || active.NotUsed.Load() || len(m.xmuxClients) != 1 || m.xmuxClients[0] != active || clients[1] != nil {
		t.Fatal("idle transport not reclaimed cleanly or active reservation lost")
	}
	active.DoneRunning()
	if TrimIdleRuntimeDialers() != 1 || !a.closed || len(globalDialerMap) != 0 {
		t.Fatal("transport retained after last stream")
	}
}

func TestMobileDialLifetime(t *testing.T) {
	lifetime := newRuntimeLifetime()
	started := make(chan struct{})
	result := make(chan error, 1)
	go func() {
		_, err := dialCustomWithLifetime(lifetime, t.Context(), net.Destination{}, func(ctx context.Context) (net.Conn, error) {
			close(started)
			<-ctx.Done()
			return nil, ctx.Err()
		})
		result <- err
	}()
	<-started
	lifetime.Close()
	lifetime.Close()
	if <-result != context.Canceled {
		t.Fatal("dial was not cancelled")
	}
	if _, err := dialCustomWithLifetime(lifetime, t.Context(), net.Destination{}, nil); err != context.Canceled {
		t.Fatal("accepted a late dial")
	}
}

func TestMobileDialLateCompletion(t *testing.T) {
	lifetime := newRuntimeLifetime()
	started, release := make(chan struct{}), make(chan struct{})
	result := make(chan error, 1)
	go func() {
		_, err := dialCustomWithLifetime(lifetime, t.Context(), net.Destination{}, func(context.Context) (net.Conn, error) {
			close(started)
			<-release
			return nil, context.Canceled
		})
		result <- err
	}()
	<-started
	done := make(chan struct{})
	go func() { lifetime.Close(); close(done) }()
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		close(release)
		t.Fatal("stuck dial blocked shutdown")
	}
	close(release)
	<-result
	select {
	case <-lifetime.drained:
	default:
		t.Fatal("late dial never released its reservation")
	}
}

func TestMobileXMUXRotation(t *testing.T) {
	config := &XmuxConfig{
		MaxConnections: &RangeConfig{From: 4, To: 4},
		MaxConcurrency: &RangeConfig{From: 2, To: 2},
		CMaxReuseTimes: &RangeConfig{From: 2, To: 2},
	}
	pool := NewMobileXmuxManager(config, func() XmuxConn { return &mobileMuxConn{} })
	if pool.connections != 1 || pool.concurrency != 64 || pool.xmuxConfig != config {
		t.Fatal("wrong mobile settings or copied protobuf")
	}
	ctx := t.Context()
	first := pool.GetXmuxClient(ctx)
	first.AddRunning()
	if pool.GetExistingXmuxClient(ctx) != first {
		t.Fatal("lost reuse")
	}
	backing := pool.xmuxClients
	if pool.GetExistingXmuxClient(ctx) != nil || backing[0] != nil || first.XmuxConn.IsClosed() {
		t.Fatal("expired client retained or active connection closed")
	}
	first.DoneRunning()
	if !first.XmuxConn.IsClosed() || pool.GetXmuxClient(ctx) == first {
		t.Fatal("rotation failed")
	}
	if NewMobileXmuxManager(nil, func() XmuxConn { return &mobileMuxConn{} }).GetXmuxClient(ctx) == nil {
		t.Fatal("missing default config")
	}
}

type mobileRoundTrip func(*http.Request) (*http.Response, error)

func (f mobileRoundTrip) RoundTrip(req *http.Request) (*http.Response, error) { return f(req) }

func TestMobileOpenStreamBeforeGotConn(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithCancel(t.Context())
		started, release := make(chan struct{}), make(chan struct{})
		transport := mobileRoundTrip(func(req *http.Request) (*http.Response, error) {
			close(started)
			<-release
			return nil, req.Context().Err()
		})
		client := &DefaultDialerClient{client: &http.Client{Transport: transport}, transportConfig: &Config{}}
		done := make(chan error, 1)
		go func() {
			_, _, _, err := client.OpenStream(ctx, "https://local.invalid/", "", nil, false)
			done <- err
		}()
		<-started
		cancel()
		if err := <-done; err != context.Canceled {
			t.Fatal(err)
		}
		close(release) // previously dereferenced a nil named return from the HTTP goroutine
		synctest.Wait()
		if client.IsClosed() {
			t.Fatal("canceled stream retired a shared client")
		}
	})
}

func TestMobileOpenStreamRetry(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		conn, peer := stdnet.Pipe()
		defer conn.Close()
		defer peer.Close()
		retry := make(chan struct{})
		client := &DefaultDialerClient{client: &http.Client{}, transportConfig: &Config{}}
		client.client.Transport = mobileRoundTrip(func(req *http.Request) (*http.Response, error) {
			trace := httptrace.ContextClientTrace(req.Context())
			trace.GotConn(httptrace.GotConnInfo{Conn: conn})
			<-retry
			trace.GotConn(httptrace.GotConnInfo{Conn: peer})
			<-req.Context().Done()
			return nil, req.Context().Err()
		})
		r, remote, local, err := client.OpenStream(t.Context(), "https://local.invalid/", "", nil, false)
		if err != nil || remote == nil || local == nil {
			t.Fatalf("GotConn failed: %v %v %v", err, remote, local)
		}
		close(retry)
		r.Close()
		synctest.Wait()
		client.client.Transport = mobileRoundTrip(func(*http.Request) (*http.Response, error) {
			return nil, io.ErrClosedPipe
		})
		if r, _, _, err := client.OpenStream(t.Context(), "https://local.invalid/", "", nil, true); r != nil || !errors.Is(err, io.ErrClosedPipe) {
			t.Fatalf("failure before GotConn returned %v %v", r, err)
		}
	})
}

func TestMobilePacketUpDrain(t *testing.T) {
	// Keep Xray's asynchronous process logger outside synctest's virtual clock.
	xerrors.LogInfo(t.Context(), "testing packet-up drain over net.Pipe")
	synctest.Test(t, func(t *testing.T) {
		dest := net.TCPDestination(net.LocalHostIP, 443)
		config := &internet.MemoryStreamConfig{SecuritySettings: &reality.Config{}, ProtocolSettings: &Config{
			Mode: "packet-up", Host: "local.invalid", ScMinPostsIntervalMs: &RangeConfig{From: 1000, To: 1000},
		}}
		var active, dials atomic.Int32
		arrived := make(chan byte, 3)
		h := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.Method == "GET" {
				w.(http.Flusher).Flush()
				<-r.Context().Done()
				return
			}
			b, err := io.ReadAll(r.Body)
			if err != nil || len(b) != 1 {
				t.Errorf("bad POST payload: %v %v", b, err)
				return
			}
			active.Add(1)
			defer active.Add(-1)
			arrived <- b[0]
			switch b[0] {
			case 1: // no headers
				<-r.Context().Done()
			case 2: // headers without EOF
				w.(http.Flusher).Flush()
				<-r.Context().Done()
			case 3: // final buffered payload completes normally
				w.WriteHeader(200)
			}
		})
		manager := NewMobileXmuxManager(nil, func() XmuxConn {
			c := createHTTPClient(dest, config).(*DefaultDialerClient)
			c.client.Transport.(*http.Transport).DialTLSContext = func(context.Context, string, string) (stdnet.Conn, error) {
				dials.Add(1)
				local, peer := stdnet.Pipe()
				go (&http2.Server{}).ServeConn(peer, &http2.ServeConnOpts{Handler: h})
				return mobileH2Conn{Conn: local}, nil
			}
			return c
		})
		globalDialerMap = map[dialerConf]*XmuxManager{{dest, config}: manager}
		defer CloseRuntimeDialers()
		lease := manager.newXmuxClient()
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		conn, err := Dial(ctx, dest, config)
		if err != nil {
			t.Fatal(err)
		}
		for i := byte(1); i <= 3; i++ {
			if _, err := conn.Write([]byte{i}); err != nil {
				t.Fatal(err)
			}
			if i != 3 && <-arrived != i {
				t.Fatal("POST reordered")
			}
			if i == 1 {
				time.Sleep(2 * mobilePostGrace)
				if active.Load() != 1 {
					t.Fatal("timed out an open stream")
				}
			}
		}
		conn.Close()
		cancel()
		conn.Close()
		time.Sleep(mobilePostGrace - time.Millisecond)
		synctest.Wait()
		if len(arrived) != 1 || <-arrived != 3 || active.Load() != 2 || lease.Running.Load() != 2 {
			t.Fatalf("lost buffered POST or closed early: active=%d leases=%d", active.Load(), lease.Running.Load())
		}
		time.Sleep(time.Millisecond)
		synctest.Wait()
		if active.Load() != 0 || lease.Running.Load() != 0 || dials.Load() != 1 || lease.XmuxConn.IsClosed() || TrimIdleRuntimeDialers() != 1 {
			t.Fatalf("bad drain: active=%d leases=%d dials=%d", active.Load(), lease.Running.Load(), dials.Load())
		}
	})
}

func TestMobilePacketUpH1Lifetime(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		local, peer := stdnet.Pipe()
		defer peer.Close()
		owner := newRuntimeLifetime()
		defer owner.Close()
		c := &DefaultDialerClient{transportConfig: &Config{}, httpVersion: "1.1", lifetime: owner,
			dialUploadConn: func(context.Context) (net.Conn, error) { return local, nil }}
		lease := &XmuxClient{XmuxConn: &mobileMuxConn{}}
		lease.AddRunning()
		d := newMobilePostDrain(lease)
		ctx := context.WithValue(t.Context(), mobilePostKey{}, d)
		done := make(chan error, 1)
		go func() {
			done <- c.PostPacket(ctx, "http://local.invalid/", "", "0", buf.MultiBuffer{buf.FromBytes([]byte{1})})
		}()
		synctest.Wait()
		d.finish(true)
		time.Sleep(2 * mobilePostGrace)
		if lease.Running.Load() != 1 || len(done) != 0 {
			t.Fatal("half-close interrupted a live POST")
		}
		d.finish(false)
		if lease.Running.Load() != 0 {
			t.Fatal("primary lease leaked")
		}
		start := time.Now()
		owner.Close()
		if err := <-done; err != context.Canceled || !time.Now().Equal(start) {
			t.Fatalf("shutdown delayed by drain: %v", err)
		}
	})
}

// Serve two successful POSTs, then a redirect on the same socket. The raw
// sync.Pool writer reported success before even reading the first response.
func TestMobilePacketUpH1Replies(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		dest := net.TCPDestination(net.LocalHostIP, 80)
		c := createHTTPClient(dest, &internet.MemoryStreamConfig{ProtocolSettings: &Config{}}).(*DefaultDialerClient)
		defer c.Close()
		var dials atomic.Int32
		c.dialUploadConn = func(ctx context.Context) (net.Conn, error) {
			if dials.Add(1) != 1 {
				return nil, errors.New("unexpected second connection")
			}
			client, server := stdnet.Pipe()
			go func() {
				defer server.Close()
				r := bufio.NewReader(server)
				for i := byte(1); i <= 3; i++ {
					req, err := http.ReadRequest(r)
					if err != nil {
						t.Error(err)
						return
					}
					body, err := io.ReadAll(req.Body)
					req.Body.Close()
					if err != nil || len(body) != 1 || body[0] != i || req.ProtoMajor != 1 {
						t.Errorf("bad POST payload %v %v", body, err)
						return
					}
					status := "200 OK"
					if i == 3 {
						status = "307 Temporary Redirect\r\nLocation: http://other.invalid/"
					}
					if _, err := io.WriteString(server, "HTTP/1.1 "+status+"\r\nContent-Length: 3\r\n\r\nack"); err != nil {
						t.Error(err)
						return
					}
				}
			}()
			return client, nil
		}
		for i := byte(1); i <= 3; i++ {
			payload := buf.MultiBuffer{buf.FromBytes([]byte{i})}
			err := c.PostPacket(t.Context(), "http://local.invalid/", "session", "0", payload)
			if payload[0] != nil {
				t.Fatal("POST did not consume Xray payload")
			}
			if i < 3 && err != nil || i == 3 && (err == nil || err.Error() != "XHTTP upload: HTTP 307") {
				t.Fatalf("POST %d: %v", i, err)
			}
		}
		if dials.Load() != 1 {
			t.Fatal("did not reuse socket or attempted redirect")
		}
	})
}

func TestMobilePacketUpH1Idle(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		owner := newRuntimeLifetime()
		c := &DefaultDialerClient{client: &http.Client{}, transportConfig: &Config{}, httpVersion: "1.1",
			lifetime: owner, cancelLifetime: owner.Close}
		defer c.Close()
		dest := net.TCPDestination(net.LocalHostIP, 443)
		c.dialUploadConn = func(ctx context.Context) (net.Conn, error) {
			return dialCustomWithLifetime(owner, ctx, dest, func(context.Context) (net.Conn, error) {
				client, server := stdnet.Pipe()
				go func() {
					defer server.Close()
					req, err := http.ReadRequest(bufio.NewReader(server))
					if err != nil {
						t.Error(err)
						return
					}
					io.Copy(io.Discard, req.Body)
					req.Body.Close()
					io.WriteString(server, "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
					io.Copy(io.Discard, server)
				}()
				return client, nil
			})
		}
		check := func(want int) {
			synctest.Wait()
			owner.mu.Lock()
			defer owner.mu.Unlock()
			if got := len(owner.connections); got != want {
				t.Fatalf("runtime holds %d sockets, want %d", got, want)
			}
		}
		for i := 0; i < 2; i++ {
			err := c.PostPacket(t.Context(), "https://local.invalid/", "", "0", buf.MultiBuffer{buf.FromBytes([]byte{1})})
			if err != nil {
				t.Fatal(err)
			}
			check(1)
			if i == 0 {
				time.Sleep(mobileH1Idle + time.Millisecond)
			} else {
				c.Close()
			}
			check(0)
		}
	})
}

func TestMobilePacketUpH1PendingDials(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		owner := newRuntimeLifetime()
		c := &DefaultDialerClient{client: &http.Client{}, transportConfig: &Config{}, httpVersion: "1.1",
			lifetime: owner, cancelLifetime: owner.Close}
		defer c.Close()
		d := newMobilePostDrain(nil)
		ctx := context.WithValue(t.Context(), mobilePostKey{}, d)
		var dials, wrote atomic.Int32
		c.dialUploadConn = func(ctx context.Context) (net.Conn, error) {
			dials.Add(1)
			defer dials.Add(-1)
			<-ctx.Done()
			return nil, ctx.Err()
		}
		done := make(chan error, 2*mobileH1Connections)
		for range cap(done) {
			go func() {
				trace := &httptrace.ClientTrace{WroteRequest: func(httptrace.WroteRequestInfo) { wrote.Add(1) }}
				done <- c.PostPacket(httptrace.WithClientTrace(ctx, trace), "http://local.invalid/", "", "0",
					buf.MultiBuffer{buf.FromBytes([]byte{1})})
			}()
		}
		synctest.Wait()
		if dials.Load() != mobileH1Connections || wrote.Load() != 0 {
			t.Fatalf("before connect: %d dials, %d writes", dials.Load(), wrote.Load())
		}
		d.finish(true)
		d.finish(false)
		time.Sleep(mobilePostGrace)
		synctest.Wait()
		if dials.Load() != 0 || len(done) != cap(done) || c.IsClosed() {
			t.Fatalf("expired POSTs: %d dials, %d completions, closed=%v", dials.Load(), len(done), c.IsClosed())
		}
		for range cap(done) {
			if err := <-done; !errors.Is(err, context.Canceled) {
				t.Fatalf("cancel: %v", err)
			}
		}
	})
}

func TestMobilePacketUpH1FinalChunk(t *testing.T) {
	xerrors.LogInfo(t.Context(), "testing H1 packet-up drain over net.Pipe")
	synctest.Test(t, func(t *testing.T) {
		dest := net.TCPDestination(net.LocalHostIP, 80)
		config := &internet.MemoryStreamConfig{ProtocolSettings: &Config{
			Mode: "packet-up", Host: "local.invalid", ScMinPostsIntervalMs: &RangeConfig{From: 1000, To: 1000},
		}}
		arrived := make(chan byte, 2)
		manager := NewMobileXmuxManager(nil, func() XmuxConn {
			c := createHTTPClient(dest, config).(*DefaultDialerClient)
			c.client.Transport = mobileRoundTrip(func(req *http.Request) (*http.Response, error) {
				local, peer := stdnet.Pipe()
				defer local.Close()
				defer peer.Close()
				httptrace.ContextClientTrace(req.Context()).GotConn(httptrace.GotConnInfo{Conn: local})
				<-req.Context().Done()
				return nil, req.Context().Err()
			})
			c.dialUploadConn = func(ctx context.Context) (net.Conn, error) {
				client, server := stdnet.Pipe()
				go func() {
					defer server.Close()
					req, err := http.ReadRequest(bufio.NewReader(server))
					if err != nil {
						t.Error(err)
						return
					}
					body, err := io.ReadAll(req.Body)
					req.Body.Close()
					if err != nil || len(body) != 1 {
						t.Errorf("bad POST payload: %v %v", body, err)
						return
					}
					arrived <- body[0]
					io.WriteString(server, "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
				}()
				return client, nil
			}
			return c
		})
		globalDialerMap = map[dialerConf]*XmuxManager{{dest, config}: manager}
		defer CloseRuntimeDialers()
		lease := manager.newXmuxClient()
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		conn, err := Dial(ctx, dest, config)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := conn.Write([]byte{1}); err != nil {
			t.Fatal(err)
		}
		if <-arrived != 1 {
			t.Fatal("wrong first chunk")
		}
		if _, err := conn.Write([]byte{2}); err != nil {
			t.Fatal(err)
		}
		conn.Close()
		cancel()
		time.Sleep(time.Second)
		synctest.Wait()
		if len(arrived) != 1 || <-arrived != 2 || lease.Running.Load() != 0 || lease.XmuxConn.IsClosed() {
			t.Fatalf("H1 failed to drain: running=%d closed=%v", lease.Running.Load(), lease.XmuxConn.IsClosed())
		}
	})
}

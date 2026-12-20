package splithttp

import (
	"context"
	"testing"
	"time"

	"github.com/xtls/xray-core/common/net"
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

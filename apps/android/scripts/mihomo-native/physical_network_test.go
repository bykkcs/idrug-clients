package main

import (
	"context"
	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/component/dialer"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"
)

func TestPhysicalLossDoesNotPoisonProxyHealth(t *testing.T) {
	dialer.ResumeAndroidNetwork()
	defer dialer.SuspendAndroidNetwork()
	networkPaused.Store(false)
	PhysicalNetworkAvailable(true)
	defer PhysicalNetworkAvailable(true)
	var hang atomic.Bool
	reached := make(chan struct{}, 1)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if hang.Load() {
			select {
			case reached <- struct{}{}:
			default:
			}
			<-r.Context().Done()
			return
		}
		w.WriteHeader(204)
	}))
	defer server.Close()
	p, err := adapter.ParseProxy(map[string]any{"name": "test", "type": "direct"})
	if err != nil {
		t.Fatal(err)
	}
	defer p.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if _, err = p.URLTest(ctx, server.URL, nil); err != nil {
		t.Fatal(err)
	}
	if !p.AliveForTestUrl(server.URL) {
		t.Fatal("healthy server rejected")
	}
	hang.Store(true)
	done := make(chan error, 1)
	go func() { _, err := p.URLTest(ctx, server.URL, nil); done <- err }()
	select {
	case <-reached:
	case <-ctx.Done():
		t.Fatal("request not started")
	}
	PhysicalNetworkAvailable(false)
	select {
	case <-done:
	case <-time.After(time.Second):
		t.Fatal("offline probe was not cancelled")
	}
	if !p.AliveForTestUrl(server.URL) {
		t.Fatal("physical loss poisoned server health")
	}
	PhysicalNetworkAvailable(true)
	hang.Store(false)
	if _, err = p.URLTest(ctx, server.URL, nil); err != nil {
		t.Fatal(err)
	}
	if !p.AliveForTestUrl(server.URL) {
		t.Fatal("recovered proxy unavailable")
	}
}

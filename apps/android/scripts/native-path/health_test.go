package idrugpath

import (
	"context"
	"sync/atomic"
	"testing"
	"time"
)

func TestHealthRecoveryDuringCheckIsNotLost(t *testing.T) {
	g := New()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	entered, release, recovered, done := make(chan struct{}), make(chan struct{}), make(chan struct{}), make(chan struct{})
	var calls atomic.Int32
	go func() {
		defer close(done)
		g.RunHealthChecks(ctx, time.Hour, func() bool { return true }, func() {
			switch calls.Add(1) {
			case 1:
				close(entered)
				<-release
			case 2:
				close(recovered)
			}
		})
	}()
	<-entered
	g.Set(false)
	g.Set(true)
	close(release)
	select {
	case <-recovered:
	case <-time.After(time.Second):
		t.Fatal("recovery edge lost; waiting for hourly interval")
	}
	cancel()
	select {
	case <-done:
	case <-time.After(time.Second):
		t.Fatal("health scheduler did not stop")
	}
}

func TestOfflineHealthDoesNotPollOrProbe(t *testing.T) {
	g := New()
	g.Set(false)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	var ticks, calls atomic.Int32
	reached, done := make(chan struct{}, 1), make(chan struct{})
	go func() {
		defer close(done)
		g.RunHealthChecks(ctx, 5*time.Millisecond,
			func() bool { ticks.Add(1); return true },
			func() {
				calls.Add(1)
				select {
				case reached <- struct{}{}:
				default:
				}
			})
	}()
	time.Sleep(40 * time.Millisecond)
	if ticks.Load() != 0 || calls.Load() != 0 {
		t.Fatal("offline timer work")
	}
	g.Set(true)
	select {
	case <-reached:
	case <-time.After(time.Second):
		t.Fatal("online did not wake health checks")
	}
	cancel()
	<-done
}

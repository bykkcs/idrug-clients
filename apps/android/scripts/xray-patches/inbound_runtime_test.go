package inbound

import (
	"context"
	"net"
	"sync"
	"testing"
	"time"
)

func TestIDrugInboundRuntimeClosesAcceptedStreamsAndDrainsHandlers(t *testing.T) {
	var owner inboundRuntime
	left, right := net.Pipe()
	defer right.Close()
	ctx, _, finish, ok := owner.begin(context.Background(), left)
	if !ok {
		t.Fatal("first session rejected")
	}
	exited := make(chan struct{})
	go func() {
		defer close(exited)
		defer finish()
		var b [1]byte
		_, _ = left.Read(b[:])
		if ctx.Err() == nil {
			t.Error("handler wasn't cancelled")
		}
	}()
	owner.close()
	select {
	case <-exited:
	case <-time.After(time.Second):
		t.Fatal("handler outlived owner")
	}
	if _, _, _, ok := owner.begin(context.Background(), right); ok {
		t.Fatal("retired owner accepted session")
	}
}

func TestIDrugInboundRuntimeCloseRacesNaturalCompletion(t *testing.T) {
	for i := 0; i < 100; i++ {
		var owner inboundRuntime
		a, b := net.Pipe()
		_, _, finish, ok := owner.begin(context.Background(), a)
		if !ok {
			t.Fatal("begin")
		}
		var wg sync.WaitGroup
		wg.Add(2)
		go func() { defer wg.Done(); a.Close(); finish(); finish() }()
		go func() { defer wg.Done(); owner.close() }()
		wg.Wait()
		b.Close()
	}
}

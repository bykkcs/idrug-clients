package grpc

import (
	"testing"

	"github.com/xtls/xray-core/transport/internet"
	grpcapi "google.golang.org/grpc"
	"google.golang.org/grpc/connectivity"
	"google.golang.org/grpc/credentials/insecure"
)

func TestMobileGRPCTrimIdle(t *testing.T) {
	// NewClient is lazy. No RPC, resolver or network dial is started.
	client := func() *grpcapi.ClientConn {
		c, err := grpcapi.NewClient("passthrough:///unused", grpcapi.WithTransportCredentials(insecure.NewCredentials()))
		if err != nil {
			t.Fatal(err)
		}
		return c
	}
	active, idle := client(), client()
	a, b := dialerConf{}, dialerConf{MemoryStreamConfig: &internet.MemoryStreamConfig{}}
	globalDialerMap = map[dialerConf]*grpcapi.ClientConn{a: active, b: idle}
	runtimeDialers = map[*grpcapi.ClientConn]*runtimeDialer{active: {streams: 1}, idle: {}}
	defer CloseRuntimeDialers()
	if TrimIdleRuntimeDialers() != 1 || globalDialerMap[a] != active || runtimeDialers[active].retired || idle.GetState() != connectivity.Shutdown {
		t.Fatal("only the unreserved channel should be retired")
	}
	releaseRuntimeStream(active)
	if TrimIdleRuntimeDialers() != 1 || len(runtimeDialers) != 0 || active.GetState() != connectivity.Shutdown {
		t.Fatal("channel retained after last stream")
	}
}

func TestMobileGRPCLateDial(t *testing.T) {
	r := new(runtimeDialer)
	if !r.begin() {
		t.Fatal("first dial rejected")
	}
	closeRuntimeClient(nil, r)
	if r.begin() {
		t.Fatal("late dial admitted")
	}
	r.finishDial()
	select {
	case <-r.drained:
	default:
		t.Fatal("late completion did not signal")
	}
}

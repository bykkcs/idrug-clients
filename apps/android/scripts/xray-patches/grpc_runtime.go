package grpc

import (
	grpcapi "google.golang.org/grpc"
	"sync"
)

var runtimeDialers map[*grpcapi.ClientConn]*runtimeDialer

type runtimeDialer struct {
	mu      sync.Mutex
	closed  bool
	pending sync.WaitGroup
	// Pool ownership is serialized by globalDialerAccess, including the
	// reservation made before a logical stream is handed to grpc.NewStream.
	streams int
	retired bool
	closing bool
}

func (r *runtimeDialer) begin() bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.closed {
		return false
	}
	r.pending.Add(1)
	return true
}

func closeRuntimeClient(client *grpcapi.ClientConn, lifetime *runtimeDialer) {
	if lifetime != nil {
		lifetime.mu.Lock()
		lifetime.closed = true
		lifetime.mu.Unlock()
	}
	if client != nil {
		_ = client.Close()
	}
	if lifetime != nil {
		lifetime.pending.Wait()
	}
	globalDialerAccess.Lock()
	if runtimeDialers[client] == lifetime {
		delete(runtimeDialers, client)
	}
	globalDialerAccess.Unlock()
}

func releaseRuntimeStream(client *grpcapi.ClientConn) {
	globalDialerAccess.Lock()
	lifetime := runtimeDialers[client]
	closeNow := false
	if lifetime != nil {
		lifetime.streams--
		if lifetime.retired && lifetime.streams == 0 && !lifetime.closing {
			lifetime.closing = true
			closeNow = true
		}
	}
	globalDialerAccess.Unlock()
	if closeNow {
		closeRuntimeClient(client, lifetime)
	}
}

// Idle-exit retirement does not kill running RPCs, reset TUN or change routes.
func RetireRuntimeDialers() int {
	globalDialerAccess.Lock()
	idle := make(map[*grpcapi.ClientConn]*runtimeDialer)
	count := len(globalDialerMap)
	for _, client := range globalDialerMap {
		if lifetime := runtimeDialers[client]; lifetime != nil {
			lifetime.retired = true
			if lifetime.streams == 0 && !lifetime.closing {
				lifetime.closing = true
				idle[client] = lifetime
			}
		}
	}
	globalDialerMap = nil
	globalDialerAccess.Unlock()
	for client, lifetime := range idle {
		closeRuntimeClient(client, lifetime)
	}
	return count
}

// Includes clients detached from the reuse pool while their RPCs drain.
func CloseRuntimeDialers() {
	globalDialerAccess.Lock()
	clients := runtimeDialers
	if clients == nil {
		clients = make(map[*grpcapi.ClientConn]*runtimeDialer)
	}
	for _, client := range globalDialerMap {
		if _, ok := clients[client]; !ok {
			clients[client] = nil
		}
	}
	globalDialerMap = nil
	runtimeDialers = nil
	globalDialerAccess.Unlock()
	// First stop all new dial callbacks, then close/join their connections.
	for _, lifetime := range clients {
		if lifetime != nil {
			lifetime.mu.Lock()
			lifetime.closed = true
			lifetime.mu.Unlock()
		}
	}
	for client, lifetime := range clients {
		closeRuntimeClient(client, lifetime)
	}
}

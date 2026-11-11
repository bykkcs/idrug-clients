package xray

import (
	"github.com/xtls/xray-core/transport/internet/grpc"
	"github.com/xtls/xray-core/transport/internet/hysteria"
	"github.com/xtls/xray-core/transport/internet/splithttp"
)

func closeRuntimeTransports() {
	grpc.CloseRuntimeDialers()
	hysteria.CloseRuntimeDialers()
	splithttp.CloseRuntimeDialers()
}

// Serialized against core start/stop; never retire a successor's transports.
func RetireIdleTransports() int {
	coreServerMu.Lock()
	defer coreServerMu.Unlock()
	if coreServer == nil || !coreServer.IsRunning() {
		return 0
	}
	return splithttp.RetireRuntimeDialers() + grpc.RetireRuntimeDialers()
}

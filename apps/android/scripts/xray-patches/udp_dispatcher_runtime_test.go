package udp

import (
    "context"
    "errors"
    "sync"
    "testing"

    "github.com/xtls/xray-core/common/buf"
    "github.com/xtls/xray-core/common/net"
    udp_proto "github.com/xtls/xray-core/common/protocol/udp"
    "github.com/xtls/xray-core/features/routing"
    "github.com/xtls/xray-core/transport"
    "github.com/xtls/xray-core/transport/pipe"
)

type idrugRoutingDispatcher struct { fail bool }
func (*idrugRoutingDispatcher) Type() interface{} { return routing.DispatcherType() }
func (*idrugRoutingDispatcher) Start() error { return nil }
func (*idrugRoutingDispatcher) Close() error { return nil }
func (*idrugRoutingDispatcher) DispatchLink(context.Context, net.Destination, *transport.Link) error { return nil }
func (d *idrugRoutingDispatcher) Dispatch(context.Context, net.Destination) (*transport.Link, error) {
    if d.fail { return nil, errors.New("retired outbound") }
    reader, writer := pipe.New()
    return &transport.Link{Reader: reader, Writer: writer}, nil
}

func TestIDrugUDPDispatchFailureReleasesPayload(t *testing.T) {
    for _, closed := range []bool{false, true} {
        dispatcher := NewDispatcher(&idrugRoutingDispatcher{fail: true}, nil)
        if closed { dispatcher.RemoveRay() }
        payload := buf.New()
        payload.WriteString("DNS packet")
        dispatcher.Dispatch(context.Background(), net.UDPDestination(net.LocalHostIP, 53), payload)
        if payload.Len() != 0 { payload.Release(); t.Fatal("rejected UDP payload was not released") }
    }
}

func TestIDrugUDPIdleExpiryRacesNewQuery(t *testing.T) {
    dispatcher := NewDispatcher(&idrugRoutingDispatcher{}, func(_ context.Context, p *udp_proto.Packet) { p.Payload.Release() })
    defer dispatcher.RemoveRay()
    destination := net.UDPDestination(net.LocalHostIP, 53)
    for i := 0; i < 200; i++ {
        entry, err := dispatcher.getInboundRay(context.Background(), destination)
        if err != nil { t.Fatal(err) }
        start := make(chan struct{})
        var wg sync.WaitGroup
        wg.Add(1)
        go func() { defer wg.Done(); <-start; entry.Close() }()
        close(start)
        for j := 0; j < 20; j++ {
            if _, err := dispatcher.getInboundRay(context.Background(), destination); err != nil { t.Fatal(err) }
        }
        wg.Wait()
    }
}

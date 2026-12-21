// iDrug XHTTP runtime ownership for PacketTunnel.
package splithttp

import (
	"context"
	"io"
	"sync"
	"time"

	"github.com/xtls/xray-core/common/buf"
	"github.com/xtls/xray-core/common/net"
	"github.com/xtls/xray-core/transport/internet"
)

var runtimeClients = struct {
	sync.Mutex
	clients map[*DefaultDialerClient]struct{}
}{clients: make(map[*DefaultDialerClient]struct{})}

func trackRuntimeClient(client *DefaultDialerClient) {
	runtimeClients.Lock()
	runtimeClients.clients[client] = struct{}{}
	runtimeClients.Unlock()
}

func forgetRuntimeClient(client *DefaultDialerClient) {
	runtimeClients.Lock()
	delete(runtimeClients.clients, client)
	runtimeClients.Unlock()
}

func CloseRuntimeDialers() {
	globalDialerAccess.Lock()
	globalDialerMap = nil
	// The reusable XMUX list does not own every live transport: exhausted
	// clients leave it while their streams drain. Retire those clients too.
	runtimeClients.Lock()
	clients := make([]*DefaultDialerClient, 0, len(runtimeClients.clients))
	for client := range runtimeClients.clients {
		clients = append(clients, client)
	}
	runtimeClients.Unlock()
	globalDialerAccess.Unlock()
	for _, client := range clients {
		_ = client.Close()
	}
}

// RetireRuntimeDialers is for a Doze exit on the SAME physical path. It
// prevents new streams from inheriting an idle HTTP connection, while existing
// requests drain normally. A physical-network change uses CloseRuntimeDialers.
// Inspired by eliotcougar/Xray-core 1d7cd181bfd2, with selection reservations
// and upload request ownership to close the retirement/acquisition race.
func RetireRuntimeDialers() int {
	return retireRuntimeDialers(false)
}

func TrimIdleRuntimeDialers() int {
	return retireRuntimeDialers(true)
}

func retireRuntimeDialers(idleOnly bool) int {
	globalDialerAccess.Lock()
	var clients []*XmuxClient
	for key, manager := range globalDialerMap {
		kept := manager.xmuxClients[:0]
		for _, client := range manager.xmuxClients {
			if idleOnly && client.Running.Load() > 0 {
				kept = append(kept, client)
				continue
			}
			client.NotUsed.Store(true)
			clients = append(clients, client)
		}
		clear(manager.xmuxClients[len(kept):])
		manager.xmuxClients = kept
		if len(kept) == 0 {
			delete(globalDialerMap, key)
		}
	}
	globalDialerAccess.Unlock()
	// Detached clients cannot be acquired again. Existing leases can only
	// decrease to zero, or temporarily grow while posting an owned stream.
	for _, client := range clients {
		client.maybeClose()
	}
	return len(clients)
}

type retiredDialerClient struct{}

func (retiredDialerClient) IsClosed() bool { return true }
func (retiredDialerClient) OpenStream(context.Context, string, string, io.Reader, bool) (io.ReadCloser, net.Addr, net.Addr, error) {
	return nil, nil, nil, context.Canceled
}
func (retiredDialerClient) PostPacket(_ context.Context, _, _, _ string, b buf.MultiBuffer) error {
	buf.ReleaseMulti(b)
	return context.Canceled
}

// Requests retain their trace/session values and can outlive one stream, but
// never the transport owner. This also covers upstream's detached HTTP requests.
type runtimeRequestContext struct {
	context.Context
	lifetime context.Context
}

// WithoutCancel preserves the stream's trace and session. Fall back to
// the owner for its cancellation chain so WithCancel can attach directly
// without a separate propagation goroutine for every live HTTP stream.
func (c runtimeRequestContext) Value(key any) any {
	if v := c.Context.Value(key); v != nil {
		return v
	}
	return c.lifetime.Value(key)
}

func (c runtimeRequestContext) Done() <-chan struct{}       { return c.lifetime.Done() }
func (c runtimeRequestContext) Err() error                  { return c.lifetime.Err() }
func (c runtimeRequestContext) Deadline() (time.Time, bool) { return c.lifetime.Deadline() }

func (c *DefaultDialerClient) requestContext(ctx context.Context) context.Context {
	if c.lifetime == nil {
		return context.WithoutCancel(ctx)
	}
	return runtimeRequestContext{Context: context.WithoutCancel(ctx), lifetime: c.lifetime}
}

type runtimeLifetime struct {
	context.Context
	cancel      context.CancelFunc
	mu          sync.Mutex
	closed      bool
	pending     int
	drained     chan struct{}
	connections map[io.Closer]struct{}
}

func newRuntimeLifetime() *runtimeLifetime {
	ctx, cancel := context.WithCancel(context.Background())
	return &runtimeLifetime{Context: ctx, cancel: cancel, connections: make(map[io.Closer]struct{})}
}

func (l *runtimeLifetime) finishDial() {
	l.mu.Lock()
	l.pending--
	if l.pending == 0 && l.drained != nil {
		close(l.drained)
	}
	l.mu.Unlock()
}

func (l *runtimeLifetime) Close() {
	l.mu.Lock()
	if l.closed {
		l.mu.Unlock()
		return
	}
	l.closed = true
	l.cancel()
	connections := l.connections
	l.connections = nil
	if l.pending > 0 {
		l.drained = make(chan struct{})
	}
	done := l.drained
	l.mu.Unlock()
	for conn := range connections {
		_ = conn.Close()
	}
	if done == nil {
		return
	}
	timer := time.NewTimer(750 * time.Millisecond)
	defer timer.Stop()
	select {
	case <-done:
	case <-timer.C:
	}
}

type runtimeTCPConnection struct {
	net.Conn
	lifetime *runtimeLifetime
	once     sync.Once
}

type runtimePacketConnection struct {
	net.PacketConn
	lifetime *runtimeLifetime
	once     sync.Once
}

// Preserve UDP OOB/batching and TCP splice capabilities when the common dialer
// returns native sockets. Generic wrappers are only used for generic connections.
type runtimeNativeUDPConnection struct {
	*net.UDPConn
	lifetime *runtimeLifetime
	once     sync.Once
}

func (c *runtimeNativeUDPConnection) Close() error {
	err := c.UDPConn.Close()
	c.once.Do(func() { c.lifetime.mu.Lock(); delete(c.lifetime.connections, c); c.lifetime.mu.Unlock() })
	return err
}

type runtimeNativeTCPConnection struct {
	*net.TCPConn
	lifetime *runtimeLifetime
	once     sync.Once
}

func (c *runtimeNativeTCPConnection) Close() error {
	err := c.TCPConn.Close()
	c.once.Do(func() { c.lifetime.mu.Lock(); delete(c.lifetime.connections, c); c.lifetime.mu.Unlock() })
	return err
}

func (c *runtimePacketConnection) Close() error {
	err := c.PacketConn.Close()
	c.once.Do(func() {
		c.lifetime.mu.Lock()
		delete(c.lifetime.connections, c)
		c.lifetime.mu.Unlock()
	})
	return err
}

func (c *runtimeTCPConnection) Close() error {
	err := c.Conn.Close()
	c.once.Do(func() {
		c.lifetime.mu.Lock()
		delete(c.lifetime.connections, c)
		c.lifetime.mu.Unlock()
	})
	return err
}

func dialWithLifetime(lifetime *runtimeLifetime, ctx context.Context, dest net.Destination, options *internet.SocketConfig) (net.Conn, error) {
	return dialCustomWithLifetime(lifetime, ctx, dest, func(ctx context.Context) (net.Conn, error) { return internet.DialSystem(ctx, dest, options) })
}

func dialCustomWithLifetime(lifetime *runtimeLifetime, ctx context.Context, dest net.Destination, dial func(context.Context) (net.Conn, error)) (net.Conn, error) {
	lifetime.mu.Lock()
	if lifetime.closed {
		lifetime.mu.Unlock()
		return nil, context.Canceled
	}
	lifetime.pending++
	lifetime.mu.Unlock()
	defer lifetime.finishDial()
	ctx, cancel := context.WithCancel(ctx)
	stop := context.AfterFunc(lifetime, cancel)
	defer func() { stop(); cancel() }()
	conn, err := dial(ctx)
	if err != nil {
		return nil, err
	}
	lifetime.mu.Lock()
	defer lifetime.mu.Unlock()
	if lifetime.closed {
		_ = conn.Close()
		return nil, context.Canceled
	}
	if dest.Network == net.Network_TCP {
		if tcp, ok := conn.(*net.TCPConn); ok {
			owned := &runtimeNativeTCPConnection{TCPConn: tcp, lifetime: lifetime}
			lifetime.connections[owned] = struct{}{}
			return owned, nil
		}
		owned := &runtimeTCPConnection{Conn: conn, lifetime: lifetime}
		lifetime.connections[owned] = struct{}{}
		return owned, nil
	}
	if packet, ok := conn.(*net.PacketConnWrapper); ok {
		if udp, ok := packet.PacketConn.(*net.UDPConn); ok {
			owned := &runtimeNativeUDPConnection{UDPConn: udp, lifetime: lifetime}
			lifetime.connections[owned] = struct{}{}
			packet.PacketConn = owned
		} else {
			owned := &runtimePacketConnection{PacketConn: packet.PacketConn, lifetime: lifetime}
			lifetime.connections[owned] = struct{}{}
			packet.PacketConn = owned
		}
	}
	return conn, nil
}

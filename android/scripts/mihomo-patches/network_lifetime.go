package dialer

import (
	"context"
	"io"
	"net"
	"sync"
)

// Opt-in Android ownership: a handover retires physical sockets, not the TUN,
// listeners, proxy configuration, FakeIP pools or provider health history.
var androidNetwork struct {
	sync.Mutex
	enabled bool
	current *androidNetworkLifetime
}

type androidNetworkLifetime struct {
	context.Context
	cancel      context.CancelFunc
	mu          sync.Mutex
	closed      bool
	pending     sync.WaitGroup
	connections map[io.Closer]struct{}
}

func ResumeAndroidNetwork() {
	androidNetwork.Lock()
	defer androidNetwork.Unlock()
	if androidNetwork.current != nil {
		return
	}
	ctx, cancel := context.WithCancel(context.Background())
	androidNetwork.enabled = true
	androidNetwork.current = &androidNetworkLifetime{Context: ctx, cancel: cancel, connections: make(map[io.Closer]struct{})}
}

func SuspendAndroidNetwork() {
	androidNetwork.Lock()
	androidNetwork.enabled = true
	lifetime := androidNetwork.current
	androidNetwork.current = nil
	androidNetwork.Unlock()
	if lifetime == nil {
		return
	}
	lifetime.mu.Lock()
	lifetime.closed = true
	lifetime.cancel()
	connections := lifetime.connections
	lifetime.connections = make(map[io.Closer]struct{})
	lifetime.mu.Unlock()
	// Close completed physical dials as well: their TLS/QUIC handshake may now
	// be waiting outside the dialer's context. Never close a recycled raw fd.
	for connection := range connections {
		_ = connection.Close()
	}
	// Includes DNS resolution and synchronous platform protect/bind callbacks.
	// No new pending Add can pass the detached current-generation check.
	lifetime.pending.Wait()
}

func beginAndroidNetwork(ctx context.Context) (context.Context, *androidNetworkLifetime, func(), error) {
	androidNetwork.Lock()
	defer androidNetwork.Unlock()
	if !androidNetwork.enabled {
		return ctx, nil, func() {}, nil
	}
	lifetime := androidNetwork.current
	if lifetime == nil {
		return ctx, nil, func() {}, context.Canceled
	}
	lifetime.pending.Add(1)
	child, cancel := context.WithCancel(ctx)
	stop := context.AfterFunc(lifetime, cancel)
	return child, lifetime, func() { stop(); cancel(); lifetime.pending.Done() }, nil
}

func (l *androidNetworkLifetime) forget(connection io.Closer) {
	l.mu.Lock()
	delete(l.connections, connection)
	l.mu.Unlock()
}

type androidTCPConn struct {
	*net.TCPConn
	lifetime *androidNetworkLifetime
	once     sync.Once
}

func (c *androidTCPConn) Close() error {
	err := c.TCPConn.Close()
	c.once.Do(func() { c.lifetime.forget(c) })
	return err
}

type androidUDPConn struct {
	*net.UDPConn
	lifetime *androidNetworkLifetime
	once     sync.Once
}

func (c *androidUDPConn) Close() error {
	err := c.UDPConn.Close()
	c.once.Do(func() { c.lifetime.forget(c) })
	return err
}

type androidConn struct {
	net.Conn
	lifetime *androidNetworkLifetime
	once     sync.Once
}

func (c *androidConn) Close() error {
	err := c.Conn.Close()
	c.once.Do(func() { c.lifetime.forget(c) })
	return err
}

type androidPacketConn struct {
	net.PacketConn
	lifetime *androidNetworkLifetime
	once     sync.Once
}

func (c *androidPacketConn) Close() error {
	err := c.PacketConn.Close()
	c.once.Do(func() { c.lifetime.forget(c) })
	return err
}

func ownAndroidConn(lifetime *androidNetworkLifetime, raw net.Conn, err error) (net.Conn, error) {
	if err != nil || raw == nil || lifetime == nil {
		return raw, err
	}
	var owned net.Conn
	switch conn := raw.(type) {
	case *net.TCPConn:
		owned = &androidTCPConn{TCPConn: conn, lifetime: lifetime}
	case *net.UDPConn:
		owned = &androidUDPConn{UDPConn: conn, lifetime: lifetime}
	default:
		owned = &androidConn{Conn: conn, lifetime: lifetime}
	}
	// Register the original connection under the wrapper identity. On rejected
	// registration close raw, since wrapper.Close re-enters lifetime.mu.
	lifetime.mu.Lock()
	if lifetime.closed {
		lifetime.mu.Unlock()
		_ = raw.Close()
		return nil, context.Canceled
	}
	lifetime.connections[owned] = struct{}{}
	lifetime.mu.Unlock()
	return owned, nil
}
func ownAndroidPacket(lifetime *androidNetworkLifetime, raw net.PacketConn, err error) (net.PacketConn, error) {
	if err != nil || raw == nil || lifetime == nil {
		return raw, err
	}
	var owned net.PacketConn
	if udp, ok := raw.(*net.UDPConn); ok {
		owned = &androidUDPConn{UDPConn: udp, lifetime: lifetime}
	} else {
		owned = &androidPacketConn{PacketConn: raw, lifetime: lifetime}
	}
	lifetime.mu.Lock()
	if lifetime.closed {
		lifetime.mu.Unlock()
		_ = raw.Close()
		return nil, context.Canceled
	}
	lifetime.connections[owned] = struct{}{}
	lifetime.mu.Unlock()
	return owned, nil
}

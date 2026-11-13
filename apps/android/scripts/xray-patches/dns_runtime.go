package dns

import (
	"context"
	"errors"
	"net"
	"sync"
)

var errDoHRuntimeClosed = errors.New("DNS core generation is closed")

// DoH transports normally outlive individual DNS queries. Tie their requests,
// pending dials and HTTP/2 connections to the owning core generation instead.
type dohRuntime struct {
	mu          sync.Mutex
	closed      bool
	ctx         context.Context
	cancel      context.CancelFunc
	connections map[*dohRuntimeConn]struct{}
	pending     sync.WaitGroup
}

func newDoHRuntime() *dohRuntime {
	ctx, cancel := context.WithCancel(context.Background())
	return &dohRuntime{ctx: ctx, cancel: cancel, connections: make(map[*dohRuntimeConn]struct{})}
}

func (r *dohRuntime) requestContext(ctx context.Context) (context.Context, func(), error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.closed {
		return nil, nil, errDoHRuntimeClosed
	}
	child, cancel := context.WithCancel(ctx)
	stop := context.AfterFunc(r.ctx, cancel)
	return child, func() { stop(); cancel() }, nil
}

func (r *dohRuntime) beginDial(ctx context.Context) (context.Context, func(), error) {
	r.mu.Lock()
	if r.closed {
		r.mu.Unlock()
		return nil, nil, errDoHRuntimeClosed
	}
	r.pending.Add(1)
	r.mu.Unlock()
	child, cancel := context.WithCancel(ctx)
	stop := context.AfterFunc(r.ctx, cancel)
	return child, func() { stop(); cancel(); r.pending.Done() }, nil
}

func (r *dohRuntime) track(conn net.Conn) (net.Conn, error) {
	r.mu.Lock()
	if r.closed {
		r.mu.Unlock()
		conn.Close()
		return nil, errDoHRuntimeClosed
	}
	wrapped := &dohRuntimeConn{Conn: conn, owner: r}
	r.connections[wrapped] = struct{}{}
	r.mu.Unlock()
	return wrapped, nil
}

func (r *dohRuntime) close() {
	r.mu.Lock()
	r.closed = true
	r.cancel()
	connections := make([]*dohRuntimeConn, 0, len(r.connections))
	for conn := range r.connections {
		connections = append(connections, conn)
	}
	r.mu.Unlock()
	for _, conn := range connections {
		conn.Close()
	}
	r.pending.Wait()
}

type dohRuntimeConn struct {
	net.Conn
	owner *dohRuntime
	once  sync.Once
}

func (c *dohRuntimeConn) Close() error {
	var err error
	c.once.Do(func() {
		err = c.Conn.Close()
		c.owner.mu.Lock()
		delete(c.owner.connections, c)
		c.owner.mu.Unlock()
	})
	return err
}

func (s *DoHNameServer) Close() error {
	s.runtime.close()
	s.httpClient.CloseIdleConnections()
	return nil
}

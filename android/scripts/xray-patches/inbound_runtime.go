package inbound

import (
	"context"
	"io"
	"sync"
)

// Each inbound belongs to one core generation. Closing only its listening
// socket leaves accepted TCP streams and UDP dispatchers alive indefinitely.
type inboundRuntime struct {
	mu       sync.Mutex
	closed   bool
	pending  sync.WaitGroup
	sessions map[*inboundSession]struct{}
}

type inboundSession struct {
	conn   io.Closer
	cancel context.CancelFunc
}

func (r *inboundRuntime) begin(parent context.Context, conn io.Closer) (context.Context, context.CancelFunc, func(), bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.closed {
		return nil, nil, nil, false
	}
	ctx, cancel := context.WithCancel(parent)
	session := &inboundSession{conn, cancel}
	if r.sessions == nil {
		r.sessions = make(map[*inboundSession]struct{})
	}
	r.sessions[session] = struct{}{}
	r.pending.Add(1)
	var once sync.Once
	finish := func() {
		once.Do(func() {
			cancel()
			r.mu.Lock()
			delete(r.sessions, session)
			r.mu.Unlock()
			r.pending.Done()
		})
	}
	return ctx, cancel, finish, true
}

func (r *inboundRuntime) close() {
	r.mu.Lock()
	r.closed = true
	sessions := make([]*inboundSession, 0, len(r.sessions))
	for session := range r.sessions {
		sessions = append(sessions, session)
	}
	r.mu.Unlock()
	for _, session := range sessions {
		session.cancel()
		_ = session.conn.Close()
	}
	// Nothing can register after closed=true. Do not let retired dispatchers
	// use the Android socket controller after its network selection changes.
	r.pending.Wait()
}

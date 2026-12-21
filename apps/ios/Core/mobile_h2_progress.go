package splithttp

import (
	"crypto/tls"
	"net"
	"sync"
	"sync/atomic"
	"time"

	"github.com/xtls/xray-core/common/idrugpath"
	"github.com/xtls/xray-core/common/mobileevents"
)

const (
	mobileHeaderDelay      = 3 * time.Second
	mobileRotationCooldown = 45 * time.Second
)

var mobileH2Sequence atomic.Uint64

// A group belongs to one http.Transport. The admission decision is made
// per physical connection. No XMUX lease or request needs to be replaced.
type mobileH2Group struct {
	mu           sync.Mutex
	draining     *mobileH2Socket
	lastRotation time.Time
}

type mobileH2Socket struct {
	group                    *mobileH2Group
	id                       uint64
	head, tail               *mobileH2Body
	pending, unread, scratch int
	lastHeader               time.Time
	closed                   bool
}

// Advertise negotiated h2 to net/http on REALITY/uTLS connections.
type mobileH2Conn struct {
	net.Conn
	socket *mobileH2Socket
}

func (mobileH2Conn) ConnectionState() tls.ConnectionState {
	return tls.ConnectionState{NegotiatedProtocol: "h2", HandshakeComplete: true}
}

func (c *DefaultDialerClient) mobileConn(conn net.Conn) mobileH2Conn {
	return mobileH2Conn{Conn: conn, socket: &mobileH2Socket{group: &c.mobileSockets, id: mobileH2Sequence.Add(1)}}
}

func (c mobileH2Conn) Close() error {
	if s := c.socket; s != nil {
		g := s.group
		g.mu.Lock()
		s.closed = true
		if g.draining == s {
			g.draining = nil
		}
		g.mu.Unlock()
	}
	return c.Conn.Close()
}

// Called by the pinned Go transport only during a new reservation. Never
// perform I/O, touch a stream, or call back into net/http under its lock.
func (c mobileH2Conn) HTTP2CanReuse() bool {
	s := c.socket
	if s == nil {
		return true
	}
	g := s.group
	g.mu.Lock()
	if s.closed || g.draining == s {
		g.mu.Unlock()
		return false
	}
	if g.draining != nil || s.pending < 3 {
		g.mu.Unlock()
		return true
	}
	now := time.Now()
	// Three independently writing streams on this socket, with no recent
	// response. The third oldest must itself have waited long enough.
	if now.Sub(s.head.next.next.start) < mobileHeaderDelay || now.Sub(s.lastHeader) < mobileHeaderDelay ||
		now.Sub(g.lastRotation) < mobileRotationCooldown {
		g.mu.Unlock()
		return true
	}
	if _, _, online := idrugpath.Physical.Snapshot(); !online {
		g.mu.Unlock()
		return true
	}
	g.draining, g.lastRotation = s, now
	pending, unread, size, age := s.pending, s.unread, s.scratch, now.Sub(s.head.start)
	g.mu.Unlock()
	if mobileevents.H2 != nil {
		mobileevents.H2(mobileevents.Rotate, s.id, pending, unread, size, age.Milliseconds())
	}
	return false
}

// Only stream-one waits for response headers while uploading. GotConn
// precedes the HTTP/2 header lock, so count actual Write attempts even
// when the transport has not reached its first body.Read yet.
type mobileH2Body struct {
	group       *mobileH2Group
	socket      *mobileH2Socket
	prev, next  *mobileH2Body
	start       time.Time
	complete    bool
	firstBuffer int
}

func (b *mobileH2Body) attach(conn net.Conn) {
	g := b.group
	if g == nil {
		return
	}
	c, _ := conn.(mobileH2Conn)
	g.mu.Lock()
	defer g.mu.Unlock()
	if b.complete || c.socket == b.socket {
		return
	}
	// Go may pick a different socket before the first body read.
	b.unlink()
	b.socket = c.socket
	if b.socket != nil && b.socket.group != g {
		b.socket = nil
	}
	if !b.start.IsZero() {
		b.link()
	}
}

func (b *mobileH2Body) started() {
	if g := b.group; g != nil {
		g.mu.Lock()
		if !b.complete && b.start.IsZero() {
			b.link()
		}
		g.mu.Unlock()
	}
}

// link and unlink run under group.mu. A retry restarts only the age of
// the reservation. Upload bytes always remain in the original pipe.
func (b *mobileH2Body) link() {
	b.start = time.Now()
	s := b.socket
	if s == nil {
		return
	}
	b.prev = s.tail
	if s.tail == nil {
		s.head = b
	} else {
		s.tail.next = b
	}
	s.tail = b
	s.pending++
	if b.firstBuffer == 0 {
		s.unread++
	}
}

func (b *mobileH2Body) unlink() {
	s := b.socket
	if s == nil || b.start.IsZero() {
		return
	}
	if b.prev == nil {
		s.head = b.next
	} else {
		b.prev.next = b.next
	}
	if b.next == nil {
		s.tail = b.prev
	} else {
		b.next.prev = b.prev
	}
	b.prev, b.next = nil, nil
	s.pending--
	if b.firstBuffer == 0 {
		s.unread--
	}
}

func (b *mobileH2Body) read(size int) {
	g := b.group
	if g == nil {
		return
	}
	g.mu.Lock()
	s := b.socket
	if s == nil || b.firstBuffer != 0 {
		g.mu.Unlock()
		return
	}
	b.firstBuffer = size
	if !b.complete && !b.start.IsZero() {
		s.unread--
	}
	increased := size > s.scratch
	if increased {
		s.scratch = size
	}
	pending, unread := s.pending, s.unread
	g.mu.Unlock()
	if increased && mobileevents.H2 != nil {
		mobileevents.H2(mobileevents.Buffer, s.id, pending, unread, size, 0)
	}
}

func (b *mobileH2Body) finished(received bool) {
	g := b.group
	if g == nil {
		return
	}
	g.mu.Lock()
	s := b.socket
	if b.complete || s == nil {
		b.complete = true
		g.mu.Unlock()
		return
	}
	b.complete = true
	b.unlink()
	now := time.Now()
	first := s.lastHeader.IsZero()
	if received {
		s.lastHeader = now
	}
	var elapsed time.Duration
	if !b.start.IsZero() {
		elapsed = now.Sub(b.start)
	}
	pending, unread, size := s.pending, s.unread, s.scratch
	g.mu.Unlock()
	if received && (first || elapsed >= mobileHeaderDelay) && mobileevents.H2 != nil {
		mobileevents.H2(mobileevents.Response, s.id, pending, unread, size, elapsed.Milliseconds())
	}
}

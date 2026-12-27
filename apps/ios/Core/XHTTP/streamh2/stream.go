package streamh2

import (
	"errors"
	"io"
	"net"
	"os"
	"sync"
	"sync/atomic"
	"time"

	"github.com/xtls/xray-core/common/mobilebudget"
	"github.com/xtls/xray-core/common/mobileevents"
	"golang.org/x/net/http2"
)

const (
	frameBytes           = 16 << 10
	maxSendFrame         = 64 << 10
	maxHeaderBurst       = 4
	baseConnectionWindow = 256 << 10
	baseStreamWindow     = 64 << 10
	connectionWindow     = 512 << 10
	streamWindow         = 128 << 10
	bulkWindow           = connectionWindow - streamWindow
	// Limit the extra advertised credit across ALL pools, not just one.
	// Six wider sockets permit at most 1.5 MiB of extra live-window payload.
	wideWindowSlots = 6
	initialWindow   = 65535
	headerBudget    = 512 << 10
	headerLimit     = 64 << 10
	idleTimeout     = time.Minute
	prefaceTimeout  = 6 * time.Second
	writeTimeout    = 20 * time.Second
)

var wideSockets atomic.Int32

func reserveWideWindow() bool {
	if !mobilebudget.AllowWideWindows() {
		return false
	}
	for {
		n := wideSockets.Load()
		if n >= wideWindowSlots {
			return false
		}
		if wideSockets.CompareAndSwap(n, n+1) {
			return true
		}
	}
}

// The connection owns two workers regardless of the number of streams.
// The reader and writer never do socket I/O while holding mu.
type socket struct {
	id                             uint64
	wire                           net.Conn
	authority                      string
	mu                             sync.Mutex
	closeOnce                      sync.Once
	work                           sync.Cond
	err                            error
	draining                       bool
	nextID, maxStreams, maxHeaders uint32
	lastID, active                 uint32
	sendFrame                      int
	queuedHeaders, headerBurst     int
	streams                        map[uint32]*Stream
	pending, ready                 *Stream
	bulk                           *Stream
	controls                       []control
	sendWindow, initialSend        int64
	receiveWindow, credit          int
	receiveLimit, streamLimit      int
	wideWindow                     bool
	lastHeader                     time.Time
	watch                          headerWatch
	idle                           *time.Timer
	pingInterval                   time.Duration
	lastRead                       time.Time
	pingSent                       bool
	pingValue                      [8]byte
	pingTimer                      *time.Timer
	settingsReady                  chan struct{}
	settingsReceived               bool
}

type Stream struct {
	c                             *socket
	id                            uint32
	mode                          Mode
	changed                       sync.Cond
	writes                        sync.Mutex
	readBy, writeBy               *deadline
	prev, next                    *Stream
	headers                       []byte
	listBytes                     uint32
	waiting, firstWrite           time.Time
	responded, probed             bool
	stagedAt                      time.Time
	responseLength                int64
	out                           []byte
	in                            pages
	readBytes                     int
	sendWindow                    int64
	receiveWindow, credit         int
	wantEOF, sentEOF, receivedEOF bool
	err                           error
}

func newSocket(wire net.Conn, authority string, ping time.Duration) *socket {
	window, stream := baseConnectionWindow, baseStreamWindow
	wide := reserveWideWindow()
	if wide {
		window, stream = connectionWindow, streamWindow
	}
	c := &socket{
		id: sequence.Add(1), wire: wire, authority: authority, streams: make(map[uint32]*Stream),
		nextID: 1, maxStreams: maxStreams, maxHeaders: headerLimit,
		sendWindow: initialWindow, initialSend: initialWindow, receiveWindow: window, sendFrame: frameBytes,
		receiveLimit: window, streamLimit: stream, wideWindow: wide,
		lastRead: time.Now(), pingInterval: ping, settingsReady: make(chan struct{}),
	}
	c.work.L = &c.mu
	return c
}

func (c *socket) openLocked(headers []byte, listBytes uint32, mode Mode) *Stream {
	if c.idle != nil {
		c.idle.Stop()
		c.idle = nil
	}
	s := &Stream{c: c, id: c.nextID, mode: mode, headers: headers, listBytes: listBytes,
		sendWindow: c.initialSend, receiveWindow: c.streamLimit, responseLength: -1}
	if mode != Upload {
		s.waiting = mobileevents.Headers.Start()
	}
	s.changed.L = &c.mu
	c.nextID += 2
	c.queuedHeaders += cap(headers)
	c.streams[s.id] = s
	c.enqueue(s)
	return s
}

func (s *Stream) RemoteAddr() net.Addr { return s.c.wire.RemoteAddr() }
func (s *Stream) LocalAddr() net.Addr  { return s.c.wire.LocalAddr() }

func (s *Stream) Read(dst []byte) (int, error) {
	if len(dst) == 0 {
		return 0, nil
	}
	c := s.c
	c.mu.Lock()
	defer c.mu.Unlock()
	for s.in.bytes == 0 {
		if s.receivedEOF {
			return 0, io.EOF
		}
		if s.err != nil {
			return 0, s.err
		}
		if s.readBy.expired() {
			return 0, os.ErrDeadlineExceeded
		}
		s.changed.Wait()
	}
	if s.readBy.expired() {
		return 0, os.ErrDeadlineExceeded
	}
	n := s.in.read(dst)
	if c.err == nil {
		// Once a reader has actually consumed a full window, allow that
		// stream to use more of the existing connection credit. This
		// doesn't reserve pages or raise the connection's memory budget.
		if c.bulk == nil && !s.receivedEOF && s.err == nil {
			s.readBytes += n
			if s.readBytes >= c.streamLimit && (s.responseLength < 0 || s.responseLength > int64(c.streamLimit)) {
				c.bulk = s
				s.credit += c.receiveLimit - 2*c.streamLimit
			}
		}
		c.consumed(s, n)
	}
	return n, nil
}

// There is no upload queue. The original slice belongs to the caller
// until the writer has taken its last byte, or Close has removed the stream.
// A stream waiting for WINDOW_UPDATE holds no extra copy of the payload.
func (s *Stream) Write(src []byte) (int, error) {
	s.writes.Lock()
	defer s.writes.Unlock()
	c := s.c
	c.mu.Lock()
	defer c.mu.Unlock()
	if s.err != nil {
		return 0, s.err
	}
	if s.mode == Download || s.wantEOF {
		return 0, io.ErrClosedPipe
	}
	if s.writeBy.expired() {
		return 0, os.ErrDeadlineExceeded
	}
	if len(src) == 0 {
		return 0, nil
	}
	if s.firstWrite.IsZero() {
		s.firstWrite = time.Now()
	}
	s.out = src
	c.enqueue(s)
	for len(s.out) != 0 && s.err == nil && !s.writeBy.expired() {
		s.changed.Wait()
	}
	n := len(src) - len(s.out)
	s.out = nil
	if n < len(src) {
		if s.err == nil {
			if s.stagedAt.IsZero() {
				// No DATA reached the writer before this caller's deadline.
				s.firstWrite = time.Time{}
			}
			return n, os.ErrDeadlineExceeded
		}
		return n, s.err
	}
	return n, nil
}

// Finish the request without shutting down the response direction.
func (s *Stream) CloseWrite() error {
	s.writes.Lock()
	defer s.writes.Unlock()
	c := s.c
	c.mu.Lock()
	defer c.mu.Unlock()
	if s.err != nil {
		return s.err
	}
	if s.mode != Download && !s.wantEOF {
		s.wantEOF = true
		c.enqueue(s)
	}
	return nil
}

func (s *Stream) Close() error {
	c := s.c
	c.mu.Lock()
	if s.in.bytes > 0 {
		n := s.in.bytes
		s.in = pages{}
		if c.err == nil {
			c.consumed(nil, n)
		}
	}
	if s.err == nil {
		c.end(s, net.ErrClosed, true)
	}
	c.mu.Unlock()
	return nil
}

func (s *Stream) endWait(code int) {
	if !s.waiting.IsZero() {
		if !s.stagedAt.IsZero() {
			s.c.unwatchHeaders(s)
		}
		mobileevents.Headers.End(s.waiting, code)
		s.waiting = time.Time{}
	}
}

func (c *socket) consumed(s *Stream, n int) {
	c.credit += n
	if s != nil && !s.receivedEOF && s.err == nil {
		s.credit += n
		if s.credit >= frameBytes || s.receiveWindow <= frameBytes {
			c.enqueue(s)
		}
	}
	if c.credit >= frameBytes || c.receiveWindow <= frameBytes {
		c.work.Signal()
	}
}

// Called with mu held. No callback into the connection pool.
func (c *socket) end(s *Stream, err error, reset bool) {
	if s.err != nil {
		return
	}
	s.err = err
	s.readBy.stop()
	s.writeBy.stop()
	c.dequeue(s)
	if c.bulk == s {
		c.bulk = nil
	}
	if errors.Is(err, net.ErrClosed) {
		s.endWait(-2)
	} else {
		s.endWait(-1)
	}
	if s.headers != nil {
		c.queuedHeaders -= cap(s.headers)
		s.headers = nil
	} else {
		c.active--
		if reset && !(s.sentEOF && s.receivedEOF) {
			c.control(control{kind: http2.FrameRSTStream, id: s.id, code: http2.ErrCodeCancel})
		}
		c.work.Signal()
	}
	delete(c.streams, s.id)
	s.changed.Broadcast()
	if len(c.streams) == 0 && c.err == nil {
		// Retire an empty, unresponsive socket even if no further Open
		// arrives. The writer flushes CANCEL before closing the wire.
		if c.watch.expired {
			c.draining = true
		}
		if !c.draining {
			c.idle = time.AfterFunc(idleTimeout, func() {
				c.mu.Lock()
				if len(c.streams) == 0 && c.err == nil {
					c.failLocked(net.ErrClosed)
				}
				c.mu.Unlock()
			})
		}
		c.work.Signal()
	}
}

func (c *socket) failLocked(err error) {
	if c.err != nil {
		return
	}
	if err == nil || err == io.EOF {
		err = io.ErrUnexpectedEOF
	}
	c.err = err
	if c.wideWindow {
		// No more DATA is admitted on this connection. The existing
		// stream/GC lifecycle owns any already-buffered bytes.
		c.wideWindow = false
		wideSockets.Add(-1)
	}
	if !c.settingsReceived {
		close(c.settingsReady)
	}
	if c.pingTimer != nil {
		c.pingTimer.Stop()
	}
	if c.idle != nil {
		c.idle.Stop()
		c.idle = nil
	}
	for _, s := range c.streams {
		c.end(s, err, false)
	}
	c.controls = nil
	c.work.Broadcast()
}

func (c *socket) stop(err error) {
	c.mu.Lock()
	c.failLocked(err)
	c.mu.Unlock()
	c.closeOnce.Do(func() { c.wire.Close() })
}

// A partially read stream can own at most two partial pages. All other
// pages contain bytes accounted for by the connection receive window.
const pageBytes = 4096

type page struct {
	next       *page
	data       [pageBytes]byte
	begin, end int
}
type pages struct {
	head, tail *page
	bytes      int
}

var freePages = sync.Pool{New: func() any { return new(page) }}

func (p *pages) push(data []byte) {
	for len(data) > 0 {
		if p.tail == nil || p.tail.end == pageBytes {
			q := freePages.Get().(*page)
			if p.tail == nil {
				p.head = q
			} else {
				p.tail.next = q
			}
			p.tail = q
		}
		n := copy(p.tail.data[p.tail.end:], data)
		p.tail.end += n
		p.bytes += n
		data = data[n:]
	}
}
func (p *pages) read(dst []byte) int {
	total := 0
	for len(dst) > 0 && p.head != nil {
		q := p.head
		n := copy(dst, q.data[q.begin:q.end])
		total += n
		dst = dst[n:]
		q.begin += n
		p.bytes -= n
		if q.begin == q.end {
			p.head = q.next
			if p.head == nil {
				p.tail = nil
			}
			q.begin = 0
			q.end = 0
			q.next = nil
			freePages.Put(q)
		}
	}
	return total
}

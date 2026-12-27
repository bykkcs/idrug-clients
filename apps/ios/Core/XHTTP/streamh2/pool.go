// Package streamh2 carries XHTTP's full-duplex streams over established
// TLS/REALITY connections. It owns no routes, credentials or retry policy.
package streamh2

import (
	"context"
	"errors"
	"net"
	"net/http"
	"sync"
	"sync/atomic"
	"time"

	"github.com/xtls/xray-core/common/idrugpath"
	"github.com/xtls/xray-core/common/mobileevents"
)

type Mode uint8

const (
	Duplex Mode = iota
	Download
	Upload
	maxSockets     = 3
	maxStreams     = 256
	dialTimeout    = 8 * time.Second
	headerDelay    = 3 * time.Second
	rotationDelay  = 45 * time.Second
	expansionDelay = 2 * time.Second
)

var sequence atomic.Uint64
var errCapacity = errors.New("XHTTP/2 connection capacity reached")

type Pool struct {
	mu           sync.Mutex
	closed       bool
	sockets      []*socket
	dialing      *attempt
	lastRotation time.Time
}

// Admission is local to this socket. A busy/slow connection is still
// allowed to complete all existing streams; prefer an existing healthy
// socket before paying for another TLS handshake.
type admission uint8

const (
	admissionReady admission = iota
	admissionBusy
	admissionDelayed
	admissionSuspect
)

// Called under socket.mu. Only scan streams when a header watch is active.
// A reply on one stream cannot hide a batch of other delayed requests.
func (c *socket) admissionLocked(mode Mode, now time.Time, online bool) admission {
	if online {
		if c.watch.suspect && c.watch.probeEpoch != nil && c.watch.probeEpoch.Err() == nil {
			return admissionSuspect
		}
		if c.watch.expired {
			return admissionDelayed
		}
		if c.watch.waiting != 0 && !c.watch.probeAt.IsZero() {
			var oldest time.Duration
			delayed := 0
			for _, s := range c.streams {
				if s.stagedAt.IsZero() || s.waiting.IsZero() {
					continue
				}
				age := now.Sub(s.stagedAt)
				if age >= probeDelay {
					delayed++
					oldest = max(oldest, age)
				}
			}
			threshold := headerDelay
			if c.watch.acked {
				threshold = responsiveDelay
			}
			// A single legitimately slow request is cheap to keep; a
			// batch is evidence that more requests would amplify a stall.
			if delayed >= 2 || oldest >= threshold {
				return admissionDelayed
			}
			if delayed != 0 {
				return admissionBusy
			}
		}
	}
	// Prefer a socket with usable flow-control credit, but don't open a
	// connection just because ordinary backpressure briefly uses a window.
	if mode != Upload && c.receiveWindow+c.credit < frameBytes ||
		mode != Download && c.sendWindow <= 0 {
		return admissionBusy
	}
	return admissionReady
}

func (c *socket) canOpenLocked(mode Mode, headerCapacity int) bool {
	return c.settingsReceived && !c.draining && c.err == nil &&
		c.nextID < 1<<31 && len(c.streams) < int(c.maxStreams) &&
		(mode == Upload || c.receiveWindow != 0 || c.credit != 0) &&
		c.queuedHeaders+headerCapacity <= headerBudget
}

// All waiters share one failed handshake. The initiating caller's own
// cancellation is local, so other callers can elect a fresh dialer.
type attempt struct {
	done   chan struct{}
	cancel context.CancelFunc
	err    error
}

// Open never retries application bytes. Callers own the stream until Close.
// One concurrent dial per pool prevents a burst from creating parallel
// REALITY handshakes. Locks are taken pool first, then socket, never reversed.
func (p *Pool) Open(ctx context.Context, req *http.Request, mode Mode, transport *http.Transport) (stream *Stream, err error) {
	start := mobileevents.Connect.Start()
	defer func() {
		code := 0
		if err != nil {
			code = -1
			if ctx.Err() != nil {
				code = -2
			}
		}
		mobileevents.Connect.EndContext(ctx, start, code)
	}()
	header, listBytes, err := encodeHeaders(req)
	if err != nil {
		return nil, err
	}
	if transport == nil || transport.DialTLSContext == nil {
		return nil, errors.New("XHTTP/2 requires a dialer")
	}
	authority := req.URL.Host
	// If a speculative alternative fails, one final scan may reuse a
	// recovered existing socket. Never start a second speculative dial
	// for the same Open, and never retry request bytes.
	var expansionErr error
	for {
		p.mu.Lock()
		if p.closed {
			p.mu.Unlock()
			return nil, net.ErrClosed
		}
		if err := ctx.Err(); err != nil {
			p.mu.Unlock()
			return nil, err
		}
		p.compact()
		now := time.Now()
		_, _, online := idrugpath.Physical.Snapshot()
		var pending, fallback, suspect *socket
		fallbackRank := admissionSuspect
		for _, c := range p.sockets {
			if c.authority != authority {
				continue
			}
			c.mu.Lock()
			if !c.settingsReceived && c.err == nil && !c.draining {
				pending = c
				c.mu.Unlock()
				continue
			}
			if !c.canOpenLocked(mode, cap(header)) {
				c.mu.Unlock()
				continue
			}
			if listBytes > c.maxHeaders {
				c.mu.Unlock()
				p.mu.Unlock()
				return nil, errors.New("XHTTP/2 request headers exceed peer limit")
			}
			rank := c.admissionLocked(mode, now, online)
			if rank != admissionReady {
				if rank == admissionSuspect {
					suspect = c
				} else if rank < fallbackRank {
					fallback, fallbackRank = c, rank
				}
				c.mu.Unlock()
				continue
			}
			// Retain the grouped-write safeguard for a writer that has not
			// even staged its first DATA yet.
			if expansionErr == nil && len(p.sockets) < maxSockets && c.shouldDrain(p.lastRotation) {
				p.lastRotation = now
				c.draining = true
				c.work.Signal()
				c.mu.Unlock()
				continue
			}
			stream = c.openLocked(header, listBytes, mode)
			c.mu.Unlock()
			p.mu.Unlock()
			return stream, nil
		}
		// If another healthy socket did not exist, allow bounded expansion
		// for a delayed batch. Healthy-but-busy sockets remain usable.
		// A pending handshake is shared, never duplicated.
		grow := expansionErr == nil && online && fallbackRank == admissionDelayed &&
			(pending != nil || p.dialing != nil ||
				(len(p.sockets) < maxSockets && now.Sub(p.lastRotation) >= expansionDelay))
		if fallback != nil && !grow {
			fallback.mu.Lock()
			if fallback.canOpenLocked(mode, cap(header)) && listBytes <= fallback.maxHeaders &&
				fallback.admissionLocked(mode, time.Now(), online) != admissionSuspect {
				stream = fallback.openLocked(header, listBytes, mode)
				fallback.mu.Unlock()
				p.mu.Unlock()
				return stream, nil
			}
			// The peer changed its settings or health after the first pass.
			fallback.mu.Unlock()
			p.mu.Unlock()
			continue
		}
		if expansionErr != nil {
			p.mu.Unlock()
			return nil, expansionErr
		}
		if pending != nil {
			p.mu.Unlock()
			select {
			case <-ctx.Done():
				return nil, ctx.Err()
			case <-pending.settingsReady:
				pending.mu.Lock()
				settingsErr := pending.err
				pending.mu.Unlock()
				if settingsErr != nil {
					if !grow {
						return nil, settingsErr
					}
					expansionErr = settingsErr
				}
				continue
			}
		}
		if wait := p.dialing; wait != nil {
			p.mu.Unlock()
			select {
			case <-ctx.Done():
				return nil, ctx.Err()
			case <-wait.done:
				if wait.err != nil {
					if !grow {
						return nil, wait.err
					}
					expansionErr = wait.err
				}
				continue
			}
		}
		if len(p.sockets) >= maxSockets {
			p.mu.Unlock()
			return nil, errCapacity
		}
		var rotation *socket
		if grow {
			rotation = fallback
		} else if suspect != nil {
			rotation = suspect
		}
		if rotation != nil {
			p.lastRotation = now
			// Reversible admission rotation: report actual ages, not an
			// invented timeout, and retain every accepted stream.
			rotation.mu.Lock()
			rotation.reportRotation(now)
			rotation.mu.Unlock()
		}
		dialCtx, cancel := context.WithTimeout(ctx, dialTimeout)
		a := &attempt{done: make(chan struct{}), cancel: cancel}
		p.dialing = a
		p.mu.Unlock()
		addr := authority
		if req.URL.Port() == "" {
			addr = net.JoinHostPort(req.URL.Hostname(), "443")
		}
		conn, err := transport.DialTLSContext(dialCtx, "tcp", addr)
		p.mu.Lock()
		switch {
		case p.closed:
			err = net.ErrClosed
		case ctx.Err() != nil:
			err = ctx.Err()
		default:
			if dialCtx.Err() != nil {
				err = dialCtx.Err()
			}
			if err == nil && conn == nil {
				err = net.ErrClosed
			}
			a.err = err
		}
		cancel()
		if p.dialing == a {
			p.dialing = nil
			close(a.done)
		}
		if err != nil {
			p.mu.Unlock()
			if conn != nil {
				conn.Close()
			}
			if grow && ctx.Err() == nil && !errors.Is(err, net.ErrClosed) {
				expansionErr = err
				continue
			}
			return nil, err
		}
		var ping time.Duration
		if transport.HTTP2 != nil {
			ping = transport.HTTP2.SendPingTimeout
		}
		c := newSocket(conn, authority, ping)
		p.sockets = append(p.sockets, c)
		stream = c.openLocked(header, listBytes, mode)
		go c.receive()
		go c.send()
		p.mu.Unlock()
		if mobileevents.H2 != nil {
			mobileevents.H2(mobileevents.Socket, c.id, 0, 0, frameBytes, 0)
		}
		return stream, nil
	}
}

func (p *Pool) compact() {
	live := p.sockets[:0]
	for _, c := range p.sockets {
		c.mu.Lock()
		keep := c.err == nil
		c.mu.Unlock()
		if keep {
			live = append(live, c)
		}
	}
	clear(p.sockets[len(live):])
	p.sockets = live
}

func (p *Pool) Close() {
	p.mu.Lock()
	sockets := p.sockets
	p.sockets = nil
	p.closed = true
	if a := p.dialing; a != nil {
		p.dialing = nil
		a.err = net.ErrClosed
		close(a.done)
		a.cancel()
	}
	p.mu.Unlock()
	for _, c := range sockets {
		c.stop(net.ErrClosed)
	}
}

// Count only streams attempting a nonempty write on this socket. A response
// from a different socket cannot hide its stall. An upload-only POST may
// legitimately receive no response until EOF.
func (c *socket) shouldDrain(last time.Time) bool {
	if len(c.streams) < 3 && c.watch.waiting == 0 && !c.watch.expired {
		return false
	}
	now := time.Now()
	// An already expired batch is stronger evidence than the global
	// speculative-rotation cooldown; don't feed it new streams.
	if (!c.watch.expired && now.Sub(last) < rotationDelay) || now.Sub(c.lastHeader) < headerDelay {
		return false
	}
	pending, unread, slow := 0, 0, 0
	var age, stagedAge time.Duration
	for _, s := range c.streams {
		if s.mode != Duplex || s.responded || s.firstWrite.IsZero() {
			continue
		}
		pending++
		if s.stagedAt.IsZero() {
			unread++
		} else {
			stagedAge = max(stagedAge, now.Sub(s.stagedAt))
		}
		wait := now.Sub(s.firstWrite)
		if wait >= headerDelay {
			slow++
		}
		age = max(age, wait)
	}
	// A single missing response matters too. An ACK buys a small grace
	// period on a responsive connection. Retain the grouped-write check for
	// a blocked writer that hasn't handed any DATA to the transport yet.
	threshold := headerDelay
	if c.watch.acked {
		threshold = responsiveDelay
	}
	if slow < 3 && stagedAge < threshold && !c.watch.expired {
		return false
	}
	if _, _, ok := idrugpath.Physical.Snapshot(); !ok {
		return false
	}
	if mobileevents.H2 != nil {
		mobileevents.H2(mobileevents.Rotate, c.id, pending, unread, c.sendFrame, age.Milliseconds())
	}
	return true
}

// Called under socket.mu only when a new handshake is actually elected.
func (c *socket) reportRotation(now time.Time) {
	if mobileevents.H2 == nil {
		return
	}
	pending, unread := 0, 0
	var age time.Duration
	for _, s := range c.streams {
		if s.mode != Duplex || s.responded || s.firstWrite.IsZero() {
			continue
		}
		pending++
		if s.stagedAt.IsZero() {
			unread++
		}
		age = max(age, now.Sub(s.firstWrite))
	}
	mobileevents.H2(mobileevents.Rotate, c.id, pending, unread, c.sendFrame, age.Milliseconds())
}

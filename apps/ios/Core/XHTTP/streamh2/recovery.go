package streamh2

import (
	"context"
	"encoding/binary"
	"os"
	"time"

	"github.com/xtls/xray-core/common/idrugpath"
	"github.com/xtls/xray-core/common/mobileevents"
	"golang.org/x/net/http2"
)

// A stream-one peer flushes final headers before dispatching the tunnel.
// Give delayed replies (including the observed 7.2s recovery) time to arrive.
// A PING only tests the H2 peer. It never renews a stream's deadline.
const (
	probeDelay      = 2 * time.Second
	probeTimeout    = 2 * time.Second
	responsiveDelay = 5 * time.Second
	headerTimeout   = 10 * time.Second
)

// All fields are protected by socket.mu. One lazy timer covers every pending
// Duplex on the socket. No wakeups for established streams, idle sockets or upload-only POSTs.
type headerWatch struct {
	timer        *time.Timer
	waiting      int
	covered      int // requests already active when this PING was queued
	probeID      uint64
	probeAt      time.Time
	probeEpoch   context.Context
	probeChecked bool
	acked        bool
	expired      bool
}

func (c *socket) watchHeaders(s *Stream) {
	// Start once the writer has taken real DATA, not at Open: a zero flow
	// window or an application that hasn't written yet isn't a missing reply.
	s.stagedAt = time.Now()
	w := &c.watch
	w.waiting++
	if w.waiting == 1 {
		if w.timer == nil {
			w.timer = time.AfterFunc(probeDelay, c.checkHeaders)
		} else {
			w.timer.Reset(probeDelay)
		}
	}
}

func (c *socket) unwatchHeaders(s *Stream) {
	w := &c.watch
	w.waiting--
	if w.waiting == 0 {
		w.timer.Stop()
	}
	if !s.probed {
		return
	}
	w.covered--
	if w.covered != 0 {
		return
	}
	// Later writes don't inherit either the result or timeout of this
	// probe. A delayed ACK must still match the next probe's own token.
	w.probeAt = time.Time{}
	w.probeEpoch = nil
	w.probeChecked = false
	w.acked = false
	if w.waiting != 0 && c.err == nil {
		var oldest time.Time
		for _, other := range c.streams {
			if other == s || other.stagedAt.IsZero() || other.waiting.IsZero() {
				continue
			}
			if oldest.IsZero() || other.stagedAt.Before(oldest) {
				oldest = other.stagedAt
			}
		}
		w.timer.Reset(time.Until(oldest.Add(probeDelay)))
	}
}

func (c *socket) probeAck(data [8]byte) {
	w := &c.watch
	if w.probeAt.IsZero() || w.acked || binary.BigEndian.Uint64(data[:]) != w.probeID {
		return
	}
	w.acked = true
	if mobileevents.H2 != nil {
		mobileevents.H2(mobileevents.ProbeACK, c.id, w.waiting, 0, c.sendFrame, time.Since(w.probeAt).Milliseconds())
	}
}

// Use absolute stream ages even when a stopped timer was already dispatched.
// Expire only unanswered requests, never replay a byte or close their siblings.
// No Pool lock, network I/O or callbacks into the dialer from this timer.
func (c *socket) checkHeaders() {
	c.mu.Lock()
	defer c.mu.Unlock()
	w := &c.watch
	if c.err != nil || w.waiting == 0 {
		return
	}
	now := time.Now()
	// No ACK and no incoming frame since the probe was queued: the
	// exchange is stalled, including a writer blocked before sending PING.
	// An unrelated frame proves peer progress. A physical-network change
	// invalidates the probe. In both cases retain the individual hard limit.
	deadProbe := false
	if !w.probeAt.IsZero() && !w.acked && !w.probeChecked && !now.Before(w.probeAt.Add(probeTimeout)) {
		w.probeChecked = true
		if w.probeEpoch != nil && w.probeEpoch.Err() == nil && !c.lastRead.After(w.probeAt) {
			deadProbe = true
			w.expired = true
			c.draining = true
			c.work.Signal()
		}
	}
	var oldest time.Time
	for _, s := range c.streams {
		if s.stagedAt.IsZero() || s.waiting.IsZero() {
			continue
		}
		age := now.Sub(s.stagedAt)
		if age >= headerTimeout || (deadProbe && s.probed) {
			if mobileevents.H2 != nil {
				mobileevents.H2(mobileevents.Expire, c.id, w.waiting, 0, c.sendFrame, age.Milliseconds())
			}
			if now.Sub(c.lastHeader) >= headerDelay {
				w.expired = true
			}
			c.end(s, os.ErrDeadlineExceeded, true)
			continue
		}
		if oldest.IsZero() || s.stagedAt.Before(oldest) {
			oldest = s.stagedAt
		}
	}
	if oldest.IsZero() || c.err != nil {
		return
	}
	due := oldest.Add(headerTimeout)
	if w.probeAt.IsZero() {
		probe := oldest.Add(probeDelay)
		if now.Before(probe) {
			due = probe
		} else if epoch, _, online := idrugpath.Physical.Snapshot(); online && c.settingsReceived {
			// Keepalive increments only the high byte. The low bit distinguishes
			// these probes, including late ACKs from previous batches of streams.
			w.probeID += 2
			w.probeID |= 1
			w.probeAt = now
			w.probeEpoch = epoch
			w.probeChecked = false
			w.covered = w.waiting
			for _, s := range c.streams {
				if !s.stagedAt.IsZero() && !s.waiting.IsZero() {
					s.probed = true
				}
			}
			var value [8]byte
			binary.BigEndian.PutUint64(value[:], w.probeID)
			c.control(control{kind: http2.FramePing, ping: value})
			if c.err != nil {
				return
			}
			if mobileevents.H2 != nil {
				mobileevents.H2(mobileevents.Probe, c.id, w.waiting, 0, c.sendFrame, now.Sub(oldest).Milliseconds())
			}
		}
	}
	// The same lazy timer enforces the probe deadline. Do not wait until
	// the ten-second per-stream limit just to discover a silent connection.
	if !w.probeAt.IsZero() && !w.acked && !w.probeChecked {
		if probeDue := w.probeAt.Add(probeTimeout); probeDue.Before(due) {
			due = probeDue
		}
	}
	w.timer.Reset(time.Until(due))
}

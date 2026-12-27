package streamh2

import (
	"bufio"
	"errors"
	"fmt"
	"io"
	"math"
	"strconv"
	"time"

	"github.com/xtls/xray-core/common/mobileevents"
	"golang.org/x/net/http2"
	"golang.org/x/net/http2/hpack"
)

func (c *socket) receive() {
	c.stop(c.readLoop())
}

func (c *socket) readLoop() error {
	r := http2.NewFramer(nil, bufio.NewReaderSize(c.wire, frameBytes))
	// accept consumes the frame synchronously and copies DATA to owned pages.
	r.SetReuseFrames()
	r.SetMaxReadFrameSize(frameBytes)
	r.MaxHeaderListSize = headerLimit
	r.ReadMetaHeaders = hpack.NewDecoder(4096, nil)
	if err := c.wire.SetReadDeadline(time.Now().Add(prefaceTimeout)); err != nil {
		return err
	}
	first := true
	for {
		f, err := r.ReadFrame()
		if err != nil {
			var streamErr http2.StreamError
			if !first && errors.As(err, &streamErr) {
				c.mu.Lock()
				if s := c.streams[streamErr.StreamID]; s != nil {
					c.end(s, streamErr, true)
				}
				c.mu.Unlock()
				continue
			}
			return err
		}
		if first {
			sf, ok := f.(*http2.SettingsFrame)
			if !ok || sf.IsAck() {
				return http2.ConnectionError(http2.ErrCodeProtocol)
			}
			if err = c.wire.SetReadDeadline(time.Time{}); err != nil {
				return err
			}
			first = false
		}
		c.mu.Lock()
		if c.pingInterval > 0 || c.watch.waiting != 0 {
			c.lastRead = time.Now()
			c.watch.suspect = false // incoming frames demonstrate transport progress
		}
		err = c.accept(f)
		c.mu.Unlock()
		if err != nil {
			return err
		}
	}
}

func (c *socket) accept(f http2.Frame) error {
	if c.err != nil {
		return c.err
	}
	id := f.Header().StreamID
	switch f.(type) {
	case *http2.WindowUpdateFrame, *http2.RSTStreamFrame, *http2.MetaHeadersFrame, *http2.DataFrame:
		if id != 0 && (id > c.lastID || id%2 == 0) {
			return http2.ConnectionError(http2.ErrCodeProtocol)
		}
	}
	s := c.streams[id]
	switch x := f.(type) {
	case *http2.SettingsFrame:
		if x.IsAck() {
			return nil
		}
		if x.HasDuplicates() {
			return http2.ConnectionError(http2.ErrCodeProtocol)
		}
		if err := x.ForeachSetting(c.setting); err != nil {
			return err
		}
		c.control(control{kind: http2.FrameSettings})
		if !c.settingsReceived {
			c.settingsReceived = true
			close(c.settingsReady)
			if c.pingInterval > 0 {
				c.pingTimer = time.AfterFunc(c.pingInterval, c.keepAlive)
			}
		}
	case *http2.PingFrame:
		if !x.IsAck() {
			c.control(control{kind: http2.FramePing, ping: x.Data, ack: true})
		} else if x.Data == c.pingValue {
			c.pingSent = false
		} else {
			c.probeAck(x.Data)
		}
	case *http2.GoAwayFrame:
		c.draining = true
		for _, stream := range c.streams {
			if stream.id > x.LastStreamID || stream.headers != nil {
				c.end(stream, io.ErrUnexpectedEOF, false)
			}
		}
		c.work.Signal()
	case *http2.PushPromiseFrame:
		return http2.ConnectionError(http2.ErrCodeProtocol)
	case *http2.WindowUpdateFrame:
		if id == 0 {
			c.sendWindow += int64(x.Increment)
			if c.sendWindow > math.MaxInt32 {
				return http2.ConnectionError(http2.ErrCodeFlowControl)
			}
		} else if s != nil {
			s.sendWindow += int64(x.Increment)
			if s.sendWindow > math.MaxInt32 {
				c.end(s, http2.StreamError{StreamID: id, Code: http2.ErrCodeFlowControl}, true)
			}
		}
		c.work.Signal()
	case *http2.RSTStreamFrame:
		if s != nil {
			c.end(s, http2.StreamError{StreamID: id, Code: x.ErrCode}, false)
		}
	case *http2.MetaHeadersFrame:
		if s != nil {
			c.response(s, x)
		}
	case *http2.DataFrame:
		return c.data(s, x)
	}
	return nil
}

func (c *socket) setting(v http2.Setting) error {
	if err := v.Valid(); err != nil {
		return err
	}
	switch v.ID {
	case http2.SettingMaxFrameSize:
		c.sendFrame = min(int(v.Val), maxSendFrame)
	case http2.SettingMaxConcurrentStreams:
		c.maxStreams = min(v.Val, maxStreams)
	case http2.SettingInitialWindowSize:
		delta := int64(v.Val) - c.initialSend
		for _, s := range c.streams {
			s.sendWindow += delta
			if s.sendWindow > math.MaxInt32 {
				return http2.ConnectionError(http2.ErrCodeFlowControl)
			}
		}
		c.initialSend = int64(v.Val)
	case http2.SettingMaxHeaderListSize:
		c.maxHeaders = min(v.Val, headerLimit)
	}
	return nil
}

func (c *socket) response(s *Stream, f *http2.MetaHeadersFrame) {
	bad := http2.StreamError{StreamID: s.id, Code: http2.ErrCodeProtocol}
	if f.Truncated || s.receivedEOF || s.headers != nil {
		c.end(s, bad, true)
		return
	}
	if s.responded {
		if len(f.PseudoFields()) != 0 || !f.StreamEnded() {
			c.end(s, bad, true)
			return
		}
	} else {
		status := f.PseudoValue("status")
		code, err := strconv.Atoi(status)
		if err != nil || len(f.PseudoFields()) != 1 || len(status) != 3 || code < 100 || code == 101 {
			c.end(s, bad, true)
			return
		}
		if code < 200 {
			if f.StreamEnded() {
				c.end(s, bad, true)
			}
			return
		}
		s.endWait(code)
		if code != 200 {
			c.end(s, fmt.Errorf("XHTTP/2 status %d", code), true)
			return
		}
		for _, h := range f.RegularFields() {
			switch h.Name {
			case "content-length":
				n, err := strconv.ParseInt(h.Value, 10, 64)
				if err != nil || n < 0 || (s.responseLength >= 0 && s.responseLength != n) {
					c.end(s, bad, true)
					return
				}
				s.responseLength = n
			case "content-encoding":
				if h.Value != "" && h.Value != "identity" {
					c.end(s, bad, true)
					return
				}
			case "connection", "upgrade", "transfer-encoding", "proxy-connection", "keep-alive":
				c.end(s, bad, true)
				return
			}
		}
		s.responded = true
		if s.mode == Duplex {
			now := time.Now()
			first := c.lastHeader.IsZero()
			c.lastHeader = now
			c.watch.expired = false
			var age time.Duration
			if !s.firstWrite.IsZero() {
				age = now.Sub(s.firstWrite)
			}
			if mobileevents.H2 != nil && (first || age >= headerDelay) {
				pending, unread := 0, 0
				for _, other := range c.streams {
					if other.mode != Duplex || other.responded || other.firstWrite.IsZero() {
						continue
					}
					pending++
					if other.stagedAt.IsZero() {
						unread++
					}
				}
				mobileevents.H2(mobileevents.Response, c.id, pending, unread, c.sendFrame, age.Milliseconds())
			}
		}
	}
	if f.StreamEnded() {
		c.remoteEOF(s)
	}
}

func (c *socket) data(s *Stream, f *http2.DataFrame) error {
	n := int(f.Header().Length)
	c.receiveWindow -= n
	if c.receiveWindow < 0 {
		return http2.ConnectionError(http2.ErrCodeFlowControl)
	}
	if s == nil {
		c.consumed(nil, n)
		return nil
	}
	s.receiveWindow -= n
	data := f.Data()
	if s.receiveWindow < 0 || !s.responded || s.receivedEOF || (s.responseLength >= 0 && int64(len(data)) > s.responseLength) {
		c.consumed(nil, n)
		c.end(s, http2.StreamError{StreamID: s.id, Code: http2.ErrCodeProtocol}, true)
		return nil
	}
	if s.responseLength >= 0 {
		s.responseLength -= int64(len(data))
	}
	if s.mode == Upload {
		c.consumed(s, n)
	} else {
		if pad := n - len(data); pad > 0 {
			c.consumed(s, pad)
		}
		if len(data) > 0 {
			s.in.push(data)
			s.changed.Broadcast()
		}
	}
	if f.StreamEnded() {
		c.remoteEOF(s)
	}
	// A small earlier read may be below the coalescing threshold.
	// Advertise it when only a frame remains, before the peer is forced
	// to wait at zero. No additional credit or memory is created.
	if c.receiveWindow <= frameBytes && c.credit > 0 {
		c.work.Signal()
	}
	if s.receiveWindow <= frameBytes && s.credit > 0 && !s.receivedEOF {
		c.enqueue(s)
	}
	return nil
}

func (c *socket) remoteEOF(s *Stream) {
	if s.responseLength > 0 {
		c.end(s, io.ErrUnexpectedEOF, true)
		return
	}
	s.receivedEOF = true
	if c.bulk == s {
		c.bulk = nil
	}
	s.changed.Broadcast()
}

// Only profiles explicitly requesting keepalive get this timer.
func (c *socket) keepAlive() {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.err != nil {
		return
	}
	if c.pingSent {
		c.failLocked(errors.New("XHTTP/2 ping timeout"))
		return
	}
	if remaining := c.pingInterval - time.Since(c.lastRead); remaining > 0 {
		c.pingTimer.Reset(remaining)
		return
	}
	c.pingValue[0]++
	c.pingSent = true
	c.control(control{kind: http2.FramePing, ping: c.pingValue})
	c.pingTimer.Reset(10 * time.Second)
}

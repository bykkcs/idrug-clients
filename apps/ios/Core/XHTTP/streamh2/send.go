package streamh2

import (
	"encoding/binary"
	"errors"
	"io"
	"math/bits"
	"net"
	"time"

	"golang.org/x/net/http2"
)

// Opening HEADERS must be sent in increasing ID order even while
// SETTINGS_MAX_CONCURRENT_STREAMS changes. After opening, the stream
// moves to the round-robin DATA queue and may wait for its own credit.
func (c *socket) queue(s *Stream) **Stream {
	if s.headers != nil {
		return &c.pending
	}
	return &c.ready
}

func (c *socket) enqueue(s *Stream) {
	if s.err != nil {
		return
	}
	if s.next == nil {
		head := c.queue(s)
		if *head == nil {
			*head = s
			s.next, s.prev = s, s
		} else {
			s.next, s.prev = *head, (*head).prev
			s.prev.next, s.next.prev = s, s
		}
	}
	// A queued upload can be asleep on zero send credit and still need
	// to advertise newly consumed response bytes to the peer.
	c.work.Signal()
}

func (c *socket) dequeue(s *Stream) {
	if s.next == nil {
		return
	}
	head := c.queue(s)
	if s.next == s {
		*head = nil
	} else {
		s.prev.next, s.next.prev = s.next, s.prev
		if *head == s {
			*head = s.next
		}
	}
	s.prev, s.next = nil, nil
}

type control struct {
	kind http2.FrameType
	id   uint32
	code http2.ErrCode
	ping [8]byte
	ack  bool
}

func (c *socket) control(v control) {
	if c.err != nil {
		return
	}
	if len(c.controls) >= 2*maxStreams {
		c.failLocked(errors.New("XHTTP/2 control queue exceeded"))
		return
	}
	c.controls = append(c.controls, v)
	c.work.Signal()
}

type outgoing struct {
	control
	payload   []byte
	end       bool
	increment uint32
}

func (f outgoing) write(w *http2.Framer, wire io.Writer) error {
	switch f.kind {
	case http2.FrameHeaders:
		n := min(frameBytes, len(f.payload))
		rest := f.payload[n:]
		if err := w.WriteHeaders(http2.HeadersFrameParam{StreamID: f.id, BlockFragment: f.payload[:n], EndHeaders: len(rest) == 0, EndStream: f.end}); err != nil {
			return err
		}
		for len(rest) > 0 {
			n = min(frameBytes, len(rest))
			if err := w.WriteContinuation(f.id, n == len(rest), rest[:n]); err != nil {
				return err
			}
			rest = rest[n:]
		}
		return nil
	case http2.FrameData:
		if f.end {
			return w.WriteData(f.id, true, nil)
		}
		n, err := wire.Write(f.payload)
		if err == nil && n != len(f.payload) {
			return io.ErrShortWrite
		}
		return err
	case http2.FrameWindowUpdate:
		return w.WriteWindowUpdate(f.id, f.increment)
	case http2.FrameSettings:
		return w.WriteSettingsAck()
	case http2.FramePing:
		return w.WritePing(f.ack, f.ping)
	case http2.FrameRSTStream:
		return w.WriteRSTStream(f.id, f.code)
	}
	return errors.New("XHTTP/2 unknown control")
}

// A single buffer belongs to the socket writer. Prepare unpadded DATA
// directly in wire format (RFC 9113 sections 4.1 and 6.1), so releasing
// the caller's slice doesn't require another copy through Framer.WriteData.
// The framer handles END_STREAM, padding-free headers and control frames.
const dataPrefix = 9

type dataBuffer []byte

func (b *dataBuffer) stage(id uint32, src []byte) {
	offset := len(*b)
	n := len(src)
	if cap(*b) < offset+dataPrefix+n {
		capacity := max(1024, 1<<bits.Len(uint(offset+n-1)))
		buf := make([]byte, dataPrefix+capacity)
		copy(buf, *b)
		*b = buf
	}
	*b = (*b)[:offset+dataPrefix+n]
	packet := (*b)[offset:]
	binary.BigEndian.PutUint32(packet[:4], uint32(n)<<8|uint32(http2.FrameData))
	packet[4] = 0
	binary.BigEndian.PutUint32(packet[5:9], id)
	copy(packet[dataPrefix:], src)
}

// Window credit is reserved and payload ownership transferred under mu.
func (c *socket) take(s *Stream, scratch *dataBuffer) (f outgoing, ok bool) {
	f.id = s.id
	if s.credit > 0 && !s.receivedEOF {
		f.kind = http2.FrameWindowUpdate
		f.increment = uint32(s.credit)
		s.receiveWindow += s.credit
		s.credit = 0
	} else if len(s.out) > 0 {
		n := min(len(s.out), c.sendFrame, int(s.sendWindow), int(c.sendWindow))
		if n <= 0 || s.writeBy.expired() || len(*scratch)+n > maxSendFrame {
			return f, false
		}
		f.kind = http2.FrameData
		scratch.stage(s.id, s.out[:n])
		f.payload = *scratch
		if s.mode == Duplex && !s.responded && s.stagedAt.IsZero() {
			c.watchHeaders(s)
		}
		s.out = s.out[n:]
		s.sendWindow -= int64(n)
		c.sendWindow -= int64(n)
		if len(s.out) == 0 {
			s.out = nil
			s.changed.Broadcast()
		}
	} else if s.wantEOF && !s.sentEOF {
		s.sentEOF = true
		f.kind = http2.FrameData
		f.end = true
	} else {
		c.dequeue(s)
		return f, false
	}
	if len(s.out) == 0 && (!s.wantEOF || s.sentEOF) && (s.credit == 0 || s.receivedEOF) {
		c.dequeue(s)
	}
	return f, true
}

// Opening HEADERS remain in increasing stream-ID order. Count consecutive
// openings so a burst of new connections cannot starve existing DATA or
// stream WINDOW_UPDATE frames. Never wait if all existing writers are blocked.
func (c *socket) takeHeader() (outgoing, bool) {
	for c.err == nil && c.pending != nil && c.active < c.maxStreams {
		s := c.pending
		if s.listBytes > c.maxHeaders {
			c.end(s, errors.New("XHTTP/2 peer header limit"), false)
			continue
		}
		c.dequeue(s)
		c.lastID = s.id
		c.active++
		block := s.headers
		s.headers = nil
		c.queuedHeaders -= cap(block)
		s.sentEOF = s.mode == Download
		if len(s.out) > 0 || s.wantEOF {
			c.enqueue(s)
		}
		c.headerBurst = min(c.headerBurst+1, maxHeaderBurst)
		return outgoing{control: control{kind: http2.FrameHeaders, id: s.id}, payload: block, end: s.sentEOF}, true
	}
	return outgoing{}, false
}

func (c *socket) next(scratch *dataBuffer) (outgoing, bool) {
	*scratch = (*scratch)[:0]
	c.mu.Lock()
	defer c.mu.Unlock()
	for c.err == nil {
		if len(c.controls) > 0 {
			v := c.controls[0]
			c.controls = c.controls[1:]
			return outgoing{control: v}, true
		}
		if len(c.streams) == 0 && c.draining {
			return outgoing{}, false
		}
		if c.credit > 0 && (c.credit >= frameBytes || c.receiveWindow <= frameBytes) {
			credit := c.credit
			c.credit = 0
			c.receiveWindow += credit
			return outgoing{control: control{kind: http2.FrameWindowUpdate}, increment: uint32(credit)}, true
		}
		if c.headerBurst < maxHeaderBurst || c.ready == nil {
			if frame, ok := c.takeHeader(); ok {
				return frame, true
			}
		}
		if c.ready != nil {
			last := c.ready.prev
			for c.ready != nil {
				s := c.ready
				c.ready = s.next
				if f, ok := c.take(s, scratch); ok {
					c.headerBurst = 0
					// Combine up to four already runnable streams in one TLS
					// write. Never wait for more data or overtake a control.
					if f.kind == http2.FrameData && !f.end {
						for count := 1; count < 4 && s != last && c.ready != nil; count++ {
							s = c.ready
							if len(s.out) == 0 || s.credit > 0 || c.sendWindow <= 0 {
								break
							}
							if _, ok := c.take(s, scratch); !ok {
								break
							}
							if c.ready == s {
								c.ready = s.next
							}
						}
						f.payload = *scratch
					}
					return f, true
				}
				if s == last {
					break
				}
			}
			if c.err != nil || len(c.controls) > 0 || len(c.streams) == 0 && c.draining {
				continue
			}
		}
		// If existing writers have no send credit, continue opening
		// streams rather than waiting on an unrelated WINDOW_UPDATE.
		if frame, ok := c.takeHeader(); ok {
			return frame, true
		}
		if c.err != nil || len(c.controls) > 0 || len(c.streams) == 0 && c.draining {
			continue
		}
		c.work.Wait()
	}
	return outgoing{}, false
}

// One writer owns the HTTP/2 preface, frame encoder and write deadline.
// A physical write timeout cannot leave other streams parked indefinitely.
func (c *socket) send() {
	err := c.writeLoop()
	if err == nil {
		err = net.ErrClosed
	}
	c.stop(err)
}

func (c *socket) writeLoop() error {
	w := http2.NewFramer(c.wire, nil)
	if err := c.wire.SetWriteDeadline(time.Now().Add(prefaceTimeout)); err != nil {
		return err
	}
	if _, err := io.WriteString(c.wire, http2.ClientPreface); err != nil {
		return err
	}
	if err := w.WriteSettings(
		http2.Setting{ID: http2.SettingEnablePush, Val: 0},
		http2.Setting{ID: http2.SettingInitialWindowSize, Val: uint32(c.streamLimit)},
		http2.Setting{ID: http2.SettingMaxFrameSize, Val: frameBytes},
		http2.Setting{ID: http2.SettingMaxHeaderListSize, Val: headerLimit},
	); err != nil {
		return err
	}
	if err := w.WriteWindowUpdate(0, uint32(c.receiveLimit-initialWindow)); err != nil {
		return err
	}
	var scratch dataBuffer
	for {
		frame, ok := c.next(&scratch)
		if !ok {
			return nil
		}
		if err := c.wire.SetWriteDeadline(time.Now().Add(writeTimeout)); err != nil {
			return err
		}
		if err := frame.write(w, c.wire); err != nil {
			return err
		}
	}
}

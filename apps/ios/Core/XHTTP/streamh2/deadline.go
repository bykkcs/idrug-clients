package streamh2

import "time"

// A stream's deadline must never be set on the shared TLS socket. No
// deadline state or timer is allocated until requested by the caller.
type deadline struct {
	at    time.Time
	timer *time.Timer
}

func (d *deadline) stop() {
	if d != nil && d.timer != nil {
		d.timer.Stop()
	}
}
func (d *deadline) expired() bool                    { return d != nil && !time.Now().Before(d.at) }
func (s *Stream) SetReadDeadline(t time.Time) error  { return s.setDeadline(&s.readBy, t) }
func (s *Stream) SetWriteDeadline(t time.Time) error { return s.setDeadline(&s.writeBy, t) }

func (s *Stream) setDeadline(slot **deadline, t time.Time) error {
	c := s.c
	c.mu.Lock()
	defer c.mu.Unlock()
	if s.err != nil {
		return s.err
	}
	(*slot).stop()
	*slot = nil
	if !t.IsZero() {
		d := &deadline{at: t}
		*slot = d
		if left := time.Until(t); left > 0 {
			d.timer = time.AfterFunc(left, func() {
				c.mu.Lock()
				if *slot == d {
					s.changed.Broadcast()
				}
				c.mu.Unlock()
			})
		}
	}
	s.changed.Broadcast()
	if slot == &s.writeBy && len(s.out) > 0 {
		c.work.Signal()
	}
	return nil
}

package idrugpath

import (
	"context"
	"time"
)

// RunHealthChecks owns one non-wakeup timer only while a physical path exists.
// Capture changed BEFORE executing check: a loss/resume during a slow check
// must trigger a new observation, not disappear until the next interval.
func (g *Gate) RunHealthChecks(ctx context.Context, interval time.Duration, eligible func() bool, check func()) {
	force := true
	for ctx.Err() == nil {
		_, changed, available := g.Snapshot()
		if !available {
			select {
			case <-changed:
				force = true
				continue
			case <-ctx.Done():
				return
			}
		}
		if force || eligible() {
			check()
		}
		force = false
		if ctx.Err() != nil {
			return
		}
		timer := time.NewTimer(interval)
		select {
		case <-changed:
			force = true
		case <-timer.C:
		case <-ctx.Done():
			timer.Stop()
			return
		}
		timer.Stop()
	}
}

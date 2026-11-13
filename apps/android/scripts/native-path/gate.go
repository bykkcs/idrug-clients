// Package idrugpath separates transport health from physical-network availability.
package idrugpath

import (
 "context"
 "sync"
)

type Gate struct {
 mu sync.Mutex
 available bool
 ctx context.Context
 cancel context.CancelFunc
 changed chan struct{}
}
func New() *Gate {
 ctx, cancel := context.WithCancel(context.Background())
 return &Gate{available:true, ctx:ctx, cancel:cancel, changed:make(chan struct{})}
}
var Physical = New()
func (g *Gate) Set(available bool) {
 g.mu.Lock(); defer g.mu.Unlock()
 if available == g.available { return }
 g.cancel()
 g.ctx, g.cancel = context.WithCancel(context.Background())
 g.available = available
 if !available { g.cancel() }
 close(g.changed); g.changed = make(chan struct{})
}
func (g *Gate) Snapshot() (context.Context, <-chan struct{}, bool) {
 g.mu.Lock(); defer g.mu.Unlock()
 return g.ctx, g.changed, g.available
}
// Commit linearizes an observation against network loss. Old generations cannot
// overwrite the last known server health, even after a rapid offline/online pair.
func (g *Gate) Commit(epoch context.Context, update func()) bool {
 g.mu.Lock(); defer g.mu.Unlock()
 if !g.available || epoch != g.ctx || epoch.Err() != nil { return false }
 update()
 return true
}

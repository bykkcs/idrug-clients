package main

import (
	"sync"
	"time"
)

// Deliberately separate from process output and request logs. Entries contain
// only fixed UI messages. No raw errors, addresses, identifiers or plan data.
type routerEvent struct {
	Time    int64  `json:"time"`
	Level   string `json:"level"`
	Message string `json:"message"`
}
type routerEvents struct {
	mu          sync.Mutex
	ring        [64]routerEvent
	next, count int
	mode        string
}

func (e *routerEvents) push(level, message string) {
	e.ring[e.next] = routerEvent{time.Now().UnixMilli(), level, message}
	e.next = (e.next + 1) % len(e.ring)
	e.count = min(e.count+1, len(e.ring))
}
func (e *routerEvents) record(level, message string) {
	if e == nil {
		return
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	e.push(level, message)
}
func (e *routerEvents) latest() []routerEvent {
	if e == nil {
		return nil
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	out := make([]routerEvent, e.count)
	for i := range out {
		out[i] = e.ring[(e.next-1-i+len(e.ring))%len(e.ring)]
	}
	return out
}

// Called with pilot.mu held, after the complete operation (including rollback).
// A repeated health check or reconnect attempt is not a new event.
func (p *pilot) observeLocked() {
	e := p.events
	if e == nil {
		return
	}
	mode := ""
	switch {
	case p.run == nil && p.problem != "":
		mode = "failed"
	case p.run == nil:
	case p.run.missed > 0:
		mode = "checking"
	case p.run.house != nil:
		mode = "home"
	default:
		mode = "phone"
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	old := e.mode
	if mode == old {
		return
	}
	e.mode = mode
	switch mode {
	case "checking":
		e.push("warn", "VPN не ответил. Проверяем подключение повторно.")
	case "failed":
		e.push("warn", "VPN недоступен. Трафик не защищён.")
	case "":
		e.push("info", "Smart отключён.")
	case "home":
		if old == "failed" || old == "checking" {
			e.push("info", "Подключение VPN для дома восстановлено.")
		} else {
			e.push("info", "Smart включён для всего дома.")
		}
	case "phone":
		e.push("info", "Smart включён для одного телефона.")
	}
}

// Package mobileevents tracks waits at request boundaries, never per packet.
// The fixed stage IDs prevent sending addresses, paths or query strings.
package mobileevents

import (
	"sync/atomic"
	"time"
)

type Stage uint8

const (
	DNS Stage = iota
	Connect
	Headers
	Post
	PostBody
	stages
)

var waiting [stages]atomic.Int64

// Record is set once by the mobile bridge during process initialization.
var Record func(Stage, int64, int)

type H2Event uint8

const (
	Buffer H2Event = iota
	Response
	Rotate
)

// Socket numbers are process-local counters, unrelated to destinations.
var H2 func(event H2Event, socket uint64, pending, unread, scratch int, elapsedMs int64)

func (s Stage) Waiting() int64 { return waiting[s].Load() }

func (s Stage) Start() time.Time {
	waiting[s].Add(1)
	return time.Now()
}

// Codes are DNS RCODE, HTTP status, -1 (transport failure) or -2 (cancel).
func (s Stage) End(start time.Time, code int) {
	waiting[s].Add(-1)
	elapsed := time.Since(start).Milliseconds()
	if Record != nil && (elapsed >= 500 || code == -1 || code >= 400 || s == DNS && code == 2) {
		Record(s, elapsed, code)
	}
}

package splithttp

import (
	"net"
	"testing"
	"testing/synctest"
	"time"

	"github.com/xtls/xray-core/common/idrugpath"
	"github.com/xtls/xray-core/common/mobileevents"
)

func testSocket(t *testing.T, client *DefaultDialerClient) mobileH2Conn {
	t.Helper()
	local, peer := net.Pipe()
	t.Cleanup(func() { local.Close(); peer.Close() })
	return client.mobileConn(local)
}

func testStream(c mobileH2Conn) *mobileH2Body {
	b := &mobileH2Body{group: c.socket.group}
	b.attach(c)
	b.started()
	return b
}

func TestMobileH2OfflineAndJournal(t *testing.T) {
	// This is an isolated in-process Go gate. No interface or VPN is used.
	prev := mobileevents.H2
	defer func() { mobileevents.H2 = prev }()
	c := testSocket(t, new(DefaultDialerClient))
	var rotations, replies int
	mobileevents.H2 = func(event mobileevents.H2Event, id uint64, pending, unread, size int, elapsed int64) {
		if id != c.socket.id || size != 2048 {
			t.Fatalf("invalid socket or scratch size: %d %d", id, size)
		}
		switch event {
		case mobileevents.Rotate:
			rotations++
			if pending != 3 || unread != 1 || elapsed < 4000 {
				t.Fatalf("inaccurate rotation details: %d %d %d", pending, unread, elapsed)
			}
		case mobileevents.Response:
			replies++
		}
	}
	var bodies [3]*mobileH2Body
	for i := range bodies {
		b := testStream(c)
		b.start = b.start.Add(-4 * time.Second)
		if i < 2 {
			b.read(2048)
		}
		bodies[i] = b
	}
	_, _, initial := idrugpath.Physical.Snapshot()
	defer idrugpath.Physical.Set(initial)
	idrugpath.Physical.Set(false)
	if !c.HTTP2CanReuse() || rotations != 0 {
		t.Fatal("rotated without a physical path")
	}
	idrugpath.Physical.Set(true)
	if c.HTTP2CanReuse() || c.HTTP2CanReuse() {
		t.Fatal("stalled socket reused")
	}
	for i, b := range bodies {
		b.finished(i != 1)
	}
	if rotations != 1 || replies != 2 {
		t.Fatalf("rotation events=%d responses=%d", rotations, replies)
	}
}

func TestMobileH2ProgressGuards(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		client := new(DefaultDialerClient)
		c, other := testSocket(t, client), testSocket(t, client)
		early := &mobileH2Body{group: &client.mobileSockets}
		early.attach(c)
		early.finished(true)
		early.started()
		early.read(1024)
		a, b, x := testStream(c), testStream(c), testStream(other)
		time.Sleep(4 * time.Second)
		if !c.HTTP2CanReuse() || !other.HTTP2CanReuse() {
			t.Fatal("combined separate sockets or counted early response")
		}
		x.attach(c)
		if !c.HTTP2CanReuse() || other.socket.pending != 0 {
			t.Fatal("did not move a fresh reservation")
		}
		d, e := testStream(c), testStream(c)
		time.Sleep(4 * time.Second)
		x.finished(false)
		d.finished(true)
		if !c.HTTP2CanReuse() {
			t.Fatal("ignored a fresh response")
		}
		time.Sleep(4 * time.Second)
		testStream(other).finished(true)
		if c.HTTP2CanReuse() || !other.HTTP2CanReuse() {
			t.Fatal("healthy socket masked a stalled one")
		}
		a.finished(false)
		e.finished(true)
		b.finished(true)
		s := c.socket
		if s.pending != 0 || s.unread != 0 || s.head != nil || s.tail != nil {
			t.Fatal("completed readers retained")
		}
	})
}

func TestMobileH2RotationBudget(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		for _, slowDrain := range []bool{false, true} {
			client := new(DefaultDialerClient)
			first, next := testSocket(t, client), testSocket(t, client)
			for range 3 {
				testStream(first)
				testStream(next)
			}
			time.Sleep(4 * time.Second)
			if first.HTTP2CanReuse() {
				t.Fatal("no recovery")
			}
			if slowDrain {
				time.Sleep(time.Minute)
			} else {
				first.Close()
			}
			if !next.HTTP2CanReuse() {
				t.Fatal("lost cooldown or allowed an additional draining socket")
			}
			first.Close()
			time.Sleep(time.Minute)
			if next.HTTP2CanReuse() {
				t.Fatal("recovery permanently suppressed")
			}
		}
	})
}

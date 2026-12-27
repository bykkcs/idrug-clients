package streamh2

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"testing"
	"testing/synctest"
	"time"

	"github.com/xtls/xray-core/common/idrugpath"
	"github.com/xtls/xray-core/common/mobileevents"
	"golang.org/x/net/http2"
)

// This peer consumes DATA but leaves the time of the first response up to
// the test. No network interface or real timeout participates.
func (d *downloadFixture) duplex(t *testing.T) *Stream {
	t.Helper()
	req, err := http.NewRequestWithContext(t.Context(), http.MethodPost, "https://peer.invalid/data", nil)
	if err != nil {
		t.Fatal(err)
	}
	s, err := d.pool.Open(t.Context(), req, Duplex, d.transport(t))
	if err != nil {
		t.Fatal(err)
	}
	synctest.Wait()
	return s
}

func sendFirst(t *testing.T, s *Stream) {
	t.Helper()
	if n, err := s.Write([]byte{1}); n != 1 || err != nil {
		t.Fatalf("first write: %d %v", n, err)
	}
	synctest.Wait()
}

func ackProbe(t *testing.T, peer *downloadPeer) {
	t.Helper()
	synctest.Wait()
	if len(peer.probes) == 0 {
		t.Fatal("missing probe")
	}
	if err := peer.w.WritePing(true, peer.probes[len(peer.probes)-1]); err != nil {
		t.Fatal(err)
	}
	synctest.Wait()
}

func TestMobileH2SmallStallUsesFreshSocket(t *testing.T) {
	for _, n := range []int{1, 2} {
		t.Run(fmt.Sprint(n), func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				var d downloadFixture
				defer d.pool.Close()
				var slow []*Stream
				for range n {
					s := d.duplex(t)
					sendFirst(t, s)
					slow = append(slow, s)
				}
				time.Sleep(probeDelay)
				ackProbe(t, d.peers[0])
				time.Sleep(responsiveDelay - probeDelay + time.Millisecond)
				synctest.Wait()
				if len(d.peers) != 1 {
					t.Fatal("unexpected speculative dial")
				}
				fresh := d.duplex(t)
				sendFirst(t, fresh)
				if len(d.peers) != 2 {
					t.Fatalf("new request shares stalled socket with %d pending", n)
				}
				d.peers[1].headers(t, fresh, "200")
				d.peers[1].finish(t, fresh, 1024)
				time.Sleep(2199 * time.Millisecond)
				for _, s := range slow {
					d.peers[0].headers(t, s, "200")
					d.peers[0].finish(t, s, 1024)
				}
			})
		})
	}
}

func TestMobileH2MissingHeadersExpireWithoutNewOpen(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var d downloadFixture
		defer d.pool.Close()
		baseline := mobileevents.Headers.Waiting()
		active := d.duplex(t)
		peer := d.peers[0]
		sendFirst(t, active)
		peer.headers(t, active, "200")
		stalled := d.duplex(t)
		sendFirst(t, stalled)
		done := make(chan error, 1)
		go func() { _, err := stalled.Read(make([]byte, 1)); done <- err }()
		time.Sleep(probeDelay)
		ackProbe(t, peer)
		time.Sleep(6*time.Second - probeDelay)
		peer.headers(t, stalled, "103")
		time.Sleep(5 * time.Second)
		synctest.Wait()
		select {
		case err := <-done:
			if !errors.Is(err, os.ErrDeadlineExceeded) {
				t.Fatalf("read: %v", err)
			}
		default:
			t.Fatal("still waiting for headers with no new opens")
		}
		if peer.resets[stalled.id] != 1 || mobileevents.Headers.Waiting() != baseline {
			t.Fatal("missing CANCEL or leaked wait")
		}
		peer.finish(t, active, 1024)
	})
}

// A probe belongs to the writes that were already outstanding. A later write
// may overlap the first one without ever observing an empty socket.
func TestMobileH2OverlappingProbes(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var d downloadFixture
		defer d.pool.Close()
		a := d.duplex(t)
		peer := d.peers[0]
		sendFirst(t, a)
		time.Sleep(probeDelay)
		synctest.Wait()
		if len(peer.probes) != 1 {
			t.Fatal("missing initial probe")
		}
		b := d.duplex(t)
		sendFirst(t, b)
		peer.headers(t, a, "200")
		time.Sleep(probeDelay)
		synctest.Wait()
		if len(peer.probes) != 2 || peer.probes[0] == peer.probes[1] {
			t.Fatalf("expected independent probes, got %v", peer.probes)
		}
		ack := func(data [8]byte) {
			if err := peer.w.WritePing(true, data); err != nil {
				t.Fatal(err)
			}
			synctest.Wait()
		}
		ack(peer.probes[0])
		if b.c.watch.acked {
			t.Fatal("accepted late ACK for earlier request")
		}
		ack(peer.probes[1])
		if !b.c.watch.acked {
			t.Fatal("ignored current ACK")
		}
		time.Sleep(time.Second + time.Millisecond)
		// Matching ACK gives a little time, but no extension to the final deadline.
		sibling := d.duplex(t)
		if len(d.peers) != 1 {
			t.Fatal("rotated despite the recent ACK")
		}
		sibling.Close()
		time.Sleep(2 * time.Second)
		fresh := d.duplex(t)
		if len(d.peers) != 2 {
			t.Fatal("ACK masked missing response indefinitely")
		}
		fresh.Close()
		time.Sleep(5 * time.Second)
		synctest.Wait()
		if !errors.Is(b.err, os.ErrDeadlineExceeded) || peer.resets[b.id] != 1 || len(peer.probes) != 2 {
			t.Fatal("probe or stream expiration incorrect")
		}
		peer.finish(t, a, 16)
	})
}

func TestMobileH2ExpireOnlyOldest(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var d downloadFixture
		defer d.pool.Close()
		a := d.duplex(t)
		sendFirst(t, a)
		time.Sleep(1500 * time.Millisecond)
		b := d.duplex(t)
		sendFirst(t, b)
		peer := d.peers[0]
		time.Sleep(probeDelay - 1500*time.Millisecond)
		ackProbe(t, peer)
		time.Sleep(headerTimeout - probeDelay + 100*time.Millisecond)
		synctest.Wait()
		if len(peer.probes) != 1 || peer.resets[a.id] != 1 || peer.resets[b.id] != 0 || b.c.watch.waiting != 1 {
			t.Fatalf("expiration affected younger request: probes=%d resets=%v", len(peer.probes), peer.resets)
		}
		peer.headers(t, b, "200")
		peer.finish(t, b, 3)
		time.Sleep(headerTimeout)
		synctest.Wait()
		if b.c.watch.waiting != 0 || b.c.watch.expired || len(peer.probes) != 1 {
			t.Fatal("late timeout after recovery")
		}
	})
}

func TestMobileH2TimeoutRetiresEmptySocket(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var d downloadFixture
		defer d.pool.Close()
		s := d.duplex(t)
		sendFirst(t, s)
		peer := d.peers[0]
		time.Sleep(probeDelay + probeTimeout - time.Millisecond)
		synctest.Wait()
		if s.err != nil || peer.closed {
			t.Fatal("probe expired prematurely")
		}
		time.Sleep(time.Millisecond)
		synctest.Wait()
		if !peer.closed || peer.resets[s.id] != 1 {
			t.Fatal("unresponsive socket not drained")
		}
		fresh := d.duplex(t)
		if len(d.peers) != 2 || len(d.pool.sockets) != 1 {
			t.Fatal("expired socket consumed a pool slot")
		}
		fresh.Close()
	})
}

func TestMobileH2NoExpiryWithoutData(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var d downloadFixture
		defer d.pool.Close()
		idle := d.duplex(t)
		peer := d.peers[0]
		if err := peer.w.WriteSettings(http2.Setting{ID: http2.SettingInitialWindowSize, Val: 0}); err != nil {
			t.Fatal(err)
		}
		synctest.Wait()
		for range 3 {
			s := d.duplex(t)
			if err := s.SetWriteDeadline(time.Now().Add(10 * time.Millisecond)); err != nil {
				t.Fatal(err)
			}
			if n, err := s.Write([]byte{1}); n != 0 || !errors.Is(err, os.ErrDeadlineExceeded) {
				t.Fatalf("zero-window write: %d %v", n, err)
			}
		}
		time.Sleep(2 * headerTimeout)
		fresh := d.duplex(t)
		if len(d.peers) != 1 || len(peer.probes) != 0 || len(peer.resets) != 0 || idle.c.watch.waiting != 0 {
			t.Fatal("expired or rotated before first DATA")
		}
		fresh.Close()
	})
}

// A peer can read our preface and DATA but never return its own SETTINGS.
// All callers waiting for that preface should be released with the first
// failed stream rather than waiting for the longer physical read timeout.
func TestMobileH2MissingSettingsWithData(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var pool Pool
		defer pool.Close()
		wire, peer := net.Pipe()
		defer peer.Close()
		go io.Copy(io.Discard, peer)
		tr := &http.Transport{DialTLSContext: func(context.Context, string, string) (net.Conn, error) { return wire, nil }}
		req, _ := http.NewRequestWithContext(t.Context(), http.MethodPost, "https://peer.invalid/data", nil)
		a, err := pool.Open(t.Context(), req, Duplex, tr)
		if err != nil {
			t.Fatal(err)
		}
		sendFirst(t, a)
		pending := make(chan error, 1)
		go func() { _, err := pool.Open(t.Context(), req, Duplex, tr); pending <- err }()
		synctest.Wait()
		time.Sleep(headerTimeout)
		synctest.Wait()
		if !errors.Is(a.err, os.ErrDeadlineExceeded) {
			t.Fatalf("first: %v", a.err)
		}
		select {
		case err := <-pending:
			if err == nil {
				t.Fatal("missing SETTINGS accepted")
			}
		default:
			t.Fatal("waiting for SETTINGS after first stream expired")
		}
	})
}

func TestMobileH2SuccessfulAndCancelledWatchesGoIdle(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var d downloadFixture
		defer d.pool.Close()
		baseline := mobileevents.Headers.Waiting()
		for i := range 32 {
			s := d.duplex(t)
			sendFirst(t, s)
			if i%2 == 0 {
				d.peers[0].headers(t, s, "200")
			}
			s.Close()
		}
		time.Sleep(2 * headerTimeout)
		synctest.Wait()
		if len(d.peers) != 1 || len(d.peers[0].probes) > 0 || mobileevents.Headers.Waiting() != baseline {
			t.Fatal("cancellation or success left a probe running")
		}
	})
}

// The wire becomes quiet while a batch of requests is waiting. The fresh
// connection must be available even inside the speculative rotation cooldown.
func TestMobileH2SilentPeerReleasesBatch(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var d downloadFixture
		defer d.pool.Close()
		active := d.duplex(t)
		peer := d.peers[0]
		sendFirst(t, active)
		peer.headers(t, active, "200")
		var stalled [9]*Stream
		for i := range stalled {
			stalled[i] = d.duplex(t)
			sendFirst(t, stalled[i])
		}
		d.pool.lastRotation = time.Now()
		time.Sleep(probeDelay)
		synctest.Wait()
		if len(peer.probes) != 1 {
			t.Fatal("missing probe for batch")
		}
		// A later write doesn't inherit that probe's deadline.
		young := d.duplex(t)
		sendFirst(t, young)
		time.Sleep(probeTimeout)
		synctest.Wait()
		for _, s := range stalled {
			if !errors.Is(s.err, os.ErrDeadlineExceeded) || peer.resets[s.id] != 1 {
				t.Fatal("silent peer did not release a pending stream")
			}
		}
		if active.err != nil || young.err != nil || peer.resets[active.id] != 0 || peer.resets[young.id] != 0 {
			t.Fatal("probe affected an established or younger stream")
		}
		fresh := d.duplex(t)
		if len(d.peers) != 2 || fresh.c == active.c {
			t.Fatal("rotation cooldown kept using a silent peer")
		}
		sendFirst(t, fresh)
		d.peers[1].headers(t, fresh, "200")
		d.peers[1].finish(t, fresh, 16)
		peer.headers(t, young, "200")
		peer.finish(t, young, 16)
		peer.finish(t, active, 16)
	})
}

func TestMobileH2ProbeRetainsResponsiveOrChangedPath(t *testing.T) {
	for _, pathChanged := range []bool{false, true} {
		t.Run(fmt.Sprint(pathChanged), func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				var d downloadFixture
				defer d.pool.Close()
				active := d.duplex(t)
				peer := d.peers[0]
				sendFirst(t, active)
				peer.headers(t, active, "200")
				stalled := d.duplex(t)
				sendFirst(t, stalled)
				time.Sleep(probeDelay + time.Millisecond)
				synctest.Wait()
				if len(peer.probes) != 1 {
					t.Fatal("missing probe")
				}
				if pathChanged {
					idrugpath.Physical.Set(false)
					idrugpath.Physical.Set(true)
				} else {
					// Application data also proves the connection can receive.
					peer.data(t, active, []byte{1}, false)
					var one [1]byte
					if n, err := active.Read(one[:]); n != 1 || err != nil || one[0] != 1 {
						t.Fatalf("active sibling read: %d %v", n, err)
					}
				}
				time.Sleep(probeTimeout)
				synctest.Wait()
				if stalled.err != nil || stalled.c.draining {
					t.Fatal("fast expiry despite path change or peer progress")
				}
				peer.headers(t, stalled, "200")
				peer.finish(t, stalled, 16)
				peer.finish(t, active, 16)
			})
		})
	}
}

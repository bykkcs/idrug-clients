package streamh2

import (
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"

	"golang.org/x/net/http2"
)

func TestMobileH2DialGroup(t *testing.T) {
	for _, scenario := range []string{"handshake_timeout", "handshake_error", "pool_close", "leader_cancel"} {
		t.Run(scenario, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				var pool Pool
				defer pool.Close()
				ctx, cancel := context.WithCancel(t.Context())
				defer cancel()
				firstErr := errors.New("handshake failed")
				reject := make(chan struct{})
				finished := make(chan struct{})
				var attempts atomic.Int32
				tr := &http.Transport{DialTLSContext: func(dialCtx context.Context, _, _ string) (net.Conn, error) {
					if attempts.Add(1) == 1 {
						defer close(finished)
						select {
						case <-dialCtx.Done():
							return nil, dialCtx.Err()
						case <-reject:
							return nil, firstErr
						}
					}
					// A subsequent dial succeeds. All requests must share it.
					local, peer := net.Pipe()
					handler := http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
						w.Write([]byte("ok"))
					})
					go new(http2.Server).ServeConn(peer, &http2.ServeConnOpts{Handler: handler})
					return local, nil
				}}

				open := func(callCtx context.Context) <-chan error {
					req, err := http.NewRequestWithContext(callCtx, http.MethodGet, "https://peer.invalid/data", nil)
					if err != nil {
						t.Fatal(err)
					}
					done := make(chan error, 1)
					go func() {
						stream, err := pool.Open(callCtx, req, Download, tr)
						if err == nil {
							var body []byte
							body, err = io.ReadAll(stream)
							stream.Close()
							if err == nil && string(body) != "ok" {
								err = io.ErrUnexpectedEOF
							}
						}
						done <- err
					}()
					return done
				}
				expect := func(done <-chan error, want error) {
					t.Helper()
					select {
					case got := <-done:
						if !errors.Is(got, want) {
							t.Fatalf("got %v, want %v", got, want)
						}
					default:
						t.Fatalf("request still blocked, want %v", want)
					}
				}

				leaderCtx, stopLeader := context.WithCancel(ctx)
				defer stopLeader()
				leader := open(leaderCtx)
				synctest.Wait() // establish which request owns the handshake
				var followers [8]<-chan error
				for i := range followers {
					followers[i] = open(ctx)
				}
				waitCtx, stopWait := context.WithCancel(ctx)
				waiter := open(waitCtx)
				synctest.Wait()
				stopWait()
				synctest.Wait()
				expect(waiter, context.Canceled)
				select {
				case <-finished:
					t.Fatal("cancelling a waiter ended the shared handshake")
				default:
				}
				if attempts.Load() != 1 || len(leader) != 0 {
					t.Fatal("cancelling a waiter disturbed the group's dial")
				}

				var leaderErr, followerErr error
				switch scenario {
				case "handshake_timeout":
					// This is virtual time. All nine calls must finish on
					// one deadline, with no serialized retries by waiters.
					time.Sleep(20*time.Second - time.Millisecond)
					synctest.Wait()
					if len(leader) != 0 || attempts.Load() != 1 {
						t.Fatal("dial ended or retried before its deadline")
					}
					time.Sleep(time.Millisecond)
					leaderErr, followerErr = context.DeadlineExceeded, context.DeadlineExceeded
				case "handshake_error":
					close(reject)
					leaderErr, followerErr = firstErr, firstErr
				case "pool_close":
					pool.Close()
					leaderErr, followerErr = net.ErrClosed, net.ErrClosed
				case "leader_cancel":
					stopLeader()
					leaderErr = context.Canceled
				}
				synctest.Wait()
				select {
				case <-finished:
				default:
					t.Fatal("abandoned handshake is still running")
				}
				expect(leader, leaderErr)
				for _, done := range followers {
					expect(done, followerErr)
				}
				if scenario != "leader_cancel" && attempts.Load() != 1 {
					t.Fatalf("shared error triggered %d dials", attempts.Load())
				}

				// A new caller can recover from a shared failure. A closed
				// pool must reject it without touching the dialer.
				next := open(ctx)
				synctest.Wait()
				if scenario == "pool_close" {
					expect(next, net.ErrClosed)
					if attempts.Load() != 1 {
						t.Fatal("closed pool dialed again")
					}
				} else {
					expect(next, nil)
					if attempts.Load() != 2 {
						t.Fatalf("expected one replacement dial, total=%d", attempts.Load())
					}
				}
			})
		})
	}
}

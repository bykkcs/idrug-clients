package signal

import (
	"context"
	"runtime"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func TestIDrugTimerConcurrentDeadlineReplacement(t *testing.T) {
	for round := 0; round < 100; round++ {
		done := make(chan struct{})
		go func() {
			timer := CancelAfterInactivity(context.Background(), func() {}, time.Microsecond)
			var wg sync.WaitGroup
			for k := 0; k < 4; k++ {
				wg.Add(1)
				go func() {
					defer wg.Done()
					for j := 0; j < 100; j++ {
						timer.Update()
						timer.SetTimeout(time.Microsecond)
						runtime.Gosched()
					}
				}()
			}
			wg.Wait()
			timer.SetTimeout(0)
			close(done)
		}()
		select {
		case <-done:
		case <-time.After(time.Second):
			b := make([]byte, 1<<20)
			n := runtime.Stack(b, true)
			t.Fatalf("deadline replacement deadlocked round %d\n%s", round, b[:n])
		}
	}
}

func TestIDrugRetiredTimerCannotConsumeNewActivity(t *testing.T) {
	calls := 0
	timer := CancelAfterInactivity(context.Background(), func() { calls++ }, time.Hour)
	old := timer.checkTask
	timer.SetTimeout(2 * time.Hour)
	timer.Update()
	if old.Execute() == nil {
		t.Fatal("retired check accepted")
	}
	if calls != 0 || len(timer.updated) != 1 {
		t.Fatal("retired check consumed new activity")
	}
	timer.SetTimeout(0)
	if calls != 1 {
		t.Fatalf("callbacks=%d", calls)
	}
	if timer.checkTask != nil {
		t.Fatal("closed timer retained check")
	}
	timer.SetTimeout(time.Microsecond)
	if timer.checkTask != nil {
		t.Fatal("closed timer resurrected")
	}
}

func TestIDrugTimerCallbackMayCloseItself(t *testing.T) {
	done := make(chan struct{})
	var timer *ActivityTimer
	timer = CancelAfterInactivity(context.Background(), func() { timer.SetTimeout(0); close(done) }, time.Hour)
	go timer.SetTimeout(0)
	select {
	case <-done:
	case <-time.After(time.Second):
		t.Fatal("reentrant callback deadlocked")
	}
}

// A zero timeout is a supported immediate cancellation, not an asynchronous
// callback racing publication of a timer pointer.
func TestIDrugImmediateExpiryIsSingleAndCannotRestart(t *testing.T) {
	for n := 0; n < 100000; n++ {
		var calls atomic.Int32
		timer := CancelAfterInactivity(context.Background(), func() { calls.Add(1) }, 0)
		timer.SetTimeout(0)
		timer.SetTimeout(time.Hour)
		if calls.Load() != 1 {
			t.Fatalf("callbacks=%d", calls.Load())
		}
	}
}

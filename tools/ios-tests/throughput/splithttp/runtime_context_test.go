package splithttp

import (
	"bytes"
	"context"
	"errors"
	"net/http/httptrace"
	"runtime/pprof"
	"testing"
	"testing/synctest"
	"time"
)

func TestMobileRuntimeRequestContext(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		type sessionKey struct{}
		trace := &httptrace.ClientTrace{}
		source := httptrace.WithClientTrace(context.WithValue(context.Background(), sessionKey{}, "session"), trace)
		caller, cancelCaller := context.WithTimeout(source, time.Second)
		defer cancelCaller()
		expires := time.Now().Add(time.Minute)
		cause := errors.New("owner expired")
		owner, cancelOwner := context.WithDeadlineCause(context.Background(), expires, cause)
		defer cancelOwner()
		client := &DefaultDialerClient{lifetime: owner}
		request := client.requestContext(caller)
		child, cancelChild := context.WithCancel(request)
		defer cancelChild()

		time.Sleep(2 * time.Second)
		synctest.Wait()
		if caller.Err() != context.DeadlineExceeded || request.Done() != owner.Done() {
			t.Fatal("request did not detach from its caller")
		}
		for _, ctx := range []context.Context{request, child} {
			if ctx.Value(sessionKey{}) != "session" || httptrace.ContextClientTrace(ctx) != trace {
				t.Fatal("request lost its session or HTTP trace")
			}
			if deadline, ok := ctx.Deadline(); !ok || !deadline.Equal(expires) {
				t.Fatal("request did not inherit the transport deadline")
			}
			if ctx.Err() != nil || context.Cause(ctx) != nil {
				t.Fatal("caller cancellation propagated to an owned stream")
			}
			select {
			case <-ctx.Done():
				t.Fatal("stream ended before its owner")
			default:
			}
		}
		time.Sleep(time.Until(expires))
		synctest.Wait()
		for _, ctx := range []context.Context{request, child} {
			select {
			case <-ctx.Done():
			default:
				t.Fatal("stream did not end with its owner")
			}
			if ctx.Err() != context.DeadlineExceeded || context.Cause(ctx) != cause {
				t.Fatalf("lost owner cancellation: %v, %v", ctx.Err(), context.Cause(ctx))
			}
		}
	})
}

func TestMobileRuntimeRequestWatchers(t *testing.T) {
	owner := newRuntimeLifetime()
	defer owner.Close()
	client := &DefaultDialerClient{lifetime: owner}
	caller, cancelCaller := context.WithCancel(context.Background())
	cancelCaller()

	// Go inherits pprof labels in new goroutines. Run the enumeration after
	// Do restores the caller's labels, so unrelated workers don't affect it.
	const label = "mobile-request-context-probe"
	var children [55]context.Context
	var cancels [55]context.CancelFunc
	pprof.Do(context.Background(), pprof.Labels("test", label), func(context.Context) {
		for i := range children {
			children[i], cancels[i] = context.WithCancel(client.requestContext(caller))
		}
	})
	var profile bytes.Buffer
	if err := pprof.Lookup("goroutine").WriteTo(&profile, 1); err != nil {
		t.Fatal(err)
	}
	if bytes.Contains(profile.Bytes(), []byte(label)) {
		t.Fatal("creating the request contexts left watcher goroutines")
	}
	cancels[0]()
	if children[0].Err() != context.Canceled || owner.Err() != nil {
		t.Fatal("local stream cancellation affected the owner")
	}
	for _, ctx := range children[1:] {
		if ctx.Err() != nil {
			t.Fatal("caller or sibling closed another stream")
		}
	}
	owner.Close()
	for i, ctx := range children {
		if ctx.Err() != context.Canceled {
			t.Fatalf("stream %d still live after transport shutdown", i)
		}
		cancels[i]()
	}
}

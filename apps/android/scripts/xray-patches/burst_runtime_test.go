package burst

import (
	"context"
	"errors"
	"github.com/xtls/xray-core/common/idrugpath"
	xnet "github.com/xtls/xray-core/common/net"
	"github.com/xtls/xray-core/features/routing"
	"github.com/xtls/xray-core/transport/internet"
	"github.com/xtls/xray-core/transport/internet/tagged"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"syscall"
	"testing"
	"time"
)

func TestIDrugBurstWaitsForPhysicalNetwork(t *testing.T) {
	idrugpath.Physical.Set(false)
	defer idrugpath.Physical.Set(true)
	h := NewHealthPing(context.Background(), nil, &HealthPingConfig{Interval: int64(time.Hour), SamplingCount: 1})
	defer h.StopScheduler()
	var calls atomic.Int32
	h.StartScheduler(func() ([]string, error) { calls.Add(1); return nil, nil })
	time.Sleep(30 * time.Millisecond)
	if calls.Load() != 0 {
		t.Fatalf("offline burst selector invoked %d times", calls.Load())
	}
	idrugpath.Physical.Set(true)
	deadline := time.Now().Add(time.Second)
	for calls.Load() == 0 && time.Now().Before(deadline) {
		time.Sleep(time.Millisecond)
	}
	if calls.Load() == 0 {
		t.Fatal("network resume did not wake burst observer")
	}
}
func TestIDrugBurstRequestHonorsOwnerCancellation(t *testing.T) {
	entered, release := make(chan struct{}), make(chan struct{})
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		close(entered)
		select {
		case <-r.Context().Done():
		case <-release:
		}
	}))
	defer server.Close()
	defer close(release)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	client := newPingClient(ctx, nil, server.URL, time.Second, "test")
	// Keep the real request constructor; only route the connection to a local fixture.
	client.httpClient.Transport = &http.Transport{DisableKeepAlives: true}
	done := make(chan struct{})
	go func() { client.MeasureDelay("HEAD"); close(done) }()
	<-entered
	cancel()
	select {
	case <-done:
	case <-time.After(150 * time.Millisecond):
		t.Error("burst HTTP request ignored canceled round")
		<-done
	}
}

func TestIDrugBurstCancellationReachesPendingDial(t *testing.T) {
	old := tagged.Dialer
	defer func() { tagged.Dialer = old }()
	entered, dialDone, release := make(chan struct{}), make(chan struct{}), make(chan struct{})
	defer close(release)
	tagged.Dialer = func(ctx context.Context, _ routing.Dispatcher, _ xnet.Destination, _ string) (xnet.Conn, error) {
		close(entered)
		select {
		case <-ctx.Done():
		case <-release:
		}
		close(dialDone)
		return nil, context.Canceled
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	client := newPingClient(ctx, nil, "http://blocked.invalid/", time.Second, "test")
	requestDone := make(chan struct{})
	go func() { client.MeasureDelay("HEAD"); close(requestDone) }()
	<-entered
	cancel()
	<-requestDone
	select {
	case <-dialDone:
	case <-time.After(150 * time.Millisecond):
		t.Error("HTTP cancellation left tagged dial running")
	}
}

func TestIDrugBurstConnectivityUsesProtectedPhysicalSocket(t *testing.T) {
	old := internet.Controllers
	defer func() { internet.Controllers = old }()
	var calls atomic.Int32
	internet.Controllers = []func(string, string, syscall.RawConn) error{func(_, _ string, _ syscall.RawConn) error {
		calls.Add(1)
		return errors.New("physical path rejected")
	}}
	client := newDirectPingClient(context.Background(), "http://127.0.0.1:9/", time.Second)
	_, err := client.MeasureDelay("HEAD")
	if err == nil || calls.Load() != 1 {
		t.Fatalf("unprotected connectivity probe: calls=%d err=%v", calls.Load(), err)
	}
}

func TestIDrugBurstLossCancelsRoundWithoutPublishingServerFailure(t *testing.T) {
 idrugpath.Physical.Set(true)
 defer idrugpath.Physical.Set(true)
 old:=tagged.Dialer
 defer func(){tagged.Dialer=old}()
 entered,release:=make(chan struct{}),make(chan struct{})
 server:=httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter,r *http.Request){
  close(entered)
  select{case <-r.Context().Done():case <-release:}
 }))
 defer server.Close();defer close(release)
 tagged.Dialer=func(ctx context.Context,_ routing.Dispatcher,dest xnet.Destination,_ string)(xnet.Conn,error){
  return (&xnet.Dialer{}).DialContext(ctx,"tcp",dest.NetAddr())
 }
 h:=NewHealthPing(context.Background(),nil,&HealthPingConfig{Destination:server.URL,SamplingCount:1,Timeout:int64(time.Second)})
 defer h.StopScheduler()
 done:=make(chan struct{})
 go func(){h.Check([]string{"mobile"});close(done)}()
 <-entered
 idrugpath.Physical.Set(false);idrugpath.Physical.Set(true)
 select{case <-done:case <-time.After(150*time.Millisecond):t.Error("offline round did not cancel");<-done}
 h.access.Lock();defer h.access.Unlock()
 if len(h.Results)!=0 {t.Fatalf("network outage poisoned server health: %v",h.Results)}
}

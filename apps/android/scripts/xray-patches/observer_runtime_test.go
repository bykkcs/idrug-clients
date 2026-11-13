package observatory

import (
	"context"
	xnet "github.com/xtls/xray-core/common/net"
	"github.com/xtls/xray-core/features/routing"
	"github.com/xtls/xray-core/transport/internet/tagged"
	"testing"
	"time"
)

func TestIDrugObserverCancellationReachesPendingDial(t *testing.T) {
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
	observer := &Observer{ctx: ctx, config: &Config{ProbeUrl: "http://blocked.invalid/"}}
	requestDone := make(chan struct{})
	go func() { observer.probe(ctx, "test"); close(requestDone) }()
	<-entered
	cancel()
	<-requestDone
	select {
	case <-dialDone:
	case <-time.After(150 * time.Millisecond):
		t.Error("observer cancellation left tagged dial running")
	}
}

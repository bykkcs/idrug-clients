package internet

import (
	"context"
	"errors"
	xnet "github.com/xtls/xray-core/common/net"
	"net"
	"sync"
	"testing"
	"time"
)

func TestIDrugUDPHostnameLookupHonorsCallerCancellation(t *testing.T) {
	original, xoriginal := net.DefaultResolver, xnet.DefaultResolver
	entered, release := make(chan struct{}), make(chan struct{})
	var once sync.Once
	resolver := &net.Resolver{PreferGo: true, Dial: func(ctx context.Context, _, _ string) (net.Conn, error) {
		once.Do(func() { close(entered) })
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-release:
			return nil, errors.New("test lookup released")
		}
	}}
	net.DefaultResolver, xnet.DefaultResolver = resolver, resolver
	defer func() { net.DefaultResolver, xnet.DefaultResolver = original, xoriginal }()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan error, 1)
	go func() {
		conn, err := (&DefaultSystemDialer{}).Dial(ctx, nil, xnet.UDPDestination(xnet.DomainAddress("cancelled.example."), 443), nil)
		if conn != nil {
			conn.Close()
		}
		done <- err
	}()
	select {
	case <-entered:
	case <-time.After(2 * time.Second):
		close(release)
		<-done
		t.Fatal("lookup not started")
	}
	cancel()
	select {
	case err := <-done:
		close(release)
		if !errors.Is(err, context.Canceled) {
			t.Fatalf("canceled UDP resolution: %v", err)
		}
	case <-time.After(250 * time.Millisecond):
		close(release)
		<-done
		t.Fatal("UDP dial still resolving DNS after caller cancellation")
	}
}

func TestIDrugUDPAddressLiteralsRetainFamilyAndPort(t *testing.T) {
	for _, literal := range []string{"192.0.2.4", "2001:db8::4"} {
		got, err := resolveUDPDestination(context.Background(), xnet.UDPDestination(xnet.ParseAddress(literal), 443))
		if err != nil || got.IP.String() != literal || got.Port != 443 {
			t.Fatalf("%s -> %v %v", literal, got, err)
		}
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	_, err := resolveUDPDestination(ctx, xnet.UDPDestination(xnet.LocalHostIP, 9))
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("canceled literal dial: %v", err)
	}
}

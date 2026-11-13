package dns

import (
	"context"
	"errors"
	"net"
	"net/http"
	"net/url"
	"testing"
	"time"

	"golang.org/x/net/http2"
)

func TestIDrugDoHCloseCancelsRequestsAndRetiresConnections(t *testing.T) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	entered := make(chan struct{})
	cancelled := make(chan struct{})
	go func() {
		conn, err := listener.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		_ = conn.SetDeadline(time.Now().Add(3 * time.Second))
		server := &http2.Server{}
		server.ServeConn(conn, &http2.ServeConnOpts{Handler: http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
			close(entered)
			<-req.Context().Done()
			close(cancelled)
		})})
	}()
	endpoint, _ := url.Parse("h2c://" + listener.Addr().String() + "/dns-query")
	server := NewDoHNameServer(endpoint, nil, true, false, false, 0, nil)
	defer server.Close()
	finished := make(chan error, 1)
	go func() { _, err := server.dohHTTPSContext(context.Background(), []byte("test")); finished <- err }()
	select {
	case <-entered:
	case <-time.After(2 * time.Second):
		t.Fatal("DoH request not received")
	}
	server.Close()
	select {
	case err := <-finished:
		if err == nil {
			t.Fatal("closed core completed a blocked request")
		}
	case <-time.After(time.Second):
		t.Fatal("close left request running")
	}
	select {
	case <-cancelled:
	case <-time.After(time.Second):
		t.Fatal("close left HTTP/2 connection open")
	}
	if _, err := server.dohHTTPSContext(context.Background(), nil); !errors.Is(err, errDoHRuntimeClosed) {
		t.Fatalf("retired core accepted DNS: %v", err)
	}
}

func TestIDrugDoHCloseWaitsForPendingDialAndRejectsLateConnection(t *testing.T) {
	runtime := newDoHRuntime()
	ctx, finish, err := runtime.beginDial(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	finished := make(chan struct{})
	go func() { runtime.close(); close(finished) }()
	select {
	case <-ctx.Done():
	case <-time.After(time.Second):
		t.Fatal("pending dial was not cancelled")
	}
	select {
	case <-finished:
		t.Fatal("close did not wait for dial")
	default:
	}
	client, peer := net.Pipe()
	defer peer.Close()
	if _, err := runtime.track(client); !errors.Is(err, errDoHRuntimeClosed) {
		t.Fatalf("late connection accepted: %v", err)
	}
	finish()
	select {
	case <-finished:
	case <-time.After(time.Second):
		t.Fatal("close did not finish")
	}
}

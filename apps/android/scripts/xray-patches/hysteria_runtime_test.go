package hysteria

import (
	"context"
	gotls "crypto/tls"
	"crypto/x509"
	"errors"
	"github.com/apernet/quic-go"
	"github.com/apernet/quic-go/http3"
	"github.com/apernet/quic-go/quicvarint"
	"github.com/xtls/xray-core/common/protocol/tls/cert"
	"io"
	stdnet "net"
	"net/http"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/xtls/xray-core/common/net"
	"github.com/xtls/xray-core/core"
	"github.com/xtls/xray-core/transport/internet"
	"github.com/xtls/xray-core/transport/internet/tls"
)

func TestIDrugHysteriaRetiredCoreCannotCreateSocket(t *testing.T) {
	previous := internet.Controllers
	t.Cleanup(func() { internet.Controllers = previous })
	var opened atomic.Int32
	internet.Controllers = []func(string, string, syscall.RawConn) error{func(string, string, syscall.RawConn) error {
		opened.Add(1)
		return errors.New("retired physical network")
	}}
	ctx, cancel := context.WithTimeout(context.WithValue(context.Background(), core.XrayKey(1), &core.Instance{}), 200*time.Millisecond)
	defer cancel()
	settings := &internet.MemoryStreamConfig{ProtocolSettings: &Config{Auth: "test"}, SecuritySettings: &tls.Config{ServerName: "hysteria.idrug.test"}}
	conn, err := Dial(ctx, net.UDPDestination(net.LocalHostIP, 9), settings)
	if conn != nil {
		conn.Close()
	}
	if err == nil || opened.Load() != 0 {
		t.Fatalf("retired core opened new Hysteria socket: calls=%d err=%v", opened.Load(), err)
	}
}

func TestIDrugHysteriaCloseCancelsPendingHandshake(t *testing.T) {
	CloseRuntimeDialers()
	defer CloseRuntimeDialers()
	listener, err := stdnet.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	received := make(chan struct{})
	go func() {
		b := make([]byte, 2048)
		if _, _, err := listener.ReadFrom(b); err == nil {
			close(received)
		}
	}()
	settings := &internet.MemoryStreamConfig{ProtocolSettings: &Config{Auth: "test"}, SecuritySettings: &tls.Config{ServerName: "hysteria.idrug.test"}}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	result := make(chan error, 1)
	go func() {
		conn, err := Dial(ctx, net.UDPDestination(net.LocalHostIP, net.Port(listener.LocalAddr().(*stdnet.UDPAddr).Port)), settings)
		if conn != nil {
			conn.Close()
		}
		result <- err
	}()
	select {
	case <-received:
	case <-time.After(10 * time.Second):
		t.Fatal("fixture setup: handshake did not reach socket")
	}
	if ctx.Err() != nil {
		t.Fatal("fixture context expired before owner cancellation")
	}
	closed := make(chan struct{})
	go func() { CloseRuntimeDialers(); close(closed) }()
	select {
	case <-closed:
	case <-time.After(time.Second):
		t.Fatal("core stop waited for obsolete handshake timeout")
	}
	select {
	case err := <-result:
		if err == nil {
			t.Fatal("retired handshake succeeded")
		}
	case <-time.After(time.Second):
		t.Fatal("old Hysteria dial is still alive")
	}
	manager.RLock()
	retained := len(manager.m)
	manager.RUnlock()
	if retained != 0 {
		t.Fatal("old Hysteria clients retained")
	}
}

func TestIDrugHysteriaTrafficSurvivesNewRuntime(t *testing.T) {
	CloseRuntimeDialers()
	defer CloseRuntimeDialers()
	generated, _ := cert.MustGenerate(nil, cert.DNSNames("localhost"), cert.Authority(true))
	privateKey, err := x509.ParsePKCS8PrivateKey(generated.PrivateKey)
	if err != nil {
		t.Fatal(err)
	}
	listener, err := quic.ListenAddr("127.0.0.1:0", &gotls.Config{Certificates: []gotls.Certificate{{Certificate: [][]byte{generated.Certificate}, PrivateKey: privateKey}}, NextProtos: []string{"h3"}}, &quic.Config{EnableDatagrams: true})
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	serverConns := make(chan *quic.Conn, 4)
	go func() {
		for {
			conn, err := listener.Accept(ctx)
			if err != nil {
				return
			}
			serverConns <- conn
			go func() {
				defer conn.CloseWithError(0, "done")
				server := &http3.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					if r.Header.Get(RequestHeaderAuth) != "test" {
						w.WriteHeader(403)
						return
					}
					w.WriteHeader(StatusAuthOK)
				}), StreamDispatcher: func(ft http3.FrameType, stream *quic.Stream, err error) (bool, error) {
					if err != nil || ft != FrameTypeTCPRequest {
						return false, nil
					}
					if _, err := quicvarint.Read(quicvarint.NewReader(stream)); err != nil {
						return false, err
					}
					go func() { defer stream.Close(); io.Copy(stream, stream) }()
					return true, nil
				}}
				server.ServeQUICConn(conn)
			}()
		}
	}()
	certPEM, _ := generated.ToPEM()
	settings := &internet.MemoryStreamConfig{ProtocolSettings: &Config{Auth: "test"}, SecuritySettings: &tls.Config{ServerName: "localhost", Certificate: []*tls.Certificate{{Certificate: certPEM, Usage: tls.Certificate_AUTHORITY_VERIFY}}}, QuicParams: &internet.QuicParams{DisableChromeParrot: true, Congestion: "reno"}}
	dest := net.UDPDestination(net.LocalHostIP, net.Port(listener.Addr().(*stdnet.UDPAddr).Port))
	for generation := 0; generation < 3; generation++ {
		conn, err := Dial(ctx, dest, settings)
		if err != nil {
			t.Fatal(err)
		}
		conn.SetDeadline(time.Now().Add(time.Second))
		if _, err := conn.Write([]byte("verified")); err != nil {
			t.Fatal(err)
		}
		reply := make([]byte, 8)
		if _, err := io.ReadFull(conn, reply); err != nil || string(reply) != "verified" {
			t.Fatalf("real Hysteria traffic generation=%d reply=%q err=%v", generation, reply, err)
		}
		serverConn := <-serverConns
		if generation == 1 {
			// Peer-side expiry should trigger cleanup without an idle poller.
			serverConn.CloseWithError(0, "path expired")
			manager.RLock()
			client := manager.m[dialerConf{dest, settings}]
			manager.RUnlock()
			deadline := time.Now().Add(time.Second)
			for {
				client.lock <- struct{}{}
				cleared := client.conn == nil
				client.unlock()
				if cleared {
					break
				}
				if time.Now().After(deadline) {
					t.Fatal("expired transport retained socket")
				}
				time.Sleep(time.Millisecond)
			}
		}
		CloseRuntimeDialers()
		conn.Close()
		select {
		case <-serverConn.Context().Done():
		case <-time.After(time.Second):
			t.Fatal("old QUIC peer remains connected")
		}
	}
}

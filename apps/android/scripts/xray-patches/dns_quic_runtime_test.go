package dns

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	gotls "crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/binary"
	"encoding/pem"
	"io"
	"math/big"

	"errors"
	"github.com/apernet/quic-go"
	dnsfeature "github.com/xtls/xray-core/features/dns"
	"golang.org/x/net/dns/dnsmessage"
	"net"
	"net/url"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/xtls/xray-core/transport/internet"
)

func TestIDrugDoQUsesProtectedSocket(t *testing.T) {
	listener, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	var sent atomic.Int32
	go func() {
		buffer := make([]byte, 2048)
		for {
			if _, _, err := listener.ReadFrom(buffer); err != nil {
				return
			}
			sent.Add(1)
		}
	}()
	old := internet.Controllers
	t.Cleanup(func() { internet.Controllers = old })
	var protected atomic.Int32
	rejected := errors.New("retired Android network")
	internet.Controllers = []func(string, string, syscall.RawConn) error{
		func(string, string, syscall.RawConn) error { protected.Add(1); return rejected },
	}
	u, _ := url.Parse("quic+local://" + listener.LocalAddr().String())
	server, err := NewQUICNameServer(u, false, false, 0, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 200*time.Millisecond)
	defer cancel()
	start := time.Now()
	_, err = server.openStream(ctx)
	if protected.Load() == 0 || sent.Load() != 0 {
		t.Fatalf("DoQ bypassed Android socket protection: callbacks=%d packets=%d error=%v", protected.Load(), sent.Load(), err)
	}
	if time.Since(start) > time.Second {
		t.Fatal("DoQ ignored caller cancellation")
	}
	if err == nil {
		t.Fatal("failed protection returned a usable stream")
	}
}

func doqFixture(t *testing.T) (*QUICNameServer, *gotls.Config, *atomic.Int32) {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	template := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "doq.idrug.test"},
		DNSNames: []string{"doq.idrug.test"}, NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		KeyUsage: x509.KeyUsageDigitalSignature | x509.KeyUsageCertSign, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}, IsCA: true, BasicConstraintsValid: true}
	der, err := x509.CreateCertificate(rand.Reader, template, template, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	keyDER, err := x509.MarshalECPrivateKey(key)
	if err != nil {
		t.Fatal(err)
	}
	cert, err := gotls.X509KeyPair(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}), pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyDER}))
	if err != nil {
		t.Fatal(err)
	}
	listener, err := quic.ListenAddr("127.0.0.1:0", &gotls.Config{Certificates: []gotls.Certificate{cert}, NextProtos: []string{NextProtoDQ}}, &quic.Config{})
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	var queries atomic.Int32
	done := make(chan struct{})
	go func() {
		defer close(done)
		for {
			conn, err := listener.Accept(ctx)
			if err != nil {
				return
			}
			go func() {
				defer conn.CloseWithError(0, "test done")
				for {
					stream, err := conn.AcceptStream(ctx)
					if err != nil {
						return
					}
					var length uint16
					if binary.Read(stream, binary.BigEndian, &length) != nil {
						return
					}
					wire := make([]byte, length)
					if _, err := io.ReadFull(stream, wire); err != nil {
						return
					}
					var question dnsmessage.Message
					if question.Unpack(wire) != nil || len(question.Questions) != 1 {
						return
					}
					queries.Add(1)
					response := dnsmessage.Message{Header: dnsmessage.Header{ID: question.Header.ID, Response: true, RecursionAvailable: true}, Questions: question.Questions,
						Answers: []dnsmessage.Resource{{Header: dnsmessage.ResourceHeader{Name: question.Questions[0].Name, Type: dnsmessage.TypeA, Class: dnsmessage.ClassINET, TTL: 60}, Body: &dnsmessage.AResource{A: [4]byte{192, 0, 2, 7}}}}}
					data, err := response.Pack()
					if err != nil {
						return
					}
					if binary.Write(stream, binary.BigEndian, uint16(len(data))) != nil {
						return
					}
					if _, err = stream.Write(data); err != nil {
						return
					}
					stream.Close()
				}
			}()
		}
	}()
	t.Cleanup(func() { cancel(); listener.Close(); <-done })
	u, _ := url.Parse("quic+local://" + listener.Addr().String())
	server, err := NewQUICNameServer(u, false, false, 0, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { server.Close() })
	pool := x509.NewCertPool()
	parsed, _ := x509.ParseCertificate(der)
	pool.AddCert(parsed)
	return server, &gotls.Config{RootCAs: pool, ServerName: "doq.idrug.test", NextProtos: []string{NextProtoDQ}}, &queries
}

func TestIDrugDoQProtectedQueryCacheAndClose(t *testing.T) {
	server, tlsConfig, queries := doqFixture(t)
	old := internet.Controllers
	t.Cleanup(func() { internet.Controllers = old })
	var protected atomic.Int32
	internet.Controllers = []func(string, string, syscall.RawConn) error{func(string, string, syscall.RawConn) error { protected.Add(1); return nil }}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	conn, cleanup, err := server.dialConnection(ctx, tlsConfig)
	if err != nil {
		t.Fatal(err)
	}
	server.connection, server.closeTransport = conn, cleanup
	queryCtx, queryCancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer queryCancel()
	for i := 0; i < 2; i++ {
		ips, _, err := server.QueryIP(queryCtx, "working.idrug.test", dnsfeature.IPOption{IPv4Enable: true})
		if err != nil || len(ips) != 1 || !ips[0].Equal(net.IPv4(192, 0, 2, 7)) {
			t.Fatalf("DNS result=%v error=%v", ips, err)
		}
	}
	if queries.Load() != 1 || protected.Load() != 1 {
		t.Fatalf("cache/socket reuse failed queries=%d protected=%d", queries.Load(), protected.Load())
	}
	server.Close()
	select {
	case <-conn.Context().Done():
	case <-time.After(time.Second):
		t.Fatal("owner close retained QUIC session")
	}
	if _, err := server.openStream(ctx); err == nil {
		t.Fatal("closed DNS owner reopened transport")
	}
}

func TestIDrugDoQRejectsUntrustedCertificate(t *testing.T) {
	server, tlsConfig, queries := doqFixture(t)
	tlsConfig.RootCAs = nil
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if conn, cleanup, err := server.dialConnection(ctx, tlsConfig); err == nil {
		cleanup()
		conn.CloseWithError(0, "unexpected")
		t.Fatal("untrusted TLS certificate accepted")
	} else if !strings.Contains(err.Error(), "certificate signed by unknown authority") {
		t.Fatalf("expected certificate rejection, not an unrelated setup error: %v", err)
	}
	if queries.Load() != 0 {
		t.Fatal("DNS payload sent before authenticating server")
	}
}

func TestIDrugDoQCloseCancelsHandshakeAndWaitingCaller(t *testing.T) {
	listener, err := net.ListenPacket("udp", "127.0.0.1:0")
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
	u, _ := url.Parse("quic+local://" + listener.LocalAddr().String())
	server, err := NewQUICNameServer(u, false, false, 0, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()
	dialDone := make(chan error, 1)
	go func() { _, err := server.openStream(context.Background()); dialDone <- err }()
	select {
	case <-received:
	case <-time.After(10 * time.Second):
		t.Fatal("fixture setup: handshake did not start")
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	start := time.Now()
	if _, err := server.openStream(ctx); !errors.Is(err, context.Canceled) {
		t.Fatalf("waiting request: %v", err)
	}
	closed := make(chan struct{})
	go func() { server.Close(); close(closed) }()
	select {
	case <-closed:
	case <-time.After(time.Second):
		t.Fatal("owner close waited for handshake timeout")
	}
	select {
	case err := <-dialDone:
		if err == nil {
			t.Fatal("cancelled handshake succeeded")
		}
	case <-time.After(time.Second):
		t.Fatal("handshake outlived owner")
	}
	if time.Since(start) > time.Second {
		t.Fatal("cancellation was not prompt")
	}
}

func TestIDrugDoQRejectsWrongServerName(t *testing.T) {
	server, tlsConfig, queries := doqFixture(t)
	tlsConfig.ServerName = "wrong.idrug.test"
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if conn, cleanup, err := server.dialConnection(ctx, tlsConfig); err == nil {
		cleanup()
		conn.CloseWithError(0, "unexpected")
		t.Fatal("wrong server identity accepted")
	} else if !strings.Contains(err.Error(), "not wrong.idrug.test") {
		t.Fatalf("expected hostname rejection, not an unrelated setup error: %v", err)
	}
	if queries.Load() != 0 {
		t.Fatal("DNS payload sent before authenticating server")
	}
}

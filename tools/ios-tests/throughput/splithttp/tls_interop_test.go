package splithttp

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"io"
	"math/big"
	"net"
	"net/http"
	"testing"
	"time"

	"github.com/xtls/xray-core/transport/internet/splithttp/streamh2"
	xtls "github.com/xtls/xray-core/transport/internet/tls"
	"golang.org/x/net/http2"
)

// A fresh identity exists only in this test's memory. Exercise the same
// lazy TLS handshake as the native Xray client, with certificate validation.
func TestMobileH2TLS(t *testing.T) {
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	cert := &x509.Certificate{SerialNumber: big.NewInt(1), NotBefore: now.Add(-time.Hour), NotAfter: now.Add(time.Hour), DNSNames: []string{"peer.invalid"}, KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}}
	der, err := x509.CreateCertificate(rand.Reader, cert, cert, pub, priv)
	if err != nil {
		t.Fatal(err)
	}
	leaf, err := x509.ParseCertificate(der)
	if err != nil {
		t.Fatal(err)
	}
	roots := x509.NewCertPool()
	roots.AddCert(leaf)
	wire, peer := net.Pipe()
	defer peer.Close()
	defer wire.Close()
	server := tls.Server(peer, &tls.Config{Certificates: []tls.Certificate{{Certificate: [][]byte{der}, PrivateKey: priv}}, NextProtos: []string{"h2"}})
	payload := bytes.Repeat([]byte("XHTTP"), 51200)
	exited := make(chan struct{})
	go func() {
		defer close(exited)
		if e := server.HandshakeContext(t.Context()); e != nil {
			t.Errorf("server handshake: %v", e)
			return
		}
		if server.ConnectionState().NegotiatedProtocol != "h2" {
			t.Error("wrong protocol")
			return
		}
		handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			b, e := io.ReadAll(io.LimitReader(r.Body, int64(len(payload)+1)))
			if e != nil || !bytes.Equal(b, payload) {
				t.Errorf("request size=%d err=%v", len(b), e)
				return
			}
			w.Write(b)
		})
		new(http2.Server).ServeConn(server, &http2.ServeConnOpts{Handler: handler})
	}()
	tr := &http.Transport{DialTLSContext: func(context.Context, string, string) (net.Conn, error) {
		conn := xtls.Client(wire, &tls.Config{ServerName: "peer.invalid", RootCAs: roots, NextProtos: []string{"h2"}})
		return mobileH2Conn{Conn: conn}, nil
	}}
	c := &DefaultDialerClient{transportConfig: &Config{Mode: "stream-one"}, httpVersion: "2", client: &http.Client{Transport: tr}}
	defer c.Close()
	s, err := c.openH2(t.Context(), "https://peer.invalid/", "", streamh2.Duplex)
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	until := time.Now().Add(5 * time.Second)
	if err := s.SetReadDeadline(until); err != nil {
		t.Fatal(err)
	}
	if err := s.SetWriteDeadline(until); err != nil {
		t.Fatal(err)
	}
	if n, e := s.Write(payload); n != len(payload) || e != nil {
		t.Fatalf("write %d %v", n, e)
	}
	if err := s.CloseWrite(); err != nil {
		t.Fatal(err)
	}
	b, err := io.ReadAll(io.LimitReader(s, int64(len(payload)+1)))
	if err != nil || !bytes.Equal(b, payload) {
		t.Fatalf("response size=%d err=%v", len(b), err)
	}
	s.Close()
	c.Close()
	select {
	case <-exited:
	case <-time.After(2 * time.Second):
		t.Fatal("server did not stop")
	}
}

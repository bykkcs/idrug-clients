package main

import (
	"crypto/ecdh"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/amnezia-vpn/amneziawg-go/v3/conn"
	"github.com/amnezia-vpn/amneziawg-go/v3/device"
	"github.com/amnezia-vpn/amneziawg-go/v3/tun/netstack"
)

func TestProbeRequiresRealEncryptedHTTP204(t *testing.T) {
	serverKey, _ := ecdh.X25519().GenerateKey(rand.Reader)
	clientKey, _ := ecdh.X25519().GenerateKey(rand.Reader)
	tun, stack, err := netstack.CreateNetTUN([]netip.Addr{netip.MustParseAddr("10.98.0.1")}, nil, 1280)
	if err != nil { t.Fatal(err) }
	server := device.NewDevice(tun, conn.NewDefaultBind(), device.NewLogger(device.LogLevelSilent, ""))
	defer server.Close()
	serverConfig := fmt.Sprintf("private_key=%x\nlisten_port=0\npublic_key=%x\nallowed_ip=10.98.0.2/32\n", serverKey.Bytes(), clientKey.PublicKey().Bytes())
	if err = server.IpcSet(serverConfig); err != nil { t.Fatal(err) }
	if err = server.Up(); err != nil { t.Fatal(err) }
	state, _ := server.IpcGet()
	port := ""
	for _, line := range strings.Split(state, "\n") {
		if strings.HasPrefix(line, "listen_port=") { port = strings.TrimPrefix(line, "listen_port=") }
	}
	listener, err := stack.ListenTCP(&net.TCPAddr{IP: net.ParseIP("10.98.0.1"), Port: 443})
	if err != nil { t.Fatal(err) }
	var status atomic.Int32
	status.Store(http.StatusNoContent)
	web := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(int(status.Load())) }))
	web.Listener = listener
	web.StartTLS()
	defer web.Close()
	roots := x509.NewCertPool()
	roots.AddCert(web.Certificate())
	tlsConfig := &tls.Config{RootCAs: roots, ServerName: "example.com", MinVersion: tls.VersionTLS12}
	input := request{
		Addresses: []string{"10.98.0.2"}, DNS: []string{"1.1.1.1"},
		Config: fmt.Sprintf("private_key=%s\nlisten_port=0\npublic_key=%s\nallowed_ip=0.0.0.0/0\nendpoint=127.0.0.1:%s\n",
			hex.EncodeToString(clientKey.Bytes()), hex.EncodeToString(serverKey.PublicKey().Bytes()), port),
	}
	if delay, probeErr := probeTarget(input, "https://10.98.0.1/", tlsConfig); probeErr != nil || delay < 1 { t.Fatalf("encrypted probe failed: delay=%d err=%v", delay, probeErr) }
	status.Store(http.StatusServiceUnavailable)
	if _, probeErr := probeTarget(input, "https://10.98.0.1/", tlsConfig); probeErr == nil { t.Fatal("HTTP failure was accepted") }
	if _, probeErr := probeTarget(input, "https://10.98.0.1/", nil); probeErr == nil { t.Fatal("untrusted certificate was accepted") }
}

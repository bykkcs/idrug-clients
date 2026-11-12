package libXray

import (
    "crypto/ecdh"
    "crypto/rand"
    "crypto/tls"
    "crypto/x509"
    "encoding/hex"
    "encoding/json"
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

type probeController struct { accept bool; calls atomic.Int32 }
func (p *probeController) ProtectFd(int) bool { p.calls.Add(1); return p.accept }

func TestIDrugAWGProbeRequiresEncryptedTraffic(t *testing.T) {
    serverKey, _ := ecdh.X25519().GenerateKey(rand.Reader)
    clientKey, _ := ecdh.X25519().GenerateKey(rand.Reader)
    tun, stack, err := netstack.CreateNetTUN([]netip.Addr{netip.MustParseAddr("10.98.0.1")}, nil, 1280)
    if err != nil { t.Fatal(err) }
    server := device.NewDevice(tun, conn.NewDefaultBind(), device.NewLogger(device.LogLevelSilent, ""))
    defer server.Close()
    config := fmt.Sprintf("private_key=%x\nlisten_port=0\npublic_key=%x\nallowed_ip=10.98.0.2/32\n", serverKey.Bytes(), clientKey.PublicKey().Bytes())
    if err := server.IpcSet(config); err != nil { t.Fatal(err) }
    if err := server.Up(); err != nil { t.Fatal(err) }
    state, _ := server.IpcGet()
    port := ""
    for _, line := range strings.Split(state, "\n") { if strings.HasPrefix(line, "listen_port=") { port = strings.TrimPrefix(line, "listen_port=") } }
    if port == "" || port == "0" { t.Fatal("missing server UDP port") }
    listener, err := stack.ListenTCP(&net.TCPAddr{IP: net.ParseIP("10.98.0.1"), Port: 443})
    if err != nil { t.Fatal(err) }
    var status atomic.Int32
    status.Store(204)
    web := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(int(status.Load())) }))
    web.Listener = listener
    web.StartTLS()
    defer web.Close()
    roots := x509.NewCertPool()
    roots.AddCert(web.Certificate())
    // httptest certificate contains example.com; only the test supplies its CA.
    tlsConfig := &tls.Config{RootCAs: roots, ServerName: "example.com"}
    request := awgProbeRequest{
        Addresses: []string{"10.98.0.2"}, DNS: []string{"1.1.1.1"},
        Config: fmt.Sprintf("private_key=%s\npublic_key=%s\nallowed_ip=0.0.0.0/0\nendpoint=127.0.0.1:%s\n", hex.EncodeToString(clientKey.Bytes()), hex.EncodeToString(serverKey.PublicKey().Bytes()), port),
    }
    payload, _ := json.Marshal(request)
    controller := &probeController{accept: true}
    if delay := probeAmneziaWG(string(payload), controller, "https://10.98.0.1/", tlsConfig); delay < 1 { t.Fatalf("real encrypted exchange failed: %d", delay) }
    if controller.calls.Load() == 0 { t.Fatal("probe bypassed network binding") }
    status.Store(503)
    if delay := probeAmneziaWG(string(payload), controller, "https://10.98.0.1/", tlsConfig); delay != -1 { t.Fatalf("HTTP error accepted: %d", delay) }
    status.Store(204)
    if delay := probeAmneziaWG(string(payload), controller, "https://10.98.0.1/", nil); delay != -1 { t.Fatalf("untrusted certificate accepted: %d", delay) }
    if delay := probeAmneziaWG(string(payload), &probeController{}, "https://10.98.0.1/", tlsConfig); delay != -1 { t.Fatalf("unbound transport accepted: %d", delay) }
}

package libXray

import (
    "crypto/tls"
    "crypto/x509"
    "encoding/json"
    "errors"
    "io"
    "net/http"
    "net/netip"
    "time"

    "github.com/amnezia-vpn/amneziawg-go/v3/conn"
    "github.com/amnezia-vpn/amneziawg-go/v3/device"
    "github.com/amnezia-vpn/amneziawg-go/v3/tun/netstack"
)

// ProbeSocketController binds only the disposable probe's UDP sockets.
type ProbeSocketController interface { ProtectFd(int) bool }

type awgProbeRequest struct {
    Config string `json:"config"`
    Addresses []string `json:"addresses"`
    DNS []string `json:"dns"`
    CAPEM string `json:"caPem"`
}

type probeBind struct {
    conn.Bind
    controller ProbeSocketController
}

func (b *probeBind) Open(port uint16) ([]conn.ReceiveFunc, uint16, error) {
    receivers, actual, err := b.Bind.Open(port)
    if err != nil { return nil, 0, err }
    sockets, ok := b.Bind.(conn.PeekLookAtSocketFd)
    if !ok { b.Bind.Close(); return nil, 0, errors.New("socket binding unavailable") }
    count := 0
    for _, peek := range []func() (int, error){sockets.PeekLookAtSocketFd4, sockets.PeekLookAtSocketFd6} {
        fd, err := peek()
        if err != nil || fd < 0 { continue }
        if !b.controller.ProtectFd(fd) { b.Bind.Close(); return nil, 0, errors.New("probe network unavailable") }
        count++
    }
    if count == 0 { b.Bind.Close(); return nil, 0, errors.New("no probe sockets") }
    return receivers, actual, nil
}

// ProbeAmneziaWG uses a private userspace netstack, never an Android VPN/TUN.
// A failed exchange is negative; there is no physical-network HTTP fallback.
func ProbeAmneziaWG(payload string, controller ProbeSocketController) int64 {
    return probeAmneziaWG(payload, controller, "https://www.gstatic.com/generate_204", nil)
}

func probeAmneziaWG(payload string, controller ProbeSocketController, target string, tlsConfig *tls.Config) int64 {
    if controller == nil || len(payload) > 1048576 { return -1 }
    var request awgProbeRequest
    if json.Unmarshal([]byte(payload), &request) != nil { return -1 }
    if tlsConfig == nil && request.CAPEM != "" {
        roots := x509.NewCertPool()
        if !roots.AppendCertsFromPEM([]byte(request.CAPEM)) { return -1 }
        tlsConfig = &tls.Config{RootCAs: roots, MinVersion: tls.VersionTLS12}
    }
    parse := func(values []string) ([]netip.Addr, error) {
        result := make([]netip.Addr, 0, len(values))
        for _, value := range values {
            address, err := netip.ParseAddr(value)
            if err != nil { return nil, err }
            result = append(result, address)
        }
        return result, nil
    }
    addresses, err := parse(request.Addresses)
    if err != nil || len(addresses) == 0 { return -1 }
    dns, err := parse(request.DNS)
    if err != nil || len(dns) == 0 { return -1 }
    tun, stack, err := netstack.CreateNetTUN(addresses, dns, 1280)
    if err != nil { return -1 }
    dev := device.NewDevice(tun, &probeBind{Bind: conn.NewDefaultBind(), controller: controller}, device.NewLogger(device.LogLevelSilent, ""))
    defer dev.Close()
    if dev.IpcSet(request.Config) != nil || dev.Up() != nil { return -1 }
    transport := &http.Transport{DialContext: stack.DialContext, DisableKeepAlives: true, TLSClientConfig: tlsConfig}
    defer transport.CloseIdleConnections()
    client := &http.Client{Transport: transport, Timeout: 4*time.Second,
        CheckRedirect: func(_ *http.Request, _ []*http.Request) error { return http.ErrUseLastResponse }}
    started := time.Now()
    response, err := client.Get(target)
    if err != nil { return -1 }
    defer response.Body.Close()
    body, err := io.ReadAll(io.LimitReader(response.Body, 1024))
    if err != nil || response.StatusCode != 204 || len(body) != 0 { return -1 }
    return max(1, time.Since(started).Milliseconds())
}

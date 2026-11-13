package dns
import (
    "context"
    "errors"
    "net"
    "sync/atomic"
    "syscall"
    "testing"

    xnet "github.com/xtls/xray-core/common/net"
    featuresdns "github.com/xtls/xray-core/features/dns"
    "github.com/xtls/xray-core/features/dns/localdns"
    "github.com/xtls/xray-core/transport/internet"
)
func TestIDrugNetworkResolverInstallationRestoresBothAliases(t *testing.T) {
    before, beforeXray := net.DefaultResolver, xnet.DefaultResolver
    defer func() { restoreDefaultResolver(); net.DefaultResolver = before; xnet.DefaultResolver = beforeXray }()
    SetNetworkDNS(func(string) string { return "192.0.2.9" })
    if net.DefaultResolver != xnet.DefaultResolver { t.Error("Xray alias bypasses Android Network DNS") }
    restoreDefaultResolver()
    if net.DefaultResolver != before || xnet.DefaultResolver != beforeXray { t.Fatal("resolver reset lost the original Xray resolver") }
}
func TestIDrugLocalhostDNSUsesAndroidNetworkResolver(t *testing.T) {
    before, beforeXray := net.DefaultResolver, xnet.DefaultResolver
    controllers := internet.Controllers
    var physical, lookups atomic.Int32
    internet.Controllers = []func(string,string,syscall.RawConn) error{func(string,string,syscall.RawConn) error {
        physical.Add(1); return errors.New("unexpected physical DNS socket")
    }}
    defer func() { restoreDefaultResolver(); net.DefaultResolver = before; xnet.DefaultResolver = beforeXray; internet.Controllers = controllers }()
    SetNetworkDNS(func(host string) string { lookups.Add(1); return "192.0.2.9" })
    ips, _, err := localdns.New().LookupIP("android-network.idrug.invalid.", featuresdns.IPOption{IPv4Enable:true})
    if err != nil || len(ips) != 1 || !ips[0].Equal(net.ParseIP("192.0.2.9")) || lookups.Load() == 0 || physical.Load() != 0 {
        t.Fatalf("localhost bypassed platform resolver: ips=%v error=%v callbacks=%d physicalDials=%d",ips,err,lookups.Load(),physical.Load())
    }
    ips, err = xnet.DefaultResolver.LookupIP(context.Background(), "ip4", "alias.idrug.invalid.")
    if err != nil || len(ips) != 1 { t.Fatalf("Xray alias: %v %v",ips,err) }
}

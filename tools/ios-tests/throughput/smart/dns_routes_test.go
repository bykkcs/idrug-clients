// Copied into the pinned, patched Xray module by SMART_OFFLINE=1.
// No core instance, resolver, packet interface or network connection is started.
package mobilejson

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"testing"

	"github.com/xtls/xray-core/app/dns"
	"github.com/xtls/xray-core/app/router"
	"github.com/xtls/xray-core/common/geodata"
	xnet "github.com/xtls/xray-core/common/net"
	"github.com/xtls/xray-core/common/session"
	"github.com/xtls/xray-core/core"
	routingsession "github.com/xtls/xray-core/features/routing/session"
	"google.golang.org/protobuf/proto"
)

func TestIOSSmartDNSRoutes(t *testing.T) {
	dir := os.Getenv("IOS_SMART_OUTPUT")
	read := func(name string) []byte {
		t.Helper()
		data, err := os.ReadFile(filepath.Join(dir, name))
		if err != nil {
			t.Fatal(err)
		}
		return data
	}
	resources := read("compact-resources.json")
	for i := 0; i < 6; i++ {
		t.Run(fmt.Sprintf("profile-%d", i), func(t *testing.T) {
			full := read(fmt.Sprintf("smart-%d.json", i))
			out, err := Compile(full)
			if err != nil || len(out) == 0 {
				t.Fatalf("full compile: %v", err)
			}
			if !bytes.HasPrefix(out, []byte(prefix)) {
				t.Fatal("missing full header")
			}
			var config core.Config
			if err := proto.Unmarshal(out[len(prefix):], &config); err != nil {
				t.Fatal(err)
			}
			checkCompiledResolvers(t, &config, "dns.adguard-dns.com", i != 1)
			for _, provider := range []struct{ file, host string }{
				{"compact", "dns.adguard-dns.com"}, {"yandex", "common.dot.dns.yandex.net"},
			} {
				raw := read(fmt.Sprintf("%s-%d.json", provider.file, i))
				var doc struct {
					Routing     struct{ Rules []struct{ Domain []string } }
					Observatory json.RawMessage
				}
				if err := json.Unmarshal(raw, &doc); err != nil {
					t.Fatal(err)
				}
				data, err := CompilePackage(raw, resources)
				if err != nil {
					t.Fatalf("%s compile: %v", provider.file, err)
				}
				if len(doc.Observatory) > 0 && !bytes.Contains(data, []byte("captive.apple.com/hotspot-detect.html")) {
					t.Fatal("missing migrated connectivity probe")
				}
				// One fixture has only a catch-all. The five split profiles
				// need a specific match before any general geographic rule.
				expected := -1
				for j, rule := range doc.Routing.Rules {
					if len(rule.Domain) == 1 && rule.Domain[0] == "full:"+provider.host {
						expected = j
						break
					}
				}
				if (expected >= 0) != (i != 1) {
					t.Fatalf("unexpected split policy for %s", provider.file)
				}
				checkCompiledDNS(t, data, provider.host, expected)
			}
		})
	}
}

func checkCompiledResolvers(t *testing.T, config *core.Config, host string, split bool) {
	t.Helper()
	var resolvers dns.Config
	found := false
	for _, app := range config.App {
		if app.Type != "xray.app.dns.Config" {
			continue
		}
		if found {
			t.Fatal("duplicate compiled DNS config")
		}
		if err := proto.Unmarshal(app.Value, &resolvers); err != nil {
			t.Fatal(err)
		}
		found = true
	}
	if !found {
		t.Fatal("missing compiled DNS config")
	}
	primary, scopedDoH, scopedIP := 0, 0, 0
	for j, ns := range resolvers.NameServer {
		endpoint := ns.GetAddress()
		addr := endpoint.GetAddress()
		scoped := len(ns.GetDomain()) > 0
		switch {
		case addr.GetDomain() == "https://"+host+"/dns-query":
			if scoped {
				scopedDoH++
			} else if ns.GetSkipFallback() {
				t.Fatalf("primary DoH server %d excluded from fallback", j)
			} else {
				primary++
			}
		case bytes.Equal(addr.GetIp(), []byte{77, 88, 8, 8}):
			if !scoped || !ns.GetSkipFallback() || (endpoint.GetPort() != 0 && endpoint.GetPort() != 53) {
				t.Fatalf("unexpected scope, fallback or port on IP resolver %d", j)
			}
			scopedIP++
		default:
			t.Fatalf("unexpected compiled DNS server %d for %s", j, host)
		}
	}
	wantScopedDoH, wantScopedIP := 0, 0
	if split {
		wantScopedDoH, wantScopedIP = 1, 2
	}
	if primary != 1 || scopedDoH != wantScopedDoH || scopedIP != wantScopedIP {
		t.Fatalf("compiled DNS for %s (split=%t): primary=%d scopedDoH=%d scopedIP=%d", host, split, primary, scopedDoH, scopedIP)
	}
}

func checkCompiledDNS(t *testing.T, data []byte, host string, expected int) {
	t.Helper()
	if !bytes.HasPrefix(data, []byte(pkg2Prefix)) || len(data) < len(pkg2Prefix)+4 {
		t.Fatal("missing compact header")
	}
	body := data[len(pkg2Prefix):]
	n := int(binary.LittleEndian.Uint32(body[:4]))
	if n <= 0 || n > len(body)-4 {
		t.Fatal("bad protobuf length")
	}
	geo, err := geodata.LoadCompactGeo(body[4+n:])
	if err != nil {
		t.Fatal(err)
	}
	previous := geodata.ActiveCompactGeo.Swap(geo)
	defer geodata.ActiveCompactGeo.Store(previous)
	var config core.Config
	if err := proto.Unmarshal(body[4:4+n], &config); err != nil {
		t.Fatal(err)
	}
	checkCompiledResolvers(t, &config, host, expected >= 0)
	for _, app := range config.App {
		if app.Type != "xray.app.router.Config" {
			continue
		}
		var r router.Config
		if err := proto.Unmarshal(app.Value, &r); err != nil {
			t.Fatal(err)
		}
		var conditions []router.Condition
		for _, rule := range r.Rule {
			c, err := rule.BuildCondition()
			if err != nil {
				t.Fatal(err)
			}
			conditions = append(conditions, c)
		}
		first := func(dst xnet.Destination, inbound string) int {
			ctx := session.ContextWithInbound(context.Background(), &session.Inbound{Tag: inbound})
			ctx = session.ContextWithOutbounds(ctx, []*session.Outbound{{Target: dst}})
			routing := routingsession.AsRoutingContext(ctx)
			for j, c := range conditions {
				if c.Apply(routing) {
					return j
				}
			}
			return -1
		}
		for _, ip := range []string{"77.88.8.8", "94.140.14.14"} {
			for _, dst := range []xnet.Destination{xnet.UDPDestination(xnet.ParseAddress(ip), 53), xnet.TCPDestination(xnet.ParseAddress(ip), 53)} {
				if j := first(dst, "packet"); j < 0 || r.Rule[j].GetTag() != "idrug-dns-out" {
					t.Fatalf("packet DNS was not intercepted, rule %d", j)
				}
			}
		}
		if expected >= 0 {
			if j := first(xnet.UDPDestination(xnet.ParseAddress("77.88.8.8"), 53), ""); j < 0 || r.Rule[j].GetTag() != "direct" {
				t.Fatalf("internal scoped DNS: rule %d", j)
			}
			j := first(xnet.TCPDestination(xnet.ParseAddress(host), 443), "")
			if j != expected {
				t.Fatalf("DoH %s hits %d instead of %d", host, j, expected)
			}
			if r.Rule[j].GetTag() == "direct" || (r.Rule[j].GetTag() == "" && r.Rule[j].GetBalancingTag() == "") {
				t.Fatal("missing DoH target")
			}
		}
		return
	}
	t.Fatal("missing compiled router")
}

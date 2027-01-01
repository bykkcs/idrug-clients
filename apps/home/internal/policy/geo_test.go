package policy

import (
	"net/netip"
	"strings"
	"testing"
)

func TestSmartDomestic(t *testing.T) {
	for _, name := range []string{"ru.test.ru", "a.b.su", "xn--e1afmkfd.xn--p1ai", "2ip.io", "a.2ip.io", "2gis.com", "x.avito.com", "routerlogin.com", "nas.lan", "box.home.arpa", "other.test", "hub.example", "device.invalid"} {
		if !SmartDomestic(name) {
			t.Errorf("domestic name missed: %q", name)
		}
	}
	for _, name := range []string{"", "a.routerlogin.com", "example.org", "a.2ip.io.no-such-domain.org", "example.su.com", "x2gis.com", "ru.no-such-domain.org", "tru", "x.notsu", "192.168.1.1", "8.8.8.8"} {
		if SmartDomestic(name) {
			t.Errorf("incorrect direct match: %q", name)
		}
	}
	if got := testing.AllocsPerRun(100, func() { SmartDomestic("x.unknown.no-such-domain.org") }); got != 0 {
		t.Errorf("unexpected allocations per DNS lookup: %v", got)
	}
}

func TestSmartGeoDomainAssets(t *testing.T) {
	verify := func(names []string, count int, suffix bool) {
		t.Helper()
		if len(names) != count {
			t.Fatalf("got %d names, want %d", len(names), count)
		}
		previous := ""
		for _, name := range names {
			if name <= previous || !SmartDomestic(name) {
				t.Fatalf("missing or unsorted domestic name %q", name)
			}
			if suffix && !SmartDomestic("www."+name) {
				t.Fatalf("suffix only matched its apex: %q", name)
			}
			previous = name
		}
	}
	verify(SmartDirectSuffixes(), 1080, true)
	verify(SmartDirectExact(), 250, false)
	names := SmartDirectSuffixes()
	names[0] = "changed.no-such-domain.org"
	if SmartDirectSuffixes()[0] == names[0] || SmartDomestic(names[0]) {
		t.Fatal("caller mutated the resolver's asset")
	}
}

func TestSmartDirectIPv4(t *testing.T) {
	lines := SmartDirectIPv4()
	if len(lines) != 12826 || strings.Join(lines, "\n")+"\n" != domesticIPv4 {
		t.Fatalf("unexpected IPv4 export: %d", len(lines))
	}
	checks := map[string]bool{
		"10.1.2.3": true, "192.168.55.1": true, "127.0.0.1": true,
		"77.88.8.8": true, "2.27.74.1": true, // Lower-priority ru-direct extension.
		"2.19.181.43":   true,  // Both ru-country and ru-proxy: country wins.
		"104.28.21.170": false, // ru-proxy.
		"104.28.21.171": true,  // Adjacent ru-country exception.
		"8.8.8.8":       false, "1.1.1.1": false,
	}
	seen := map[string]bool{}
	var previous netip.Prefix
	for _, line := range lines {
		current, err := netip.ParsePrefix(line)
		if err != nil || !current.Addr().Is4() || current != current.Masked() || current.Bits() == 0 {
			t.Fatalf("invalid IPv4 prefix %q", line)
		}
		if previous.IsValid() {
			if !previous.Addr().Less(current.Addr()) || previous.Overlaps(current) {
				t.Fatalf("not disjoint and ordered: %s %s", previous, current)
			}
			if previous.Bits() == current.Bits() && netip.PrefixFrom(previous.Addr(), previous.Bits()-1).Contains(current.Addr()) {
				t.Fatalf("mergeable siblings: %s %s", previous, current)
			}
		}
		for address := range checks {
			if current.Contains(netip.MustParseAddr(address)) {
				seen[address] = true
			}
		}
		previous = current
	}
	for address, want := range checks {
		if seen[address] != want {
			t.Errorf("direct(%s) got %t, want %t", address, seen[address], want)
		}
	}
}

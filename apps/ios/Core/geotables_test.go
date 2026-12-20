//go:build !tunnel

package mobilejson

import (
	"bytes"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"net"
	"testing"

	g "github.com/xtls/xray-core/common/geodata"
	"google.golang.org/protobuf/encoding/protowire"
	"google.golang.org/protobuf/proto"
)

func TestGeoTables(t *testing.T) {
	t.Run("CompactGeoPackage", testCompactGeoPackage)
	t.Run("CompactIPv6", testCompactIPv6)
	t.Run("PlainRows", testPlainGeoRows)
	ips, sites := new(g.GeoIPList), new(g.GeoSiteList)
	for _, name := range []string{"RU-DIRECT", "RU-PROXY", "PRIVATE", "RU-COUNTRY"} {
		block := &g.GeoIP{Code: name}
		for i := 0; i < 100; i++ {
			block.Cidr = append(block.Cidr, &g.CIDR{Ip: []byte{10, byte(i), 0, 1}, Prefix: 16})
		}
		ips.Entry = append(ips.Entry, block)
		if name == "RU-COUNTRY" {
			continue
		}
		group := &g.GeoSite{Code: name}
		for i := 0; i < 1000; i++ {
			group.Domain = append(group.Domain, &g.Domain{Type: g.Domain_Domain, Value: fmt.Sprintf("s%d.example", i)})
		}
		group.Domain[1].Type = g.Domain_Full
		group.Domain[2].Type = g.Domain_Regex
		group.Domain[3].Value = "a<>&\\\"\u2028\u2029тест"
		group.Domain[3].Type = g.Domain_Substr
		group.Domain[4].Value = "a<>&\\\"\u2028\u2029тест"
		group.Domain[5].Attribute = []*g.Domain_Attribute{{Key: "extra"}}
		group.Domain[6].Value = "UPPER-CASE_6.example"
		sites.Entry = append(sites.Entry, group)
	}
	encode := func(m proto.Message) []byte {
		b, e := proto.Marshal(m)
		if e != nil {
			t.Fatal(e)
		}
		return b
	}
	a, b := encode(ips), encode(sites)
	raw, err := GeoTables(a, b)
	if err != nil {
		t.Fatal(err)
	}
	var tables map[string]map[string][]string
	if err = json.Unmarshal(raw, &tables); err != nil {
		t.Fatal(err)
	}
	rules := tables["domain"]["ru-proxy"]
	if len(rules) != 1000 || rules[0] != "domain:s0.example" || rules[1] != "full:s1.example" || rules[2] != "regexp:s2.example" || tables["ip"]["ru-country"][0] != "10.0.0.0/16" {
		t.Fatal("incorrect routing data")
	}
	if rules[3] != "keyword:"+sites.Entry[1].Domain[3].Value {
		t.Fatal("domain string changed")
	}
	if rules[4] != "domain:"+sites.Entry[1].Domain[4].Value || rules[5] != "domain:s5.example" || rules[6] != "domain:UPPER-CASE_6.example" {
		t.Fatal("escaped name, domain attribute or letter case changed")
	}
	if expected, err := json.Marshal(tables); err != nil || !bytes.Equal(raw, expected) {
		t.Fatal("JSON order or escaping changed")
	}

	// Protobuf permits an entry's code to follow its rows. Extra groups
	// are ignored semantically, but malformed nested messages still fail.
	group := func(body []byte) []byte {
		return protowire.AppendBytes(protowire.AppendTag(nil, 1, protowire.BytesType), body)
	}
	var reordered []byte
	for i := len(ips.Entry) - 1; i >= 0; i-- {
		entry := ips.Entry[i]
		rows := encode(&g.GeoIP{Cidr: entry.Cidr})
		meta := encode(&g.GeoIP{Code: entry.Code})
		reordered = append(reordered, group(append(rows, meta...))...)
	}
	extra := encode(&g.GeoSite{Code: "other", Domain: []*g.Domain{{Type: g.Domain_Regex, Value: "["}}})
	withExtra := append(bytes.Clone(b), group(extra)...)
	if got, err := GeoTables(reordered, withExtra); err != nil || !bytes.Equal(got, raw) {
		t.Fatal("reordered metadata or ignored groups changed the result")
	}
	broken := encode(&g.GeoSite{Code: "other"})
	broken = protowire.AppendBytes(protowire.AppendTag(broken, 2, protowire.BytesType), []byte{0xff})
	duplicate := append(bytes.Clone(a), group(encode(ips.Entry[0]))...)
	ips.Entry[0].ReverseMatch = true
	reverse := encode(ips)
	ips.Entry[0].ReverseMatch = false
	ips.Entry[0].Cidr[0].Prefix = 33
	prefixOverflow := encode(ips)
	ips.Entry[0].Cidr[0].Prefix = 0
	sites.Entry[0].Domain[2].Value = "["
	for _, pair := range [][2][]byte{
		{nil, b}, {a, b[:10]}, {encode(ips), b}, {a, encode(sites)}, {a, encode(&g.GeoSiteList{Entry: sites.Entry[1:]})},
		{a, append(bytes.Clone(b), group(broken)...)}, {duplicate, b}, {reverse, b}, {prefixOverflow, b},
	} {
		if _, err := GeoTables(pair[0], pair[1]); err == nil {
			t.Fatal("accepted invalid update")
		}
	}
}

func testPlainGeoRows(t *testing.T) {
	encode := func(m proto.Message) []byte {
		b, err := proto.Marshal(m)
		if err != nil {
			t.Fatal(err)
		}
		return b
	}
	for kind, want := range map[g.Domain_Type]string{g.Domain_Domain: "domain:", g.Domain_Full: "full:"} {
		entry := &g.Domain{Type: kind, Value: "A-b_1.example"}
		wire := encode(entry)
		name, prefix, ok := plainGeoDomain(wire)
		if !ok || string(name) != entry.Value || prefix != want {
			t.Fatal("plain domain disagrees with protobuf")
		}
		for i := range wire {
			if _, _, ok := plainGeoDomain(wire[:i]); ok {
				t.Fatal("accepted truncated domain")
			}
		}
		for _, bad := range [][]byte{
			append(bytes.Clone(wire), wire...),
			append(bytes.Clone(wire), 0x1a, 1, 0xff),
			encode(&g.Domain{Type: kind, Value: "bad\nname"}),
			encode(&g.Domain{Type: kind, Value: string(bytes.Repeat([]byte{'a'}, 4097))}),
			{8, byte(kind), 18, 1, 0xff},
		} {
			if _, _, ok := plainGeoDomain(bad); ok {
				t.Fatal("complex or invalid domain bypassed full decoder")
			}
		}
	}
	for _, entry := range []*g.CIDR{{Ip: []byte{10, 0, 0, 1}, Prefix: 32}, {Ip: net.ParseIP("2001:db8::1"), Prefix: 128}} {
		wire := encode(entry)
		ip, prefix, ok := plainGeoCIDR(wire)
		if !ok || !bytes.Equal(ip, entry.Ip) || prefix != entry.Prefix {
			t.Fatal("plain CIDR disagrees with protobuf")
		}
		for i := range wire {
			if _, _, ok := plainGeoCIDR(wire[:i]); ok {
				t.Fatal("accepted truncated CIDR")
			}
		}
		if _, _, ok := plainGeoCIDR(append(bytes.Clone(wire), wire...)); ok {
			t.Fatal("duplicate CIDR bypassed full decoder")
		}
	}
}

func testCompactIPv6(t *testing.T) {
	blob, err := g.CompileCompactGeoFromJSON([]byte(`{"ip":{
		"single":["ffff:ffff:ffff:ffff::/64","2001:db8:0:1::/64","::/64"],
		"mixed":["2001:db8:0:1::/64","2001:db8:0:4::/63","2001:db8:0:7:8000::/65","2001:db8:0:8::/65"],
		"empty":[]
	}}`))
	if err != nil {
		t.Fatal(err)
	}
	geo, err := g.LoadCompactGeo(blob)
	if err != nil {
		t.Fatal(err)
	}
	clear(blob) // Loaded ranges must survive release of the source buffer.
	for _, tc := range []struct {
		group string
		addr  string
		want  bool
	}{
		{"single", "::", true},
		{"single", "2001:db8::ffff:ffff:ffff:ffff", false},
		{"single", "2001:db8:0:1::", true},
		{"single", "2001:db8:0:1:ffff:ffff:ffff:ffff", true},
		{"single", "2001:db8:0:2::", false},
		{"single", "ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", true},
		{"mixed", "2001:db8:0:1::1", true},
		{"mixed", "2001:db8:0:3:ffff:ffff:ffff:ffff", false},
		{"mixed", "2001:db8:0:4::", true},
		{"mixed", "2001:db8:0:5:ffff:ffff:ffff:ffff", true},
		{"mixed", "2001:db8:0:6::", false},
		{"mixed", "2001:db8:0:7:7fff:ffff:ffff:ffff", false},
		{"mixed", "2001:db8:0:7:8000::", true},
		{"mixed", "2001:db8:0:8:7fff:ffff:ffff:ffff", true},
		{"mixed", "2001:db8:0:8:8000::", false},
		{"empty", "2001:db8:0:1::1", false},
	} {
		if got := geo.IPs[tc.group].MatchIP(net.ParseIP(tc.addr)); got != tc.want {
			t.Errorf("%s IP %q matched=%t, want %t", tc.group, tc.addr, got, tc.want)
		}
	}

	// Validation must catch overlap even across different storage classes.
	bad, err := g.CompileCompactGeoFromJSON([]byte(`{"ip":{"x":["2001:db8:0:1::/64","2001:db8:0:4::/63"]}}`))
	if err != nil {
		t.Fatal(err)
	}
	ranges := bad[len(bad)-2*32:]
	copy(ranges[32:40], ranges[:8]) // Repeat the first start high word.
	if _, err := g.InspectCompactGeo(bad); err == nil {
		t.Error("inspect accepted overlapping IPv6 ranges")
	}
	if _, err := g.LoadCompactGeo(bad); err == nil {
		t.Error("load accepted overlapping IPv6 ranges")
	}
}

func testCompactGeoPackage(t *testing.T) {
	resources := []byte(`{
		"domain":{"PUBLIC":["domain:Test.ru","domain:TEST.RU","full:foo.org","keyword:AbC","regexp:^a[0-9]+$","regexp:[",null]},
		"ip":{"RU-COUNTRY":["10.0.0.5\/24","10.0.1.0/24","2001:db8:0:1::\/64","2001:db8:0:2::/64","2001:db8:0:4::/65","2001:db8:0:5::1"]}
	}`)
	// The original compiler's output is deterministic for one group per kind.
	blob, err := g.CompileCompactGeoFromJSON(resources)
	if err != nil {
		t.Fatal(err)
	}
	if fmt.Sprintf("%x", sha256.Sum256(blob)) != "1c6fd5917bd6c910dce79a272517cd1d1b5cb7616249ad7469070ca6406a5d74" {
		t.Fatal("incompatible iDrugGeo2 encoding")
	}
	cfg := []byte(`{"routing":{"rules":[{"type":"field","ip":["geoip:ru"],"domain":["geosite:public"],"outboundTag":"direct"}]}}`)
	previous := g.ActiveCompactGeo.Load()
	cold, err := CompilePackage(cfg, resources)
	if err != nil {
		t.Fatal(err)
	}
	warm, err := CompilePackage(cfg, blob)
	if err != nil {
		t.Fatal(err)
	}
	offset := len(pkg2Prefix) + 4
	if !bytes.Equal(cold, warm) || !bytes.HasPrefix(cold, []byte(pkg2Prefix)) {
		t.Fatal("cached and cold pkg2 packages differ")
	}
	pbLen := int(binary.LittleEndian.Uint32(cold[len(pkg2Prefix):]))
	if pbLen <= 0 || offset+pbLen > len(cold) || !bytes.Equal(cold[offset+pbLen:], blob) {
		t.Fatal("pkg2 layout or trailing iDrugGeo2 mismatch")
	}
	if _, err := CompilePackage([]byte("{"), blob); err == nil || g.ActiveCompactGeo.Load() != previous {
		t.Fatal("invalid configuration accepted or temporary geo state leaked")
	}
	for i := 0; i < len(blob); i++ {
		if _, err := CompilePackage(cfg, blob[:i]); err == nil {
			t.Fatalf("accepted truncated cache at byte %d", i)
		}
	}
	invalid := bytes.Clone(blob)
	binary.LittleEndian.PutUint64(invalid[len(invalid)-8:], 0) // Last IPv6 range ends before its start.
	for _, bad := range [][]byte{invalid, append(bytes.Clone(blob), 1), []byte(`{"ip":{"ru":[42]}}`), []byte(`{"domain":{"a":{}}}`)} {
		if _, err := CompilePackage(cfg, bad); err == nil {
			t.Fatal("accepted invalid geo input")
		}
	}
	geo, err := g.LoadCompactGeo(blob)
	if err != nil {
		t.Fatal(err)
	}
	clear(blob) // Swift releases the source buffer after DrugStart returns.
	if !bytes.Equal(cold, warm) {
		t.Fatal("package retained input bytes")
	}
	domains := geo.Domains["public"]
	for name, want := range map[string]bool{
		"child.TEST.ru.": true, "FOO.ORG": true, "child.foo.org": false,
		"xabc.local": true, "a42": true, "notest.ru": false,
	} {
		if got := domains.Match(name); got != want {
			t.Errorf("domain %q matched=%t, want %t", name, got, want)
		}
	}
	ips := geo.IPs["ru-country"]
	for addr, want := range map[string]bool{
		"10.0.0.0": true, "10.0.1.255": true, "10.0.2.0": false,
		"2001:db8::ffff:ffff:ffff:ffff": false, "2001:db8:0:1::": true,
		"2001:db8:0:2:ffff:ffff:ffff:ffff": true, "2001:db8:0:3::": false,
		"2001:db8:0:4:7fff:ffff:ffff:ffff": true, "2001:db8:0:4:8000::": false,
		"2001:db8:0:5::": false, "2001:db8:0:5::1": true, "2001:db8:0:5::2": false,
	} {
		if got := ips.MatchIP(net.ParseIP(addr)); got != want {
			t.Errorf("IP %q matched=%t, want %t", addr, got, want)
		}
	}
}

// Synthetic data only. Include extraction and JSON generation, but keep
// protobuf fixture construction and file IO outside the measured operation.
func BenchmarkGeoTables(b *testing.B) {
	var sites g.GeoSiteList
	for _, name := range []string{"private", "ru-direct", "ru-proxy"} {
		group := &g.GeoSite{Code: name}
		for i := range 20000 {
			group.Domain = append(group.Domain, &g.Domain{Type: g.Domain_Domain, Value: fmt.Sprintf("s%d.example", i)})
		}
		sites.Entry = append(sites.Entry, group)
	}
	var ips g.GeoIPList
	for _, name := range []string{"private", "ru-country", "ru-direct", "ru-proxy"} {
		group := &g.GeoIP{Code: name}
		for i := range 7500 {
			group.Cidr = append(group.Cidr, &g.CIDR{Ip: []byte{10, byte(i >> 8), byte(i), 0}, Prefix: 24})
		}
		ips.Entry = append(ips.Entry, group)
	}
	wireIP, err := proto.Marshal(&ips)
	if err != nil {
		b.Fatal(err)
	}
	wireSite, err := proto.Marshal(&sites)
	if err != nil {
		b.Fatal(err)
	}
	b.ReportAllocs()
	for b.Loop() {
		if _, err := GeoTables(wireIP, wireSite); err != nil {
			b.Fatal(err)
		}
	}
}

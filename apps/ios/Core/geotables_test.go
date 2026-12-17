package mobilejson

import (
	"encoding/json"
	"fmt"
	"testing"

	g "github.com/xtls/xray-core/common/geodata"
	"google.golang.org/protobuf/proto"
)

func TestGeoTables(t *testing.T) {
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
	ips.Entry[0].Cidr[0].Prefix = 0
	sites.Entry[0].Domain[2].Value = "["
	for _, pair := range [][2][]byte{{nil, b}, {a, b[:10]}, {encode(ips), b}, {a, encode(sites)}, {a, encode(&g.GeoSiteList{Entry: sites.Entry[1:]})}} {
		if _, err := GeoTables(pair[0], pair[1]); err == nil {
			t.Fatal("accepted invalid update")
		}
	}
}

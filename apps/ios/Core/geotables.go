package mobilejson

import (
	"encoding/json"
	"errors"
	"github.com/xtls/xray-core/common/geodata"
	"google.golang.org/protobuf/proto"
	"net/netip"
	"regexp"
	"strings"
)

// Decode the two iDrug assets together in the host app. The extension only
// receives the compiled Xray configuration, never the download or its parser.
func GeoTables(ipData, siteData []byte) ([]byte, error) {
	invalid := errors.New("invalid iDrug routing assets")
	if len(ipData) == 0 || len(siteData) == 0 || len(ipData)+len(siteData) > 8<<20 {
		return nil, invalid
	}
	var ips geodata.GeoIPList
	var sites geodata.GeoSiteList
	if proto.Unmarshal(ipData, &ips) != nil || proto.Unmarshal(siteData, &sites) != nil {
		return nil, invalid
	}
	ip, domain := map[string][]string{}, map[string][]string{}
	total := 0
	for _, g := range ips.Entry {
		name := strings.ToLower(g.Code)
		switch name {
		case "private", "ru-country", "ru-direct", "ru-proxy":
		default:
			continue
		}
		total += len(g.Cidr)
		if g.ReverseMatch || len(g.Cidr) == 0 || ip[name] != nil || total > 150000 {
			return nil, invalid
		}
		rows := make([]string, 0, len(g.Cidr))
		for _, c := range g.Cidr {
			a, ok := netip.AddrFromSlice(c.Ip)
			if !ok || c.Prefix == 0 || int(c.Prefix) > a.BitLen() {
				return nil, invalid
			}
			rows = append(rows, netip.PrefixFrom(a, int(c.Prefix)).Masked().String())
		}
		ip[name] = rows
	}
	for _, g := range sites.Entry {
		name := strings.ToLower(g.Code)
		switch name {
		case "private", "ru-direct", "ru-proxy":
		default:
			continue
		}
		total += len(g.Domain)
		if len(g.Domain) == 0 || domain[name] != nil || total > 150000 {
			return nil, invalid
		}
		rows := make([]string, 0, len(g.Domain))
		for _, d := range g.Domain {
			v := d.Value
			if len(v) == 0 || len(v) > 4096 || strings.ContainsAny(v, "\r\n\x00") {
				return nil, invalid
			}
			var prefix string
			switch d.Type {
			case geodata.Domain_Substr:
				prefix = "keyword:"
			case geodata.Domain_Domain:
				prefix = "domain:"
			case geodata.Domain_Full:
				prefix = "full:"
			case geodata.Domain_Regex:
				if _, err := regexp.Compile(v); err != nil {
					return nil, invalid
				}
				prefix = "regexp:"
			default:
				return nil, invalid
			}
			rows = append(rows, prefix+v)
		}
		domain[name] = rows
	}
	if len(ip) != 4 || len(domain) != 3 || len(domain["ru-proxy"]) < 1000 || len(ip["ru-proxy"]) < 100 {
		return nil, invalid
	}
	return json.Marshal(map[string]map[string][]string{"domain": domain, "ip": ip})
}

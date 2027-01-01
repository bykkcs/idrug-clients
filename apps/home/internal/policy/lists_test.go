package policy

import (
	"encoding/json"
	"fmt"
	"slices"
	"strings"
	"testing"
)

func listFixture() Config {
	return Config{
		Default: "direct",
		Devices: map[string]string{phone: "block", tv: "direct"},
		Rules: []Rule{
			{"*", "manual.test", "block"},
			{"*", "global.office.test", "block"},
			{tv, "local.office.test", "vpn"},
			{"*", "music.youtube.com", "vpn"},
			{"*", "voice.telegram.org", "block"},
		},
		Services: []ServiceRule{
			{"*", "youtube", "block"}, {tv, "youtube", "direct"}, {tv, "telegram", "direct"},
		},
		Lists: []CustomList{
			{Name: "Дом", Domains: []string{"office.test", "cdn.manual.test", "googleapis.com", "telegram.org"}, Route: "vpn"},
			{Name: "Общие", Domains: []string{"cdn.office.test", "youtube.com"}, Route: "direct", Devices: map[string]string{phone: "direct"}},
			{Name: "Личные", Domains: []string{"office.test", "youtube.com", "t.me"}, Devices: map[string]string{tv: "block"}},
			{Name: "Видео", Domains: []string{"cdn.office.test", "img.local.office.test", "music.youtube.com"}, Devices: map[string]string{tv: "direct"}},
			{Name: "Архив", Domains: []string{"office.test", "unused.test"}},
			{Name: "Отключённые", Domains: []string{"offline.test"}, Devices: map[string]string{"02:00:00:00:00:FF": "vpn"}},
		},
	}
}

func TestListRoutingAndXray(t *testing.T) {
	c := listFixture()
	idx, err := NewIndex(c)
	if err != nil {
		t.Fatal(err)
	}
	// Callers may edit the input after the index has been published.
	clear(c.Lists[0].Domains)
	clear(c.Lists[2].Devices)
	clear(c.Lists)
	_, clients := xrayFixture()
	out, err := idx.CompileXray(clients)
	if err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		mac, domain string
		want        Decision
	}{
		{tablet, "doc.office.test", Decision{"vpn", "global-list", "office.test", ""}},
		{tablet, "cdn.office.test", Decision{"direct", "global-list", "cdn.office.test", ""}},
		{tablet, "notoffice.test", Decision{"direct", "default", "", ""}},
		{tablet, "global.office.test", Decision{"block", "global", "global.office.test", ""}},
		{tablet, "cdn.manual.test", Decision{"block", "global", "manual.test", ""}},
		{tablet, "youtubei.googleapis.com", Decision{"vpn", "global-list", "googleapis.com", ""}},
		{tablet, "youtube.com", Decision{"direct", "global-list", "youtube.com", ""}},
		{tablet, "music.youtube.com", Decision{"vpn", "global", "music.youtube.com", ""}},
		{tv, "office.test", Decision{"block", "list", "office.test", ""}},
		{tv, "global.office.test", Decision{"block", "list", "office.test", ""}},
		{tv, "img.cdn.office.test", Decision{"direct", "list", "cdn.office.test", ""}},
		{tv, "img.local.office.test", Decision{"vpn", "rule", "local.office.test", ""}},
		{tv, "music.youtube.com", Decision{"direct", "list", "music.youtube.com", ""}},
		{tv, "youtube.com", Decision{"block", "list", "youtube.com", ""}},
		{tv, "voice.telegram.org", Decision{"direct", "service", "telegram.org", "telegram"}},
		{tv, "youtubei.googleapis.com", Decision{"direct", "service", "youtubei.googleapis.com", "youtube"}},
		{tv, "unused.test", Decision{"direct", "device", "", ""}},
		{phone, "youtube.com", Decision{"block", "device", "", ""}},
	} {
		got, err := idx.Resolve(tc.mac, tc.domain)
		xray := strings.TrimPrefix(firstOutbound(out, "idrug-lan", clients[tc.mac], tc.domain), "idrug-")
		if err != nil || got != tc.want || xray != tc.want.Route {
			t.Errorf("%s %q got %v Xray=%s (%v) want %v", tc.mac, tc.domain, got, xray, err, tc.want)
		}
	}
	net, err := idx.ResolveNetwork("office.test")
	if err != nil || net != (Decision{"vpn", "global-list", "office.test", ""}) {
		t.Errorf("whole-home lookup: %v, %v", net, err)
	}
	for _, r := range out {
		if slices.Contains(r.Domain, "domain:unused.test") || slices.Contains(r.Domain, "domain:offline.test") {
			t.Fatal("inactive list exported")
		}
	}
}

func TestListSmartAndStableXray(t *testing.T) {
	_, clients := xrayFixture()
	for _, home := range []*Smart{nil, {Name: "Дом", Fallback: "block", Services: map[string]string{"youtube": "vpn", "telegram": "direct"}}} {
		c := Config{
			Default: "direct", Smart: home,
			Devices:  map[string]string{tv: "vpn"},
			Services: []ServiceRule{{"*", "youtube", "block"}, {tv, "telegram", "direct"}},
			Lists: []CustomList{
				{Name: "Дом", Domains: []string{"googleapis.com", "music.youtube.com", "other.test"}, Route: "smart"},
				{Name: "Выбор", Domains: []string{"telegram.org", "youtube.com"}, Devices: map[string]string{tv: "smart", phone: "direct"}},
				{Name: "Точный", Domains: []string{"img.telegram.org", "cdn.other.test"}, Route: "block", Devices: map[string]string{tv: "block"}},
			},
		}
		idx, err := NewIndex(c)
		if err != nil {
			t.Fatal(err)
		}
		out, err := idx.CompileXray(clients)
		if err != nil {
			t.Fatal(err)
		}
		wantHome := Decision{"smart", "global-list", "googleapis.com", ""}
		wantTV := Decision{"smart", "list", "telegram.org", ""}
		if home != nil {
			wantHome = Decision{"vpn", "smart-service", "youtubei.googleapis.com", "youtube"}
			wantTV = Decision{"direct", "smart-service", "telegram.org", "telegram"}
		}
		if d, e := idx.ResolveNetwork("youtubei.googleapis.com"); e != nil || d != wantHome {
			t.Fatal(d, e)
		}
		if d, e := idx.Resolve(tv, "telegram.org"); e != nil || d != wantTV {
			t.Fatal(d, e)
		}
		for mac, ip := range clients {
			for _, host := range []string{"", "youtube.com", "music.youtube.com", "youtubei.googleapis.com", "cdn.googleapis.com", "telegram.org", "img.telegram.org", "other.test", "cdn.other.test"} {
				d, err := idx.Resolve(mac, host)
				got := strings.TrimPrefix(firstOutbound(out, "idrug-lan", ip, host), "idrug-")
				if err != nil || d.Route != got {
					t.Fatalf("%s %q got %+v Xray=%s (%v)", mac, host, d, got, err)
				}
			}
		}
		slices.Reverse(c.Lists)
		slices.Reverse(c.Lists[0].Domains)
		after, err := CompileXray(c, clients)
		a, _ := json.Marshal(out)
		b, _ := json.Marshal(after)
		if err != nil || string(a) != string(b) {
			t.Fatal("unstable list export", err)
		}
	}
}

func TestRejectInvalidLists(t *testing.T) {
	reject := func(lists ...CustomList) {
		t.Helper()
		if idx, err := NewIndex(Config{Default: "direct", Lists: lists}); err == nil || idx != nil {
			t.Fatalf("accepted invalid list configuration: %+v", lists)
		}
	}
	base := CustomList{Name: "News", Domains: []string{"a.test"}}
	for _, name := range []string{"", " news", "news\n", strings.Repeat("я", 41)} {
		v := base
		v.Name = name
		reject(v)
	}
	for _, domains := range [][]string{nil, {}, {"a.test", "a.test"}, {"A.test"}, {"127.0.0.1"}, {"a.test."}, {"привет.рф"}, {"https://a.test"}} {
		v := base
		v.Domains = domains
		reject(v)
	}
	for _, devices := range []map[string]string{{"*": "vpn"}, {"aa:aa:aa:aa:aa:aa": "block"}, {tv: ""}, {tv: "unknown"}} {
		v := base
		v.Devices = devices
		reject(v)
	}
	bad := base
	bad.Route = "invalid"
	reject(bad)
	reject(base, CustomList{Name: "News", Domains: []string{"b.test"}})
	for _, route := range []string{"vpn", "direct", "smart"} {
		a, b := base, base
		b.Name = "Other"
		a.Route, b.Route = "vpn", route
		reject(a, b)
		a.Route, b.Route = "", ""
		a.Devices, b.Devices = map[string]string{tv: "vpn"}, map[string]string{phone: "block", tv: route}
		reject(a, b)
	}
}

func TestListBudgetAndSharedIndex(t *testing.T) {
	clients := make(map[string]string)
	devices := make(map[string]string)
	for i := 0; i < 256; i++ {
		mac := fmt.Sprintf("02:00:00:00:00:%02X", i)
		devices[mac] = "vpn"
		clients[mac] = fmt.Sprintf("192.168.%d.%d", i/128+1, i%128+1)
	}
	c := Config{Default: "direct", Rules: []Rule{{"*", "extra.test", "block"}}}
	for i := 0; i < 64; i++ {
		list := CustomList{Name: fmt.Sprintf("Список %d", i), Devices: devices}
		for j := 0; j < 32; j++ {
			list.Domains = append(list.Domains, fmt.Sprintf("s%d-%d.test", i, j))
		}
		c.Lists = append(c.Lists, list)
	}
	idx, err := NewIndex(c)
	if err != nil {
		t.Fatal(err)
	}
	// Even the top bit must select a valid route without allocating any
	// copies of the 2048 domains for the 256 assigned devices.
	if len(idx.listDomains) != 2048 {
		t.Fatal("unexpected list index size")
	}
	for mac := range clients {
		if idx.scopes[mac] != idx.scopes[tv] {
			t.Fatal("identical list bindings were duplicated")
		}
	}
	if a := testing.AllocsPerRun(100, func() {
		if d, e := idx.Resolve(tv, "cdn.s63-31.test"); e != nil || d != (Decision{"vpn", "list", "s63-31.test", ""}) {
			t.Fatal(d, e)
		}
	}); a != 0 {
		t.Fatalf("indexed list lookup allocated %v times", a)
	}
	fields, err := idx.CompileXray(clients)
	if err != nil || len(fields) != 3 || len(fields[1].SourceIP) != 256 || len(fields[1].Domain) != 2048 {
		t.Fatalf("unexpected export of shared list: %d fields (%v)", len(fields), err)
	}
	c.Lists[0].Domains = append(c.Lists[0].Domains, "extra.test")
	if Validate(c) == nil {
		t.Fatal("accepted over 2048 domains")
	}
	c.Lists[0].Domains = c.Lists[0].Domains[:31]
	c.Lists = append(c.Lists, CustomList{Name: "Ещё", Domains: []string{"x.test"}})
	if Validate(c) == nil {
		t.Fatal("accepted over 64 lists")
	}
	c.Lists = c.Lists[:64]
	devices["02:00:00:00:01:00"] = "direct"
	if Validate(c) == nil {
		t.Fatal("accepted over 256 devices")
	}
}

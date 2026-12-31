package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"idrug.local/router/internal/policy"
)

const proposal = `{"version":1,"config":{"default":"direct","devices":{},"rules":[{"device":"*","domain":"example.org","route":"vpn"}]}}`

func handler(t *testing.T, o options) http.Handler {
	t.Helper()
	h, err := newHandler(o)
	if err != nil {
		t.Fatal(err)
	}
	return h
}

func request(h http.Handler, method, path, body string) *httptest.ResponseRecorder {
	r := httptest.NewRequest(method, "http://127.0.0.1:9078"+path, strings.NewReader(body))
	r.Header.Set("Content-Type", "application/json; charset=utf-8")
	r.Header.Set("Origin", "http://127.0.0.1:9078")
	r.Header.Set("Sec-Fetch-Site", "same-origin")
	w := httptest.NewRecorder()
	h.ServeHTTP(w, r)
	return w
}

func check(t *testing.T, h http.Handler, method, path, body string, status int) string {
	t.Helper()
	w := request(h, method, path, body)
	if w.Code != status {
		t.Fatalf("%s %s: got %d %q, want %d", method, path, w.Code, w.Body.String(), status)
	}
	if status >= 400 {
		var problem struct {
			Error string `json:"error"`
		}
		if json.Unmarshal(w.Body.Bytes(), &problem) != nil || problem.Error == "" {
			t.Fatalf("missing error in %q", w.Body)
		}
	}
	return strings.TrimSpace(w.Body.String())
}

func TestSmartSitesEndpoint(t *testing.T) {
	const path = "/api/v1/smart-sites.txt"
	h := handler(t, options{port: 9078})
	w := request(h, "GET", path, "")
	if w.Code != 200 || w.Header().Get("Content-Type") != "text/plain; charset=utf-8" ||
		w.Header().Get("Cache-Control") != "no-store" || w.Body.String() != policy.SmartSites() {
		t.Fatalf("incorrect smart sites response: %d %v (%d bytes)", w.Code, w.Header(), w.Body.Len())
	}
	check(t, h, "PUT", path, "", 405)
	h = handler(t, testLAN(t))
	r := httptest.NewRequest("GET", "https://192.168.3.1:9443"+path, nil)
	r.RemoteAddr = "192.168.3.9:31123"
	w = httptest.NewRecorder()
	h.ServeHTTP(w, r)
	if w.Code != 401 {
		t.Fatalf("unauthenticated LAN access returned %d", w.Code)
	}
}

func TestPlanAPI(t *testing.T) {
	o := options{port: 9078, state: filepath.Join(t.TempDir(), "state.json")}
	h := handler(t, o)
	if got := check(t, h, "GET", "/api/v1/snapshot", "", 200); !strings.Contains(got, `"demo":true`) || !strings.Contains(got, `"mac":"02:1D:00:00:00:12"`) {
		t.Fatal(got)
	}
	fragment := check(t, h, "GET", "/api/v1/xray-preview", "", 200)
	for _, match := range []string{"idrug-lan", "idrug-vpn", "domain:youtube.com", "192.168.1.23", `"version":1`} {
		if !strings.Contains(fragment, match) {
			t.Fatal(fragment)
		}
	}
	initial := check(t, h, "GET", "/api/v1/plan", "", 200)
	if !strings.Contains(initial, `"version":1`) || !strings.Contains(initial, `"rules":[]`) || !strings.Contains(initial, `"devices":{}`) || strings.Contains(initial, `"lists":`) {
		t.Fatal(initial)
	}
	p := check(t, h, "PUT", "/api/v1/plan", proposal, 200)
	if p != strings.Replace(proposal, `"version":1`, `"version":2`, 1) {
		t.Fatal(p)
	}
	check(t, h, "PUT", "/api/v1/plan", proposal, 409)
	check(t, h, "POST", "/api/v1/resolve", `{"version":1,"device":"02:00:00:00:00:01","domain":""}`, 409)
	if got := check(t, h, "POST", "/api/v1/resolve", `{"version":2,"device":"02:00:00:00:00:01","domain":"cdn.example.org"}`, 200); got != `{"route":"vpn","source":"global","domain":"example.org"}` {
		t.Fatal(got)
	}
	if got := check(t, h, "POST", "/api/v1/resolve", `{"version":2,"device":"02:00:00:00:00:01","domain":""}`, 200); got != `{"route":"direct","source":"default"}` {
		t.Fatal(got)
	}
	if got := check(t, handler(t, o), "GET", "/api/v1/plan", "", 200); got != p {
		t.Fatalf("plan after restart: %s", got)
	}
	info, err := os.Stat(o.state)
	if err != nil || info.Mode().Perm() != 0600 {
		t.Fatalf("%v %v", info, err)
	}
	o.iface = "wan"
	if _, err := newHandler(o); err == nil {
		t.Fatal("demo plan accepted in openwrt mode")
	}
}

func TestOpenWrtAPI(t *testing.T) {
	dir := t.TempDir()
	o := options{port: 9078, iface: "eth0.2", leases: filepath.Join(dir, "leases"), netdev: filepath.Join(dir, "netdev")}
	h := handler(t, o)
	partial := func(wanMissing bool, rx, tx int) {
		t.Helper()
		raw := check(t, h, "GET", "/api/v1/snapshot", "", 200)
		var snap struct {
			Clients                 []json.RawMessage
			System                  *struct{ PanelVersion string }
			RXBytes, TXBytes        int
			MissingDHCP, MissingWAN bool
		}
		if err := json.Unmarshal([]byte(raw), &snap); err != nil || snap.Clients == nil || len(snap.Clients) != 0 ||
			snap.System == nil || snap.System.PanelVersion != panelVersion || !snap.MissingDHCP || snap.MissingWAN != wanMissing || snap.RXBytes != rx || snap.TXBytes != tx {
			t.Fatalf("partial snapshot: %s (%v)", raw, err)
		}
		check(t, h, "GET", "/api/v1/xray-preview", "", 503)
	}
	partial(true, 0, 0)
	if err := os.WriteFile(o.netdev, []byte(" eth0.2: 100 0 0 0 0 0 0 0 40 0 0 0 0 0 0 0\n"), 0600); err != nil {
		t.Fatal(err)
	}
	partial(false, 100, 40)
	if err := os.WriteFile(o.leases, nil, 0600); err != nil {
		t.Fatal(err)
	}
	if got := check(t, h, "GET", "/api/v1/snapshot", "", 200); !strings.Contains(got, `"clients":[]`) || strings.Contains(got, "missingDHCP") || strings.Contains(got, "missingWAN") {
		t.Fatal(got)
	}
	if got := check(t, h, "GET", "/api/v1/xray-preview", "", 200); !strings.Contains(got, `"rules":[]`) {
		t.Fatal(got)
	}
	if err := os.WriteFile(o.leases, []byte("0 02:ab:cd:ef:00:11 10.1.1.8 Studio *\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if got := check(t, h, "GET", "/api/v1/snapshot", "", 200); !strings.HasPrefix(got, `{"demo":false,"iface":"eth0.2","clients":[{"mac":"02:AB:CD:EF:00:11","ip":"10.1.1.8","name":"Studio"}],"clientTraffic":"unavailable","rxBytes":100,"txBytes":40,"system":{`) {
		t.Fatal(got)
	}
	sameJSON(t, check(t, h, "POST", "/api/v1/resolve", `{"version":1,"device":"*","domain":"youtube.com"}`, 200),
		`{"route":"vpn","source":"smart-service","service":"youtube","domain":"youtube.com"}`)
	sameJSON(t, check(t, h, "POST", "/api/v1/resolve", `{"version":1,"device":"02:AB:CD:EF:00:11","domain":"unknown-overseas-160.org"}`, 200),
		`{"route":"vpn","source":"smart-default"}`)
	sameJSON(t, check(t, h, "POST", "/api/v1/resolve", `{"version":1,"device":"*","domain":"other.ru"}`, 200),
		`{"route":"direct","source":"smart-default"}`)
	preview := check(t, h, "GET", "/api/v1/xray-preview", "", 200)
	if !strings.Contains(preview, "ext:idrug-smart.dat:blocked") || strings.Contains(preview, `"outboundTag":"idrug-smart"`) {
		t.Fatal("expected concrete routing for the built-in set on first boot")
	}
}

func TestFailureLeavesPlanIntact(t *testing.T) {
	o := options{port: 9078, state: filepath.Join(t.TempDir(), "missing", "state.json")}
	h := handler(t, o)
	before := check(t, h, "GET", "/api/v1/plan", "", 200)
	for _, body := range []string{"null", "{}", proposal + " {}", proposal + "!", proposal + strings.Repeat(" ", maxJSON),
		strings.Replace(proposal, `"vpn"`, `"???"`, 1),
		strings.Replace(proposal, `"devices":{}`, `"devices":null`, 1),
		strings.Replace(proposal, `"route"`, `"extra":1,"route"`, 1),
	} {
		check(t, h, "PUT", "/api/v1/plan", body, 400)
	}
	check(t, h, "PUT", "/api/v1/plan", proposal, 503)
	check(t, h, "POST", "/api/v1/resolve", `{"version":1,"device":"bad","domain":""}`, 400)
	check(t, h, "POST", "/api/v1/resolve", `{"version":1,"device":"02:00:00:00:00:01"}`, 400)
	check(t, h, "DELETE", "/api/v1/plan", "", 405)
	check(t, h, "GET", "/api/v1/foo", "", 404)
	if got := check(t, h, "GET", "/api/v1/plan", "", 200); got != before {
		t.Fatal("failed request changed plan")
	}
	o.state = filepath.Join(t.TempDir(), "corrupt.json")
	if err := os.WriteFile(o.state, []byte("invalid"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := newHandler(o); err == nil {
		t.Fatal("broken plan file silently accepted")
	}
}

func TestOptimisticSave(t *testing.T) {
	h := handler(t, options{port: 9078})
	codes := make(chan int, 8)
	for i := 0; i < cap(codes); i++ {
		go func() { codes <- request(h, "PUT", "/api/v1/plan", proposal).Code }()
	}
	counts := map[int]int{}
	for i := 0; i < cap(codes); i++ {
		counts[<-codes]++
	}
	if counts[200] != 1 || counts[409] != 7 {
		t.Fatalf("save results %v", counts)
	}
}

func TestLocalOnly(t *testing.T) {
	h := handler(t, options{port: 9078})
	for _, tc := range []struct {
		host, origin, site string
		want               int
	}{
		{"localhost:9078", "", "", 200},
		{"localhost:9078", "http://localhost:9078", "same-origin", 200},
		{"localhost:9078", "http://127.0.0.1:9078", "same-site", 403},
		{"localhost:9078", "http://localhost:9999", "", 403},
		{"127.0.0.1:9078", "null", "", 403},
		{"localhost:9078", "", "cross-site", 403},
		{"localhost:9079", "", "", 403},
		{"example.org:9078", "", "", 403},
	} {
		r := httptest.NewRequest("GET", "http://"+tc.host+"/demo.json", nil)
		if tc.origin != "" {
			r.Header.Set("Origin", tc.origin)
		}
		r.Header.Set("Sec-Fetch-Site", tc.site)
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		if w.Code != tc.want || !strings.Contains(w.Header().Get("Content-Security-Policy"), "frame-ancestors 'none'") {
			t.Fatalf("%+v: %d %v", tc, w.Code, w.Header())
		}
	}
	r := httptest.NewRequest("PUT", "http://localhost:9078/api/v1/plan", strings.NewReader(proposal))
	w := httptest.NewRecorder()
	h.ServeHTTP(w, r)
	if w.Code != 415 {
		t.Fatal("accepted incorrect content type")
	}
}

func TestLinkNavigation(t *testing.T) {
	h := handler(t, options{port: 9078})
	for path, want := range map[string]int{"/": 200, "/api/v1/snapshot": 403, "/api/v1/plan": 403} {
		r := httptest.NewRequest("GET", "http://localhost:9078"+path, nil)
		r.Header.Set("Sec-Fetch-Site", "cross-site")
		r.Header.Set("Sec-Fetch-Mode", "navigate")
		r.Header.Set("Sec-Fetch-Dest", "document")
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		if w.Code != want {
			t.Errorf("%s returned %d, want %d", path, w.Code, want)
		}
	}
}

func TestServicePlanAtomicIndex(t *testing.T) {
	o := options{port: 9078, state: filepath.Join(t.TempDir(), "state.json")}
	h := handler(t, o)
	const endpoint = "/api/v1/services"
	catalog := check(t, h, "GET", endpoint, "", 200)
	if !json.Valid([]byte(catalog)) || !strings.Contains(catalog, "googlevideo.com") {
		t.Fatal(catalog)
	}
	check(t, h, "PUT", endpoint, proposal, 405)
	const p = `{"version":1,"config":{"default":"direct","devices":{},"rules":[],"services":[{"device":"*","service":"youtube","route":"block"}]}}`
	const query = `{"version":2,"device":"02:00:00:00:00:01","domain":"v.googlevideo.com"}`
	check(t, h, "PUT", "/api/v1/plan", p, 200)
	check(t, h, "PUT", "/api/v1/plan", proposal, 409)
	check(t, h, "PUT", "/api/v1/plan", strings.Replace(p, "youtube", "invalid", 1), 400)
	check(t, h, "POST", "/api/v1/resolve", strings.Replace(query, "2,", "1,", 1), 409)
	for _, server := range []http.Handler{h, handler(t, o)} {
		got := check(t, server, "POST", "/api/v1/resolve", query, 200)
		if !strings.Contains(got, `"service":"youtube"`) || !strings.Contains(got, `"route":"block"`) {
			t.Fatal(got)
		}
	}
	saved, err := os.ReadFile(o.state)
	if err != nil || strings.Contains(string(saved), "googlevideo.com") {
		t.Fatal("expected reference to catalog only", err)
	}
	check(t, h, "PUT", "/api/v1/plan", strings.Replace(proposal, "1,", "2,", 1), 200)
	got := check(t, h, "POST", "/api/v1/resolve", strings.Replace(query, "2,", "3,", 1), 200)
	if got != `{"route":"direct","source":"default"}` {
		t.Fatal(got)
	}
}

func TestNoopSaveRetainsFileAndRevision(t *testing.T) {
	o := options{port: 9078, state: filepath.Join(t.TempDir(), "state.json")}
	h := handler(t, o)
	written := check(t, h, "PUT", "/api/v1/plan", proposal, 200)
	before, err := os.Stat(o.state)
	if err != nil {
		t.Fatal(err)
	}
	if got := check(t, h, "PUT", "/api/v1/plan", written, 200); got != written {
		t.Fatal(got)
	}
	after, err := os.Stat(o.state)
	if err != nil || !os.SameFile(before, after) {
		t.Fatal("rewrote plan", err)
	}
	check(t, h, "PUT", "/api/v1/plan", proposal, 409)
}

func TestListAPIAndPersistence(t *testing.T) {
	o := options{port: 9078, iface: "wan", state: filepath.Join(t.TempDir(), "list-state.json")}
	h := handler(t, o)
	const input = `{"version":1,"config":{"default":"block","devices":{},"rules":[],"lists":[
		{"name":"Дом","domains":["office.test"],"route":"vpn","devices":{"02:00:00:00:00:01":"direct"}},
		{"name":"Копия","domains":["office.test"]}
	]}}`
	const query = `{"version":2,"device":"02:00:00:00:00:01","domain":"cdn.office.test"}`
	written := check(t, h, "PUT", planEndpoint, input, 200)
	sameJSON(t, written, strings.Replace(input, `"version":1`, `"version":2`, 1))
	for _, invalid := range []string{
		strings.Replace(written, `"vpn"`, `"vpn-de"`, 1),
		strings.Replace(written, `"Копия"`, `"Копия","route":"vpn"`, 1),
	} {
		check(t, h, "PUT", planEndpoint, invalid, 400)
	}
	for _, server := range []http.Handler{h, handler(t, o)} {
		sameJSON(t, check(t, server, "GET", planEndpoint, "", 200), written)
		sameJSON(t, check(t, server, "POST", "/api/v1/resolve", query, 200), `{"route":"direct","source":"list","domain":"office.test"}`)
		sameJSON(t, check(t, server, "POST", "/api/v1/resolve", strings.Replace(query, "00:01", "00:02", 1), 200),
			`{"route":"vpn","source":"global-list","domain":"office.test"}`)
	}
}

func TestBypassAndTrafficPersistence(t *testing.T) {
	o := options{port: 9078, iface: "wan", state: filepath.Join(t.TempDir(), "state.json")}
	h := handler(t, o)
	const input = `{"version":1,"config":{"default":"smart","devices":{"02:00:00:00:00:01":"vpn"},
		"bypass":{"02:00:00:00:00:01":true},
		"traffic":{"allowTorrents":true,"limits":{"02:00:00:00:00:01":{"vpnMB":700,"directMB":900,"vpnMbps":5,"directMbps":10}}},
		"smart":{"name":"Дом","fallback":"direct","services":{"youtube":"vpn"}},
		"rules":[{"device":"02:00:00:00:00:01","domain":"youtube.com","route":"block"}]}}`
	const query = `{"version":2,"device":"02:00:00:00:00:01","domain":"youtube.com"}`
	written := check(t, h, "PUT", planEndpoint, input, 200)
	sameJSON(t, written, strings.Replace(input, `"version":1`, `"version":2`, 1))
	for _, invalid := range []string{
		strings.Replace(written, `"02:00:00:00:00:01":true`, `"02:00:00:00:00:01":false`, 1),
		strings.Replace(written, "700", "0.1", 1),
		strings.Replace(written, "700", "-1", 1),
		strings.Replace(written, `"allowTorrents":true`, `"allowTorrents":1`, 1),
	} {
		check(t, h, "PUT", planEndpoint, invalid, 400)
	}
	h = handler(t, o)
	sameJSON(t, check(t, h, "GET", planEndpoint, "", 200), written)
	sameJSON(t, check(t, h, "POST", "/api/v1/resolve", query, 200), `{"route":"direct","source":"bypass"}`)
	sameJSON(t, check(t, h, "POST", "/api/v1/resolve", strings.Replace(query, "02:00:00:00:00:01", "*", 1), 200),
		`{"route":"vpn","source":"smart-service","domain":"youtube.com","service":"youtube"}`)
	reset := strings.Replace(written, `"bypass":{"02:00:00:00:00:01":true}`, `"bypass":{}`, 1)
	saved := check(t, h, "PUT", planEndpoint, reset, 200)
	sameJSON(t, saved, strings.Replace(strings.Replace(reset, `"bypass":{},`, "", 1), `"version":2`, `"version":3`, 1))
	sameJSON(t, check(t, h, "PUT", planEndpoint, strings.Replace(reset, `"version":2`, `"version":3`, 1), 200), saved)
	sameJSON(t, check(t, h, "POST", "/api/v1/resolve", strings.Replace(query, "2,", "3,", 1), 200),
		`{"route":"block","source":"rule","domain":"youtube.com"}`)
}

func TestTrafficDefaults(t *testing.T) {
	h := handler(t, options{port: 9078, iface: "wan"})
	const input = `{"version":1,"config":{"default":"direct","devices":{},"rules":[],"traffic":{
		"allowTorrents":false,"limits":{"02:00:00:00:00:01":{"vpnMB":0,"directMB":0,"vpnMbps":0,"directMbps":0}}}}}`
	saved := check(t, h, "PUT", planEndpoint, input, 200)
	sameJSON(t, saved, `{"version":2,"config":{"default":"direct","devices":{},"rules":[],"traffic":{
		"limits":{"02:00:00:00:00:01":{}}}}}`)
	sameJSON(t, check(t, h, "PUT", planEndpoint, saved, 200), saved)
}

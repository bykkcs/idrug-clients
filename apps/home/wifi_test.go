package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestWifiOwnerAPI(t *testing.T) {
	opts := testLAN(t)
	access, err := accessFor(opts)
	if err != nil {
		t.Fatal(err)
	}
	mux := http.NewServeMux()
	a := agent{events: &routerEvents{}}
	revision := strings.Repeat("a", 64)
	prefix := `{"revision":"` + revision + `","ssid24":"Дом","ssid5":"Office"`
	const fake = "test-only-credential"
	const site = "https://192.168.3.1:9443"
	var input, status string
	var calls int
	a.wifiRoutes(mux, func(raw string) string {
		input = raw
		calls++
		return status
	})
	h := access.protect(mux)
	var cookie *http.Cookie
	call := func(method, path, origin, body string, want int) string {
		t.Helper()
		r := httptest.NewRequest(method, site+"/api/v1/"+path, strings.NewReader(body))
		r.RemoteAddr = "192.168.3.12:14000"
		if origin != "" {
			r.Header.Set("Origin", origin)
		}
		r.Header.Set("Content-Type", "application/json")
		if cookie != nil {
			r.AddCookie(cookie)
		}
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		if w.Code != want || w.Header().Get("Cache-Control") != "no-store" {
			t.Fatalf("%s: got %d, want %d", path, w.Code, want)
		}
		if path == "session" && w.Code == 200 {
			cookie = w.Result().Cookies()[0]
		}
		if strings.Contains(w.Body.String(), fake) {
			t.Fatal("secret in response")
		}
		return w.Body.String()
	}
	call("GET", "wifi", "", "", 401)
	call("POST", "wifi/apply", site, "{}", 401)
	call("POST", "session", site, `{"key":"ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"}`, 200)
	call("POST", "wifi/apply", "", "{}", 403)
	call("POST", "wifi/confirm", "https://192.168.3.1", "{}", 403)
	for _, body := range []string{"{}", prefix + `,"extra":"x"}`, prefix + `,"password24":null}`, prefix + `,"password24":"","password24":""}`, prefix + `,"Password24":""}`, prefix + `,"password5":"short"}`, prefix + `,"password24":"abcde\nxyz"}`, prefix + `,"password5":"пароль123"}`, prefix + "}{}", prefix + "}" + strings.Repeat(" ", 2048)} {
		call("POST", "wifi/apply", site, body, 400)
	}
	call("POST", "wifi/confirm", site, `{"token":"x"}`, 400)
	if calls != 0 {
		t.Fatal("invalid request reached shell")
	}
	status = "1\n1\n1\n1\n1\n6f6c643234\n6f6c6435\npsk2\nsae-mixed\n" + revision
	var info wifiStatus
	if json.Unmarshal([]byte(call("GET", "wifi", "", "", 200)), &info) != nil || input != "info\n" ||
		info != (wifiStatus{nil, nil, "old24", "old5", true, true, "WPA2", "WPA2/WPA3", true, true, true, revision}) {
		t.Fatal("unexpected response")
	}
	body := prefix + `,"password5":"` + fake + `"}`
	status = "OK"
	var data struct {
		Token   string
		Seconds int
	}
	if json.Unmarshal([]byte(call("POST", "wifi/apply", site, body, 200)), &data) != nil || data.Seconds != 120 || !wifiID(data.Token) || input != "apply\n"+revision+"\n"+data.Token+"\nДом\nOffice\n\n"+fake+"\n" {
		t.Fatal("bad staged request")
	}
	confirm := `{"token":"` + data.Token + `"}`
	call("POST", "wifi/confirm", site, confirm, 200)
	if input != "confirm\n"+data.Token+"\n" {
		t.Fatal("confirmation mismatch")
	}
	for resp, code := range map[string]int{"WAIT": 425, "EXPIRED": 410, "STALE": 409, "BUSY": 409, "SECURITY": 400, "UNSUPPORTED": 400, "raw error " + fake: 503} {
		status = resp
		call("POST", "wifi/apply", site, body, code)
	}
	encoded, _ := json.Marshal(a.events.latest())
	if len(a.events.latest()) != 2 || strings.Contains(string(encoded), fake) || strings.Contains(string(encoded), "Office") || strings.Contains(string(encoded), data.Token) {
		t.Fatal("unsafe events")
	}
}

func TestWifiBounds(t *testing.T) {
	if !wifiSSID(strings.Repeat("я", 16)) || wifiSSID(strings.Repeat("я", 17)) || wifiSSID("name ") || wifiSSID("hidden\n") || wifiSSID("") ||
		!wifiPassword("") || !wifiPassword(" a \" #$'") || !wifiPassword(strings.Repeat("x", 63)) || wifiPassword(strings.Repeat("x", 64)) || wifiPassword("bad\x7fpass") {
		t.Fatal("Wi-Fi validation")
	}
	mux := http.NewServeMux()
	agent{}.registerWiFi(mux, options{})
	w := httptest.NewRecorder()
	mux.ServeHTTP(w, httptest.NewRequest("GET", "/api/v1/wifi", nil))
	if w.Code != 404 {
		t.Fatal("Wi-Fi was enabled outside authenticated LAN mode")
	}
}

func TestWifiRejectsConcurrentWork(t *testing.T) {
	mux := http.NewServeMux()
	entered, resume, done := make(chan struct{}), make(chan struct{}), make(chan struct{})
	agent{}.wifiRoutes(mux, func(input string) string {
		if input != "info\n" {
			t.Error("concurrent write reached the helper")
			return "OK"
		}
		close(entered)
		<-resume
		return ""
	})
	go func() {
		defer close(done)
		mux.ServeHTTP(httptest.NewRecorder(), httptest.NewRequest("GET", "/api/v1/wifi", nil))
	}()
	<-entered
	confirm := httptest.NewRequest("POST", "/api/v1/wifi/confirm", strings.NewReader(`{"token":"`+strings.Repeat("a", 64)+`"}`))
	confirm.Header.Set("Content-Type", "application/json")
	w := httptest.NewRecorder()
	mux.ServeHTTP(w, confirm)
	close(resume)
	<-done
	if w.Code != 409 {
		t.Fatalf("expected busy response, got %d", w.Code)
	}
}

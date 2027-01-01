package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync"
	"testing"
)

func TestEventRing(t *testing.T) {
	e := new(routerEvents)
	for i := 0; i < 100; i++ {
		e.record("info", strconv.Itoa(i))
	}
	recent := e.latest()
	if len(recent) != 64 || recent[0].Message != "99" || recent[63].Message != "36" || recent[0].Time <= 0 {
		t.Fatal("wrong ring order")
	}
	recent[0].Message = "modified"
	if e.latest()[0].Message != "99" {
		t.Fatal("ring returned mutable storage")
	}
	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for j := 0; j < 100; j++ {
				e.record("info", "sample")
				_ = e.latest()
			}
		}()
	}
	wg.Wait()
	if len(e.latest()) != 64 {
		t.Fatal("capacity")
	}
}
func TestEventTransitions(t *testing.T) {
	p := &pilot{events: new(routerEvents), mac: pilotTestMAC}
	p.mu.Lock()
	defer p.mu.Unlock()
	observe := func() {
		for i := 0; i < 5; i++ {
			p.observeLocked()
		}
	}
	observe()
	p.run = &pilotRun{house: &houseNet{}, ip: pilotTestIP}
	observe()
	p.run.missed = 1
	observe()
	p.run.missed = 0
	observe()
	p.run = nil
	p.problem = "private.example secret"
	observe()
	p.run = &pilotRun{house: &houseNet{}}
	p.problem = ""
	observe()
	p.run = nil
	observe()
	p.run = &pilotRun{}
	observe()
	got := p.events.latest()
	if len(got) != 7 || got[3].Level != "warn" || got[5].Level != "warn" || !strings.Contains(got[2].Message, "восстановлено") || !strings.Contains(got[0].Message, "телефона") {
		t.Fatal(got)
	}
	raw, _ := json.Marshal(got)
	for _, s := range []string{"private.example", "secret", pilotTestIP, pilotTestMAC} {
		if strings.Contains(string(raw), s) {
			t.Fatal("private details in events")
		}
	}
}
func TestEventsOwnerOnly(t *testing.T) {
	local := handler(t, options{port: 9078, iface: "wan", leases: "missing", netdev: "missing"})
	if strings.Contains(check(t, local, "GET", "/api/v1/snapshot", "", 200), `"events"`) {
		t.Fatal("journal on unprotected endpoint")
	}
	h := handler(t, testLAN(t))
	const base = "https://192.168.3.1:9443"
	var cookie *http.Cookie
	do := func(method, path, body string, status int) *httptest.ResponseRecorder {
		t.Helper()
		w := httptest.NewRecorder()
		r := httptest.NewRequest(method, base+path, strings.NewReader(body))
		r.RemoteAddr = "192.168.3.9:31123"
		r.Header.Set("Content-Type", "application/json")
		r.Header.Set("Origin", base)
		if cookie != nil {
			r.AddCookie(cookie)
		}
		h.ServeHTTP(w, r)
		if w.Code != status {
			t.Fatal(path, w.Code)
		}
		return w
	}
	do("GET", "/api/v1/snapshot", "", 401)
	cookie = do("POST", "/api/v1/session", `{"key":"ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"}`, 200).Result().Cookies()[0]
	do("PUT", "/api/v1/plan", proposal, 200)
	var snap struct {
		System struct{ Events []routerEvent }
	}
	if err := json.Unmarshal(do("GET", "/api/v1/snapshot", "", 200).Body.Bytes(), &snap); err != nil {
		t.Fatal(err)
	}
	if len(snap.System.Events) != 2 || !strings.Contains(snap.System.Events[0].Message, "сохранены") || !strings.Contains(snap.System.Events[1].Message, "запущена") {
		t.Fatal(snap.System.Events)
	}
	do("DELETE", "/api/v1/session", "", 200)
	do("GET", "/api/v1/snapshot", "", 401)
}

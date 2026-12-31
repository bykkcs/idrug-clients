package main

import (
	"net/http/httptest"
	"os"
	"strings"
	"testing"
)

func TestPilotRuntimeScopeAndCounters(t *testing.T) {
	rules, err := pilotRules(pilotTestMAC, pilotTestIP)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Count(rules, "ether saddr @selected ip saddr "+pilotTestIP) != 3 ||
		!strings.Contains(rules, "timeout 30s") || !strings.Contains(rules, "tcp dport { 80, 443 }") ||
		!strings.Contains(rules, "udp dport 443") || strings.Contains(rules, "flush ruleset") ||
		strings.Contains(rules, "dport 53") {
		t.Fatal("unscoped pilot")
	}
	for _, bad := range []string{"127.0.0.1", "1.1.1.1", "10.0.0.7\nflush ruleset", "::1"} {
		if _, err := pilotRules(pilotTestMAC, bad); err == nil {
			t.Fatal("accepted invalid address")
		}
	}
	if _, err := pilotRules("*", pilotTestIP); err == nil {
		t.Fatal("accepted wildcard MAC")
	}
	if name := os.Getenv("IDRUG_PILOT_NFT_TEST"); name != "" {
		if err := os.WriteFile(name, []byte(rules), 0600); err != nil {
			t.Fatal(err)
		}
	}
	r := &pilotRun{}
	w := &pilotCounters{run: r}
	for _, line := range []string{"INFO outbound/vle", "ss[idrug-vpn]: outbound connection to ", "example.org\nINFO outbound/direct[direct]: outbound connection to example.net\n"} {
		_, _ = w.Write([]byte(line))
	}
	if r.via.Load() != 1 || r.direct.Load() != 1 {
		t.Fatal("incorrect counters")
	}
}
func TestPilotDefaultOff(t *testing.T) {
	a := agent{}
	w := httptest.NewRecorder()
	a.togglePilot(w, httptest.NewRequest("POST", "/api/v1/pilot", nil))
	if w.Code != 404 || a.pilot.status() != nil {
		t.Fatal("unprovisioned pilot")
	}
	for _, body := range []string{`{"enable":true}`, `{"enable":true,"scope":"phone"}`, "{}", "{\"enable\":true,\"host\":\"1.2.3.4\"}", "{\"enable\":null}"} {
		w = httptest.NewRecorder()
		req := httptest.NewRequest("POST", "/api/v1/pilot", strings.NewReader(body))
		req.Header.Set("Content-Type", "application/json")
		agent{pilot: &pilot{}}.togglePilot(w, req)
		if w.Code != 400 {
			t.Fatal(w.Code)
		}
	}
}

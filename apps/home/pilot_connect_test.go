package main

import (
	"errors"
	"net/http/httptest"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const connectTestBody = `{"scope":"home","outbound":{"type":"vless","tag":"iDrug","server":"media.speleozabros.ru","server_port":443,"uuid":"01234567-1234-4321-8123-0123456789ab","tls":{"enabled":true,"server_name":"example.org","utls":{"enabled":true,"fingerprint":"chrome"},"alpn":["h2"],"reality":{"enabled":true,"public_key":"AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8","short_id":"abcd"}},"transport":{"type":"xhttp","host":"test.example.org","path":"/connect/community/","mode":"auto","x_padding_bytes":"100-1000"}}}`
const connectTestMAC = "02:AA:BB:00:00:01"

func TestConnectProfile(t *testing.T) {
	for _, body := range []string{connectTestBody, strings.Replace(connectTestBody, "chrome", "firefox", 1)} {
		if connectProfile([]byte(body)) == nil {
			t.Fatal("valid client request rejected")
		}
	}
	for _, test := range [][2]string{
		{`"scope":"home",`, ``},
		{`"scope":"home"`, `"scope":""`},
		{`"scope":"home"`, `"scope":"phone"`},
		{`"scope":"home"`, `"scope":"HOME"`},
		{`"scope":"home"`, `"Scope":"home"`},
		{`"scope":"home"`, `"scope":null`},
		{`"scope":"home"`, `"scope":true`},
		{`"scope":"home"`, `"scope":"phone","scope":"home"`},
		{`"scope":"home"`, `"scope":"home","scope":"home"`},
		{`"outbound":`, `"mac":"abc","outbound":`},
		{`"tls":{`, `"tls":{"certificate_path":"/tmp/path",`},
		{`"utls":{`, `"utls":{"enabled":false,`},
		{`"transport":{`, `"transport":{"headers":{},`},
		{`"server":`, `"Server":`},
		{"media.speleozabros.ru", "example.org"}, {"443", "8443"}, {"chrome", "random"},
		{"h2", "http/1.1"}, {"abcd", "abc"}, {"abcd", "GG"}, {"Hh8", "Hh9"}, {"01234567-1234", "bad"},
		{"test.example.org", "127.0.0.1"}, {"example.org", "-invalid.example"}, {"100-1000", "10-100"},
		{"auto", "packet-up"}, {"true", "false"}, {"/connect/community/", "/anything"},
	} {
		body := strings.Replace(connectTestBody, test[0], test[1], 1)
		if body == connectTestBody || connectProfile([]byte(body)) != nil {
			t.Errorf("accepted change %v", test)
		}
	}
}

func TestConnectPeerAndHTTP(t *testing.T) {
	p := &pilot{lan: netip.MustParsePrefix("192.168.10.1/24"), leases: filepath.Join(t.TempDir(), "leases")}
	if err := os.WriteFile(p.leases, []byte("0 "+connectTestMAC+" 192.168.10.4 phone\n0 02:AA:BB:00:00:02 192.168.10.5 other\n1 02:AA:BB:00:00:03 192.168.10.6 expired\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if p.connectMAC("192.168.10.4:1234") != connectTestMAC {
		t.Fatal("lease missed")
	}
	p.mac = connectTestMAC
	if got := p.connectMAC("192.168.10.5:1234"); got != "02:AA:BB:00:00:02" {
		t.Fatalf("current DHCP lease was not accepted after a phone change: %q", got)
	}
	a := agent{pilot: p}
	call := func(a agent, peer, body string, want int) {
		t.Helper()
		r := httptest.NewRequest("POST", "/api/v1/connect", strings.NewReader(body))
		r.Header.Set("Content-Type", "application/json")
		r.Header.Set("X-Forwarded-For", "192.168.10.4")
		r.RemoteAddr = peer
		w := httptest.NewRecorder()
		a.connectPilot(w, r)
		if w.Code != want || strings.Contains(w.Body.String(), "01234567") {
			t.Fatal("unexpected response", w.Code)
		}
	}
	for _, peer := range []string{"192.168.10.4:0", "192.168.10.0:1234", "192.168.10.255:1234", "192.168.11.5:1234", "192.168.10.7:1234", "192.168.10.6:1234", "192.168.10.1:1234", "[::ffff:192.168.10.4]:1234", "192.168.10.4", "127.0.0.1:1234"} {
		call(a, peer, connectTestBody, 403)
	}
	for _, scope := range []string{"", `"scope":"phone",`, `"scope":"",`, `"scope":"legacy",`} {
		call(a, "192.168.10.5:1234", strings.Replace(connectTestBody, `"scope":"home",`, scope, 1), 400)
	}
	call(a, "192.168.10.4:1234", strings.Replace(connectTestBody, "chrome", "random", 1), 400)
	call(agent{}, "192.168.10.4:1234", connectTestBody, 404)
}

func TestConnectRollback(t *testing.T) {
	dir := t.TempDir()
	p := &pilot{}
	success := func() error { return nil }
	failure := func() error { return errors.New("synthetic start failure") }
	save := func(data string, start func() error) bool {
		return p.installConnection(dir, connectTestMAC, []byte(data), start)
	}
	if save("first", failure) || p.mac != "" {
		t.Fatal("failed first binding")
	}
	if files, _ := os.ReadDir(dir); len(files) != 0 {
		t.Fatal("failed request left files")
	}
	if !save("old", success) || p.mac != connectTestMAC {
		t.Fatal("first binding")
	}
	path := filepath.Join(dir, "pilot-vless.json")
	device := filepath.Join(dir, "pilot-device")
	for _, file := range []string{path, device} {
		st, err := os.Stat(file)
		if err != nil || st.Mode().Perm() != 0600 {
			t.Fatal("insecure file")
		}
	}
	previous := &pilotRun{}
	p.run = previous
	calls := 0
	if save("bad", func() error { calls++; return failure() }) || calls != 1 || p.run != previous {
		t.Fatal("precheck restarted current process")
	}
	calls = 0
	if save("bad", func() error {
		calls++
		if calls == 1 {
			p.run = nil
			return failure()
		}
		restored, _ := os.ReadFile(path)
		if string(restored) != "old" {
			t.Fatal("restarting wrong profile")
		}
		p.run = previous
		return nil
	}) || calls != 2 || p.run != previous {
		t.Fatal("old profile not restarted")
	}
	if !save("new", success) {
		t.Fatal("valid replacement")
	}
	if files, _ := os.ReadDir(dir); len(files) != 2 {
		t.Fatal("left temporary files")
	}
}

func TestConnectReplaceFromNewPhone(t *testing.T) {
	dir := t.TempDir()
	p := &pilot{lan: netip.MustParsePrefix("192.168.10.1/24"), leases: filepath.Join(t.TempDir(), "leases")}
	start := func() error { return nil }
	if !p.installConnection(dir, connectTestMAC, []byte("old"), start) {
		t.Fatal("initial install failed")
	}
	const nextMAC = "02:AA:BB:00:00:04"
	if err := os.WriteFile(p.leases, []byte("0 "+nextMAC+" 192.168.10.8 new-phone\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if p.connectMAC("192.168.10.4:1234") != "" {
		t.Fatal("accepted old address without a lease")
	}
	next := p.connectMAC("192.168.10.8:1234")
	if next != nextMAC || !p.installConnection(dir, next, []byte("replaced"), start) {
		t.Fatal("new phone with a current lease could not update a home profile")
	}
	marker := filepath.Join(dir, "pilot-device")
	if data, err := os.ReadFile(marker); err != nil || string(data) != connectTestMAC+"\n" || p.mac != connectTestMAC {
		t.Fatal("owner phone changed the original installation marker")
	}
	if p.installConnection(dir, next, []byte("broken"), func() error { return errors.New("start failed") }) {
		t.Fatal("accepted failed start")
	}
	if err := os.WriteFile(marker, []byte(next+"\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if p.installConnection(dir, next, []byte("unexpected"), start) {
		t.Fatal("inconsistent on-disk installation marker was accepted")
	}
	if data, err := os.ReadFile(filepath.Join(dir, "pilot-vless.json")); err != nil || string(data) != "replaced" {
		t.Fatal("previous good profile not preserved")
	}
}

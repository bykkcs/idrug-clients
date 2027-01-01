package main

import (
	"bytes"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func testLAN(t *testing.T) options {
	t.Helper()
	dir := t.TempDir()
	o := options{port: 9443, lan: "192.168.3.1/24", lanDevice: "br-lan", owner: filepath.Join(dir, "owner"), tlsDir: dir, iface: "wan", leases: filepath.Join(dir, "leases"), netdev: filepath.Join(dir, "missing")}
	sum := sha256.Sum256([]byte("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"))
	if err := os.WriteFile(o.owner, []byte(hex.EncodeToString(sum[:])), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(o.leases, []byte("0 02:00:00:00:01:07 192.168.3.11 TV *\n"), 0600); err != nil {
		t.Fatal(err)
	}
	return o
}

func TestLANRequiresCompleteOptions(t *testing.T) {
	o := testLAN(t)
	for _, p := range []string{"", "::1/128", "0.0.0.0/0", "192.168.0.0/24", "192.168.3.255/24", "192.168.0.1/15", "10.3.2.1/7", "172.16.0.1/11", "172.32.0.1/16", "127.0.0.1/8", "192.168.3.1/31", "2001:db8::1/64", "example.org"} {
		o.lan = p
		if _, err := newHandler(o); err == nil {
			t.Errorf("accepted %q", p)
		}
	}
	for _, p := range []string{"192.168.0.1/24", "172.16.0.1/12", "10.2.3.4/8"} {
		o.lan = p
		if _, err := newHandler(o); err != nil {
			t.Errorf("%s: %v", p, err)
		}
	}
	for _, field := range []*string{&o.lanDevice, &o.iface, &o.owner, &o.tlsDir} {
		old := *field
		*field = ""
		if _, err := newHandler(o); err == nil {
			t.Error("incomplete credentials accepted")
		}
		*field = old
	}
}

func TestLANOwnerScope(t *testing.T) {
	h := handler(t, testLAN(t))
	const origin = "https://192.168.3.1:9443"
	const client = "192.168.3.9:31123"
	var cookie *http.Cookie
	call := func(method, path, peer, from string, status int) string {
		t.Helper()
		body := `{"key":"ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"}`
		if method == "PUT" {
			body = proposal
		}
		r := httptest.NewRequest(method, origin+path, strings.NewReader(body))
		if from != "" {
			r.Header.Set("Origin", from)
		}
		r.Header.Set("Content-Type", "application/json")
		r.RemoteAddr = peer
		if cookie != nil {
			r.AddCookie(cookie)
		}
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		if w.Code != status {
			t.Fatalf("%s %s: %d != %d", method, path, w.Code, status)
		}
		if method == "POST" && status == 200 {
			cookie = w.Result().Cookies()[0]
		}
		return w.Body.String()
	}
	for _, path := range []string{"/api/v1/presets", "/api/v1/smart", "/api/v1/services", "/api/v1/plan", "/api/v1/snapshot", "/api/v1/xray-preview"} {
		call("GET", path, client, "", 401)
	}
	call("GET", "/", client, "", 200)
	call("POST", "/api/v1/session", "192.168.4.4:4411", origin, 403)
	call("POST", "/api/v1/session", client, "", 403)
	call("POST", "/api/v1/session", client, origin, 200)
	for _, peer := range []string{"10.1.1.12:100", "[::1]:90", "198.51.100.3:125"} {
		call("GET", "/api/v1/plan", peer, "", 403)
	}
	call("PUT", "/api/v1/plan", client, "https://192.168.3.1", 403)
	for _, method := range []string{"PUT", "DELETE"} {
		for _, source := range []string{"", "null", "https://192.168.3.1", "https://192.168.3.10:9443"} {
			call(method, "/api/v1/password", client, source, 403)
		}
	}
	call("PUT", "/api/v1/plan", client, origin, 200)
	raw := call("GET", "/api/v1/snapshot", client, "", 200)
	if !strings.Contains(raw, `"missingWAN":true`) || !strings.Contains(raw, `"name":"TV"`) {
		t.Fatal(raw)
	}
	call("GET", "/api/v1/xray-preview", client, "", 200)
	call("DELETE", "/api/v1/session", client, origin, 200)
	call("GET", "/api/v1/plan", client, "", 401)
}

func TestLocalIdentity(t *testing.T) {
	dir := t.TempDir()
	now := time.Now()
	certAt := func(ip string, instant time.Time) tls.Certificate {
		t.Helper()
		pair, err := localCertificate(dir, netip.MustParseAddr(ip), instant)
		if err != nil {
			t.Fatal(err)
		}
		crt, err := x509.ParseCertificate(pair.Certificate[0])
		if err != nil || crt.VerifyHostname(ip) != nil || crt.IsCA {
			t.Fatal("invalid TLS identity")
		}
		return pair
	}
	a := certAt("192.168.3.1", now)
	b := certAt("192.168.3.1", now.Add(24*time.Hour))
	if !bytes.Equal(a.Certificate[0], b.Certificate[0]) {
		t.Fatal("lost identity after restart")
	}
	c := certAt("192.168.3.1", now.Add(366*24*time.Hour))
	if bytes.Equal(a.Certificate[0], c.Certificate[0]) {
		t.Fatal("expired certificate")
	}
	certAt("192.168.3.2", now)
	path := filepath.Join(dir, "local-tls.pem")
	fi, err := os.Stat(path)
	if err != nil || fi.Mode().Perm() != 0600 {
		t.Fatal("unsafe key mode")
	}
	if err = os.WriteFile(path, []byte("corrupt"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err = localCertificate(dir, netip.MustParseAddr("192.168.3.1"), now); err == nil {
		t.Fatal("corrupt key replaced")
	}
}

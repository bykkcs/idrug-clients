package bridge

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"math/big"
	"net"
	"net/http"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// Four synthetic groups in the same shape as the local test panel expects.
var panelKey = strings.Repeat("TESTONLY-", 3) + "TESTONLY"

type panelFixture struct {
	pin                               string
	dial                              func(context.Context, string, string) (net.Conn, error)
	logins, logouts, requests, status atomic.Int32
}

func localPanel(t *testing.T, ip string, expiry time.Time, maxTLS uint16) *panelFixture {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(2), IPAddresses: []net.IP{net.ParseIP(ip)},
		NotBefore: time.Now().Add(-24 * time.Hour), NotAfter: expiry,
		KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}, BasicConstraintsValid: true,
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(t.TempDir(), "panel")
	listener, err := net.Listen("unix", path)
	if err != nil {
		t.Fatal(err)
	}
	f := &panelFixture{pin: fmt.Sprintf("%X", sha256.Sum256(der))}
	f.dial = func(ctx context.Context, network, addr string) (net.Conn, error) {
		if addr != fixtureHost+":9443" {
			t.Error("wrong target", addr)
		}
		return (&net.Dialer{}).DialContext(ctx, "unix", path)
	}
	handler := func(w http.ResponseWriter, r *http.Request) {
		if r.Host != fixtureHost+":9443" || r.Header.Get("Origin") != "https://"+r.Host || r.TLS.Version != tls.VersionTLS13 {
			t.Error("missing pinned origin or TLS 1.3")
		}
		if r.URL.Path == sessionPath && r.Method == "POST" {
			f.logins.Add(1)
			if status := f.status.Load(); status != 0 {
				http.Error(w, panelKey, int(status))
				return
			}
			if r.Header.Get("Content-Type") != "application/json" || r.Header.Get("Cookie") != "" {
				t.Error("invalid login headers")
			}
			var login struct{ Key string }
			if json.NewDecoder(r.Body).Decode(&login) != nil || login.Key != panelKey {
				http.Error(w, panelKey, 401)
				return
			}
			http.SetCookie(w, &http.Cookie{Name: sessionCookie, Value: "private-token", Path: "/", HttpOnly: true, Secure: true, SameSite: http.SameSiteStrictMode})
			io.WriteString(w, `{"ok":true}`)
			return
		}
		if c, err := r.Cookie(sessionCookie); err != nil || c.Value != "private-token" {
			t.Error("missing private cookie")
		}
		if r.Method == "DELETE" {
			f.logouts.Add(1)
			return
		}
		f.requests.Add(1)
		if status := f.status.Load(); status != 0 {
			w.WriteHeader(int(status))
			return
		}
		switch r.URL.RequestURI() {
		case "/api/v1/smart-sites.txt":
			io.WriteString(w, "one.test\ntwo.test\n")
		case "/api/v1/presets?builtin=1":
			http.Redirect(w, r, "/api/v1/snapshot", http.StatusTemporaryRedirect)
		case "/api/v1/plan":
			if r.Method == "PUT" {
				body, _ := io.ReadAll(r.Body)
				if string(body) != `{"version":1}` || r.Header.Get("Content-Type") != "application/json" {
					t.Error("unexpected write")
				}
				w.WriteHeader(409)
			}
			io.WriteString(w, `{"version":2}`)
		default:
			io.WriteString(w, `{"ok":true}`)
		}
	}
	server := &http.Server{Handler: http.HandlerFunc(handler), ErrorLog: log.New(io.Discard, "", 0),
		TLSConfig: &tls.Config{MaxVersion: maxTLS, Certificates: []tls.Certificate{{Certificate: [][]byte{der}, PrivateKey: key}}}}
	go server.ServeTLS(listener, "", "")
	t.Cleanup(func() { server.Close(); listener.Close() })
	return f
}

func TestPanelTrustBeforeLogin(t *testing.T) {
	for _, which := range []string{"pin", "hostname", "expired", "tls12"} {
		t.Run(which, func(t *testing.T) {
			ip := fixtureHost
			expiry := time.Now().Add(time.Hour)
			maxTLS := uint16(tls.VersionTLS13)
			want := errPanelCert
			switch which {
			case "hostname":
				ip = "192.168.3.2"
			case "expired":
				expiry = time.Now().Add(-time.Hour)
				want = errPanelTime
			case "tls12":
				maxTLS = tls.VersionTLS12
				want = errPanelOffline
			}
			f := localPanel(t, ip, expiry, maxTLS)
			pin := f.pin
			if which == "pin" {
				pin = strings.Repeat("01", 32)
			}
			p, err := openPanel(fixtureHost, pin, panelKey, f.dial)
			if p != nil || err != want || f.logins.Load() != 0 {
				t.Fatal(err, f.logins.Load())
			}
		})
	}
}

func TestPanelPrivateSession(t *testing.T) {
	f := localPanel(t, fixtureHost, time.Now().Add(time.Hour), tls.VersionTLS13)
	if p, err := openPanel(fixtureHost, f.pin, "bad", f.dial); err != errPanelLogin || p != nil {
		t.Fatal("unexpected login response", err)
	}
	p, err := openPanel(fixtureHost, f.pin, panelKey, f.dial)
	if err != nil {
		t.Fatal(err)
	}
	defer p.Close()
	for _, bad := range [][3]string{
		{"POST", sessionPath, "{}"}, {"GET", "/api/v1/plan?x=1", ""}, {"GET", "/api/v1/../session", ""},
		{"GET", "https://example.test/", ""}, {"GET", "/api/v1/snapshot", "{}"}, {"PUT", "/api/v1/plan", strings.Repeat("a", 1+256<<10)},
	} {
		if raw, err := p.Request(bad[0], bad[1], bad[2]); err != errPanelRequest || raw != "" {
			t.Error("unexpected API access")
		}
	}
	for _, tc := range []struct {
		method, path, body string
		status             int
		want               string
	}{
		{"GET", "/api/v1/smart-sites.txt", "", 200, "one.test\ntwo.test\n"},
		{"PUT", "/api/v1/plan", `{"version":1}`, 409, `{"version":2}`},
		{"GET", "/api/v1/presets?builtin=1", "", 307, ""},
		{"POST", "/api/v1/resolve", "{}", 200, `{"ok":true}`},
	} {
		raw, err := p.Request(tc.method, tc.path, tc.body)
		var reply panelResponse
		if err != nil || json.Unmarshal([]byte(raw), &reply) != nil || reply.Status != tc.status || tc.want != "" && reply.Body != tc.want ||
			strings.Contains(raw, panelKey) || strings.Contains(raw, "private-token") {
			t.Fatal(tc.path, err)
		}
	}
	if f.requests.Load() != 4 {
		t.Fatal("redirect or unwanted network access")
	}
	if _, err := p.Request("DELETE", sessionPath, ""); err != nil {
		t.Fatal(err)
	}
	p.Close()
	if _, err := p.Request("GET", "/api/v1/plan", ""); err != errPanelClosed || f.logouts.Load() != 1 {
		t.Fatal("session retained", err)
	}
}

func TestClosePanel(t *testing.T) {
	f := localPanel(t, fixtureHost, time.Now().Add(time.Hour), tls.VersionTLS13)
	p, err := openPanel(fixtureHost, f.pin, panelKey, f.dial)
	if err != nil {
		t.Fatal(err)
	}
	p.Close()
	p.Close()
	if f.logouts.Load() != 1 {
		t.Error("logout missing or repeated")
	}
}

func TestPanelTimeoutAndExpiredSession(t *testing.T) {
	f := localPanel(t, fixtureHost, time.Now().Add(time.Hour), tls.VersionTLS13)
	offline := func(context.Context, string, string) (net.Conn, error) { return nil, context.DeadlineExceeded }
	if _, err := openPanel(fixtureHost, f.pin, panelKey, offline); err != errPanelTimeout {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		code int32
		want error
	}{{403, errPanelDenied}, {503, errPanelOffline}} {
		f.status.Store(tc.code)
		if _, err := openPanel(fixtureHost, f.pin, panelKey, f.dial); err != tc.want {
			t.Fatal("wrong session failure", err)
		}
	}
	f.status.Store(0)
	p, err := openPanel(fixtureHost, f.pin, panelKey, f.dial)
	if err != nil {
		t.Fatal(err)
	}
	defer p.Close()
	f.status.Store(401)
	raw, err := p.Request("GET", "/api/v1/snapshot", "")
	var reply panelResponse
	if err != nil || json.Unmarshal([]byte(raw), &reply) != nil || reply.Status != 401 {
		t.Fatal("did not forward session expiry", err)
	}
	if _, err := p.Request("GET", "/api/v1/plan", ""); err != errPanelClosed || f.requests.Load() != 1 || f.logins.Load() != 3 {
		t.Fatal("stale cookie or owner key replayed", err)
	}
}

func TestPanelRechecksPinOnReconnect(t *testing.T) {
	first := localPanel(t, fixtureHost, time.Now().Add(time.Hour), tls.VersionTLS13)
	other := localPanel(t, fixtureHost, time.Now().Add(time.Hour), tls.VersionTLS13)
	var changed atomic.Bool
	p, err := openPanel(fixtureHost, first.pin, panelKey, func(ctx context.Context, network, addr string) (net.Conn, error) {
		if changed.Load() {
			return other.dial(ctx, network, addr)
		}
		return first.dial(ctx, network, addr)
	})
	if err != nil {
		t.Fatal(err)
	}
	defer p.Close()
	changed.Store(true)
	p.client.CloseIdleConnections()
	if _, err := p.Request("GET", "/api/v1/snapshot", ""); err != errPanelCert {
		t.Fatal(err)
	}
	if other.logins.Load() != 0 || other.requests.Load() != 0 {
		t.Fatal("credentials sent after certificate change")
	}
}
func TestNativeWifiAllowlist(t *testing.T) {
	const root = "/api/v1/wifi"
	for _, tc := range []struct {
		method, suffix string
		bytes          int
		ok             bool
	}{
		{"GET", "", 0, true}, {"GET", "", 1, false}, {"POST", "", 1, false},
		{"POST", "/apply", 2048, true}, {"POST", "/apply", 2049, false},
		{"POST", "/confirm", 256, true}, {"POST", "/confirm", 257, false},
		{"GET", "/apply", 0, false}, {"POST", "/confirm", 0, false}, {"POST", "/apply?password", 1, false},
	} {
		if allowedRequest(tc.method, root+tc.suffix, string(make([]byte, tc.bytes))) != tc.ok {
			t.Errorf("wrong native policy: %+v", tc)
		}
	}
}

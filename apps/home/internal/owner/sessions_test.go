package owner

import (
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const (
	canonical = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"
	loginBody = `{"key":"abcdefgh-IJKLMNOP-qrstuvwx YZ234567"}`
	badBody   = `{"key":"ABCDEFGHIJKLMNOPQRSTUVWXYZ234566"}`
)

func panel(t *testing.T) (*Sessions, http.Handler) {
	t.Helper()
	path := filepath.Join(t.TempDir(), "digest")
	if err := os.WriteFile(path, []byte(fmt.Sprintf("%x\n", sha256.Sum256([]byte(canonical)))), 0600); err != nil {
		t.Fatal(err)
	}
	s, err := New(path)
	if err != nil {
		t.Fatal(err)
	}
	return s, s.Protect(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(204)
	}))
}

func request(h http.Handler, method, path, body string, c *http.Cookie) *httptest.ResponseRecorder {
	r := httptest.NewRequest(method, path, strings.NewReader(body))
	r.Header.Set("Content-Type", "application/json; charset=utf-8")
	if c != nil {
		r.AddCookie(c)
	}
	w := httptest.NewRecorder()
	h.ServeHTTP(w, r)
	return w
}

func check(t *testing.T, w *httptest.ResponseRecorder, status int) {
	t.Helper()
	if w.Code != status {
		t.Fatalf("got %d, want %d", w.Code, status)
	}
	if status == 204 {
		return
	}
	var result struct {
		OK    bool   `json:"ok"`
		Error string `json:"error"`
	}
	if json.Unmarshal(w.Body.Bytes(), &result) != nil || result.OK != (status == 200) ||
		(result.Error != "") != (status >= 400) || w.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("invalid response for status %d", status)
	}
	if status >= 400 && len(w.Result().Cookies()) != 0 {
		t.Fatal("cookie set on failure")
	}
}

func login(t *testing.T, h http.Handler, c *http.Cookie) *http.Cookie {
	t.Helper()
	w := request(h, "POST", sessionPath, loginBody, c)
	check(t, w, 200)
	cookies := w.Result().Cookies()
	if len(cookies) != 1 {
		t.Fatalf("got %d cookies", len(cookies))
	}
	c = cookies[0]
	if !strings.HasPrefix(c.Name, "__Host-") || c.Path != "/" || c.Domain != "" ||
		!c.Secure || !c.HttpOnly || c.SameSite != http.SameSiteStrictMode ||
		c.MaxAge != 43200 || len(c.Value) < 32 || strings.Contains(w.Body.String(), c.Value) {
		t.Fatal("unsafe session cookie")
	}
	return c
}

func TestSessionLifecycle(t *testing.T) {
	s, h := panel(t)
	now := time.Now()
	s.now = func() time.Time { return now }
	for _, path := range []string{"/", "/app.js", "/api-help"} {
		check(t, request(h, "GET", path, "", nil), 204)
	}
	for _, path := range []string{"/api", "/api/", "/api/v1/snapshot", "/%61pi/v1/unknown", "/api/v1/session/"} {
		check(t, request(h, "GET", path, "", nil), 401)
	}
	check(t, request(h, "DELETE", sessionPath, "", nil), 401)
	check(t, request(h, "PUT", "/api/v1/plan", "", &http.Cookie{Name: cookieName, Value: "invalid"}), 401)
	first := login(t, h, nil)
	second := login(t, h, nil)
	third := login(t, h, first)
	check(t, request(h, "GET", "/api/v1/snapshot", "", first), 401)
	check(t, request(h, "GET", "/api/v1/snapshot", "", second), 204)
	check(t, request(h, "GET", sessionPath, "", third), 405)
	w := request(h, "DELETE", sessionPath, "", second)
	check(t, w, 200)
	if c := w.Result().Cookies(); len(c) != 1 || c[0].Name != cookieName || c[0].MaxAge != -1 {
		t.Fatal("logout did not remove cookie")
	}
	check(t, request(h, "GET", "/api/v1/snapshot", "", second), 401)
	now = now.Add(12*time.Hour - time.Second)
	check(t, request(h, "PUT", "/api/v1/plan", "", third), 204)
	now = now.Add(time.Second)
	check(t, request(h, "GET", "/api/v1/snapshot", "", third), 401)
}

func TestStrictLogin(t *testing.T) {
	_, h := panel(t)
	for _, bad := range []string{
		"", "{", "null", "[]", "{}", `{"key":null}`, `{"key":true}`, `{"Key":"x"}`,
		`{"key":"x","extra":1}`, `{"key":"x","key":"` + canonical + `"}`,
		loginBody + "{}", loginBody + "!", loginBody[:len(loginBody)-1],
	} {
		check(t, request(h, "POST", sessionPath, bad, nil), 400)
	}
	for _, content := range []string{"", "text/plain", "application/json; charset=utf-16"} {
		r := httptest.NewRequest("POST", sessionPath, strings.NewReader(loginBody))
		r.Header.Set("Content-Type", content)
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		check(t, w, 415)
	}
	full := loginBody + strings.Repeat(" ", 1024-len(loginBody))
	check(t, request(h, "POST", sessionPath, full+" ", nil), 413)
	check(t, request(h, "POST", sessionPath, full, nil), 200)
	for _, key := range []string{"", canonical + "A", canonical[:31], canonical + "!", strings.Replace(canonical, "K", "K", 1)} {
		check(t, request(h, "POST", sessionPath, `{"key":"`+key+`"}`, nil), 401)
	}
}

func TestThrottleAndExpiry(t *testing.T) {
	s, h := panel(t)
	now := time.Now()
	s.now = func() time.Time { return now }
	send := func(ip, port int, body string, want int) {
		t.Helper()
		r := httptest.NewRequest("POST", sessionPath, strings.NewReader(body))
		r.RemoteAddr = fmt.Sprintf("192.0.2.%d:%d", ip, port)
		r.Header.Set("Content-Type", "application/json")
		r.Header.Set("X-Forwarded-For", fmt.Sprintf("10.0.0.%d", port))
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		check(t, w, want)
		if want == 429 && w.Header().Get("Retry-After") == "" {
			t.Fatal("retry delay missing")
		}
	}
	for i := 1; i <= perIP; i++ {
		send(1, i, badBody, 401)
	}
	send(1, 10, loginBody, 429)
	send(2, 1, loginBody, 200)
	for i := 0; i < total-perIP; i++ {
		send(3+i, 1, badBody, 401)
	}
	send(200, 1, loginBody, 429)
	now = now.Add(time.Minute)
	send(1, 1, loginBody, 200)
}

func TestBoundedSessions(t *testing.T) {
	s, h := panel(t)
	now := time.Now()
	s.now = func() time.Time { return now }
	first := login(t, h, nil)
	for i := 0; i < maxSessions; i++ {
		now = now.Add(time.Second)
		login(t, h, nil)
	}
	if len(s.expires) != maxSessions {
		t.Fatalf("session count %d", len(s.expires))
	}
	check(t, request(h, "GET", "/api/v1/snapshot", "", first), 401)
}

func TestConcurrentFailures(t *testing.T) {
	_, h := panel(t)
	results := make(chan int, 32)
	for i := 0; i < cap(results); i++ {
		go func() { results <- request(h, "POST", sessionPath, badBody, nil).Code }()
	}
	counts := map[int]int{}
	for i := 0; i < cap(results); i++ {
		counts[<-results]++
	}
	if counts[401] != perIP || counts[429] != cap(results)-perIP {
		t.Fatal(counts)
	}
}

func TestRejectInvalidDigest(t *testing.T) {
	path := filepath.Join(t.TempDir(), "digest")
	if _, err := New(path); err == nil {
		t.Fatal("missing digest accepted")
	}
	for _, value := range []string{"", canonical, strings.Repeat("x", 64), strings.Repeat("0", 65), strings.Repeat("a", 64) + "\n\n\n"} {
		if err := os.WriteFile(path, []byte(value), 0600); err != nil {
			t.Fatal(err)
		}
		if _, err := New(path); err == nil {
			t.Fatal("malformed digest accepted")
		}
	}
}

package owner

import (
	"bytes"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const samplePassword = `{"password":"Тестовый пароль панели 12345"}`

func TestPasswordAccess(t *testing.T) {
	s, h := panel(t)
	check(t, request(h, "POST", sessionPath, samplePassword, nil), 401)
	check(t, request(h, "PUT", passwordPath, samplePassword, nil), 401)
	owner := login(t, h, nil)
	for _, bad := range []string{loginBody, `{"password":"короткий"}`, `{"password":"` + canonical + `"}`, `{"password":"` + strings.Repeat("x", 129) + `"}`, `{"password":"fake-password-testing","key":"a"}`} {
		check(t, request(h, "PUT", passwordPath, bad, owner), 400)
	}
	check(t, request(h, "PUT", passwordPath, samplePassword, owner), 200)
	st, err := os.Stat(s.passwordPath)
	if err != nil || st.Mode().Perm() != 0600 {
		t.Fatal("unsafe password file")
	}
	original := loadPassword(s.passwordPath)
	if original == nil || bytes.Contains(original, []byte("Тестовый")) {
		t.Fatal("password storage")
	}
	s, err = New(filepath.Join(filepath.Dir(s.passwordPath), "digest"))
	if err != nil {
		t.Fatal(err)
	}
	h = s.Protect(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(204) }))
	now := time.Now()
	s.now = func() time.Time { return now }
	owner = login(t, h, nil)
	enter := func() *http.Cookie {
		w := request(h, "POST", sessionPath, samplePassword, nil)
		check(t, w, 200)
		c := w.Result().Cookies()[0]
		if c.MaxAge != 1800 || !c.Secure || !c.HttpOnly || c.SameSite != http.SameSiteStrictMode {
			t.Fatal("unsafe password session")
		}
		check(t, request(h, "GET", "/api/v1/snapshot", "", c), 204)
		return c
	}
	first := enter()
	check(t, request(h, "PUT", passwordPath, samplePassword, first), 403)
	check(t, request(h, "DELETE", passwordPath, "", first), 403)
	now = now.Add(30 * time.Minute)
	check(t, request(h, "GET", "/api/v1/snapshot", "", first), 401)
	second := enter()
	check(t, request(h, "PUT", passwordPath, samplePassword, owner), 200)
	if bytes.Equal(original, loadPassword(s.passwordPath)) {
		t.Fatal("salt reused")
	}
	check(t, request(h, "GET", "/api/v1/snapshot", "", second), 401)
	third := enter()
	check(t, request(h, "DELETE", passwordPath, "", owner), 200)
	check(t, request(h, "GET", "/api/v1/snapshot", "", third), 401)
	check(t, request(h, "POST", sessionPath, samplePassword, nil), 401)
	check(t, request(h, "GET", "/api/v1/snapshot", "", owner), 204)
	if _, err := os.Stat(s.passwordPath); !os.IsNotExist(err) {
		t.Fatal("password file remains")
	}
}

func TestPasswordSeparateBudget(t *testing.T) {
	s, h := panel(t)
	owner := login(t, h, nil)
	check(t, request(h, "PUT", passwordPath, samplePassword, owner), 200)
	s.passwordMu.Lock()
	check(t, request(h, "POST", sessionPath, samplePassword, nil), 503)
	login(t, h, nil)
	s.passwordMu.Unlock()
	for i := 0; i < perIP; i++ {
		check(t, request(h, "POST", sessionPath, `{"password":"a wrong password!"}`, nil), 401)
	}
	check(t, request(h, "POST", sessionPath, samplePassword, nil), 429)
	login(t, h, nil)
}

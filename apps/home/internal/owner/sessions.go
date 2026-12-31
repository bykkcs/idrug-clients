// Package owner protects the local API using an installation-specific access key.
// The caller must enforce TLS, the LAN boundary, Host and same-origin checks.
package owner

import (
	"bytes"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"mime"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

const (
	sessionPath = "/api/v1/session"
	cookieName  = "__Host-idrug-home"
	lifetime    = 12 * time.Hour
	maxSessions = 16
	perIP       = 5
	total       = 30
)

type failure struct {
	addr netip.Addr
	at   time.Time
}

type session struct {
	until    time.Time
	password bool
}

// Restarting invalidates all cookies. The owner key is never stored here.
type Sessions struct {
	digest [sha256.Size]byte
	now    func() time.Time

	mu               sync.Mutex
	expires          map[string]session
	passwordPath     string
	password         []byte
	passwordMu       sync.Mutex
	passwordFailures []failure
	failures         []failure
}

// New reads the hex SHA-256 digest of the 32 canonical base32 characters.
func New(digestPath string) (*Sessions, error) {
	file, err := os.Open(digestPath)
	if err != nil {
		return nil, errors.New("не удалось открыть файл ключа панели")
	}
	defer file.Close()
	raw, err := io.ReadAll(io.LimitReader(file, 67))
	digest := bytes.TrimSpace(raw)
	if err != nil || len(raw) > 66 || len(digest) != sha256.Size*2 {
		return nil, errors.New("неверный формат файла ключа панели")
	}
	s := &Sessions{now: time.Now, expires: make(map[string]session)}
	if _, err := hex.Decode(s.digest[:], digest); err != nil {
		return nil, errors.New("неверный формат файла ключа панели")
	}
	s.passwordPath = filepath.Join(filepath.Dir(digestPath), "panel-password.v1")
	if s.passwordPath == filepath.Clean(digestPath) {
		return nil, errors.New("совпадают пути данных входа")
	}
	s.password = loadPassword(s.passwordPath)
	return s, nil
}

func (s *Sessions) matches(key string) bool {
	var canonical [32]byte
	n := 0
	for i := 0; i < len(key); i++ {
		c := key[i]
		switch {
		case c == ' ' || c == '-':
			continue
		case c >= 'a' && c <= 'z':
			c -= 'a' - 'A'
		case c >= 'A' && c <= 'Z', c >= '2' && c <= '7':
		default:
			return false
		}
		if n == len(canonical) {
			return false
		}
		canonical[n] = c
		n++
	}
	got := sha256.Sum256(canonical[:])
	return n == len(canonical) && subtle.ConstantTimeCompare(got[:], s.digest[:]) == 1
}

func problem(w http.ResponseWriter, status int, message string) {
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(map[string]string{"error": message})
}

func setSession(w http.ResponseWriter, token string, seconds int) {
	http.SetCookie(w, &http.Cookie{
		Name: cookieName, Value: token, Path: "/", MaxAge: seconds,
		HttpOnly: true, Secure: true, SameSite: http.SameSiteStrictMode,
	})
	_, _ = io.WriteString(w, `{"ok":true}`)
}

// Protect leaves the static login page and its assets public.
func (s *Sessions) Protect(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		path := r.URL.Path
		if path != "/api" && !strings.HasPrefix(path, "/api/") {
			next.ServeHTTP(w, r)
			return
		}
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		var token string
		if cookie, err := r.Cookie(cookieName); err == nil {
			token = cookie.Value
		}
		if path == sessionPath && r.Method == http.MethodPost {
			s.login(w, r, token)
			return
		}
		logout := path == sessionPath && r.Method == http.MethodDelete
		s.mu.Lock()
		entry := s.expires[token]
		valid := s.now().Before(entry.until)
		enabled := s.password != nil
		if enabled && (!valid || logout) {
			w.Header().Set("X-Panel-Password", "1")
		}
		if !valid || logout {
			delete(s.expires, token)
		}
		s.mu.Unlock()
		switch {
		case !valid:
			problem(w, 401, "Войдите в панель iDrug Home")
		case logout:
			setSession(w, "", -1)
		case entry.password && (strings.HasPrefix(path, "/api/v1/wifi") || path == "/api/v1/connect"):
			problem(w, 403, "Войдите по ключу владельца")
		case path == passwordPath:
			if r.Method == http.MethodGet {
				_ = json.NewEncoder(w).Encode(map[string]bool{"ok": true, "enabled": enabled, "canChange": !entry.password})
			} else if entry.password {
				problem(w, 403, "Войдите по ключу владельца")
			} else {
				s.managePassword(w, r, token)
			}
		case path == sessionPath:
			w.Header().Set("Allow", "POST, DELETE")
			problem(w, 405, "Метод не поддерживается")
		default:
			next.ServeHTTP(w, r)
		}
	})
}

// Read exactly one property, rejecting duplicates and case variants that the
// default struct decoder would otherwise accept.
func parseCredential(body []byte) (string, string, bool) {
	d := json.NewDecoder(bytes.NewReader(body))
	open, err := d.Token()
	if err != nil || open != json.Delim('{') {
		return "", "", false
	}
	name, err := d.Token()
	if err != nil || (name != "key" && name != "password") {
		return "", "", false
	}
	value, err := d.Token()
	key, ok := value.(string)
	if err != nil || !ok {
		return "", "", false
	}
	end, err := d.Token()
	if err != nil || end != json.Delim('}') {
		return "", "", false
	}
	_, err = d.Token()
	return name.(string), key, err == io.EOF && utf8.Valid(body)
}

func readCredential(w http.ResponseWriter, r *http.Request) (string, string) {
	mt, params, err := mime.ParseMediaType(r.Header.Get("Content-Type"))
	if err != nil || len(r.Header.Values("Content-Type")) != 1 || mt != "application/json" ||
		(len(params) != 0 && (len(params) != 1 || !strings.EqualFold(params["charset"], "utf-8"))) {
		problem(w, 415, "Требуется формат application/json")
		return "", ""
	}
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 1024))
	var tooLarge *http.MaxBytesError
	if errors.As(err, &tooLarge) {
		problem(w, 413, "Слишком большой запрос")
		return "", ""
	}
	name, key, ok := parseCredential(body)
	if err != nil || !ok {
		problem(w, 400, "Укажите пароль или ключ владельца")
		return "", ""
	}
	return name, key
}

func (s *Sessions) login(w http.ResponseWriter, r *http.Request, old string) {
	name, key := readCredential(w, r)
	if name == "" {
		return
	}
	// Direct connections only. Never accept forwarded addresses for throttling.
	peer, _ := netip.ParseAddrPort(r.RemoteAddr)
	addr := peer.Addr().Unmap().WithZone("")
	var token string
	var status int
	duration := lifetime
	message := "Неверный ключ доступа"
	if name == "password" {
		token, status = s.loginPassword(addr, key, old)
		duration = passwordLifetime
		message = "Неверный пароль панели"
	} else {
		token, status = s.issue(addr, key, old)
	}
	switch status {
	case 200:
		setSession(w, token, int(duration/time.Second))
	case 401:
		problem(w, 401, message)
	case 503:
		problem(w, 503, "Вход временно недоступен. Повторите ещё раз")
	case 429:
		w.Header().Set("Retry-After", "60")
		problem(w, 429, "Слишком много попыток. Повторите через минуту")
	default:
		problem(w, 503, "Не удалось создать сеанс")
	}
}

func (s *Sessions) issue(addr netip.Addr, key, old string) (string, int) {
	s.mu.Lock()
	defer s.mu.Unlock()
	now := s.now()
	if limited(&s.failures, addr, now) {
		return "", 429
	}
	if !s.matches(key) {
		s.failures = append(s.failures, failure{addr, now})
		return "", 401
	}
	return s.createLocked(old, now, lifetime, false)
}

func limited(failures *[]failure, addr netip.Addr, now time.Time) bool {
	// One bounded sliding window also limits memory used by distinct IPs.
	kept := (*failures)[:0]
	count := 0
	for _, f := range *failures {
		if now.Sub(f.at) < time.Minute {
			kept = append(kept, f)
			if f.addr == addr {
				count++
			}
		}
	}
	*failures = kept
	return count >= perIP || len(kept) >= total
}

func (s *Sessions) createLocked(old string, now time.Time, duration time.Duration, password bool) (string, int) {
	var raw [32]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", 503
	}
	delete(s.expires, old)
	var oldest string
	for token, expiry := range s.expires {
		if !now.Before(expiry.until) {
			delete(s.expires, token)
		} else if oldest == "" || expiry.until.Before(s.expires[oldest].until) {
			oldest = token
		}
	}
	if len(s.expires) >= maxSessions {
		delete(s.expires, oldest)
	}
	token := hex.EncodeToString(raw[:])
	s.expires[token] = session{now.Add(duration), password}
	return token, 200
}

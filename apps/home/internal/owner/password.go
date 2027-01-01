package owner

import (
	"crypto/pbkdf2"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"io"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"
)

const (
	passwordPath     = "/api/v1/password"
	passwordLifetime = 30 * time.Minute
	saltSize         = 16
)

// v1: 16 random salt bytes followed by a 32-byte PBKDF2-HMAC-SHA256 verifier.
// A change of installation owner also invalidates the previous password.
func (s *Sessions) derive(password string, salt []byte) ([]byte, error) {
	return pbkdf2.Key(sha256.New, password, append(salt[:saltSize:saltSize], s.digest[:]...), 600000, sha256.Size)
}

// A missing or unreadable verifier disables only the optional password.
func loadPassword(path string) []byte {
	st, err := os.Lstat(path)
	if err != nil || !st.Mode().IsRegular() || st.Mode().Perm() != 0600 || st.Size() != saltSize+sha256.Size {
		return nil
	}
	b, err := os.ReadFile(path)
	if err != nil || len(b) != saltSize+sha256.Size {
		return nil
	}
	return b
}

func storePassword(path string, data []byte) error {
	if data == nil {
		err := os.Remove(path)
		if os.IsNotExist(err) {
			return nil
		}
		return err
	}
	f, err := os.CreateTemp(filepath.Dir(path), ".password-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	if _, err = f.Write(data); err == nil {
		err = f.Sync()
	}
	closeErr := f.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	return os.Rename(f.Name(), path)
}

// Never queue expensive work, and never hold the session lock during a KDF.
// Owner-key login, logout and normal traffic have a separate budget.
func (s *Sessions) loginPassword(addr netip.Addr, password, old string) (string, int) {
	if !s.passwordMu.TryLock() {
		return "", 503
	}
	defer s.passwordMu.Unlock()
	if limited(&s.passwordFailures, addr, s.now()) {
		return "", 429
	}
	record := s.password
	if record == nil {
		return "", 401
	}
	got, err := s.derive(password, record)
	if err != nil {
		return "", 503
	}
	if subtle.ConstantTimeCompare(got, record[saltSize:]) != 1 {
		s.passwordFailures = append(s.passwordFailures, failure{addr, s.now()})
		return "", 401
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.createLocked(old, s.now(), passwordLifetime, true)
}

func (s *Sessions) managePassword(w http.ResponseWriter, r *http.Request, token string) {
	var password string
	switch r.Method {
	case http.MethodPut:
		name, value := readCredential(w, r)
		if name == "" {
			return
		}
		n := utf8.RuneCountInString(value)
		if name != "password" || n < 15 || n > 128 || strings.TrimSpace(value) == "" || strings.IndexFunc(value, unicode.IsControl) >= 0 || s.matches(value) {
			problem(w, 400, "Придумайте отдельный пароль от 15 до 128 символов")
			return
		}
		password = value
	case http.MethodDelete:
	default:
		w.Header().Set("Allow", "GET, PUT, DELETE")
		problem(w, 405, "Метод не поддерживается")
		return
	}
	if !s.passwordMu.TryLock() {
		problem(w, 503, "Подождите несколько секунд и повторите")
		return
	}
	defer s.passwordMu.Unlock()
	var record []byte
	if password != "" {
		salt := make([]byte, saltSize)
		if _, err := rand.Read(salt); err != nil {
			problem(w, 503, "Не удалось создать пароль")
			return
		}
		key, err := s.derive(password, salt)
		if err != nil {
			problem(w, 503, "Не удалось создать пароль")
			return
		}
		record = append(salt, key...)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	entry := s.expires[token]
	if entry.password || !s.now().Before(entry.until) {
		problem(w, 401, "Войдите по ключу владельца")
		return
	}
	if err := storePassword(s.passwordPath, record); err != nil {
		problem(w, 503, "Не удалось обновить пароль панели")
		return
	}
	s.password = record
	s.passwordFailures = nil
	for id, entry := range s.expires {
		if entry.password {
			delete(s.expires, id)
		}
	}
	_, _ = io.WriteString(w, `{"ok":true}`)
}

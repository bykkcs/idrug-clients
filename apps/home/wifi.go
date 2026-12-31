package main

import (
	"bytes"
	"context"
	"crypto/rand"
	_ "embed"
	"encoding/hex"
	"encoding/json"
	"io"
	"mime"
	"net/http"
	"os/exec"
	"strings"
	"sync"
	"time"
	"unicode"
	"unicode/utf8"
)

//go:embed wifi.sh
var wifiProgram string

type wifiStatus struct {
	Radio24       *wifiRadio `json:"radio24,omitempty"`
	Radio5        *wifiRadio `json:"radio5,omitempty"`
	SSID24        string     `json:"ssid24"`
	SSID5         string     `json:"ssid5"`
	Enabled24     bool       `json:"enabled24"`
	Enabled5      bool       `json:"enabled5"`
	Security24    string     `json:"security24"`
	Security5     string     `json:"security5"`
	CanPassword24 bool       `json:"canPassword24"`
	CanPassword5  bool       `json:"canPassword5"`
	Editable      bool       `json:"editable"`
	Revision      string     `json:"revision"`
}

func wifiID(v string) bool {
	_, err := hex.DecodeString(v)
	return len(v) == 64 && err == nil
}

func wifiSSID(v string) bool {
	return len(v) > 0 && len(v) <= 32 && utf8.ValidString(v) && strings.TrimSpace(v) == v &&
		strings.IndexFunc(v, func(r rune) bool { return !unicode.IsPrint(r) || r == utf8.RuneError }) < 0
}

func wifiPassword(v string) bool {
	return v == "" || len(v) >= 8 && len(v) <= 63 && strings.IndexFunc(v, func(r rune) bool { return r < 32 || r > 126 }) < 0
}

func readWifiStatus(raw string) (wifiStatus, bool) {
	var s wifiStatus
	lines := strings.Split(raw, "\n")
	if (len(lines) != 10 && len(lines) != 14) || !wifiID(lines[9]) {
		return s, false
	}
	for i, flag := range []*bool{&s.Enabled24, &s.Enabled5, &s.Editable, &s.CanPassword24, &s.CanPassword5} {
		if lines[i] != "0" && lines[i] != "1" {
			return s, false
		}
		*flag = lines[i] == "1"
	}
	for i, name := range []*string{&s.SSID24, &s.SSID5} {
		data, err := hex.DecodeString(lines[i+5])
		if err != nil {
			return s, false
		}
		if wifiSSID(string(data)) {
			*name = string(data)
		} else {
			s.Editable = false
		}
	}
	for i, security := range []*string{&s.Security24, &s.Security5} {
		switch lines[i+7] {
		case "psk-mixed":
			*security = "WPA/WPA2"
		case "psk2":
			*security = "WPA2"
		case "sae":
			*security = "WPA3"
		case "sae-mixed":
			*security = "WPA2/WPA3"
		case "none":
			*security = "Открытая"
		case "owe":
			*security = "OWE"
		default:
			*security = "Другая"
		}
	}
	if len(lines) == 14 {
		s.Radio24 = parseRadio(lines[10], lines[11], 2, s.CanPassword24)
		s.Radio5 = parseRadio(lines[12], lines[13], 5, s.CanPassword5)
	}
	s.Revision = lines[9]
	s.Editable = s.Editable && s.Enabled24 && s.Enabled5
	return s, true
}

// Only strings with exact, unique names are accepted. Null must never silently
// turn into an instruction to keep a password.
func wifiBody(w http.ResponseWriter, r *http.Request, allowed ...string) map[string]string {
	mt, _, err := mime.ParseMediaType(r.Header.Get("Content-Type"))
	if err != nil || mt != "application/json" || len(r.Header.Values("Content-Type")) != 1 {
		reject(w, 415, "Требуется формат application/json")
		return nil
	}
	invalid := func() map[string]string { reject(w, 400, "Проверьте данные Wi-Fi"); return nil }
	raw, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 2048))
	if err != nil || !utf8.Valid(raw) {
		return invalid()
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	if t, err := dec.Token(); err != nil || t != json.Delim('{') {
		return invalid()
	}
	out := make(map[string]string)
	for dec.More() {
		t, err := dec.Token()
		k, ok := t.(string)
		if err != nil || !ok {
			return invalid()
		}
		found := false
		for _, valid := range allowed {
			if k == valid {
				found = true
				break
			}
		}
		if _, duplicate := out[k]; !found || duplicate {
			return invalid()
		}
		t, err = dec.Token()
		value, ok := t.(string)
		if err != nil || !ok {
			return invalid()
		}
		out[k] = value
	}
	if t, err := dec.Token(); err != nil || t != json.Delim('}') {
		return invalid()
	}
	if _, err := dec.Token(); err != io.EOF {
		return invalid()
	}
	return out
}

// The shell program is constant. Credentials are data on a private stdin pipe,
// never shell source, environment, arguments, or error text.
func runWifi(input string) string {
	ctx, cancel := context.WithTimeout(context.Background(), 18*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, "/bin/sh", "-c", wifiProgram)
	cmd.Env = []string{"LC_ALL=C", "PATH=/bin:/usr/bin:/sbin:/usr/sbin"}
	cmd.Stdin = strings.NewReader(input)
	cmd.WaitDelay = time.Second
	var text strings.Builder
	cmd.Stdout = &text
	if cmd.Run() != nil {
		return ""
	}
	return strings.TrimSuffix(text.String(), "\n")
}

func (a agent) registerWiFi(mux *http.ServeMux, opts options) {
	if opts.lan == "" || opts.owner == "" || opts.tlsDir == "" || opts.lanDevice == "" {
		return
	}
	a.wifiRoutes(mux, runWifi)
}

func (a agent) wifiRoutes(mux *http.ServeMux, run func(string) string) {
	var gate sync.Mutex
	query := func(w http.ResponseWriter, fields map[string]string, args ...string) (string, bool) {
		if !gate.TryLock() {
			reject(w, 409, "Настройки Wi-Fi уже проверяются. Повторите через несколько секунд")
			return "", false
		}
		defer gate.Unlock()
		if fields != nil {
			// Validate against the live capabilities under the same request lock.
			// Shell rechecks the revision before staging anything.
			status, ok := readWifiStatus(run("info\n"))
			if !ok || !status.Editable || status.Revision != args[1] {
				reject(w, 409, "Настройки изменились. Обновите Wi-Fi на вкладке «Сеть»")
				return "", false
			}
			changes, valid := radioPatch(fields, status)
			if !valid {
				reject(w, 400, "Проверьте канал, ширину, мощность и защиту обеих сетей")
				return "", false
			}
			args = append(args, changes...)
		}
		out := run(strings.Join(args, "\n") + "\n")
		switch out {
		case "STALE":
			reject(w, 409, "Настройки изменились. Прочитайте их с роутера заново")
		case "BUSY":
			reject(w, 409, "Проверьте обе основные сети Wi-Fi в LuCI и завершите другие изменения")
		case "SECURITY":
			reject(w, 400, "Для одного имени нужны одинаковые защита и пароль обеих сетей. Задайте одинаковый пароль или выберите разные имена.")
		case "UNSUPPORTED":
			reject(w, 400, "Для этой защиты смена пароля недоступна")
		case "WAIT":
			reject(w, 425, "Обе сети ещё не готовы. Повторите подтверждение через несколько секунд")
		case "EXPIRED":
			reject(w, 410, "Подтверждение недоступно. Проверьте подключение и настройки Wi-Fi")
		default:
			if args[0] == "info" || out == "OK" {
				return out, true
			}
			reject(w, 503, "Не удалось обновить настройки Wi-Fi")
		}
		return "", false
	}
	mux.HandleFunc("GET /api/v1/wifi", func(w http.ResponseWriter, r *http.Request) {
		out, ok := query(w, nil, "info")
		if !ok {
			return
		}
		status, ok := readWifiStatus(out)
		if !ok {
			reject(w, 503, "Не удалось прочитать Wi-Fi. Поддерживается Cudy WR3000S v1 с OpenWrt 24.10 или 25.12")
			return
		}
		reply(w, 200, status)
	})
	mux.HandleFunc("POST /api/v1/wifi/apply", func(w http.ResponseWriter, r *http.Request) {
		names := []string{"revision", "ssid24", "ssid5", "password24", "password5"}
		for _, band := range radioBands {
			for _, k := range radioKeys {
				names = append(names, k+band)
			}
		}
		fields := wifiBody(w, r, names...)
		if fields == nil {
			return
		}
		if !wifiID(fields["revision"]) {
			reject(w, 400, "Обновите настройки Wi-Fi")
			return
		}
		if !wifiSSID(fields["ssid24"]) || !wifiSSID(fields["ssid5"]) {
			reject(w, 400, "Имя Wi-Fi должно занимать от 1 до 32 байт без пробелов по краям")
			return
		}
		if !wifiPassword(fields["password24"]) || !wifiPassword(fields["password5"]) {
			reject(w, 400, "Пароль Wi-Fi должен содержать 8–63 печатных символа ASCII")
			return
		}
		var secret [32]byte
		rand.Read(secret[:])
		token := hex.EncodeToString(secret[:])
		args := []string{"apply", fields["revision"], token, fields["ssid24"], fields["ssid5"], fields["password24"], fields["password5"]}
		var radio map[string]string
		for _, key := range names[5:] {
			if _, present := fields[key]; present {
				radio = fields
				break
			}
		}
		if _, ok := query(w, radio, args...); !ok {
			return
		}
		a.events.record("info", "Изменения Wi-Fi ожидают подтверждения в течение двух минут.")
		reply(w, 200, map[string]any{"token": token, "seconds": 120})
	})
	mux.HandleFunc("POST /api/v1/wifi/confirm", func(w http.ResponseWriter, r *http.Request) {
		fields := wifiBody(w, r, "token")
		if fields == nil {
			return
		}
		if !wifiID(fields["token"]) {
			reject(w, 400, "Некорректное подтверждение Wi-Fi")
			return
		}
		if _, ok := query(w, nil, "confirm", fields["token"]); !ok {
			return
		}
		a.events.record("info", "Настройки Wi-Fi подтверждены и сохранены.")
		reply(w, 200, map[string]bool{"ok": true})
	})
}

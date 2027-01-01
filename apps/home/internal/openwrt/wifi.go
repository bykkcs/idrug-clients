package openwrt

import (
	"context"
	"encoding/json"
	"errors"
	"idrug.local/router/internal/imageboard"
	"io"
	"io/fs"
	"os/exec"
	"regexp"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"
)

// WiFiStatus reports active LAN access points, not saved radio configuration.
type WiFiStatus struct {
	SSID24     string `json:"ssid24"`
	SSID5      string `json:"ssid5"`
	Enabled24  bool   `json:"enabled24"`
	Enabled5   bool   `json:"enabled5"`
	Channel24  int    `json:"channel24,omitempty"`
	Channel5   int    `json:"channel5,omitempty"`
	Security24 string `json:"security24,omitempty"`
	Security5  string `json:"security5,omitempty"`
}

const (
	wifiTTL   = 15 * time.Second
	maxIWInfo = 16 << 10
)

type wifiReader struct {
	query  func(context.Context, string) ([]byte, error)
	last   time.Time
	cached *WiFiStatus
}

// Called under SystemReader.mu. Cache unavailable readings too, so concurrent
// clients cannot repeatedly start ubus on a busy or unsupported system.
func (w *wifiReader) sample(root fs.FS, board string, now time.Time) *WiFiStatus {
	if w.query == nil || !imageboard.Matches(board) {
		return nil
	}
	if w.last.IsZero() || now.Sub(w.last) >= wifiTTL {
		ctx, cancel := context.WithTimeout(context.Background(), time.Second)
		defer cancel()
		w.cached = w.read(ctx, root)
		w.last = now
	}
	if w.cached == nil {
		return nil
	}
	result := *w.cached
	return &result
}

var wifiDevice = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,14}$`)

// Only advertise security modes explicitly reported by iwinfo. Missing
// authentication information is never interpreted as an open network.
type radioProtection struct {
	Enabled        *bool
	WPA            []int
	Authentication []string
}

func (e radioProtection) label() string {
	if e.Enabled == nil {
		return ""
	}
	if !*e.Enabled {
		return "Открытая"
	}
	for _, method := range e.Authentication {
		if strings.EqualFold(method, "owe") {
			return "OWE"
		}
	}
	var mask int
	for _, version := range e.WPA {
		if version < 1 || version > 3 {
			return ""
		}
		mask |= 1 << (version - 1)
	}
	return [...]string{"", "WPA", "WPA2", "WPA/WPA2", "WPA3", "", "WPA2/WPA3", "WPA/WPA2/WPA3"}[mask]
}

func (w *wifiReader) read(ctx context.Context, root fs.FS) *WiFiStatus {
	const bridge = "sys/class/net/br-lan/brif"
	if _, err := fs.Stat(root, bridge); err != nil {
		return nil
	}
	var list struct{ Devices []string }
	if !w.fetch(ctx, "", &list) || list.Devices == nil || len(list.Devices) > 16 {
		return nil
	}
	var status WiFiStatus
	for _, name := range list.Devices {
		if !wifiDevice.MatchString(name) {
			return nil
		}
		if _, err := fs.Stat(root, bridge+"/"+name); err != nil {
			if errors.Is(err, fs.ErrNotExist) {
				continue
			}
			return nil
		}
		var info struct {
			Mode, SSID         string
			Frequency, Channel int
			Encryption         radioProtection
		}
		if !w.fetch(ctx, name, &info) || info.Mode == "" {
			return nil
		}
		if info.Mode != "Master" {
			continue
		}
		if info.SSID == "" || len(info.SSID) > 32 || strings.IndexFunc(info.SSID, func(r rune) bool { return !unicode.IsPrint(r) }) >= 0 {
			return nil
		}
		// Two APs on one LAN band give no reliable indication which is primary.
		switch {
		case info.Frequency >= 2412 && info.Frequency <= 2484 && !status.Enabled24:
			status.SSID24, status.Enabled24 = info.SSID, true
			if info.Channel >= 1 && info.Channel <= 14 {
				status.Channel24 = info.Channel
			}
			status.Security24 = info.Encryption.label()
		case info.Frequency >= 5000 && info.Frequency < 5925 && !status.Enabled5:
			status.SSID5, status.Enabled5 = info.SSID, true
			if info.Channel >= 32 && info.Channel <= 184 {
				status.Channel5 = info.Channel
			}
			status.Security5 = info.Encryption.label()
		default:
			return nil
		}
	}
	return &status
}

func (w *wifiReader) fetch(ctx context.Context, name string, dest any) bool {
	raw, err := w.query(ctx, name)
	return err == nil && ctx.Err() == nil && len(raw) <= maxIWInfo && utf8.Valid(raw) && json.Unmarshal(raw, dest) == nil
}

// Only the read-only iwinfo methods are used. A wireless configuration or
// network.wireless status dump can contain credentials.
func queryIWInfo(ctx context.Context, device string) ([]byte, error) {
	args := []string{"call", "iwinfo", "devices"}
	if device != "" {
		args = []string{"call", "iwinfo", "info", `{"device":"` + device + `"}`}
	}
	var stdout iwinfoOutput
	cmd := exec.CommandContext(ctx, "/bin/ubus", args...)
	cmd.Stdout = &stdout
	cmd.WaitDelay = 100 * time.Millisecond
	err := cmd.Run()
	return stdout, err
}

type iwinfoOutput []byte

func (b *iwinfoOutput) Write(p []byte) (int, error) {
	if len(*b)+len(p) > maxIWInfo {
		return 0, io.ErrShortWrite
	}
	*b = append(*b, p...)
	return len(p), nil
}

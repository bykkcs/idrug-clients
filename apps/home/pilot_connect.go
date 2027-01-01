package main

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"regexp"
	"strings"

	"idrug.local/router/internal/openwrt"
)

// The owner may supply credentials only for this one transport. In particular
// no path-bearing TLS options, listeners, dialers or arbitrary hosts are copied.
type connectOutbound struct {
	Type   string `json:"type"`
	Tag    string `json:"tag"`
	Server string `json:"server"`
	Port   int    `json:"server_port"`
	UUID   string `json:"uuid"`
	TLS    struct {
		Enabled    bool   `json:"enabled"`
		ServerName string `json:"server_name"`
		UTLS       struct {
			Enabled     bool   `json:"enabled"`
			Fingerprint string `json:"fingerprint"`
		} `json:"utls"`
		ALPN    []string `json:"alpn"`
		Reality struct {
			Enabled   bool   `json:"enabled"`
			PublicKey string `json:"public_key"`
			ShortID   string `json:"short_id"`
		} `json:"reality"`
	} `json:"tls"`
	Transport struct {
		Type    string `json:"type"`
		Host    string `json:"host"`
		Path    string `json:"path"`
		Mode    string `json:"mode"`
		Padding string `json:"x_padding_bytes"`
	} `json:"transport"`
}

var (
	connectUUID  = regexp.MustCompile(`^[a-fA-F0-9]{8}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{12}$`)
	connectShort = regexp.MustCompile(`^(?:[0-9a-fA-F]{2}){1,8}$`)
	connectDNS   = regexp.MustCompile(`^(?:[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,63}$`)
	connectField = regexp.MustCompile(`^[a-z_]+$`)
)

// encoding/json otherwise accepts duplicate names and case-insensitive aliases.
// This second pass runs only on a small, already decoded, fixed-shape object.
func connectUnique(d *json.Decoder) bool {
	token, err := d.Token()
	if err != nil {
		return false
	}
	kind, ok := token.(json.Delim)
	if !ok {
		return true
	}
	seen := map[string]bool{}
	for d.More() {
		if kind == '{' {
			t, err := d.Token()
			key, ok := t.(string)
			if err != nil || !ok || seen[key] || !connectField.MatchString(key) {
				return false
			}
			seen[key] = true
		}
		if !connectUnique(d) {
			return false
		}
	}
	_, err = d.Token()
	return err == nil
}

func connectProfile(raw []byte) []byte {
	var body struct {
		Scope    string          `json:"scope"`
		Outbound connectOutbound `json:"outbound"`
	}
	if len(raw) > 4096 || strictJSON(bytes.NewReader(raw), &body) != nil || !connectUnique(json.NewDecoder(bytes.NewReader(raw))) {
		return nil
	}
	if body.Scope != "home" {
		return nil
	}
	o := body.Outbound
	t, x := o.TLS, o.Transport
	key, err := base64.RawURLEncoding.Strict().DecodeString(t.Reality.PublicKey)
	if o.Type != "vless" || o.Tag != "iDrug" || o.Server != "media.speleozabros.ru" || o.Port != 443 || !connectUUID.MatchString(o.UUID) ||
		!t.Enabled || len(t.ServerName) > 253 || !connectDNS.MatchString(t.ServerName) || !t.UTLS.Enabled || (t.UTLS.Fingerprint != "chrome" && t.UTLS.Fingerprint != "firefox") ||
		len(t.ALPN) != 1 || t.ALPN[0] != "h2" || !t.Reality.Enabled || len(t.Reality.PublicKey) != 43 || err != nil || len(key) != 32 || !connectShort.MatchString(t.Reality.ShortID) ||
		x.Type != "xhttp" || len(x.Host) > 253 || !connectDNS.MatchString(x.Host) || x.Path != "/connect/community/" || x.Mode != "auto" || x.Padding != "100-1000" {
		return nil
	}
	data, _ := json.Marshal(o)
	return data
}

// The owner session authenticates the installer. DHCP additionally proves
// locality, without turning a phone's randomized MAC into a second credential.
func (p *pilot) connectMAC(remote string) string {
	peer, err := netip.ParseAddrPort(remote)
	ip := peer.Addr()
	if err != nil || peer.Port() == 0 || !ip.Is4() || !ip.IsPrivate() || !p.lan.Contains(ip) || ip == p.lan.Addr() || ip == p.lan.Masked().Addr() || !p.lan.Contains(ip.Next()) {
		return ""
	}
	clients, err := openwrt.Clients(p.leases)
	if err != nil {
		return ""
	}
	for _, c := range clients {
		if c.IP == ip.String() {
			return c.MAC
		}
	}
	return ""
}

func pilotStage(dir string, data []byte) (string, error) {
	f, err := os.CreateTemp(dir, ".pilot-*")
	if err != nil {
		return "", err
	}
	if _, err = f.Write(data); err == nil {
		err = f.Sync()
	}
	if e := f.Close(); err == nil {
		err = e
	}
	if err != nil {
		os.Remove(f.Name())
		return "", err
	}
	return f.Name(), nil
}

// Caller holds p.mu. Keep the previous inode until sing-box and nft both
// succeed, so rollback needs no additional flash allocation on a full disk.
func (p *pilot) installConnection(dir, peerMAC string, profile []byte, start func() error) bool {
	if peerMAC == "" {
		return false
	}
	path := filepath.Join(dir, "pilot-vless.json")
	device := filepath.Join(dir, "pilot-device")
	stage, err := pilotStage(dir, profile)
	if err != nil {
		return false
	}
	defer os.Remove(stage)
	prev := stage + ".previous"
	first := p.mac == ""
	if first {
		marker, err := pilotStage(dir, []byte(peerMAC+"\n"))
		if err != nil {
			return false
		}
		defer os.Remove(marker)
		if os.Link(marker, device) != nil {
			return false
		}
		if os.Link(stage, path) != nil {
			os.Remove(device)
			return false
		}
		p.mac = peerMAC
	} else {
		// Keep the original marker for existing installations and rollback.
		// Home routing is independent of the phone used to replace the key.
		fi, err := os.Lstat(path)
		if err != nil || !fi.Mode().IsRegular() {
			return false
		}
		marker, err := os.Lstat(device)
		if err != nil || !marker.Mode().IsRegular() || marker.Size() > 64 {
			return false
		}
		data, err := os.ReadFile(device)
		if err != nil || !strings.EqualFold(strings.TrimSpace(string(data)), p.mac) {
			return false
		}
		if os.Link(path, prev) != nil {
			return false
		}
		if os.Rename(stage, path) != nil {
			os.Remove(prev)
			return false
		}
	}
	old := p.run
	if start() == nil {
		if !first {
			os.Remove(prev)
		}
		return true
	}
	if first {
		os.Remove(path)
		os.Remove(device)
		p.mac = ""
	} else if os.Rename(prev, path) == nil && old != nil && p.run != old {
		_ = start()
	}
	return false
}

func (a agent) connectPilot(w http.ResponseWriter, r *http.Request) {
	p := a.pilot
	if p == nil {
		reject(w, 404, "Подключение на этом роутере недоступно")
		return
	}
	var raw json.RawMessage
	if !readBody(w, r, &raw) {
		return
	}
	profile := connectProfile(raw)
	if profile == nil {
		reject(w, 400, "Проверьте параметры подключения iDrug")
		return
	}
	p.mu.Lock()
	mac := p.connectMAC(r.RemoteAddr)
	if mac == "" {
		p.mu.Unlock()
		reject(w, 403, "Подключитесь к домашнему Wi-Fi и получите адрес от роутера")
		return
	}
	prev := p.run
	retry := false
	ok := p.installConnection(pilotDir, mac, profile, func() error {
		if retry {
			if prev == nil || prev.house == nil {
				return nil
			}
			return p.startLocked(true)
		}
		retry = true
		if p.wanted {
			return p.startLocked(true)
		}
		return p.switchLocked(true, true)
	})
	p.observeLocked()
	p.mu.Unlock()
	if !ok {
		reject(w, 503, "Не удалось включить подключение iDrug. Проверьте состояние роутера")
		return
	}
	reply(w, 200, p.status())
}

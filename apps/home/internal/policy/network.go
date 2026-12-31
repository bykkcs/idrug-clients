package policy

import (
	"errors"
	"net/netip"
	"strings"
	"unicode"
	"unicode/utf8"
)

// Network holds optional planning choices. It contains no credentials and
// does not change the router, DNS resolver, or route selection.
type Network struct {
	Name      string `json:"name,omitempty"`
	SSID      string `json:"ssid,omitempty"`
	Band      string `json:"band,omitempty"`
	Guest     string `json:"guest,omitempty"`
	DNS       string `json:"dns,omitempty"`
	CustomDNS string `json:"customDNS,omitempty"`
	OnFailure string `json:"onFailure,omitempty"`
}

func printable(s string) bool {
	return s != "" && strings.TrimSpace(s) == s && utf8.ValidString(s) &&
		strings.IndexFunc(s, func(r rune) bool { return !unicode.IsPrint(r) }) == -1
}

func validName(s string) bool {
	return utf8.RuneCountInString(s) <= 40 && printable(s)
}

func (n *Network) validate() error {
	if n.Name != "" && !validName(n.Name) {
		return errors.New("Используйте от 1 до 40 печатных символов в названии сети")
	}
	for _, ssid := range []string{n.SSID, n.Guest} {
		// SSIDs are limited in bytes, unlike display names.
		if ssid != "" && (len(ssid) > 32 || !printable(ssid)) {
			return errors.New("Название Wi-Fi должно содержать до 32 байт без пробелов по краям и управляющих символов")
		}
	}
	if n.SSID != "" && n.Guest == n.SSID {
		return errors.New("Укажите разные названия основной и гостевой сети Wi-Fi")
	}
	switch n.Band {
	case "", "both", "2.4", "5":
	default:
		return errors.New("Неизвестный диапазон Wi-Fi")
	}
	switch n.DNS {
	case "", "auto", "cloudflare", "quad9":
		if n.CustomDNS != "" {
			return errors.New("Адрес DNS можно задать только в ручном режиме")
		}
	case "custom":
		ip, err := netip.ParseAddr(n.CustomDNS)
		if err != nil || !ip.Is4() || ip.IsLoopback() || ip.IsUnspecified() ||
			ip.IsMulticast() || ip.As4() == [4]byte{255, 255, 255, 255} {
			return errors.New("Укажите IPv4-адрес DNS-сервера без порта и протокола")
		}
	default:
		return errors.New("Неизвестный режим DNS")
	}
	if n.OnFailure != "" && n.OnFailure != "block" && n.OnFailure != "direct" {
		return errors.New("Неизвестное действие при потере VPN")
	}
	return nil
}

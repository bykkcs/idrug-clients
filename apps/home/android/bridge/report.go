// Package bridge installs the verified iDrug Home panel on supported OpenWrt
// routers. The mobile app must confirm the SSH fingerprint before login.
package bridge

import (
	"errors"
	"fmt"
	"net/netip"
	"regexp"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"
)

// Report contains only non-secret fields. Free and Tmp are measured in KiB.
type Report struct {
	Board, Model, Version, Arch, Manager, Lan, ImageBoard, ImageTarget, ImageRevision, ImagePayload string
	Luci, Installed, Owner, Busy, NeedsEngine                                                       bool
	Free, Tmp                                                                                       int64
}

var (
	errHost   = errors.New("Введите локальный IPv4-адрес роутера, например 192.168.1.1")
	errReport = errors.New("Не удалось прочитать параметры OpenWrt. Проверьте прошивку и доступ по SSH")
	release   = regexp.MustCompile(`^(24\.10|25\.12)\.[0-9]+$`)
)

func privateIPv4(host string) bool {
	addr, err := netip.ParseAddr(host)
	return err == nil && addr.Is4() && addr.IsPrivate()
}

// Check explains whether a fresh install is possible. Install repeats this
// check on a new report from the authenticated router, never on a UI object.
func (r *Report) Check(host string, luci bool) error {
	if r == nil {
		return errReport
	}
	if !privateIPv4(host) {
		return errHost
	}
	if r.ImageBoard != "" {
		return errors.New("Используйте привязку предустановленной панели; переустановка пакета запрещена")
	}
	stock := r.Board == "cudy,wr3000s-v1" && r.Model == "Cudy WR3000S v1"
	uboot := r.Board == "cudy,wr3000s-v1-ubootmod" && r.Model == "Cudy WR3000S v1 (OpenWrt U-Boot layout)"
	switch {
	case !stock && !uboot:
		return errors.New("Для установки нужен Cudy WR3000S v1")
	case r.Arch != "aarch64_cortex-a53":
		return errors.New("Нужна архитектура aarch64_cortex-a53")
	case !release.MatchString(r.Version):
		return errors.New("Поддерживаются выпуски OpenWrt 24.10.x и 25.12.x")
	case strings.HasPrefix(r.Version, "24.") && r.Manager != "opkg", strings.HasPrefix(r.Version, "25.") && r.Manager != "apk":
		return errors.New("Проверьте менеджер пакетов. Для OpenWrt 24.10 нужен opkg, для 25.12 нужен apk")
	case r.Lan != host:
		return errors.New("Адрес подключения отличается от адреса LAN. Подключитесь по адресу домашней сети роутера")
	case r.Installed:
		return errors.New("iDrug Home уже установлен. Откройте панель с прежним ключом владельца")
	case r.Owner:
		return errors.New("На роутере уже есть ключ владельца. Установка остановлена, ключ сохранён")
	case r.Busy:
		return errors.New("Порт 9443 занят или недоступен для проверки")
	}
	overlay, tmp := int64(11), int64(6)
	if r.NeedsEngine {
		overlay, tmp = 30, 72
	}
	if luci && !r.Luci {
		overlay += 4
		tmp += 8
	}
	if r.Free < overlay*1024 || r.Tmp < tmp*1024 {
		return fmt.Errorf("Недостаточно места. Нужно минимум %d МиБ в /overlay и %d МиБ в /tmp", overlay, tmp)
	}
	return nil
}

// Fail closed on missing, duplicated or malformed fields. Unknown platforms
// still get a read-only report, with the reason for rejection supplied by Check.
func parseReport(text string) (*Report, error) {
	r := new(Report)
	seen := map[string]bool{}
	for line := range strings.SplitSeq(strings.TrimSuffix(text, "\n"), "\n") {
		key, v, ok := strings.Cut(line, "=")
		if !ok || seen[key] || len(v) > 256 || !utf8.ValidString(v) || strings.IndexFunc(v, func(c rune) bool { return !unicode.IsPrint(c) }) >= 0 {
			return nil, errReport
		}
		seen[key] = true
		switch key {
		case "IMAGE_BOARD":
			r.ImageBoard = v
		case "IMAGE_TARGET":
			r.ImageTarget = v
		case "IMAGE_REVISION":
			r.ImageRevision = v
		case "IMAGE_PAYLOAD":
			r.ImagePayload = v
		case "BOARD":
			r.Board = v
		case "MODEL":
			r.Model = v
		case "VERSION":
			r.Version = v
		case "ARCH":
			r.Arch = v
		case "MANAGER":
			r.Manager = v
		case "LAN":
			r.Lan = v
		case "FREE", "TMP":
			n, err := strconv.ParseUint(v, 10, 63)
			if err != nil {
				return nil, errReport
			}
			if key == "FREE" {
				r.Free = int64(n)
			} else {
				r.Tmp = int64(n)
			}
		case "LUCI", "INSTALLED", "OWNER", "BUSY", "NEEDS_ENGINE":
			if v != "1" && v != "0" {
				return nil, errReport
			}
			flag := v == "1"
			switch key {
			case "LUCI":
				r.Luci = flag
			case "INSTALLED":
				r.Installed = flag
			case "OWNER":
				r.Owner = flag
			case "BUSY":
				r.Busy = flag
			case "NEEDS_ENGINE":
				r.NeedsEngine = flag
			}
		default:
			return nil, errReport
		}
	}
	// Legacy probes returned the same twelve fields without an engine flag.
	delete(seen, "NEEDS_ENGINE")
	delete(seen, "IMAGE_BOARD")
	delete(seen, "IMAGE_TARGET")
	delete(seen, "IMAGE_REVISION")
	delete(seen, "IMAGE_PAYLOAD")
	if len(seen) != 12 {
		return nil, errReport
	}
	return r, nil
}

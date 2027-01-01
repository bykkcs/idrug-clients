package policy

import (
	"errors"
	"fmt"
)

// Traffic records planned settings only. Torrents are disallowed by default.
type Traffic struct {
	AllowTorrents bool                    `json:"allowTorrents,omitempty"`
	Limits        map[string]TrafficLimit `json:"limits,omitempty"`
}

// TrafficLimit uses zero to indicate an unlimited quota or rate.
type TrafficLimit struct {
	VPNMB      int `json:"vpnMB,omitempty"`
	DirectMB   int `json:"directMB,omitempty"`
	VPNMbps    int `json:"vpnMbps,omitempty"`
	DirectMbps int `json:"directMbps,omitempty"`
}

func (t *Traffic) validate() error {
	if len(t.Limits) > maxDevices {
		return fmt.Errorf("Допускаются лимиты для %d устройств", maxDevices)
	}
	for mac, limit := range t.Limits {
		if !validMAC(mac) {
			return errDevice
		}
		if limit.VPNMB < 0 || limit.VPNMB > 10_000_000 || limit.DirectMB < 0 || limit.DirectMB > 10_000_000 {
			return errors.New("Укажите лимит от 0 до 10 000 000 МБ")
		}
		if limit.VPNMbps < 0 || limit.VPNMbps > 10_000 || limit.DirectMbps < 0 || limit.DirectMbps > 10_000 {
			return errors.New("Укажите скорость от 0 до 10 000 Мбит/с")
		}
	}
	return nil
}

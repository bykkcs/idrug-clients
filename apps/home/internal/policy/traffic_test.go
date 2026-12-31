package policy

import (
	"fmt"
	"testing"
)

func TestTrafficLimits(t *testing.T) {
	limits := map[string]TrafficLimit{}
	c := Config{Default: "smart", Traffic: &Traffic{Limits: limits}}
	for _, invalid := range []TrafficLimit{
		{VPNMB: -1}, {VPNMB: 10_000_001}, {DirectMB: -1}, {DirectMB: 10_000_001},
		{VPNMbps: -1}, {VPNMbps: 10_001}, {DirectMbps: -1}, {DirectMbps: 10_001},
	} {
		limits[phone] = invalid
		if Validate(c) == nil {
			t.Errorf("accepted %+v", invalid)
		}
	}
	delete(limits, phone)
	for _, mac := range []string{"*", "02:00:00:00:00:aa"} {
		limits[mac] = TrafficLimit{}
		if Validate(c) == nil {
			t.Errorf("accepted MAC %q", mac)
		}
		delete(limits, mac)
	}
	for i := 0; i < 256; i++ {
		limits[fmt.Sprintf("02:00:00:00:00:%02X", i)] = TrafficLimit{VPNMB: 10_000_000, DirectMB: 10_000_000, VPNMbps: 10_000, DirectMbps: 10_000}
	}
	if err := Validate(c); err != nil {
		t.Fatal(err)
	}
	limits["02:00:00:00:01:00"] = TrafficLimit{}
	if Validate(c) == nil {
		t.Fatal("accepted 257 limits")
	}
}

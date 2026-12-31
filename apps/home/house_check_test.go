package main

import (
	"context"
	"idrug.local/router/internal/openwrt"
	"idrug.local/router/internal/policy"
	"maps"
	"net/netip"
	"os"
	"os/exec"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"
)

func TestHomeBindings(t *testing.T) {
	a, b, c, d, e := "02:00:00:00:00:01", "02:00:00:00:00:02", "02:00:00:00:00:03", "02:00:00:00:00:04", "02:00:00:00:00:05"
	lan := netip.MustParsePrefix("192.168.3.1/24")
	cfg := policy.Config{Devices: map[string]string{a: "block"}, Bypass: map[string]bool{a: true, b: true}, Services: []policy.ServiceRule{{Device: c}}, Lists: []policy.CustomList{{Devices: map[string]string{d: "vpn"}}}, Rules: []policy.Rule{{Device: "*"}}}
	all := []openwrt.Client{{MAC: a, IP: "192.168.3.4"}, {MAC: b, IP: "192.168.3.5"}, {MAC: c, IP: "192.168.3.6"}, {MAC: d, IP: "192.168.3.7"}, {MAC: e, IP: "192.168.3.8"}}
	got, bypass := houseBindings(cfg, all, lan)
	if !maps.Equal(got, map[string]string{a: all[0].IP, b: all[1].IP, c: all[2].IP, d: all[3].IP}) || !slices.Equal(bypass, []string{b}) {
		t.Fatal("personal policy")
	}
	all[2].IP = "192.168.3.255"
	all[3].IP = "192.168.4.10"
	got, _ = houseBindings(cfg, all, lan)
	if len(got) != 2 {
		t.Fatal("invalid leases")
	}
}

// Opt-in on-device preflight only. Never run the engine, send test traffic,
// write to flash or commit any nftables rules from this test.
func TestHomePreflightOnDevice(t *testing.T) {
	if os.Getenv("IDRUG_READONLY_PREFLIGHT") != "1" {
		t.Skip("only on owner-authorized device")
	}
	o := options{iface: "wan", owner: pilotDir + "owner.sha256", state: pilotDir + "plan.json", lanDevice: "br-lan", lan: os.Getenv("IDRUG_CHECK_LAN"), leases: "/tmp/dhcp.leases"}
	store, err := loadPlans(o)
	if err != nil {
		t.Fatal("plan unavailable")
	}
	p := newPilot(o, store)
	if p == nil {
		t.Fatal("unsupported")
	}
	if pid, err := strconv.Atoi(os.Getenv("IDRUG_RUNNING_PID")); err == nil {
		if !redirectReady(pid, p.lan.Addr()) {
			t.Fatal("cannot verify running listener")
		}
		t.Log("verified listener without traffic")
	}
	raw, err := os.ReadFile(pilotDir + "pilot-vless.json")
	if err != nil {
		t.Fatal("profile unavailable")
	}
	r := &pilotRun{}
	cfg, err := p.prepareHouse(store.read(), raw, r)
	if err != nil {
		t.Fatal(err)
	}
	t.Log("UDP", r.udp)
	if _, err := houseCommand(strings.ReplaceAll(r.house.rules()+houseRefresh([]netip.Addr{p.lan.Addr()}), houseTable, houseTable+"_dryrun"), houseNft, "-c", "-f", "-"); err != nil {
		t.Fatal("nft check")
	}
	path, err := pilotStage("/tmp", cfg)
	if err != nil {
		t.Fatal("space")
	}
	defer os.Remove(path)
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	if exec.CommandContext(ctx, box, "check", "-c", path).Run() != nil {
		t.Fatal("engine check")
	}
}

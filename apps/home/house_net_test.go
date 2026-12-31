//go:build linux

package main

import (
	"fmt"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"idrug.local/router/internal/policy"
)

func sampleHouse(t *testing.T, udp bool) *houseNet {
	t.Helper()
	const bypass = "02:10:22:33:44:55"
	const denied = "02:10:22:33:44:66"
	const special = "02:10:22:33:44:77"
	h, err := houseNetwork(netip.MustParsePrefix("192.168.77.1/24"), []string{bypass, denied}, udp)
	if err != nil {
		t.Fatal(err)
	}
	err = h.devices(map[string]string{bypass: "192.168.77.4", denied: "192.168.77.5", special: "192.168.77.6"}, policy.Config{
		Devices:  map[string]string{denied: "block"},
		Only:     map[string][]string{"02:10:22:33:44:88": {"youtube"}},
		Services: []policy.ServiceRule{{Device: special, Service: "youtube", Route: "direct"}},
		Bypass:   map[string]bool{bypass: true, denied: true},
	})
	if err != nil {
		t.Fatal(err)
	}
	return h
}

func TestHouseNetworkRules(t *testing.T) {
	for _, udp := range []bool{false, true} {
		r := sampleHouse(t, udp).rules()
		for _, want := range []string{"create table ip idrug_home", "timeout 30s", "skip_mac { 02:10:22:33:44:55 }", "deny_mac { 02:10:22:33:44:66 }", "02:10:22:33:44:77 . 192.168.77.6", "ether saddr . ip saddr @bindings", "ip saddr @client_ip counter drop", "ip saddr 192.168.77.0/24", "iifname @active", "ct status dnat", "meta l4proto tcp counter redirect to :38919", "th dport 53 counter redirect to :38918", "iifname \"lo\" ip saddr 192.168.77.1"} {
			if !strings.Contains(r, want) {
				t.Error(want)
			}
		}
		if strings.Contains(r, "tproxy ip to 127.0.0.1:38920") != udp || strings.Contains(r, "reject with icmp") == udp {
			t.Fatal("UDP mode")
		}
		for _, bad := range []string{"hook output", "flush ruleset", "inet fw4", "table ip6", "iifname \"wan\""} {
			if strings.Contains(r, bad) {
				t.Error(bad)
			}
		}
	}
	for _, raw := range []string{"not-a-mac", "FF:FF:FF:FF:FF:FF", "00:00:00:00:00:00", "02:10:22:33:44:55; flush ruleset"} {
		if _, err := houseNetwork(netip.MustParsePrefix("192.168.77.1/24"), []string{raw}, false); err == nil {
			t.Fatal(raw)
		}
	}
}

func TestHouseNetworkConflict(t *testing.T) {
	for _, spec := range []string{
		`{"table":{"family":"ip","name":"idrug_home","handle":11}}`,
		`{"chain":{"family":"inet","table":"podkop","hook":"prerouting"}}`,
		`{"rule":{"family":"inet","table":"fw4","expr":[{"redirect":{"port":3128}}]}}`,
	} {
		s, err := houseInspect([]byte(`{"nftables":[` + spec + `]}`))
		if err != nil || !s.conflict {
			t.Fatal(spec)
		}
	}
	if !housePolicyConflict([]byte("105: from all fwmark 0x1 lookup 105"), false) {
		t.Fatal("policy collision")
	}
}

// Optional kernel integration. The child starts in a fresh netns with no
// physical interfaces, empty nft state and a read-only OpenWrt userland.
// CGO_ENABLED=0 IDRUG_NFT_ROOTFS=/path/to/extracted/rootfs go test -run TestHouseNetwork
func TestHouseNetworkNamespace(t *testing.T) {
	if os.Getenv("IDRUG_HOUSE_GUEST") == "1" {
		if os.Getpid() != 1 && os.Getpid() != 2 {
			t.Fatal("not a private PID namespace")
		}
		listings, e := houseCommand("", houseIP, "-o", "link", "show")
		if e != nil || strings.Count(string(listings), "\n") != 1 || !strings.Contains(string(listings), "lo:") {
			t.Fatalf("unexpected namespace: %s %v", listings, e)
		}
		if raw, e := houseCommand("", houseNft, "list", "tables"); e != nil || len(raw) != 0 {
			t.Fatal("non-empty nft namespace")
		}
		ip := func(args string) {
			if data, e := exec.Command(houseIP, strings.Fields(args)...).CombinedOutput(); e != nil {
				t.Fatal(args, e, string(data))
			}
		}
		ip("link add name br-lan type dummy")
		ip("link set br-lan up")
		ip("addr add 192.168.77.1/24 dev br-lan")
		ip("link set lo up")
		if e := houseConflict(); e != nil {
			t.Fatal("initial conflict", e)
		}
		h := sampleHouse(t, false)
		nft := func(rules string, check bool) {
			args := []string{"-f", "-"}
			if check {
				args = append([]string{"-c"}, args...)
			}
			cmd := exec.Command(houseNft, args...)
			cmd.Stdin = strings.NewReader(rules)
			if out, e := cmd.CombinedOutput(); e != nil {
				t.Fatalf("%v %s", e, out)
			}
		}
		nft(h.rules(), true)
		nft(strings.Replace(h.rules(), "timeout 30s", "timeout 1s", 1), false)
		nft(houseRefresh([]netip.Addr{h.lan.Addr()}), false)
		active := func() bool {
			output, err := houseCommand("", houseNft, "list", "set", "ip", "idrug_home", "active")
			if err != nil {
				t.Fatal(err)
			}
			return strings.Contains(string(output), "br-lan")
		}
		if !active() {
			t.Fatal("missing interface in watchdog")
		}
		time.Sleep(1300 * time.Millisecond)
		if active() {
			t.Fatal("watchdog did not expire")
		}
		nft("delete table ip idrug_home\n", false)
		if e := h.start(); e != nil {
			t.Fatal("start", e)
		}
		if e := h.renew(); e != nil {
			t.Fatal("renew", e)
		}
		if e := houseConflict(); e != nil {
			t.Fatal("self conflict", e)
		}
		if e := h.stop(); e != nil {
			t.Fatal("stop", e)
		}
		if e := h.stop(); e != nil {
			t.Fatal("idempotent stop", e)
		}
		if houseIPChange("add", "route") != nil || houseIPChange("add", "rule") != nil {
			t.Fatal("UDP routes")
		}
		if e := houseConflict(); e == nil {
			t.Fatal("foreign rule not detected")
		}
		if houseIPChange("del", "rule") != nil || houseIPChange("del", "route") != nil {
			t.Fatal("UDP teardown")
		}
		if e := h.start(); e != nil {
			t.Fatal(e)
		}
		if e := houseCleanup(); e != nil {
			t.Fatal("cleanup", e)
		}
		nft("create table ip idrug_home\n", false)
		if h.renew() == nil {
			t.Fatal("renewing a replacement table")
		}
		if h.stop() != nil {
			t.Fatal("removed table did not stop cleanly")
		}
		if houseCleanup() == nil {
			t.Fatal("foreign table accepted")
		}
		raw, e := houseCommand("", houseNft, "list", "tables")
		if e != nil || !strings.Contains(string(raw), "ip idrug_home") {
			t.Fatal("foreign table lost")
		}
		return
	}
	root := os.Getenv("IDRUG_NFT_ROOTFS")
	if root == "" {
		t.Skip("requires OpenWrt x86_64 rootfs")
	}
	bin, e := os.Executable()
	if e != nil {
		t.Fatal(e)
	}
	root, e = filepath.Abs(root)
	if e != nil {
		t.Fatal(e)
	}
	cmd := exec.Command("bwrap", "--unshare-all", "--cap-add", "CAP_NET_ADMIN", "--uid", "0", "--gid", "0", "--die-with-parent", "--ro-bind", root, "/", "--tmpfs", "/tmp", "--dev", "/dev", "--proc", "/proc", "--ro-bind", bin, "/tmp/house-test", "--setenv", "IDRUG_HOUSE_GUEST", "1", "/tmp/house-test", "-test.run=^TestHouseNetworkNamespace$", "-test.v")
	if out, e := cmd.CombinedOutput(); e != nil {
		t.Fatal(e, string(out))
	} else {
		fmt.Print(string(out))
	}
}

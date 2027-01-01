package main

import (
	"bytes"
	"context"
	"net/netip"
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"

	"idrug.local/router/internal/policy"
)

func TestPilotOnlyServices(t *testing.T) {
	const (
		other    = "02:1D:00:00:00:24"
		empty    = "02:1D:00:00:00:25"
		blocked  = "02:1D:00:00:00:26"
		off      = "02:1D:00:00:00:27"
		fresh    = "192.168.7.88"
		overseas = "8.8.8.8"
		telegram = "149.154.167.50"
		vpn      = "idrug-vpn"
	)
	smart, err := builtInSmart()
	if err != nil {
		t.Fatal(err)
	}
	cfg := policy.Config{
		Default: "smart", Smart: smart,
		Devices: map[string]string{pilotTestMAC: "vpn", blocked: "block"},
		Bypass:  map[string]bool{blocked: true, off: true},
		Only: map[string][]string{
			pilotTestMAC: {"youtube", "telegram"}, other: {"blocked"}, empty: {}, blocked: {"youtube"}, off: {"youtube"},
		},
		Services: []policy.ServiceRule{
			{Device: pilotTestMAC, Service: "youtube", Route: "direct"},
			{Device: pilotTestMAC, Service: "telegram", Route: "direct"},
			{Device: pilotTestMAC, Service: "discord", Route: "vpn"},
			{Device: "*", Service: "steam", Route: "vpn"},
		},
		Rules: []policy.Rule{{Device: "*", Domain: "play.example.net", Route: "vpn"}},
	}
	lan := netip.MustParsePrefix(pilotTestLAN + "/24")
	clients := map[string]string{pilotTestMAC: pilotTestIP, other: "192.168.7.24", empty: "192.168.7.25", blocked: "192.168.7.26", off: "192.168.7.27"}
	build := func() []byte {
		t.Helper()
		raw, err := pilotHomeConfig(pilotTestPlan(t, cfg), clients, lan, []byte(pilotTestOut), true)
		if err != nil {
			t.Fatal(err)
		}
		return raw
	}
	raw := build()
	if path := os.Getenv("IDRUG_ONLY_CONFIG"); path != "" {
		if err := os.WriteFile(path, raw, 0600); err != nil {
			t.Fatal(err)
		}
	}
	if bin := os.Getenv("SING_BOX_BIN"); bin != "" {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		cmd := exec.CommandContext(ctx, bin, "--disable-color", "check", "-c", "stdin")
		cmd.Stdin = bytes.NewReader(raw)
		if output, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("sing-box check: %v %s", err, output)
		}
	}
	external, _, _ := strings.Cut(policy.SmartSites(), "\n")
	check := pilotRouteCheck(t, raw)
	for _, in := range []string{"idrug-lan", "idrug-udp"} {
		for _, host := range []string{"", "discord.com", "play.example.net", "store.steampowered.com", "www.twitch.tv", external} {
			check(in, pilotTestIP, host, overseas, "direct")
			check(in, fresh, host, overseas, vpn)
		}
		for _, host := range []string{"youtube.com", "redirector.googlevideo.com", "t.me"} {
			check(in, pilotTestIP, host, overseas, vpn)
			check(in, clients[other], host, overseas, "direct")
			check(in, clients[empty], host, overseas, "direct")
			check(in, clients[blocked], host, overseas, "reject")
			check(in, clients[off], host, overseas, "direct")
		}
		check(in, clients[other], external, overseas, vpn)
		check(in, clients[empty], external, overseas, "direct")
		check(in, pilotTestIP, "", telegram, vpn)
		check(in, clients[other], "", telegram, "direct")
		check(in, clients[empty], "", telegram, "direct")
		check(in, clients[blocked], "", telegram, "reject")
		check(in, clients[off], "", telegram, "direct")
	}
	check("idrug-dns", pilotTestIP, "store.steampowered.com", overseas, "hijack-dns")

	// Switching off only restores all the old personal and home exceptions.
	delete(cfg.Only, pilotTestMAC)
	restored := pilotRouteCheck(t, build())
	for _, in := range []string{"idrug-lan", "idrug-udp"} {
		restored(in, pilotTestIP, "youtube.com", overseas, "direct")
		restored(in, pilotTestIP, "", telegram, "direct")
		restored(in, pilotTestIP, "discord.com", overseas, vpn)
		restored(in, pilotTestIP, "play.example.net", overseas, vpn)
		restored(in, pilotTestIP, "", overseas, vpn)
	}
}

package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"strings"
	"time"
)

var (
	errHouseConflict = errors.New("Уже действует другая маршрутизация. Отключите её перед включением iDrug для дома")
	errHouseNet      = errors.New("Не удалось проверить или применить сетевые правила iDrug")
	errHouseUDP      = errors.New("На роутере нет поддержки прозрачного UDP")
)

// No shell or externally supplied paths. Bound execution and output so an
// oversized third-party firewall cannot exhaust the agent's memory.
type houseOutput struct{ data bytes.Buffer }

func (w *houseOutput) Write(p []byte) (int, error) {
	if w.data.Len()+len(p) > 2<<20 {
		return 0, errHouseNet
	}
	return w.data.Write(p)
}
func houseCommand(input, path string, args ...string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, path, args...)
	cmd.Stdin = strings.NewReader(input)
	var out houseOutput
	cmd.Stdout = &out
	if cmd.Run() != nil {
		return nil, errHouseNet
	}
	return out.data.Bytes(), nil
}

const houseNft = "/usr/sbin/nft"
const houseIP = "/sbin/ip"

type houseState struct {
	handle                      uint64
	owned, udp, pilot, conflict bool
}

// --terse omits set elements (large domain/IP lists). Ignore the old pilot
// for preflight only. Activation itself requires the pilot to be stopped.
func houseInspect(raw []byte) (houseState, error) {
	type object struct {
		Family, Name, Table, Hook, Chain string
		Handle                           uint64
		Expr                             []map[string]json.RawMessage
	}
	var dump struct {
		Nftables []struct{ Table, Chain, Rule *object }
	}
	var s houseState
	if json.Unmarshal(raw, &dump) != nil || dump.Nftables == nil {
		return s, errHouseNet
	}
	for _, item := range dump.Nftables {
		if t := item.Table; t != nil && t.Family == "ip" {
			switch t.Name {
			case "idrug_home":
				s.handle = t.Handle
			case "idrug_home_pixel":
				s.pilot = true
			}
		}
		if c := item.Chain; c != nil {
			if c.Family == "ip" && c.Table == "idrug_home" {
				switch c.Name {
				case "idrug_owned_v1":
					s.owned = true
				case "idrug_udp_v1":
					s.udp = true
				}
				continue
			}
			if c.Hook == "prerouting" && (c.Family == "inet" || c.Family == "ip") &&
				!(c.Family == "inet" && c.Table == "fw4") && !(c.Family == "ip" && c.Table == "idrug_home_pixel") {
				s.conflict = true
			}
		}
		if r := item.Rule; r != nil && r.Family == "inet" && r.Table == "fw4" {
			for _, expr := range r.Expr {
				if expr["tproxy"] != nil || expr["redirect"] != nil || (expr["dnat"] != nil && strings.Contains(r.Chain, "lan")) {
					s.conflict = true
				}
			}
		}
	}
	if s.handle != 0 && !s.owned {
		s.conflict = true
	}
	return s, nil
}

func readHouseState() (houseState, error) {
	raw, err := houseCommand("", houseNft, "-j", "-t", "list", "ruleset")
	if err != nil {
		return houseState{}, err
	}
	return houseInspect(raw)
}

const housePriority = "19431"

// OpenWrt's BusyBox ip accepts only one-byte table IDs.
const houseLookup = "219"
const houseProto = "245"

func housePolicyConflict(data []byte, allowOwn bool) bool {
	for _, line := range strings.Split(strings.TrimSpace(string(data)), "\n") {
		normalized := strings.Join(strings.Fields(line), " ")
		switch normalized {
		case "0: from all lookup local", "32766: from all lookup main", "32767: from all lookup default":
		case housePriority + ": from all fwmark " + houseMark + " iif br-lan lookup " + houseLookup:
			if !allowOwn {
				return true
			}
		default:
			return true
		}
	}
	return false
}

func housePreflight() (houseState, error) {
	s, err := readHouseState()
	if err != nil {
		return s, err
	}
	if s.conflict {
		return s, errHouseConflict
	}
	for _, service := range []string{"podkop", "passwall", "passwall2", "openclash", "nikki"} {
		if _, e := os.Stat("/etc/init.d/" + service); e != nil {
			continue
		}
		out, e := houseCommand("", "/bin/ubus", "-t", "2", "call", "service", "list", `{"name":"`+service+`"}`)
		var services map[string]struct {
			Instances map[string]struct{ Running bool }
		}
		if e != nil || json.Unmarshal(out, &services) != nil {
			return s, errHouseNet
		}
		for _, instance := range services[service].Instances {
			if instance.Running {
				return s, errHouseConflict
			}
		}
	}
	rules, e := houseCommand("", houseIP, "-4", "rule", "show")
	if e != nil {
		return s, errHouseNet
	}
	if housePolicyConflict(rules, s.udp && s.owned) {
		return s, errHouseConflict
	}
	return s, nil
}
func houseConflict() error { _, err := housePreflight(); return err }

func houseUDPAvailable() bool {
	// Do not install modules or change routes in a capability check.
	if _, e := os.Stat("/sys/module/nft_tproxy"); e != nil {
		return false
	}
	const probe = `create table ip idrug_check_udp
add chain ip idrug_check_udp test { type filter hook prerouting priority -151; }
add rule ip idrug_check_udp test udp dport != 53 tproxy ip to 127.0.0.1:38920
`
	_, err := houseCommand(probe, houseNft, "-c", "-f", "-")
	return err == nil
}

func houseIPChange(action, kind string) error {
	args := []string{"-4", kind, action}
	if kind == "rule" {
		args = append(args, "priority", housePriority, "iif", "br-lan", "fwmark", houseMark, "lookup", houseLookup)
	} else {
		args = append(args, "table", houseLookup, "local", "default", "dev", "lo", "proto", houseProto)
	}
	_, err := houseCommand("", houseIP, args...)
	return err
}

func (h *houseNet) start() error {
	state, err := housePreflight()
	if err != nil {
		return err
	}
	if state.handle != 0 || state.pilot {
		return errHouseConflict
	}
	if h.udp {
		if !houseUDPAvailable() {
			return errHouseUDP
		}
		routes, e := houseCommand("", houseIP, "-4", "route", "show", "table", "all")
		if e != nil || bytes.Contains(routes, []byte(" table "+houseLookup+" ")) {
			return errHouseConflict
		}
	}
	// create (never add/flush) in one atomic nft batch. The watchdog set
	// remains empty until both of the private policy-routing entries exist.
	if houseBatch(h.rules()) != nil {
		return errHouseNet
	}
	state, err = readHouseState()
	if err != nil || !state.owned || state.handle == 0 {
		return errHouseNet
	}
	h.handle = state.handle
	if h.udp {
		h.route = houseIPChange("add", "route") == nil
		h.rule = h.route && houseIPChange("add", "rule") == nil
		if !h.rule {
			_ = h.stop()
			return errHouseUDP
		}
	}
	if err = h.renew(); err != nil {
		_ = h.stop()
		return err
	}
	return nil
}

func (h *houseNet) renew() error {
	if h.handle == 0 {
		return errHouseNet
	}
	// A manual firewall reload can delete a table and reuse its name.
	// Never renew a replacement created by a different owner.
	out, err := houseCommand("", houseNft, "-j", "-t", "list", "table", "ip", "idrug_home")
	if err != nil {
		return errHouseNet
	}
	s, err := houseInspect(out)
	if err != nil || !s.owned || s.handle != h.handle || s.udp != h.udp {
		return errHouseConflict
	}
	ips, err := net.InterfaceAddrs()
	if err != nil {
		return errHouseNet
	}
	var addrs []netip.Addr
	found := false
	for _, iface := range ips {
		addr, e := netip.ParsePrefix(iface.String())
		if e == nil && addr.Addr().Is4() {
			addrs = append(addrs, addr.Addr())
			if addr.Addr() == h.lan.Addr() {
				found = true
			}
		}
	}
	if !found || houseBatch(houseRefresh(addrs)) != nil {
		return errHouseNet
	}
	return nil
}

// Remove only exact policy entries and the identified table. No blanket
// flushes, and no touches to fw4, dnsmasq, the system's main route or UCI.
func (h *houseNet) stop() error {
	if h == nil {
		return nil
	}
	var result error
	if h.handle != 0 {
		if houseBatch(fmt.Sprintf("delete table ip handle %d\n", h.handle)) != nil {
			s, err := readHouseState()
			if err != nil || s.handle == h.handle {
				return errHouseNet
			}
		}
		h.handle = 0
	}
	if h.rule {
		if houseIPChange("del", "rule") != nil {
			result = errHouseNet
		} else {
			h.rule = false
		}
	}
	if h.route {
		if houseIPChange("del", "route") != nil {
			result = errHouseNet
		} else {
			h.route = false
		}
	}
	return result
}

func houseCleanup() error {
	s, err := readHouseState()
	if err != nil || s.handle == 0 {
		return err
	}
	if !s.owned {
		return errHouseConflict
	}
	h := &houseNet{handle: s.handle, rule: s.udp, route: s.udp}
	return h.stop()
}

func houseBatch(cmd string) error {
	_, err := houseCommand(cmd, houseNft, "-f", "-")
	return err
}

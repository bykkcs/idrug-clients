// Package openwrt reads WAN counters and DHCP leases from files. Wi-Fi uses iwinfo via ubus.
package openwrt

import (
	"bufio"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode"
)

// Client is an active IPv4 lease, which does not imply current connectivity.
type Client struct {
	MAC     string         `json:"mac"`
	IP      string         `json:"ip"`
	Name    string         `json:"name"`
	Traffic *ClientTraffic `json:"traffic,omitempty"`
}

// ClientTraffic describes IPv4 internet traffic from the client's perspective.
// Compare two samples only if Since is equal and At has increased (Unix ms).
type ClientTraffic struct {
	RXBytes uint64 `json:"rxBytes"`
	TXBytes uint64 `json:"txBytes"`
	Since   int64  `json:"since"`
	At      int64  `json:"at"`
}

// Snapshot contains the cumulative counters of a single Linux network device.
// Counters can reset when the interface is recreated or the router reboots.
type Snapshot struct {
	Clients       []Client `json:"clients"`
	ClientTraffic string   `json:"clientTraffic,omitempty"`
	RXBytes       uint64   `json:"rxBytes"`
	TXBytes       uint64   `json:"txBytes"`
	MissingDHCP   bool     `json:"missingDHCP,omitempty"`
	MissingWAN    bool     `json:"missingWAN,omitempty"`
}

// Read reads dnsmasq's lease file (Unix expiry timestamps, zero for infinite)
// and /proc/net/dev. iface must be the kernel device name, e.g. pppoe-wan.
// Each reading is independent. A partial snapshot keeps the available data,
// with flags distinguishing missing sources from a valid empty or zero reading.
func Read(leasesPath, netDevPath, iface string) (Snapshot, error) {
	clients, dhcpErr := Clients(leasesPath)
	if dhcpErr != nil {
		clients = []Client{}
	}
	rx, tx, wanErr := WANCounters(netDevPath, iface)
	return Snapshot{
		Clients: clients, RXBytes: rx, TXBytes: tx,
		MissingDHCP: dhcpErr != nil, MissingWAN: wanErr != nil,
	}, errors.Join(dhcpErr, wanErr)
}

// WANCounters reads system counters without parsing leases a second time.
func WANCounters(netDevPath, iface string) (uint64, uint64, error) {
	if strings.TrimSpace(iface) == "" {
		return 0, 0, fmt.Errorf("missing WAN interface")
	}
	dev, err := os.Open(netDevPath)
	if err != nil {
		return 0, 0, fmt.Errorf("network counters: %w", err)
	}
	defer dev.Close()
	return readCounters(dev, iface)
}

// Clients is usable even when the WAN interface is temporarily unavailable.
func Clients(leasesPath string) ([]Client, error) {
	leases, err := os.Open(leasesPath)
	if err != nil {
		return nil, fmt.Errorf("dnsmasq leases: %w", err)
	}
	defer leases.Close()
	clients, err := readClients(leases, time.Now().Unix())
	if err != nil {
		return nil, fmt.Errorf("dnsmasq leases: %w", err)
	}
	return clients, nil
}

func readClients(r io.Reader, now int64) ([]Client, error) {
	type lease struct {
		client Client
		expiry int64
	}
	var leases []lease
	scanner := bufio.NewScanner(r)
	for scanner.Scan() {
		// expiry  hardware-address  IPv4  hostname  client-id
		fields := strings.Fields(scanner.Text())
		if len(fields) < 4 {
			continue
		}
		expiry, err := strconv.ParseInt(fields[0], 10, 64)
		if err != nil || expiry < 0 || (expiry != 0 && expiry <= now) {
			continue
		}
		mac, err := net.ParseMAC(fields[1])
		if err != nil || len(mac) != 6 || mac[0]&1 != 0 || mac.String() == "00:00:00:00:00:00" {
			continue
		}
		addr, err := netip.ParseAddr(fields[2])
		if err != nil || !addr.Is4() || !addr.IsGlobalUnicast() {
			continue
		}
		name := fields[3]
		if len(name) > 253 || strings.IndexFunc(name, func(c rune) bool {
			return !unicode.IsLetter(c) && !unicode.IsDigit(c) && !strings.ContainsRune("._-", c)
		}) >= 0 {
			name = ""
		}
		leases = append(leases, lease{Client{
			MAC: strings.ToUpper(mac.String()), IP: addr.String(), Name: name,
		}, expiry})
	}
	if err := scanner.Err(); err != nil {
		return nil, err
	}

	// Resolve conflicting assignments deterministically, preferring permanent
	// leases, then those with more time left. Break ties in file order.
	sort.SliceStable(leases, func(i, j int) bool {
		a, b := leases[i].expiry, leases[j].expiry
		if a == 0 || b == 0 {
			return a == 0 && b != 0
		}
		return a > b
	})
	clients := make([]Client, 0, len(leases))
	used := make(map[string]bool)
	for _, l := range leases {
		c := l.client
		if used[c.MAC] || used[c.IP] {
			continue
		}
		used[c.MAC], used[c.IP] = true, true
		clients = append(clients, c)
	}
	sort.Slice(clients, func(i, j int) bool { return clients[i].MAC < clients[j].MAC })
	return clients, nil
}

func readCounters(r io.Reader, iface string) (uint64, uint64, error) {
	scanner := bufio.NewScanner(r)
	for scanner.Scan() {
		line := scanner.Text()
		colon := strings.LastIndexByte(line, ':')
		if colon < 0 || strings.TrimSpace(line[:colon]) != iface {
			continue
		}
		fields := strings.Fields(line[colon+1:])
		// /proc/net/dev contains eight RX fields, then eight TX fields.
		if len(fields) < 16 {
			return 0, 0, fmt.Errorf("truncated counters for %q", iface)
		}
		rx, err := strconv.ParseUint(fields[0], 10, 64)
		if err != nil {
			return 0, 0, fmt.Errorf("RX bytes for %q: %w", iface, err)
		}
		tx, err := strconv.ParseUint(fields[8], 10, 64)
		if err != nil {
			return 0, 0, fmt.Errorf("TX bytes for %q: %w", iface, err)
		}
		return rx, tx, nil
	}
	if err := scanner.Err(); err != nil {
		return 0, 0, fmt.Errorf("network counters: %w", err)
	}
	return 0, 0, fmt.Errorf("interface %q not found", iface)
}

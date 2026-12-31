// Package policy previews route selection without changing the router's network.
package policy

import (
	"errors"
	"fmt"
	"maps"
	"math/bits"
	"slices"
	"strings"
)

type Config struct {
	Aliases  map[string]string   `json:"aliases,omitempty"`
	Default  string              `json:"default"`
	Devices  map[string]string   `json:"devices"`
	Bypass   map[string]bool     `json:"bypass,omitempty"`
	Only     map[string][]string `json:"only,omitempty"`
	Rules    []Rule              `json:"rules"`
	Services []ServiceRule       `json:"services,omitempty"`
	Network  *Network            `json:"network,omitempty"`
	Traffic  *Traffic            `json:"traffic,omitempty"`
	Smart    *Smart              `json:"smart,omitempty"`
	Lists    []CustomList        `json:"lists,omitempty"`
}

type Rule struct {
	Device string `json:"device"` // "*" applies to all devices.
	Domain string `json:"domain"`
	Route  string `json:"route"`
}

type ServiceRule struct {
	Device  string `json:"device"` // "*" applies to all devices.
	Service string `json:"service"`
	Route   string `json:"route"`
}

type Decision struct {
	Route   string `json:"route"`
	Source  string `json:"source"`
	Domain  string `json:"domain,omitempty"`
	Service string `json:"service,omitempty"`
}

const (
	maxDevices = 256
	maxRules   = 512
)

var (
	errDevice = errors.New("Укажите MAC-адрес в формате AA:BB:CC:DD:EE:FF")
	errDomain = errors.New("Введите домен строчными латинскими буквами без протокола и пути, например example.com")
)

// Keep validation and deterministic Xray output in sync.
var routeOrder = [...]string{"block", "direct", "smart", "vpn"}

func validRoute(route string) bool {
	return slices.Contains(routeOrder[:], route)
}

func validMAC(mac string) bool {
	if len(mac) != 17 {
		return false
	}
	for i := 0; i < len(mac); i++ {
		b := mac[i]
		if i%3 == 2 {
			if b != ':' {
				return false
			}
		} else if !(b >= '0' && b <= '9' || b >= 'A' && b <= 'F') {
			return false
		}
	}
	return true
}

// Require canonical ASCII (including already encoded IDNs). Validate directly
// on the source string to avoid allocating a slice of labels on every lookup.
func validDomain(domain string) bool {
	if len(domain) > 253 {
		return false
	}
	hasDot, numeric := false, true
	for {
		label, rest, more := strings.Cut(domain, ".")
		if len(label) == 0 || len(label) > 63 || label[0] == '-' || label[len(label)-1] == '-' {
			return false
		}
		for i := 0; i < len(label); i++ {
			b := label[i]
			if b >= '0' && b <= '9' {
				continue
			}
			if b != '-' && (b < 'a' || b > 'z') {
				return false
			}
			numeric = false
		}
		if !more {
			return hasDot && !numeric
		}
		domain, hasDot, numeric = rest, true, true
	}
}

// Index is an immutable snapshot. Concurrent readers can retain it across
// edits to the source config. One scope per device plus "*" for global rules.
type Index struct {
	fallback    string
	devices     map[string]string
	bypass      map[string]bool
	only        map[string][]string
	scopes      map[string]*scope
	smart       *Smart
	listDomains map[string]uint64 // suffix -> membership in named lists
}

type scope struct {
	manual   map[string]string // domain suffix -> route
	services map[string]string // service ID -> route
	lists    *listBindings
}

func (idx *Index) scopeFor(device string) *scope {
	s := idx.scopes[device]
	if s == nil {
		s = &scope{}
		idx.scopes[device] = s
	}
	return s
}

// NewIndex validates and snapshots routing data once per plan revision.
func NewIndex(c Config) (*Index, error) {
	if !validRoute(c.Default) {
		return nil, errors.New("Неизвестный маршрут по умолчанию")
	}
	if c.Network != nil {
		if err := c.Network.validate(); err != nil {
			return nil, err
		}
	}
	if c.Traffic != nil {
		if err := c.Traffic.validate(); err != nil {
			return nil, err
		}
	}
	if len(c.Devices) > maxDevices || len(c.Aliases) > maxDevices || len(c.Bypass) > maxDevices || len(c.Only) > maxDevices {
		return nil, fmt.Errorf("Допускается до %d настроек устройств", maxDevices)
	}
	if len(c.Rules) > maxRules {
		return nil, fmt.Errorf("Допускается до %d правил для доменов", maxRules)
	}
	if len(c.Services) > maxRules {
		return nil, fmt.Errorf("Допускается до %d правил для сервисов", maxRules)
	}
	for mac, name := range c.Aliases {
		if !validMAC(mac) {
			return nil, errDevice
		}
		if !validName(name) {
			return nil, errors.New("Используйте от 1 до 40 печатных символов в названии")
		}
	}
	for mac, route := range c.Devices {
		if !validMAC(mac) {
			return nil, errDevice
		}
		if !validRoute(route) {
			return nil, errors.New("Неизвестный маршрут устройства")
		}
	}
	for mac, enabled := range c.Bypass {
		if !validMAC(mac) {
			return nil, errDevice
		}
		if !enabled {
			return nil, errors.New("Для устройства без VPN допустимо только значение true")
		}
	}
	profile, err := c.Smart.snapshot()
	if err != nil {
		return nil, err
	}
	idx := &Index{
		fallback: c.Default,
		devices:  maps.Clone(c.Devices),
		bypass:   maps.Clone(c.Bypass),
		scopes:   make(map[string]*scope),
		smart:    profile,
	}
	if len(c.Only) > 0 {
		idx.only = make(map[string][]string, len(c.Only))
		for mac, ids := range c.Only {
			if !validMAC(mac) {
				return nil, errDevice
			}
			if ids == nil || len(ids) > len(catalog.domains) {
				return nil, errors.New("Укажите список сервисов устройства без повторов")
			}
			selected := slices.Clone(ids)
			slices.Sort(selected)
			for i, id := range selected {
				if catalog.domains[id] == nil {
					return nil, errors.New("Неизвестный сервис в списке устройства")
				}
				if i > 0 && selected[i-1] == id {
					return nil, errors.New("Сервис уже выбран для устройства")
				}
			}
			idx.only[mac] = selected
		}
	}
	for i, rule := range c.Rules {
		if rule.Device != "*" && !validMAC(rule.Device) {
			return nil, errDevice
		}
		if !validDomain(rule.Domain) {
			return nil, errDomain
		}
		if !validRoute(rule.Route) {
			return nil, fmt.Errorf("Неизвестный маршрут в правиле №%d", i+1)
		}
		s := idx.scopeFor(rule.Device)
		if s.manual == nil {
			s.manual = make(map[string]string)
		}
		if s.manual[rule.Domain] != "" {
			return nil, fmt.Errorf("Правило №%d повторяет домен для того же устройства или группы", i+1)
		}
		s.manual[rule.Domain] = rule.Route
	}
	for i, rule := range c.Services {
		if rule.Device != "*" && !validMAC(rule.Device) {
			return nil, errDevice
		}
		if catalog.domains[rule.Service] == nil {
			return nil, fmt.Errorf("Неизвестный сервис в правиле №%d", i+1)
		}
		if !validRoute(rule.Route) {
			return nil, fmt.Errorf("Неизвестный маршрут в правиле сервиса №%d", i+1)
		}
		s := idx.scopeFor(rule.Device)
		if s.services == nil {
			s.services = make(map[string]string)
		}
		if s.services[rule.Service] != "" {
			return nil, fmt.Errorf("Для этого устройства или группы уже есть правило сервиса №%d", i+1)
		}
		s.services[rule.Service] = rule.Route
	}
	if err := idx.loadLists(c.Lists); err != nil {
		return nil, err
	}
	return idx, nil
}

// Validate checks an entire proposed configuration before use or persistence.
func Validate(c Config) error {
	_, err := NewIndex(c)
	return err
}

// Resolve is the one-off interface. Use NewIndex for repeated queries.
func Resolve(c Config, device, domain string) (Decision, error) {
	idx, err := NewIndex(c)
	if err != nil {
		return Decision{}, err
	}
	return idx.Resolve(device, domain)
}

// Resolve looks up only suffixes of the query, independent of rule count.
// An empty domain skips exceptions. Device block outranks all exceptions.
func (idx *Index) Resolve(device, domain string) (Decision, error) {
	if !validMAC(device) {
		return Decision{}, errDevice
	}
	return idx.resolve(device, domain)
}

// ResolveNetwork checks shared rules for a site before a device has been added.
// Empty keys are never valid in the device and exception maps.
func (idx *Index) ResolveNetwork(domain string) (Decision, error) {
	return idx.resolve("", domain)
}

func (idx *Index) resolve(device, domain string) (Decision, error) {
	if domain != "" && !validDomain(domain) {
		return Decision{}, errDomain
	}
	d := idx.selectRule(device, domain)
	if d.Route == "smart" && idx.smart != nil {
		d = idx.smart.resolve(domain)
	}
	return d, nil
}

func (idx *Index) selectRule(device, domain string) Decision {
	route := idx.devices[device]
	if route == "block" {
		return Decision{Route: "block", Source: "device"}
	}
	if idx.bypass[device] {
		return Decision{Route: "direct", Source: "bypass"}
	}
	if selected, ok := idx.only[device]; ok {
		// Even an empty selection shadows *all* older exceptions and Smart.
		for suffix := domain; suffix != ""; _, suffix, _ = strings.Cut(suffix, ".") {
			if id := catalog.byDomain[suffix]; id != "" {
				if _, found := slices.BinarySearch(selected, id); found {
					return Decision{Route: "vpn", Source: "only", Service: id, Domain: suffix}
				}
				break
			}
		}
		if _, found := slices.BinarySearch(selected, blockedID); found {
			if suffix := blockedSuffix(domain); suffix != "" {
				return Decision{Route: "vpn", Source: "only", Service: blockedID, Domain: suffix}
			}
		}
		return Decision{Route: "direct", Source: "only"}
	}
	if domain != "" {
		if d := idx.match(idx.scopes[device], domain, false); d.Route != "" {
			return d
		}
		if d := idx.match(idx.scopes["*"], domain, true); d.Route != "" {
			return d
		}
	}
	if route != "" {
		return Decision{Route: route, Source: "device"}
	}
	return Decision{Route: idx.fallback, Source: "default"}
}

func (idx *Index) match(s *scope, domain string, global bool) Decision {
	d := idx.matchOrdinary(s, domain, global)
	if d.Route != "" {
		return d
	}
	if route := s.blockedRoute(); route != "" {
		if suffix := blockedSuffix(domain); suffix != "" {
			source := "service"
			if global {
				source = "global-service"
			}
			return Decision{Route: route, Source: source, Domain: suffix, Service: blockedID}
		}
	}
	return Decision{}
}

// Within one scope even a broad manual rule beats a more specific list,
// and even a broad list beats a service. Walk suffixes most-specific first.
// Xray handles the disjoint external service as a separate field.
func (idx *Index) matchOrdinary(s *scope, domain string, global bool) Decision {
	if s == nil {
		return Decision{}
	}
	manualSource, listSource, serviceSource := "rule", "list", "service"
	if global {
		manualSource, listSource, serviceSource = "global", "global-list", "global-service"
	}
	var best Decision
	for suffix := domain; suffix != ""; _, suffix, _ = strings.Cut(suffix, ".") {
		if route := s.manual[suffix]; route != "" {
			return Decision{Route: route, Source: manualSource, Domain: suffix}
		}
		if best.Source == listSource {
			continue
		}
		if s.lists != nil {
			if hit := idx.listDomains[suffix] & s.lists.mask; hit != 0 {
				// Validation guarantees at most one matching list per suffix.
				route := routeOrder[s.lists.routes[bits.TrailingZeros64(hit)]]
				best = Decision{Route: route, Source: listSource, Domain: suffix}
				continue
			}
		}
		if s.services != nil {
			if id := catalog.byDomain[suffix]; id != "" {
				if route := s.services[id]; route != "" {
					best = Decision{Route: route, Source: serviceSource, Domain: suffix, Service: id}
				}
			}
		}
	}
	return best
}

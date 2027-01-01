package policy

import (
	"encoding/binary"
	"errors"
	"maps"
	"net/netip"
	"slices"
	"sort"
	"strings"
)

const blockedMatcher = "ext:idrug-smart.dat:blocked"

// XrayRule is a routing.rules entry, not a complete Xray configuration.
type XrayRule struct {
	Type          string   `json:"type"`
	InboundTag    []string `json:"inboundTag"`
	SourceIP      []string `json:"sourceIP"`
	Domain        []string `json:"domain,omitempty"`
	OutboundTag   string   `json:"outboundTag"`
	IP            []string `json:"ip,omitempty"`
	DomesticFirst bool     `json:"-"`
}

// CompileXray builds a read-only fragment for a snapshot of active IPv4
// leases. Regenerate after lease changes. Unknown sources are deliberately
// outside its scope. The caller must provide the dedicated inbound, domain
// visibility, fallback rules and real outbounds for each idrug-* tag.
func CompileXray(c Config, clients map[string]string) ([]XrayRule, error) {
	idx, err := NewIndex(c)
	if err != nil {
		return nil, err
	}
	return idx.CompileXray(clients)
}

type clientPolicy struct {
	scope       *scope
	deviceRoute string
}

type policyGroup struct {
	clientPolicy
	ips []string
}

// CompileXray reuses the already validated index with a fresh lease snapshot.
func (idx *Index) CompileXray(clients map[string]string) ([]XrayRule, error) {
	fields, err := idx.CompileFields(clients)
	if err != nil {
		return nil, err
	}
	var out []XrayRule
	for _, field := range fields {
		if field.DomesticFirst {
			// Xray combines domain and address fields with AND. Use separate
			// entries so that either kind of domestic destination stays local.
			byName, byIP := fieldRule(field.SourceIP, "direct"), fieldRule(field.SourceIP, "direct")
			for _, d := range SmartDirectSuffixes() {
				byName.Domain = append(byName.Domain, "domain:"+d)
			}
			for _, d := range SmartDirectExact() {
				byName.Domain = append(byName.Domain, "full:"+d)
			}
			byIP.IP = SmartDirectIPv4()
			out = append(out, byName, byIP)
			field.DomesticFirst = false
		}
		out = append(out, field)
	}
	if out == nil {
		return []XrayRule{}, nil
	}
	return out, nil
}

// CompileFields lets the live engine reuse one compact domestic rule set
// instead of expanding thousands of CIDRs per group of devices.
func (idx *Index) CompileFields(clients map[string]string) ([]XrayRule, error) {
	macs := make([]string, 0, len(clients))
	seen := make(map[string]bool, len(clients))
	for mac, ip := range clients {
		if !validMAC(mac) {
			return nil, errDevice
		}
		addr, err := netip.ParseAddr(ip)
		if err != nil || !addr.Is4() || !addr.IsGlobalUnicast() {
			return nil, errors.New("Некорректный IPv4-адрес устройства")
		}
		if seen[ip] {
			return nil, errors.New("IPv4-адрес назначен нескольким устройствам")
		}
		seen[ip] = true
		macs = append(macs, mac)
	}
	slices.Sort(macs)

	out := []XrayRule{}
	var blocked, bypassed, independent []string
	var selected map[string][]string
	eligible := make([]string, 0, len(macs))
	global := idx.scopes["*"]
	var policies []policyGroup
	positions := make(map[clientPolicy]int)
	fallback := make(map[string][]string)
	var geographic []string
	for _, mac := range macs {
		ip := clients[mac]
		route := idx.devices[mac]
		if route == "block" {
			blocked = append(blocked, ip)
			continue
		}
		if idx.bypass[mac] {
			bypassed = append(bypassed, ip)
			continue
		}
		if ids, ok := idx.only[mac]; ok {
			independent = append(independent, ip)
			if selected == nil {
				selected = make(map[string][]string)
			}
			for _, id := range ids {
				selected[id] = append(selected[id], ip)
			}
			continue
		}
		if route == "" {
			route = idx.fallback
		}
		// Identical list bindings share a scope, so a list used on hundreds
		// of devices can still be resolved once per suffix.
		key := clientPolicy{scope: idx.scopes[mac], deviceRoute: route}
		pos, ok := positions[key]
		if !ok {
			pos = len(policies)
			positions[key] = pos
			policies = append(policies, policyGroup{clientPolicy: key})
		}
		policies[pos].ips = append(policies[pos].ips, ip)
		eligible = append(eligible, ip)
		if route == "smart" && idx.smart != nil {
			if idx.smart.domestic {
				geographic = append(geographic, ip)
				continue
			}
			route = idx.smart.Fallback
		}
		fallback[route] = append(fallback[route], ip)
	}
	if len(blocked) > 0 {
		out = append(out, fieldRule(blocked, "block"))
	}
	if len(bypassed) > 0 {
		out = append(out, fieldRule(bypassed, "direct"))
	}

	if len(independent) != 0 {
		// No shared field may capture the remainder of an independent device.
		// Group identical source sets so each service is emitted only once.
		groups := make(map[string]int)
		for _, id := range slices.Sorted(maps.Keys(selected)) {
			ips := selected[id]
			if id == blockedID {
				field := fieldRule(ips, "vpn")
				field.Domain = []string{blockedMatcher}
				out = append(out, field)
				continue
			}
			key := strings.Join(ips, ",")
			pos, found := groups[key]
			if !found {
				pos = len(out)
				groups[key] = pos
				out = append(out, fieldRule(ips, "vpn"))
			}
			for _, domain := range catalog.domains[id] {
				out[pos].Domain = append(out[pos].Domain, "domain:"+domain)
			}
		}
		out = append(out, fieldRule(independent, "direct"))
	}
	if len(eligible) == 0 {
		return out, nil
	}

	// Select the winning action at each suffix, then group domains only when
	// their sources and specificity levels match. A winning ancestor already
	// covers the child, so no additional entry is needed for that source.
	type group struct {
		level          int
		route, sources string
		deferred       bool
	}
	groups := make(map[group]int)
	byRoute := make(map[string][]int)
	var signature []byte
	var shared []XrayRule
	emit := func(ids []int, p pattern, route string, deferred bool) {
		key := group{level: p.level, route: route, deferred: deferred}
		if len(ids) != len(policies) {
			// Key by compact policy numbers, not repeated strings of IPs.
			signature = signature[:0]
			for _, id := range ids {
				signature = binary.AppendUvarint(signature, uint64(id))
			}
			key.sources = string(signature)
		}
		fields := &out
		if deferred {
			fields = &shared
		}
		pos, ok := groups[key]
		if !ok {
			pos = len(*fields)
			groups[key] = pos
			var sources []string
			switch {
			case len(ids) == len(policies):
				sources = eligible
			case len(ids) == 1:
				sources = policies[ids[0]].ips
			default:
				for _, id := range ids {
					sources = append(sources, policies[id].ips...)
				}
			}
			*fields = append(*fields, fieldRule(sources, route))
		}
		(*fields)[pos].Domain = append((*fields)[pos].Domain, "domain:"+p.domain)
	}
	var deferred []int
	for _, p := range idx.patterns(global, policies) {
		base := idx.matchOrdinary(global, p.domain, true)
		profile := idx.smart.resolve(p.domain)
		for i, policy := range policies {
			d := idx.matchOrdinary(policy.scope, p.domain, false)
			if d.Route == "" {
				d = base
				if d.Route == "" && profile.Service == blockedID {
					// The external field already handles the unqualified default.
					continue
				}
				if policy.scope.blockedRoute() != "" {
					// A personal service beats even a more specific shared
					// site or list. Keep the entire shared subtree (including
					// any inherited Smart service) on the same side of ext.
					if d.Route != "" || policy.deviceRoute == "smart" {
						deferred = append(deferred, i)
					}
					continue
				}
			}
			if route := idx.routeAt(p.domain, d, profile, policy.deviceRoute); route != "" {
				byRoute[route] = append(byRoute[route], i)
			}
		}
		if len(deferred) != 0 {
			if route := idx.routeAt(p.domain, base, profile, "smart"); route != "" {
				emit(deferred, p, route, true)
			}
			deferred = deferred[:0]
		}
		for _, route := range routeOrder {
			if ids := byRoute[route]; len(ids) != 0 {
				emit(ids, p, route, false)
				byRoute[route] = ids[:0]
			}
		}
	}
	var external map[string][]string
	for _, policy := range policies {
		if route := idx.externalRoute(policy.clientPolicy, global); route != "" {
			if external == nil {
				external = make(map[string][]string)
			}
			external[route] = append(external[route], policy.ips...)
		}
	}
	for _, route := range routeOrder {
		if ips := external[route]; len(ips) != 0 {
			field := fieldRule(ips, route)
			field.Domain = []string{blockedMatcher}
			out = append(out, field)
		}
	}
	out = append(out, shared...)
	if len(geographic) != 0 {
		generic := fieldRule(geographic, "vpn")
		generic.DomesticFirst = true
		out = append(out, generic)
	}
	for _, route := range routeOrder {
		if ips := fallback[route]; len(ips) != 0 {
			out = append(out, fieldRule(ips, route))
		}
	}
	return out, nil
}

// A single external matcher per outbound handles the entire large service.
// The device default only opts in when it delegates to an active home set.
func (idx *Index) externalRoute(policy clientPolicy, global *scope) string {
	route := policy.scope.blockedRoute()
	if route == "" {
		route = global.blockedRoute()
	}
	if route == "" {
		if policy.deviceRoute == "smart" && idx.smart != nil {
			return idx.smart.Services[blockedID]
		}
		return ""
	}
	if route == "smart" && idx.smart != nil {
		if selected := idx.smart.Services[blockedID]; selected != "" {
			return selected
		}
		return idx.smart.Fallback
	}
	return route
}

// Emit a suffix when the plan starts a rule there, or when an active Smart
// rule changes action there. For example, an explicit Smart rule for
// music.youtube.com still needs a field even if the profile matches youtube.com.
func (idx *Index) routeAt(domain string, rule, profile Decision, deviceRoute string) string {
	route := rule.Route
	if route == "" {
		route = deviceRoute
		if route == "" {
			route = idx.fallback
		}
	}
	if route == "smart" && (rule.Domain == domain || profile.Domain == domain) {
		return profile.Route
	}
	if rule.Domain == domain {
		return route
	}
	return ""
}

func fieldRule(ips []string, route string) XrayRule {
	if route != "direct" && route != "block" {
		route = "idrug-" + route
	}
	return XrayRule{Type: "field", InboundTag: []string{"idrug-lan"}, SourceIP: ips, OutboundTag: route}
}

type pattern struct {
	domain string
	level  int
}

// Xray stops at the first matching rule. Count configured ancestors instead
// of DNS labels so unrelated names of different lengths can share a rule.
// Names at the same level cannot be suffixes of one another.
func (idx *Index) patterns(global *scope, policies []policyGroup) []pattern {
	n := 0
	if global != nil {
		n = len(global.manual)
	}
	all := make(map[string]bool, n)
	var activeLists, smartLists uint64
	var smartParents map[string]bool
	if idx.smart != nil && idx.smart.Services[blockedID] != "" && idx.smart.Services[blockedID] != idx.smart.Fallback {
		smartParents = make(map[string]bool)
	}
	collect := func(s *scope) {
		if s == nil {
			return
		}
		if s.lists != nil {
			activeLists |= s.lists.mask
			if smartParents != nil {
				for i, code := range s.lists.routes {
					if routeOrder[code] == "smart" {
						smartLists |= s.lists.mask & (uint64(1) << i)
					}
				}
			}
		}
		for domain, route := range s.manual {
			all[domain] = true
			if smartParents != nil && route == "smart" {
				smartParents[domain] = true
			}
		}
		for id := range s.services {
			for _, domain := range catalog.domains[id] {
				all[domain] = true
			}
		}
	}
	collect(global)
	if idx.smart != nil {
		collect(&scope{services: idx.smart.Services})
	}
	for _, policy := range policies {
		collect(policy.scope)
	}
	for domain, membership := range idx.listDomains {
		if membership&activeLists != 0 {
			all[domain] = true
		}
		if membership&smartLists != 0 {
			smartParents[domain] = true
		}
	}
	// A site/list set to Smart can contain both external and ordinary
	// addresses. Only its external descendants need explicit exceptions
	// above the parent field. Never expand the entire asset into the index.
	if len(smartParents) > 0 {
		for rest := blockedSites; rest != ""; {
			domain, tail, _ := strings.Cut(rest, "\n")
			rest = tail
			for _, parent, _ := strings.Cut(domain, "."); parent != ""; _, parent, _ = strings.Cut(parent, ".") {
				if smartParents[parent] {
					all[domain] = true
					break
				}
			}
		}
	}
	list := make([]pattern, 0, len(all))
	for domain := range all {
		level := 0
		for _, suffix, _ := strings.Cut(domain, "."); suffix != ""; _, suffix, _ = strings.Cut(suffix, ".") {
			if all[suffix] {
				level++
			}
		}
		list = append(list, pattern{domain, level})
	}
	sort.Slice(list, func(i, j int) bool {
		if list[i].level != list[j].level {
			return list[i].level > list[j].level
		}
		return list[i].domain < list[j].domain
	})
	return list
}

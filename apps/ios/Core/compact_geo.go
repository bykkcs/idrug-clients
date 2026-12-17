package geodata

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"errors"
	"net/netip"
	"regexp"
	"slices"
	"sort"
	"strings"
	"sync/atomic"

	"github.com/xtls/xray-core/common/net"
)

const compactGeoMagic = "iDrugGeo2"

// CompactDomainSet stores domain rules as pointer-free sorted 64-bit FNV-1a hashes.
// 20,000 domains occupy ~160 KB instead of ~18 MiB of protobuf + MPH structures.
type CompactDomainSet struct {
	Suffix []uint64
	Exact  []uint64
	Substr []string
	Regex  []*regexp.Regexp
}

// CompactIPSet stores coalesced IPv4 ranges as packed (start<<32 | end) uint64s
// and exact 128-bit IPv6 ranges as [startHi, startLo, endHi, endLo] — zero GC pointers.
type CompactIPSet struct {
	V4 []uint64
	V6 [][4]uint64
}

type CompactGeo struct {
	Domains map[string]*CompactDomainSet
	IPs     map[string]*CompactIPSet
}

var ActiveCompactGeo atomic.Pointer[CompactGeo]

func lookupCompactIP(geo *CompactGeo, code string) *CompactIPSet {
	c := strings.ToLower(code)
	if set := geo.IPs[c]; set != nil {
		return set
	}
	if c == "ru" {
		return geo.IPs["ru-country"]
	}
	return nil
}

func hasCompactGeo(file, code string) bool {
	geo := ActiveCompactGeo.Load()
	if geo == nil {
		return false
	}
	c := strings.ToLower(code)
	if strings.Contains(strings.ToLower(file), "site") {
		return geo.Domains[c] != nil
	}
	return lookupCompactIP(geo, c) != nil
}

func fnv64aLower(s string) uint64 {
	var h uint64 = 14695981039346656037
	for i := 0; i < len(s); i++ {
		c := s[i]
		if c >= 'A' && c <= 'Z' {
			c += 'a' - 'A'
		}
		h ^= uint64(c)
		h *= 1099511628211
	}
	return h
}

func containsU64(sorted []uint64, target uint64) bool {
	if len(sorted) == 0 {
		return false
	}
	_, ok := slices.BinarySearch(sorted, target)
	return ok
}

func (d *CompactDomainSet) Match(domain string) bool {
	if d == nil || len(domain) == 0 {
		return false
	}
	// Strip trailing dot if present
	if domain[len(domain)-1] == '.' {
		domain = domain[:len(domain)-1]
	}
	if len(domain) == 0 {
		return false
	}
	if len(d.Exact) > 0 && containsU64(d.Exact, fnv64aLower(domain)) {
		return true
	}
	if len(d.Suffix) > 0 {
		if containsU64(d.Suffix, fnv64aLower(domain)) {
			return true
		}
		for i := 0; i < len(domain); i++ {
			if domain[i] == '.' && i+1 < len(domain) {
				if containsU64(d.Suffix, fnv64aLower(domain[i+1:])) {
					return true
				}
			}
		}
	}
	if len(d.Substr) > 0 || len(d.Regex) > 0 {
		lower := strings.ToLower(domain)
		for _, sub := range d.Substr {
			if strings.Contains(lower, sub) {
				return true
			}
		}
		for _, re := range d.Regex {
			if re.MatchString(lower) {
				return true
			}
		}
	}
	return false
}

func (s *CompactIPSet) MatchIP(ip net.IP) bool {
	if s == nil {
		return false
	}
	if v4 := ip.To4(); v4 != nil {
		if len(s.V4) == 0 {
			return false
		}
		val := uint32(v4[0])<<24 | uint32(v4[1])<<16 | uint32(v4[2])<<8 | uint32(v4[3])
		// Find first range whose end >= val
		idx := sort.Search(len(s.V4), func(i int) bool {
			return uint32(s.V4[i]) >= val
		})
		if idx < len(s.V4) {
			start := uint32(s.V4[idx] >> 32)
			return val >= start
		}
		return false
	}
	if len(ip) == 16 && len(s.V6) > 0 {
		hi := binary.BigEndian.Uint64(ip[:8])
		lo := binary.BigEndian.Uint64(ip[8:16])
		idx := sort.Search(len(s.V6), func(i int) bool {
			return cmpU128(s.V6[i][2], s.V6[i][3], hi, lo) >= 0
		})
		if idx < len(s.V6) {
			return cmpU128(hi, lo, s.V6[idx][0], s.V6[idx][1]) >= 0
		}
	}
	return false
}

func cmpU128(aHi, aLo, bHi, bLo uint64) int {
	if aHi < bHi {
		return -1
	}
	if aHi > bHi {
		return 1
	}
	if aLo < bLo {
		return -1
	}
	if aLo > bLo {
		return 1
	}
	return 0
}

func incU128(hi, lo uint64) (uint64, uint64, bool) {
	if lo < ^uint64(0) {
		return hi, lo + 1, true
	}
	if hi < ^uint64(0) {
		return hi + 1, 0, true
	}
	return hi, lo, false
}

func ipv6PrefixRange(ip16 []byte, bits int) [4]uint64 {
	hi := binary.BigEndian.Uint64(ip16[:8])
	lo := binary.BigEndian.Uint64(ip16[8:16])
	switch {
	case bits <= 0:
		return [4]uint64{0, 0, ^uint64(0), ^uint64(0)}
	case bits < 64:
		mask := (uint64(1) << (64 - bits)) - 1
		sHi := hi &^ mask
		return [4]uint64{sHi, 0, sHi | mask, ^uint64(0)}
	case bits == 64:
		return [4]uint64{hi, 0, hi, ^uint64(0)}
	case bits < 128:
		mask := (uint64(1) << (128 - bits)) - 1
		sLo := lo &^ mask
		return [4]uint64{hi, sLo, hi, sLo | mask}
	default:
		return [4]uint64{hi, lo, hi, lo}
	}
}

func mergeV4Ranges(ranges []uint64) []uint64 {
	if len(ranges) <= 1 {
		return ranges
	}
	slices.Sort(ranges)
	out := ranges[:0]
	curStart := uint32(ranges[0] >> 32)
	curEnd := uint32(ranges[0])
	for _, r := range ranges[1:] {
		s := uint32(r >> 32)
		e := uint32(r)
		if uint64(s) <= uint64(curEnd)+1 {
			if e > curEnd {
				curEnd = e
			}
		} else {
			out = append(out, uint64(curStart)<<32|uint64(curEnd))
			curStart, curEnd = s, e
		}
	}
	out = append(out, uint64(curStart)<<32|uint64(curEnd))
	return out
}

func mergeV6Ranges(ranges [][4]uint64) [][4]uint64 {
	if len(ranges) <= 1 {
		return ranges
	}
	slices.SortFunc(ranges, func(a, b [4]uint64) int {
		if c := cmpU128(a[0], a[1], b[0], b[1]); c != 0 {
			return c
		}
		return cmpU128(a[2], a[3], b[2], b[3])
	})
	out := ranges[:0]
	cur := ranges[0]
	for _, r := range ranges[1:] {
		nextHi, nextLo, ok := incU128(cur[2], cur[3])
		if cmpU128(r[0], r[1], cur[2], cur[3]) <= 0 || (ok && cmpU128(r[0], r[1], nextHi, nextLo) <= 0) {
			if cmpU128(r[2], r[3], cur[2], cur[3]) > 0 {
				cur[2], cur[3] = r[2], r[3]
			}
		} else {
			out = append(out, cur)
			cur = r
		}
	}
	out = append(out, cur)
	return out
}

func dedupSortedU64(s []uint64) []uint64 {
	if len(s) <= 1 {
		return s
	}
	slices.Sort(s)
	return slices.Compact(s)
}

// CompileCompactGeoFromJSON compiles a ResourceTable JSON ({"domain":{...},"ip":{...}})
// into the flat pointer-free binary format iDrugGeo1.
func CompileCompactGeoFromJSON(raw []byte) ([]byte, error) {
	var table struct {
		Domain map[string][]string `json:"domain"`
		IP     map[string][]string `json:"ip"`
	}
	if err := json.Unmarshal(raw, &table); err != nil {
		return nil, err
	}

	var buf bytes.Buffer
	buf.WriteString(compactGeoMagic)
	writeU32 := func(v uint32) {
		var b [4]byte
		binary.LittleEndian.PutUint32(b[:], v)
		buf.Write(b[:])
	}
	writeU64 := func(v uint64) {
		var b [8]byte
		binary.LittleEndian.PutUint64(b[:], v)
		buf.Write(b[:])
	}
	writeStr := func(s string) {
		writeU32(uint32(len(s)))
		buf.WriteString(s)
	}

	writeU32(uint32(len(table.Domain)))
	for code, entries := range table.Domain {
		var suffix, exact []uint64
		var substr, regexStr []string
		for _, e := range entries {
			if v, ok := strings.CutPrefix(e, "domain:"); ok && len(v) > 0 {
				suffix = append(suffix, fnv64aLower(v))
			} else if v, ok := strings.CutPrefix(e, "full:"); ok && len(v) > 0 {
				exact = append(exact, fnv64aLower(v))
			} else if v, ok := strings.CutPrefix(e, "keyword:"); ok && len(v) > 0 {
				substr = append(substr, strings.ToLower(v))
			} else if v, ok := strings.CutPrefix(e, "regexp:"); ok && len(v) > 0 {
				if _, err := regexp.Compile(v); err == nil {
					regexStr = append(regexStr, v)
				}
			} else if len(e) > 0 && !strings.Contains(e, ":") {
				suffix = append(suffix, fnv64aLower(e))
			}
		}
		suffix = dedupSortedU64(suffix)
		exact = dedupSortedU64(exact)

		writeStr(strings.ToLower(code))
		writeU32(uint32(len(suffix)))
		for _, h := range suffix {
			writeU64(h)
		}
		writeU32(uint32(len(exact)))
		for _, h := range exact {
			writeU64(h)
		}
		writeU32(uint32(len(substr)))
		for _, s := range substr {
			writeStr(s)
		}
		writeU32(uint32(len(regexStr)))
		for _, s := range regexStr {
			writeStr(s)
		}
	}

	writeU32(uint32(len(table.IP)))
	for code, entries := range table.IP {
		var v4 []uint64
		var v6 [][4]uint64
		for _, e := range entries {
			p, err := netip.ParsePrefix(e)
			if err != nil {
				if addr, err2 := netip.ParseAddr(e); err2 == nil {
					p = netip.PrefixFrom(addr, addr.BitLen())
				} else {
					continue
				}
			}
			p = p.Masked()
			addr := p.Addr()
			if addr.Is4() {
				b := addr.As4()
				start := uint32(b[0])<<24 | uint32(b[1])<<16 | uint32(b[2])<<8 | uint32(b[3])
				bits := p.Bits()
				var mask uint32
				if bits == 0 {
					mask = 0xFFFFFFFF
				} else {
					mask = (1 << (32 - bits)) - 1
				}
				end := start | mask
				v4 = append(v4, uint64(start)<<32|uint64(end))
			} else if addr.Is6() {
				b := addr.As16()
				v6 = append(v6, ipv6PrefixRange(b[:], p.Bits()))
			}
		}
		v4 = mergeV4Ranges(v4)
		v6 = mergeV6Ranges(v6)

		writeStr(strings.ToLower(code))
		writeU32(uint32(len(v4)))
		for _, r := range v4 {
			writeU64(r)
		}
		writeU32(uint32(len(v6)))
		for _, r := range v6 {
			writeU64(r[0])
			writeU64(r[1])
			writeU64(r[2])
			writeU64(r[3])
		}
	}

	return buf.Bytes(), nil
}

// LoadCompactGeo parses the flat binary format iDrugGeo1 in ~1ms with zero protobuf overhead.
func LoadCompactGeo(data []byte) (*CompactGeo, error) {
	if len(data) < len(compactGeoMagic)+8 || string(data[:len(compactGeoMagic)]) != compactGeoMagic {
		return nil, errors.New("invalid compact geo magic")
	}
	pos := len(compactGeoMagic)
	readU32 := func() (uint32, bool) {
		if pos+4 > len(data) {
			return 0, false
		}
		v := binary.LittleEndian.Uint32(data[pos : pos+4])
		pos += 4
		return v, true
	}
	readU64 := func() (uint64, bool) {
		if pos+8 > len(data) {
			return 0, false
		}
		v := binary.LittleEndian.Uint64(data[pos : pos+8])
		pos += 8
		return v, true
	}
	readStr := func() (string, bool) {
		n, ok := readU32()
		if !ok || pos+int(n) > len(data) {
			return "", false
		}
		s := string(data[pos : pos+int(n)])
		pos += int(n)
		return s, true
	}

	domCount, ok := readU32()
	if !ok || domCount > 64 {
		return nil, errors.New("invalid domain group count")
	}
	g := &CompactGeo{
		Domains: make(map[string]*CompactDomainSet, domCount),
		IPs:     make(map[string]*CompactIPSet),
	}
	for i := uint32(0); i < domCount; i++ {
		code, ok := readStr()
		if !ok {
			return nil, errors.New("truncated domain code")
		}
		sLen, ok := readU32()
		if !ok || sLen > 200000 {
			return nil, errors.New("invalid suffix count")
		}
		suffix := make([]uint64, sLen)
		for j := uint32(0); j < sLen; j++ {
			v, ok := readU64()
			if !ok {
				return nil, errors.New("truncated suffix")
			}
			suffix[j] = v
		}
		eLen, ok := readU32()
		if !ok || eLen > 200000 {
			return nil, errors.New("invalid exact count")
		}
		exact := make([]uint64, eLen)
		for j := uint32(0); j < eLen; j++ {
			v, ok := readU64()
			if !ok {
				return nil, errors.New("truncated exact")
			}
			exact[j] = v
		}
		subLen, ok := readU32()
		if !ok || subLen > 10000 {
			return nil, errors.New("invalid substr count")
		}
		var substr []string
		if subLen > 0 {
			substr = make([]string, subLen)
			for j := uint32(0); j < subLen; j++ {
				s, ok := readStr()
				if !ok {
					return nil, errors.New("truncated substr")
				}
				substr[j] = s
			}
		}
		reLen, ok := readU32()
		if !ok || reLen > 1000 {
			return nil, errors.New("invalid regex count")
		}
		var regexes []*regexp.Regexp
		if reLen > 0 {
			regexes = make([]*regexp.Regexp, 0, reLen)
			for j := uint32(0); j < reLen; j++ {
				s, ok := readStr()
				if !ok {
					return nil, errors.New("truncated regex")
				}
				if re, err := regexp.Compile(s); err == nil {
					regexes = append(regexes, re)
				}
			}
		}
		g.Domains[code] = &CompactDomainSet{Suffix: suffix, Exact: exact, Substr: substr, Regex: regexes}
	}

	ipCount, ok := readU32()
	if !ok || ipCount > 64 {
		return nil, errors.New("invalid ip group count")
	}
	for i := uint32(0); i < ipCount; i++ {
		code, ok := readStr()
		if !ok {
			return nil, errors.New("truncated ip code")
		}
		v4Len, ok := readU32()
		if !ok || v4Len > 200000 {
			return nil, errors.New("invalid v4 count")
		}
		v4 := make([]uint64, v4Len)
		for j := uint32(0); j < v4Len; j++ {
			v, ok := readU64()
			if !ok {
				return nil, errors.New("truncated v4")
			}
			v4[j] = v
		}
		v6Len, ok := readU32()
		if !ok || v6Len > 200000 {
			return nil, errors.New("invalid v6 count")
		}
		v6 := make([][4]uint64, v6Len)
		for j := uint32(0); j < v6Len; j++ {
			sHi, ok1 := readU64()
			sLo, ok2 := readU64()
			eHi, ok3 := readU64()
			eLo, ok4 := readU64()
			if !ok1 || !ok2 || !ok3 || !ok4 {
				return nil, errors.New("truncated v6")
			}
			v6[j] = [4]uint64{sHi, sLo, eHi, eLo}
		}
		g.IPs[code] = &CompactIPSet{V4: v4, V6: v6}
	}
	return g, nil
}

// --- DomainMatcher & IPMatcher adapters plugged into DomainReg / IPReg ---

type compactDomainEntry struct {
	idx uint32
	set *CompactDomainSet
}

type indexedHash struct {
	h   uint64
	idx uint32
}

type indexedStr struct {
	s   string
	idx uint32
}

type indexedRegex struct {
	re  *regexp.Regexp
	idx uint32
}

type compactDomainMatcher struct {
	geosites     []compactDomainEntry
	inlineSuffix []indexedHash
	inlineExact  []indexedHash
	inlineSubstr []indexedStr
	inlineRegex  []indexedRegex
}

func appendMatchesU64(sorted []indexedHash, target uint64, out []uint32) []uint32 {
	if len(sorted) == 0 {
		return out
	}
	i := sort.Search(len(sorted), func(i int) bool { return sorted[i].h >= target })
	for i < len(sorted) && sorted[i].h == target {
		out = append(out, sorted[i].idx)
		i++
	}
	return out
}

func hasMatchU64(sorted []indexedHash, target uint64) bool {
	if len(sorted) == 0 {
		return false
	}
	i := sort.Search(len(sorted), func(i int) bool { return sorted[i].h >= target })
	return i < len(sorted) && sorted[i].h == target
}

func (m *compactDomainMatcher) Match(input string) []uint32 {
	if len(input) == 0 {
		return nil
	}
	domain := input
	if domain[len(domain)-1] == '.' {
		domain = domain[:len(domain)-1]
	}
	if len(domain) == 0 {
		return nil
	}
	var res []uint32
	for _, e := range m.geosites {
		if e.set.Match(domain) {
			res = append(res, e.idx)
		}
	}
	if len(m.inlineExact) > 0 {
		res = appendMatchesU64(m.inlineExact, fnv64aLower(domain), res)
	}
	if len(m.inlineSuffix) > 0 {
		res = appendMatchesU64(m.inlineSuffix, fnv64aLower(domain), res)
		for i := 0; i < len(domain); i++ {
			if domain[i] == '.' && i+1 < len(domain) {
				res = appendMatchesU64(m.inlineSuffix, fnv64aLower(domain[i+1:]), res)
			}
		}
	}
	if len(m.inlineSubstr) > 0 || len(m.inlineRegex) > 0 {
		lower := strings.ToLower(domain)
		for _, sub := range m.inlineSubstr {
			if strings.Contains(lower, sub.s) {
				res = append(res, sub.idx)
			}
		}
		for _, re := range m.inlineRegex {
			if re.re.MatchString(lower) {
				res = append(res, re.idx)
			}
		}
	}
	return res
}

func (m *compactDomainMatcher) MatchAny(input string) bool {
	if len(input) == 0 {
		return false
	}
	domain := input
	if domain[len(domain)-1] == '.' {
		domain = domain[:len(domain)-1]
	}
	if len(domain) == 0 {
		return false
	}
	for _, e := range m.geosites {
		if e.set.Match(domain) {
			return true
		}
	}
	if len(m.inlineExact) > 0 && hasMatchU64(m.inlineExact, fnv64aLower(domain)) {
		return true
	}
	if len(m.inlineSuffix) > 0 {
		if hasMatchU64(m.inlineSuffix, fnv64aLower(domain)) {
			return true
		}
		for i := 0; i < len(domain); i++ {
			if domain[i] == '.' && i+1 < len(domain) {
				if hasMatchU64(m.inlineSuffix, fnv64aLower(domain[i+1:])) {
					return true
				}
			}
		}
	}
	if len(m.inlineSubstr) > 0 || len(m.inlineRegex) > 0 {
		lower := strings.ToLower(domain)
		for _, sub := range m.inlineSubstr {
			if strings.Contains(lower, sub.s) {
				return true
			}
		}
		for _, re := range m.inlineRegex {
			if re.re.MatchString(lower) {
				return true
			}
		}
	}
	return false
}

func sortIndexedHashes(s []indexedHash) {
	slices.SortFunc(s, func(a, b indexedHash) int {
		if a.h < b.h {
			return -1
		}
		if a.h > b.h {
			return 1
		}
		if a.idx < b.idx {
			return -1
		}
		if a.idx > b.idx {
			return 1
		}
		return 0
	})
}

func tryBuildCompactDomainMatcher(rules []*DomainRule) (DomainMatcher, bool) {
	geo := ActiveCompactGeo.Load()
	if geo == nil {
		return nil, false
	}
	usesGeo := false
	for _, r := range rules {
		if gs, ok := r.Value.(*DomainRule_Geosite); ok {
			if geo.Domains[strings.ToLower(gs.Geosite.Code)] != nil {
				usesGeo = true
			} else {
				// If a rule references an unknown geosite code, fall back cleanly.
				return nil, false
			}
		}
	}
	if !usesGeo {
		return nil, false
	}
	m := &compactDomainMatcher{}
	for i, r := range rules {
		switch v := r.Value.(type) {
		case *DomainRule_Geosite:
			if set := geo.Domains[strings.ToLower(v.Geosite.Code)]; set != nil {
				m.geosites = append(m.geosites, compactDomainEntry{idx: uint32(i), set: set})
			}
		case *DomainRule_Custom:
			val := v.Custom.Value
			switch v.Custom.Type {
			case Domain_Domain:
				m.inlineSuffix = append(m.inlineSuffix, indexedHash{h: fnv64aLower(val), idx: uint32(i)})
			case Domain_Full:
				m.inlineExact = append(m.inlineExact, indexedHash{h: fnv64aLower(val), idx: uint32(i)})
			case Domain_Substr:
				m.inlineSubstr = append(m.inlineSubstr, indexedStr{s: strings.ToLower(val), idx: uint32(i)})
			case Domain_Regex:
				if re, err := regexp.Compile(val); err == nil {
					m.inlineRegex = append(m.inlineRegex, indexedRegex{re: re, idx: uint32(i)})
				}
			}
		}
	}
	sortIndexedHashes(m.inlineSuffix)
	sortIndexedHashes(m.inlineExact)
	return m, true
}

type compactIPMatcher struct {
	sets    []*CompactIPSet
	reverse bool
}

func (m *compactIPMatcher) matchRaw(ip net.IP) bool {
	for _, s := range m.sets {
		if s.MatchIP(ip) {
			return true
		}
	}
	return false
}

func (m *compactIPMatcher) Match(ip net.IP) bool {
	hit := m.matchRaw(ip)
	if m.reverse {
		return !hit
	}
	return hit
}

func (m *compactIPMatcher) AnyMatch(ips []net.IP) bool {
	for _, ip := range ips {
		if m.Match(ip) {
			return true
		}
	}
	return false
}

func (m *compactIPMatcher) Matches(ips []net.IP) bool {
	if len(ips) == 0 {
		return false
	}
	for _, ip := range ips {
		if !m.Match(ip) {
			return false
		}
	}
	return true
}

func (m *compactIPMatcher) FilterIPs(ips []net.IP) (matched []net.IP, unmatched []net.IP) {
	for _, ip := range ips {
		if m.Match(ip) {
			matched = append(matched, ip)
		} else {
			unmatched = append(unmatched, ip)
		}
	}
	return matched, unmatched
}

func (m *compactIPMatcher) ToggleReverse() { m.reverse = !m.reverse }
func (m *compactIPMatcher) SetReverse(r bool) { m.reverse = r }

func tryBuildCompactIPMatcher(rules []*IPRule) (IPMatcher, bool) {
	geo := ActiveCompactGeo.Load()
	if geo == nil {
		return nil, false
	}
	usesGeo := false
	for _, r := range rules {
		switch v := r.Value.(type) {
		case *IPRule_Geoip:
			if v.Geoip.ReverseMatch {
				return nil, false
			}
			if lookupCompactIP(geo, v.Geoip.Code) != nil {
				usesGeo = true
			} else {
				return nil, false
			}
		case *IPRule_Custom:
			if v.Custom != nil && v.Custom.ReverseMatch {
				return nil, false
			}
		}
	}
	if !usesGeo {
		return nil, false
	}
	var sets []*CompactIPSet
	var inlineV4 []uint64
	var inlineV6 [][4]uint64
	for _, r := range rules {
		switch v := r.Value.(type) {
		case *IPRule_Geoip:
			if set := lookupCompactIP(geo, v.Geoip.Code); set != nil {
				sets = append(sets, set)
			}
		case *IPRule_Custom:
			if v.Custom == nil || v.Custom.Cidr == nil {
				continue
			}
			c := v.Custom.Cidr
			if len(c.Ip) == 4 {
				start := uint32(c.Ip[0])<<24 | uint32(c.Ip[1])<<16 | uint32(c.Ip[2])<<8 | uint32(c.Ip[3])
				var mask uint32
				if c.Prefix == 0 {
					mask = 0xFFFFFFFF
				} else if c.Prefix < 32 {
					mask = (1 << (32 - c.Prefix)) - 1
				}
				inlineV4 = append(inlineV4, uint64(start&^mask)<<32|uint64(start|mask))
			} else if len(c.Ip) == 16 {
				inlineV6 = append(inlineV6, ipv6PrefixRange(c.Ip, int(c.Prefix)))
			}
		}
	}
	if len(inlineV4) > 0 || len(inlineV6) > 0 {
		sets = append(sets, &CompactIPSet{V4: mergeV4Ranges(inlineV4), V6: mergeV6Ranges(inlineV6)})
	}
	return &compactIPMatcher{sets: sets}, true
}

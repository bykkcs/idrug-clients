package geodata

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"encoding/json/jsontext"
	"errors"
	"net/netip"
	"regexp"
	"slices"
	"sort"
	"strings"
	"sync/atomic"

	"github.com/xtls/xray-core/common/net"
)

const CompactGeoMagic = "iDrugGeo2"

// CompactDomainSet stores domain rules as pointer-free sorted 64-bit FNV-1a hashes.
// 20,000 domains occupy ~160 KB instead of ~18 MiB of protobuf + MPH structures.
type CompactDomainSet struct {
	Suffix []uint64
	Exact  []uint64
	Substr []string
	Regex  []*regexp.Regexp
}

// CompactIPSet stores coalesced IPv4 ranges as packed (start<<32 | end) uint64s
// and exact IPv6 ranges. Whole /64 blocks need only their high words.
type CompactIPSet struct {
	V4       []uint64
	V6       [][4]uint64
	v6High   [][2]uint64
	v6Single []uint64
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

func fnv64aLower[S ~[]byte | ~string](s S) uint64 {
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

// Precompute all FNV-64a label suffix hashes of a domain once on the stack.
// Eliminates O(geosites * labels) redundant hashing on Smart routing & DNS hot paths.
func computeDomainHashes(domain string, buf *[16]uint64) []uint64 {
	n := 0
	buf[n] = fnv64aLower(domain)
	n++
	for i := 0; i < len(domain) && n < len(buf); i++ {
		if domain[i] == '.' && i+1 < len(domain) {
			buf[n] = fnv64aLower(domain[i+1:])
			n++
		}
	}
	return buf[:n]
}

func (d *CompactDomainSet) matchWithHashes(domain string, hashes []uint64, fullHash uint64) bool {
	if d == nil {
		return false
	}
	if len(d.Exact) > 0 && containsU64(d.Exact, fullHash) {
		return true
	}
	if len(d.Suffix) > 0 {
		for _, h := range hashes {
			if containsU64(d.Suffix, h) {
				return true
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
	var hbuf [16]uint64
	hashes := computeDomainHashes(domain, &hbuf)
	return d.matchWithHashes(domain, hashes, hashes[0])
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
	if len(ip) == 16 && (len(s.V6) > 0 || len(s.v6High) > 0 || len(s.v6Single) > 0) {
		hi := binary.BigEndian.Uint64(ip[:8])
		if len(s.v6High) != 0 {
			idx := sort.Search(len(s.v6High), func(i int) bool { return s.v6High[i][1] >= hi })
			if idx < len(s.v6High) && hi >= s.v6High[idx][0] {
				return true
			}
		}
		if containsU64(s.v6Single, hi) {
			return true
		}
		if len(s.V6) == 0 {
			return false
		}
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

// Decode each group directly into its numeric representation. Swift often
// escapes "/" in CIDRs, so reuse one unquote buffer for the whole array.
func walkGeoStrings(raw []byte, visit func([]byte)) error {
	d := jsontext.NewDecoder(bytes.NewBuffer(raw), json.DefaultOptionsV1())
	if d.PeekKind() == 'n' {
		return nil
	}
	if d.PeekKind() != '[' {
		return errors.New("expected geo entry array")
	}
	if _, err := d.ReadToken(); err != nil {
		return err
	}
	var row []byte
	for d.PeekKind() != ']' {
		value, err := d.ReadValue()
		if err != nil {
			return err
		}
		switch value.Kind() {
		case 'n':
			continue // encoding/json decodes a null string element as "".
		case '"':
			row, err = jsontext.AppendUnquote(row[:0], value)
			if err != nil {
				// Preserve encoding/json's replacement of invalid UTF-8.
				var s string
				if err := json.Unmarshal(value, &s); err != nil {
					return err
				}
				row = append(row[:0], s...)
			}
			visit(row)
		default:
			return errors.New("expected geo entry string")
		}
	}
	_, err := d.ReadToken()
	return err
}

type compactDomains struct {
	suffix, exact []uint64
	substr, regex []string
}

func (group *compactDomains) UnmarshalJSON(raw []byte) error {
	// Counts are capacity hints only. The JSON decoder handles all escapes.
	n := min(200000, bytes.Count(raw, []byte(","))+1)
	full := min(n, bytes.Count(raw, []byte(`"full:`)))
	group.suffix = make([]uint64, 0, n-full)
	group.exact = make([]uint64, 0, full)
	return walkGeoStrings(raw, func(row []byte) {
		if v, ok := bytes.CutPrefix(row, []byte("domain:")); ok && len(v) > 0 {
			group.suffix = append(group.suffix, fnv64aLower(v))
		} else if v, ok := bytes.CutPrefix(row, []byte("full:")); ok && len(v) > 0 {
			group.exact = append(group.exact, fnv64aLower(v))
		} else if v, ok := bytes.CutPrefix(row, []byte("keyword:")); ok && len(v) > 0 {
			group.substr = append(group.substr, strings.ToLower(string(v)))
		} else if v, ok := bytes.CutPrefix(row, []byte("regexp:")); ok && len(v) > 0 {
			expr := string(v)
			if _, err := regexp.Compile(expr); err == nil {
				group.regex = append(group.regex, expr)
			}
		} else if len(row) > 0 && bytes.IndexByte(row, ':') < 0 {
			group.suffix = append(group.suffix, fnv64aLower(row))
		}
	})
}

type compactIPs struct {
	v4 []uint64
	v6 [][4]uint64
}

func (group *compactIPs) UnmarshalJSON(raw []byte) error {
	var n4, n6 int
	for entry := range bytes.SplitSeq(raw, []byte(",")) {
		if bytes.IndexByte(entry, ':') >= 0 {
			n6++
		} else {
			n4++
		}
	}
	group.v4 = make([]uint64, 0, min(n4, 200000))
	group.v6 = make([][4]uint64, 0, min(n6, 200000))
	return walkGeoStrings(raw, func(row []byte) {
		entry := string(row)
		p, err := netip.ParsePrefix(entry)
		if err != nil {
			addr, err := netip.ParseAddr(entry)
			if err != nil {
				return
			}
			p = netip.PrefixFrom(addr, addr.BitLen())
		}
		p = p.Masked()
		addr := p.Addr()
		if addr.Is4() {
			b := addr.As4()
			start := binary.BigEndian.Uint32(b[:])
			mask := ^uint32(0) >> p.Bits()
			group.v4 = append(group.v4, uint64(start)<<32|uint64(start|mask))
		} else if addr.Is6() {
			b := addr.As16()
			group.v6 = append(group.v6, ipv6PrefixRange(b[:], p.Bits()))
		}
	})
}

// CompileCompactGeoFromJSON compiles a ResourceTable into an iDrugGeo2 image.
func CompileCompactGeoFromJSON(raw []byte) ([]byte, error) {
	return CompileCompactGeoWithPrefix(raw, 0)
}

// CompileCompactGeoWithPrefix reserves space for the package header and JSON
// in the same allocation as the compiled geo image.
func CompileCompactGeoWithPrefix(raw []byte, prefixLen int) ([]byte, error) {
	if prefixLen < 0 || prefixLen > 16<<20 {
		return nil, errors.New("invalid compact geo prefix length")
	}
	var table struct {
		Domain map[string]compactDomains `json:"domain"`
		IP     map[string]compactIPs     `json:"ip"`
	}
	if err := json.Unmarshal(raw, &table); err != nil {
		return nil, err
	}

	size := prefixLen + len(CompactGeoMagic) + 8
	for code, group := range table.Domain {
		group.suffix = dedupSortedU64(group.suffix)
		group.exact = dedupSortedU64(group.exact)
		table.Domain[code] = group
		size += 20 + len(strings.ToLower(code)) + 8*(len(group.suffix)+len(group.exact))
		for _, rows := range [][]string{group.substr, group.regex} {
			for _, row := range rows {
				size += 4 + len(row)
			}
		}
	}
	for code, group := range table.IP {
		group.v4 = mergeV4Ranges(group.v4)
		group.v6 = mergeV6Ranges(group.v6)
		table.IP[code] = group
		size += 12 + len(strings.ToLower(code)) + 8*len(group.v4) + 32*len(group.v6)
	}

	buf := bytes.NewBuffer(make([]byte, prefixLen, size))
	buf.WriteString(CompactGeoMagic)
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
	for code, group := range table.Domain {
		writeStr(strings.ToLower(code))
		for _, hashes := range [][]uint64{group.suffix, group.exact} {
			writeU32(uint32(len(hashes)))
			for _, h := range hashes {
				writeU64(h)
			}
		}
		for _, rows := range [][]string{group.substr, group.regex} {
			writeU32(uint32(len(rows)))
			for _, row := range rows {
				writeStr(row)
			}
		}
	}

	writeU32(uint32(len(table.IP)))
	for code, group := range table.IP {
		writeStr(strings.ToLower(code))
		writeU32(uint32(len(group.v4)))
		for _, r := range group.v4 {
			writeU64(r)
		}
		writeU32(uint32(len(group.v6)))
		for _, r := range group.v6 {
			for _, v := range r {
				writeU64(v)
			}
		}
	}
	return buf.Bytes(), nil
}

// LoadCompactGeo copies iDrugGeo2 into Go-owned memory. The caller may release
// the package as soon as the tunnel has started.
func LoadCompactGeo(data []byte) (*CompactGeo, error) {
	return loadCompactGeo(data, false)
}

// InspectCompactGeo validates the cached binary and returns just the group
// names. The configuration parser only uses these to resolve geo references.
func InspectCompactGeo(data []byte) (*CompactGeo, error) {
	return loadCompactGeo(data, true)
}

func loadCompactGeo(data []byte, inspect bool) (*CompactGeo, error) {
	if len(data) < len(CompactGeoMagic)+8 || string(data[:len(CompactGeoMagic)]) != CompactGeoMagic {
		return nil, errors.New("invalid compact geo magic")
	}
	pos := len(CompactGeoMagic)
	readU32 := func() (uint32, bool) {
		if len(data)-pos < 4 {
			return 0, false
		}
		v := binary.LittleEndian.Uint32(data[pos:])
		pos += 4
		return v, true
	}
	readStr := func() (string, bool) {
		n, ok := readU32()
		if !ok || uint64(n) > uint64(len(data)-pos) {
			return "", false
		}
		s := string(data[pos : pos+int(n)])
		pos += int(n)
		return s, true
	}
	// Check the entire array before allocating, including for truncated input.
	readArray := func(width int, label string) ([]byte, error) {
		n, ok := readU32()
		if !ok || n > 200000 {
			return nil, errors.New("invalid " + label + " count")
		}
		if int(n) > (len(data)-pos)/width {
			return nil, errors.New("truncated " + label)
		}
		start := pos
		pos += int(n) * width
		return data[start:pos], nil
	}
	readWords := func(label string) ([]uint64, error) {
		raw, err := readArray(8, label)
		if err != nil {
			return nil, err
		}
		var words []uint64
		if !inspect {
			words = make([]uint64, len(raw)/8)
		}
		var previous uint64
		for i := 0; i < len(raw)/8; i++ {
			v := binary.LittleEndian.Uint64(raw[8*i:])
			if label == "v4" {
				start, end := uint32(v>>32), uint32(v)
				if start > end || (i > 0 && start <= uint32(previous)) {
					return nil, errors.New("invalid compact v4 ranges")
				}
			} else if i > 0 && v < previous {
				return nil, errors.New("unsorted compact domain hashes")
			}
			if !inspect {
				words[i] = v
			}
			previous = v
		}
		return words, nil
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
		suffix, err := readWords("suffix")
		if err != nil {
			return nil, err
		}
		exact, err := readWords("exact")
		if err != nil {
			return nil, err
		}
		subLen, ok := readU32()
		if !ok || subLen > 10000 {
			return nil, errors.New("invalid substr count")
		}
		var substr []string
		if !inspect && subLen > 0 {
			substr = make([]string, subLen)
		}
		for j := uint32(0); j < subLen; j++ {
			s, ok := readStr()
			if !ok {
				return nil, errors.New("truncated substr")
			}
			if !inspect {
				substr[j] = s
			}
		}
		reLen, ok := readU32()
		if !ok || reLen > 1000 {
			return nil, errors.New("invalid regex count")
		}
		var regexes []*regexp.Regexp
		if !inspect && reLen > 0 {
			regexes = make([]*regexp.Regexp, 0, reLen)
		}
		for j := uint32(0); j < reLen; j++ {
			s, ok := readStr()
			if !ok {
				return nil, errors.New("truncated regex")
			}
			re, err := regexp.Compile(s)
			if err != nil {
				if inspect {
					return nil, errors.New("invalid compact regex")
				}
				continue
			}
			if !inspect {
				regexes = append(regexes, re)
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
		v4, err := readWords("v4")
		if err != nil {
			return nil, err
		}
		raw, err := readArray(32, "v6")
		if err != nil {
			return nil, err
		}
		set := &CompactIPSet{V4: v4}
		if err := set.decodeV6(raw, inspect); err != nil {
			return nil, err
		}
		g.IPs[code] = set
	}
	if inspect && pos != len(data) {
		return nil, errors.New("trailing compact geo data")
	}
	return g, nil
}

// Most IPv6 ranges cover whole /64s. In that case the low start and end
// words are always zero and all ones respectively, and need no storage.
// A single /64 also has identical high words. Splitting the validated
// ranges preserves sort order within each of the three slices.
func (s *CompactIPSet) decodeV6(raw []byte, inspect bool) error {
	word := binary.LittleEndian.Uint64
	var whole, single int
	var prevHi, prevLo uint64
	for offset := 0; offset < len(raw); offset += 32 {
		b := raw[offset:]
		startHi, startLo, endHi, endLo := word(b), word(b[8:]), word(b[16:]), word(b[24:])
		if cmpU128(startHi, startLo, endHi, endLo) > 0 || (offset > 0 && cmpU128(startHi, startLo, prevHi, prevLo) <= 0) {
			return errors.New("invalid compact v6 ranges")
		}
		prevHi, prevLo = endHi, endLo
		if startLo == 0 && endLo == ^uint64(0) {
			whole++
			if startHi == endHi {
				single++
			}
		}
	}
	if inspect {
		return nil
	}
	s.v6Single = make([]uint64, 0, single)
	s.v6High = make([][2]uint64, 0, whole-single)
	s.V6 = make([][4]uint64, 0, len(raw)/32-whole)
	for len(raw) > 0 {
		startHi, startLo, endHi, endLo := word(raw), word(raw[8:]), word(raw[16:]), word(raw[24:])
		switch {
		case startLo != 0 || endLo != ^uint64(0):
			s.V6 = append(s.V6, [4]uint64{startHi, startLo, endHi, endLo})
		case startHi == endHi:
			s.v6Single = append(s.v6Single, startHi)
		default:
			s.v6High = append(s.v6High, [2]uint64{startHi, endHi})
		}
		raw = raw[32:]
	}
	return nil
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
	var hbuf [16]uint64
	hashes := computeDomainHashes(domain, &hbuf)
	fullHash := hashes[0]
	var res []uint32
	for _, e := range m.geosites {
		if e.set.matchWithHashes(domain, hashes, fullHash) {
			res = append(res, e.idx)
		}
	}
	if len(m.inlineExact) > 0 {
		res = appendMatchesU64(m.inlineExact, fullHash, res)
	}
	if len(m.inlineSuffix) > 0 {
		for _, h := range hashes {
			res = appendMatchesU64(m.inlineSuffix, h, res)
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
	var hbuf [16]uint64
	hashes := computeDomainHashes(domain, &hbuf)
	fullHash := hashes[0]
	for _, e := range m.geosites {
		if e.set.matchWithHashes(domain, hashes, fullHash) {
			return true
		}
	}
	if len(m.inlineExact) > 0 && hasMatchU64(m.inlineExact, fullHash) {
		return true
	}
	if len(m.inlineSuffix) > 0 {
		for _, h := range hashes {
			if hasMatchU64(m.inlineSuffix, h) {
				return true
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

type compactIPGroup struct {
	sets    []*CompactIPSet
	reverse bool
}

func (g *compactIPGroup) match(ip net.IP) bool {
	hit := false
	for _, s := range g.sets {
		if s.MatchIP(ip) {
			hit = true
			break
		}
	}
	if g.reverse {
		return !hit
	}
	return hit
}

type compactIPMatcher struct {
	groups []compactIPGroup
}

func (m *compactIPMatcher) Match(ip net.IP) bool {
	for i := range m.groups {
		if m.groups[i].match(ip) {
			return true
		}
	}
	return false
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

func (m *compactIPMatcher) ToggleReverse() {
	for i := range m.groups {
		m.groups[i].reverse = !m.groups[i].reverse
	}
}

func (m *compactIPMatcher) SetReverse(r bool) {
	for i := range m.groups {
		m.groups[i].reverse = r
	}
}

func tryBuildCompactIPMatcher(rules []*IPRule) (IPMatcher, bool) {
	geo := ActiveCompactGeo.Load()
	if geo == nil {
		return nil, false
	}
	usesGeo := false
	for _, r := range rules {
		switch v := r.Value.(type) {
		case *IPRule_Geoip:
			if lookupCompactIP(geo, v.Geoip.Code) != nil {
				usesGeo = true
			} else {
				return nil, false
			}
		}
	}
	if !usesGeo {
		return nil, false
	}
	var posGeo []*CompactIPSet
	var negGeo []*CompactIPSet
	var inlineV4 []uint64
	var inlineV6 [][4]uint64
	var revInlineV4 []uint64
	var revInlineV6 [][4]uint64
	for _, r := range rules {
		switch v := r.Value.(type) {
		case *IPRule_Geoip:
			if set := lookupCompactIP(geo, v.Geoip.Code); set != nil {
				if v.Geoip.ReverseMatch {
					negGeo = append(negGeo, set)
				} else {
					posGeo = append(posGeo, set)
				}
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
				entry := uint64(start&^mask)<<32 | uint64(start|mask)
				if v.Custom.ReverseMatch {
					revInlineV4 = append(revInlineV4, entry)
				} else {
					inlineV4 = append(inlineV4, entry)
				}
			} else if len(c.Ip) == 16 {
				entry := ipv6PrefixRange(c.Ip, int(c.Prefix))
				if v.Custom.ReverseMatch {
					revInlineV6 = append(revInlineV6, entry)
				} else {
					inlineV6 = append(inlineV6, entry)
				}
			}
		}
	}
	var groups []compactIPGroup
	if len(inlineV4) > 0 || len(inlineV6) > 0 {
		groups = append(groups, compactIPGroup{
			sets: []*CompactIPSet{{V4: mergeV4Ranges(inlineV4), V6: mergeV6Ranges(inlineV6)}},
		})
	}
	if len(revInlineV4) > 0 || len(revInlineV6) > 0 {
		groups = append(groups, compactIPGroup{
			sets:    []*CompactIPSet{{V4: mergeV4Ranges(revInlineV4), V6: mergeV6Ranges(revInlineV6)}},
			reverse: true,
		})
	}
	if len(posGeo) > 0 {
		groups = append(groups, compactIPGroup{sets: posGeo})
	}
	if len(negGeo) > 0 {
		groups = append(groups, compactIPGroup{sets: negGeo, reverse: true})
	}
	return &compactIPMatcher{groups: groups}, true
}

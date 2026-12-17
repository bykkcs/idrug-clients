//go:build !tunnel

package mobilejson

import (
	"bytes"
	"encoding/json"
	"encoding/json/jsontext"
	"errors"
	"net/netip"
	"regexp"
	"slices"
	"strings"

	"github.com/xtls/xray-core/common/geodata"
	"google.golang.org/protobuf/encoding/protowire"
	"google.golang.org/protobuf/proto"
)

// Walk a repeated message field without materializing its pointer slice.
// The protobuf library handles framing, unknown fields and message decoding.
// Merge the other fields into metadata even when they follow the entries.
func walkGeoMessages(data []byte, field protowire.Number, metadata proto.Message, visit func([]byte) bool) bool {
	merge := proto.UnmarshalOptions{Merge: true, DiscardUnknown: true}
	for len(data) > 0 {
		num, typ, n := protowire.ConsumeTag(data)
		if n < 0 || !num.IsValid() {
			return false
		}
		if num == field && typ == protowire.BytesType {
			value, m := protowire.ConsumeBytes(data[n:])
			if m < 0 || (visit != nil && !visit(value)) {
				return false
			}
			data = data[n+m:]
			continue
		}
		m := protowire.ConsumeFieldValue(num, typ, data[n:])
		if m < 0 || (metadata != nil && merge.Unmarshal(data[:n+m], metadata) != nil) {
			return false
		}
		data = data[n+m:]
	}
	return true
}

type geoGroup interface {
	proto.Message
	GetCode() string
}

// Both GeoIPList and GeoSiteList have groups at field 1, each with rows
// at field 2. Keep views of the selected groups until they can be emitted
// in the same sorted key order used by json.Marshal.
func indexGeoGroups(data []byte, names []string, group geoGroup, row proto.Message) map[string][]byte {
	groups := make(map[string][]byte, len(names))
	ok := walkGeoMessages(data, 1, nil, func(body []byte) bool {
		proto.Reset(group)
		if !walkGeoMessages(body, 2, group, nil) {
			return false
		}
		name := strings.ToLower(group.GetCode())
		if !slices.Contains(names, name) {
			// Even ignored groups must be well-formed protobufs.
			return walkGeoMessages(body, 2, nil, func(value []byte) bool {
				return (proto.UnmarshalOptions{DiscardUnknown: true}).Unmarshal(value, row) == nil
			})
		}
		if ip, ok := group.(*geodata.GeoIP); ok && ip.ReverseMatch {
			return false
		}
		if _, duplicate := groups[name]; duplicate {
			return false
		}
		groups[name] = body
		return true
	})
	if !ok || len(groups) != len(names) {
		return nil
	}
	return groups
}

// Decode the two iDrug assets together in the host app. The extension only
// receives the compiled Xray configuration, never the download or its parser.
func GeoTables(ipData, siteData []byte) ([]byte, error) {
	invalid := errors.New("invalid iDrug routing assets")
	if len(ipData) == 0 || len(siteData) == 0 || len(ipData)+len(siteData) > 8<<20 {
		return nil, invalid
	}
	ipNames := []string{"private", "ru-country", "ru-direct", "ru-proxy"}
	siteNames := []string{"private", "ru-direct", "ru-proxy"}
	var cidr geodata.CIDR
	var domain geodata.Domain
	ips := indexGeoGroups(ipData, ipNames, &geodata.GeoIP{}, &cidr)
	if ips == nil {
		return nil, invalid
	}
	sites := indexGeoGroups(siteData, siteNames, &geodata.GeoSite{}, &domain)
	if sites == nil {
		return nil, invalid
	}

	// Reserve room for textual CIDRs and rule prefixes, then let the encoder
	// write directly into the result instead of retaining a second string table.
	var buf bytes.Buffer
	size := 0
	for _, groups := range []map[string][]byte{ips, sites} {
		for _, data := range groups {
			size += len(data)
		}
	}
	buf.Grow(size + size*2/3)
	enc := jsontext.NewEncoder(&buf, json.DefaultOptionsV1())
	decode := proto.UnmarshalOptions{DiscardUnknown: true}
	writeDomain := func(raw []byte) bool {
		if decode.Unmarshal(raw, &domain) != nil {
			return false
		}
		v := domain.Value
		if len(v) == 0 || len(v) > 4096 || strings.ContainsAny(v, "\r\n\x00") {
			return false
		}
		var prefix string
		switch domain.Type {
		case geodata.Domain_Substr:
			prefix = "keyword:"
		case geodata.Domain_Domain:
			prefix = "domain:"
		case geodata.Domain_Full:
			prefix = "full:"
		case geodata.Domain_Regex:
			if _, err := regexp.Compile(v); err != nil {
				return false
			}
			prefix = "regexp:"
		default:
			return false
		}
		return enc.WriteToken(jsontext.String(prefix+v)) == nil
	}
	address := [64]byte{'"'}
	writeIP := func(raw []byte) bool {
		if decode.Unmarshal(raw, &cidr) != nil {
			return false
		}
		a, ok := netip.AddrFromSlice(cidr.Ip)
		if !ok || cidr.Prefix == 0 || cidr.Prefix > uint32(a.BitLen()) {
			return false
		}
		// A netip prefix contains only JSON-safe ASCII. Reuse its text buffer.
		b := netip.PrefixFrom(a, int(cidr.Prefix)).Masked().AppendTo(address[:1])
		return enc.WriteValue(append(b, '"')) == nil
	}
	total := 0
	writeGroups := func(key string, names []string, groups map[string][]byte, minProxy int, write func([]byte) bool) bool {
		if enc.WriteToken(jsontext.String(key)) != nil || enc.WriteToken(jsontext.BeginObject) != nil {
			return false
		}
		for _, name := range names {
			if enc.WriteToken(jsontext.String(name)) != nil || enc.WriteToken(jsontext.BeginArray) != nil {
				return false
			}
			start := total
			ok := walkGeoMessages(groups[name], 2, nil, func(row []byte) bool {
				total++
				return total <= 150000 && write(row)
			})
			if !ok || total == start || (name == "ru-proxy" && total-start < minProxy) || enc.WriteToken(jsontext.EndArray) != nil {
				return false
			}
		}
		return enc.WriteToken(jsontext.EndObject) == nil
	}
	if enc.WriteToken(jsontext.BeginObject) != nil ||
		!writeGroups("domain", siteNames, sites, 1000, writeDomain) ||
		!writeGroups("ip", ipNames, ips, 100, writeIP) ||
		enc.WriteToken(jsontext.EndObject) != nil {
		return nil, invalid
	}
	return bytes.TrimSuffix(buf.Bytes(), []byte("\n")), nil
}

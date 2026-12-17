//go:build !tunnel

package mobilejson

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"errors"

	"github.com/xtls/xray-core/common/geodata"
	"github.com/xtls/xray-core/core"
	"github.com/xtls/xray-core/infra/conf"
	"google.golang.org/protobuf/proto"
)

func init() {
	parseJSONHook = parse
}

func parse(raw []byte) (*core.Config, error) {
	var document conf.Config
	if err := json.Unmarshal(raw, &document); err != nil {
		return nil, err
	}
	return document.Build()
}

func Compile(raw []byte) ([]byte, error) {
	config, err := parse(raw)
	if err != nil {
		return nil, err
	}
	return proto.MarshalOptions{Deterministic: true}.MarshalAppend([]byte(prefix), config)
}

// CompilePackage accepts a ResourceTable JSON or a cached iDrugGeo2 image and emits
// iDrugPkg2\0 + [u32 pbLen] + [protobuf core.Config] + [iDrugGeo2].
// Because PacketTunnel only unmarshals protobuf, it does not need to link infra/conf.
func CompilePackage(configJSON, resources []byte) ([]byte, error) {
	if len(configJSON) == 0 || len(configJSON) > 2<<20 {
		return nil, errors.New("invalid compact config size")
	}
	geoBytes := resources
	if !bytes.HasPrefix(resources, []byte(geodata.CompactGeoMagic)) {
		var err error
		geoBytes, err = geodata.CompileCompactGeoFromJSON(resources)
		if err != nil {
			return nil, err
		}
	}
	geo, err := geodata.InspectCompactGeo(geoBytes)
	if err != nil {
		return nil, err
	}
	prev := geodata.ActiveCompactGeo.Swap(geo)
	cfg, parseErr := parse(configJSON)
	geodata.ActiveCompactGeo.Store(prev)
	if parseErr != nil {
		return nil, parseErr
	}
	pbBytes, err := proto.MarshalOptions{Deterministic: true}.Marshal(cfg)
	if err != nil {
		return nil, err
	}
	if len(pbBytes) == 0 || len(pbBytes) > 4<<20 {
		return nil, errors.New("compiled protobuf config size out of range")
	}

	offset := len(pkg2Prefix) + 4 + len(pbBytes)
	out := make([]byte, offset+len(geoBytes))
	copy(out, pkg2Prefix)
	binary.LittleEndian.PutUint32(out[len(pkg2Prefix):], uint32(len(pbBytes)))
	copy(out[len(pkg2Prefix)+4:], pbBytes)
	copy(out[offset:], geoBytes)
	return out, nil
}

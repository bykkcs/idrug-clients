package mobilejson

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"errors"
	"runtime"
	"runtime/debug"

	"github.com/xtls/xray-core/common/geodata"
	"github.com/xtls/xray-core/core"
	"github.com/xtls/xray-core/infra/conf"
	"google.golang.org/protobuf/proto"
)

// Two binary container formats:
// 1. iDrugPkg1\0 + [u32 jsonLen] + [compact Xray JSON (~8 KB)] + [iDrugGeo1 flat binary (~450 KB)]
//    Eliminates 50,000+ protobuf DomainRule/IPRule allocations inside the 50 MiB iOS NE.
// 2. iDrugPB1\0 + [protobuf core.Config] (legacy compatibility)
const (
	prefix    = "iDrugPB1\x00"
	pkgPrefix = "iDrugPkg1\x00"
)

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

func CompilePackage(configJSON, resourcesJSON []byte) ([]byte, error) {
	if len(configJSON) == 0 || len(configJSON) > 2<<20 {
		return nil, errors.New("invalid compact config size")
	}
	geoBin, err := geodata.CompileCompactGeoFromJSON(resourcesJSON)
	if err != nil {
		return nil, err
	}
	// Validate the compact JSON builds cleanly with ActiveCompactGeo attached.
	geo, err := geodata.LoadCompactGeo(geoBin)
	if err != nil {
		return nil, err
	}
	prev := geodata.ActiveCompactGeo.Swap(geo)
	_, parseErr := parse(configJSON)
	geodata.ActiveCompactGeo.Store(prev)
	if parseErr != nil {
		return nil, parseErr
	}

	var out bytes.Buffer
	out.Grow(len(pkgPrefix) + 4 + len(configJSON) + len(geoBin))
	out.WriteString(pkgPrefix)
	var lenBuf [4]byte
	binary.LittleEndian.PutUint32(lenBuf[:], uint32(len(configJSON)))
	out.Write(lenBuf[:])
	out.Write(configJSON)
	out.Write(geoBin)
	return out.Bytes(), nil
}

func ClearCompactGeo() {
	geodata.ActiveCompactGeo.Store(nil)
}

func Start(raw []byte) (*core.Instance, error) {
	var config *core.Config
	var err error
	if bytes.HasPrefix(raw, []byte(pkgPrefix)) {
		body := raw[len(pkgPrefix):]
		if len(body) < 4 {
			return nil, errors.New("truncated package header")
		}
		jsonLen := int(binary.LittleEndian.Uint32(body[:4]))
		if jsonLen <= 0 || 4+jsonLen > len(body) {
			return nil, errors.New("invalid package json length")
		}
		jsonPart := body[4 : 4+jsonLen]
		geoPart := body[4+jsonLen:]
		geo, gErr := geodata.LoadCompactGeo(geoPart)
		if gErr != nil {
			return nil, gErr
		}
		geodata.ActiveCompactGeo.Store(geo)
		config, err = parse(jsonPart)
		if err != nil {
			geodata.ActiveCompactGeo.Store(nil)
			return nil, err
		}
	} else if bytes.HasPrefix(raw, []byte(prefix)) {
		config = &core.Config{}
		err = proto.Unmarshal(raw[len(prefix):], config)
		if err == nil && (len(config.Inbound) != 1 || len(config.Outbound) == 0) {
			return nil, errors.New("incomplete mobile configuration")
		}
	} else {
		config, err = parse(raw)
	}
	if err != nil {
		return nil, err
	}
	x, err := core.New(config)
	config = nil
	runtime.GC()
	debug.FreeOSMemory()
	if err != nil {
		geodata.ActiveCompactGeo.Store(nil)
		return nil, err
	}
	if err := x.Start(); err != nil {
		_ = x.Close()
		geodata.ActiveCompactGeo.Store(nil)
		return nil, err
	}
	return x, nil
}

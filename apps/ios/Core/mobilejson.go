package mobilejson

import (
	"bytes"
	"encoding/binary"
	"errors"
	"runtime/debug"

	"github.com/xtls/xray-core/common/geodata"
	"github.com/xtls/xray-core/core"
	"google.golang.org/protobuf/proto"
)

// Binary container formats:
//  1. iDrugPkg2\0 + [u32 pbLen] + [protobuf core.Config (~4 KB)] + [iDrugGeo2 flat binary]
//     Eliminates BOTH 50,000+ protobuf geo allocations AND the entire infra/conf parser from PacketTunnel.
//  2. iDrugPB1\0 + [protobuf core.Config] (non-Smart Direct Xray profiles)
//  3. iDrugPkg1\0 + [u32 jsonLen] + [compact JSON] + [iDrugGeo2] (legacy/host-app only via parseJSONHook)
const (
	prefix     = "iDrugPB1\x00"
	pkgPrefix  = "iDrugPkg1\x00"
	pkg2Prefix = "iDrugPkg2\x00"
)

// Populated only in non-tunnel builds (libDrugApp.a / tests). PacketTunnel never links infra/conf.
var parseJSONHook func([]byte) (*core.Config, error)

func ClearCompactGeo() {
	geodata.ActiveCompactGeo.Store(nil)
}

func Start(raw []byte) (*core.Instance, error) {
	var config *core.Config
	var err error
	if bytes.HasPrefix(raw, []byte(pkg2Prefix)) {
		body := raw[len(pkg2Prefix):]
		if len(body) < 4 {
			return nil, errors.New("truncated pkg2 header")
		}
		pbLen := int(binary.LittleEndian.Uint32(body[:4]))
		if pbLen <= 0 || 4+pbLen > len(body) {
			return nil, errors.New("invalid pkg2 protobuf length")
		}
		pbPart := body[4 : 4+pbLen]
		geoPart := body[4+pbLen:]
		geo, gErr := geodata.LoadCompactGeo(geoPart)
		if gErr != nil {
			return nil, gErr
		}
		geodata.ActiveCompactGeo.Store(geo)
		config = &core.Config{}
		err = proto.Unmarshal(pbPart, config)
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
	} else if bytes.HasPrefix(raw, []byte(pkgPrefix)) {
		if parseJSONHook == nil {
			return nil, errors.New("stale v1 smart package — reconnect from app to rebuild")
		}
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
		config, err = parseJSONHook(jsonPart)
		if err != nil {
			geodata.ActiveCompactGeo.Store(nil)
			return nil, err
		}
	} else {
		if parseJSONHook == nil {
			return nil, errors.New("raw json config unsupported in tunnel — reconnect from app")
		}
		config, err = parseJSONHook(raw)
	}
	if err != nil {
		return nil, err
	}
	x, err := core.New(config)
	config = nil
	// Router and DNS matchers now hold direct references to only the geo groups they use.
	// Clearing ActiveCompactGeo releases unused groups (e.g. ip:ru-country ~253 KiB) immediately.
	geodata.ActiveCompactGeo.Store(nil)
	// FreeOSMemory already runs a full GC before releasing unused pages.
	debug.FreeOSMemory()
	if err != nil {
		return nil, err
	}
	if err := x.Start(); err != nil {
		_ = x.Close()
		return nil, err
	}
	return x, nil
}

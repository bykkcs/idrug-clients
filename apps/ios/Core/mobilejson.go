package mobilejson

import (
	"encoding/json"
	"bytes"
	"errors"
	"runtime/debug"
	"google.golang.org/protobuf/proto"

	"github.com/xtls/xray-core/core"
	"github.com/xtls/xray-core/infra/conf"
)

// Only locally prepared profiles use the binary format. Older saved
// configurations and direct nodes remain JSON-compatible.
const prefix = "iDrugPB1\x00"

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

func Start(raw []byte) (*core.Instance, error) {
	var config *core.Config
	var err error
	compiled := bytes.HasPrefix(raw, []byte(prefix))
	if compiled {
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
	if compiled {
		config = nil
		debug.FreeOSMemory()
	}
	if err != nil {
		return nil, err
	}
	if err := x.Start(); err != nil {
		_ = x.Close()
		return nil, err
	}
	return x, nil
}

package mobilejson

import (
	"encoding/json"

	"github.com/xtls/xray-core/core"
	"github.com/xtls/xray-core/infra/conf"
)

// Start accepts the strict JSON serialized by the app. Unmarshal synchronously
// from the caller's buffer without keeping a second copy for error positions.
func Start(raw []byte) (*core.Instance, error) {
	var document conf.Config
	if err := json.Unmarshal(raw, &document); err != nil {
		return nil, err
	}
	config, err := document.Build()
	if err != nil {
		return nil, err
	}
	x, err := core.New(config)
	if err != nil {
		return nil, err
	}
	if err := x.Start(); err != nil {
		_ = x.Close()
		return nil, err
	}
	return x, nil
}

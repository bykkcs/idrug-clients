package libXray

import (
	"encoding/json"
	"errors"
	"github.com/xtls/libxray/xray"
)

// ProbeTrafficListener may be called concurrently. Android posts each result to
// its Binder recipient. No endpoint, credentials or response body is returned.
type ProbeTrafficListener interface {
	OnResult(index int, milliseconds int64)
}

func ProbeXrayBatch(payload string, listener ProbeTrafficListener) error {
	if listener == nil || len(payload) > 1048576 {
		return errors.New("invalid probe request")
	}
	var request struct {
		Configs []string `json:"configs"`
		CAPEM   string   `json:"caPem"`
	}
	if json.Unmarshal([]byte(payload), &request) != nil {
		return errors.New("invalid probe request")
	}
	return xray.ProbeTrafficBatch(request.Configs, request.CAPEM, listener.OnResult)
}

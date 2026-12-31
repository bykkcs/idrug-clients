package policy

import (
	"encoding/json"
	"fmt"
	"testing"
)

// Use a stable workload rather than a timing threshold that depends on the CPU.
// The domain and lease fixture mirrors tests/footprint.py.
func TestRouteResourceBudget(t *testing.T) {
	clients := make(map[string]string, 64)
	config := Config{Default: "smart", Devices: map[string]string{}}
	actions := []string{"vpn", "direct", "block"}
	for n := 1; n <= 64; n++ {
		mac := fmt.Sprintf("02:00:00:00:00:%02X", n)
		clients[mac] = fmt.Sprintf("192.168.3.%d", n)
		if n <= 10 {
			config.Devices[mac] = actions[(n-1)%len(actions)]
		}
	}
	for i := 0; i < 512; i++ {
		config.Rules = append(config.Rules, Rule{"*", fmt.Sprintf("site%03d.test", i), actions[i%len(actions)]})
	}
	idx, err := NewIndex(config)
	if err != nil {
		t.Fatal(err)
	}
	const mac = "02:00:00:00:00:40"
	allocs := testing.AllocsPerRun(100, func() {
		d, err := idx.Resolve(mac, "cdn.site511.test")
		if err != nil || d.Route != "direct" {
			t.Fatal(d, err)
		}
	})
	if allocs != 0 {
		t.Errorf("indexed lookup allocated %f times per operation", allocs)
	}
	out, err := idx.CompileXray(clients)
	if err != nil {
		t.Fatal(err)
	}
	raw, err := json.Marshal(out)
	if err != nil {
		t.Fatal(err)
	}
	if len(out) > 7 || len(raw) > 16<<10 {
		t.Errorf("resource regression: %d fields, %d bytes for fixed 64-client / 512-site fixture", len(out), len(raw))
	}
}

package openwrt

import (
	"context"
	"encoding/json"
	"io"
	"strings"
	"sync"
	"testing"
	"testing/fstest"
	"time"
)

func wifiFixture() (fstest.MapFS, map[string]string) {
	return fstest.MapFS{
			"tmp/sysinfo/board_name":             {Data: []byte("cudy,wr3000s-v1\n")},
			"sys/class/net/br-lan/brif/phy0-ap0": {},
			"sys/class/net/br-lan/brif/phy1-ap0": {},
			"sys/class/net/br-lan/brif/wlan0":    {},
		}, map[string]string{
			"":         `{"devices":["phy1-ap0","guest0","wlan0","phy0-ap0"]}`,
			"phy0-ap0": `{"mode":"Master","frequency":2412,"ssid":"Мой дом","encryption":{"enabled":true}}`,
			"phy1-ap0": `{"mode":"Master","frequency":5180,"ssid":"Home\"5","bssid":"ignored"}`,
			"wlan0":    `{"mode":"Client","frequency":2412,"ssid":"Upstream"}`,
		}
}

func TestWiFiSnapshot(t *testing.T) {
	root, data := wifiFixture()
	for _, board := range []string{"cudy,wr3000s-v1", "cudy,wr3000s-v1-ubootmod"} {
		root["tmp/sysinfo/board_name"].Data = []byte(board)
		s := NewSystemReader(root)
		if s.wifi.query != nil {
			t.Fatal("alternate filesystem should not invoke host ubus")
		}
		calls := 0
		s.wifi.query = func(ctx context.Context, device string) ([]byte, error) {
			calls++
			if deadline, ok := ctx.Deadline(); !ok || time.Until(deadline) > time.Second {
				t.Error("missing scan deadline")
			}
			raw, ok := data[device]
			if !ok {
				t.Errorf("queried non-LAN device %q", device)
			}
			return []byte(raw), nil
		}
		var wg sync.WaitGroup
		for i := 0; i < 8; i++ {
			wg.Add(1)
			go func() {
				defer wg.Done()
				b, err := json.Marshal(s.Read())
				want := `{"board":"` + board + `","wifi":{"ssid24":"Мой дом","ssid5":"Home\"5","enabled24":true,"enabled5":true}}`
				if err != nil || string(b) != want {
					t.Errorf("snapshot %s, error %v", b, err)
				}
			}()
		}
		wg.Wait()
		if calls != 4 {
			t.Fatalf("expected one scan, got %d calls", calls)
		}
	}
}

func TestWiFiCache(t *testing.T) {
	root, data := wifiFixture()
	calls := 0
	w := wifiReader{query: func(_ context.Context, name string) ([]byte, error) {
		calls++
		if data[name] == "" {
			return nil, io.EOF
		}
		return []byte(data[name]), nil
	}}
	now := time.Unix(100, 0)
	const board = "cudy,wr3000s-v1"
	for _, other := range []string{"", "cudy,wr3000-v1", board + "-unknown"} {
		if w.sample(root, other, now) != nil || calls != 0 {
			t.Fatal("queried unsupported board")
		}
	}
	data[""] = `{"devices":["phy0-ap0"]}`
	first := w.sample(root, board, now)
	if first == nil || *first != (WiFiStatus{SSID24: "Мой дом", Enabled24: true}) {
		t.Fatal(first)
	}
	first.SSID24 = "modified"
	delete(data, "")
	if next := w.sample(root, board, now.Add(14*time.Second)); next == nil || next.SSID24 != "Мой дом" || calls != 2 {
		t.Fatal("cache lost")
	}
	if w.sample(root, board, now.Add(15*time.Second)) != nil || calls != 3 {
		t.Fatal("stale reading retained after error")
	}
	data[""] = `{"devices":[]}`
	if w.sample(root, board, now.Add(27*time.Second)) != nil || calls != 3 {
		t.Fatal("retried failure too early")
	}
	if next := w.sample(root, board, now.Add(30*time.Second)); next == nil || *next != (WiFiStatus{}) || calls != 4 {
		t.Fatal("expected valid report with no active APs")
	}
}

func TestWiFiRejectsAmbiguousOrInvalidResults(t *testing.T) {
	for name, raw := range map[string]string{
		"duplicate24":  `{"mode":"Master","frequency":2462,"ssid":"Other"}`,
		"duplicate5":   `{"mode":"Master","frequency":5500,"ssid":"Other"}`,
		"missing":      `{}`,
		"badFrequency": `{"mode":"Master","frequency":0,"ssid":"Other"}`,
		"control":      `{"mode":"Master","frequency":2412,"ssid":"unsafe\nname"}`,
		"malformed":    `{"mode":"Master"`,
		"oversize":     strings.Repeat(" ", maxIWInfo) + `{"mode":"Client"}`,
	} {
		t.Run(name, func(t *testing.T) {
			root, data := wifiFixture()
			data["wlan0"] = raw
			s := NewSystemReader(root)
			s.wifi.query = func(_ context.Context, device string) ([]byte, error) { return []byte(data[device]), nil }
			if got := s.Read(); got.WiFi != nil {
				t.Errorf("unexpected Wi-Fi data %+v", got.WiFi)
			}
		})
	}
}

func TestWiFiDeviceBounds(t *testing.T) {
	root, _ := wifiFixture()
	for _, raw := range []string{`{}`, `{"devices":null}`, `{"devices":["../escape"]}`, `{"devices":[""]}`,
		`{"devices":["phy0;cmd"]}`, `{"devices":["1234567890123456"]}`,
		`{"devices":[` + strings.Repeat(`"wlan0",`, 16) + `"wlan0"]}`} {
		w := wifiReader{query: func(_ context.Context, device string) ([]byte, error) {
			if device != "" {
				t.Fatal("queried invalid device")
			}
			return []byte(raw), nil
		}}
		if w.read(context.Background(), root) != nil {
			t.Errorf("accepted %s", raw)
		}
	}
	var out iwinfoOutput
	if n, err := out.Write(make([]byte, maxIWInfo)); err != nil || n != maxIWInfo {
		t.Fatal(n, err)
	}
	if n, err := out.Write([]byte("x")); err != io.ErrShortWrite || n != 0 || len(out) != maxIWInfo {
		t.Fatal("unbounded output")
	}
}

func TestWifiPublicRadioDetails(t *testing.T) {
	root, data := wifiFixture()
	data["phy0-ap0"] = `{"mode":"Master","ssid":"Home","frequency":2437,"channel":6,"encryption":{"enabled":true,"wpa":[2,3],"authentication":["psk","sae"]}}`
	data["phy1-ap0"] = `{"mode":"Master","ssid":"Home","frequency":5180,"channel":36,"encryption":{"enabled":true,"wpa":[2]}}`
	w := wifiReader{query: func(_ context.Context, name string) ([]byte, error) { return []byte(data[name]), nil }}
	got := w.read(context.Background(), root)
	if got == nil || got.Channel24 != 6 || got.Channel5 != 36 || got.Security24 != "WPA2/WPA3" || got.Security5 != "WPA2" {
		t.Fatalf("radio details %v", got)
	}
	data["phy1-ap0"] = `{"mode":"Master","ssid":"Home","frequency":5180,"channel":-1,"encryption":{"enabled":true,"wpa":[4]}}`
	got = w.read(context.Background(), root)
	if got == nil || got.Channel5 != 0 || got.Security5 != "" {
		t.Fatal("guessed a channel or security mode")
	}
}

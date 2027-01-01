package main

import (
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

const (
	presetEndpoint = "/api/v1/presets"
	smartEndpoint  = "/api/v1/smart"
	planEndpoint   = "/api/v1/plan"
	profileFixture = `{"name":"Видео","fallback":"direct","services":{"youtube":"vpn"}}`
	presetFixture  = `{"id":"test-1","description":"Видео через VPN","profile":` + profileFixture + `}`
	catalogFixture = `{"version":5,"presets":[` + presetFixture + `]}`
)

func sameJSON(t *testing.T, got, want string) {
	t.Helper()
	var actual, expected any
	if err := json.Unmarshal([]byte(got), &actual); err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal([]byte(want), &expected); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(actual, expected) {
		t.Fatalf("got %s, want %s", got, want)
	}
}

func writeFixture(t *testing.T, path, body string) {
	t.Helper()
	if err := os.WriteFile(path, []byte(body), 0600); err != nil {
		t.Fatal(err)
	}
}

func TestPresetDefaultsAndRefresh(t *testing.T) {
	list, err := readPresets("")
	if err != nil || len(list.Presets) != 5 {
		t.Fatalf("built-in presets: %+v, %v", list, err)
	}
	h := handler(t, options{port: 9078})
	sameJSON(t, check(t, h, "GET", presetEndpoint, "", 200), string(defaultPresets))
	check(t, h, "PUT", presetEndpoint, catalogFixture, 405)

	path := filepath.Join(t.TempDir(), "catalog.json")
	o := options{port: 9078, iface: "wan", presets: path}
	h = handler(t, o)
	check(t, h, "GET", presetEndpoint, "", 503)
	writeFixture(t, path, catalogFixture)
	sameJSON(t, check(t, h, "GET", presetEndpoint, "", 200), catalogFixture)
	// Save a personal copy, then update the external catalog while the same
	// agent remains active. Existing plans do not follow a preset by reference.
	body := `{"version":1,"config":{"default":"smart","devices":{},"rules":[],"smart":` + profileFixture + `}}`
	plan := check(t, h, "PUT", planEndpoint, body, 200)
	updated := strings.NewReplacer(`"version":5`, `"version":6`, "vpn", "block").Replace(catalogFixture)
	writeFixture(t, path, updated)
	sameJSON(t, check(t, h, "GET", presetEndpoint, "", 200), updated)
	writeFixture(t, path, `{"version":7,"presets":[]}`)
	check(t, h, "GET", presetEndpoint, "", 503)
	sameJSON(t, check(t, h, "GET", presetEndpoint+"?builtin=1", "", 200), string(defaultPresets))
	sameJSON(t, check(t, h, "GET", planEndpoint, "", 200), plan)
	sameJSON(t, check(t, h, "GET", smartEndpoint, "", 200), `{"format":"idrug-smart-v1","profile":`+profileFixture+`}`)
}

func TestOpenWrtFirstBoot(t *testing.T) {
	dir := t.TempDir()
	o := options{port: 9078, iface: "wan", state: filepath.Join(dir, "plan.json"), presets: filepath.Join(dir, "custom.json")}
	writeFixture(t, o.presets, catalogFixture) // The operator's catalog omits Smart.
	h := handler(t, o)
	sameJSON(t, check(t, h, "GET", presetEndpoint, "", 200), catalogFixture)
	var list presetList
	if err := json.Unmarshal(defaultPresets, &list); err != nil {
		t.Fatal(err)
	}
	var expected *preset
	for i := range list.Presets {
		if list.Presets[i].ID == "smart" {
			expected = &list.Presets[i]
		}
	}
	if expected == nil || expected.Profile.Name != "iDrug Smart" {
		t.Fatal("missing built-in iDrug Smart")
	}
	raw, err := json.Marshal(expected.Profile)
	if err != nil {
		t.Fatal(err)
	}
	sameJSON(t, check(t, h, "GET", planEndpoint, "", 200),
		`{"version":1,"config":{"default":"smart","devices":{},"rules":[],"smart":`+string(raw)+`}}`)
	if _, err := os.Stat(o.state); !os.IsNotExist(err) {
		t.Fatal("reading defaults should not write to flash")
	}

	// A saved version-1 plan without a profile must not be reseeded.
	const previous = `{"version":1,"config":{"default":"smart","devices":{},"rules":[]}}`
	saved := `{"mode":"openwrt",` + previous[1:]
	writeFixture(t, o.state, saved)
	h = handler(t, o)
	sameJSON(t, check(t, h, "GET", planEndpoint, "", 200), previous)
	check(t, h, "GET", smartEndpoint, "", 404)
	if after, err := os.ReadFile(o.state); err != nil || string(after) != saved {
		t.Fatalf("changed saved plan on restart: %v", err)
	}
}

func TestPresetValidation(t *testing.T) {
	path := filepath.Join(t.TempDir(), "catalog.json")
	const limit = 32 << 10
	full := catalogFixture + strings.Repeat(" ", limit-len(catalogFixture))
	writeFixture(t, path, full)
	if _, err := readPresets(path); err != nil {
		t.Fatalf("valid catalog at byte limit: %v", err)
	}
	for name, invalid := range map[string]string{
		"oversize":           full + " ",
		"invalid UTF-8":      strings.Replace(catalogFixture, "Видео", "\xff", 1),
		"trailing JSON":      catalogFixture + " {}",
		"unknown field":      strings.Replace(catalogFixture, `"id":`, `"url":"unused","id":`, 1),
		"credential field":   strings.Replace(catalogFixture, `"fallback":`, `"token":"fixture","fallback":`, 1),
		"unknown service":    strings.Replace(catalogFixture, "youtube", "unlisted", 1),
		"unknown route":      strings.Replace(catalogFixture, "vpn", "unknown", 1),
		"recursive fallback": strings.Replace(catalogFixture, "direct", "smart", 1),
		"duplicate ID":       `{"version":1,"presets":[` + presetFixture + "," + presetFixture + `]}`,
		"bad ID":             strings.Replace(catalogFixture, "test-1", "../other", 1),
		"missing version":    `{"presets":[` + presetFixture + `]}`,
		"empty catalog":      `{"version":1,"presets":[]}`,
	} {
		t.Run(name, func(t *testing.T) {
			writeFixture(t, path, invalid)
			if _, err := readPresets(path); err == nil {
				t.Fatal("invalid catalog was accepted")
			}
		})
	}
}

func TestSmartExportAndPlanPersistence(t *testing.T) {
	// Start with a new plan containing private household data.
	const initial = `{"version":1,"config":{"default":"smart","aliases":{"02:00:00:00:00:01":"Bedroom"},"devices":{"02:00:00:00:00:01":"vpn"},"rules":[{"device":"*","domain":"private.test","route":"direct"}]}}`
	o := options{port: 9078, iface: "wan", state: filepath.Join(t.TempDir(), "plan.json")}
	h := handler(t, o)
	check(t, h, "PUT", planEndpoint, initial, 200)
	check(t, h, "GET", smartEndpoint, "", 404)
	check(t, h, "POST", smartEndpoint, profileFixture, 405)
	var p plan
	if err := json.Unmarshal([]byte(check(t, h, "GET", planEndpoint, "", 200)), &p); err != nil {
		t.Fatal(err)
	}
	body := func() string {
		t.Helper()
		raw, err := json.Marshal(p)
		if err != nil {
			t.Fatal(err)
		}
		return string(raw)
	}
	saveAndRestart := func() {
		t.Helper()
		got := check(t, h, "PUT", planEndpoint, body(), 200)
		p.Version++
		sameJSON(t, got, body())
		h = handler(t, o)
		sameJSON(t, check(t, h, "GET", planEndpoint, "", 200), body())
	}
	if err := json.Unmarshal([]byte(`{"name":"Home","ssid":"PrivateSSID","guest":"Guests","dns":"custom","customDNS":"192.168.3.8","band":"both","onFailure":"block"}`), &p.Config.Network); err != nil {
		t.Fatal(err)
	}
	saveAndRestart() // Only network changed.
	check(t, h, "GET", smartEndpoint, "", 404)
	stale := body()
	if err := json.Unmarshal([]byte(profileFixture), &p.Config.Smart); err != nil {
		t.Fatal(err)
	}
	saveAndRestart() // Only Smart changed.
	check(t, h, "PUT", planEndpoint, stale, 409)

	// Compare the entire export, including its envelope. No extra fields
	// such as MACs, aliases, SSIDs, DNS, manual rules or revision may leak.
	checkProfile := func(server http.Handler, profile string) {
		t.Helper()
		sameJSON(t, check(t, server, "GET", smartEndpoint, "", 200), `{"format":"idrug-smart-v1","profile":`+profile+`}`)
	}
	checkProfile(h, profileFixture)
	p.Config.Network.Band = "5"
	saveAndRestart()
	checkProfile(h, profileFixture)
	p.Config.Smart.Services["youtube"] = "block"
	saveAndRestart()
	updated := strings.Replace(profileFixture, "vpn", "block", 1)
	checkProfile(h, updated)
	current := body()
	sameJSON(t, check(t, h, "PUT", planEndpoint, current, 200), current)
	for _, pair := range [][2]string{
		{`"youtube":"block"`, `"youtube":"smart"`}, {"youtube", "unknown"}, {"192.168.3.8", "127.0.0.1"},
		{"Guests", "PrivateSSID"}, {`"name":"Home"`, `"password":"fixture"`},
		{`"name":"Видео"`, `"credential":"fixture"`},
	} {
		bad := strings.Replace(current, pair[0], pair[1], 1)
		if bad == current {
			t.Fatalf("fixture missing %q", pair[0])
		}
		check(t, h, "PUT", planEndpoint, bad, 400)
	}
	sameJSON(t, check(t, h, "GET", planEndpoint, "", 200), current)
	checkProfile(handler(t, o), updated)
	p.Config.Smart = nil
	saveAndRestart()
	check(t, h, "GET", smartEndpoint, "", 404)
}

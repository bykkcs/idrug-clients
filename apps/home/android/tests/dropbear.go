//go:build ignore

// Build only via dropbear.sh in the bridge module. Run in its isolated guest.
package main

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/base32"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"idrug.local/bridge"
)

const host = "192.168.77.1"
const port = 2222

func check(ok bool, step string) {
	if !ok {
		fmt.Fprintln(os.Stderr, "FAIL", step)
		os.Exit(1)
	}
}

func must[T any](value T, err error) T {
	if err != nil {
		fmt.Fprintln(os.Stderr, "FAIL", err)
		os.Exit(1)
	}
	return value
}

func read(path string) []byte { return must(os.ReadFile(path)) }

func fingerprint() string {
	pub := strings.Fields(string(read("/tmp/host.pub")))
	check(len(pub) > 1 && pub[0] == "ssh-ed25519", "fixture public key")
	sum := sha256.Sum256(must(base64.StdEncoding.DecodeString(pub[1])))
	return "SHA256:" + base64.RawStdEncoding.EncodeToString(sum[:])
}

// Abruptly close only our test client's TCP connection while the package's
// post-install hook is active. The next connection has only the owner's key.
func disconnect(manager, ext, digest string) {
	check(os.WriteFile("/tmp/hold", nil, 0600) == nil, "arm disconnect fixture")
	cmd := exec.Command("/lab/client", manager, ext, "upload")
	cmd.Stdin = strings.NewReader(digest)
	cmd.Stderr = os.Stderr
	check(cmd.Start() == nil, "start test phone")
	for i := 0; i < 250; i++ {
		if _, err := os.Stat("/tmp/publishing"); err == nil {
			break
		}
		time.Sleep(50 * time.Millisecond)
	}
	check(cmd.Process.Kill() == nil, "stop test phone")
	_ = cmd.Wait()
	check(string(read("/etc/idrug-home/owner.sha256")) == digest+"\n", "verifier before disconnect")
	check(os.Remove("/tmp/hold") == nil, "release post-install")
	for i := 0; i < 300; i++ {
		if len(must(filepath.Glob("/tmp/idrug-home.??????"))) == 0 {
			return
		}
		time.Sleep(50 * time.Millisecond)
	}
	check(false, "staging cleanup after disconnect")
}

func main() {
	check(len(os.Args) == 4, "guest arguments")
	manager, ext := os.Args[1], os.Args[2]
	secret := strings.TrimSpace(string(read("/lab/password")))
	fp := must(bridge.Probe(host, port))
	check(fp == fingerprint(), "host pin")
	fmt.Println("PASS", manager, "Dropbear Probe")
	before := must(bridge.Inspect(host, port, fp, secret))
	check(before.Manager == manager && before.Luci, "manager and LuCI")
	if err := before.Check(host, false); err != nil {
		fmt.Fprintln(os.Stderr, "FAIL initial report", err)
		os.Exit(1)
	}
	fmt.Println("PASS", before.Version, "Inspect")
	var random [20]byte
	_, err := rand.Read(random[:])
	check(err == nil, "test-only owner key")
	key := base32.StdEncoding.EncodeToString(random[:])
	digest := fmt.Sprintf("%x", sha256.Sum256([]byte(key)))
	pkg := read("/lab/home." + ext)
	var public []byte
	if manager == "apk" {
		public = read("/lab/idrug-home.pem")
	}
	archive, archiveErr := os.ReadFile("/lab/engine.tar.gz")
	check(archiveErr == nil || os.IsNotExist(archiveErr), "optional engine archive")
	if archiveErr == nil {
		check(before.NeedsEngine, "fresh router requires engine")
	}
	install := func(owner string) (string, error) {
		if archiveErr == nil {
			return bridge.InstallWithEngine(host, port, fp, secret, before.Board, before.Version, manager, false, owner, pkg, public, archive)
		}
		return bridge.Install(host, port, fp, secret, before.Board, before.Version, manager, false, owner, pkg, public)
	}
	var pin string
	switch os.Args[3] {
	case "upload":
		must(install(string(must(io.ReadAll(os.Stdin)))))
		check(false, "expected the test phone to disconnect")
	case "disconnect":
		disconnect(manager, ext, digest)
		fmt.Println("PASS", manager, "abrupt SSH disconnect during post-install")
	case "normal":
		pin = must(install(digest))
		check(len(pin) == 64, "installation certificate")
		fmt.Println("PASS", manager, "multi-channel transfer and install")
	default:
		check(false, "unknown mode")
	}
	after := must(bridge.Inspect(host, port, fp, secret))
	check(after.Busy && after.Owner && after.Installed && after.Check(host, false) != nil, "post-install report")
	if archiveErr == nil {
		check(!after.NeedsEngine, "engine recognized on second inspection")
	}
	_, err = install(strings.Repeat("0", 64))
	check(err != nil, "reject repeat install")
	check(string(read("/etc/idrug-home/owner.sha256")) == digest+"\n", "digest on router")
	recovered := must(bridge.Recover(host, port, fp, secret, digest))
	check(len(recovered) == 64 && (pin == "" || recovered == pin), "SSH certificate recovery")
	inspectPanel(recovered, key)
	fmt.Println("PASS", manager, "repeat install guard, recovery, Cortex-A53 HTTPS, owner login, iDrug Smart and plan save")
}

func inspectPanel(pin, key string) {
	panel := must(bridge.OpenPanel(host, pin, key))
	defer panel.Close()
	request := func(method, path, data string) []byte {
		raw := must(panel.Request(method, path, data))
		var result struct {
			Status int
			Body   string
		}
		check(json.Unmarshal([]byte(raw), &result) == nil && result.Status == 200, path)
		return []byte(result.Body)
	}
	var snapshot struct {
		Demo    bool
		History bool
		System  struct{ PanelVersion string }
		Clients []struct{ Name string }
	}
	check(json.Unmarshal(request("GET", "/api/v1/snapshot", ""), &snapshot) == nil &&
		!snapshot.Demo && len(snapshot.Clients) == 1 && snapshot.Clients[0].Name == "TV", "DHCP snapshot")
	check(snapshot.System.PanelVersion == "0.18.0", "reported package version")
	check(snapshot.History, "history support")
	for _, window := range []int{300, 3600, 86400} {
		var series struct {
			Step   int
			End    int64
			Points []struct{ Rx, Tx, Ms int64 }
		}
		check(json.Unmarshal(request("POST", "/api/v1/traffic", fmt.Sprintf(`{"window":%d}`, window)), &series) == nil &&
			series.End > 0 && len(series.Points)*series.Step == window, "WAN history")
	}
	fmt.Println("PASS owner history through Android bridge, 3 ranges")
	raw := request("GET", "/api/v1/plan", "")
	var p struct {
		Version int
		Config  struct {
			Default string
			Smart   struct {
				Name, Fallback string
				Services       map[string]string
			}
		}
	}
	check(json.Unmarshal(raw, &p) == nil, "plan JSON")
	s := p.Config.Smart
	check(p.Config.Default == "smart" && s.Name == "iDrug Smart" && s.Fallback == "direct" &&
		s.Services["youtube"] == "vpn" && s.Services["blocked"] == "vpn", "default iDrug Smart")
	var decision struct{ Route, Source string }
	query := fmt.Sprintf(`{"version":%d,"device":"02:56:00:00:00:01","domain":"youtube.com"}`, p.Version)
	check(json.Unmarshal(request("POST", "/api/v1/resolve", query), &decision) == nil &&
		decision.Route == "vpn" && decision.Source == "smart-service", "YouTube resolution")

	// Exercise the real versioned write path on the disposable router only.
	var plan struct {
		Version int            `json:"version"`
		Config  map[string]any `json:"config"`
	}
	check(json.Unmarshal(raw, &plan) == nil, "initial plan")
	const tv = "02:56:00:00:00:01"
	plan.Config["devices"] = map[string]string{tv: "direct"}
	request("PUT", "/api/v1/plan", string(must(json.Marshal(plan))))
	var result struct {
		Version int
		Config  struct{ Devices map[string]string }
	}
	check(json.Unmarshal(request("GET", "/api/v1/plan", ""), &result) == nil &&
		result.Version == p.Version+1 && result.Config.Devices[tv] == "direct", "saved device rule")
}

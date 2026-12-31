package bridge

import (
	"bufio"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/pem"
	"fmt"
	"math/big"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestUpgradePreflight(t *testing.T) {
	f := newFixture(t, false)
	fp := f.fingerprint()
	sum := fmt.Sprintf("%x", sha256.Sum256(f.pkg))
	if _, err := f.upgrade(fp, fixturePassword, f.digest, "bad", f.pkg); err != errAsset || f.attempts.Load() != 0 {
		t.Fatal(err)
	}
	if _, err := f.upgrade(fp, fixturePassword, "bad", sum, f.pkg); err != errRecovery || f.attempts.Load() != 0 {
		t.Fatal(err)
	}
	if _, err := f.upgrade(fp, fixturePassword, f.digest, sum, f.pkg); err != errUpgradeUnsupported || f.uploads.Load() != 0 {
		t.Fatal(err)
	}
	r, err := parseReport(fixtureStatus)
	if err != nil {
		t.Fatal(err)
	}
	r.Owner, r.Busy, r.Installed, r.Tmp = true, true, true, 25000
	if !upgradeSupported(*r, fixtureHost) {
		t.Fatal("valid board refused")
	}
	for _, edit := range []func(*Report){
		func(v *Report) { v.Manager = "apk" }, func(v *Report) { v.Version = "25.12.2" },
		func(v *Report) { v.NeedsEngine = true }, func(v *Report) { v.Installed = false }, func(v *Report) { v.Owner = false },
		func(v *Report) { v.Model += " x" }, func(v *Report) { v.Tmp = 1024 }, func(v *Report) { v.Free = 1024 },
	} {
		bad := *r
		edit(&bad)
		if upgradeSupported(bad, fixtureHost) {
			t.Fatal(bad)
		}
	}
	if err := exec.Command("sh", "-n", "upgrade.sh").Run(); err != nil {
		t.Fatal(err)
	}
}

// No TCP listener: model the HTTPS exchange over a pair of in-memory pipes.
func TestUpgradeHTTPS(t *testing.T) {
	pub, key, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	cert := &x509.Certificate{
		SerialNumber: big.NewInt(1), IPAddresses: []net.IP{net.ParseIP(fixtureHost)},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	raw, err := x509.CreateCertificate(rand.Reader, cert, cert, pub, key)
	if err != nil {
		t.Fatal(err)
	}
	pemData := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: raw})
	pin, err := certificateHash(fixtureHost, pemData)
	if err != nil {
		t.Fatal(err)
	}
	for _, test := range []struct {
		status int
		pin    string
		ok     bool
	}{
		{200, pin, true}, {200, strings.Repeat("0", 64), false}, {301, pin, false}, {503, pin, false},
	} {
		dest := target{host: fixtureHost, dial: func(network, address string, _ time.Duration) (net.Conn, error) {
			if network != "tcp4" || address != fixtureHost+":9443" {
				t.Errorf("unexpected endpoint %s %s", network, address)
			}
			a, b := net.Pipe()
			go func() {
				defer b.Close()
				_ = b.SetDeadline(time.Now().Add(2 * time.Second))
				s := tls.Server(b, &tls.Config{Certificates: []tls.Certificate{{Certificate: [][]byte{raw}, PrivateKey: key}}})
				req, err := http.ReadRequest(bufio.NewReader(s))
				if err != nil {
					t.Error(err)
					return
				}
				if req.URL.Path != "/" || req.Method != "GET" || req.Header.Get("Authorization") != "" || req.Header.Get("Cookie") != "" {
					t.Error("not an anonymous health check")
				}
				fmt.Fprintf(s, "HTTP/1.1 %d Test\r\nLocation: https://unused.invalid/\r\nContent-Length: 0\r\n\r\n", test.status)
			}()
			return a, nil
		}}
		if dest.upgradeHealth(string(pemData), test.pin) != test.ok {
			t.Fatalf("status %d expected %v", test.status, test.ok)
		}
	}
}

// The pinned x86-64 OpenWrt rootfs supplies real opkg and BusyBox. Only the
// service, engine and tiny package contents are synthetic. No IP networking.
func TestUpgradeOpenWrt(t *testing.T) {
	file := os.Getenv("IDRUG_UPGRADE_ROOTFS")
	if file == "" {
		t.Skip("set IDRUG_UPGRADE_ROOTFS to OpenWrt 24.10.5 x86-64 rootfs tar.gz")
	}
	data, err := os.ReadFile(file)
	if err != nil || fmt.Sprintf("%x", sha256.Sum256(data)) != "fb3245bce37575f1fc9cc467909c37c5b12e49bf7993a34cd19893511bccf40e" {
		t.Fatal("wrong rootfs")
	}
	for _, version := range []string{"0.13.0-1", "0.14.0-1", "0.14.1-1", "0.14.2-1", "0.16.0-1", "0.16.1-1", "0.17.0-1"} {
		t.Run(version, func(t *testing.T) { testUpgradeGuest(t, file, version) })
	}
}

func testUpgradeGuest(t *testing.T, file, version string) {
	root := t.TempDir()
	if out, err := exec.Command("tar", "-xzf", file, "--no-same-owner", "-C", root).CombinedOutput(); err != nil {
		t.Fatal(err, string(out))
	}
	for name, src := range map[string]string{"upgrade": "idrug_has_engine() { [ -f /tmp/engine ]; }\n" + upgradeScript, "test": upgradeGuest} {
		if err := os.WriteFile(filepath.Join(root, name), []byte(src), 0600); err != nil {
			t.Fatal(err)
		}
	}
	cmd := exec.Command("timeout", "45", "bwrap", "--unshare-all", "--unshare-net", "--uid", "0", "--gid", "0", "--die-with-parent", "--clearenv", "--setenv", "PATH", "/bin:/usr/bin:/sbin:/usr/sbin", "--bind", root, "/", "--dev", "/dev", "--proc", "/proc", "--tmpfs", "/tmp", "/bin/sh", "/test", version)
	out, err := cmd.CombinedOutput()
	if err != nil || !strings.Contains(string(out), "UPGRADE OK") {
		t.Fatal(err, string(out))
	}
}

const upgradeGuest = `set -eu
mkdir -p /tmp/work /tmp/install/etc/init.d /tmp/install/usr/bin /tmp/hooks /etc/idrug-home /var/lock
mv "$(command -v opkg)" /real-opkg
cat >/bin/opkg <<'OPKG'
#!/bin/sh
exec /real-opkg --add-arch all:1 --add-arch noarch:1 --add-arch x86_64:10 --add-arch aarch64_cortex-a53:20 "$@"
OPKG
chmod 755 /bin/opkg
cd /tmp
echo 2.0 >debian-binary
echo '#!/bin/sh
exit 0' >hooks/postinst
cp hooks/postinst hooks/prerm
cp hooks/postinst install/etc/init.d/idrug-home
chmod 755 hooks/postinst hooks/prerm install/etc/init.d/idrug-home
for v in "$1" 0.18.0-1; do
  echo "Package: idrug-home
Version: $v
Architecture: aarch64_cortex-a53
Maintainer: iDrug
Description: Test" >hooks/control
  echo "$v" >install/usr/bin/idrug-home
  tar -czf control.tar.gz -C hooks .
  tar -czf data.tar.gz -C install .
  tar -czf "$v.ipk" ./debian-binary ./control.tar.gz ./data.tar.gz
done
opkg install "/tmp/$1.ipk"
cd /tmp/work
chmod 700 .
cp /tmp/0.18.0-1.ipk home.ipk
sum=$(sha256sum home.ipk | cut -d' ' -f1)
owner=$(echo test | sha256sum | cut -d' ' -f1)
dir=/etc/idrug-home
echo "$owner" >"$dir/owner.sha256"
echo unchanged >"$dir/plan.json"
echo certificate >"$dir/local-tls.pem"
echo original >"$dir/pilot-vless.json"
echo original >"$dir/pilot-device"
touch /tmp/engine
run() {
  code=0
  if [ "$4" = dropped ]; then
    printf '%s\n%s\n' "$2" "$3" | sh /upgrade || code=$?
  else
    printf '%s\n%s\n%s\n' "$2" "$3" "$4" | sh /upgrade || code=$?
  fi
  [ "$code" = "$1" ] || { echo "expected $1 got $code"; exit 1; }
  [ "$(cat "$dir/pilot-vless.json")" = original ] && [ "$(cat "$dir/pilot-device")" = original ] || exit 1
  [ "$(cat "$dir/plan.json")" = unchanged ] && [ "$(cat "$dir/owner.sha256")" = "$owner" ] || exit 1
}
run 20 wrong "$sum" confirm
run 20 "$owner" wrong confirm
run 21 "$owner" "$sum" abort
[ "$(cat /usr/bin/idrug-home)" = "$1" ]
cd /tmp
mkdir -m 700 dropped last
cp work/home.ipk last/
cp work/home.ipk dropped/
cd /tmp/dropped
run 21 "$owner" "$sum" dropped
[ "$(cat /usr/bin/idrug-home)" = "$1" ]
cd /tmp/last
run 0 "$owner" "$sum" confirm
[ "$(cat /usr/bin/idrug-home)" = 0.18.0-1 ]
run 20 "$owner" "$sum" confirm
echo 'UPGRADE OK'
`

// Exercise only the read-only, embedded state comparator on synthetic files.
// Upgrade must not report success if package hooks have changed or lost the
// user's persisted choice to run the VPN after a reboot.
func TestUpgradeStateIncludesHomeAutostart(t *testing.T) {
	before, _, found := strings.Cut(upgradeScript, "IFS= read -r owner")
	if !found {
		t.Fatal("upgrade entry point missing")
	}
	// Source the functions, not the package operations. No router is contacted.
	capture := func(dir string) string {
		cmd := exec.Command("sh", "-c", before+"\ndir=$1; state", "state-fixture", dir)
		out, err := cmd.Output()
		if err != nil {
			t.Fatal(err)
		}
		return string(out)
	}
	dir := t.TempDir()
	write := func(name, value string) {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(value), 0600); err != nil {
			t.Fatal(err)
		}
	}
	write("plan.json", "{}\n")
	off := capture(dir)
	write("home-enabled", "smart-v1\n")
	on := capture(dir)
	if off == on {
		t.Fatal("upgrade did not detect a change of autostart state")
	}
	write("home-enabled", "different\n")
	if capture(dir) == on {
		t.Fatal("upgrade did not detect changed marker content")
	}
}

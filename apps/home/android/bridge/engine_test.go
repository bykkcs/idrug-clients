package bridge

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestEnginePreflight(t *testing.T) {
	r, err := parseReport(fixtureStatus + "NEEDS_ENGINE=1\n")
	if err != nil || !r.NeedsEngine {
		t.Fatal(err)
	}
	for _, test := range []struct {
		overlay, tmp int64
		luci, ok     bool
	}{
		{30, 72, false, true}, {29, 72, false, false}, {30, 71, false, false},
		{34, 80, true, true}, {33, 80, true, false}, {34, 79, true, false},
	} {
		r.Free, r.Tmp = test.overlay*1024, test.tmp*1024
		if (r.Check(fixtureHost, test.luci) == nil) != test.ok {
			t.Fatal(test)
		}
	}
	if _, err := parseReport(strings.Replace(fixtureStatus, "BUSY=0", "NEEDS_ENGINE=0", 1)); err != errReport {
		t.Fatal("missing field accepted")
	}
	if _, err := parseReport(fixtureStatus + "NEEDS_ENGINE=x\n"); err != errReport {
		t.Fatal("invalid flag accepted")
	}
	// The invalid host would return errHost if validation happened after dialing.
	for _, input := range [][]byte{nil, make([]byte, engineBytes)} {
		if _, err := InstallWithEngine("invalid", 22, "", "", "", "", "", false, "", nil, nil, input); err != errEngine {
			t.Fatal(err)
		}
	}
	if !strings.Contains(engineProbe, engineSHA) || !strings.Contains(engineProbe, fmt.Sprint(engineBytes)) {
		t.Fatal("probe disagrees with bridge")
	}
}

func engineFixture(t *testing.T) ([]byte, string) {
	t.Helper()
	path := os.Getenv("IDRUG_ENGINE_ARCHIVE")
	if path == "" {
		t.Skip("set IDRUG_ENGINE_ARCHIVE to the original pinned Linux ARM64 archive")
	}
	data, err := os.ReadFile(path)
	if err != nil || !verifiedEngine(data) {
		t.Fatal("unexpected archive")
	}
	return data, path
}

func TestEngineSSH(t *testing.T) {
	data, _ := engineFixture(t)
	for _, apk := range []bool{false, true} {
		f := newFixture(t, apk)
		f.archive = data
		run := func() (string, error) {
			return f.installAssets(f.fingerprint(), fixturePassword, f.board, f.version, f.manager, f.luci, f.digest, f.pkg, f.key, data)
		}
		if _, err := run(); err != errEngine || f.staged.Load() != 0 {
			t.Fatal("engine no longer needed")
		}
		f.report += "NEEDS_ENGINE=1\n"
		if _, err := run(); err == nil || f.staged.Load() != 0 {
			t.Fatal("insufficient space")
		}
		f.report = strings.NewReplacer("15360", "34816", "14336", "81920").Replace(f.report)
		got, err := run()
		want := int32(3)
		if apk {
			want++
		}
		if err != nil || got != f.certHash || f.uploads.Load() != want || f.commits.Load() != 1 {
			t.Fatal("engine upload", err)
		}
	}
}

// Use only the guest's BusyBox and a simulated failing package manager. Both
// the database and /etc are disposable tmpfs. The engine is never extracted.
func TestEngineRollback(t *testing.T) {
	root := os.Getenv("IDRUG_ENGINE_ROOTFS")
	if root == "" {
		t.Skip("set IDRUG_ENGINE_ROOTFS to an extracted OpenWrt x86_64 rootfs")
	}
	_, archive := engineFixture(t)
	manager, binary, db := "apk", "/usr/bin/apk", "/lib/apk/db"
	if _, err := os.Stat(filepath.Join(root, "bin/opkg")); err == nil {
		manager, binary, db = "opkg", "/bin/opkg", "/usr/lib/opkg"
	}
	dir := t.TempDir()
	write := func(name, content string) {
		t.Helper()
		if err := os.WriteFile(filepath.Join(dir, name), []byte(content), 0700); err != nil {
			t.Fatal(err)
		}
	}
	write("installer", engineProbe+"\n"+installScript)
	write("manager", `#!/bin/sh
[ "$1" != verify ] || exit 0
dir=/etc/idrug-home
[ -f "$dir/owner.sha256" ] && cmp -s /tmp/archive "$dir/engine-linux-arm64.tar.gz" || exit 1
touch /tmp/published
if [ -f /tmp/partial ]; then
    mkdir -p /etc/init.d
    touch /etc/init.d/idrug-home
fi
exit 1
`)
	write("test", `#!/bin/sh
set -eu
mkdir -m 700 /tmp/work
cd /tmp/work
if [ "$1" = apk ]; then
 touch /lib/apk/db/installed
 echo package >home.apk
 echo public >idrug-home.pem
else
 touch /usr/lib/opkg/status
 echo package >home.ipk
fi
echo fake | sha256sum | cut -d' ' -f1 >owner.sha256
dir=/etc/idrug-home
engine="$dir/engine-linux-arm64.tar.gz"
run() {
 code=0
 sh /tmp/scripts/installer "$1" 0 0 1 >/tmp/out || code=$?
 [ "$code" = "$2" ] || { echo "unexpected status $code expected $2"; exit 1; }
 [ ! -s /tmp/out ]
}
cp /tmp/archive engine-linux-arm64.tar.gz
chmod 600 engine-linux-arm64.tar.gz
run "$1" 12
[ -f /tmp/published ]
[ ! -e "$dir/owner.sha256" ] && [ ! -e "$engine" ] || exit 1
[ -z "$(ls -A "$dir")" ]
echo keep >"$engine"
run "$1" 15
[ "$(cat "$engine")" = keep ]
rm "$engine"
touch /tmp/partial
run "$1" 12
cmp /tmp/archive "$engine"
[ "$(ls -l "$engine" | cut -c1-10)" = -rw------- ]
cmp owner.sha256 "$dir/owner.sha256"
[ "$(ls -A "$dir" | wc -l)" = 2 ]
echo "PASS $1 clean rollback, existing archive, partial install"
`)
	cmd := exec.Command("bwrap", "--unshare-all", "--uid", "0", "--gid", "0", "--die-with-parent", "--ro-bind", root, "/", "--tmpfs", "/tmp", "--tmpfs", "/etc", "--tmpfs", "/overlay", "--tmpfs", db, "--dev", "/dev", "--proc", "/proc", "--ro-bind", dir, "/tmp/scripts", "--ro-bind", archive, "/tmp/archive", "--ro-bind", filepath.Join(dir, "manager"), binary, "/bin/sh", "/tmp/scripts/test", manager)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("%v\n%s", err, out)
	} else {
		t.Logf("%s", out)
	}
}

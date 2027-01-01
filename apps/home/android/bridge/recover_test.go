package bridge

import (
	"bytes"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestRecoverWithoutWrites(t *testing.T) {
	f := newFixture(t, true)
	fp := f.fingerprint()
	if _, err := f.recover(fp, fixturePassword, f.digest); err != errRecovery {
		t.Fatal("uninstalled panel accepted", err)
	}
	f.wg.Wait()
	f.report = strings.NewReplacer("OWNER=0", "OWNER=1", "INSTALLED=0", "INSTALLED=1", "BUSY=0", "BUSY=1").Replace(f.report)
	if _, err := f.recover(fp, fixturePassword, strings.Repeat("ff", 32)); err != errRecovery {
		t.Fatal("accepted foreign owner", err)
	}
	if got, err := f.recover(fp, fixturePassword, strings.ToUpper(f.digest)); err != nil || got != f.certHash {
		t.Fatal(got, err)
	}
	if _, err := f.recover("SHA256:"+strings.Repeat("A", 43), fixturePassword, f.digest); err != errChanged {
		t.Fatal("accepted changed host key", err)
	}
	f.wg.Wait()
	f.report = strings.Replace(f.report, fixtureHost, "192.168.3.2", 1)
	if _, err := f.recover(fp, fixturePassword, f.digest); err != errRecovery {
		t.Fatal("accepted different LAN address", err)
	}
	if f.staged.Load() != 0 || f.uploads.Load() != 0 || f.commits.Load() != 0 {
		t.Fatal("recovery attempted writes")
	}
}

func TestReadOnlyRecoveryScript(t *testing.T) {
	f := newFixture(t, false)
	dir := t.TempDir()
	script := strings.Replace(recoveryScript, "dir=/etc/idrug-home", `dir="$sandbox"`, 1)
	if script == recoveryScript {
		t.Fatal("sandbox substitution failed")
	}
	cert := append(bytes.Clone(f.cert), []byte("-----BEGIN PRIVATE KEY-----\nfixture\n-----END PRIVATE KEY-----\n")...)
	digest := []byte(strings.ToUpper(f.digest) + "\n")
	owner := filepath.Join(dir, "owner.sha256")
	identity := filepath.Join(dir, "local-tls.pem")
	if err := os.WriteFile(owner, digest, 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(identity, cert, 0600); err != nil {
		t.Fatal(err)
	}
	read := func(candidate string) ([]byte, error) {
		c := exec.Command("sh", "-c", script)
		c.Env = []string{"sandbox=" + dir}
		c.Stdin = strings.NewReader(candidate + "\n")
		return c.CombinedOutput()
	}
	if got, err := read(f.digest); err != nil || !bytes.Equal(got, f.cert) {
		t.Fatal("certificate extraction failed", err)
	}
	if got, err := read(strings.Repeat("cc", 32)); err == nil || len(got) != 0 {
		t.Fatal("unexpected output for wrong verifier")
	}
	for path, want := range map[string][]byte{owner: digest, identity: cert} {
		if got, err := os.ReadFile(path); err != nil || !bytes.Equal(got, want) {
			t.Fatal("changed files during recovery")
		}
	}
	if err := os.WriteFile(identity, bytes.Replace(cert, []byte("-----END CERTIFICATE-----"), nil, 1), 0600); err != nil {
		t.Fatal(err)
	}
	if got, err := read(f.digest); err == nil || len(got) != 0 {
		t.Fatal("truncated certificate or key leaked")
	}
}

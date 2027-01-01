package bridge

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

const (
	fixtureHost     = "192.168.3.1"
	fixturePassword = "test-only-stub"
	fixtureStatus   = "BOARD=cudy,wr3000s-v1\nMODEL=Cudy WR3000S v1\nVERSION=24.10.5\nARCH=aarch64_cortex-a53\nMANAGER=opkg\nLUCI=0\nINSTALLED=0\nOWNER=0\nFREE=15360\nTMP=14336\nBUSY=0\nLAN=" + fixtureHost + "\n"
)

func TestPreflight(t *testing.T) {
	r, err := parseReport(fixtureStatus)
	if err != nil || r.Check(fixtureHost, true) != nil {
		t.Fatal(r, err)
	}
	for _, host := range []string{"127.0.0.1", "169.254.1.1", "172.32.0.1", "203.0.113.1", "192.168.03.1", "::ffff:192.168.3.1", "router.lan", "192.168.3.1:22", "10.0.0.1\n"} {
		if privateIPv4(host) {
			t.Errorf("accepted %q", host)
		}
	}
	for _, host := range []string{"10.0.0.1", "172.16.0.1", "172.31.255.2", fixtureHost} {
		if !privateIPv4(host) {
			t.Errorf("rejected %q", host)
		}
	}
	for _, port := range []int{-1, 0, 65536} {
		_, err := (target{host: fixtureHost, port: port}).probe()
		if err == nil {
			t.Errorf("accepted port %d", port)
		}
	}
	for _, bad := range []string{fixtureStatus + "OWNER=0\n", strings.Replace(fixtureStatus, "BUSY=0\n", "", 1), strings.Replace(fixtureStatus, "OWNER=0", "OWNER=no", 1), strings.Replace(fixtureStatus, "15360", "-1", 1), strings.Replace(fixtureStatus, "MODEL=", "MODEL=\x00", 1)} {
		if _, err := parseReport(bad); err == nil {
			t.Error("accepted a malformed status report")
		}
	}
	for _, change := range []func(*Report){
		func(r *Report) { r.Installed = true }, func(r *Report) { r.Owner = true }, func(r *Report) { r.Busy = true },
		func(r *Report) { r.Free-- }, func(r *Report) { r.Tmp-- }, func(r *Report) { r.Lan = "192.168.3.2" },
		func(r *Report) { r.Model = "Cudy WR3000 v1" }, func(r *Report) { r.Board += "-ubootmod" },
		func(r *Report) { r.Arch = "aarch64_generic" }, func(r *Report) { r.Manager = "apk" },
		func(r *Report) { r.Version = "24.10.0-rc1" }, func(r *Report) { r.Version = "25.12.3" }, func(r *Report) { r.Version = "24.10.test" },
	} {
		bad := *r
		change(&bad)
		if bad.Check(fixtureHost, true) == nil {
			t.Errorf("unsafe preflight: %+v", bad)
		}
	}
	r.Free = 11 * 1024
	r.Tmp = 6 * 1024
	if r.Check(fixtureHost, true) == nil || r.Check(fixtureHost, false) != nil {
		t.Fatal("incorrect LuCI reservation")
	}
	r.Luci = true
	if err := r.Check(fixtureHost, true); err != nil {
		t.Fatal(err)
	}
}

// The SSH transport runs over a temporary Unix socket. The fake server never
// runs a command, reaches a router or opens a listening IP port.
type fixture struct {
	t *testing.T
	target
	signer                                                 ssh.Signer
	config                                                 ssh.ServerConfig
	wg                                                     sync.WaitGroup
	attempts, inspections, staged, uploads, commits        atomic.Int32
	report, dir, digest, manager, board, version, certHash string
	cert, key, pkg, archive                                []byte
	luci, badChecksum, dropInspect, dropInstall            bool
	exit                                                   uint32
}

func newFixture(t *testing.T, apk bool) *fixture {
	t.Helper()
	pub, key, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	signer, err := ssh.NewSignerFromKey(key)
	if err != nil {
		t.Fatal(err)
	}
	f := &fixture{t: t, signer: signer, dir: "/tmp/idrug-home.qI50Vm", report: fixtureStatus, digest: strings.Repeat("a1", 32), manager: "opkg", board: "cudy,wr3000s-v1", version: "24.10.5", pkg: []byte("\x1f\x8b\x08fixture")}
	if apk {
		f.version = "25.12.6"
		f.manager = "apk"
		f.board += "-ubootmod"
		f.luci = true
		f.report = strings.NewReplacer("cudy,wr3000s-v1", f.board, "Cudy WR3000S v1", "Cudy WR3000S v1 (OpenWrt U-Boot layout)", "24.10.5", f.version, "opkg", f.manager).Replace(f.report)
		f.pkg = append([]byte("ADBd"), bytes.Repeat([]byte{0, 255, 1}, 1<<17)...)
		encoded, err := x509.MarshalPKIXPublicKey(pub)
		if err != nil {
			t.Fatal(err)
		}
		f.key = pem.EncodeToMemory(&pem.Block{Type: "PUBLIC KEY", Bytes: encoded})
	}
	template := &x509.Certificate{SerialNumber: big.NewInt(1), IPAddresses: []net.IP{net.ParseIP(fixtureHost)}, NotAfter: time.Now().Add(time.Hour)}
	der, err := x509.CreateCertificate(rand.Reader, template, template, pub, key)
	if err != nil {
		t.Fatal(err)
	}
	f.cert = pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})
	f.certHash = fmt.Sprintf("%X", sha256.Sum256(der))
	f.target = target{fixtureHost, 2222, f.dialLocal}
	f.config.AuthLogCallback = func(ssh.ConnMetadata, string, error) { f.attempts.Add(1) }
	f.config.PasswordCallback = func(m ssh.ConnMetadata, p []byte) (*ssh.Permissions, error) {
		if m.User() != "root" || string(p) != fixturePassword {
			return nil, errors.New("mock rejected login")
		}
		return nil, nil
	}
	f.config.AddHostKey(signer)
	t.Cleanup(f.wg.Wait)
	return f
}

func (f *fixture) fingerprint() string { return ssh.FingerprintSHA256(f.signer.PublicKey()) }

func (f *fixture) dialLocal(network, address string, timeout time.Duration) (net.Conn, error) {
	if network != "tcp4" || address != fixtureHost+":2222" || timeout <= 0 {
		f.t.Fatal("incorrect dial target")
	}
	name := filepath.Join(f.t.TempDir(), "ssh")
	listener, err := net.Listen("unix", name)
	if err != nil {
		f.t.Fatal(err)
	}
	defer listener.Close()
	client, err := net.Dial("unix", name)
	if err != nil {
		f.t.Fatal(err)
	}
	server, err := listener.Accept()
	if err != nil {
		f.t.Fatal(err)
	}
	f.wg.Add(1)
	go func() {
		defer f.wg.Done()
		defer server.Close()
		server.SetDeadline(time.Now().Add(5 * time.Second))
		conn, chans, requests, err := ssh.NewServerConn(server, &f.config)
		if err != nil {
			return
		}
		defer conn.Close()
		go ssh.DiscardRequests(requests)
		for ch := range chans {
			if ch.ChannelType() != "session" {
				f.t.Error("unexpected SSH channel")
				ch.Reject(ssh.UnknownChannelType, "session only")
				continue
			}
			channel, reqs, err := ch.Accept()
			if err != nil {
				return
			}
			f.wg.Add(1)
			go func() {
				defer f.wg.Done()
				defer channel.Close()
				req := <-reqs
				var msg struct{ Command string }
				if req == nil || req.Type != "exec" || ssh.Unmarshal(req.Payload, &msg) != nil {
					return
				}
				req.Reply(true, nil)
				status := f.exec(channel, msg.Command)
				channel.SendRequest("exit-status", false, ssh.Marshal(struct{ Status uint32 }{status}))
			}()
		}
	}()
	return client, nil
}

func (f *fixture) exec(ch ssh.Channel, cmd string) uint32 {
	if strings.Contains(cmd, fixturePassword) || strings.Contains(cmd, f.digest) {
		f.t.Error("secret in command")
	}
	if cmd == "sh -s" {
		input, _ := io.ReadAll(ch)
		if string(input) != inspectScript {
			f.t.Error("unexpected inspection script")
		}
		f.inspections.Add(1)
		if f.dropInspect {
			ch.Close() // Lost after login, before any report or exit status.
			return 0
		}
		io.WriteString(ch, f.report)
		return 0
	}
	if strings.HasPrefix(cmd, "sh -c '") && strings.Contains(cmd, "Read-only recovery") {
		input, _ := io.ReadAll(ch)
		if string(input) != f.digest+"\n" {
			return 13
		}
		ch.Write(f.cert)
		return 0
	}
	expected := stageCommand(f.manager, f.luci)
	if f.archive != nil {
		expected += " 1"
	}
	if cmd == expected {
		f.staged.Add(1)
		fmt.Fprintln(ch, f.dir)
		commit, _ := io.ReadAll(ch)
		if string(commit) != "install\n" {
			return 10
		}
		f.commits.Add(1)
		if f.dropInstall {
			ch.Close() // Local install completed; SSH did not deliver the result.
			return 0
		}
		if f.exit != 0 {
			io.WriteString(ch.Stderr(), fixturePassword+f.digest)
			return f.exit
		}
		ch.Write(f.cert)
		return 0
	}
	_, name, found := strings.Cut(cmd, " && sha256sum ")
	if !found || !strings.Contains(cmd, "cd '"+f.dir+"'") || !strings.Contains(cmd, "cat >"+name+" ") {
		f.t.Error("unexpected upload command")
		return 10
	}
	want := map[string][]byte{"home.ipk": f.pkg, "home.apk": f.pkg, "idrug-home.pem": f.key, "owner.sha256": []byte(f.digest + "\n"), "engine-linux-arm64.tar.gz": f.archive}[name]
	input, err := io.ReadAll(ch)
	if err != nil || len(want) == 0 || !bytes.Equal(input, want) {
		f.t.Error("invalid file transfer")
		return 10
	}
	f.uploads.Add(1)
	if f.badChecksum {
		input = nil
	}
	fmt.Fprintf(ch, "%x  %s\n", sha256.Sum256(input), name)
	return 0
}

func (f *fixture) run() (string, error) {
	return f.install(f.fingerprint(), fixturePassword, f.board, f.version, f.manager, f.luci, f.digest, f.pkg, f.key)
}

func TestSSHPinning(t *testing.T) {
	f := newFixture(t, false)
	fp, err := f.probe()
	if err != nil || fp != f.fingerprint() {
		t.Fatal(fp, err)
	}
	if _, err := f.inspect("SHA256:"+strings.Repeat("A", 43), fixturePassword); err != errChanged {
		t.Fatal(err)
	}
	f.wg.Wait()
	if f.attempts.Load() != 0 {
		t.Fatal("authentication before pin validation")
	}
	if _, err := f.inspect(fp, "invalid"); err == nil || strings.Contains(err.Error(), "invalid") {
		t.Fatal("password rejected unsafely")
	}
	r, err := f.inspect(fp, fixturePassword)
	if err != nil || r.Check(fixtureHost, false) != nil || f.staged.Load() != 0 {
		t.Fatal(r, err)
	}
}

func TestInstallSSH(t *testing.T) {
	for _, apk := range []bool{false, true} {
		f := newFixture(t, apk)
		got, err := f.run()
		want := int32(2)
		if apk {
			want++
		}
		if err != nil || got != f.certHash || f.inspections.Load() != 1 || f.uploads.Load() != want || f.commits.Load() != 1 {
			t.Fatalf("apk=%t: %q, %v", apk, got, err)
		}
		if _, err := certificateHash("192.168.3.2", f.cert); err == nil {
			t.Error("accepted wrong certificate address")
		}
		if _, err := certificateHash(fixtureHost, append(f.cert, []byte("PRIVATE KEY")...)); err == nil {
			t.Error("accepted extra PEM material")
		}
	}
}

func TestRefuseChangesBeforeWrite(t *testing.T) {
	for _, modify := range []func(*fixture){
		func(f *fixture) { f.report = strings.Replace(f.report, "OWNER=0", "OWNER=1", 1) },
		func(f *fixture) { f.report = strings.Replace(f.report, "INSTALLED=0", "INSTALLED=1", 1) },
		func(f *fixture) { f.report = strings.Replace(f.report, "BUSY=0", "BUSY=1", 1) },
		func(f *fixture) { f.report = strings.Replace(f.report, "24.10.5", "24.10.6", 1) },
		func(f *fixture) { f.board += ";false" },
		func(f *fixture) { f.digest = "bad" },
		func(f *fixture) { f.manager = "opkg;false" },
	} {
		f := newFixture(t, false)
		modify(f)
		if _, err := f.run(); err == nil || f.staged.Load() != 0 || f.uploads.Load() != 0 {
			t.Fatal("attempted write with conflicting inputs", err)
		}
	}
}

func TestTransferFailure(t *testing.T) {
	for _, invalidPath := range []bool{true, false} {
		f := newFixture(t, false)
		if invalidPath {
			f.dir += "'"
		} else {
			f.badChecksum = true
		}
		if _, err := f.run(); err != errTransfer || f.commits.Load() != 0 || (invalidPath && f.uploads.Load() != 0) {
			t.Fatal(err)
		}
	}
	for status := uint32(10); status <= 14; status++ {
		f := newFixture(t, false)
		f.exit = status
		if got, err := f.run(); err == nil || err == errRemote || got != "" || strings.Contains(err.Error(), fixturePassword) || strings.Contains(err.Error(), f.digest) {
			t.Fatalf("status %d: %v", status, err)
		}
	}
}

// Exercise only the directory guard with the parent replaced by t.TempDir.
// No package manager, inspection or installation script is executed here.
func TestStagingLifecycle(t *testing.T) {
	for _, input := range []string{"", "cancel\n", "install\n"} {
		parent := t.TempDir()
		guard := strings.ReplaceAll(staging, "/tmp/idrug-home.", `"$sandbox"/idrug-home.`)
		const standIn = `kill -HUP "$$" || exit 1
[ "$(stat -c %a .)" = 700 ] || exit 1
mkdir keys.test && touch keys.test/key home.ipk owner.sha256 || exit 1
`
		ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
		cmd := exec.CommandContext(ctx, "sh", "-c", guard+standIn)
		cmd.Env = []string{"sandbox=" + parent}
		cmd.Stdin = strings.NewReader(input)
		output, err := cmd.Output()
		cancel()
		if !bytes.HasPrefix(output, []byte(parent+"/idrug-home.")) {
			t.Fatal("temporary directory outside the sandbox")
		}
		if input == "install\n" && err != nil || input != "install\n" && cmd.ProcessState.ExitCode() != 10 {
			t.Fatalf("unexpected guard status: %v", err)
		}
		if files, err := os.ReadDir(parent); err != nil || len(files) != 0 {
			t.Fatalf("guard left temporary files: %v %v", files, err)
		}
	}
}

func TestSSHRequiresPasswordAndDoesNotRetry(t *testing.T) {
	f := newFixture(t, false)
	fp := f.fingerprint()
	f.config.NoClientAuth = true
	if _, err := f.inspect(fp, fixturePassword); err != errNoPassword {
		t.Fatal(err)
	}
	if _, err := f.run(); err != errNoPassword {
		t.Fatal(err)
	}
	f.wg.Wait()
	f.config.NoClientAuth = false
	var passwords atomic.Int32
	f.config.PasswordCallback = func(ssh.ConnMetadata, []byte) (*ssh.Permissions, error) {
		passwords.Add(1)
		return nil, errors.New(fixturePassword)
	}
	if _, err := f.inspect(fp, fixturePassword); err != errLogin || passwords.Load() != 1 {
		t.Fatal("failed login retried or returned an unsafe error", err)
	}
	if f.inspections.Load() != 0 || f.staged.Load() != 0 {
		t.Fatal("ran commands without password authentication")
	}
}

func TestSSHTransportFailures(t *testing.T) {
	f := newFixture(t, false)
	for _, tc := range []struct{ cause, want error }{
		{fmt.Errorf("%s: %w", fixturePassword, os.ErrDeadlineExceeded), errSSHTimeout},
		{errors.New(fixturePassword), errSSH},
	} {
		unavailable := target{fixtureHost, 22, func(string, string, time.Duration) (net.Conn, error) { return nil, tc.cause }}
		if _, err := unavailable.probe(); err != tc.want {
			t.Fatal(err)
		}
		if _, err := unavailable.inspect(f.fingerprint(), fixturePassword); err != tc.want {
			t.Fatal(err)
		}
	}
	f.dropInspect = true
	if _, err := f.inspect(f.fingerprint(), fixturePassword); err != errSSH {
		t.Fatal("lost report should request a reconnect", err)
	}
	if _, err := f.run(); err != errSSH || f.staged.Load() != 0 {
		t.Fatal("lost preflight", err)
	}
	if _, err := f.recover(f.fingerprint(), fixturePassword, f.digest); err != errSSH {
		t.Fatal("lost preflight during recovery", err)
	}
	f.wg.Wait()
	f.dropInspect = false
	f.report = strings.Repeat("x", 8193)
	if _, err := f.inspect(f.fingerprint(), fixturePassword); err != errReport {
		t.Fatal("unbounded output accepted", err)
	}
}

func TestReconnectAfterCommit(t *testing.T) {
	f := newFixture(t, true)
	f.dropInstall = true
	if got, err := f.run(); got != "" || err != errRemote {
		t.Fatal("missing installation result", err)
	}
	f.wg.Wait()
	f.report = strings.NewReplacer("OWNER=0", "OWNER=1", "INSTALLED=0", "INSTALLED=1", "BUSY=0", "BUSY=1").Replace(f.report)
	if _, err := f.run(); err == nil {
		t.Fatal("retried a completed installation")
	}
	if got, err := f.recover(f.fingerprint(), fixturePassword, f.digest); err != nil || got != f.certHash {
		t.Fatal("failed to restore after reconnect", err)
	}
	if f.staged.Load() != 1 || f.commits.Load() != 1 {
		t.Fatal("unexpected repeat installation")
	}
}

func TestDropbearExecLimit(t *testing.T) {
	// Both targeted Dropbear releases bound one exec command at 9000 bytes.
	if n := len(stageCommand("opkg", true) + " 1"); n > 9000 {
		t.Fatalf("installer command %d bytes exceeds Dropbear limit", n)
	}
}

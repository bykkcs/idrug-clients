package bridge

import (
	"bufio"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	_ "embed"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"strings"
	"time"

	"golang.org/x/crypto/ssh"
)

//go:embed upgrade.sh
var upgradeScript string

var (
	errUpgradeUnsupported = errors.New("Обновление доступно для установленной панели 0.13.0, 0.14.0, 0.14.1, 0.14.2, 0.16.0, 0.16.1 или 0.17.0 на Cudy WR3000S v1 с OpenWrt 24.10, opkg и совместимым движком")
	errUpgradeOld         = errors.New("Панель не обновлена. Проверьте владельца, работу прежней версии и свободное место")
	errUpgradeRollback    = errors.New("Обновление отменено. Восстановлена прежняя версия панели")
	errUpgradeUnknown     = errors.New("Не удалось подтвердить обновление или восстановление. Проверьте доступ к панели и состояние пакета")
)

// Upgrade only accepts an Android-verified, generic opkg package. The public
// TLS pin must be unchanged. No owner key or subscription is sent to SSH.
func Upgrade(host string, port int, fingerprint, password, ownerDigest, packageSHA string, pkg []byte) (string, error) {
	return target{host, port, net.DialTimeout}.upgrade(fingerprint, password, ownerDigest, packageSHA, pkg)
}

func (t target) upgrade(fp, password, digest, sum string, pkg []byte) (string, error) {
	if !validAssets("opkg", pkg, nil) || !strings.EqualFold(sum, fmt.Sprintf("%x", sha256.Sum256(pkg))) {
		return "", errAsset
	}
	if _, err := hex.DecodeString(digest); err != nil || len(digest) != 64 {
		return "", errRecovery
	}
	c, err := t.login(fp, password)
	if err != nil {
		return "", err
	}
	defer c.net.Close()
	r, err := c.report()
	if err != nil {
		return "", err
	}
	if !upgradeSupported(*r, t.host) {
		return "", errUpgradeUnsupported
	}
	digest = strings.ToLower(digest)
	recoverCmd := "sh -c '" + strings.ReplaceAll(recoveryScript, "'", `'"'"'`) + "'"
	cert, err := c.query(recoverCmd, []byte(digest+"\n"), errRecovery)
	if err != nil {
		return "", err
	}
	pin, err := certificateHash(t.host, []byte(cert))
	if err != nil {
		return "", err
	}
	check := func() bool {
		// procd can report "running" while the HTTPS listener is still starting.
		until := time.Now().Add(5 * time.Second)
		for {
			if t.upgradeHealth(cert, pin) {
				return true
			}
			if time.Now().After(until) {
				return false
			}
			time.Sleep(300 * time.Millisecond)
		}
	}
	if !check() {
		return "", errUpgradeOld
	}
	if err := c.upgradePackage(pkg, digest, strings.ToLower(sum), check); err != nil {
		return "", err
	}
	return pin, nil
}

func upgradeSupported(r Report, host string) bool {
	if !r.Installed || !r.Owner || !r.Busy || r.NeedsEngine || r.Manager != "opkg" || r.Tmp < 24*1024 {
		return false
	}
	// Reuse the installer's model, firmware, architecture, space and LAN checks.
	r.Installed, r.Owner, r.Busy = false, false, false
	return r.Check(host, false) == nil
}

// Check the actual HTTPS service from the phone, without sending any
// credentials or following redirects. Trust only the leaf recovered via SSH.
func (t target) upgradeHealth(cert, pin string) bool {
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM([]byte(cert)) {
		return false
	}
	tr := &http.Transport{Dial: t.dialer, DisableKeepAlives: true, MaxResponseHeaderBytes: 16384,
		TLSClientConfig: &tls.Config{RootCAs: pool, MinVersion: tls.VersionTLS13}}
	client := http.Client{Transport: tr, Timeout: 5 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	response, err := client.Get("https://" + t.host + ":9443/")
	if err != nil {
		return false
	}
	defer response.Body.Close()
	return response.StatusCode == http.StatusOK && response.TLS != nil && len(response.TLS.PeerCertificates) > 0 &&
		fmt.Sprintf("%X", sha256.Sum256(response.TLS.PeerCertificates[0].Raw)) == pin
}

func (t target) dialer(network, address string) (net.Conn, error) {
	return t.dial("tcp4", address, 4*time.Second)
}

func (c *connection) upgradePackage(pkg []byte, digest, sum string, health func() bool) error {
	if c.net.SetDeadline(time.Now().Add(2*time.Minute)) != nil {
		return errTransfer
	}
	session, err := c.NewSession()
	if err != nil {
		return errTransfer
	}
	defer session.Close()
	in, err := session.StdinPipe()
	if err != nil {
		return errTransfer
	}
	defer in.Close()
	out, err := session.StdoutPipe()
	if err != nil {
		return errTransfer
	}
	// Reuse the private staging directory and cleanup guard from install.
	command := staging + "sh -c '" + strings.ReplaceAll(engineProbe+"\n"+upgradeScript, "'", `'"'"'`) + "' idrug-upgrade"
	if session.Start(command) != nil {
		return errTransfer
	}
	reader := bufio.NewReaderSize(out, 128)
	line, err := reader.ReadSlice('\n')
	dir := strings.TrimSuffix(string(line), "\n")
	if err != nil || !workDir.MatchString(dir) || !c.upload(dir, "home.ipk", pkg) {
		return errTransfer
	}
	if c.net.SetDeadline(time.Now().Add(3*time.Minute)) != nil {
		return errTransfer
	}
	// The package check and proof of ownership travel on stdin, not via argv.
	if _, err := io.WriteString(in, "install\n"+digest+"\n"+sum+"\n"); err != nil {
		return errUpgradeUnknown
	}
	line, err = reader.ReadSlice('\n')
	confirm := err == nil && string(line) == "READY\n" && health()
	if confirm {
		_, err = io.WriteString(in, "confirm\n")
		confirm = err == nil
	}
	_ = in.Close() // EOF without "confirm" triggers the local rollback.
	err = session.Wait()
	if err == nil && confirm {
		return nil
	}
	var exit *ssh.ExitError
	if errors.As(err, &exit) {
		switch exit.ExitStatus() {
		case 20:
			return errUpgradeOld
		case 21:
			if health() {
				return errUpgradeRollback
			}
		}
	}
	return errUpgradeUnknown
}

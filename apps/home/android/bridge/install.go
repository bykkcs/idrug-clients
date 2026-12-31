package bridge

import (
	"bufio"
	"bytes"
	"crypto/sha256"
	"crypto/x509"
	_ "embed"
	"encoding/hex"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net"
	"regexp"
	"strings"
	"time"

	"golang.org/x/crypto/ssh"
)

//go:embed install.sh
var installScript string

var (
	errEngine   = errors.New("Не удалось проверить движок iDrug. Повторите проверку роутера и загрузку")
	workDir     = regexp.MustCompile(`^/tmp/idrug-home\.[a-zA-Z0-9]{6}$`)
	errAsset    = errors.New("Проверьте пакет iDrug Home и его открытый ключ в приложении")
	errTransfer = errors.New("Не удалось передать и проверить файлы. Установка не началась")
	errRemote   = errors.New("Связь прервалась или истекло время установки. Проверьте состояние роутера и сохраните ключ владельца")
	errCert     = errors.New("Не удалось проверить сертификат панели. Сохраните ключ владельца и проверьте состояние роутера")
)

const engineBytes = 16208711
const engineSHA = "f13ce6083fe43ffbbc748a41f29d5fbc3e5cab58ce515934768b49bb0f85c570"

func verifiedEngine(archive []byte) bool {
	return len(archive) == engineBytes && fmt.Sprintf("%x", sha256.Sum256(archive)) == engineSHA
}

// InstallWithEngine adds the pinned ARM64 archive to the same SSH transaction
// as the panel. The system sing-box executable is never replaced.
func InstallWithEngine(host string, port int, fingerprint, password, board, version, manager string, luci bool, ownerDigest string, pkg, pem, archive []byte) (string, error) {
	if !verifiedEngine(archive) {
		return "", errEngine
	}
	return target{host, port, net.DialTimeout}.installAssets(fingerprint, password, board, version, manager, luci, ownerDigest, pkg, pem, archive)
}

// Install receives a package verified against the manifest pinned by Android. The plaintext
// owner key stays on the phone. The result is SHA-256 of the DER certificate.
func Install(host string, port int, fingerprint, password, board, version, manager string, luci bool, ownerDigest string, pkg, pem []byte) (string, error) {
	return target{host, port, net.DialTimeout}.install(fingerprint, password, board, version, manager, luci, ownerDigest, pkg, pem)
}

func (t target) install(fp, password, board, version, manager string, luci bool, digest string, pkg, key []byte) (string, error) {
	return t.installAssets(fp, password, board, version, manager, luci, digest, pkg, key, nil)
}

func (t target) installAssets(fp, password, board, version, manager string, luci bool, digest string, pkg, key, archive []byte) (string, error) {
	if len(digest) != 64 {
		return "", errors.New("Некорректная контрольная сумма ключа владельца")
	}
	if _, err := hex.DecodeString(digest); err != nil {
		return "", errors.New("Некорректная контрольная сумма ключа владельца")
	}
	if !validAssets(manager, pkg, key) {
		return "", errAsset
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
	if archive == nil {
		// Install retains the original panel-only storage requirements.
		r.NeedsEngine = false
	} else if !r.NeedsEngine {
		return "", errEngine
	}
	if err := r.Check(t.host, luci); err != nil {
		return "", err
	}
	if r.Board != board || r.Version != version || r.Manager != manager {
		return "", errors.New("Данные роутера изменились. Проверьте его заново")
	}
	cert, err := c.stage(r.Manager, luci && !r.Luci, []byte(digest+"\n"), pkg, key, archive)
	if err != nil {
		return "", err
	}
	return certificateHash(t.host, cert)
}

func validAssets(manager string, pkg, key []byte) bool {
	if len(pkg) > 6<<20 {
		return false
	}
	switch manager {
	case "opkg":
		return bytes.HasPrefix(pkg, []byte{0x1f, 0x8b, 0x08})
	case "apk":
		if !bytes.HasPrefix(pkg, []byte("ADB")) || len(key) > 8192 || !bytes.HasPrefix(key, []byte("-----BEGIN PUBLIC KEY-----")) {
			return false
		}
		block, rest := pem.Decode(key)
		if block == nil || block.Type != "PUBLIC KEY" || len(bytes.TrimSpace(rest)) != 0 {
			return false
		}
		_, err := x509.ParsePKIXPublicKey(block.Bytes)
		return err == nil
	}
	return false
}

// A holding shell owns the directory. It only starts the installer after
// every upload has been checked and the client explicitly commits. EOF,
// interruption and normal exit all remove the private working directory.
const staging = `export PATH=/bin:/usr/bin:/sbin:/usr/sbin LC_ALL=C
umask 077
work=$(mktemp -d /tmp/idrug-home.XXXXXX) || exit 10
case "$work" in /tmp/idrug-home.??????) ;; *) exit 10 ;; esac
trap 'cd / && rm -rf "$work"' EXIT
trap 'exit 10' HUP INT TERM
cd "$work" || exit 10
printf '%s\n' "$work"
IFS= read -r action && [ "$action" = install ] || exit 10
# Once authorised, let the installer finish even if the SSH session drops.
# Keep the upload directory until the child exits.
trap '' HUP
umask 022
`

func stageCommand(manager string, luci bool) string {
	flag := "0"
	if luci {
		flag = "1"
	}
	// Script is embedded, manager is one of two constants verified by Check.
	return staging + "sh -c '" + strings.ReplaceAll(engineProbe+"\n"+installScript, "'", `'"'"'`) + "' idrug-install " + manager + " " + flag + " 0"
}

func (c *connection) stage(manager string, luci bool, owner, pkg, key, archive []byte) ([]byte, error) {
	cmd, transfer := stageCommand(manager, luci), time.Minute
	if archive != nil {
		cmd += " 1"
		transfer = 3 * time.Minute
	}
	if c.net.SetDeadline(time.Now().Add(transfer)) != nil {
		return nil, errTransfer
	}
	session, err := c.NewSession()
	if err != nil {
		return nil, errTransfer
	}
	defer session.Close()
	in, err := session.StdinPipe()
	if err != nil {
		return nil, errTransfer
	}
	out, err := session.StdoutPipe()
	if err != nil {
		return nil, errTransfer
	}
	if session.Start(cmd) != nil {
		return nil, errTransfer
	}
	committed := false
	defer func() {
		if !committed {
			// Give the guard a short chance to report cleanup before closing.
			_ = c.net.SetDeadline(time.Now().Add(2 * time.Second))
			_ = in.Close()
			_ = session.Wait()
		}
	}()
	reader := bufio.NewReaderSize(out, 128)
	line, err := reader.ReadSlice('\n')
	if err != nil {
		return nil, errTransfer
	}
	dir := strings.TrimSuffix(string(line), "\n")
	if !workDir.MatchString(dir) {
		return nil, errTransfer
	}
	if manager == "apk" {
		if !c.upload(dir, "home.apk", pkg) || !c.upload(dir, "idrug-home.pem", key) {
			return nil, errTransfer
		}
	} else if !c.upload(dir, "home.ipk", pkg) {
		return nil, errTransfer
	}
	if !c.upload(dir, "owner.sha256", owner) {
		return nil, errTransfer
	}
	if archive != nil && !c.upload(dir, "engine-linux-arm64.tar.gz", archive) {
		return nil, errTransfer
	}
	timeout := 90 * time.Second
	if luci {
		timeout = 4 * time.Minute
	}
	if c.net.SetDeadline(time.Now().Add(timeout)) != nil {
		return nil, errTransfer
	}
	committed = true
	if _, err := io.WriteString(in, "install\n"); err != nil {
		return nil, errRemote
	}
	_ = in.Close()
	const limit = 16 << 10
	cert, err := io.ReadAll(io.LimitReader(reader, limit+1))
	if err != nil || len(cert) > limit {
		return nil, errRemote
	}
	if err := session.Wait(); err != nil {
		return nil, installError(err)
	}
	return cert, nil
}

func (c *connection) upload(dir, name string, data []byte) bool {
	// The only variable path is an allow-listed mktemp result. Keep file
	// contents and checksums out of command lines and shell arguments.
	command := "umask 077; set -C; cd '" + dir + "' && [ \"$(pwd -P)\" = '" + dir + "' ] && cat >" + name + " && sha256sum " + name
	want := fmt.Sprintf("%x  %s\n", sha256.Sum256(data), name)
	got, err := c.run(command, data)
	return err == nil && got == want
}

func installError(err error) error {
	var failure *ssh.ExitError
	if errors.As(err, &failure) {
		switch failure.ExitStatus() {
		case 10:
			return errors.New("Параметры роутера изменились. Повторите проверку OpenWrt")
		case 11:
			return errors.New("Не удалось установить LuCI. Проверьте интернет на роутере и доступность репозиториев OpenWrt")
		case 12:
			return errors.New("Менеджер пакетов не смог установить iDrug Home. Проверьте состояние роутера")
		case 13:
			return errors.New("Не удалось записать ключ владельца. Существующий ключ не заменён")
		case 14:
			return errors.New("Не удалось подтвердить запуск iDrug Home. Сохраните ключ владельца и проверьте службу на роутере")
		case 15:
			return errEngine
		}
	}
	return errRemote
}

func certificateHash(host string, data []byte) (string, error) {
	block, rest := pem.Decode(data)
	if block == nil || block.Type != "CERTIFICATE" || !bytes.HasPrefix(data, []byte("-----BEGIN CERTIFICATE-----")) || len(bytes.TrimSpace(rest)) > 0 {
		return "", errCert
	}
	cert, err := x509.ParseCertificate(block.Bytes)
	if err != nil || cert.VerifyHostname(host) != nil {
		return "", errCert
	}
	return fmt.Sprintf("%X", sha256.Sum256(cert.Raw)), nil
}

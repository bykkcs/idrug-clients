package bridge

import (
	_ "embed"
	"encoding/hex"
	"errors"
	"net"
	"strings"
)

//go:embed recover.sh
var recoveryScript string

var errRecovery = errors.New("Не удалось подтвердить ключ владельца и сертификат панели. Настройки роутера не изменились")

// Recover reads the public certificate through a fresh pinned SSH connection.
// Only an existing key from the phone's keystore may be used for recovery.
func Recover(host string, port int, fingerprint, password, ownerDigest string) (string, error) {
	return target{host, port, net.DialTimeout}.recover(fingerprint, password, ownerDigest)
}

func (t target) recover(fp, password, digest string) (string, error) {
	if len(digest) != 64 {
		return "", errRecovery
	}
	if _, err := hex.DecodeString(digest); err != nil {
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
	if !r.Installed || !r.Owner || r.Lan != t.host {
		return "", errRecovery
	}
	command := "sh -c '" + strings.ReplaceAll(recoveryScript, "'", `'"'"'`) + "'"
	out, err := c.query(command, []byte(strings.ToLower(digest)+"\n"), errRecovery)
	if err != nil {
		return "", err
	}
	return certificateHash(t.host, []byte(out))
}

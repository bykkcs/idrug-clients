package bridge

import (
	"encoding/hex"
	"errors"
	"net"
	"strings"
)

var errImage = errors.New("Не совпадают плата, версия, архитектура или адрес предустановленной прошивки")

// Standard builds reject every image claim. Only a separate bench build can opt in.
var imageClaimMode string

// Separate from Check: this operation NEVER uploads firmware, an executable, or
// a package. Only a pinned SSH login can authorize first claim.
func (r *Report) CheckImage(host string) error {
	if imageClaimMode != "bench-only" || r == nil || r.ImageRevision != "r33553-be3d18fc70" || r.ImageTarget != "mediatek/filogic" || !privateIPv4(host) || r.Lan != host || r.Board == "" || r.Board != r.ImageBoard || r.Version != "25.12.7" || r.Arch != "aarch64_cortex-a53" || r.Manager != "apk" || r.Installed || (!r.Owner && r.Busy) {
		return errImage
	}
	model, ok := imageBoards[r.Board]
	if !ok || model != r.Model || r.ImagePayload == "" || r.ImagePayload != imagePayloads[r.Board] {
		return errImage
	}
	return nil
}
func ClaimImage(host string, port int, fp, password, board, digest string) (string, error) {
	if imageClaimMode != "bench-only" || !privateIPv4(host) {
		return "", errImage
	}
	if _, ok := imageBoards[board]; !ok {
		return "", errImage
	}
	_, err := hex.DecodeString(digest)
	if len(digest) != 64 || err != nil {
		return "", errImage
	}
	c, err := (target{host, port, net.DialTimeout}).login(fp, password)
	if err != nil {
		return "", err
	}
	defer c.net.Close()
	r, err := c.report()
	if err != nil {
		return "", err
	}
	if err = r.CheckImage(host); err != nil || r.Board != board {
		return "", errImage
	}
	// Identical digest may complete interrupted pairing; mismatch never overwrites.
	cert, err := c.query("/rom/usr/sbin/idrug-home-claim", []byte(strings.ToLower(digest)+"\n"), errRecovery)
	if err != nil {
		return "", err
	}
	return certificateHash(host, []byte(cert))
}

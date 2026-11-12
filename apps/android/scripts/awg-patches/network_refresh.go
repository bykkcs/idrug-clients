package main

import (
	"github.com/amnezia-vpn/amneziawg-go/v3/device"
	"strings"
)

func refreshDeviceNetwork(d *device.Device, endpoints string) error {
	// Endpoint-only UAPI updates preserve keys, peers and the TUN descriptor.
	if endpoints != "" {
		if err := d.IpcSet(endpoints); err != nil {
			return err
		}
	}
	if err := d.BindUpdate(); err != nil {
		return err
	}
	config, err := d.IpcGet()
	if err != nil {
		return err
	}
	for _, line := range strings.Split(config, "\n") {
		value, ok := strings.CutPrefix(line, "public_key=")
		if !ok {
			continue
		}
		var key device.NoisePublicKey
		if err := key.FromHex(value); err != nil {
			return err
		}
		if peer := d.LookupPeer(key); peer != nil {
			// Native handshake rate limiting remains authoritative.
			_ = peer.SendHandshakeInitiation(false)
			peer.SendKeepalive()
		}
	}
	return nil
}

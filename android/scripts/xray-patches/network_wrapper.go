//go:build android

package libXray

import (
	"errors"

	"github.com/xtls/libxray/dns"
)

type NetworkResolver interface {
	// LookupIP returns all addresses, separated by whitespace, or an empty string
	// on failure. Android must resolve on the physical Network bound to Xray.
	LookupIP(host string) string
}

func SetNetworkDNS(resolver NetworkResolver) error {
	if resolver == nil {
		return errors.New("network DNS resolver is nil")
	}
	dns.SetNetworkDNS(resolver.LookupIP)
	return nil
}

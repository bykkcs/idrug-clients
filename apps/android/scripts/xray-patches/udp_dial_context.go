package internet

import (
	"context"
	"github.com/xtls/xray-core/common/errors"
	"github.com/xtls/xray-core/common/net"
)

// Preserve ResolveUDPAddr's IPv4 preference for names, without dropping the
// caller's cancellation. Literal addresses need no DNS and retain their family.
func resolveUDPDestination(ctx context.Context, dest net.Destination) (*net.UDPAddr, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if dest.Address.Family().IsIP() {
		return &net.UDPAddr{IP: dest.Address.IP(), Port: int(dest.Port)}, nil
	}
	ips, err := net.DefaultResolver.LookupIPAddr(ctx, dest.Address.Domain())
	if err != nil {
		return nil, err
	}
	if len(ips) == 0 {
		return nil, errors.New("no IP address for UDP destination")
	}
	selected := ips[0]
	for _, candidate := range ips {
		if candidate.IP.To4() != nil {
			selected = candidate
			break
		}
	}
	return &net.UDPAddr{IP: selected.IP, Zone: selected.Zone, Port: int(dest.Port)}, nil
}

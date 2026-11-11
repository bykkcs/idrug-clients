//go:build linux

package internet

import (
	"context"
	"golang.org/x/sys/unix"
	"net"
	"syscall"
	"testing"
)

// SOCKS UDP ASSOCIATE requests a distinct ephemeral endpoint for every owner.
// SO_REUSEPORT makes bind(:0) silently reuse another live association's port;
// the kernel's hash then delivers its traffic to an unrelated source filter.
func TestIDrugEphemeralUDPListenerIsExclusive(t *testing.T) {
	c, err := ListenSystemPacket(context.Background(), &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)}, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	raw, err := c.(syscall.Conn).SyscallConn()
	if err != nil {
		t.Fatal(err)
	}
	var reuse int
	var sockErr error
	if err = raw.Control(func(fd uintptr) { reuse, sockErr = unix.GetsockoptInt(int(fd), unix.SOL_SOCKET, unix.SO_REUSEPORT) }); err != nil {
		t.Fatal(err)
	}
	if sockErr != nil {
		t.Fatal(sockErr)
	}
	if reuse != 0 {
		t.Error("ephemeral per-owner UDP listener has SO_REUSEPORT; bind(:0) can collide")
	}
	other, err := ListenSystemPacket(context.Background(), c.LocalAddr(), nil)
	if other != nil {
		other.Close()
		t.Error("another listener stole the live association's address")
	}
	if err == nil {
		t.Error("expected address-in-use for exclusive association")
	}
}

func TestIDrugEphemeralUDPAssociationsHaveDistinctEndpoints(t *testing.T) {
	seen := map[string]bool{}
	for i := 0; i < 256; i++ {
		c, err := ListenSystemPacket(context.Background(), &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)}, nil)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { c.Close() })
		addr := c.LocalAddr().String()
		if seen[addr] {
			t.Fatalf("two live UDP associations share %s after %d binds", addr, i)
		}
		seen[addr] = true
	}
}

func TestIDrugFixedUDPServerPortStillSupportsReuse(t *testing.T) {
	reservation, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	addr := reservation.LocalAddr()
	reservation.Close()
	first, err := ListenSystemPacket(context.Background(), addr, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer first.Close()
	second, err := ListenSystemPacket(context.Background(), addr, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer second.Close()
}

package internet

import (
	"context"
	"errors"
	"net"
	"syscall"
	"testing"

	xnet "github.com/xtls/xray-core/common/net"
)

func TestIDrugControllerFailureAbortsTCPAndUDP(t *testing.T) {
	old := Controllers
	t.Cleanup(func() { Controllers = old })
	rejected := errors.New("test network generation rejected")
	for _, network := range []xnet.Network{xnet.Network_TCP, xnet.Network_UDP} {
		t.Run(network.String(), func(t *testing.T) {
			calls := 0
			Controllers = []func(string, string, syscall.RawConn) error{func(_, _ string, c syscall.RawConn) error { calls++; return rejected }}
			conn, err := (&DefaultSystemDialer{}).Dial(context.Background(), nil, xnet.Destination{Network: network, Address: xnet.LocalHostIP, Port: 9}, nil)
			if conn != nil {
				conn.Close()
				t.Fatal("controller failure returned usable socket")
			}
			if !errors.Is(err, rejected) || calls != 1 {
				t.Fatalf("error=%v calls=%d", err, calls)
			}
		})
	}
}

func TestIDrugControllerAcceptsTCPAndUDPBeforeUse(t *testing.T) {
	old := Controllers
	t.Cleanup(func() { Controllers = old })
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	for _, network := range []xnet.Network{xnet.Network_TCP, xnet.Network_UDP} {
		calls := 0
		Controllers = []func(string, string, syscall.RawConn) error{func(_, _ string, c syscall.RawConn) error {
			return c.Control(func(fd uintptr) {
				if fd == 0 {
					t.Error("invalid descriptor")
				}
				calls++
			})
		}}
		conn, err := (&DefaultSystemDialer{}).Dial(context.Background(), nil, xnet.Destination{Network: network, Address: xnet.LocalHostIP, Port: xnet.Port(listener.Addr().(*net.TCPAddr).Port)}, nil)
		if err != nil {
			t.Fatal(err)
		}
		conn.Close()
		if calls != 1 {
			t.Fatalf("controller calls=%d", calls)
		}
	}
}

func TestIDrugKeepalivePolicyReachesSocket(t *testing.T) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	conn, err := (&DefaultSystemDialer{}).Dial(context.Background(), nil, xnet.Destination{
		Network: xnet.Network_TCP, Address: xnet.LocalHostIP,
		Port: xnet.Port(listener.Addr().(*net.TCPAddr).Port),
	}, &SocketConfig{TcpKeepAliveIdle: 300, TcpKeepAliveInterval: 60})
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	raw, err := conn.(syscall.Conn).SyscallConn()
	if err != nil {
		t.Fatal(err)
	}
	if err := raw.Control(func(fd uintptr) {
		for _, option := range []struct{ name, want int }{{syscall.TCP_KEEPIDLE, 300}, {syscall.TCP_KEEPINTVL, 60}} {
			got, err := syscall.GetsockoptInt(int(fd), syscall.IPPROTO_TCP, option.name)
			if err != nil || got != option.want {
				t.Errorf("socket option %d = %d, error %v; want %d seconds", option.name, got, err, option.want)
			}
		}
	}); err != nil {
		t.Fatal(err)
	}
}

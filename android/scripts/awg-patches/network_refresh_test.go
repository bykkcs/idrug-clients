package main

import (
	"context"
	"crypto/ecdh"
	"crypto/rand"
	"fmt"
	"io"
	"net"
	"net/netip"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/amnezia-vpn/amneziawg-go/v3/conn"
	"github.com/amnezia-vpn/amneziawg-go/v3/device"
	"github.com/amnezia-vpn/amneziawg-go/v3/tun/netstack"
)

func TestAWGProtectedBindRejectsAndClosesUnprotectedSocket(t *testing.T) {
	b := newProtectedBind(func(int) bool { return false })
	defer b.Close()
	if _, _, err := b.Open(0); err == nil {
		t.Fatal("unprotected bind accepted")
	}
	if _, err := b.PeekLookAtSocketFd4(); err == nil {
		t.Fatal("rejected socket still open")
	}
}

func TestAWGNetworkRecoveryPreservesEncryptedTCPSession(t *testing.T) {
	serverKey, _ := ecdh.X25519().GenerateKey(rand.Reader)
	clientKey, _ := ecdh.X25519().GenerateKey(rand.Reader)
	serverTun, serverStack, err := netstack.CreateNetTUN([]netip.Addr{netip.MustParseAddr("10.97.0.1")}, nil, 1280)
	if err != nil {
		t.Fatal(err)
	}
	server := device.NewDevice(serverTun, conn.NewStdNetBind(), device.NewLogger(device.LogLevelSilent, ""))
	defer server.Close()
	if err := server.IpcSet(fmt.Sprintf("private_key=%x\nlisten_port=0\npublic_key=%x\nallowed_ip=10.97.0.2/32\n", serverKey.Bytes(), clientKey.PublicKey().Bytes())); err != nil {
		t.Fatal(err)
	}
	if err := server.Up(); err != nil {
		t.Fatal(err)
	}
	port := func() string {
		text, err := server.IpcGet()
		if err != nil {
			t.Fatal(err)
		}
		for _, line := range strings.Split(text, "\n") {
			if value, ok := strings.CutPrefix(line, "listen_port="); ok {
				return value
			}
		}
		t.Fatal("server port absent")
		return ""
	}
	listener, err := serverStack.ListenTCP(&net.TCPAddr{IP: net.ParseIP("10.97.0.1"), Port: 8080})
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	serverDone := make(chan struct{})
	go func() {
		defer close(serverDone)
		c, err := listener.Accept()
		if err == nil {
			defer c.Close()
			_, _ = io.Copy(c, c)
		}
	}()

	clientTun, clientStack, err := netstack.CreateNetTUN([]netip.Addr{netip.MustParseAddr("10.97.0.2")}, nil, 1280)
	if err != nil {
		t.Fatal(err)
	}
	var protections atomic.Int32
	var accept atomic.Bool
	accept.Store(true)
	bind := newProtectedBind(func(fd int) bool {
		if _, err := syscall.GetsockoptInt(fd, syscall.SOL_SOCKET, syscall.SO_TYPE); err != nil {
			return false
		}
		protections.Add(1)
		return accept.Load()
	})
	client := device.NewDevice(clientTun, bind, device.NewLogger(device.LogLevelSilent, ""))
	defer client.Close()
	if err := client.IpcSet(fmt.Sprintf("private_key=%x\npublic_key=%x\nallowed_ip=0.0.0.0/0\nendpoint=127.0.0.1:%s\n", clientKey.Bytes(), serverKey.PublicKey().Bytes(), port())); err != nil {
		t.Fatal(err)
	}
	if err := client.Up(); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	stream, err := clientStack.DialContext(ctx, "tcp", "10.97.0.1:8080")
	if err != nil {
		t.Fatal(err)
	}
	defer stream.Close()
	exchange := func(n int) {
		stream.SetDeadline(time.Now().Add(5 * time.Second))
		data := []byte(fmt.Sprintf("same encrypted TCP/TUN session %d", n))
		if _, err := stream.Write(data); err != nil {
			t.Fatal(err)
		}
		reply := make([]byte, len(data))
		if _, err := io.ReadFull(stream, reply); err != nil {
			t.Fatal(err)
		}
		if string(reply) != string(data) {
			t.Fatal("payload differs")
		}
	}
	exchange(0)
	for i := 1; i <= 3; i++ {
		before := protections.Load()
		if err := server.IpcSet("listen_port=0\n"); err != nil {
			t.Fatal(err)
		}
		update := fmt.Sprintf("public_key=%x\nupdate_only=true\nendpoint=127.0.0.1:%s\n", serverKey.PublicKey().Bytes(), port())
		if err := refreshDeviceNetwork(client, update); err != nil {
			t.Fatal(err)
		}
		if protections.Load() <= before {
			t.Fatal("new sockets were not protected")
		}
		exchange(i)
	}
	accept.Store(false)
	if err := refreshDeviceNetwork(client, ""); err == nil {
		t.Fatal("failed protection was ignored")
	}
	accept.Store(true)
	if err := refreshDeviceNetwork(client, ""); err != nil {
		t.Fatal(err)
	}
	exchange(4)
	stream.Close()
	select {
	case <-serverDone:
	case <-time.After(5 * time.Second):
		t.Fatal("server stream did not finish")
	}
}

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
	"testing"
	"time"

	"github.com/amnezia-vpn/amneziawg-go/v3/conn"
	"github.com/amnezia-vpn/amneziawg-go/v3/device"
	"github.com/amnezia-vpn/amneziawg-go/v3/tun/netstack"
)

func encryptedRouterFixture(t *testing.T, credentials ...routerConfig) (string, *netstack.Net) {
	t.Helper()
	serverKey, _ := ecdh.X25519().GenerateKey(rand.Reader)
	clientKey, _ := ecdh.X25519().GenerateKey(rand.Reader)
	tun, stack, e := netstack.CreateNetTUN([]netip.Addr{netip.MustParseAddr("10.97.0.1")}, nil, 1280)
	if e != nil {
		t.Fatal(e)
	}
	server := device.NewDevice(tun, conn.NewDefaultBind(), device.NewLogger(device.LogLevelSilent, ""))
	t.Cleanup(server.Close)
	if e = server.IpcSet(fmt.Sprintf("private_key=%x\nlisten_port=0\npublic_key=%x\nallowed_ip=10.97.0.2/32\n", serverKey.Bytes(), clientKey.PublicKey().Bytes())); e != nil {
		t.Fatal(e)
	}
	if e = server.Up(); e != nil {
		t.Fatal(e)
	}
	state, _ := server.IpcGet()
	port := ""
	for _, line := range strings.Split(state, "\n") {
		if strings.HasPrefix(line, "listen_port=") {
			port = strings.TrimPrefix(line, "listen_port=")
		}
	}
	clientTun, clientStack, e := netstack.CreateNetTUN([]netip.Addr{netip.MustParseAddr("10.97.0.2")}, nil, 1280)
	if e != nil {
		t.Fatal(e)
	}
	client := device.NewDevice(clientTun, conn.NewDefaultBind(), device.NewLogger(device.LogLevelSilent, ""))
	t.Cleanup(client.Close)
	if e = client.IpcSet(fmt.Sprintf("private_key=%x\npublic_key=%x\nendpoint=127.0.0.1:%s\nallowed_ip=10.97.0.1/32\n", clientKey.Bytes(), serverKey.PublicKey().Bytes(), port)); e != nil {
		t.Fatal(e)
	}
	if e = client.Up(); e != nil {
		t.Fatal(e)
	}
	tcp, e := stack.ListenTCP(&net.TCPAddr{IP: net.ParseIP("10.97.0.1"), Port: 8080})
	if e != nil {
		t.Fatal(e)
	}
	t.Cleanup(func() { tcp.Close() })
	go func() {
		for {
			c, e := tcp.Accept()
			if e != nil {
				return
			}
			go func() { defer c.Close(); _, _ = io.Copy(c, c) }()
		}
	}()
	udp, e := stack.ListenUDP(&net.UDPAddr{IP: net.ParseIP("10.97.0.1"), Port: 8080})
	if e != nil {
		t.Fatal(e)
	}
	t.Cleanup(func() { udp.Close() })
	go func() {
		b := make([]byte, 4096)
		for {
			n, source, e := udp.ReadFrom(b)
			if e != nil {
				return
			}
			_, _ = udp.WriteTo(b[:n], source)
		}
	}()
	listener, e := net.Listen("tcp4", "127.0.0.1:0")
	if e != nil {
		t.Fatal(e)
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- serveSOCKS(ctx, listener, clientStack, credentials...) }()
	t.Cleanup(func() {
		cancel()
		select {
		case <-done:
		case <-time.After(3 * time.Second):
			t.Error("router shutdown leaked workers")
		}
	})
	return listener.Addr().String(), clientStack
}

func socksClient(t *testing.T, address string, command byte, destination string, credentials ...routerConfig) (net.Conn, string) {
	t.Helper()
	c, e := net.Dial("tcp4", address)
	if e != nil {
		t.Fatal(e)
	}
	t.Cleanup(func() { c.Close() })
	_ = c.SetDeadline(time.Now().Add(4 * time.Second))
	// Fragmented greeting and request must not be mistaken for whole frames.
	method := byte(0)
	if len(credentials) > 0 {
		method = 2
	}
	for _, b := range []byte{5, 1, method} {
		_, _ = c.Write([]byte{b})
	}
	var hello [2]byte
	if _, e = io.ReadFull(c, hello[:]); e != nil || hello != [2]byte{5, method} {
		t.Fatalf("greeting: %v %v", hello, e)
	}
	if method == 2 {
		auth := credentials[0]
		packet := append([]byte{1, byte(len(auth.Username))}, []byte(auth.Username)...)
		packet = append(packet, byte(len(auth.Password)))
		packet = append(packet, []byte(auth.Password)...)
		for _, b := range packet {
			_, _ = c.Write([]byte{b})
		}
		if _, e = io.ReadFull(c, hello[:]); e != nil || hello != [2]byte{1, 0} {
			t.Fatalf("authentication: %v %v", hello, e)
		}
	}
	addr, _ := socksAddress(destination)
	for _, b := range append([]byte{5, command, 0}, addr...) {
		_, _ = c.Write([]byte{b})
	}
	var head [3]byte
	if _, e = io.ReadFull(c, head[:]); e != nil || head[1] != 0 {
		t.Fatalf("SOCKS reply %v %v", head, e)
	}
	bound, e := readSOCKSAddress(c)
	if e != nil {
		t.Fatal(e)
	}
	return c, bound
}

func TestRouterTCPAndUDPTraverseEncryptedAWG(t *testing.T) {
	auth := routerConfig{Username: strings.Repeat("u", 32), Password: strings.Repeat("p", 64)}
	address, _ := encryptedRouterFixture(t, auth)
	tcp, _ := socksClient(t, address, 1, "10.97.0.1:8080", auth)
	payload := []byte("encrypted tcp payload")
	_, _ = tcp.Write(payload)
	reply := make([]byte, len(payload))
	if _, e := io.ReadFull(tcp, reply); e != nil || string(reply) != string(payload) {
		t.Fatalf("TCP: %s %v", reply, e)
	}
	control, bound := socksClient(t, address, 3, "127.0.0.1:0", auth)
	target, e := net.ResolveUDPAddr("udp4", bound)
	if e != nil {
		t.Fatal(e)
	}
	udp, e := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if e != nil {
		t.Fatal(e)
	}
	defer udp.Close()
	_ = udp.SetDeadline(time.Now().Add(4 * time.Second))
	destination, _ := socksAddress("10.97.0.1:8080")
	packet := append(append([]byte{0, 0, 0}, destination...), []byte("encrypted udp payload")...)
	_, _ = udp.WriteToUDP(packet, target)
	buffer := make([]byte, 4096)
	n, _, e := udp.ReadFromUDP(buffer)
	if e != nil || string(buffer[3+len(destination):n]) != "encrypted udp payload" {
		t.Fatalf("UDP response %d %v", n, e)
	}
	control.Close()
	time.Sleep(30 * time.Millisecond)
	_ = udp.SetDeadline(time.Now().Add(80 * time.Millisecond))
	_, _ = udp.WriteToUDP(packet, target)
	if _, _, e = udp.ReadFromUDP(buffer); e == nil {
		t.Fatal("closed association remained active")
	}
}

func TestRouterRejectsUnsupportedSOCKSAuthentication(t *testing.T) {
	address, _ := encryptedRouterFixture(t)
	c, e := net.Dial("tcp4", address)
	if e != nil {
		t.Fatal(e)
	}
	defer c.Close()
	_ = c.SetDeadline(time.Now().Add(time.Second))
	_, _ = c.Write([]byte{5, 1, 2})
	var answer [2]byte
	_, e = io.ReadFull(c, answer[:])
	if e != nil || answer != [2]byte{5, 255} {
		t.Fatalf("auth: %v %v", answer, e)
	}
}

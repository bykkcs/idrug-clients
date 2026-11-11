package main

import (
	"bytes"
	"context"
	"crypto/ecdh"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"io"
	"net"
	"net/netip"
	"strconv"
	"sync"
	"testing"
	"time"

	v3 "github.com/metacubex/amneziawg-go/device"
	v2 "github.com/metacubex/amneziawg-go/device_v1"
	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/component/dialer"
	C "github.com/metacubex/mihomo/constant"
	tailscaleTun "github.com/metacubex/tailscale-wireguard-go/tun"
	"github.com/metacubex/tailscale-wireguard-go/tun/netstack"
	"github.com/metacubex/wireguard-go/conn"
	"github.com/metacubex/wireguard-go/device"
	tun "github.com/metacubex/wireguard-go/tun"
)

type translatedTun struct {
	tailscaleTun.Device
	events chan tun.Event
}

func (t *translatedTun) Events() <-chan tun.Event { return t.events }

type localEndpoint struct{ address netip.AddrPort }

func (*localEndpoint) ClearSrc()             {}
func (*localEndpoint) SrcToString() string   { return "" }
func (e *localEndpoint) DstToString() string { return e.address.String() }
func (e *localEndpoint) DstToBytes() []byte  { b, _ := e.address.MarshalBinary(); return b }
func (e *localEndpoint) DstIP() netip.Addr   { return e.address.Addr() }
func (*localEndpoint) SrcIP() netip.Addr     { return netip.Addr{} }

type loopbackBind struct{ socket *net.UDPConn }

func (b *loopbackBind) Open(port uint16) ([]conn.ReceiveFunc, uint16, error) {
	socket, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: int(port)})
	if err != nil {
		return nil, 0, err
	}
	b.socket = socket
	receive := func(bufs [][]byte, sizes []int, eps []conn.Endpoint) (int, error) {
		n, a, e := socket.ReadFromUDPAddrPort(bufs[0])
		if e != nil {
			return 0, e
		}
		sizes[0] = n
		eps[0] = &localEndpoint{a}
		return 1, nil
	}
	return []conn.ReceiveFunc{receive}, uint16(socket.LocalAddr().(*net.UDPAddr).Port), nil
}
func (b *loopbackBind) Close() error {
	if b.socket != nil {
		return b.socket.Close()
	}
	return nil
}
func (*loopbackBind) SetMark(uint32) error { return nil }
func (b *loopbackBind) Send(bufs [][]byte, e conn.Endpoint) error {
	for _, buf := range bufs {
		if _, err := b.socket.WriteToUDPAddrPort(buf, e.(*localEndpoint).address); err != nil {
			return err
		}
	}
	return nil
}
func (*loopbackBind) ParseEndpoint(s string) (conn.Endpoint, error) {
	a, e := netip.ParseAddrPort(s)
	return &localEndpoint{a}, e
}
func (*loopbackBind) BatchSize() int { return 1 }

type testWgDevice interface {
	IpcSet(string) error
	IpcGet() (string, error)
	Up() error
	Close()
}

func TestAmneziaPacketInteroperability(t *testing.T) {
	dialer.ResumeAndroidNetwork()
	defer dialer.SuspendAndroidNetwork()
	networkPaused.Store(false)
	for _, version := range []int{0, 2, 3} {
		t.Run(strconv.Itoa(version), func(t *testing.T) {
			controller.Store(&controllerHolder{testController{}})
			defer controller.Store(nil)
			serverKey, e := ecdh.X25519().GenerateKey(rand.Reader)
			if e != nil {
				t.Fatal(e)
			}
			clientKey, e := ecdh.X25519().GenerateKey(rand.Reader)
			if e != nil {
				t.Fatal(e)
			}
			netTun, stack, e := netstack.CreateNetTUN([]netip.Addr{netip.MustParseAddr("10.77.0.1")}, nil, 1280)
			if e != nil {
				t.Fatal(e)
			}
			wrapped := &translatedTun{Device: netTun, events: make(chan tun.Event, 16)}
			go func() {
				for event := range netTun.Events() {
					wrapped.events <- tun.Event(event)
				}
				close(wrapped.events)
			}()
			bind := &loopbackBind{}
			logger := &device.Logger{Verbosef: func(string, ...interface{}) {}, Errorf: func(f string, a ...interface{}) { t.Logf(f, a...) }}
			var server testWgDevice
			switch version {
			case 0:
				server = device.NewDevice(wrapped, bind, logger, 2)
			case 2:
				server = v2.NewDevice(wrapped, bind, logger, 2)
			case 3:
				server = v3.NewDevice(wrapped, bind, logger, 2)
			}
			defer server.Close()
			settings := "private_key=" + hex.EncodeToString(serverKey.Bytes()) + "\nlisten_port=0\n"
			awg := map[string]any{"version": version, "jc": 3, "jmin": 10, "jmax": 50, "s1": 76, "s2": 47, "h1": "101", "h2": "102", "h3": "103", "h4": "104"}
			if version != 0 {
				settings += "jc=3\njmin=10\njmax=50\ns1=76\ns2=47\nh1=101\nh2=102\nh3=103\nh4=104\n"
			}
			if version == 3 {
				settings += "s3=76\ns4=47\n"
				awg["s3"] = 76
				awg["s4"] = 47
				headerKey := make([]byte, 32)
				if _, e := rand.Read(headerKey); e != nil {
					t.Fatal(e)
				}
				settings += "header_protection_key=" + hex.EncodeToString(headerKey) + "\nrandom_trailers=1\ndisable_cookies=1\n"
				awg["header-protection-key"] = base64.StdEncoding.EncodeToString(headerKey)
				awg["random-trailers"] = true
				awg["disable-cookies"] = true
			}
			settings += "public_key=" + hex.EncodeToString(clientKey.PublicKey().Bytes()) + "\nallowed_ip=10.77.0.2/32\n"
			if e := server.IpcSet(settings); e != nil {
				t.Fatal(e)
			}
			if e := server.Up(); e != nil {
				t.Fatal(e)
			}
			tcp, e := stack.ListenTCP(&net.TCPAddr{IP: net.ParseIP("10.77.0.1"), Port: 9090})
			if e != nil {
				t.Fatal(e)
			}
			var echoConnections sync.Map
			var echoHandlers sync.WaitGroup
			acceptDone := make(chan struct{})
			defer func() {
				_ = tcp.Close()
				<-acceptDone
				echoConnections.Range(func(key, _ any) bool { _ = key.(net.Conn).Close(); return true })
				echoHandlers.Wait()
			}()
			go func() {
				defer close(acceptDone)
				for {
					c, e := tcp.Accept()
					if e != nil {
						return
					}
					echoConnections.Store(c, struct{}{})
					echoHandlers.Add(1)
					go func() {
						defer echoHandlers.Done()
						defer echoConnections.Delete(c)
						defer c.Close()
						_, _ = io.Copy(c, c)
					}()
				}
			}()
			udp, e := stack.ListenUDP(&net.UDPAddr{IP: net.ParseIP("10.77.0.1"), Port: 9091})
			if e != nil {
				t.Fatal(e)
			}
			udpDone := make(chan struct{})
			defer func() { _ = udp.Close(); <-udpDone }()
			go func() {
				defer close(udpDone)
				buf := make([]byte, 4096)
				for {
					n, a, e := udp.ReadFrom(buf)
					if e != nil {
						return
					}
					_, _ = udp.WriteTo(buf[:n], a)
				}
			}()
			port := bind.socket.LocalAddr().(*net.UDPAddr).Port
			mapping := map[string]any{"name": "test-wg", "type": "wireguard", "ip": "10.77.0.2", "private-key": base64.StdEncoding.EncodeToString(clientKey.Bytes()), "udp": true, "mtu": 1280, "persistent-keepalive": 0,
				"peers": []any{map[string]any{"server": "127.0.0.1", "port": port, "public-key": base64.StdEncoding.EncodeToString(serverKey.PublicKey().Bytes()), "allowed-ips": []string{"0.0.0.0/0"}}}}
			if version != 0 {
				mapping["amnezia-wg-option"] = awg
			}
			proxy, e := adapter.ParseProxy(mapping)
			if e != nil {
				t.Fatal(e)
			}
			defer proxy.Close()
			ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
			defer cancel()
			metadata := &C.Metadata{NetWork: C.TCP, DstIP: netip.MustParseAddr("10.77.0.1"), DstPort: 9090}
			stream, e := proxy.DialContext(ctx, metadata)
			if e != nil {
				t.Fatal(e)
			}
			defer stream.Close()
			_ = stream.SetDeadline(time.Now().Add(8 * time.Second))
			data := bytes.Repeat([]byte("awg-contract-"), 256)
			if _, e := stream.Write(data); e != nil {
				t.Fatal(e)
			}
			result := make([]byte, len(data))
			if _, e := io.ReadFull(stream, result); e != nil {
				t.Fatal(e)
			}
			if !bytes.Equal(result, data) {
				t.Fatal("TCP payload changed")
			}
			packet, e := proxy.ListenPacketContext(ctx, &C.Metadata{NetWork: C.UDP, DstIP: netip.MustParseAddr("10.77.0.1"), DstPort: 9091})
			if e != nil {
				t.Fatal(e)
			}
			defer packet.Close()
			_ = packet.SetReadDeadline(time.Now().Add(8 * time.Second))
			target := &net.UDPAddr{IP: net.ParseIP("10.77.0.1"), Port: 9091}
			if _, e := packet.WriteTo([]byte("awg-udp"), target); e != nil {
				t.Fatal(e)
			}
			buf := make([]byte, 128)
			n, _, e := packet.ReadFrom(buf)
			if e != nil {
				t.Fatal(e)
			}
			if string(buf[:n]) != "awg-udp" {
				t.Fatal(fmt.Sprintf("UDP payload changed: %d bytes", n))
			}
			// Keep the same parsed adapter/device and retire only its physical
			// socket, as lightweight Android handover does. ClientBind must open
			// a new transport rather than retain a permanently dead UDP socket.
			dialer.SuspendAndroidNetwork()
			dialer.ResumeAndroidNetwork()
			recoveryCtx, recoveryCancel := context.WithTimeout(context.Background(), 3*time.Second)
			defer recoveryCancel()
			recovered, e := proxy.DialContext(recoveryCtx, metadata)
			if e != nil {
				t.Fatalf("retained adapter did not recover after socket retirement: %v", e)
			}
			defer recovered.Close()
			_ = recovered.SetDeadline(time.Now().Add(3 * time.Second))
			if _, e := recovered.Write([]byte("after-handover")); e != nil {
				t.Fatal(e)
			}
			recoveredPayload := make([]byte, len("after-handover"))
			if _, e := io.ReadFull(recovered, recoveredPayload); e != nil {
				t.Fatalf("retained adapter failed to carry data after handover: %v", e)
			}
			if string(recoveredPayload) != "after-handover" {
				t.Fatal("payload changed after handover")
			}
		})
	}
}

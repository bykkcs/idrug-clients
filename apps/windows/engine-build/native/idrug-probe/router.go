package main

import (
	"context"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/amnezia-vpn/amneziawg-go/v3/conn"
	"github.com/amnezia-vpn/amneziawg-go/v3/device"
	"github.com/amnezia-vpn/amneziawg-go/v3/tun/netstack"
)

// The same upstream AWG engine as the isolated probe, without a second OS TUN.
// SYSTEM supplies a validated, protected file; only loopback SOCKS is exposed.
type routerConfig struct {
	AWG      string `json:"awg"`
	Port     int    `json:"port"`
	Username string `json:"username"`
	Password string `json:"password"`
}
type tunnelDialer interface {
	DialContext(context.Context, string, string) (net.Conn, error)
}

func serveFile(file string) error {
	f, err := os.Open(file)
	if err != nil {
		return errors.New("cannot open protected transport config")
	}
	defer f.Close()
	var config routerConfig
	decoder := json.NewDecoder(io.LimitReader(f, 65536+1024))
	decoder.DisallowUnknownFields()
	if decoder.Decode(&config) != nil || config.Port < 1024 || config.Port > 65535 || len(config.Username) < 16 || len(config.Username) > 128 || len(config.Password) < 32 || len(config.Password) > 128 {
		return errors.New("invalid transport config")
	}
	if decoder.Decode(new(any)) != io.EOF {
		return errors.New("invalid trailing transport config")
	}
	input, mtu, err := routerInput(config.AWG)
	if err != nil {
		return err
	}
	addresses, err := parseAddresses(input.Addresses)
	if err != nil || len(addresses) == 0 {
		return errors.New("invalid transport addresses")
	}
	dns, err := parseAddresses(input.DNS)
	if err != nil || len(dns) == 0 {
		return errors.New("invalid transport DNS")
	}
	uapi, err := resolveEndpoint(input.Config)
	if err != nil {
		return errors.New("transport endpoint DNS failed")
	}
	tun, stack, err := netstack.CreateNetTUN(addresses, dns, mtu)
	if err != nil {
		return errors.New("cannot create AWG stack")
	}
	dev := device.NewDevice(tun, conn.NewDefaultBind(), device.NewLogger(device.LogLevelSilent, ""))
	defer dev.Close()
	if dev.IpcSet(uapi) != nil || dev.Up() != nil {
		return errors.New("cannot configure AWG transport")
	}
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()
	listener, err := net.Listen("tcp4", net.JoinHostPort("127.0.0.1", strconv.Itoa(config.Port)))
	if err != nil {
		return errors.New("cannot open transport listener")
	}
	fmt.Println("AWG loopback transport ready")
	return serveSOCKS(ctx, listener, stack, config)
}

func routerInput(raw string) (request, int, error) {
	values := map[string]string{}
	for _, line := range strings.Split(raw, "\n") {
		if key, value, ok := strings.Cut(line, "="); ok {
			values[strings.TrimSpace(key)] = strings.TrimSpace(value)
		}
	}
	keyHex := func(name string) (string, error) {
		b, e := base64.StdEncoding.DecodeString(values[name])
		if e != nil || len(b) != 32 {
			return "", errors.New("invalid transport key")
		}
		return hex.EncodeToString(b), nil
	}
	private, err := keyHex("PrivateKey")
	if err != nil {
		return request{}, 0, err
	}
	public, err := keyHex("PublicKey")
	if err != nil {
		return request{}, 0, err
	}
	lines := []string{"private_key=" + private, "listen_port=0"}
	scalars := map[string]string{"Jc": "jc", "Jmin": "jmin", "Jmax": "jmax", "S1": "s1", "S2": "s2", "S3": "s3", "S4": "s4", "H1": "h1", "H2": "h2", "H3": "h3", "H4": "h4", "I1": "i1", "I2": "i2", "I3": "i3", "I4": "i4", "I5": "i5", "ContentPaddingAddition": "content_padding_addition", "RekeyAfterTime": "rekey_after_time", "RekeyTimeout": "rekey_timeout", "RejectAfterTime": "reject_after_time", "KeepaliveTimeout": "keepalive_timeout", "MaxHandshakeAttempts": "max_handshake_attempts"}
	for name, field := range scalars {
		if v := values[name]; v != "" {
			lines = append(lines, field+"="+v)
		}
	}
	for _, name := range []string{"HeaderProtectionKey", "PresharedKey"} {
		if values[name] != "" {
			value, e := keyHex(name)
			if e != nil {
				return request{}, 0, e
			}
			field := "header_protection_key"
			if name == "PresharedKey" {
				continue
			}
			lines = append(lines, field+"="+value)
		}
	}
	for name, field := range map[string]string{"RandomTrailers": "random_trailers", "DisableCookies": "disable_cookies"} {
		if v := values[name]; v != "" {
			n := "0"
			if v == "1" || strings.EqualFold(v, "true") || strings.EqualFold(v, "on") {
				n = "1"
			}
			lines = append(lines, field+"="+n)
		}
	}
	lines = append(lines, "public_key="+public)
	if values["PresharedKey"] != "" {
		value, e := keyHex("PresharedKey")
		if e != nil {
			return request{}, 0, e
		}
		lines = append(lines, "preshared_key="+value)
	}
	lines = append(lines, "endpoint="+values["Endpoint"])
	for _, value := range strings.Split(values["AllowedIPs"], ",") {
		lines = append(lines, "allowed_ip="+strings.TrimSpace(value))
	}
	if values["PersistentKeepalive"] != "" {
		lines = append(lines, "persistent_keepalive_interval="+values["PersistentKeepalive"])
	}
	input := request{Config: strings.Join(lines, "\n") + "\n"}
	for _, value := range strings.Split(values["Address"], ",") {
		input.Addresses = append(input.Addresses, strings.Split(strings.TrimSpace(value), "/")[0])
	}
	for _, value := range strings.Split(values["DNS"], ",") {
		if value = strings.TrimSpace(value); value != "" {
			input.DNS = append(input.DNS, value)
		}
	}
	mtu := 1280
	if values["MTU"] != "" {
		mtu, err = strconv.Atoi(values["MTU"])
		if err != nil || mtu < 1280 || mtu > 9000 {
			return request{}, 0, errors.New("invalid transport MTU")
		}
	}
	return input, mtu, nil
}

func serveSOCKS(ctx context.Context, listener net.Listener, dialer tunnelDialer, credentials ...routerConfig) error {
	ctx, cancel := context.WithCancel(ctx)
	defer listener.Close()
	var workers sync.WaitGroup
	// Bounded unauthenticated handshakes, with separate post-authentication
	// capacity for transport traffic and service health probes.
	limit := make(chan struct{}, 512)
	policy := socksPolicy{normal: make(chan struct{}, 128), health: make(chan struct{}, 8)}
	if len(credentials) > 0 {
		policy.auth = credentials[0]
		policy.requireAuth = true
	}
	stop := context.AfterFunc(ctx, func() { _ = listener.Close() })
	defer stop()
	defer func() { cancel(); workers.Wait() }()
	for {
		socket, err := listener.Accept()
		if err != nil {
			if ctx.Err() != nil {
				return nil
			}
			return err
		}
		select {
		case limit <- struct{}{}:
		default:
			_ = socket.Close()
			continue
		}
		workers.Add(1)
		go func() {
			defer workers.Done()
			defer func() { <-limit }()
			defer socket.Close()
			closeOnCancel := context.AfterFunc(ctx, func() { _ = socket.Close() })
			defer closeOnCancel()
			handleSOCKS(ctx, socket, dialer, policy)
		}()
	}
}

func readSOCKSAddress(reader io.Reader) (string, error) {
	var kind [1]byte
	if _, e := io.ReadFull(reader, kind[:]); e != nil {
		return "", e
	}
	var host string
	switch kind[0] {
	case 1:
		b := make([]byte, 4)
		if _, e := io.ReadFull(reader, b); e != nil {
			return "", e
		}
		host = net.IP(b).String()
	case 4:
		b := make([]byte, 16)
		if _, e := io.ReadFull(reader, b); e != nil {
			return "", e
		}
		host = net.IP(b).String()
	case 3:
		var length [1]byte
		if _, e := io.ReadFull(reader, length[:]); e != nil || length[0] == 0 {
			return "", errors.New("invalid SOCKS name")
		}
		b := make([]byte, int(length[0]))
		if _, e := io.ReadFull(reader, b); e != nil {
			return "", e
		}
		host = string(b)
		if strings.ContainsAny(host, "\x00\r\n /\\") {
			return "", errors.New("invalid SOCKS name")
		}
	default:
		return "", errors.New("invalid SOCKS address")
	}
	var port [2]byte
	if _, e := io.ReadFull(reader, port[:]); e != nil {
		return "", e
	}
	return net.JoinHostPort(host, strconv.Itoa(int(port[0])<<8|int(port[1]))), nil
}

func socksAddress(address string) ([]byte, error) {
	host, p, e := net.SplitHostPort(address)
	if e != nil {
		return nil, e
	}
	port, e := strconv.Atoi(p)
	if e != nil || port < 0 || port > 65535 {
		return nil, errors.New("invalid SOCKS port")
	}
	var result []byte
	if ip := net.ParseIP(host); ip != nil {
		if v4 := ip.To4(); v4 != nil {
			result = append([]byte{1}, v4...)
		} else {
			result = append([]byte{4}, ip.To16()...)
		}
	} else {
		if len(host) == 0 || len(host) > 253 {
			return nil, errors.New("invalid SOCKS host")
		}
		result = append([]byte{3, byte(len(host))}, []byte(host)...)
	}
	return append(result, byte(port>>8), byte(port)), nil
}

func replySOCKS(socket net.Conn, code byte, address string) error {
	b, e := socksAddress(address)
	if e != nil {
		return e
	}
	_, e = socket.Write(append([]byte{5, code, 0}, b...))
	return e
}

type socksPolicy struct {
	auth        routerConfig
	requireAuth bool
	normal      chan struct{}
	health      chan struct{}
}

func handleSOCKS(parent context.Context, socket net.Conn, dialer tunnelDialer, policy socksPolicy) {
	_ = socket.SetDeadline(time.Now().Add(5 * time.Second))
	var hello [2]byte
	if _, e := io.ReadFull(socket, hello[:]); e != nil || hello[0] != 5 || hello[1] == 0 {
		return
	}
	methods := make([]byte, int(hello[1]))
	if _, e := io.ReadFull(socket, methods); e != nil {
		return
	}
	method := byte(0)
	auth := policy.auth
	if policy.requireAuth {
		method = 2
	}
	healthClient := false
	supported := false
	for _, m := range methods {
		if m == method {
			supported = true
		}
	}
	if !supported {
		_, _ = socket.Write([]byte{5, 255})
		return
	}
	if _, e := socket.Write([]byte{5, method}); e != nil {
		return
	}
	if method == 2 {
		var header [2]byte
		if _, e := io.ReadFull(socket, header[:]); e != nil || header[0] != 1 || header[1] == 0 {
			return
		}
		username := make([]byte, int(header[1]))
		if _, e := io.ReadFull(socket, username); e != nil {
			return
		}
		var size [1]byte
		if _, e := io.ReadFull(socket, size[:]); e != nil || size[0] == 0 {
			return
		}
		password := make([]byte, int(size[0]))
		if _, e := io.ReadFull(socket, password); e != nil {
			return
		}
		healthMatch := subtle.ConstantTimeCompare(username, []byte(auth.Username+"-health"))
		valid := (subtle.ConstantTimeCompare(username, []byte(auth.Username)) | healthMatch) & subtle.ConstantTimeCompare(password, []byte(auth.Password))
		if valid != 1 {
			_, _ = socket.Write([]byte{1, 1})
			return
		}
		healthClient = healthMatch == 1
		if _, e := socket.Write([]byte{1, 0}); e != nil {
			return
		}
	}
	quota := policy.normal
	if healthClient {
		quota = policy.health
	}
	select {
	case quota <- struct{}{}:
		defer func() { <-quota }()
	default:
		return
	}
	var head [3]byte
	if _, e := io.ReadFull(socket, head[:]); e != nil || head[0] != 5 || head[2] != 0 {
		return
	}
	destination, e := readSOCKSAddress(socket)
	if e != nil {
		return
	}
	if head[1] == 3 {
		if healthClient {
			_ = replySOCKS(socket, 7, "127.0.0.1:0")
			return
		}
		_ = socket.SetDeadline(time.Time{})
		serveUDP(parent, socket, destination, dialer)
		return
	}
	if head[1] != 1 {
		_ = replySOCKS(socket, 7, "127.0.0.1:0")
		return
	}
	ctx, cancel := context.WithTimeout(parent, 5*time.Second)
	remote, e := dialer.DialContext(ctx, "tcp", destination)
	cancel()
	if e != nil {
		_ = replySOCKS(socket, 5, "127.0.0.1:0")
		return
	}
	defer remote.Close()
	if replySOCKS(socket, 0, "127.0.0.1:0") != nil {
		return
	}
	_ = socket.SetDeadline(time.Time{})
	closeRemote := context.AfterFunc(parent, func() { _ = remote.Close() })
	defer closeRemote()
	done := make(chan struct{}, 1)
	go func() {
		_, _ = io.Copy(remote, socket)
		if half, ok := remote.(interface{ CloseWrite() error }); ok {
			_ = half.CloseWrite()
		}
		done <- struct{}{}
	}()
	_, _ = io.Copy(socket, remote)
	_ = socket.Close()
	_ = remote.Close()
	<-done
}

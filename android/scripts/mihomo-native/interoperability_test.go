package main

import (
	"bytes"
	"context"
	"crypto/ecdh"
	"crypto/rand"
	"crypto/rsa"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"io"
	"math/big"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/component/ca"
	"github.com/metacubex/mihomo/component/dialer"
	C "github.com/metacubex/mihomo/constant"
)

// This test is opt-in because it executes a caller-supplied, verified Xray binary.
// It never uses production accounts, credentials, servers or external listeners.
func TestXrayVlessInteroperability(t *testing.T) {
	binary := os.Getenv("IDRUG_TEST_XRAY")
	if binary == "" {
		t.Skip("set IDRUG_TEST_XRAY to the verified Xray 26.9.9 binary")
	}
	// This test dials adapters directly, outside Start(). Own its physical
	// lifetime explicitly; a preceding lifecycle test may have called Stop().
	dialer.ResumeAndroidNetwork()
	networkPaused.Store(false)
	PhysicalNetworkAvailable(true)
	defer func() {
		dialer.SuspendAndroidNetwork()
		networkPaused.Store(true)
		PhysicalNetworkAvailable(true)
	}()

	dir := t.TempDir()
	cert, key, certificate := fixtureCertificate(t, dir)
	if err := ca.AddCertificate(string(cert)); err != nil {
		t.Fatal(err)
	}
	defer ca.ResetCertificate()
	target, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer target.Close()
	go func() {
		for {
			c, err := target.Accept()
			if err != nil {
				return
			}
			go func() { defer c.Close(); _, _ = io.Copy(c, c) }()
		}
	}()
	udp, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer udp.Close()
	go func() {
		b := make([]byte, 65536)
		for {
			n, a, err := udp.ReadFromUDP(b)
			if err != nil {
				return
			}
			_, _ = udp.WriteToUDP(b[:n], a)
		}
	}()
	// A valid TLS 1.3 target makes the REALITY handshake independent of the internet.
	realityTarget, err := tls.Listen("tcp", "127.0.0.1:0", &tls.Config{Certificates: []tls.Certificate{certificate}, MinVersion: tls.VersionTLS13, NextProtos: []string{"h2", "http/1.1"}})
	if err != nil {
		t.Fatal(err)
	}
	defer realityTarget.Close()
	go func() {
		for {
			c, err := realityTarget.Accept()
			if err != nil {
				return
			}
			go func() { defer c.Close(); _, _ = io.Copy(io.Discard, c) }()
		}
	}()
	realityKey, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	cases := []struct {
		name, network, security, mode string
		query                         bool
	}{
		{"tcp", "tcp", "none", "", false}, {"tcp-tls", "tcp", "tls", "", false},
		{"reality-vision", "tcp", "reality", "", false},
		{"reality-vision-chrome", "tcp", "reality", "", false},
		{"reality-vision-safari", "tcp", "reality", "", false},
		{"ws", "ws", "none", "", false}, {"ws-tls", "ws", "tls", "", false},
		{"httpupgrade", "httpupgrade", "none", "", false}, {"httpupgrade-tls", "httpupgrade", "tls", "", false},
		{"grpc", "grpc", "none", "", false}, {"grpc-tls", "grpc", "tls", "", false},
		{"xhttp-packet-up", "xhttp", "none", "packet-up", false},
		{"xhttp-stream-up", "xhttp", "none", "stream-up", false},
		{"xhttp-stream-one", "xhttp", "none", "stream-one", false},
		{"xhttp-tls-packet-up", "xhttp", "tls", "packet-up", false},
		{"xhttp-tls-stream-up", "xhttp", "tls", "stream-up", false},
		{"xhttp-tls-stream-one", "xhttp", "tls", "stream-one", false},
		{"xhttp-tls-get-query", "xhttp", "tls", "packet-up", true},
		{"xhttp-reality-auto", "xhttp", "reality", "auto", false},
		{"trojan-tls", "tcp", "tls", "", false},
		{"ss-aes-128-gcm", "tcp", "none", "", false},
		{"socks5-auth", "tcp", "none", "", false},
	}
	const uuid = "11111111-1111-4111-8111-111111111111"
	generated, err := exec.Command(binary, "vlessenc").Output()
	if err != nil {
		t.Fatal(err)
	}
	decryptionValues := regexp.MustCompile(`"decryption":\s*"([^"]+)"`).FindAllSubmatch(generated, -1)
	encryptionValues := regexp.MustCompile(`"encryption":\s*"([^"]+)"`).FindAllSubmatch(generated, -1)
	if len(decryptionValues) == 0 || len(decryptionValues) != len(encryptionValues) {
		t.Fatal("unexpected VLESS encryption generator output")
	}
	for index := range encryptionValues {
		cases = append(cases, struct {
			name, network, security, mode string
			query                         bool
		}{fmt.Sprintf("encryption-%d", index), "tcp", "none", "", false})
	}
	for _, test := range cases {
		t.Run(test.name, func(t *testing.T) {
			listener, err := net.Listen("tcp", "127.0.0.1:0")
			if err != nil {
				t.Fatal(err)
			}
			port := listener.Addr().(*net.TCPAddr).Port
			listener.Close()
			client := map[string]any{"name": "test", "type": "vless", "server": "127.0.0.1", "port": port, "uuid": uuid, "udp": true, "packet-encoding": "xudp"}
			stream := map[string]any{"network": test.network, "security": test.security}
			account := map[string]any{"id": uuid}
			if test.security == "tls" {
				stream["tlsSettings"] = map[string]any{"alpn": []string{"h2", "http/1.1"}, "certificates": []any{map[string]any{"certificateFile": filepath.Join(dir, "cert.pem"), "keyFile": filepath.Join(dir, "key.pem")}}}
				client["tls"] = true
				client["servername"] = "test.example"
				client["client-fingerprint"] = "firefox148"
			}
			if test.security == "reality" {
				stream["realitySettings"] = map[string]any{"show": true, "dest": realityTarget.Addr().String(), "serverNames": []string{"test.example"}, "privateKey": base64.RawURLEncoding.EncodeToString(realityKey.Bytes()), "shortIds": []string{"deadbeef"}}
				client["tls"] = true
				client["servername"] = "test.example"
				client["client-fingerprint"] = "firefox148"
				if test.name == "reality-vision-chrome" {
					client["client-fingerprint"] = "chrome"
				}
				if test.name == "reality-vision-safari" {
					client["client-fingerprint"] = "safari26"
				}
				client["reality-opts"] = map[string]any{"public-key": base64.RawURLEncoding.EncodeToString(realityKey.PublicKey().Bytes()), "short-id": "deadbeef"}
				client["reality-opts"].(map[string]any)["support-x25519mlkem768"] = true
				if test.network == "tcp" {
					client["flow"] = "xtls-rprx-vision"
					account["flow"] = "xtls-rprx-vision"
				}
			}
			switch test.network {
			case "ws":
				stream["wsSettings"] = map[string]any{"path": "/idrug/ws"}
				client["network"] = "ws"
				client["ws-opts"] = map[string]any{"path": "/idrug/ws", "headers": map[string]string{"Host": "test.example"}}
			case "httpupgrade":
				stream["httpupgradeSettings"] = map[string]any{"path": "/idrug/upgrade"}
				client["network"] = "ws"
				client["ws-opts"] = map[string]any{"path": "/idrug/upgrade", "v2ray-http-upgrade": true, "headers": map[string]string{"Host": "test.example"}}
			case "grpc":
				stream["grpcSettings"] = map[string]any{"serviceName": "idrug"}
				client["network"] = "grpc"
				client["grpc-opts"] = map[string]any{"grpc-service-name": "idrug"}
			case "xhttp":
				extra := map[string]any{"xPaddingBytes": "100-1000"}
				opts := map[string]any{"path": "/idrug/xhttp", "host": "test.example", "mode": test.mode, "reuse-settings": map[string]any{}}
				if test.query {
					extra["sessionIDPlacement"] = "query"
					extra["seqPlacement"] = "query"
					extra["uplinkHTTPMethod"] = "GET"
					opts["session-placement"] = "query"
					opts["seq-placement"] = "query"
					opts["uplink-http-method"] = "GET"
				}
				stream["xhttpSettings"] = map[string]any{"path": "/idrug/xhttp", "host": "test.example", "mode": test.mode, "extra": extra}
				client["network"] = "xhttp"
				client["xhttp-opts"] = opts
			}
			protocol := "vless"
			settings := map[string]any{"clients": []any{account}, "decryption": "none"}
			if strings.HasPrefix(test.name, "encryption-") {
				index, _ := strconv.Atoi(strings.TrimPrefix(test.name, "encryption-"))
				client["encryption"] = string(encryptionValues[index][1])
				settings["decryption"] = string(decryptionValues[index][1])
			}
			switch test.name {
			case "trojan-tls":
				protocol = "trojan"
				settings = map[string]any{"clients": []any{map[string]any{"password": "test-password"}}}
				client["type"] = "trojan"
				client["password"] = "test-password"
				client["sni"] = "test.example"
			case "ss-aes-128-gcm":
				protocol = "shadowsocks"
				settings = map[string]any{"method": "aes-128-gcm", "password": "test-password", "network": "tcp,udp"}
				client["type"] = "ss"
				client["cipher"] = "aes-128-gcm"
				client["password"] = "test-password"
			case "socks5-auth":
				protocol = "socks"
				settings = map[string]any{"auth": "password", "accounts": []any{map[string]any{"user": "test", "pass": "secret"}}, "udp": true, "ip": "127.0.0.1"}
				client["type"] = "socks5"
				client["username"] = "test"
				client["password"] = "secret"
			}
			serverConfig := map[string]any{
				"log": map[string]any{"loglevel": "warning"},
				"inbounds": []any{map[string]any{"listen": "127.0.0.1", "port": port, "protocol": protocol,
					"settings": settings, "streamSettings": stream}},
				"outbounds": []any{map[string]any{"protocol": "freedom", "settings": map[string]any{
					"finalRules": []any{map[string]any{"action": "allow", "ip": []string{"127.0.0.0/8"}}}}}},
			}
			if test.name == "trojan-tls" {
				serverConfig["log"] = map[string]any{"loglevel": "debug"}
			}
			raw, _ := json.Marshal(serverConfig)
			path := filepath.Join(dir, test.name+".json")
			if err := os.WriteFile(path, raw, 0600); err != nil {
				t.Fatal(err)
			}
			var output bytes.Buffer
			process := exec.Command(binary, "run", "-config", path)
			process.Stdout = &output
			process.Stderr = &output
			if err := process.Start(); err != nil {
				t.Fatal(err)
			}
			defer func() {
				_ = process.Process.Kill()
				_ = process.Wait()
				if t.Failed() {
					t.Log(output.String())
				}
			}()
			deadline := time.Now().Add(5 * time.Second)
			for {
				c, e := net.DialTimeout("tcp", net.JoinHostPort("127.0.0.1", strconv.Itoa(port)), 50*time.Millisecond)
				if e == nil {
					c.Close()
					break
				}
				if time.Now().After(deadline) {
					t.Fatal("server did not start")
				}
				time.Sleep(25 * time.Millisecond)
			}
			controller.Store(&controllerHolder{testController{}})
			defer controller.Store(nil)
			proxy, err := adapter.ParseProxy(client)
			if err != nil {
				t.Fatal(err)
			}
			defer proxy.Close()
			ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
			defer cancel()
			metadata := &C.Metadata{NetWork: C.TCP, DstIP: netip.MustParseAddr("127.0.0.1"), DstPort: uint16(target.Addr().(*net.TCPAddr).Port)}
			connection, err := proxy.DialContext(ctx, metadata)
			if err != nil {
				t.Fatal(err)
			}
			defer connection.Close()
			_ = connection.SetDeadline(time.Now().Add(8 * time.Second))
			payload := bytes.Repeat([]byte("idrug-vless-contract-"), 2048)
			received := make([]byte, len(payload))
			sent := make(chan error, 1)
			go func() { _, e := connection.Write(payload); sent <- e }()
			if _, err := io.ReadFull(connection, received); err != nil {
				t.Fatal(err)
			}
			if err := <-sent; err != nil {
				t.Fatal(err)
			}
			if !bytes.Equal(payload, received) {
				t.Fatal("TCP payload changed")
			}
			u := &C.Metadata{NetWork: C.UDP, DstIP: netip.MustParseAddr("127.0.0.1"), DstPort: uint16(udp.LocalAddr().(*net.UDPAddr).Port)}
			packet, err := proxy.ListenPacketContext(ctx, u)
			if err != nil {
				t.Fatal(err)
			}
			defer packet.Close()
			_ = packet.SetReadDeadline(time.Now().Add(8 * time.Second))
			datagram := []byte("idrug-xudp-roundtrip")
			if _, err := packet.WriteTo(datagram, udp.LocalAddr()); err != nil {
				t.Fatal(err)
			}
			result := make([]byte, 65536)
			n, _, err := packet.ReadFrom(result)
			if err != nil {
				t.Fatal(err)
			}
			if !bytes.Equal(datagram, result[:n]) {
				t.Fatal("UDP payload changed")
			}
			_ = key // Kept only in the temporary fixture directory.
		})
	}
}

func fixtureCertificate(t *testing.T, dir string) ([]byte, []byte, tls.Certificate) {
	t.Helper()
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	template := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "test.example"}, DNSNames: []string{"test.example"}, NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour), KeyUsage: x509.KeyUsageDigitalSignature | x509.KeyUsageCertSign, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}, BasicConstraintsValid: true, IsCA: true}
	der, err := x509.CreateCertificate(rand.Reader, template, template, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	cert := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})
	pemKey := pem.EncodeToMemory(&pem.Block{Type: "RSA PRIVATE KEY", Bytes: x509.MarshalPKCS1PrivateKey(key)})
	if err := os.WriteFile(filepath.Join(dir, "cert.pem"), cert, 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "key.pem"), pemKey, 0600); err != nil {
		t.Fatal(err)
	}
	pair, err := tls.X509KeyPair(cert, pemKey)
	if err != nil {
		t.Fatal(err)
	}
	return cert, pemKey, pair
}

func TestAndroidCompilerFixtures(t *testing.T) {
	dir := os.Getenv("IDRUG_MIHOMO_FIXTURES")
	if dir == "" {
		t.Skip("set IDRUG_MIHOMO_FIXTURES to Kotlin contract output")
	}
	paths, err := filepath.Glob(filepath.Join(dir, "*.json"))
	if err != nil || len(paths) == 0 {
		t.Fatal("no compiler fixtures")
	}
	for _, path := range paths {
		t.Run(filepath.Base(path), func(t *testing.T) {
			raw, err := os.ReadFile(path)
			if err != nil {
				t.Fatal(err)
			}
			if err := Validate(string(raw)); err != nil {
				t.Fatal(err)
			}
		})
	}
}

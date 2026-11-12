package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/metacubex/mihomo/component/dialer"
	"github.com/metacubex/mihomo/config"
	"golang.org/x/net/proxy"
)

type testController struct{}

func (testController) ProtectFd(int) bool { return true }

func TestConfigurationContract(t *testing.T) {
	raw := `{"mode":"rule","allow-lan":false,"bind-address":"127.0.0.1","authentication":["test:secret"],"socks-port":0,"listeners":[{"name":"idrug-health","type":"mixed","listen":"127.0.0.1","port":29002,"udp":false,"users":[{"username":"test","password":"secret"}]}],"proxies":[{"name":"idrug-proxy","type":"vless","server":"127.0.0.1","port":9,"uuid":"11111111-1111-4111-8111-111111111111","network":"xhttp","xhttp-opts":{"mode":"packet-up","uplink-http-method":"GET","session-placement":"query","seq-placement":"query","no-grpc-header":true,"reuse-settings":{"max-concurrency":"4"}}},{"name":"idrug-dns","type":"dns"}],"rules":["IN-PORT,29002,idrug-proxy","DST-PORT,53,idrug-dns","AND,((NETWORK,UDP),(DST-PORT,443)),REJECT","MATCH,idrug-proxy"],"dns":{"enable":true,"ipv6":false,"enhanced-mode":"fake-ip","fake-ip-range":"198.18.0.1/16","default-nameserver":["1.1.1.1"],"nameserver":["https://1.1.1.1/dns-query#idrug-proxy"],"proxy-server-nameserver":["https://1.1.1.1/dns-query"]}}`
	parsed, err := config.Parse([]byte(raw))
	if err != nil {
		t.Fatal(err)
	}
	if len(parsed.Rules) != 4 {
		t.Fatal("routing rules lost")
	}
	if parsed.General.AllowLan {
		t.Fatal("LAN listener exposure")
	}
}

func TestLifecycleClosesListener(t *testing.T) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	port := listener.Addr().(*net.TCPAddr).Port
	listener.Close()
	raw, _ := json.Marshal(map[string]any{"mode": "rule", "log-level": "silent", "allow-lan": false,
		"bind-address": "127.0.0.1", "socks-port": port, "authentication": []string{"test:secret"},
		"rules": []string{"MATCH,REJECT"}})
	if err := Start(string(raw), t.TempDir(), testController{}); err != nil {
		t.Fatal(err)
	}
	conn, err := net.Dial("tcp", "127.0.0.1:"+strconv.Itoa(port))
	if err != nil {
		t.Fatal(err)
	}
	conn.Close()
	if err := Stop(); err != nil {
		t.Fatal(err)
	}
	conn, err = net.Dial("tcp", "127.0.0.1:"+strconv.Itoa(port))
	if err == nil {
		conn.Close()
		t.Fatal("stopped listener still accepts connections")
	}
}

func TestUnownedSocketFailsClosed(t *testing.T) {
	controller.Store(nil)
	raw, err := net.ListenUDP("udp", &net.UDPAddr{})
	if err != nil {
		t.Fatal(err)
	}
	defer raw.Close()
	fd, err := raw.SyscallConn()
	if err != nil {
		t.Fatal(err)
	}
	if dialer.DefaultSocketHook("udp", "1.1.1.1:53", fd) == nil {
		t.Fatal("unprotected outbound allowed")
	}
}

type rejectingController struct{}

func (rejectingController) ProtectFd(int) bool { return false }
func TestRejectedProtectionCannotDial(t *testing.T) {
	dialer.ResumeAndroidNetwork()
	defer dialer.SuspendAndroidNetwork()
	controller.Store(&controllerHolder{rejectingController{}})
	defer controller.Store(nil)
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	connection, err := dialer.DialContext(ctx, "tcp", "198.51.100.1:9")
	if connection != nil {
		connection.Close()
		t.Fatal("unprotected socket connected")
	}
	if err == nil || !strings.Contains(err.Error(), "outbound socket protection failed") {
		t.Fatalf("wrong failure: %v", err)
	}
}

func TestInvalidStartPreservesActiveListener(t *testing.T) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	port := listener.Addr().(*net.TCPAddr).Port
	listener.Close()
	raw, _ := json.Marshal(map[string]any{"mode": "rule", "log-level": "silent", "bind-address": "127.0.0.1", "socks-port": port, "rules": []string{"MATCH,REJECT"}})
	home := t.TempDir()
	if err := Start(string(raw), home, testController{}); err != nil {
		t.Fatal(err)
	}
	defer Stop()
	if Start("{", home, testController{}) == nil {
		t.Fatal("invalid configuration accepted")
	}
	connection, err := net.Dial("tcp", "127.0.0.1:"+strconv.Itoa(port))
	if err != nil {
		t.Fatal("healthy listener destroyed", err)
	}
	connection.Close()
}

func TestRepeatedStartStopIsIdempotent(t *testing.T) {
	home := t.TempDir()
	for i := 0; i < 20; i++ {
		if err := Start(`{"mode":"rule","log-level":"silent","rules":["MATCH,REJECT"]}`, home, testController{}); err != nil {
			t.Fatal(err)
		}
		if err := Stop(); err != nil {
			t.Fatal(err)
		}
		if err := Stop(); err != nil {
			t.Fatal("second stop failed", err)
		}
	}
}

func TestAuthenticatedHealthCannotPassThroughDirectFallback(t *testing.T) {
	echo, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer echo.Close()
	go func() {
		for {
			c, e := echo.Accept()
			if e != nil {
				return
			}
			go func() { defer c.Close(); _, _ = io.Copy(c, c) }()
		}
	}()
	reserve := func() int {
		l, e := net.Listen("tcp", "127.0.0.1:0")
		if e != nil {
			t.Fatal(e)
		}
		port := l.Addr().(*net.TCPAddr).Port
		l.Close()
		return port
	}
	mainPort, healthPort, deadPort := reserve(), reserve(), reserve()
	raw, _ := json.Marshal(map[string]any{"mode": "rule", "log-level": "silent", "allow-lan": false, "bind-address": "127.0.0.1", "authentication": []string{"test:secret"}, "socks-port": mainPort,
		"listeners": []any{map[string]any{"name": "health", "type": "mixed", "listen": "127.0.0.1", "port": healthPort, "users": []any{map[string]any{"username": "test", "password": "secret"}}}},
		"proxies":   []any{map[string]any{"name": "broken", "type": "vless", "server": "127.0.0.1", "port": deadPort, "uuid": "11111111-1111-4111-8111-111111111111"}},
		"rules":     []string{fmt.Sprintf("IN-PORT,%d,broken", healthPort), "MATCH,DIRECT"}})
	if err := Start(string(raw), t.TempDir(), testController{}); err != nil {
		t.Fatal(err)
	}
	defer Stop()
	local, e := proxy.SOCKS5("tcp", net.JoinHostPort("127.0.0.1", strconv.Itoa(mainPort)), &proxy.Auth{User: "test", Password: "secret"}, proxy.Direct)
	if e != nil {
		t.Fatal(e)
	}
	c, e := local.Dial("tcp", echo.Addr().String())
	if e != nil {
		t.Fatal(e)
	}
	defer c.Close()
	_ = c.SetDeadline(time.Now().Add(time.Second))
	data := []byte("direct-is-alive")
	if _, e := c.Write(data); e != nil {
		t.Fatal(e)
	}
	b := make([]byte, len(data))
	if _, e := io.ReadFull(c, b); e != nil {
		t.Fatal(e)
	}
	if !bytes.Equal(data, b) {
		t.Fatal("control DIRECT failed")
	}
	health, e := net.DialTimeout("tcp", net.JoinHostPort("127.0.0.1", strconv.Itoa(healthPort)), time.Second)
	if e != nil {
		t.Fatal(e)
	}
	defer health.Close()
	_ = health.SetDeadline(time.Now().Add(time.Second))
	credential := base64.StdEncoding.EncodeToString([]byte("test:secret"))
	_, e = io.WriteString(health, "CONNECT "+echo.Addr().String()+" HTTP/1.1\r\nHost: "+echo.Addr().String()+"\r\nProxy-Authorization: Basic "+credential+"\r\n\r\n")
	if e != nil {
		t.Fatal(e)
	}
	reader := bufio.NewReader(health)
	response, e := http.ReadResponse(reader, &http.Request{Method: http.MethodConnect})
	if e != nil {
		return
	} // Refusing CONNECT for an unreachable selected proxy is valid.
	if response.StatusCode != 200 {
		return
	}
	_, _ = health.Write(data)
	if _, e := io.ReadFull(reader, b); e == nil && bytes.Equal(data, b) {
		t.Fatal("health silently fell back to DIRECT")
	}
}

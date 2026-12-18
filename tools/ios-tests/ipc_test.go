package main

import (
	"encoding/json"
	"fmt"
	"io"
	"net"
	"strings"
	"testing"
	"time"
)

// Exercise the fallback independently of NetworkExtension and of the device VPN.
func TestMobileDiagnostics(t *testing.T) {
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	addr := l.Addr().String()
	ipcPort.Store(uint32(l.Addr().(*net.TCPAddr).Port))
	l.Close()
	token := "test-only-session"
	ipcToken.Store(&token)
	startIPCServers()
	defer stopIPCServers()
	request := func(path, key string, age int64) string {
		c, e := net.DialTimeout("tcp4", addr, time.Second)
		if e != nil {
			t.Fatal(e)
		}
		defer c.Close()
		c.SetDeadline(time.Now().Add(3 * time.Second))
		ts := fmt.Sprint(time.Now().Unix() - age)
		fmt.Fprintf(c, "GET %s HTTP/1.1\r\nX-Token: %s.%s\r\n\r\n", path, ts, ipcMAC(key, ts+" "+path))
		body, e := io.ReadAll(c)
		if e != nil {
			t.Fatal(e)
		}
		header, payload, _ := strings.Cut(string(body), "\r\n\r\n")
		if strings.Contains(header, "200 OK") {
			proof := ts + "." + ipcMAC(key, ts+" "+path)
			if !strings.Contains(header, "X-MAC: "+ipcMAC(key, "reply "+proof+" "+payload)) {
				t.Fatal("incorrect response signature")
			}
		}
		return string(body)
	}
	if !strings.Contains(request("/logs", "wrong", 0), "403") || !strings.Contains(request("/logs", token, 10), "403") {
		t.Fatal("invalid authentication accepted")
	}
	_, fast, _ := strings.Cut(request("/stats?traffic=1", token, 0), "\r\n\r\n")
	var traffic []uint64
	if json.Unmarshal([]byte(fast), &traffic) != nil || len(traffic) != 5 {
		t.Fatal("invalid lightweight traffic counters")
	}
	stats := request("/stats", token, 0)
	if !strings.Contains(stats, `"heap":`) || !strings.Contains(stats, `"dw":`) {
		t.Fatal("missing stats")
	}
	if !strings.Contains(request("/loglevel?verbose=1", token, 0), `"verbose":true`) {
		t.Fatal("cannot enable info")
	}
	defer setCoreVerbose(false)
	for i := 0; i <= diagRingCap; i++ {
		appendDiag(fmt.Sprintf("test-line-%03d", i))
	}
	logs := request("/logs", token, 0)
	if !strings.Contains(logs, "test-line-200") || strings.Contains(logs, "test-line-000") {
		t.Fatal("invalid ring")
	}
	if !strings.HasSuffix(request("/logs?clear=1", token, 0), "[]") {
		t.Fatal("logs not cleared")
	}
}

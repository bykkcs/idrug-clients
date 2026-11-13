package main

import (
	"encoding/json"
	"fmt"
	"io"
	"net"
	"os"
	"runtime"
	"strconv"
	"sync"
	"testing"
	"time"

	"golang.org/x/net/proxy"
	logrus "github.com/sirupsen/logrus"
)

// Opt-in, same-process endurance test. It measures retained heap/goroutines/FDs
// across repeated real SOCKS traffic and physical-path retirement, not Android
// battery drain. All endpoints are loopback; no production credentials/servers.
func TestNetworkRecoverySoak(t *testing.T) {
	value := os.Getenv("IDRUG_SOAK_DURATION")
	if value == "" { t.Skip("set IDRUG_SOAK_DURATION for native endurance test") }
	duration, err := time.ParseDuration(value)
	if err != nil || duration <= 0 { t.Fatal("invalid IDRUG_SOAK_DURATION") }
	level := "silent"
	if os.Getenv("IDRUG_SOAK_DEBUG") == "1" {
		level = "debug"
		previous := logrus.StandardLogger().Out
		logrus.SetOutput(os.Stderr)
		defer logrus.SetOutput(previous)
	}
	echo, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil { t.Fatal(err) }
	defer echo.Close()
	var workers sync.WaitGroup
	go func() {
		for {
			conn, err := echo.Accept()
			if err != nil { return }
			workers.Add(1)
			go func() { defer workers.Done(); defer conn.Close(); _, _ = io.Copy(conn, conn) }()
		}
	}()
	reservation, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil { t.Fatal(err) }
	port := reservation.Addr().(*net.TCPAddr).Port
	reservation.Close()
	raw, err := json.Marshal(map[string]any{
		"mode":"rule", "log-level":level, "bind-address":"127.0.0.1", "socks-port":port,
		"authentication":[]string{"soak:local-only"}, "rules":[]string{"MATCH,DIRECT"},
	})
	if err != nil { t.Fatal(err) }
	PhysicalNetworkAvailable(true)
	if err := Start(string(raw), t.TempDir(), testController{}); err != nil { t.Fatal(err) }
	defer Stop()
	dial, err := proxy.SOCKS5("tcp", net.JoinHostPort("127.0.0.1",strconv.Itoa(port)),
		&proxy.Auth{User:"soak",Password:"local-only"}, &net.Dialer{Timeout:time.Second, LocalAddr: &net.TCPAddr{IP: net.ParseIP("127.0.0.2")}})
	if err != nil { t.Fatal(err) }
	type sample struct { heap uint64; goroutines, fds int }
	measure := func() sample {
		runtime.GC()
		var memory runtime.MemStats
		runtime.ReadMemStats(&memory)
		fds, err := os.ReadDir("/proc/self/fd")
		if err != nil { t.Fatal(err) }
		return sample{memory.HeapAlloc,runtime.NumGoroutine(),len(fds)}
	}
	var baseline sample
	start := time.Now()
	for iteration := 0; time.Since(start) < duration || iteration < 100; iteration++ {
		connections := make([]net.Conn,0,16)
		for i:=0;i<16;i++ {
			conn, err := dial.Dial("tcp",echo.Addr().String())
			if err != nil { t.Fatalf("cycle %d dial: %v",iteration,err) }
			connections=append(connections,conn)
			conn.SetDeadline(time.Now().Add(3*time.Second))
			payload:=fmt.Sprintf("generation-%d-stream-%d",iteration,i)
			if _,err:=io.WriteString(conn,payload);err!=nil { t.Fatal(err) }
			answer:=make([]byte,len(payload))
			if _,err:=io.ReadFull(conn,answer);err!=nil || string(answer)!=payload { t.Fatalf("cycle=%d stream=%d local=%s traffic=%q error=%v",iteration,i,conn.LocalAddr(),answer,err) }
		}
		PhysicalNetworkAvailable(false)
		if err:=PauseNetwork();err!=nil { t.Fatal(err) }
		for _,conn:=range connections {
			conn.SetReadDeadline(time.Now().Add(time.Second))
			_,err:=conn.Read(make([]byte,1));conn.Close()
			if err==nil { t.Fatal("retired stream survived") }
			if e,ok:=err.(net.Error);ok && e.Timeout() { t.Fatal("retired stream blocked until timeout") }
		}
		PhysicalNetworkAvailable(true)
		if err:=ResumeNetwork();err!=nil { t.Fatal(err) }
		if iteration==50 { baseline=measure() }
		if iteration>=100 && iteration%100==0 {
			s:=measure()
			t.Logf("elapsed=%s cycles=%d heap=%d goroutines=%d fds=%d baseline=%+v",time.Since(start).Round(time.Second),iteration,s.heap,s.goroutines,s.fds,baseline)
			if s.heap>baseline.heap+32*1024*1024 || s.goroutines>baseline.goroutines+32 || s.fds>baseline.fds+32 {
				t.Fatalf("resources did not remain bounded: baseline=%+v current=%+v",baseline,s)
			}
		}
		// Exercise both bursts and idle gaps without consuming a CPU core merely
		// to increase a counter. Timers and pooled resources live between rounds.
		if iteration>=100 { time.Sleep(time.Second) }
	}
	if err:=Stop();err!=nil { t.Fatal(err) }
	echo.Close()
	workers.Wait()
	t.Logf("completed elapsed=%s final=%+v",time.Since(start).Round(time.Second),measure())
}

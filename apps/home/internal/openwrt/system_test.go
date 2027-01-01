package openwrt

import (
	"encoding/json"
	"os"
	"runtime"
	"sync"
	"testing"
	"testing/fstest"
	"time"
)

func TestSystem(t *testing.T) {
	root := fstest.MapFS{
		"proc/self/status":       {Data: []byte("Name: test\nVmRSS:\t 11302 kB\nRssAnon: 8092 kB\n")},
		"tmp/sysinfo/board_name": {Data: []byte("cudy,wr3000s-v1\n")},
		"tmp/sysinfo/model":      {Data: []byte("Cudy WR3000S v1\n")},
		"etc/openwrt_release":    {Data: []byte("DISTRIB_ID='OpenWrt'\nDISTRIB_RELEASE='25.12.6'\n")},
		"proc/meminfo":           {Data: []byte("MemTotal: 240040 kB\nMemFree: 30400 kB\nMemAvailable: 111120 kB\nOther: bad kB\n")},
	}
	want := System{Board: "cudy,wr3000s-v1", Model: "Cudy WR3000S v1", Release: "25.12.6", TotalKiB: 240040, AvailableKiB: 111120, AgentRSSKiB: 11302}
	if got := ReadSystem(root); got != want {
		t.Fatalf("system = %+v", got)
	}
	root["tmp/sysinfo/board_name"].Data = []byte("cudy,wr3000s-v1-ubootmod\n")
	if info := ReadSystem(root); info.Board != "cudy,wr3000s-v1-ubootmod" {
		t.Fatalf("alternate partition layout: %q", info.Board)
	}
	if got := ReadSystem(fstest.MapFS{}); got != (System{}) {
		t.Fatal(got)
	}
}

func TestInvalidMemoryField(t *testing.T) {
	for _, raw := range []string{"VmRSS: 4 MB", "VmRSS: 4", "VmRSS: bad kB", "VmRSS: -123 kB", "OtherVmRSS: 2 kB"} {
		if kibValue(raw, "VmRSS:") != 0 {
			t.Fatal(raw)
		}
	}
}

func TestLoadAndUptime(t *testing.T) {
	root := fstest.MapFS{
		"proc/uptime":  {Data: []byte("456.91 951.01\n")},
		"proc/loadavg": {Data: []byte("0.00 1.21 3.40 2/466 19758\n")},
	}
	raw, err := json.Marshal(ReadSystem(root))
	if err != nil || string(raw) != `{"load1":0,"load5":1.21,"load15":3.4,"uptimeSeconds":456}` {
		t.Fatalf("metrics: %s (%v)", raw, err)
	}
	root["proc/loadavg"].Data = []byte("NaN -1 +Inf 2/3 4")
	root["proc/uptime"].Data = []byte("1.2e100")
	if s := ReadSystem(root); s != (System{}) {
		t.Fatalf("invalid counters reported: %+v", s)
	}
}

func TestCPUSampling(t *testing.T) {
	root := fstest.MapFS{"proc/stat": {}}
	s := &SystemReader{root: root}
	now := time.Unix(100, 0)
	sample := func(delay time.Duration, fields string, want float64) {
		t.Helper()
		root["proc/stat"].Data = []byte("cpu " + fields + "\ncpu0 123\n")
		now = now.Add(delay)
		got := s.sample(now)
		if got == nil {
			if want >= 0 {
				t.Fatalf("missing CPU percentage, want %.1f", want)
			}
		} else if *got != want {
			t.Fatalf("CPU = %.1f, want %.1f", *got, want)
		}
	}
	sample(0, "20 10 5 45 10 2 3 5 0 0", -1)
	// 10 user + 5 kernel + 7 softirq + 3 steal. I/O wait belongs to idle.
	sample(5*time.Second, "30 10 10 115 15 2 10 8 7 0", 25)
	sample(time.Millisecond, "bad", 25)
	sample(time.Second, "30 10 10 215 15 2 10 8", 0)
	sample(31*time.Second, "130 10 10 215 15 2 10 8", 100)
	sample(time.Second, "130 10 10 215 15 2 10 8", -1)
	sample(time.Second, "1 1 1 1 1 1 1 1", -1)
	sample(time.Minute, "11 1 1 21 1 1 1 1", -1)
	sample(time.Second, "12 1 1 23 1 1 1 1", 33.3)
	sample(time.Second, "18446744073709551615 1 1 1 1 1 1 1", -1)
	sample(time.Second, "0 1 bad 4 5 6 7 8", -1)
	sample(time.Second, "1 1 1 1", -1)
	sample(time.Second, "40 10 10 230 15 2 10 8", -1)
}

func TestConcurrentSystemReaders(t *testing.T) {
	reader := NewSystemReader(fstest.MapFS{"proc/stat": {Data: []byte("cpu 5 0 0 95 0 0 0 0\n")}})
	reader.last = time.Now().Add(-5 * time.Second)
	reader.prior = cpuTicks{total: 50, idle: 50}
	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			got := reader.Read()
			if got.CPUPercent == nil || *got.CPUPercent != 10 {
				t.Errorf("wrong shared reading: %+v", got)
			}
		}()
	}
	wg.Wait()
}

func TestDiskSpaceWithoutOverlay(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("Linux filesystem metrics")
	}
	total, available := diskSpace(os.DirFS(t.TempDir()))
	if total == 0 || available == nil || *available > total {
		t.Fatalf("disk space: total %d available %v", total, available)
	}
}

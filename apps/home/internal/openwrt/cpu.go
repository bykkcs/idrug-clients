package openwrt

import (
	"bufio"
	"io/fs"
	"math"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"
)

// SystemReader samples aggregate CPU without sleeping in the HTTP handler or
// running a background task while the panel is closed. One reader per agent.
type SystemReader struct {
	root    fs.FS
	mu      sync.Mutex
	last    time.Time
	prior   cpuTicks
	percent *float64
	wifi    wifiReader
}

func NewSystemReader(root fs.FS) *SystemReader {
	s := &SystemReader{root: root}
	// A fixture or alternate root must never invoke the host's ubus.
	if root == os.DirFS("/") {
		s.wifi.query = queryIWInfo
	}
	s.sample(time.Now())
	return s
}

func (s *SystemReader) Read() System {
	info := ReadSystem(s.root)
	s.mu.Lock()
	now := time.Now()
	info.CPUPercent = s.sample(now)
	info.WiFi = s.wifi.sample(s.root, info.Board, now)
	s.mu.Unlock()
	return info
}

func (s *SystemReader) sample(now time.Time) *float64 {
	elapsed := now.Sub(s.last)
	// Concurrent clients should see the same value, not sub-tick samples.
	if elapsed < time.Second {
		return s.percent
	}
	prev := s.prior
	next, ok := readTicks(s.root)
	s.prior, s.last, s.percent = next, now, nil
	// Do not show an average over a day of inactivity or a counter reset.
	if !ok || elapsed >= time.Minute || prev.total == 0 || next.total <= prev.total || next.idle < prev.idle {
		return nil
	}
	total, idle := next.total-prev.total, next.idle-prev.idle
	if idle > total {
		return nil
	}
	value := math.Round(1000*float64(total-idle)/float64(total)) / 10
	s.percent = &value
	return s.percent
}

type cpuTicks struct {
	total, idle uint64
}

func readTicks(root fs.FS) (cpuTicks, bool) {
	file, err := root.Open("proc/stat")
	if err != nil {
		return cpuTicks{}, false
	}
	defer file.Close()
	// Only read the aggregate line. Later rows include per-CPU and IRQ data.
	raw, err := bufio.NewReaderSize(file, 256).ReadSlice('\n')
	if err != nil {
		return cpuTicks{}, false
	}
	fields := strings.Fields(string(raw))
	if len(fields) < 9 || fields[0] != "cpu" {
		return cpuTicks{}, false
	}
	var ticks cpuTicks
	// user, nice, system, idle, iowait, irq, softirq and steal. Guest time
	// already contributes to user and nice. Count I/O waits as idle.
	for i, raw := range fields[1:9] {
		v, err := strconv.ParseUint(raw, 10, 64)
		if err != nil || math.MaxUint64-ticks.total < v {
			return cpuTicks{}, false
		}
		ticks.total += v
		if i == 3 || i == 4 {
			ticks.idle += v
		}
	}
	return ticks, true
}

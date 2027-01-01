package openwrt

import (
	"io/fs"
	"math"
	"strconv"
	"strings"
)

// System aggregates local, read-only router metrics. It excludes serial
// numbers, radio credentials, host names, full UCI config and external IPs.
type System struct {
	PanelVersion     string      `json:"panelVersion,omitempty"`
	Board            string      `json:"board,omitempty"`
	Model            string      `json:"model,omitempty"`
	Release          string      `json:"release,omitempty"`
	TotalKiB         uint64      `json:"totalKiB,omitempty"`
	AvailableKiB     uint64      `json:"availableKiB,omitempty"`
	AgentRSSKiB      uint64      `json:"agentRSSKiB,omitempty"`
	CPUPercent       *float64    `json:"cpuPercent,omitempty"`
	Load1            *float64    `json:"load1,omitempty"`
	Load5            *float64    `json:"load5,omitempty"`
	Load15           *float64    `json:"load15,omitempty"`
	UptimeSeconds    *uint64     `json:"uptimeSeconds,omitempty"`
	DiskTotalKiB     uint64      `json:"diskTotalKiB,omitempty"`
	DiskAvailableKiB *uint64     `json:"diskAvailableKiB,omitempty"`
	WiFi             *WiFiStatus `json:"wifi,omitempty"`
}

func ReadSystem(root fs.FS) System {
	read := func(name string) string {
		b, err := fs.ReadFile(root, name)
		if err != nil {
			return ""
		}
		return strings.TrimSpace(string(b))
	}
	info := System{Board: read("tmp/sysinfo/board_name"), Model: read("tmp/sysinfo/model")}
	for _, line := range strings.Split(read("etc/openwrt_release"), "\n") {
		if release, ok := strings.CutPrefix(line, "DISTRIB_RELEASE="); ok {
			info.Release = strings.Trim(release, "'\"")
		}
	}
	memory := read("proc/meminfo")
	info.TotalKiB = kibValue(memory, "MemTotal:")
	info.AvailableKiB = kibValue(memory, "MemAvailable:")
	// VmRSS is an estimate, including shared pages. Never return proc contents.
	info.AgentRSSKiB = kibValue(read("proc/self/status"), "VmRSS:")
	if loads := strings.Fields(read("proc/loadavg")); len(loads) >= 3 {
		info.Load1 = metric(loads[0])
		info.Load5 = metric(loads[1])
		info.Load15 = metric(loads[2])
	}
	if fields := strings.Fields(read("proc/uptime")); len(fields) > 0 {
		if seconds := metric(fields[0]); seconds != nil && *seconds < math.MaxUint64 {
			uptime := uint64(*seconds)
			info.UptimeSeconds = &uptime
		}
	}
	info.DiskTotalKiB, info.DiskAvailableKiB = diskSpace(root)
	return info
}

func kibValue(data, key string) uint64 {
	for data != "" {
		line, rest, _ := strings.Cut(data, "\n")
		if value, ok := strings.CutPrefix(line, key); ok {
			fields := strings.Fields(value)
			if len(fields) == 2 && fields[1] == "kB" {
				if n, err := strconv.ParseUint(fields[0], 10, 64); err == nil {
					return n
				}
			}
			return 0
		}
		data = rest
	}
	return 0
}

// nil signals an unavailable measurement. Zero is a valid idle reading.
func metric(raw string) *float64 {
	v, err := strconv.ParseFloat(raw, 64)
	if err != nil || math.IsNaN(v) || math.IsInf(v, 0) || v < 0 {
		return nil
	}
	return &v
}

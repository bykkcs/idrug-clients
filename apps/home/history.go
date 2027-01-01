package main

import (
	"net/http"
	"time"

	"idrug.local/router/internal/openwrt"
)

// One ring per resolution. Buckets are aligned to the router clock. An empty
// bucket (ms == 0) means "unknown", a valid bucket may have zero bytes.
type trafficBin struct {
	RX    uint64 `json:"rx"`
	TX    uint64 `json:"tx"`
	MS    uint32 `json:"ms"`
	index uint32
}

type trafficSeries struct {
	previous openwrt.ClientTraffic
	recent   [20]trafficBin // 5 minutes, 15 seconds
	hour     [60]trafficBin // 1 hour, 1 minute
	day      [96]trafficBin // 24 hours, 15 minutes
}

type deviceSeries struct {
	ip string
	trafficSeries
}

type meterHistory struct {
	wan     trafficSeries
	clients map[string]*deviceSeries
}

func (s *trafficSeries) add(v openwrt.ClientTraffic) {
	old := s.previous
	if old.At != 0 && v.At > 0 && (v.At < old.At || old.Since != v.Since || v.RXBytes < old.RXBytes || v.TXBytes < old.TXBytes) {
		*s = trafficSeries{previous: v}
		return
	}
	s.previous = v
	elapsed := v.At - old.At
	if old.At <= 0 || elapsed <= 0 || elapsed > 30000 {
		return
	}
	rx, tx := v.RXBytes-old.RXBytes, v.TXBytes-old.TXBytes
	// Treat implausible jumps and wraps as discontinuities. The bounds also
	// keep proportional splits below uint64 overflow on hostile input.
	if rx > uint64(elapsed)*10_000_000 || tx > uint64(elapsed)*10_000_000 {
		return
	}
	addInterval(s.recent[:], 15_000, old.At, v.At, rx, tx)
	addInterval(s.hour[:], 60_000, old.At, v.At, rx, tx)
	addInterval(s.day[:], 900_000, old.At, v.At, rx, tx)
}

func addInterval(ring []trafficBin, step, start, end int64, rx, tx uint64) {
	for start < end {
		idx := start / step
		stop := min(end, (idx+1)*step)
		ms := stop - start
		partRX, partTX := rx*uint64(ms)/uint64(end-start), tx*uint64(ms)/uint64(end-start)
		b := &ring[idx%int64(len(ring))]
		if b.index != uint32(idx) {
			*b = trafficBin{index: uint32(idx)}
		}
		b.MS += uint32(ms)
		b.RX += partRX
		b.TX += partTX
		start, rx, tx = stop, rx-partRX, tx-partTX
	}
}

type trafficChart struct {
	Step    int64        `json:"step"` // seconds
	End     int64        `json:"end"`  // exclusive end of final bin, Unix milliseconds
	Partial bool         `json:"partial,omitempty"`
	Points  []trafficBin `json:"points"`
}

func (s *trafficSeries) chart(window, now int64) trafficChart {
	ring := s.recent[:]
	switch window {
	case 3600:
		ring = s.hour[:]
	case 86400:
		ring = s.day[:]
	}
	count := int64(len(ring))
	step := window / count
	width := step * 1000
	// End on the latest sample so an exact boundary includes the previous
	// completed interval. Never count future seconds as observed.
	end := now
	if at := s.previous.At; at > 0 && at <= now && now-at <= 30_000 {
		end = at
	}
	last := (end - 1) / width
	c := trafficChart{Step: step, End: (last + 1) * width, Points: make([]trafficBin, count)}
	for i := range c.Points {
		idx := last - count + 1 + int64(i)
		if idx < 0 {
			continue
		}
		b := ring[idx%count]
		if b.index == uint32(idx) {
			c.Points[i] = b
		}
	}
	return c
}

// Called by the existing lease ticker, never by HTTP readers. Does not
// increase nft invocations and never writes to the overlay.
func (m *clientMeter) recordHistory() {
	rx, tx, err := openwrt.WANCounters(m.netdev, m.iface)
	m.mu.Lock()
	defer m.mu.Unlock()
	h := &m.history
	if err == nil {
		h.wan.add(openwrt.ClientTraffic{RXBytes: rx, TXBytes: tx, At: time.Now().UnixMilli()})
	} else {
		h.wan.previous = openwrt.ClientTraffic{}
	}
	if !m.ready {
		for _, v := range h.clients {
			v.previous = openwrt.ClientTraffic{}
		}
		return
	}
	if h.clients == nil {
		h.clients = make(map[string]*deviceSeries)
	}
	for mac, v := range h.clients {
		if m.byIP[v.ip].mac != mac || m.byIP[v.ip].At == 0 {
			delete(h.clients, mac)
		}
	}
	for ip, lease := range m.byIP {
		if lease.At <= 0 {
			continue
		}
		s := h.clients[lease.mac]
		if s == nil || s.ip != ip {
			s = &deviceSeries{ip: ip}
			h.clients[lease.mac] = s
		}
		s.add(lease.ClientTraffic)
	}
}

// A fixed POST keeps device identifiers out of browser history and URLs.
func (a agent) traffic(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Window int64  `json:"window"`
		Device string `json:"device"`
	}
	if !readBody(w, r, &req) {
		return
	}
	if req.Window != 300 && req.Window != 3600 && req.Window != 86400 {
		reject(w, 400, "Неверный период")
		return
	}
	if req.Device != "" {
		if mac, err := houseMAC(req.Device); err != nil || mac != req.Device {
			reject(w, 400, "Неверное устройство")
			return
		}
	}
	m := a.meter
	if m == nil {
		reject(w, 501, "История недоступна на этом роутере")
		return
	}
	m.mu.Lock()
	source := &m.history.wan
	if req.Device != "" {
		d := m.history.clients[req.Device]
		if !m.ready || d == nil || m.byIP[d.ip].mac != req.Device || m.byIP[d.ip].Since != d.previous.Since || m.byIP[d.ip].At == 0 {
			m.mu.Unlock()
			reject(w, 404, "Пока нет показаний для устройства")
			return
		}
		source = &d.trafficSeries
	}
	result := source.chart(req.Window, time.Now().UnixMilli())
	result.Partial = req.Device != "" && m.partial
	m.mu.Unlock()
	reply(w, 200, result)
}

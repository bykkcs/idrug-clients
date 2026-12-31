package main

import (
	"idrug.local/router/internal/openwrt"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
	"unsafe"
)

func totals(c trafficChart) (rx, tx, ms uint64) {
	for _, v := range c.Points {
		rx += v.RX
		tx += v.TX
		ms += uint64(v.MS)
	}
	return
}
func TestHistorySplitsAndRolls(t *testing.T) {
	var h trafficSeries
	const start int64 = 1_800_000_000_000 // aligned to 15 min
	for i := int64(0); i <= 90000_000; i += 15000 {
		h.add(openwrt.ClientTraffic{RXBytes: uint64(3 * i), TXBytes: uint64(7 * i), Since: 123, At: start + i})
	}
	for _, period := range []int64{300, 3600, 86400} {
		c := h.chart(period, start+90000_000)
		rx, tx, d := totals(c)
		if d != uint64(period)*1000 || rx != 3*d || tx != 7*d || c.Step*int64(len(c.Points)) != period {
			t.Fatalf("period=%d: %d %d %d", period, rx, tx, d)
		}
		if c.End != start+90000_000 {
			t.Fatal(c.End)
		}
		if _, _, ms := totals(h.chart(period, start+2*86400_000+90000_000)); ms != 0 {
			t.Fatal("old data appeared in later window")
		}
	}
	var rolling trafficSeries
	rolling.add(openwrt.ClientTraffic{At: start - 4500})
	rolling.add(openwrt.ClientTraffic{At: start + 10500, RXBytes: 901, TXBytes: 550})
	for _, period := range []int64{300, 3600, 86400} {
		c := rolling.chart(period, start+10999)
		rx, tx, ms := totals(c)
		if rx != 901 || tx != 550 || ms != 15000 || c.Points[len(c.Points)-2].MS != 4500 {
			t.Fatal("counter loss at boundary")
		}
	}
	t.Logf("per active client %d bytes", unsafe.Sizeof(deviceSeries{}))
	if unsafe.Sizeof(deviceSeries{}) > 4608 {
		t.Fatal("unbounded history")
	}
}
func TestHistoryDropsResetAndGaps(t *testing.T) {
	base := openwrt.ClientTraffic{Since: 11, At: 1_800_000_000_000, RXBytes: 100, TXBytes: 200}
	var h trafficSeries
	h.add(base)
	h.add(base)
	now := base
	now.At += 15000
	h.add(now)
	rx, tx, ms := totals(h.chart(300, now.At))
	if rx != 0 || tx != 0 || ms != 15000 {
		t.Fatal("idle is a measured zero")
	}
	now.At += 50000
	now.RXBytes += 40000
	h.add(now)
	if rx, _, ms := totals(h.chart(300, now.At)); ms != 15000 || rx != 0 {
		t.Fatal("gap connected")
	}
	now.Since++
	now.At += 15000
	h.add(now)
	if _, _, ms := totals(h.chart(300, now.At)); ms != 0 {
		t.Fatal("lease changed")
	}
	now.At += 10000
	h.add(now)
	now.At += 15000
	now.RXBytes = 1
	h.add(now)
	if _, _, ms := totals(h.chart(300, now.At)); ms != 0 {
		t.Fatal("counter rolled")
	}
	now.At += 10000
	h.add(now)
	now.At -= 9000
	h.add(now)
	if _, _, ms := totals(h.chart(300, now.At)); ms != 0 {
		t.Fatal("clock changed")
	}
}

func TestReadHistoryScope(t *testing.T) {
	const mac = "02:12:34:56:78:AA"
	const ip = "192.168.1.15"
	sample := openwrt.ClientTraffic{At: time.Now().UnixMilli(), Since: 100, RXBytes: 2000, TXBytes: 1200}
	m := &clientMeter{ready: true, partial: true, byIP: map[string]meteredLease{ip: {mac: mac, ClientTraffic: sample}}}
	m.recordHistory()
	request := func(body string) int {
		w := httptest.NewRecorder()
		r := httptest.NewRequest("POST", "/api/v1/traffic", strings.NewReader(body))
		r.Header.Set("Content-Type", "application/json")
		agent{meter: m}.traffic(w, r)
		s := w.Body.String()
		if strings.Contains(s, mac) || strings.Contains(s, ip) {
			t.Fatal("identity or cumulative counters leaked")
		}
		if w.Code == 200 && (!strings.Contains(s, "points") || strings.Contains(body, "device") != strings.Contains(s, "partial")) {
			t.Fatal(s)
		}
		return w.Code
	}
	if request(`{"window":300}`) != 200 || request(`{"window":120}`) != 400 || request(`{"window":3600,"device":"foo"}`) != 400 {
		t.Fatal("period or device validation")
	}
	const q = `{"window":86400,"device":"` + mac + `"}`
	if request(q) != 200 {
		t.Fatal("missing history")
	}
	sample.Since++
	m.byIP[ip] = meteredLease{mac: mac, ClientTraffic: sample}
	if request(q) != 404 {
		t.Fatal("history crossed lease reset")
	}
	m.recordHistory()
	delete(m.byIP, ip)
	if request(q) != 404 {
		t.Fatal("disconnected device lookup")
	}
	m.recordHistory()
	if len(m.history.clients) != 0 {
		t.Fatal("expired clients retained")
	}
}

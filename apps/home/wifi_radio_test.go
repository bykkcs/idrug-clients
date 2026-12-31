package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"testing"
)

func radioFixture(t *testing.T) string {
	t.Helper()
	raw := "1\n1\n1\n1\n1\n536574\n53657435\npsk-mixed\nsae-mixed\n" + strings.Repeat("a", 64)
	for _, band := range []int{2, 5} {
		input := []int{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13}
		header := "auto|HT20|10|0|0|RU|1|HT20|10|HT20 HT40 HE20 HE40 |0 1 5 10 20 |1"
		if band == 5 {
			input = []int{36, 40, 44, 48, 52, 56, 60, 64, 100, 132, 149, 153, 157, 161, 165}
			header = "36|HE80|20|1|0|RU|36|HE80|20|HT20 HT40 VHT80 HE20 HE40 HE80 HE160 |0 1 5 10 20 |1"
		}
		var rows []radioFrequency
		for _, n := range input {
			restricted := n == 161
			freq := 5000 + n*5
			if band == 2 {
				freq = 2407 + n*5
			}
			rows = append(rows, radioFrequency{Band: band, Channel: n, MHz: freq, Restricted: &restricted})
		}
		data, err := json.Marshal(map[string]any{"results": rows})
		if err != nil {
			t.Fatal(err)
		}
		raw += "\n" + header + "\n" + string(data)
	}
	return raw
}
func TestRadioSafeCombinations(t *testing.T) {
	status, ok := readWifiStatus(radioFixture(t))
	if !ok || !status.Editable || status.Radio24 == nil || status.Radio5 == nil {
		t.Fatal("missing capabilities")
	}
	lo, hi := status.Radio24, status.Radio5
	if !slices.Equal(lo.Modes["13"], []string{"HT20", "HT40", "HE20", "HE40"}) || len(lo.Modes) != 14 ||
		lo.ActualChannel != 1 || hi.Channel != "36" || hi.Isolate || !hi.Hidden || !slices.Contains(hi.Modes["44"], "HE80") ||
		slices.Contains(hi.Modes["149"], "HE80") || !slices.Equal(hi.Modes["165"], []string{"HT20", "HE20"}) ||
		!slices.Equal(hi.Powers, []string{"auto", "1", "5", "10", "20"}) {
		t.Fatal("incorrect options")
	}
	for _, n := range []string{"52", "64", "100", "132", "160", "161"} {
		if len(hi.Modes[n]) > 0 {
			t.Fatal(n)
		}
	}
	for _, patch := range []map[string]string{
		{"channel24": "9\n1"}, {"channel24": "0"}, {"mode24": "HE80"}, {"channel5": "165"}, {"power5": "19"},
		{"channel5": "161"}, {"mode5": "HE160"}, {"power5": "0"}, {"security24": "WPA3"}, {"isolate24": "yes"},
		{"mode24": "VHT40"}, {"hidden5": "true"}, {"power5": ""}, {"security5": "none", "password5": "fixture-key"},
	} {
		if _, ok := radioPatch(patch, status); ok {
			t.Fatal("accepted invalid request")
		}
	}
	changes, ok := radioPatch(map[string]string{"channel5": "165", "mode5": "HE20", "power24": "auto", "security24": "WPA3", "password24": "fixture-strong", "isolate5": "1", "hidden24": "1"}, status)
	if !ok || !slices.Equal(changes, []string{"", "", "auto", "1", "", "sae", "165", "HE20", "", "", "1", ""}) {
		t.Fatal("staging order")
	}
}
func TestRadioAPIRechecksRevision(t *testing.T) {
	info := radioFixture(t)
	mux := http.NewServeMux()
	applications := 0
	a := agent{events: &routerEvents{}}
	a.wifiRoutes(mux, func(input string) string {
		if input == "info\n" {
			return info
		}
		applications++
		if !strings.HasSuffix(input, "\n\n\n\n\n\n\n44\n\n\n\n\n\n") {
			t.Error("wrong radio arguments")
		}
		return "OK"
	})
	send := func(revision, channel string, want int) {
		data, _ := json.Marshal(map[string]string{"ssid24": "Set", "ssid5": "Set5", "channel5": channel, "revision": strings.Repeat(revision, 64)})
		req := httptest.NewRequest("POST", "/api/v1/wifi/apply", strings.NewReader(string(data)))
		req.Header.Set("Content-Type", "application/json")
		rec := httptest.NewRecorder()
		mux.ServeHTTP(rec, req)
		if rec.Code != want {
			t.Fatalf("expected %d, received %d", want, rec.Code)
		}
	}
	send("b", "44", 409)
	send("a", "165", 400)
	send("a", "44", 200)
	if applications != 1 {
		t.Fatal("bad write count")
	}
}

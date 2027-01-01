package main

import (
	"encoding/json"
	"slices"
	"strconv"
	"strings"
)

// Only expose the controls that match this radio and its regulatory domain.
// Private UCI, hostapd and iwinfo data never goes into the public structure.
type wifiRadio struct {
	Channel       string              `json:"channel"`
	Mode          string              `json:"mode"`
	Power         string              `json:"power"`
	Hidden        bool                `json:"hidden"`
	Isolate       bool                `json:"isolate"`
	Country       string              `json:"country"`
	ActualChannel int                 `json:"actualChannel"`
	ActualMode    string              `json:"actualMode"`
	ActualPower   int                 `json:"actualPower"`
	Modes         map[string][]string `json:"modes"`
	Powers        []string            `json:"powers"`
	Securities    []string            `json:"securities,omitempty"`
}

type radioFrequency struct {
	Band       int      `json:"band"`
	Channel    int      `json:"channel"`
	MHz        int      `json:"mhz"`
	Restricted *bool    `json:"restricted"`
	Flags      []string `json:"flags"`
}

func (f radioFrequency) allowed(band int) bool {
	if f.Band != band || f.Restricted == nil || *f.Restricted {
		return false
	}
	for _, flag := range f.Flags {
		switch flag {
		case "no_ir", "radar", "dfs", "disabled", "no_20mhz", "no_20mhz_ap":
			return false
		}
	}
	n := f.Channel
	if band == 2 {
		return n >= 1 && n <= 13 && f.MHz == 2407+n*5
	}
	// Avoid channels requiring radar checks and prolonged startup during the rollback window.
	return band == 5 && f.MHz == 5000+5*n && ((n >= 36 && n <= 48 && n%4 == 0) || (n >= 149 && n <= 165 && (n-149)%4 == 0))
}

func completeChannel(available map[int]radioFrequency, band, n, width int) bool {
	ch, ok := available[n]
	if !ok {
		return false
	}
	if width == 20 {
		return true
	}
	if band == 2 {
		_, upper := available[n+4]
		_, lower := available[n-4]
		return width == 40 && (upper && !slices.Contains(ch.Flags, "no_ht40+") || lower && !slices.Contains(ch.Flags, "no_ht40-"))
	}
	if width != 40 && width != 80 {
		return false
	}
	first := 36
	if n >= 149 {
		first = 149
	}
	first += (n - first) / (width / 5) * (width / 5)
	for i := 0; i < width/20; i++ {
		entry, ok := available[first+i*4]
		if !ok || (width == 80 && slices.Contains(entry.Flags, "no_80mhz")) {
			return false
		}
		flag := "no_ht40+"
		if i%2 != 0 {
			flag = "no_ht40-"
		}
		if slices.Contains(entry.Flags, flag) {
			return false
		}
	}
	return true
}

var radioModes = []string{"HT20", "HT40", "VHT20", "VHT40", "VHT80", "HE20", "HE40", "HE80"}
var securityName = map[string]string{"WPA2": "psk2", "WPA2/WPA3": "sae-mixed", "WPA3": "sae"}

// An unsupported, disabled or unusually configured radio remains readable.
// A missing capability must never turn into a permissive default.
func parseRadio(line, raw string, band int, canPassword bool) *wifiRadio {
	parts := strings.Split(line, "|")
	if len(parts) != 12 || len(line) > 1024 || len(raw) > 32<<10 {
		return nil
	}
	var list struct {
		Results []radioFrequency `json:"results"`
	}
	if json.Unmarshal([]byte(raw), &list) != nil || len(list.Results) > 256 {
		return nil
	}
	number := func(v string) int {
		n, e := strconv.Atoi(v)
		if e != nil || v != strconv.Itoa(n) {
			return -1
		}
		return n
	}
	flag := func(v string) bool { return v == "1" || v == "0" }
	if !flag(parts[3]) || !flag(parts[4]) || !flag(parts[11]) || len(parts[5]) != 2 ||
		strings.Trim(parts[5], "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789") != "" {
		return nil
	}
	radio := &wifiRadio{
		Channel: parts[0], Mode: parts[1], Power: parts[2],
		Hidden: parts[3] == "1", Isolate: parts[4] == "1", Country: parts[5],
		ActualChannel: number(parts[6]), ActualMode: parts[7], ActualPower: number(parts[8]),
		Modes: make(map[string][]string), Powers: []string{"auto"},
	}
	if radio.ActualChannel < 1 || radio.ActualChannel > 196 || !slices.Contains(radioModes, radio.ActualMode) ||
		radio.ActualPower < 0 || radio.ActualPower > 40 {
		return nil
	}
	available := make(map[int]radioFrequency)
	for _, f := range list.Results {
		if f.allowed(band) {
			available[f.Channel] = f
		}
	}
	advertised := strings.Fields(parts[9])
	for _, mode := range radioModes {
		if !slices.Contains(advertised, mode) || (band == 2 && strings.HasPrefix(mode, "VHT")) {
			continue
		}
		width := number(mode[len(mode)-2:])
		some := false
		for n := range available {
			if completeChannel(available, band, n, width) {
				key := strconv.Itoa(n)
				radio.Modes[key] = append(radio.Modes[key], mode)
				some = true
			}
		}
		if some {
			radio.Modes["auto"] = append(radio.Modes["auto"], mode)
		}
	}
	if !slices.Contains(radioModes, radio.Mode) || len(radio.Modes) == 0 {
		return nil
	}
	if radio.Channel != "auto" && (number(radio.Channel) <= 0 || number(radio.Channel) > 196) {
		return nil
	}
	for _, str := range strings.Fields(parts[10]) {
		if n := number(str); n > 0 && n <= 30 && !slices.Contains(radio.Powers, str) {
			radio.Powers = append(radio.Powers, str)
		}
	}
	if radio.Power != "auto" && (number(radio.Power) < 0 || number(radio.Power) > 40) {
		return nil
	}
	if canPassword && parts[11] == "1" {
		radio.Securities = []string{"WPA2", "WPA2/WPA3", "WPA3"}
	}
	return radio
}

var radioKeys = []string{"channel", "mode", "power", "hidden", "isolate", "security"}
var radioBands = []string{"24", "5"}

func radioPatch(fields map[string]string, status wifiStatus) ([]string, bool) {
	var args []string
	changed := false
	for i, suffix := range radioBands {
		radio := []*wifiRadio{status.Radio24, status.Radio5}[i]
		channel, mode := "", ""
		if radio != nil {
			channel = radio.Channel
			mode = radio.Mode
		}
		for _, k := range radioKeys {
			v, ok := fields[k+suffix]
			if ok {
				if radio == nil || v == "" {
					return nil, false
				}
				switch k {
				case "channel":
					channel = v
				case "mode":
					mode = v
				case "power":
					if !slices.Contains(radio.Powers, v) {
						return nil, false
					}
					changed = changed || v != radio.Power
				case "hidden", "isolate":
					if v != "0" && v != "1" {
						return nil, false
					}
					flag := radio.Hidden
					if k == "isolate" {
						flag = radio.Isolate
					}
					changed = changed || flag != (v == "1")
				case "security":
					if !slices.Contains(radio.Securities, v) || fields["password"+suffix] == "" || securityName[v] == "" {
						return nil, false
					}
					if v == []string{status.Security24, status.Security5}[i] {
						return nil, false
					}
					v = securityName[v]
					changed = true
				}
			}
			args = append(args, v)
		}
		if radio != nil && (radio.Channel != channel || radio.Mode != mode) {
			if !slices.Contains(radio.Modes[channel], mode) {
				return nil, false
			}
			changed = true
		}
	}
	return args, changed
}

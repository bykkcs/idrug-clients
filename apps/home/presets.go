package main

import (
	"bytes"
	_ "embed"
	"errors"
	"io"
	"net/http"
	"os"
	"strings"
	"unicode"
	"unicode/utf8"

	"idrug.local/router/internal/policy"
)

//go:embed presets.json
var defaultPresets []byte

type preset struct {
	ID          string       `json:"id"`
	Description string       `json:"description"`
	Profile     policy.Smart `json:"profile"`
}
type presetList struct {
	Version int      `json:"version"`
	Presets []preset `json:"presets"`
}

// Only the operator can configure a file path. The endpoint never fetches a
// browser-provided URL, runs commands or accepts credentials from a preset.
func readPresets(path string) (presetList, error) {
	const maxBytes = 32 << 10
	var list presetList
	bad := errors.New("Некорректный каталог пресетов")
	var r io.Reader = bytes.NewReader(defaultPresets)
	if path != "" {
		info, err := os.Stat(path)
		if err != nil || !info.Mode().IsRegular() || info.Size() > maxBytes {
			return list, bad
		}
		f, err := os.Open(path)
		if err != nil {
			return list, err
		}
		defer f.Close()
		blob, err := io.ReadAll(io.LimitReader(f, maxBytes+1))
		if err != nil || len(blob) > maxBytes || !utf8.Valid(blob) {
			return list, bad
		}
		r = bytes.NewReader(blob)
	}
	if strictJSON(r, &list) != nil || list.Version < 1 || list.Version > 2147483647 || len(list.Presets) == 0 || len(list.Presets) > 24 {
		return list, bad
	}
	ids := make(map[string]bool, len(list.Presets))
	for _, p := range list.Presets {
		if len(p.ID) == 0 || len(p.ID) > 32 || ids[p.ID] || strings.Trim(p.ID, "abcdefghijklmnopqrstuvwxyz0123456789-") != "" ||
			strings.TrimSpace(p.Description) == "" || utf8.RuneCountInString(p.Description) > 140 || strings.IndexFunc(p.Description, func(c rune) bool { return !unicode.IsPrint(c) }) >= 0 {
			return list, bad
		}
		ids[p.ID] = true
		if err := policy.Validate(policy.Config{Default: "smart", Smart: &p.Profile}); err != nil {
			return list, err
		}
	}
	return list, nil
}

// On first boot use the bundled set even if an operator has configured a
// separate catalog. readPresets gives each new plan its own service map.
func builtInSmart() (*policy.Smart, error) {
	list, err := readPresets("")
	if err != nil {
		return nil, err
	}
	for _, item := range list.Presets {
		if item.ID == "smart" {
			return &item.Profile, nil
		}
	}
	return nil, errors.New("Во встроенном каталоге отсутствует набор iDrug Smart")
}

func (a agent) presets(w http.ResponseWriter, r *http.Request) {
	path := a.opts.presets
	// A user-supplied catalog may replace or omit the standard home set.
	if r.URL.Query().Get("builtin") == "1" {
		path = ""
	}
	list, err := readPresets(path)
	if err != nil {
		reject(w, 503, "Не удалось обновить наборы. Ваши настройки сохранены отдельно.")
		return
	}
	reply(w, 200, list)
}

// This portable profile contains no network identifiers or subscription credentials.
func (a agent) smartProfile(w http.ResponseWriter, r *http.Request) {
	profile := a.plans.read().Config.Smart
	if profile == nil {
		reject(w, 404, "Свой набор ещё не создан")
		return
	}
	reply(w, 200, struct {
		Format  string        `json:"format"`
		Profile *policy.Smart `json:"profile"`
	}{"idrug-smart-v1", profile})
}

package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"reflect"
	"sync"

	"idrug.local/router/internal/policy"
)

type plan struct {
	// Keep the immutable lookup table with the exact revision it describes.
	// An unexported field stays out of the API and the saved plan.
	index   *policy.Index
	Version uint64        `json:"version"`
	Config  policy.Config `json:"config"`
}

// Only the local plan is persisted. Never store WAN counters or DHCP data.
type savedPlan struct {
	Mode string `json:"mode"`
	plan
}

const maxJSON = 256 << 10
const maxVersion = (1 << 53) - 1

func strictJSON(r io.Reader, dst any) error {
	dec := json.NewDecoder(r)
	dec.DisallowUnknownFields()
	if err := dec.Decode(dst); err != nil {
		return err
	}
	if dec.Decode(new(any)) != io.EOF {
		return errors.New("лишние данные после JSON")
	}
	return nil
}

func (p *plan) prepare() error {
	// Keep versions safe to round-trip through JavaScript.
	if p.Version == 0 || p.Version > maxVersion || p.Config.Devices == nil || p.Config.Rules == nil {
		return errors.New("Укажите версию, настройки устройств и список правил")
	}
	// Match the JSON representation of optional empty collections. Otherwise
	// the next GET + unchanged PUT would needlessly rewrite the flash.
	if t := p.Config.Traffic; t != nil && len(t.Limits) == 0 {
		t.Limits = nil
	}
	if len(p.Config.Only) == 0 {
		p.Config.Only = nil
	}
	if len(p.Config.Bypass) == 0 {
		p.Config.Bypass = nil
	}
	if len(p.Config.Aliases) == 0 {
		p.Config.Aliases = nil
	}
	if len(p.Config.Services) == 0 {
		p.Config.Services = nil
	}
	if len(p.Config.Lists) == 0 {
		p.Config.Lists = nil
	}
	for i := range p.Config.Lists {
		if len(p.Config.Lists[i].Devices) == 0 {
			p.Config.Lists[i].Devices = nil
		}
	}
	var err error
	p.index, err = policy.NewIndex(p.Config)
	return err
}

// Published plans are immutable. Replacing a plan and writing its version to
// disk are serialized so failed writes cannot accidentally become visible.
type planStore struct {
	mu         sync.Mutex
	current    plan
	mode, path string
}

func loadPlans(opts options) (*planStore, error) {
	s := &planStore{mode: "openwrt", path: opts.state}
	firstBoot := true
	if opts.iface == "" {
		s.mode = "demo"
	}
	if s.path != "" {
		f, err := os.Open(s.path)
		if err == nil {
			defer f.Close()
			info, err := f.Stat()
			if err != nil || !info.Mode().IsRegular() || info.Size() > maxJSON {
				return nil, errors.New("некорректный файл плана")
			}
			var saved savedPlan
			if err := strictJSON(f, &saved); err != nil {
				return nil, fmt.Errorf("не удалось прочитать план: %w", err)
			}
			if saved.Mode != s.mode {
				return nil, errors.New("этот файл плана принадлежит другому режиму, укажите другой -state")
			}
			s.current = saved.plan
			firstBoot = false
		} else if !os.IsNotExist(err) {
			return nil, err
		}
	}
	// An existing plan can intentionally have no Smart profile. Never fill
	// it in on restart, even if its version is still 1.
	if firstBoot && s.mode == "demo" {
		s.current.Version = 1
		data, err := assets.ReadFile("web/demo.json")
		if err != nil {
			return nil, err
		}
		if err := json.Unmarshal(data, &s.current); err != nil {
			return nil, err
		}
	} else if firstBoot {
		profile, err := builtInSmart()
		if err != nil {
			return nil, err
		}
		s.current = plan{Version: 1, Config: policy.Config{
			Default: "smart", Smart: profile, Devices: map[string]string{}, Rules: []policy.Rule{},
		}}
	}
	if err := s.current.prepare(); err != nil {
		return nil, err
	}
	return s, nil
}

func (s *planStore) read() plan {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.current
}

var errPlanSize = errors.New("Сохранённый план превысит 256 КиБ. Уменьшите число правил или длину названий")
var errConflict = errors.New("План уже изменён. Обновите страницу и повторите попытку")

// replace accepts a prepared plan. A no-op keeps the revision and avoids a flash write.
func (s *planStore) replace(p plan) (plan, error) { return s.apply(p, nil) }

var errApply = errors.New("Роутер не применил изменения. Предыдущие настройки сохранены")

func routingEqual(a, b policy.Config) bool {
	a.Aliases, a.Traffic, a.Network = nil, nil, nil
	b.Aliases, b.Traffic, b.Network = nil, nil, nil
	return reflect.DeepEqual(a, b)
}

func (s *planStore) apply(p plan, vpn *pilot) (plan, error) {
	// All operations use the same order as the VPN monitor: pilot, then plan.
	if vpn != nil {
		vpn.mu.Lock()
		defer vpn.mu.Unlock()
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if p.Version != s.current.Version {
		return plan{}, errConflict
	}
	if reflect.DeepEqual(s.current.Config, p.Config) {
		return s.current, nil
	}
	if p.Version == maxVersion {
		return plan{}, errors.New("исчерпан диапазон версий плана")
	}
	p.Version++
	restart := false
	if vpn != nil && vpn.run != nil && !routingEqual(s.current.Config, p.Config) {
		old := vpn.run
		restart = true
		if err := vpn.startPlanLocked(old.house != nil, p); err != nil {
			if old != vpn.run {
				if e := vpn.startPlanLocked(old.house != nil, s.current); e != nil {
					vpn.problem = e.Error()
				}
			}
			return plan{}, errApply
		}
	}
	if s.path != "" {
		if err := save(s.path, savedPlan{Mode: s.mode, plan: p}); err != nil {
			if restart {
				if e := vpn.startPlanLocked(vpn.wanted, s.current); e != nil {
					vpn.stopLocked()
					vpn.problem = e.Error()
				}
			}
			return plan{}, err
		}
	}
	if vpn != nil && vpn.run != nil {
		vpn.run.version = p.Version
	}
	s.current = p
	return p, nil
}

func save(path string, value savedPlan) error {
	// CreateTemp creates a 0600 file. Renaming inside the same directory
	// protects the previous revision from partial writes.
	f, err := os.CreateTemp(filepath.Dir(path), ".idrug-plan-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	err = json.NewEncoder(f).Encode(value)
	if err == nil {
		// Expanding JSON escapes during encoding must never produce a plan
		// we cannot read back on the next boot.
		if info, statErr := f.Stat(); statErr != nil {
			err = statErr
		} else if info.Size() > maxJSON {
			err = errPlanSize
		} else {
			err = f.Sync()
		}
	}
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	return os.Rename(f.Name(), path)
}

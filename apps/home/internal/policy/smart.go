package policy

import (
	"errors"
	"maps"
	"strings"
)

// Smart is an optional personal profile. Its routes are final, so applying
// this profile cannot recursively select another Smart profile.
type Smart struct {
	domestic bool
	Name     string            `json:"name"`
	Fallback string            `json:"fallback"`
	Services map[string]string `json:"services"`
}

func (s *Smart) snapshot() (*Smart, error) {
	if s == nil {
		return nil, nil
	}
	if !validName(s.Name) {
		return nil, errors.New("Используйте от 1 до 40 печатных символов в названии набора")
	}
	if s.Fallback == "smart" || !validRoute(s.Fallback) {
		return nil, errors.New("Выберите конкретный маршрут по умолчанию в наборе")
	}
	if s.Services == nil {
		return nil, errors.New("Укажите настройки сервисов набора")
	}
	for id, route := range s.Services {
		if catalog.domains[id] == nil {
			return nil, errors.New("Неизвестный сервис в наборе")
		}
		if route == "smart" || !validRoute(route) {
			return nil, errors.New("Выберите конкретный маршрут для сервиса в наборе")
		}
	}
	profile := &Smart{Name: s.Name, Fallback: s.Fallback, Services: maps.Clone(s.Services)}
	// The wire profile in saved plans and backups predates geographic routing.
	// Upgrade only the built-in profile. User exceptions are stored separately.
	if s.standardHome() {
		profile.domestic = true
		profile.Fallback = "vpn"
	}
	return profile, nil
}

func (s *Smart) standardHome() bool {
	if s.Name != "iDrug Smart" || s.Fallback != "direct" {
		return false
	}
	for id := range catalog.domains {
		want := "vpn"
		switch id {
		case "steam", "playstation", "twitch":
			want = ""
		}
		if s.Services[id] != want {
			return false
		}
	}
	return true
}

func (s *Smart) otherwise(domain string) Decision {
	route := s.Fallback
	if s.domestic && SmartDomestic(domain) {
		route = "direct"
	}
	return Decision{Route: route, Source: "smart-default"}
}

func (s *Smart) resolve(domain string) Decision {
	if s == nil {
		return Decision{Route: "smart"}
	}
	for suffix := domain; suffix != ""; _, suffix, _ = strings.Cut(suffix, ".") {
		if id := catalog.byDomain[suffix]; id != "" {
			if route := s.Services[id]; route != "" {
				return Decision{Route: route, Source: "smart-service", Domain: suffix, Service: id}
			}
			return s.otherwise(domain)
		}
	}
	if route := s.Services[blockedID]; route != "" {
		if suffix := blockedSuffix(domain); suffix != "" {
			return Decision{Route: route, Source: "smart-service", Domain: suffix, Service: blockedID}
		}
	}
	return s.otherwise(domain)
}

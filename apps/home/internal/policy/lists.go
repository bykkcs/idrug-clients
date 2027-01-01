package policy

import (
	"errors"
	"fmt"
	"slices"
)

const (
	maxLists       = 64
	maxListDomains = 2048
)

// CustomList can be saved without a route, or assigned to the whole home,
// individual devices, or both. Its domains are shared across assignments.
type CustomList struct {
	Name    string            `json:"name"`
	Domains []string          `json:"domains"`
	Route   string            `json:"route,omitempty"`
	Devices map[string]string `json:"devices,omitempty"`
}

// A list occupies one bit in a domain's membership mask. Each scope holds
// only its active bits and one routeOrder index per list, independent of how
// many domains are shared by all clients.
type listBindings struct {
	mask   uint64
	routes [maxLists]uint8
}

func (idx *Index) loadLists(lists []CustomList) error {
	if len(lists) == 0 {
		return nil
	}
	if len(lists) > maxLists {
		return fmt.Errorf("Допускается до %d списков сайтов", maxLists)
	}
	total := 0
	for _, list := range lists {
		if len(list.Domains) == 0 {
			return errors.New("Добавьте хотя бы один сайт в каждый список")
		}
		total += len(list.Domains)
	}
	if total > maxListDomains {
		return fmt.Errorf("Допускается до %d сайтов во всех списках вместе", maxListDomains)
	}
	names := make(map[string]bool, len(lists))
	idx.listDomains = make(map[string]uint64, total)
	for i, list := range lists {
		if !validName(list.Name) || names[list.Name] {
			return errors.New("Дайте каждому списку уникальное название от 1 до 40 печатных символов")
		}
		names[list.Name] = true
		if len(list.Devices) > maxDevices {
			return fmt.Errorf("Список можно назначить не более чем %d устройствам", maxDevices)
		}
		bit := uint64(1) << i
		// Two lists may share a domain only if no scope uses both.
		var overlaps uint64
		for _, domain := range list.Domains {
			if !validDomain(domain) {
				return errDomain
			}
			prev := idx.listDomains[domain]
			if prev&bit != 0 {
				return errors.New("Сайт повторяется в одном списке")
			}
			overlaps |= prev
			idx.listDomains[domain] = prev | bit
		}
		bind := func(mac, route string) error {
			code := slices.Index(routeOrder[:], route)
			if code < 0 {
				return errors.New("Неизвестный маршрут списка сайтов")
			}
			s := idx.scopeFor(mac)
			if s.lists == nil {
				s.lists = &listBindings{}
			}
			if s.lists.mask&overlaps != 0 {
				return errors.New("Списки с одинаковым сайтом нельзя назначить одному устройству или одновременно всему дому")
			}
			s.lists.mask |= bit
			s.lists.routes[i] = uint8(code)
			return nil
		}
		if list.Route != "" {
			if err := bind("*", list.Route); err != nil {
				return err
			}
		}
		for mac, route := range list.Devices {
			if !validMAC(mac) {
				return errDevice
			}
			if err := bind(mac, route); err != nil {
				return err
			}
		}
	}
	// Once all validation and edits are finished, identical list-only scopes
	// can share one immutable record and one Xray source group.
	shared := map[listBindings]*scope{}
	for mac, s := range idx.scopes {
		if s.lists == nil || s.manual != nil || s.services != nil {
			continue
		}
		if same := shared[*s.lists]; same != nil {
			idx.scopes[mac] = same
		} else {
			shared[*s.lists] = s
		}
	}
	return nil
}

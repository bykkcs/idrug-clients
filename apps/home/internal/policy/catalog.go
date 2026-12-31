package policy

import (
	_ "embed"
	"encoding/json"
	"fmt"
	"strings"
)

// CatalogJSON is the service catalog shared with the UI. Treat it as read-only.
//
//go:embed catalog.json
var CatalogJSON []byte

type catalogEntry struct {
	ID      string   `json:"id"`
	Name    string   `json:"name"`
	Domains []string `json:"domains"`
	Count   int      `json:"count"`
}

type serviceCatalog struct {
	domains  map[string][]string
	byDomain map[string]string
}

// The catalog is embedded at build time. An ambiguous entry is a programming
// error: do not start an agent whose UI and resolver could disagree.
var catalog = func() serviceCatalog {
	c, err := parseCatalog(CatalogJSON)
	if err != nil {
		panic(err)
	}
	return c
}()

func parseCatalog(data []byte) (serviceCatalog, error) {
	var entries []catalogEntry
	if err := json.Unmarshal(data, &entries); err != nil {
		return serviceCatalog{}, err
	}
	c := serviceCatalog{domains: make(map[string][]string), byDomain: make(map[string]string)}
	if len(entries) == 0 {
		return serviceCatalog{}, fmt.Errorf("empty service catalog")
	}
	for _, entry := range entries {
		if entry.ID == "" || entry.Name == "" || c.domains[entry.ID] != nil {
			return serviceCatalog{}, fmt.Errorf("invalid or duplicate service %q", entry.ID)
		}
		if entry.ID == blockedID {
			// A non-nil empty array keeps the normal known-service check intact.
			if entry.Domains == nil || len(entry.Domains) != 0 || entry.Count <= 0 ||
				!strings.HasSuffix(blockedSites, "\n") || entry.Count != strings.Count(blockedSites, "\n") {
				return serviceCatalog{}, fmt.Errorf("inconsistent blocked service metadata")
			}
		} else if len(entry.Domains) == 0 {
			return serviceCatalog{}, fmt.Errorf("service %q has no domains", entry.ID)
		}
		c.domains[entry.ID] = entry.Domains
		for _, domain := range entry.Domains {
			if !validDomain(domain) || c.byDomain[domain] != "" {
				return serviceCatalog{}, fmt.Errorf("invalid or duplicate catalog domain %q", domain)
			}
			c.byDomain[domain] = entry.ID
		}
	}
	for domain := range c.byDomain {
		for _, suffix, _ := strings.Cut(domain, "."); suffix != ""; _, suffix, _ = strings.Cut(suffix, ".") {
			if c.byDomain[suffix] != "" {
				return serviceCatalog{}, fmt.Errorf("overlapping service domains %q and %q", domain, suffix)
			}
		}
	}
	return c, nil
}

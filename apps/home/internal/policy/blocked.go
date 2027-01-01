package policy

import (
	_ "embed"
	"strings"
)

const blockedID = "blocked"

// A sorted LF-delimited asset can be searched directly in the executable's
// read-only pages. No split lines, per-device tables or per-index copies.
//
//go:embed blocked.txt
var blockedSites string

// SmartSites returns the same immutable data used for routing and the website.
func SmartSites() string { return blockedSites }

// Both bounds are line boundaries. Round the byte midpoint back to the start
// of its line, then discard that whole line on either unsuccessful comparison.
func containsSite(text, domain string) bool {
	for lo, hi := 0, len(text); lo < hi; {
		mid := lo + (hi-lo)/2
		start := lo + strings.LastIndexByte(text[lo:mid], '\n') + 1
		line, _, _ := strings.Cut(text[start:hi], "\n")
		switch strings.Compare(line, domain) {
		case 0:
			return true
		case -1:
			lo = start + len(line) + 1
		default:
			hi = start
		}
	}
	return false
}

// Only configured scopes need a lookup. A bare top-level label cannot match.
func blockedSuffix(domain string) string {
	for {
		_, parent, more := strings.Cut(domain, ".")
		if !more {
			return ""
		}
		if containsSite(blockedSites, domain) {
			return domain
		}
		domain = parent
	}
}

func (s *scope) blockedRoute() string {
	if s == nil {
		return ""
	}
	return s.services[blockedID]
}

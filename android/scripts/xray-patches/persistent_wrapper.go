package libXray

import "github.com/xtls/xray-core/app/dns/fakedns"

// EnablePersistentFakeDNS must be called before starting the first VPN core.
// Mapping ownership lasts for this process; individual core shutdowns do not
// invalidate synthetic addresses cached by applications.
func EnablePersistentFakeDNS() {
	fakedns.EnablePersistentFakeDNS()
}

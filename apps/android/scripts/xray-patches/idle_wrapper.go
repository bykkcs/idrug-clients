package libXray

import "github.com/xtls/libxray/xray"

// RetireIdleTransports keeps existing streams, TUN, routes and core identity.
// Android calls it once when leaving device idle, not on a polling timer.
func RetireIdleTransports() int64 { return int64(xray.RetireIdleTransports()) }

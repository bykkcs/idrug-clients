package libXray
import "github.com/xtls/xray-core/common/idrugpath"
// SetPhysicalNetworkAvailable gates native health probes; it never changes TUN ownership.
func SetPhysicalNetworkAvailable(available bool) { idrugpath.Physical.Set(available) }

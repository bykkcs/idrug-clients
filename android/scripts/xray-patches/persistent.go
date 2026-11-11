package fakedns

import (
	"sync"

	"github.com/xtls/xray-core/common/errors"
)

// A VPN interface and applications' DNS caches outlive individual core instances.
// This opt-in owner retains the two bounded IPv4/IPv6 LRUs across core Close/Start.
// Never evict a pool to admit an incompatible configuration: that could alias a
// synthetic address already cached by an application to an unrelated domain.
var persistentPools = struct {
	sync.Mutex
	enabled bool
	holders map[string]*Holder
}{holders: make(map[string]*Holder)}

func EnablePersistentFakeDNS() {
	persistentPools.Lock()
	persistentPools.enabled = true
	persistentPools.Unlock()
}

func retainedHolder(conf *FakeDnsPool) (*Holder, error) {
	persistentPools.Lock()
	defer persistentPools.Unlock()
	if !persistentPools.enabled || conf == nil {
		return &Holder{config: conf}, nil
	}
	if holder, ok := persistentPools.holders[conf.IpPool]; ok {
		if holder.config.LruSize != conf.LruSize {
			return nil, errors.New("cannot resize a retained FakeDNS pool")
		}
		return holder, nil
	}
	if len(persistentPools.holders) >= 2 || conf.LruSize <= 0 || conf.LruSize > 65535 {
		return nil, errors.New("retained FakeDNS pool limit exceeded")
	}
	holder := &Holder{config: &FakeDnsPool{IpPool: conf.IpPool, LruSize: conf.LruSize}}
	if err := holder.Start(); err != nil {
		return nil, err
	}
	persistentPools.holders[conf.IpPool] = holder
	return holder, nil
}

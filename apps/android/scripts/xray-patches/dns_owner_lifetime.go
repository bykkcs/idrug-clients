package dns

import (
	"context"
	"github.com/xtls/xray-core/common/net"
)

func (c *CacheController) close() {
	c.cancelLifetime()
	// Timer startup runs under the same lock. A late response cannot rearm a
	// five-minute cleanup timer and retain the retired core's entire DNS cache.
	c.lifecycleMu.Lock()
	defer c.lifecycleMu.Unlock()
	c.Lock()
	c.closed = true
	c.ips = make(map[string]*record)
	c.dirtyips = nil
	c.Unlock()
	_ = c.cacheCleanup.Close()
}

func (s *TCPNameServer) dialOwned(ctx context.Context) (net.Conn, error) {
	ctx, done, err := s.runtime.beginDial(ctx)
	if err != nil {
		return nil, err
	}
	defer done()
	conn, err := s.dial(ctx)
	if err != nil {
		return nil, err
	}
	return s.runtime.track(conn)
}

func (s *TCPNameServer) Close() error {
	s.cacheController.close()
	s.runtime.close()
	return nil
}

func (s *ClassicNameServer) Close() error {
	s.cacheController.close()
	s.cacheController.lifecycleMu.Lock()
	_ = s.requestsCleanup.Close()
	s.Lock()
	s.requests = make(map[uint16]*udpDnsRequest)
	s.Unlock()
	s.cacheController.lifecycleMu.Unlock()
	s.udpServer.RemoveRay()
	return nil
}

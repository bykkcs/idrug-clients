package xray

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"io"
	"net"
	"net/http"
	"sync"
	"time"

	xnet "github.com/xtls/xray-core/common/net"
	"github.com/xtls/xray-core/common/session"
	"github.com/xtls/xray-core/core"
	"github.com/xtls/xray-core/infra/conf"
)

// ProbeTrafficBatch runs only in the disposable Android probe process. Each
// result is delivered before other workers finish and before core teardown.
// Durations are RAW HTTP round trips; display scaling belongs to Android.
func ProbeTrafficBatch(configs []string, caPEM string, result func(int, int64)) error {
	roots := x509.NewCertPool()
	if !roots.AppendCertsFromPEM([]byte(caPEM)) {
		return errors.New("missing trusted probe roots")
	}
	return probeTrafficBatch(configs, "https://www.gstatic.com/generate_204",
		&tls.Config{RootCAs: roots, MinVersion: tls.VersionTLS12}, 4*time.Second, result)
}

func probeTrafficBatch(configs []string, target string, tlsConfig *tls.Config, timeout time.Duration, result func(int, int64)) error {
	if len(configs) == 0 || len(configs) > 32 || result == nil {
		return errors.New("invalid probe batch")
	}
	coreServerMu.Lock()
	defer coreServerMu.Unlock()
	if coreServer != nil {
		return errors.New("probe requires an isolated process")
	}
	var outbounds []conf.OutboundDetourConfig
	var ready []preparedPingItem
	for index, config := range configs {
		items, err := readPingOutbounds(config)
		if err != nil {
			result(index, -1)
			continue
		}
		items, tag, err := preparePingOutbounds(items, "proxy", index)
		if err != nil {
			result(index, -1)
			continue
		}
		outbounds = append(outbounds, items...)
		ready = append(ready, preparedPingItem{resultIndex: index, outboundTag: tag})
	}
	if len(ready) == 0 {
		return nil
	}
	server, err := startPingBatchServer(outbounds)
	if err != nil {
		return errors.New("unable to start probe core")
	}
	defer closeRuntimeTransports()
	defer server.Close()
	jobs := make(chan preparedPingItem)
	var workers sync.WaitGroup
	for range min(8, len(ready)) {
		workers.Add(1)
		go func() {
			defer workers.Done()
			for item := range jobs {
				result(item.resultIndex, probeTraffic(server, item.outboundTag, target, tlsConfig, timeout))
			}
		}()
	}
	for _, item := range ready {
		jobs <- item
	}
	close(jobs)
	workers.Wait()
	return nil
}

func probeTraffic(server *core.Instance, tag, target string, tlsConfig *tls.Config, timeout time.Duration) int64 {
	// net/http detaches the dial context. core.Dial returns a logical pipe
	// before the outbound has finished connecting; closing that pipe alone
	// does not cancel the work. Give the whole probe one explicit owner.
	probeCtx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	transport := &http.Transport{
		Proxy: nil, DisableKeepAlives: true, TLSClientConfig: tlsConfig,
		DialContext: func(ctx context.Context, network, address string) (net.Conn, error) {
			if network != "tcp" && network != "tcp4" && network != "tcp6" {
				return nil, errors.New("unsupported probe network")
			}
			destination, err := xnet.ParseDestination("tcp:" + address)
			if err != nil {
				return nil, err
			}
			return core.Dial(session.SetForcedOutboundTagToContext(probeCtx, tag), server, destination)
		},
	}
	defer transport.CloseIdleConnections()
	client := &http.Client{Transport: transport, Timeout: timeout,
		CheckRedirect: func(_ *http.Request, _ []*http.Request) error { return http.ErrUseLastResponse }}
	request, err := http.NewRequestWithContext(probeCtx, http.MethodGet, target, nil)
	if err != nil {
		return -1
	}
	request.Header.Set("Cache-Control", "no-cache, no-store")
	started := time.Now()
	response, err := client.Do(request)
	if err != nil {
		return -1
	}
	defer response.Body.Close()
	body, err := io.ReadAll(io.LimitReader(response.Body, 1024))
	if err != nil || response.StatusCode != http.StatusNoContent || len(body) != 0 {
		return -1
	}
	return max(1, time.Since(started).Milliseconds())
}

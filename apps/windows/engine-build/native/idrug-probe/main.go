package main

import (
	"context"
	"crypto/tls"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/netip"
	"os"
	"strings"
	"time"

	"github.com/amnezia-vpn/amneziawg-go/v3/conn"
	"github.com/amnezia-vpn/amneziawg-go/v3/device"
	"github.com/amnezia-vpn/amneziawg-go/v3/tun/netstack"
)

type request struct {
	Config    string   `json:"config"`
	Addresses []string `json:"addresses"`
	DNS       []string `json:"dns"`
}

type response struct {
	Milliseconds int64  `json:"milliseconds"`
	Error        string `json:"error,omitempty"`
}

func main() {
	if len(os.Args) == 3 && os.Args[1] == "--serve" {
		if serveFile(os.Args[2]) != nil {
			println("AWG transport failed")
			os.Exit(1)
		}
		return
	}
	decoder := json.NewDecoder(io.LimitReader(os.Stdin, 1<<20))
	var input request
	if decoder.Decode(&input) != nil {
		write(response{Milliseconds: -1, Error: "invalid request"})
		return
	}
	value, err := probe(input)
	if err != nil {
		write(response{Milliseconds: -1, Error: err.Error()})
		return
	}
	write(response{Milliseconds: value})
}

func probe(input request) (int64, error) {
	return probeTargets(input, []string{"https://www.gstatic.com/generate_204", "https://cp.cloudflare.com/generate_204"}, nil)
}

func probeTarget(input request, target string, tlsConfig *tls.Config) (int64, error) {
	return probeTargets(input, []string{target}, tlsConfig)
}

func probeTargets(input request, targets []string, tlsConfig *tls.Config) (int64, error) {
	addresses, err := parseAddresses(input.Addresses)
	if err != nil || len(addresses) == 0 {
		return -1, errText("invalid addresses")
	}
	dns, err := parseAddresses(input.DNS)
	if err != nil || len(dns) == 0 {
		return -1, errText("invalid dns")
	}
	config, err := resolveEndpoint(input.Config)
	if err != nil {
		return -1, err
	}
	tun, stack, err := netstack.CreateNetTUN(addresses, dns, 1280)
	if err != nil {
		return -1, err
	}
	dev := device.NewDevice(tun, conn.NewDefaultBind(), device.NewLogger(device.LogLevelSilent, ""))
	defer dev.Close()
	if err = dev.IpcSet(config); err != nil {
		return -1, err
	}
	if err = dev.Up(); err != nil {
		return -1, err
	}
	transport := &http.Transport{
		DialContext:       stack.DialContext,
		DisableKeepAlives: true,
		TLSClientConfig:   tlsConfig,
	}
	if transport.TLSClientConfig == nil {
		transport.TLSClientConfig = &tls.Config{MinVersion: tls.VersionTLS12}
	}
	defer transport.CloseIdleConnections()
	client := &http.Client{
		Transport: transport,
		Timeout:   4 * time.Second,
		CheckRedirect: func(_ *http.Request, _ []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
	started := time.Now()
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()
	results := make(chan error, len(targets))
	for _, target := range targets {
		go func(target string) {
			req, requestErr := http.NewRequestWithContext(ctx, http.MethodGet, target, nil)
			if requestErr != nil {
				results <- requestErr
				return
			}
			result, requestErr := client.Do(req)
			if requestErr != nil {
				results <- requestErr
				return
			}
			defer result.Body.Close()
			body, readErr := io.ReadAll(io.LimitReader(result.Body, 1024))
			if readErr != nil || result.StatusCode != http.StatusNoContent || len(body) != 0 {
				results <- errText("unexpected probe response")
				return
			}
			results <- nil
		}(target)
	}
	for range targets {
		select {
		case err = <-results:
			if err == nil {
				return max(1, time.Since(started).Milliseconds()), nil
			}
		case <-ctx.Done():
			return -1, ctx.Err()
		}
	}
	return -1, err
}

func resolveEndpoint(config string) (string, error) {
	lines := strings.Split(config, "\n")
	for index, line := range lines {
		if !strings.HasPrefix(line, "endpoint=") {
			continue
		}
		host, port, err := net.SplitHostPort(strings.TrimPrefix(line, "endpoint="))
		if err != nil {
			return "", err
		}
		if net.ParseIP(host) == nil {
			ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
			ips, lookupErr := net.DefaultResolver.LookupNetIP(ctx, "ip", host)
			cancel()
			if lookupErr != nil || len(ips) == 0 {
				return "", errText("endpoint dns failed")
			}
			host = ips[0].String()
		}
		lines[index] = "endpoint=" + net.JoinHostPort(host, port)
	}
	return strings.Join(lines, "\n"), nil
}

func parseAddresses(values []string) ([]netip.Addr, error) {
	result := make([]netip.Addr, 0, len(values))
	for _, value := range values {
		address, err := netip.ParseAddr(value)
		if err != nil {
			return nil, err
		}
		result = append(result, address)
	}
	return result, nil
}

type errText string

func (e errText) Error() string { return string(e) }

func write(value response) { _ = json.NewEncoder(os.Stdout).Encode(value) }

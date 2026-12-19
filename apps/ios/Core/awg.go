package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/amnezia-vpn/amneziawg-go/v3/conn"
	"github.com/amnezia-vpn/amneziawg-go/v3/device"
	wg "github.com/amnezia-vpn/amneziawg-go/v3/tun"
	"github.com/xtls/xray-core/proxy/tun"
)

type applePort struct {
	*tun.PacketPort
	events chan wg.Event
	once   sync.Once
	mtu    int
}

func (p *applePort) File() *os.File          { return nil }
func (p *applePort) MTU() (int, error)       { return p.mtu, nil }
func (p *applePort) Events() <-chan wg.Event { return p.events }
func (p *applePort) BatchSize() int          { return 1 }

func (p *applePort) Close() error {
	p.once.Do(func() {
		p.PacketPort.Close()
		close(p.events)
	})
	return nil
}

func (p *applePort) Read(b [][]byte, s []int, off int) (int, error) {
	if len(b) == 0 || len(s) == 0 || len(b[0]) < off {
		return 0, io.ErrShortBuffer
	}
	for {
		data, err := p.ReadPacket(b[0][off:])
		if err == io.ErrShortBuffer {
			// Drop single oversized packet instead of letting RoutineReadFromTUN kill the AWG device.
			continue
		}
		if err == io.EOF {
			return 0, os.ErrClosed
		}
		if err != nil {
			return 0, err
		}
		s[0] = len(data)
		return 1, nil
	}
}

func (p *applePort) Write(b [][]byte, off int) (int, error) {
	for i, v := range b {
		if len(v) < off {
			return i, io.ErrShortBuffer
		}
		if err := p.WritePacket(nil, v[off:]); err != nil && err != io.ErrShortWrite {
			return i, err
		}
	}
	return len(b), nil
}

type wireEndpoint struct {
	pubHex string
	host   string
}

var (
	wire          *device.Device
	wireEndpoints []wireEndpoint
	resolveMu     sync.Mutex
	resolveCancel context.CancelFunc
	resolveGen    uint64
	rebindCancel  context.CancelFunc // guarded by mu
)

type wireConfig struct {
	UAPI string
	MTU  int
}

type preparedWire struct {
	uapi      string
	mtu       int
	endpoints []wireEndpoint
}

func resolveEndpoint(ctx context.Context, raw string) (string, error) {
	host, portStr, err := net.SplitHostPort(raw)
	if err != nil {
		return "", err
	}
	portNum, err := strconv.Atoi(portStr)
	if err != nil || portNum < 1 || portNum > 65535 {
		return "", io.ErrUnexpectedEOF
	}
	if ip := net.ParseIP(host); ip != nil {
		return net.JoinHostPort(ip.String(), portStr), nil
	}
	ips, err := net.DefaultResolver.LookupIPAddr(ctx, host)
	if err != nil || len(ips) == 0 {
		return "", io.ErrUnexpectedEOF
	}
	// Preserve OS address sorting (RFC 6724 / iOS NAT64 DNS64) so IPv6-only cellular works.
	return net.JoinHostPort(ips[0].IP.String(), portStr), nil
}

// prepareWire parses and resolves WireGuard endpoints outside mu.Lock so DrugStop never blocks on DNS.
func prepareWire(raw []byte, gen uint64) (*preparedWire, error) {
	var c wireConfig
	if err := json.Unmarshal(raw, &c); err != nil {
		return nil, fmt.Errorf("wire json parse: %w", err)
	}
	if c.UAPI == "" {
		return nil, errors.New("wire uapi is empty")
	}
	if c.MTU < 1280 || c.MTU > 1500 {
		return nil, fmt.Errorf("wire mtu out of range: %d", c.MTU)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	resolveMu.Lock()
	if startGen.Load() != gen {
		resolveMu.Unlock()
		cancel()
		return nil, errors.New("wire start superseded")
	}
	if resolveCancel != nil {
		resolveCancel()
	}
	resolveCancel = cancel
	resolveGen = gen
	resolveMu.Unlock()
	defer func() {
		cancel()
		resolveMu.Lock()
		if resolveGen == gen {
			resolveCancel = nil
		}
		resolveMu.Unlock()
	}()

	lines := strings.Split(c.UAPI, "\n")
	var currentPub string
	var endpoints []wireEndpoint
	var s4 int
	for i, v := range lines {
		if val, ok := strings.CutPrefix(v, "s4="); ok {
			if parsed, pErr := strconv.Atoi(strings.TrimSpace(val)); pErr == nil && parsed > 0 {
				s4 = parsed
			}
		} else if pub, ok := strings.CutPrefix(v, "public_key="); ok {
			currentPub = strings.TrimSpace(pub)
		} else if name, ok := strings.CutPrefix(v, "endpoint="); ok {
			trimmed := strings.TrimSpace(name)
			resolved, err := resolveEndpoint(ctx, trimmed)
			if err != nil {
				return nil, fmt.Errorf("wire endpoint resolve %s: %w", trimmed, err)
			}
			lines[i] = "endpoint=" + resolved
			// Clone both fields so long-lived rebind metadata never pins the UAPI string & private key.
			if epHost, _, splitErr := net.SplitHostPort(trimmed); splitErr == nil && currentPub != "" && net.ParseIP(epHost) == nil {
				endpoints = append(endpoints, wireEndpoint{
					pubHex: strings.Clone(currentPub),
					host:   strings.Clone(trimmed),
				})
			}
		}
	}
	// Keep MTU within iOS MaxSegmentSize (1700) minus transport header (16), Poly1305 tag (16), and AWG S4 padding.
	if maxSafeMTU := 1668 - s4; maxSafeMTU >= 1280 && c.MTU > maxSafeMTU {
		c.MTU = maxSafeMTU
	}
	return &preparedWire{
		uapi:      strings.Join(lines, "\n"),
		mtu:       c.MTU,
		endpoints: endpoints,
	}, nil
}

func invalidateStarts() {
	resolveMu.Lock()
	startGen.Add(1)
	if resolveCancel != nil {
		resolveCancel()
		resolveCancel = nil
	}
	resolveMu.Unlock()
}

func startPreparedWire(pw *preparedWire) error {
	port, err := tun.NewTun(nil)
	if err != nil {
		return fmt.Errorf("wire tun create: %w", err)
	}
	p := &applePort{
		PacketPort: port.(*tun.PacketPort),
		events:     make(chan wg.Event, 4),
		mtu:        pw.mtu,
	}
	logger := &device.Logger{
		Verbosef: device.DiscardLogf,
		Errorf: func(format string, args ...any) {
			appendDiag("AWG: " + fmt.Sprintf(format, args...))
		},
	}
	d := device.NewDevice(p, conn.NewDefaultBind(), logger)
	if err := d.IpcSet(pw.uapi); err != nil {
		d.Close()
		return fmt.Errorf("wire ipcSet: %w", err)
	}
	if err := d.Up(); err != nil {
		d.Close()
		return fmt.Errorf("wire up: %w", err)
	}
	wire = d
	wireEndpoints = pw.endpoints
	return nil
}

func pauseWire() {
	mu.Lock()
	defer mu.Unlock()
	cancelRebindLocked()
	if wire != nil {
		_ = wire.Down()
	}
}

func cancelRebindLocked() {
	if rebindCancel != nil {
		rebindCancel()
		rebindCancel = nil
	}
}

// A failed BindUpdate can leave the device without any open socket.
// Retry once after a path transition, never after cancellation or sleep.
func retryWireBind(ctx context.Context, delay time.Duration, bind func() error) error {
	if ctx.Err() != nil {
		return ctx.Err()
	}
	if err := bind(); err == nil || errors.Is(err, context.Canceled) {
		return err
	}
	appendDiag("wire rebind failed, retrying once")
	timer := time.NewTimer(delay)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-timer.C:
	}
	if ctx.Err() != nil {
		return ctx.Err()
	}
	return bind()
}

func rebindWire() {
	mu.Lock()
	cancelRebindLocked()
	d := wire
	if d == nil || !netAvailable.Load() || devSleeping.Load() {
		mu.Unlock()
		return
	}
	eps := wireEndpoints // immutable since startPreparedWire
	gen := startGen.Load()
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	rebindCancel = cancel
	mu.Unlock()
	go func(target *device.Device, items []wireEndpoint) {
		defer cancel()
		// Serialize socket changes with stop and the next path notification.
		// Never hold mu over a timer or DNS lookup.
		current := func() bool {
			return wire == target && gen == startGen.Load() && ctx.Err() == nil && netAvailable.Load() && !devSleeping.Load()
		}
		err := retryWireBind(ctx, 500*time.Millisecond, func() error {
			mu.Lock()
			defer mu.Unlock()
			if !current() {
				return context.Canceled
			}
			// BindUpdate reports success on a down device without opening a socket.
			if err := target.Up(); err != nil {
				return err
			}
			return target.BindUpdate()
		})
		if err != nil {
			if !errors.Is(err, context.Canceled) {
				appendDiag("wire rebind unavailable")
			}
			return
		}
		var updates []string
		for _, ep := range items {
			if ctx.Err() != nil {
				return
			}
			if resolved, err := resolveEndpoint(ctx, ep.host); err == nil {
				updates = append(updates, "public_key="+ep.pubHex, "endpoint="+resolved)
			}
		}
		mu.Lock()
		if current() {
			if len(updates) > 0 {
				_ = target.IpcSet(strings.Join(updates, "\n") + "\n")
			}
			// Re-establish NAT mapping immediately so downlink resumes without waiting for keepalive.
			target.SendKeepalivesToPeersWithCurrentKeypair()
		}
		mu.Unlock()
	}(d, eps)
}

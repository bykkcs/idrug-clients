package main

import (
	"context"
	"errors"
	"maps"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"time"

	"idrug.local/router/internal/openwrt"
	"idrug.local/router/internal/policy"
)

const homeEnabled = pilotDir + "home-enabled"

// Keep only address bindings with their own policy. A normal new lease uses
// the shared rule immediately, without a restart or an extra flash write.
func houseBindings(c policy.Config, all []openwrt.Client, lan netip.Prefix) (map[string]string, []string) {
	personal := make(map[string]bool)
	var bypass []string
	for mac, v := range c.Bypass {
		if v && c.Devices[mac] != "block" {
			bypass = append(bypass, mac)
			personal[mac] = true
		}
	}
	for mac := range c.Only {
		personal[mac] = true
	}
	for mac := range c.Devices {
		personal[mac] = true
	}
	for _, rule := range c.Rules {
		personal[rule.Device] = true
	}
	for _, rule := range c.Services {
		personal[rule.Device] = true
	}
	for _, list := range c.Lists {
		for mac := range list.Devices {
			personal[mac] = true
		}
	}
	clients := make(map[string]string)
	for _, client := range all {
		if !personal[client.MAC] {
			continue
		}
		ip, err := netip.ParseAddr(client.IP)
		if err == nil && ip.Is4() && lan.Contains(ip) && ip != lan.Addr() && ip != lan.Masked().Addr() && lan.Contains(ip.Next()) {
			clients[client.MAC] = client.IP
		}
	}
	return clients, bypass
}

func (p *pilot) homeClients(c policy.Config) (map[string]string, []string, error) {
	all, err := openwrt.Clients(p.leases)
	if err != nil && !os.IsNotExist(err) {
		return nil, nil, errors.New("Не удалось проверить адреса домашних устройств")
	}
	clients, bypass := houseBindings(c, all, p.lan)
	return clients, bypass, nil
}

func (p *pilot) prepareHouse(plan plan, raw []byte, r *pilotRun) ([]byte, error) {
	if err := houseConflict(); err != nil {
		return nil, err
	}
	clients, bypass, err := p.homeClients(plan.Config)
	if err != nil {
		return nil, err
	}
	r.clients = clients
	r.udp = houseUDPAvailable()
	r.house, err = houseNetwork(p.lan, bypass, r.udp)
	if err != nil {
		return nil, err
	}
	if err = r.house.devices(clients, plan.Config); err != nil {
		return nil, err
	}
	return pilotHomeConfig(plan, clients, p.lan, raw, r.udp)
}

// Probe the tunnel AND the actual DNS listener. Both connections stay in
// the process' dedicated inbounds. No user request or identifier is sent.
func houseHealthy(lan netip.Addr) bool {
	ctx, cancel := context.WithTimeout(context.Background(), 6*time.Second)
	defer cancel()
	dns := &net.Resolver{PreferGo: true, Dial: func(ctx context.Context, network, address string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, network, net.JoinHostPort(lan.String(), "38918"))
	}}
	healthy := make(chan bool, 1)
	go func() {
		ips, e := dns.LookupNetIP(ctx, "ip4", "www.gstatic.com")
		healthy <- e == nil && len(ips) > 0 && ips[0].IsGlobalUnicast() && !ips[0].IsPrivate()
	}()
	tr := &http.Transport{Proxy: http.ProxyURL(&url.URL{Scheme: "socks5h", Host: "127.0.0.1:38921"}), DisableKeepAlives: true, MaxResponseHeaderBytes: 16 << 10}
	defer tr.CloseIdleConnections()
	client := &http.Client{Transport: tr, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	for _, target := range []string{"https://www.gstatic.com/generate_204", "https://idrug.pw/"} {
		req, _ := http.NewRequestWithContext(ctx, "GET", target, nil)
		res, e := client.Do(req)
		if e != nil {
			continue
		}
		res.Body.Close()
		if res.StatusCode >= 200 && res.StatusCode < 300 {
			return <-healthy
		}
	}
	return false
}

func (p *pilot) switchScope(enable, home bool) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	err := p.switchLocked(enable, home)
	p.observeLocked()
	if err != nil {
		p.events.record("warn", "Не удалось сменить режим Smart. Проверьте подключение.")
	}
	return err
}

func (p *pilot) switchLocked(enable, home bool) error {
	if !enable {
		if err := os.Remove(homeEnabled); err != nil && !os.IsNotExist(err) {
			return errors.New("Не удалось отключить автозапуск Smart")
		}
		p.wanted = false
		p.problem = ""
		return p.changeLocked(false, false)
	}
	if p.mac == "" {
		return errors.New("Сначала подключите подписку iDrug")
	}
	if p.run != nil && (p.run.house != nil) == home && p.run.version == p.plans.read().Version {
		return nil
	}
	if !home && p.wanted {
		return errors.New("Сначала отключите режим для всего дома")
	}
	old := p.run
	err := p.startLocked(home)
	if err == nil && home {
		if !p.wanted {
			path, e := pilotStage(pilotDir, []byte("smart-v1\n"))
			if e == nil {
				e = os.Rename(path, homeEnabled)
				if e != nil {
					os.Remove(path)
				}
			}
			if e != nil {
				p.stopLocked()
				err = errors.New("Не удалось сохранить автозапуск Smart")
			}
		}
		if err == nil {
			p.wanted = true
		}
	}
	if err != nil {
		if old != nil && old != p.run && p.run == nil {
			_ = p.startLocked(old.house != nil)
		}
		return err
	}
	p.problem = ""
	return nil
}

// Fail open after consecutive end-to-end failures. Only an explicit home
// choice permits retries. Stopping in the UI removes that choice first.
func (p *pilot) houseRecovery() {
	timer := time.NewTimer(5 * time.Second)
	defer timer.Stop()
	pause := time.Minute
	for range timer.C {
		p.mu.Lock()
		if p.wanted && p.run == nil {
			if err := p.startLocked(true); err != nil {
				p.problem = err.Error()
				p.observeLocked()
				p.mu.Unlock()
				timer.Reset(pause)
				pause = min(5*time.Minute, pause*2)
				continue
			}
			p.problem = ""
		}
		p.observeLocked()
		p.mu.Unlock()
		pause = time.Minute
		timer.Reset(time.Minute)
	}
}
func (p *pilot) boot() {
	_ = pilotNft(pilotDelete)
	_ = houseCleanup()
	data, err := os.ReadFile(homeEnabled)
	p.wanted = err == nil && string(data) == "smart-v1\n" && p.mac != ""
	request := os.Remove(pilotDir+"home-request") == nil
	phone := os.Remove(pilotDir+"pilot-once") == nil
	go func() {
		p.mu.Lock()
		if !p.wanted && (request || phone) && p.run == nil {
			if err := p.switchLocked(true, request); err != nil {
				p.problem = err.Error()
			}
		}
		p.observeLocked()
		p.mu.Unlock()
		p.houseRecovery()
	}()
}
func (p *pilot) maintainHome(r *pilotRun) {
	if err := r.house.renew(); err != nil {
		p.problem = "Правила роутера изменились. Повторим подключение."
		p.stopLocked()
		return
	}
	plan := p.plans.read()
	next, _, err := p.homeClients(plan.Config)
	if err != nil {
		p.problem = err.Error()
		p.stopLocked()
		return
	}
	if !maps.Equal(next, r.clients) || r.version != plan.Version {
		if err = p.startLocked(true); err != nil {
			p.problem = err.Error()
			p.stopLocked()
		} else {
			p.problem = ""
		}
		return
	}
	if time.Since(r.lastCheck) >= 30*time.Second {
		r.lastCheck = time.Now()
		go func() {
			ok := houseHealthy(p.lan.Addr())
			p.mu.Lock()
			defer p.mu.Unlock()
			if p.run != r {
				return
			}
			defer p.observeLocked()
			if ok {
				r.missed = 0
				p.problem = ""
				return
			}
			r.missed++
			p.problem = "Нет ответа от VPN. Перепроверяем связь."
			if r.missed >= 3 {
				p.problem = "VPN не отвечает. Включён прямой доступ. Повторим подключение."
				p.stopLocked()
			}
		}()
	}
}

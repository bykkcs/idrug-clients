package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"idrug.local/router/internal/imageboard"
	"io"
	"net"
	"net/http"
	"net/netip"
	"os"
	"os/exec"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"idrug.local/router/internal/openwrt"
)

// The pilot is explicitly provisioned by the router owner. A panel request
// cannot supply an executable, profile, address, interface or firewall rule.
const pilotDir = "/etc/idrug-home/"
const pilotTable = "ip idrug_home_pixel"
const pilotDelete = "delete table " + pilotTable + "\n"
const box = "/usr/bin/sing-box"

type pilotStatus struct {
	HomeAvailable bool   `json:"homeAvailable"`
	Scope         string `json:"scope"`
	Auto          bool   `json:"auto"`
	UDP           bool   `json:"udp"`
	Entries       int    `json:"entries"`
	Notice        string `json:"notice,omitempty"`

	Active    bool   `json:"active"`
	SecureDNS bool   `json:"secureDNS"`
	Device    string `json:"device"`
	Version   uint64 `json:"version"`
	Via       uint64 `json:"via"`
	Direct    uint64 `json:"direct"`
}
type pilotRun struct {
	house           *houseNet
	clients         map[string]string
	udp             bool
	lastCheck       time.Time
	missed, entries int

	cmd         *exec.Cmd
	done        chan struct{}
	via, direct atomic.Uint64
	secureDNS   bool
	version     uint64
	ip          string
}
type pilot struct {
	events  *routerEvents
	wanted  bool
	problem string

	mu          sync.Mutex
	run         *pilotRun
	mac, leases string
	lan         netip.Prefix
	plans       *planStore
}

func newPilot(o options, store *planStore) *pilot {
	if o.lanDevice != "br-lan" || o.state != pilotDir+"plan.json" || o.owner != pilotDir+"owner.sha256" {
		return nil
	}
	lan, err := netip.ParsePrefix(o.lan)
	if err != nil || !lan.Addr().Is4() || !lan.Addr().IsPrivate() {
		return nil
	}
	board, _ := os.ReadFile("/tmp/sysinfo/board_name")
	id := strings.TrimSpace(string(board))
	if !imageboard.Matches(id) {
		return nil
	}
	if !engineAvailable() {
		return nil
	}
	for _, binary := range []string{"/usr/sbin/nft"} {
		if stat, e := os.Stat(binary); e != nil || stat.Mode()&0111 == 0 {
			return nil
		}
	}
	macData, err := os.ReadFile(pilotDir + "pilot-device")
	if os.IsNotExist(err) {
		return &pilot{lan: lan, leases: o.leases, plans: store}
	}
	if err != nil {
		return nil
	}
	mac, err := net.ParseMAC(strings.TrimSpace(string(macData)))
	if err != nil || len(mac) != 6 || mac[0]&1 != 0 {
		return nil
	}
	if _, err := os.Stat(pilotDir + "pilot-vless.json"); err != nil {
		return nil
	}
	return &pilot{mac: strings.ToUpper(mac.String()), lan: lan, leases: o.leases, plans: store}
}

func (p *pilot) address() string {
	clients, err := openwrt.Clients(p.leases)
	if err != nil {
		return ""
	}
	for _, c := range clients {
		ip, err := netip.ParseAddr(c.IP)
		if c.MAC == p.mac && err == nil && ip != p.lan.Addr() && p.lan.Contains(ip) {
			return c.IP
		}
	}
	return ""
}

func (p *pilot) status() *pilotStatus {
	if p == nil {
		return nil
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.mac == "" {
		return nil
	}
	s := &pilotStatus{Device: p.mac, HomeAvailable: true, Scope: "phone", Notice: p.problem, Auto: p.wanted}
	if p.wanted {
		s.Scope = "home"
	}
	if r := p.run; r != nil {
		s.Active = true
		if r.house != nil {
			s.Scope = "home"
		}
		s.UDP = r.udp
		s.Entries = r.entries
		s.SecureDNS = r.secureDNS
		s.Version = r.version
		s.Via = r.via.Load()
		s.Direct = r.direct.Load()
	}
	return s
}

// Every traffic-changing rule shares an expiring set. Even a power loss,
// SIGKILL or hung process cannot leave permanent redirection behind.
func pilotRules(mac, ip string) (string, error) {
	hw, e := net.ParseMAC(mac)
	addr, err := netip.ParseAddr(ip)
	if e != nil || len(hw) != 6 || hw[0]&1 != 0 || err != nil || !addr.Is4() || !addr.IsPrivate() {
		return "", errors.New("invalid pilot lease")
	}
	scope := fmt.Sprintf("iifname \"br-lan\" ether saddr @selected ip saddr %s ip daddr != { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/3 } fib daddr type unicast", addr)
	return fmt.Sprintf(`create table ip idrug_home_pixel
add set ip idrug_home_pixel selected { type ether_addr; flags timeout; timeout 30s; }
add element ip idrug_home_pixel selected { %s }
add chain ip idrug_home_pixel web { type nat hook prerouting priority -105; policy accept; }
add rule ip idrug_home_pixel web %s tcp dport { 80, 443 } counter redirect to :38919
add chain ip idrug_home_pixel quic { type filter hook forward priority -5; policy accept; }
add rule ip idrug_home_pixel quic %s udp dport 443 counter reject with icmp type port-unreachable
add chain ip idrug_home_pixel gate { type filter hook input priority -5; policy accept; }
add rule ip idrug_home_pixel gate tcp dport 38919 ct status dnat iifname "br-lan" ether saddr @selected ip saddr %s accept
add rule ip idrug_home_pixel gate tcp dport 38919 drop
`, hw, scope, scope, addr), nil
}
func pilotNft(s string) error {
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, "/usr/sbin/nft", "-f", "-")
	cmd.Stdin = strings.NewReader(s)
	return cmd.Run()
}

// No domains, client addresses or access credentials go into logs.
type pilotCounters struct {
	run     *pilotRun
	partial []byte
}

func (w *pilotCounters) Write(data []byte) (int, error) {
	n := len(data)
	for len(data) > 0 {
		i := bytes.IndexByte(data, '\n')
		if i < 0 {
			if len(w.partial)+len(data) < 4096 {
				w.partial = append(w.partial, data...)
			}
			break
		}
		line := append(w.partial, data[:i]...)
		if bytes.Contains(line, []byte("outbound/vless[idrug-vpn")) && bytes.Contains(line, []byte("]: outbound connection")) {
			w.run.via.Add(1)
		}
		if bytes.Contains(line, []byte("outbound/direct[direct]: outbound connection")) {
			w.run.direct.Add(1)
		}
		w.partial = w.partial[:0]
		data = data[i+1:]
	}
	return n, nil
}

func (p *pilot) stopLocked() error {
	r := p.run
	if r == nil {
		return nil
	}
	p.run = nil
	var e error
	if r.house != nil {
		e = r.house.stop()
	} else {
		e = pilotNft(pilotDelete)
	}
	_ = r.cmd.Process.Kill()
	<-r.done
	if e != nil {
		return errors.New("Не удалось удалить сетевые правила. Перехват истечёт через 30 секунд")
	}
	return nil
}
func (p *pilot) monitor(r *pilotRun) {
	ticker := time.NewTicker(10 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-r.done:
		case <-ticker.C:
		}
		p.mu.Lock()
		if p.run != r {
			p.mu.Unlock()
			return
		}
		select {
		case <-r.done:
			p.problem = "Служба VPN остановлена"
			p.stopLocked()
		default:
			if r.house != nil {
				p.maintainHome(r)
			} else if p.address() != r.ip || pilotNft("flush set "+pilotTable+" selected\nadd element "+pilotTable+" selected { "+p.mac+" }\n") != nil {
				p.stopLocked()
			}
		}
		p.observeLocked()
		stopped := p.run != r
		p.mu.Unlock()
		if stopped {
			return
		}
	}
}
func (p *pilot) change(enable bool, refresh bool) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.changeLocked(enable, refresh)
}
func (p *pilot) changeLocked(enable, refresh bool) error {
	if !enable {
		err := p.stopLocked()
		clearEngineCache()
		return err
	}
	if refresh && p.run == nil {
		return nil
	}
	plan := p.plans.read()
	if refresh && p.run != nil && p.run.version == plan.Version {
		return nil
	}
	err := p.startLocked(p.wanted)
	if err != nil && refresh && p.run != nil {
		p.problem = "Не удалось применить сохранённые правила. VPN остановлен."
		p.stopLocked()
	}
	return err
}
func (p *pilot) startLocked(home bool) error { return p.startPlanLocked(home, p.plans.read()) }
func (p *pilot) startPlanLocked(home bool, plan plan) error {
	ip := p.address()
	if !home && ip == "" {
		return errors.New("Подключите тестовый телефон к Wi-Fi этого роутера")
	}
	f, err := os.Open(pilotDir + "pilot-vless.json")
	if err != nil {
		return errors.New("На роутере нет профиля подключения iDrug")
	}
	raw, err := io.ReadAll(io.LimitReader(f, 65537))
	f.Close()
	if err != nil || len(raw) > 65536 {
		return errors.New("Не удалось прочитать подключение iDrug")
	}
	var cfg []byte
	var rules string
	r := &pilotRun{secureDNS: true, done: make(chan struct{}), version: plan.Version, ip: ip}
	if home {
		cfg, err = p.prepareHouse(plan, raw, r)
		if err != nil {
			return err
		}
	} else {
		rules, err = pilotRules(p.mac, ip)
		if err != nil {
			return errors.New("Проверьте адрес телефона")
		}
		// DNS has the same IPv4 and MAC scope and lifetime as the web test.
		rules += fmt.Sprintf(`add rule ip idrug_home_pixel web iifname "br-lan" ether saddr @selected ip saddr %s meta l4proto { tcp, udp } th dport 53 counter redirect to :38918
add rule ip idrug_home_pixel gate meta l4proto { tcp, udp } th dport 38918 ct status dnat iifname "br-lan" ether saddr @selected ip saddr %s accept
add rule ip idrug_home_pixel gate meta l4proto { tcp, udp } th dport 38918 drop
`, ip, ip)
		cfg, err = pilotConfigDNS(plan, p.mac, ip, p.lan.Addr().String(), raw, true)
		if err != nil {
			return errors.New("Текущие правила недоступны для подключения")
		}
	}
	_, servers, _ := pilotOutbounds(raw)
	r.entries = len(servers)
	dir, err := os.MkdirTemp("/tmp", "idrug-home-vpn.")
	if err != nil {
		return errors.New("Нет места для запуска VPN")
	}
	defer os.RemoveAll(dir)
	path := dir + "/runtime.json"
	if os.WriteFile(path, cfg, 0600) != nil {
		return errors.New("Не удалось подготовить профиль")
	}
	engine, err := selectEngine()
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 9*time.Second)
	defer cancel()
	if exec.CommandContext(ctx, engine, "check", "-c", path).Run() != nil {
		return errors.New("sing-box отклонил профиль. Маршруты не изменены")
	}
	if err := p.stopLocked(); err != nil {
		return err
	}
	cmd := exec.Command(engine, "--disable-color", "run", "-c", path)
	attachPilot(cmd)
	r.cmd = cmd
	counts := &pilotCounters{run: r}
	cmd.Stdout = counts
	cmd.Stderr = counts
	if cmd.Start() != nil {
		return errors.New("Не удалось запустить sing-box")
	}
	go func() { _ = cmd.Wait(); close(r.done) }()
	// Never dial a transparent redirect socket. Its original destination
	// would be the listener itself, leading to recursive direct connections.
	for tries := 0; tries < 40; tries++ {
		select {
		case <-r.done:
			return errors.New("sing-box остановился при запуске")
		case <-time.After(100 * time.Millisecond):
		}
		if redirectReady(cmd.Process.Pid, p.lan.Addr()) {
			select {
			case <-r.done:
				return errors.New("Порт VPN занят")
			default:
			}
			if home {
				if !houseHealthy(p.lan.Addr()) {
					_ = cmd.Process.Kill()
					<-r.done
					return errors.New("Туннель или защищённый DNS не отвечает. Домашние маршруты не включены")
				}
				r.lastCheck = time.Now()
				if err = r.house.start(); err != nil {
					_ = cmd.Process.Kill()
					<-r.done
					return err
				}
			} else if pilotNft(rules) != nil {
				break
			}
			p.run = r
			go p.monitor(r)
			return nil
		}
	}
	_ = cmd.Process.Kill()
	<-r.done
	return errors.New("Не удалось включить маршрут. Проверьте подключение")
}

func (a agent) togglePilot(w http.ResponseWriter, r *http.Request) {
	if a.pilot == nil {
		reject(w, 404, "VPN на этом роутере недоступен")
		return
	}
	var b struct {
		Enable *bool  `json:"enable"`
		Scope  string `json:"scope,omitempty"`
	}
	if !readBody(w, r, &b) {
		return
	}
	if b.Enable == nil || (b.Scope != "home" && (*b.Enable || b.Scope != "")) {
		reject(w, 400, "Укажите действие")
		return
	}
	if err := a.pilot.switchScope(*b.Enable, true); err != nil {
		reject(w, 503, err.Error())
		return
	}
	reply(w, 200, a.pilot.status())
}

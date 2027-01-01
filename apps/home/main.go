package main

import (
	"embed"
	"encoding/json"
	"flag"
	"io"
	"io/fs"
	"log"
	"mime"
	"net/http"
	"os"
	"time"

	"idrug.local/router/internal/openwrt"
	"idrug.local/router/internal/policy"
)

//go:embed web/index.html web/demo.json web/*.woff2 web/*-LICENSE.txt web/wr3000s.svg
//go:embed web/brand.svg web/style.css web/network.css web/editor.css
//go:embed web/usage.css web/smart-view.css web/home-view.css web/icons.js
//go:embed web/services.js web/validation.js web/network.js web/editor.js
//go:embed web/resolve.js web/usage.js web/smart-view.js web/home-view.js
//go:embed web/app.js web/history.js
var assets embed.FS

const panelVersion = "0.18.0"

type options struct {
	presets                       string
	port                          int
	iface, leases, netdev, state  string
	lan, lanDevice, owner, tlsDir string
}

func main() {
	var opts options
	flag.IntVar(&opts.port, "port", 9078, "порт панели")
	flag.StringVar(&opts.iface, "iface", "", "сетевое устройство WAN, например pppoe-wan (пусто для демо)")
	flag.StringVar(&opts.leases, "leases", "/tmp/dhcp.leases", "файл аренд dnsmasq")
	flag.StringVar(&opts.netdev, "netdev", "/proc/net/dev", "счётчики интерфейсов Linux")
	flag.StringVar(&opts.state, "state", "", "файл для сохранения плана (по умолчанию в памяти)")
	flag.StringVar(&opts.lan, "lan", "", "частный IPv4 роутера с префиксом LAN")
	flag.StringVar(&opts.lanDevice, "lan-device", "", "интерфейс домашней сети, например br-lan")
	flag.StringVar(&opts.owner, "owner", "", "файл проверки ключа владельца")
	flag.StringVar(&opts.tlsDir, "tls-dir", "", "каталог сертификата HTTPS")
	flag.StringVar(&opts.presets, "presets", "", "локальный JSON-каталог пресетов Smart вместо встроенного")
	flag.Parse()
	if err := startServer(opts); err != nil {
		log.Fatal(err)
	}
}

func reply(w http.ResponseWriter, status int, body any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(body)
}

func reject(w http.ResponseWriter, status int, message string) {
	reply(w, status, map[string]string{"error": message})
}

func readBody(w http.ResponseWriter, r *http.Request, target any) bool {
	mt, _, err := mime.ParseMediaType(r.Header.Get("Content-Type"))
	if err != nil || mt != "application/json" {
		reject(w, 415, "Требуется формат application/json")
		return false
	}
	if strictJSON(http.MaxBytesReader(w, r.Body, maxJSON), target) != nil {
		reject(w, 400, "Некорректные данные запроса")
		return false
	}
	return true
}

type agent struct {
	opts   options
	plans  *planStore
	meter  *clientMeter
	system *openwrt.SystemReader
	pilot  *pilot
	events *routerEvents
}

func newHandler(opts options) (http.Handler, error) {
	a, err := accessFor(opts)
	if err != nil {
		return nil, err
	}
	return panelHandler(opts, a)
}
func panelHandler(opts options, access *access) (http.Handler, error) {
	plans, err := loadPlans(opts)
	if err != nil {
		return nil, err
	}
	a := agent{opts: opts, plans: plans, meter: access.meter}
	if opts.iface != "" {
		a.system = openwrt.NewSystemReader(os.DirFS("/"))
		if access.sessions != nil {
			a.events = &routerEvents{}
			a.events.record("info", "Панель iDrug Home запущена.")
			a.pilot = newPilot(opts, plans)
			if a.pilot != nil {
				a.pilot.events = a.events
				a.pilot.boot()
			}
		}
	}
	web, err := fs.Sub(assets, "web")
	if err != nil {
		return nil, err
	}
	mux := http.NewServeMux()
	if access.sessions != nil {
		a.registerWiFi(mux, opts)
	}
	mux.HandleFunc("GET /api/v1/presets", a.presets)
	mux.HandleFunc("GET /api/v1/smart", a.smartProfile)
	mux.HandleFunc("GET /api/v1/snapshot", a.snapshot)
	mux.HandleFunc("POST /api/v1/traffic", a.traffic)
	mux.HandleFunc("GET /api/v1/services", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		_, _ = w.Write(policy.CatalogJSON)
	})
	mux.HandleFunc("GET /api/v1/smart-sites.txt", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		_, _ = io.WriteString(w, policy.SmartSites())
	})
	mux.HandleFunc("GET /api/v1/xray-preview", a.xrayPreview)
	mux.HandleFunc("GET /api/v1/plan", func(w http.ResponseWriter, r *http.Request) {
		reply(w, 200, a.plans.read())
	})
	mux.HandleFunc("PUT /api/v1/plan", a.update)
	mux.HandleFunc("POST /api/v1/resolve", a.resolve)
	mux.HandleFunc("POST /api/v1/pilot", a.togglePilot)
	mux.HandleFunc("POST /api/v1/connect", a.connectPilot)
	mux.HandleFunc("/api/", func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/api/v1/presets", "/api/v1/smart", "/api/v1/services", "/api/v1/smart-sites.txt", "/api/v1/plan", "/api/v1/resolve", "/api/v1/snapshot", "/api/v1/xray-preview":
			reject(w, 405, "Метод не поддерживается")
		default:
			reject(w, 404, "Запрос не найден")
		}
	})
	mux.Handle("/", http.FileServer(http.FS(web)))
	return access.protect(mux), nil
}

func demoSnapshot() (openwrt.Snapshot, error) {
	raw, err := assets.ReadFile("web/demo.json")
	if err != nil {
		return openwrt.Snapshot{}, err
	}
	var out openwrt.Snapshot
	err = json.Unmarshal(raw, &out)
	return out, err
}

func (a agent) snapshot(w http.ResponseWriter, r *http.Request) {
	iface := a.opts.iface
	var snapshot openwrt.Snapshot
	type telemetry struct {
		openwrt.System
		Events       []routerEvent `json:"events,omitempty"`
		Pilot        *pilotStatus  `json:"vpnPilot,omitempty"`
		SelectiveVPN bool          `json:"selectiveVPN,omitempty"`
		SmartGeo     bool          `json:"smartGeo,omitempty"`
		VPNHome      bool          `json:"vpnHome,omitempty"`
		VPNReady     bool          `json:"vpnReady,omitempty"`
	}
	var system *telemetry
	if iface == "" {
		iface = "wan"
		var err error
		snapshot, err = demoSnapshot()
		if err != nil {
			reject(w, 500, "Не удалось загрузить демонстрационные данные")
			return
		}
	} else {
		// The snapshot exposes missingDHCP and missingWAN independently.
		// Keep the panel available even when both sources are offline.
		snapshot, _ = openwrt.Read(a.opts.leases, a.opts.netdev, iface)
		a.meter.annotate(&snapshot)
		measured := a.system.Read()
		measured.PanelVersion = panelVersion
		system = &telemetry{System: measured, Pilot: a.pilot.status(), SelectiveVPN: a.pilot != nil, SmartGeo: a.pilot != nil, VPNHome: a.pilot != nil, VPNReady: a.pilot != nil, Events: a.events.latest()}
	}
	if snapshot.ClientTraffic == "" {
		snapshot.ClientTraffic = "unavailable"
	}
	reply(w, 200, struct {
		Demo  bool   `json:"demo"`
		Iface string `json:"iface"`
		openwrt.Snapshot
		System  *telemetry `json:"system,omitempty"`
		At      int64      `json:"at"`
		History bool       `json:"history,omitempty"`
	}{a.opts.iface == "", iface, snapshot, system, time.Now().UnixMilli(), a.meter != nil})
}

// A routing fragment for a laboratory harness, never a deployable profile.
// Live changes to lease assignments require regenerating all source matches.
func (a agent) xrayPreview(w http.ResponseWriter, r *http.Request) {
	var leases []openwrt.Client
	var err error
	if a.opts.iface == "" {
		var demo openwrt.Snapshot
		demo, err = demoSnapshot()
		leases = demo.Clients
	} else {
		leases, err = openwrt.Clients(a.opts.leases)
	}
	if err != nil {
		reject(w, 503, "Не удалось прочитать аренды DHCP для правил Xray")
		return
	}
	clients := make(map[string]string, len(leases))
	for _, c := range leases {
		clients[c.MAC] = c.IP
	}
	p := a.plans.read()
	rules, err := p.index.CompileXray(clients)
	if err != nil {
		reject(w, 400, "Не удалось подготовить правила Xray")
		return
	}
	reply(w, 200, struct {
		Version uint64            `json:"version"`
		Rules   []policy.XrayRule `json:"rules"`
	}{p.Version, rules})
}

func (a agent) update(w http.ResponseWriter, r *http.Request) {
	var p plan
	if !readBody(w, r, &p) {
		return
	}
	if err := p.prepare(); err != nil {
		reject(w, 400, err.Error())
		return
	}
	next, err := a.plans.apply(p, a.pilot)
	if err == errApply {
		a.events.record("warn", "Не удалось применить правила Smart. Проверьте состояние VPN.")
		reject(w, 503, err.Error())
		return
	}
	if err == errPlanSize {
		reject(w, 400, err.Error())
		return
	}
	if err == errConflict {
		reject(w, 409, err.Error())
		return
	}
	if err != nil {
		a.events.record("warn", "Не удалось сохранить настройки.")
		reject(w, 503, "Не удалось сохранить план. Предыдущая версия осталась без изменений")
		return
	}
	if next.Version != p.Version {
		a.events.record("info", "Настройки iDrug Home сохранены.")
	}
	reply(w, 200, next)
}

func (a agent) resolve(w http.ResponseWriter, r *http.Request) {
	var input struct {
		Version uint64  `json:"version"`
		Device  string  `json:"device"`
		Domain  *string `json:"domain"`
	}
	if !readBody(w, r, &input) {
		return
	}
	if input.Version == 0 || input.Domain == nil || input.Device == "" {
		reject(w, 400, "Укажите версию плана, устройство и домен")
		return
	}
	p := a.plans.read()
	if input.Version != p.Version {
		reject(w, 409, errConflict.Error())
		return
	}
	var d policy.Decision
	var err error
	if input.Device == "*" {
		d, err = p.index.ResolveNetwork(*input.Domain)
	} else {
		d, err = p.index.Resolve(input.Device, *input.Domain)
	}
	if err != nil {
		reject(w, 400, err.Error())
		return
	}
	reply(w, 200, d)
}

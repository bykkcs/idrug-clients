package bridge

import (
	"context"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

const (
	sessionPath   = "/api/v1/session"
	sessionCookie = "__Host-idrug-home"
)

var (
	errPanelCert    = errors.New("Сертификат панели изменился или не соответствует адресу. Проверьте роутер заново по SSH")
	errPanelTime    = errors.New("Сертификат панели пока не действует или истёк. Проверьте дату и время на телефоне и роутере")
	errPanelOffline = errors.New("Панель недоступна. Проверьте подключение к Wi-Fi роутера")
	errPanelTimeout = errors.New("Панель не ответила вовремя. Проверьте Wi-Fi и повторите запрос")
	errPanelDenied  = errors.New("Панель отклонила подключение. Подключитесь к домашней сети роутера без VPN")
	errPanelLogin   = errors.New("Не удалось войти в панель. Проверьте ключ владельца")
	errPanelClosed  = errors.New("Сеанс панели завершён. Откройте её заново")
	errPanelRequest = errors.New("Панель не поддерживает этот запрос")
)

// Panel owns a single in-memory session. Neither the key nor the cookie is
// returned to the Android UI. Only the paths below are accepted.
type Panel struct {
	client *http.Client
	origin string
	ctx    context.Context
	cancel context.CancelFunc
	mu     sync.Mutex
	token  string
}

// OpenPanel authenticates only to the private IPv4 endpoint whose certificate
// fingerprint was obtained through a confirmed SSH host key.
func OpenPanel(host, tlsHex, key string) (*Panel, error) {
	d := &net.Dialer{Timeout: 5 * time.Second}
	return openPanel(host, tlsHex, key, d.DialContext)
}

func openPanel(host, tlsHex, key string, dial func(context.Context, string, string) (net.Conn, error)) (*Panel, error) {
	if !privateIPv4(host) {
		return nil, errHost
	}
	var pin [sha256.Size]byte
	if len(tlsHex) != 2*len(pin) {
		return nil, errPanelCert
	}
	if _, err := hex.Decode(pin[:], []byte(tlsHex)); err != nil {
		return nil, errPanelCert
	}
	if len(key) == 0 || len(key) > 128 {
		return nil, errPanelLogin
	}
	// The server generates its own leaf on the router. Replace platform CA
	// trust with the pinned leaf and run standard hostname, time and usage checks.
	config := &tls.Config{
		MinVersion: tls.VersionTLS13, ServerName: host,
		InsecureSkipVerify: true, // Verified in VerifyConnection, including resumptions.
		VerifyConnection: func(state tls.ConnectionState) error {
			if len(state.PeerCertificates) == 0 {
				return errPanelCert
			}
			leaf := state.PeerCertificates[0]
			if sha256.Sum256(leaf.Raw) != pin {
				return errPanelCert
			}
			now := time.Now()
			if now.Before(leaf.NotBefore) || now.After(leaf.NotAfter) {
				return errPanelTime
			}
			trust := x509.NewCertPool()
			trust.AddCert(leaf)
			if _, err := leaf.Verify(x509.VerifyOptions{DNSName: host, Roots: trust, CurrentTime: now}); err != nil {
				return errPanelCert
			}
			return nil
		},
	}
	transport := &http.Transport{
		DialContext: dial, TLSClientConfig: config, TLSHandshakeTimeout: 6 * time.Second,
		IdleConnTimeout: 25 * time.Second, MaxConnsPerHost: 4, MaxResponseHeaderBytes: 16 << 10,
		DisableCompression: true,
	}
	p := &Panel{origin: "https://" + host + ":9443", client: &http.Client{
		Transport: transport, Timeout: 28 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}}
	p.ctx, p.cancel = context.WithCancel(context.Background())
	raw, _ := json.Marshal(struct {
		Key string `json:"key"`
	}{key})
	res, err := p.send(p.ctx, "POST", sessionPath, string(raw), "")
	if err == nil {
		switch res.Status {
		case 200:
			if res.token != "" {
				p.token = res.token
				return p, nil
			}
			err = errPanelLogin
		case http.StatusUnauthorized:
			err = errPanelLogin
		case http.StatusForbidden:
			err = errPanelDenied
		case http.StatusTooManyRequests:
			err = errors.New("Слишком много попыток входа. Повторите через минуту")
		default:
			err = errPanelOffline
		}
	}
	p.cancel()
	p.client.CloseIdleConnections()
	return nil, err
}

type panelResponse struct {
	Status int    `json:"status"`
	Body   string `json:"body"`
	token  string
}

func (p *Panel) send(ctx context.Context, method, path, body, token string) (panelResponse, error) {
	var result panelResponse
	req, err := http.NewRequestWithContext(ctx, method, p.origin+path, strings.NewReader(body))
	if err != nil {
		return result, errPanelRequest
	}
	req.Header.Set("Origin", p.origin)
	if body != "" {
		req.Header.Set("Content-Type", "application/json")
	}
	if token != "" {
		req.AddCookie(&http.Cookie{Name: sessionCookie, Value: token})
	}
	res, err := p.client.Do(req)
	if err != nil {
		switch {
		case errors.Is(err, errPanelCert):
			return result, errPanelCert
		case errors.Is(err, errPanelTime):
			return result, errPanelTime
		case errors.Is(err, context.Canceled):
			return result, errPanelClosed
		case timedOut(err):
			return result, errPanelTimeout
		default:
			return result, errPanelOffline
		}
	}
	defer res.Body.Close()
	const maxBody = 2 << 20
	data, err := io.ReadAll(io.LimitReader(res.Body, maxBody+1))
	if errors.Is(err, context.Canceled) {
		return result, errPanelClosed
	}
	if timedOut(err) {
		return result, errPanelTimeout
	}
	if err != nil || len(data) > maxBody || !utf8.Valid(data) {
		return result, errors.New("Не удалось прочитать ответ панели")
	}
	result.Status = res.StatusCode
	if method == "POST" && path == sessionPath {
		for _, c := range res.Cookies() {
			if c.Name == sessionCookie && c.Secure && c.HttpOnly && c.Path == "/" && c.Domain == "" && c.MaxAge >= 0 {
				result.token = c.Value
			}
		}
	} else {
		result.Body = string(data)
	}
	return result, nil
}

func allowedRequest(method, path, body string) bool {
	switch method + " " + path {
	case "GET /api/v1/plan", "GET /api/v1/snapshot", "GET /api/v1/services",
		"GET /api/v1/smart-sites.txt", "GET /api/v1/presets", "GET /api/v1/presets?builtin=1",
		"GET /api/v1/wifi", "DELETE " + sessionPath:
		return body == ""
	case "POST /api/v1/wifi/apply":
		return len(body) > 0 && len(body) <= 2048
	case "POST /api/v1/wifi/confirm":
		return len(body) > 0 && len(body) <= 256
	case "POST /api/v1/connect":
		return len(body) > 0 && len(body) <= 8192
	case "POST /api/v1/pilot", "POST /api/v1/traffic":
		return len(body) > 0 && len(body) <= 128
	case "POST /api/v1/resolve", "PUT /api/v1/plan":
		return len(body) <= 256<<10
	}
	return false
}

// Request returns the HTTP status and raw text body in a JSON envelope.
// No browser-supplied URL, header or session login operation is accepted.
func (p *Panel) Request(method, path, body string) (string, error) {
	if !allowedRequest(method, path, body) {
		return "", errPanelRequest
	}
	res, err := p.request(method, path, body)
	if err != nil {
		return "", err
	}
	data, err := json.Marshal(res)
	if err != nil {
		return "", errPanelRequest
	}
	return string(data), nil
}

func (p *Panel) request(method, path, body string) (panelResponse, error) {
	if p == nil {
		return panelResponse{}, errPanelClosed
	}
	p.mu.Lock()
	token := p.token
	if token != "" && method == "DELETE" {
		p.token = ""
		p.cancel()
	}
	p.mu.Unlock()
	if token == "" {
		return panelResponse{}, errPanelClosed
	}
	if method == "DELETE" {
		defer p.client.CloseIdleConnections()
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		return p.send(ctx, method, path, body, token)
	}
	res, err := p.send(p.ctx, method, path, body, token)
	// A router restart or the 12-hour expiry invalidates the cookie. Don't
	// reuse it on subsequent requests or replay the owner key automatically.
	if res.Status == http.StatusUnauthorized {
		p.mu.Lock()
		p.token = ""
		p.cancel()
		p.mu.Unlock()
		p.client.CloseIdleConnections()
	}
	return res, err
}

// Close invalidates the local session immediately and attempts server logout
// for at most two seconds. Call on the same worker as other network operations.
func (p *Panel) Close() {
	_, _ = p.request("DELETE", sessionPath, "")
}

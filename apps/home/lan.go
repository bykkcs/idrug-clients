package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"errors"
	"fmt"
	"log"
	"math/big"
	"net"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"idrug.local/router/internal/owner"
)

type access struct {
	prefix                netip.Prefix
	host, altHost, scheme string
	sessions              *owner.Sessions
	meter                 *clientMeter
}

// A package launch must never fall back to the unauthenticated developer endpoint.
func accessFor(o options) (*access, error) {
	if o.port < 1 || o.port > 65535 {
		return nil, errors.New("укажите порт от 1 до 65535")
	}
	port := ":" + strconv.Itoa(o.port)
	if o.lan == "" && o.lanDevice == "" && o.owner == "" && o.tlsDir == "" {
		if o.port == 80 {
			port = ""
		}
		return &access{host: "127.0.0.1" + port, altHost: "localhost" + port, scheme: "http"}, nil
	}
	if o.lanDevice == "" || len(o.lanDevice) > 15 || strings.ContainsAny(o.lanDevice, "/ \x00\t\n") || o.owner == "" || o.tlsDir == "" || o.iface == "" {
		return nil, errors.New("для локальной сети задайте -lan, -lan-device, -iface, -owner и -tls-dir")
	}
	prefix, err := netip.ParsePrefix(o.lan)
	// For LAN mode accept only a subnet wholly within one RFC 1918 range.
	if err != nil || !prefix.Addr().Is4() || !prefix.Addr().IsPrivate() || !prefix.Masked().Addr().IsPrivate() || prefix.Bits() > 30 || prefix.Masked().Addr() == prefix.Addr() {
		return nil, errors.New("ожидается частный IPv4-адрес роутера с префиксом LAN")
	}
	base := prefix.Addr().As4()
	hostBits := uint32(0xffffffff) >> prefix.Bits()
	ip := uint32(base[0])<<24 | uint32(base[1])<<16 | uint32(base[2])<<8 | uint32(base[3])
	if ip&hostBits == hostBits || (base[0] == 10 && prefix.Bits() < 8) || (base[0] == 172 && prefix.Bits() < 12) || (base[0] == 192 && prefix.Bits() < 16) {
		return nil, errors.New("недопустимая маска или широковещательный адрес LAN")
	}
	sessions, err := owner.New(o.owner)
	if err != nil {
		return nil, err
	}
	if o.port == 443 {
		port = ""
	}
	return &access{prefix: prefix, host: prefix.Addr().String() + port, scheme: "https", sessions: sessions}, nil
}

func (a *access) allowed(r *http.Request) bool {
	if a.sessions != nil {
		client, err := netip.ParseAddrPort(r.RemoteAddr)
		if r.TLS == nil || err != nil || !a.prefix.Contains(client.Addr()) {
			return false
		}
	}
	if r.Host == "" || (r.Host != a.host && r.Host != a.altHost) {
		return false
	}
	origin := r.Header.Values("Origin")
	if len(origin) > 0 && (len(origin) != 1 || origin[0] != a.scheme+"://"+r.Host) {
		return false
	}
	// Browser writes must come from this precise origin, including its port.
	if a.sessions != nil && r.Method != http.MethodGet && r.Method != http.MethodHead && len(origin) != 1 {
		return false
	}
	site := r.Header.Get("Sec-Fetch-Site")
	entry := r.Method == "GET" && r.URL.Path == "/" && r.Header.Get("Sec-Fetch-Mode") == "navigate" && r.Header.Get("Sec-Fetch-Dest") == "document"
	return site == "" || site == "none" || site == "same-origin" || entry
}

func (a *access) protect(next http.Handler) http.Handler {
	if a.sessions != nil {
		next = a.sessions.Protect(next)
	}
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Security-Policy", "default-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; object-src 'none'; base-uri 'none'; frame-ancestors 'none'; form-action 'self'")
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.Header().Set("Referrer-Policy", "no-referrer")
		if !a.allowed(r) {
			reject(w, 403, "Доступ разрешён только с адреса локальной панели")
			return
		}
		next.ServeHTTP(w, r)
	})
}

// A fresh TLS identity is created on the router, never shipped inside the package.
// Reuse it across service restarts. A corrupt file must not cause a silent reset.
func localCertificate(dir string, addr netip.Addr, now time.Time) (tls.Certificate, error) {
	path := filepath.Join(dir, "local-tls.pem")
	raw, err := os.ReadFile(path)
	if err == nil {
		fi, err := os.Lstat(path)
		if err != nil || !fi.Mode().IsRegular() || fi.Mode().Perm()&0077 != 0 {
			return tls.Certificate{}, errors.New("проверьте права local-tls.pem")
		}
		pair, err := tls.X509KeyPair(raw, raw)
		if err != nil {
			return tls.Certificate{}, err
		}
		cert, err := x509.ParseCertificate(pair.Certificate[0])
		if err != nil {
			return tls.Certificate{}, err
		}
		if cert.VerifyHostname(addr.String()) == nil && now.Before(cert.NotAfter.Add(-24*time.Hour)) {
			return pair, nil
		}
	} else if !os.IsNotExist(err) {
		return tls.Certificate{}, err
	}
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return tls.Certificate{}, err
	}
	serial, err := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 126))
	if err != nil {
		return tls.Certificate{}, err
	}
	crt := x509.Certificate{
		SerialNumber: serial.Add(serial, big.NewInt(1)),
		Subject:      pkix.Name{CommonName: "iDrug Home"},
		IPAddresses:  []net.IP{net.IP(addr.AsSlice())},
		NotBefore:    now.Add(-24 * time.Hour), NotAfter: now.Add(365 * 24 * time.Hour),
		KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		BasicConstraintsValid: true,
	}
	der, err := x509.CreateCertificate(rand.Reader, &crt, &crt, &key.PublicKey, key)
	if err != nil {
		return tls.Certificate{}, err
	}
	pk, err := x509.MarshalPKCS8PrivateKey(key)
	if err != nil {
		return tls.Certificate{}, err
	}
	raw = append(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}), pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: pk})...)
	pair, err := tls.X509KeyPair(raw, raw)
	if err != nil {
		return tls.Certificate{}, err
	}
	f, err := os.CreateTemp(dir, ".tls-*")
	if err != nil {
		return tls.Certificate{}, err
	}
	defer os.Remove(f.Name())
	if _, err = f.Write(raw); err == nil {
		err = f.Sync()
	}
	closeErr := f.Close()
	if err != nil {
		return tls.Certificate{}, err
	}
	if closeErr != nil {
		return tls.Certificate{}, closeErr
	}
	if err = os.Rename(f.Name(), path); err != nil {
		return tls.Certificate{}, err
	}
	return pair, nil
}

func startServer(o options) error {
	a, err := accessFor(o)
	if err != nil {
		return err
	}
	if a.sessions != nil {
		a.meter = newClientMeter(o, a.prefix)
	}
	h, err := panelHandler(o, a)
	if err != nil {
		return err
	}
	srv := &http.Server{
		Handler: h, ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 10 * time.Second,
		WriteTimeout: 29 * time.Second, IdleTimeout: 30 * time.Second, MaxHeaderBytes: 16 << 10,
	}
	if a.sessions == nil {
		srv.Addr = fmt.Sprintf("127.0.0.1:%d", o.port)
		log.Printf("iDrug Home · http://%s", srv.Addr)
		return srv.ListenAndServe()
	}
	conf := net.ListenConfig{Control: bindInterface(o.lanDevice)}
	listener, err := conf.Listen(context.Background(), "tcp4", net.JoinHostPort(a.prefix.Addr().String(), strconv.Itoa(o.port)))
	if err != nil {
		return err
	}
	defer listener.Close()
	cert, err := localCertificate(o.tlsDir, a.prefix.Addr(), time.Now())
	if err != nil {
		return err
	}
	srv.TLSConfig = &tls.Config{Certificates: []tls.Certificate{cert}, MinVersion: tls.VersionTLS13}
	if a.meter != nil {
		stop := a.meter.start(listener)
		defer stop()
	}
	log.Printf("iDrug Home · https://%s · SHA256 %X", a.host, sha256.Sum256(cert.Certificate[0]))
	return srv.ServeTLS(listener, "", "")
}

package bridge

import (
	"bytes"
	_ "embed"
	"errors"
	"io"
	"net"
	"slices"
	"strconv"
	"strings"
	"time"

	"golang.org/x/crypto/ssh"
)

//go:embed inspect.sh
var inspectSource string

//go:embed engine.sh
var engineProbe string

var inspectScript = engineProbe + "\n" + inspectSource

var (
	errProbeDone  = errors.New("Отпечаток SSH получен")
	errChanged    = errors.New("Ключ SSH роутера изменился. Пароль не отправлен. Сверьте ключ на роутере")
	errSSH        = errors.New("Не удалось подключиться по SSH. Проверьте Wi-Fi, адрес и порт роутера")
	errSSHTimeout = errors.New("Роутер не ответил по SSH вовремя. Проверьте Wi-Fi и повторите проверку")
	errNoPassword = errors.New("Роутер разрешает вход без пароля. Сначала задайте пароль root в OpenWrt")
	errCommand    = errors.New("Команда на роутере не завершилась успешно")
	errLogin      = errors.New("Не удалось войти по SSH. Проверьте пароль root и разрешение входа по паролю")
)

type target struct {
	host string
	port int
	dial func(string, string, time.Duration) (net.Conn, error)
}

type connection struct {
	*ssh.Client
	net net.Conn
}

func timedOut(err error) bool {
	var timeout net.Error
	return errors.As(err, &timeout) && timeout.Timeout()
}

func (t target) open(config *ssh.ClientConfig) (*connection, error) {
	if !privateIPv4(t.host) {
		return nil, errHost
	}
	if t.port < 1 || t.port > 65535 {
		return nil, errors.New("Укажите порт SSH от 1 до 65535")
	}
	addr := net.JoinHostPort(t.host, strconv.Itoa(t.port))
	raw, err := t.dial("tcp4", addr, 5*time.Second)
	if err != nil {
		if timedOut(err) {
			return nil, errSSHTimeout
		}
		return nil, errSSH
	}
	deadline := time.Now().Add(10 * time.Second)
	if err := raw.SetDeadline(deadline); err != nil {
		raw.Close()
		return nil, errSSH
	}
	conn, chans, requests, err := ssh.NewClientConn(raw, addr, config)
	if err != nil {
		// Never expose an SSH banner, server error or password to the UI.
		switch {
		case errors.Is(err, errProbeDone):
			return nil, errProbeDone
		case errors.Is(err, errChanged):
			return nil, errChanged
		case timedOut(err) || !time.Now().Before(deadline):
			return nil, errSSHTimeout
		case errors.Is(err, errLogin):
			return nil, errLogin
		default:
			return nil, errSSH
		}
	}
	return &connection{ssh.NewClient(conn, chans, requests), raw}, nil
}

// Probe stops during key exchange, before any user authentication request.
func Probe(host string, port int) (string, error) {
	return target{host, port, net.DialTimeout}.probe()
}

func (t target) probe() (string, error) {
	var fp string
	c, err := t.open(&ssh.ClientConfig{
		HostKeyCallback: func(_ string, _ net.Addr, key ssh.PublicKey) error {
			fp = ssh.FingerprintSHA256(key)
			return errProbeDone
		},
	})
	if err == errProbeDone {
		return fp, nil
	}
	if c != nil {
		c.net.Close()
		return "", errSSH
	}
	return "", err
}

func (t target) login(fp, password string) (*connection, error) {
	if len(fp) != 50 || !strings.HasPrefix(fp, "SHA256:") {
		return nil, errors.New("Сначала сверьте отпечаток ключа SSH")
	}
	if password == "" {
		return nil, errors.New("Введите пароль root для SSH")
	}
	// SSH always tries "none" first. A router accepting that request did
	// not verify the supplied password and must not run installer commands.
	attempted := false
	c, err := t.open(&ssh.ClientConfig{
		User: "root",
		HostKeyCallback: func(_ string, _ net.Addr, key ssh.PublicKey) error {
			if ssh.FingerprintSHA256(key) != fp {
				return errChanged
			}
			return nil
		},
		AuthCallback: func(ctx *ssh.ClientAuthContext) (ssh.AuthMethod, error) {
			if len(ctx.AllowedMethods) == 0 {
				return nil, nil
			}
			if attempted || !slices.Contains(ctx.AllowedMethods, "password") {
				return nil, errLogin
			}
			attempted = true
			return ssh.Password(password), nil
		},
	})
	if err != nil {
		return nil, err
	}
	if !attempted {
		c.net.Close()
		return nil, errNoPassword
	}
	return c, nil
}

// Inspect reads a fresh status report over a pinned SSH connection.
func Inspect(host string, port int, fingerprint, password string) (*Report, error) {
	return target{host, port, net.DialTimeout}.inspect(fingerprint, password)
}
func (t target) inspect(fp, password string) (*Report, error) {
	c, err := t.login(fp, password)
	if err != nil {
		return nil, err
	}
	defer c.net.Close()
	return c.report()
}

func (c *connection) report() (*Report, error) {
	out, err := c.query("sh -s", []byte(inspectScript), errReport)
	if err != nil {
		return nil, err
	}
	return parseReport(out)
}

// Each read gets its own deadline. A closed SSH stream can surface as a
// missing exit status even when it was the socket deadline that expired.
func (c *connection) query(command string, input []byte, failed error) (string, error) {
	deadline := time.Now().Add(15 * time.Second)
	if c.net.SetDeadline(deadline) != nil {
		return "", errSSH
	}
	out, err := c.run(command, input)
	switch {
	case err == nil:
		return out, nil
	case timedOut(err) || !time.Now().Before(deadline):
		return "", errSSHTimeout
	case err == errCommand:
		return "", failed
	default:
		return "", errSSH
	}
}

// The remote side may send unbounded output. Consume it without retaining
// more than a small report or checksum. Stderr never reaches the app.
type output struct {
	data     bytes.Buffer
	overflow bool
}

func (o *output) Write(p []byte) (int, error) {
	if o.data.Len()+len(p) > 8192 {
		o.overflow = true
		return len(p), nil
	}
	return o.data.Write(p)
}
func (c *connection) run(command string, input []byte) (string, error) {
	s, err := c.NewSession()
	if err != nil {
		return "", err
	}
	defer s.Close()
	var out output
	s.Stdin = bytes.NewReader(input)
	s.Stdout = &out
	s.Stderr = io.Discard
	if err := s.Run(command); err != nil {
		var exit *ssh.ExitError
		if errors.As(err, &exit) {
			return "", errCommand
		}
		return "", err
	}
	if out.overflow {
		return "", errCommand
	}
	return out.data.String(), nil
}

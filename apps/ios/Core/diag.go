package main

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"strconv"
	"strings"
	"sync"
	"time"

	applog "github.com/xtls/xray-core/app/log"
	clog "github.com/xtls/xray-core/common/log"
)

const (
	diagRingCap   = 64
	diagLineLimit = 220
	lastErrLimit  = 1024
)

var (
	diagMu    sync.Mutex
	lastErr   string
	diagRing  [diagRingCap]string
	diagHead  int
	diagCount int
)

// Only fixed descriptions from this package may use this type.
type diagError string

func (e diagError) Error() string { return string(e) }

// Never forward third-party error text. It can contain credentials and endpoints.
func safeDiagError(err error) string {
	if e, ok := err.(diagError); ok {
		return string(e)
	}
	var dns *net.DNSError
	var syntax *json.SyntaxError
	var mismatch *json.UnmarshalTypeError
	var netErr net.Error
	switch {
	case err == nil:
		return ""
	case errors.Is(err, context.Canceled):
		return "cancelled"
	case errors.Is(err, context.DeadlineExceeded):
		return "timeout"
	case errors.Is(err, io.ErrUnexpectedEOF), errors.Is(err, io.EOF):
		return "truncated input"
	case errors.As(err, &syntax):
		return "invalid JSON at byte " + strconv.FormatInt(syntax.Offset, 10)
	case errors.As(err, &mismatch):
		return "JSON type mismatch at byte " + strconv.FormatInt(mismatch.Offset, 10)
	case errors.As(err, &dns):
		if dns.IsNotFound {
			return "DNS name not found"
		}
		if dns.Timeout() {
			return "DNS timeout"
		}
		return "DNS failure"
	case errors.As(err, &netErr):
		if netErr.Timeout() {
			return "network timeout"
		}
		return "network failure"
	default:
		return "core error"
	}
}

var diagReplacer = strings.NewReplacer("\r", " ", "\n", " ", "\t", " ")

func sanitizeDiag(s string, maxLen int) string {
	if maxLen <= 0 {
		return ""
	}
	s = strings.TrimSpace(s)
	if len(s) <= maxLen {
		return diagReplacer.Replace(s)
	}
	if maxLen <= 3 {
		return "..."[:maxLen]
	}
	cut := maxLen - 3
	for cut > 0 && (s[cut]&0xC0) == 0x80 {
		cut--
	}
	return diagReplacer.Replace(s[:cut]) + "..."
}

func clearLastError() {
	diagMu.Lock()
	lastErr = ""
	diagMu.Unlock()
}

func recordDiagError(stage string, err error) {
	msg := stage + safeDiagError(err)
	setLastErrorText(msg)
	appendDiag(msg)
}

func setLastErrorText(msg string) {
	clean := sanitizeDiag(msg, lastErrLimit)
	diagMu.Lock()
	lastErr = clean
	diagMu.Unlock()
}

func getLastError() string {
	diagMu.Lock()
	s := lastErr
	diagMu.Unlock()
	return s
}

func appendDiag(msg string) {
	clean := sanitizeDiag(msg, diagLineLimit)
	if clean == "" {
		return
	}
	line := time.Now().UTC().Format("15:04:05.000") + " " + clean
	diagMu.Lock()
	diagRing[diagHead] = line
	diagHead = (diagHead + 1) % diagRingCap
	if diagCount < diagRingCap {
		diagCount++
	}
	diagMu.Unlock()
}

func recentDiagText() string {
	diagMu.Lock()
	defer diagMu.Unlock()
	if diagCount == 0 {
		return ""
	}
	var b strings.Builder
	b.Grow(diagCount * (diagLineLimit + 14))
	start := (diagHead - diagCount + diagRingCap) % diagRingCap
	for i := 0; i < diagCount; i++ {
		if i > 0 {
			b.WriteByte('\n')
		}
		b.WriteString(diagRing[(start+i)%diagRingCap])
	}
	return b.String()
}

func clearDiag() {
	diagMu.Lock()
	for i := range diagRing {
		diagRing[i] = ""
	}
	diagHead = 0
	diagCount = 0
	diagMu.Unlock()
}

type diagLogHandler struct{}

func (diagLogHandler) Handle(msg clog.Message) {
	if msg == nil {
		return
	}
	switch m := msg.(type) {
	case *clog.GeneralMessage:
		if m == nil || m.Severity > clog.Severity_Warning {
			return
		}
		if m.Severity == clog.Severity_Warning {
			appendDiag("xray warning")
		} else {
			appendDiag("xray error")
		}
	default:
		// Ignore high-volume access/DNS request messages inside 50 MiB iOS NE.
	}
}

func (diagLogHandler) Severity() clog.Severity {
	return clog.Severity_Warning
}

func (diagLogHandler) Close() error { return nil }

func init() {
	// Capture Xray warnings & errors into our bounded in-memory ring buffer with zero goroutines.
	_ = applog.RegisterHandlerCreator(applog.LogType_Console, func(applog.LogType, applog.HandlerCreatorOptions) (clog.Handler, error) {
		return diagLogHandler{}, nil
	})
	clog.RegisterHandler(diagLogHandler{})
}

package main

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	applog "github.com/xtls/xray-core/app/log"
	clog "github.com/xtls/xray-core/common/log"
)

const (
	diagRingCap   = 200
	tunnelRingCap = 80
	diagLineLimit = 320
	lastErrLimit  = 1024
)

var (
	diagReplacer = strings.NewReplacer("\r", " ", "\n", " ", "\t", " ")
	diagMu       sync.Mutex
	lastErr      string
	diagRing     [diagRingCap]string
	diagHead     int
	diagCount    int

	tunnelRing  [tunnelRingCap]string
	tunnelHead  int
	tunnelCount int

	verboseUntil atomic.Int64
	verboseSample atomic.Int64
)

func setCoreVerbose(enabled bool) {
	var until int64
	if enabled {
		until = time.Now().Add(10 * time.Minute).Unix()
	}
	verboseUntil.Store(until)
}

func isCoreVerbose() bool {
	until := verboseUntil.Load()
	return until != 0 && time.Now().Unix() < until
}

// Do not format raw access records or DNS names, even in a diagnostic session.
func sampleEvent(kind string) {
	if !isCoreVerbose() {
		return
	}
	now := time.Now().Unix()
	if verboseSample.Swap(now) != now {
		appendDiag(kind)
	}
}

func errorCategory(err error) string {
	var dns *net.DNSError
	var syntax *json.SyntaxError
	var network net.Error
	switch {
	case errors.Is(err, context.Canceled):
		return "cancelled"
	case errors.Is(err, context.DeadlineExceeded):
		return "timeout"
	case errors.As(err, &syntax):
		return "invalid JSON at byte " + strconv.FormatInt(syntax.Offset, 10)
	case errors.As(err, &dns):
		return "DNS resolution failed"
	case errors.As(err, &network):
		return "network failure"
	default:
		return "core operation failed"
	}
}

func sanitizeDiag(s string, maxLen int) string {
	if maxLen <= 0 {
		return ""
	}
	s = strings.TrimSpace(diagReplacer.Replace(s))
	if len(s) <= maxLen {
		return strings.Clone(s)
	}
	if maxLen <= 3 {
		cut := maxLen
		for cut > 0 && (s[cut]&0xC0) == 0x80 {
			cut--
		}
		return s[:cut]
	}
	cut := maxLen - 3
	for cut > 0 && (s[cut]&0xC0) == 0x80 {
		cut--
	}
	return s[:cut] + "..."
}

func clearLastError() {
	diagMu.Lock()
	lastErr = ""
	diagMu.Unlock()
}

func setLastError(err error) {
	if err == nil {
		clearLastError()
		return
	}
	setLastErrorText(errorCategory(err))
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

func appendTunnelEvent(msg string) {
	clean := sanitizeDiag(msg, diagLineLimit)
	if clean == "" {
		return
	}
	diagMu.Lock()
	tunnelRing[tunnelHead] = clean
	tunnelHead = (tunnelHead + 1) % tunnelRingCap
	if tunnelCount < tunnelRingCap {
		tunnelCount++
	}
	diagMu.Unlock()
}

func clearTunnelEvents() {
	diagMu.Lock()
	for i := range tunnelRing {
		tunnelRing[i] = ""
	}
	tunnelHead = 0
	tunnelCount = 0
	diagMu.Unlock()
}

func combinedDiagnosticLines() []string {
	diagMu.Lock()
	defer diagMu.Unlock()
	total := tunnelCount + diagCount
	if total == 0 {
		return []string{}
	}
	out := make([]string, 0, total+1)
	if tunnelCount > 0 {
		start := (tunnelHead - tunnelCount + tunnelRingCap) % tunnelRingCap
		for i := 0; i < tunnelCount; i++ {
			out = append(out, tunnelRing[(start+i)%tunnelRingCap])
		}
	}
	if diagCount > 0 {
		out = append(out, "--- Core (Xray/AWG) ---")
		start := (diagHead - diagCount + diagRingCap) % diagRingCap
		for i := 0; i < diagCount; i++ {
			out = append(out, diagRing[(start+i)%diagRingCap])
		}
	}
	return out
}

func recentDiagText() string {
	diagMu.Lock()
	defer diagMu.Unlock()
	if diagCount == 0 {
		return ""
	}
	var b strings.Builder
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
	limit := clog.Severity_Warning
	if isCoreVerbose() {
		limit = clog.Severity_Info
	}
	switch m := msg.(type) {
	case *clog.GeneralMessage:
		if m == nil || m.Severity > limit {
			return
		}
		if m.Severity > clog.Severity_Warning {
			sampleEvent("xray info")
		} else {
			appendDiag("xray severity=" + strconv.Itoa(int(m.Severity)))
		}
	case *clog.AccessMessage:
		sampleEvent("xray access")
	case *clog.DNSLog:
		sampleEvent("xray dns")
	}
}

func (diagLogHandler) Severity() clog.Severity {
	if isCoreVerbose() {
		return clog.Severity_Info
	}
	return clog.Severity_Warning
}

func (diagLogHandler) Close() error { return nil }

func init() {
	// Capture Xray warnings/errors (and info when verbose mode is active) into our bounded ring buffer.
	_ = applog.RegisterHandlerCreator(applog.LogType_Console, func(applog.LogType, applog.HandlerCreatorOptions) (clog.Handler, error) {
		return diagLogHandler{}, nil
	})
	clog.RegisterHandler(diagLogHandler{})
}

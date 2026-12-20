package main

import (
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

	coreVerbose atomic.Bool
)

func setCoreVerbose(v bool) {
	prev := coreVerbose.Swap(v)
	if prev != v {
		if v {
			appendDiag("log level -> info (verbose)")
		} else {
			appendDiag("log level -> warning")
		}
	}
}

func isCoreVerbose() bool {
	return coreVerbose.Load()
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
	setLastErrorText(err.Error())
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
	if a := archive.Load(); a != nil {
		a.add("core " + eventKind(clean))
	}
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
	if coreVerbose.Load() {
		limit = clog.Severity_Info
	}
	switch m := msg.(type) {
	case *clog.GeneralMessage:
		if m == nil || m.Severity > limit {
			return
		}
		appendDiag(m.String())
	case *clog.AccessMessage:
		if m != nil && coreVerbose.Load() {
			safe := *m
			safe.Email, safe.Reason = "", nil
			appendDiag(safe.String())
		}
	case *clog.DNSLog:
		if m != nil && coreVerbose.Load() {
			appendDiag(m.String())
		}
	}
}

func (diagLogHandler) Severity() clog.Severity {
	if coreVerbose.Load() {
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

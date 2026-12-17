package main

import (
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
	diagReplacer = strings.NewReplacer("\r", " ", "\n", " ", "\t", " ")
	diagMu       sync.Mutex
	lastErr      string
	diagRing     [diagRingCap]string
	diagHead     int
	diagCount    int
)

func sanitizeDiag(s string, maxLen int) string {
	if maxLen <= 0 {
		return ""
	}
	s = strings.TrimSpace(diagReplacer.Replace(s))
	if len(s) <= maxLen {
		return s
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
		appendDiag(m.String())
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

package main

import (
	"bytes"
	"context"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/xtls/xray-core/app/observatory"
	"github.com/xtls/xray-core/app/observatory/burst"
	"github.com/xtls/xray-core/common/mobileevents"
	xnet "github.com/xtls/xray-core/common/net"
	"github.com/xtls/xray-core/core"
	"github.com/xtls/xray-core/features/outbound"
	"github.com/xtls/xray-core/features/routing"
	"github.com/xtls/xray-core/proxy/tun"
	"github.com/xtls/xray-core/transport"
	"github.com/xtls/xray-core/transport/internet/splithttp"
	"github.com/xtls/xray-core/transport/internet/splithttp/streamh2"
	"github.com/xtls/xray-core/transport/internet/tagged"
)

func historyAppend(t *testing.T, s *eventFiles, at time.Time, text string) {
	t.Helper()
	if err := s.append(at, text); err != nil {
		t.Fatal(err)
	}
}

func historyFinish(t *testing.T, s *eventFiles) {
	t.Helper()
	if err := s.finishPage(); err != nil {
		t.Fatal(err)
	}
}

func historyPage(t *testing.T, s *eventFiles, cursor uint64, want string) uint64 {
	t.Helper()
	page, err := s.page(cursor)
	if err != nil {
		t.Fatal(err)
	}
	header, body, ok := bytes.Cut(page, []byte("\n"))
	next, err := strconv.ParseUint(string(header), 10, 64)
	if !ok || err != nil || string(body) != want || (cursor != 0 && next >= cursor) {
		t.Fatalf("page before %d = %q, want body %q", cursor, page, want)
	}
	return next
}

func historyLine(at time.Time, text string) string {
	return at.UTC().Format(logStamp) + " " + text + "\n"
}

func TestMobileHistoryDiskLimit(t *testing.T) {
	// Include the temporary boundary page during an atomic clear.
	if pageSize > 64<<10 || (pageCount+1)*pageSize > 30_000_000 {
		t.Fatal("extension archive exceeds its allocation")
	}
	s := eventFiles{dir: t.TempDir()}
	at := time.Now().Add(-time.Hour)
	line := strings.Repeat("x", 1024)
	for _, invalid := range []string{line + "x", "first\nsecond", "first\rsecond"} {
		if s.append(at, invalid) == nil {
			t.Fatal("accepted oversized or multiline event")
		}
	}
	// Force one real size rollover, then seal short pages to test eviction
	// without writing another 30 MB on each race-test pass.
	for range pageSize/(len(line)+26) + 1 {
		historyAppend(t, &s, at, line)
	}
	historyFinish(t, &s)
	if len(s.pages) != 2 {
		t.Fatal("pending bytes did not count toward the page size")
	}
	first := s.path(s.pages[0])
	if info, err := os.Stat(first); err != nil || info.Size() > pageSize {
		t.Fatalf("invalid first page: %v %v", info, err)
	}
	for i := 2; i <= pageCount; i++ {
		historyAppend(t, &s, at.Add(time.Duration(i)*time.Millisecond), "event")
		historyFinish(t, &s)
	}
	files, err := os.ReadDir(s.dir)
	if err != nil || len(files) != pageCount || len(s.pages) != pageCount {
		t.Fatalf("page limit: files=%d index=%d err=%v", len(files), len(s.pages), err)
	}
	if _, err := os.Stat(first); !os.IsNotExist(err) {
		t.Fatalf("oldest page survived: %v", err)
	}
	for _, f := range files {
		info, err := f.Info()
		if err != nil || info.Size() > pageSize || info.Mode().Perm()&0077 != 0 {
			t.Fatalf("bad page size or permissions: %v %v", info, err)
		}
	}
}

func TestMobileHistoryExpiry(t *testing.T) {
	s := eventFiles{dir: t.TempDir()}
	now := time.Now().UTC()
	old, fresh := now.Add(-24*time.Hour-time.Minute), now.Add(-24*time.Hour+time.Minute)
	historyAppend(t, &s, old.Add(-11*time.Minute), "expired page")
	oldPath := s.path(s.pages[0])
	historyAppend(t, &s, old, "expired")
	historyAppend(t, &s, fresh, "retained")
	historyFinish(t, &s)
	if len(s.pages) != 2 {
		t.Fatal("expected a wholly expired page and a mixed-age boundary page")
	}
	if historyPage(t, &s, 0, historyLine(fresh, "retained")) != 0 {
		t.Fatal("expiry left another page")
	}
	if _, err := os.Stat(oldPath); !os.IsNotExist(err) {
		t.Fatalf("expired page retained on disk: %v", err)
	}
}

func TestMobileHistoryRestartAfterPartialLine(t *testing.T) {
	s := eventFiles{dir: t.TempDir()}
	first := time.Now().UTC().Add(-20 * time.Minute)
	second := first.Add(time.Second)
	third := second.Add(11 * time.Minute)
	historyAppend(t, &s, first, "first")
	historyAppend(t, &s, second, "second")
	historyAppend(t, &s, third, "third")
	historyFinish(t, &s)
	if len(s.pages) != 2 {
		t.Fatal("age rollover failed")
	}
	file, err := os.OpenFile(s.path(s.last), os.O_APPEND|os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	_, err = file.WriteString("truncated")
	if closeErr := file.Close(); err != nil || closeErr != nil {
		t.Fatalf("simulate interrupted write: %v %v", err, closeErr)
	}
	unfinished := filepath.Join(s.dir, ".prune")
	if err := os.WriteFile(unfinished, []byte("partial boundary rewrite"), 0600); err != nil {
		t.Fatal(err)
	}
	recovered := eventFiles{dir: s.dir}
	if err := recovered.load(); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(unfinished); !os.IsNotExist(err) {
		t.Fatalf("unfinished rewrite survived startup: %v", err)
	}
	// Even a restart in the same clock tick must create a distinct page.
	historyAppend(t, &recovered, third, "new")
	historyFinish(t, &recovered)
	cursor := historyPage(t, &recovered, 0, historyLine(third, "new"))
	if cursor == 0 || cursor <= s.last {
		t.Fatal("reused an interrupted page")
	}
	cursor = historyPage(t, &recovered, cursor, historyLine(third, "third"))
	if cursor == 0 || historyPage(t, &recovered, cursor, historyLine(second, "second")+historyLine(first, "first")) != 0 {
		t.Fatal("invalid last page")
	}
}

func TestMobileHistoryClearTo(t *testing.T) {
	dir := t.TempDir()
	a := &eventArchive{queue: make(chan archiveCommand, 8)}
	previous := archive.Swap(a)
	defer archive.Store(previous)
	go a.run(dir)
	cut := time.Now().UTC().Add(-time.Minute).Truncate(time.Millisecond)
	fresh := cut.Add(time.Millisecond)
	for _, cmd := range []archiveCommand{
		{at: cut.Add(-12 * time.Minute), text: "old page"},
		{at: cut.Add(-time.Second), text: "before"},
		{at: cut.Add(999 * time.Microsecond), text: "inclusive"},
		{at: fresh, text: "fresh"},
	} {
		a.queue <- cmd
	}
	for _, invalid := range []string{"0", "-1", "../x", "9223372036854775807"} {
		if historyReply('c', invalid) != nil {
			t.Errorf("accepted clearTo %q", invalid)
		}
	}
	if got := historyReply('c', strconv.FormatInt(cut.UnixMilli(), 10)); string(got) != "ok" {
		t.Errorf("clearTo reply %q", got)
	}
	later := fresh.Add(time.Second)
	a.queue <- archiveCommand{at: later, text: "later"}
	if got := a.request('x', 0); string(got) != "ok" {
		t.Fatalf("archive shutdown: %q", got)
	}
	s := eventFiles{dir: dir}
	if err := s.load(); err != nil {
		t.Fatal(err)
	}
	// A clear can seal or replace its boundary page. Verify the persisted
	// event sequence without assuming a particular split between the pages.
	var body []byte
	var cursor uint64
	for i := 0; i <= len(s.pages); i++ {
		page, err := s.page(cursor)
		if err != nil {
			t.Fatal(err)
		}
		key, data, _ := bytes.Cut(page, []byte("\n"))
		body = append(body, data...)
		cursor, err = strconv.ParseUint(string(key), 10, 64)
		if err != nil {
			t.Fatal(err)
		}
		if cursor == 0 {
			break
		}
	}
	if want := historyLine(later, "later") + historyLine(fresh, "fresh"); cursor != 0 || string(body) != want {
		t.Fatalf("clearTo lost a fresh record or kept a deleted one: %q want %q", body, want)
	}
}

func TestMobileHistoryEventKind(t *testing.T) {
	for input, want := range map[string]string{
		"net down 192.0.2.1": "net down",
		"start failed https://example.invalid/path?secret=private": "start failed",
		"XHTTP tcp:example.invalid:443 i/o timeout":                "i/o timeout",
		"user@example.invalid connection reset by peer":            "connection reset",
		"https://example.invalid/path?secret=private":              "event",
		"vless://private@example.invalid:443\nprivate":             "event",
	} {
		if got := eventKind(input); got != want {
			t.Errorf("unsafe or unexpected event kind %q, want %q", got, want)
		}
	}
}

type historyOutbounds struct{ outbound.Manager }

func (historyOutbounds) Type() any                     { return outbound.ManagerType() }
func (historyOutbounds) Select(tags []string) []string { return tags }

type historyDialer struct{ routing.Dispatcher }

func (historyDialer) Type() any { return routing.DispatcherType() }

// Use the real tagged dialer, failing both XHTTP open paths before any network I/O.
func (historyDialer) Dispatch(ctx context.Context, _ xnet.Destination) (*transport.Link, error) {
	var pool streamh2.Pool
	_, _ = pool.Open(ctx, nil, streamh2.Duplex, nil)
	var client splithttp.DefaultDialerClient
	_, _, _, _ = client.OpenStream(ctx, "http://private.invalid/%zz", "", nil, false)
	return nil, net.ErrClosed
}

func TestMobileHistoryConnectSource(t *testing.T) {
	const url = "https://private.invalid/probe?key=private"
	tags := []string{"private-tag"}
	a := &eventArchive{queue: make(chan archiveCommand, 8)}
	previous := archive.Swap(a)
	defer archive.Store(previous)
	check := func(source string) {
		t.Helper()
		for range 2 {
			select {
			case item := <-a.queue:
				if !strings.HasPrefix(item.text, "wait stage=xhttp.connect elapsedMs=") ||
					!strings.HasSuffix(item.text, " code=-1 source="+source) || strings.Contains(item.text, "private") {
					t.Fatalf("unexpected connect event %q, want %s", item.text, source)
				}
			case <-time.After(2 * time.Second):
				t.Fatal("missing connect event", source)
			}
		}
	}

	instance := new(core.Instance)
	dialer := historyDialer{}
	if err := instance.AddFeature(historyOutbounds{}); err != nil {
		t.Fatal(err)
	}
	if err := instance.AddFeature(dialer); err != nil {
		t.Fatal(err)
	}
	ctx := context.WithValue(t.Context(), core.XrayKey(1), instance)
	observer, err := observatory.New(ctx, &observatory.Config{SubjectSelector: tags, ProbeUrl: url})
	if err != nil {
		t.Fatal(err)
	}
	defer observer.Close()
	if err := observer.Start(); err != nil {
		t.Fatal(err)
	}
	check("observatory")
	// The same tag and destination alone must never qualify as a probe.
	_, _ = tagged.Dialer(ctx, dialer, xnet.TCPDestination(xnet.DomainAddress("private.invalid"), 443), tags[0])
	check("other")
	ping := burst.NewHealthPing(ctx, dialer, &burst.HealthPingConfig{Destination: url})
	defer ping.StopScheduler()
	if err := ping.Check(tags); err != nil {
		t.Fatal(err)
	}
	check("observatory")
}

func TestMobileHistoryQueue(t *testing.T) {
	a := &eventArchive{queue: make(chan archiveCommand, 1)}
	a.add("accepted")
	done := make(chan struct{})
	go func() {
		for range 50 {
			a.add("discarded")
		}
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("producer blocked behind a full queue")
	}
	if n := a.missed.Load(); n != 50 {
		t.Fatalf("missed=%d", n)
	}
	go a.run(t.TempDir())
	defer a.request('x', 0)
	for range 2 {
		page := string(a.request('r', 0))
		if a.missed.Load() != 0 || strings.Count(page, "archive missed=50\n") != 1 ||
			strings.Count(page, " accepted\n") != 1 || strings.Contains(page, "discarded") {
			t.Fatalf("bad queue recovery: %q", page)
		}
	}
}

// Model a full day at the existing two-second traffic cadence. Use a
// counter-only local packet port and synthetic times, never the device VPN.
func TestMobileHistoryActiveDay(t *testing.T) {
	raw, err := tun.NewTun(nil)
	if err != nil {
		t.Fatal(err)
	}
	defer raw.Close()
	a := &eventArchive{queue: make(chan archiveCommand, 1)}
	previous := archive.Swap(a)
	defer archive.Store(previous)
	start := mobileevents.PostBody.Start()
	recordTrafficHistory(30_851_856, -1)
	mobileevents.PostBody.End(start, 200)
	var line string
	select {
	case item := <-a.queue:
		line = item.text
	default:
		t.Fatal("missing traffic sample")
	}
	for _, field := range []string{"phys=30851856 ", "live=", "managed=", "goal=", "gc=", "assistMs=", "outFull=", "rto=", "dnsPending=", "postBodyPending=1 ", "goroutines=",
		"udpAdmissionDNS=0 ", "udpAdmissionOther=0 ", "udpQueueDNS=0 ", "udpQueueOther=0"} {
		if !strings.Contains(line, field) {
			t.Fatalf("no %q in %q", field, line)
		}
	}
	files := eventFiles{dir: t.TempDir()}
	now := time.Now().Add(-1 * time.Second)
	const count = 24 * 60 * 60 / 2
	for i := count - 1; i >= 0; i-- {
		historyAppend(t, &files, now.Add(-time.Duration(i)*2*time.Second), line)
	}
	historyFinish(t, &files)
	rows, size := 0, 0
	var cursor uint64
	for {
		page, err := files.page(cursor)
		if err != nil {
			t.Fatal(err)
		}
		next, body, ok := bytes.Cut(page, []byte{'\n'})
		if !ok || len(body) > pageSize {
			t.Fatal("invalid export page")
		}
		size += len(body)
		rows += bytes.Count(body, []byte{'\n'})
		cursor, err = strconv.ParseUint(string(next), 10, 64)
		if err != nil {
			t.Fatal(err)
		}
		if cursor == 0 {
			break
		}
	}
	// A slow test runner can cross the expiry boundary while reading.
	if rows < count-int(time.Since(now).Seconds()/2)-1 || rows > count || size > 30_000_000 {
		t.Fatalf("retention count=%d size=%d", rows, size)
	}
	t.Logf("%d synthetic samples, %d pages, %d bytes", rows, len(files.pages), size)
}

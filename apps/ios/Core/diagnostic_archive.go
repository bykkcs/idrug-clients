package main

/*
#include <stdint.h>
typedef int (*DrugPruneCheckpoints)(uint64_t);
static inline int drugPrune(DrugPruneCheckpoints prune, uint64_t ms) { return prune(ms); }
*/
import "C"

import (
	"bytes"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"time"
	"unsafe"

	"github.com/xtls/xray-core/common/mobileevents"
	"github.com/xtls/xray-core/proxy/tun"
)

// Only allow-listed technical events enter this store. The app and extension
// have separate containers. The app reserves 2 MB, the extension 30 MB.
// A reader obtains one immutable page per IPC call. No path comes from IPC.
const (
	pageSize  = 64 << 10
	pageCount = 30_000_000/pageSize - 1 // include an atomic boundary-page replacement
	pageAge   = 24 * time.Hour
	logStamp  = "2006-01-02T15:04:05.000Z"
)

type archiveCommand struct {
	at     time.Time
	text   string
	cursor uint64
	action byte
	reply  chan []byte
}

type eventArchive struct {
	queue            chan archiveCommand
	missed           atomic.Uint64
	pruneCheckpoints func(uint64) bool
}

var archive atomic.Pointer[eventArchive]

func init() {
	mobileevents.H2 = func(event mobileevents.H2Event, socket uint64, pending, unread, scratch int, elapsedMs int64) {
		a := archive.Load()
		if a == nil {
			return
		}
		names := [...]string{"open", "response", "rotate", "probe", "expire", "probeAck"}
		if int(event) < len(names) {
			a.add(fmt.Sprintf("h2 event=%s socket=%d pending=%d unread=%d frameBytes=%d elapsedMs=%d",
				names[event], socket, pending, unread, scratch, elapsedMs))
		}
	}
	mobileevents.Record = func(stage mobileevents.Stage, elapsed int64, code int, observatory bool) {
		a := archive.Load()
		if a == nil {
			return
		}
		names := [...]string{"dns", "xhttp.connect", "xhttp.headers", "xhttp.postHeaders", "xhttp.postBody"}
		if int(stage) < len(names) {
			var source string
			if stage == mobileevents.Connect {
				source = " source=other"
				if observatory {
					source = " source=observatory"
				}
			}
			a.add(fmt.Sprintf("wait stage=%s elapsedMs=%d code=%d%s", names[stage], elapsed, code, source))
		}
	}
}

// One owner for disk state, with a bounded nonblocking producer queue.
// Neither the TCP path nor the control queue waits on disk for an event.
func (a *eventArchive) add(line string) {
	if a == nil {
		return
	}
	select {
	case a.queue <- archiveCommand{at: time.Now(), text: line}:
	default:
		a.missed.Add(1)
	}
}

func (a *eventArchive) request(action byte, cursor uint64) []byte {
	if a == nil {
		return nil
	}
	ch := make(chan []byte, 1)
	timer := time.NewTimer(350 * time.Millisecond)
	defer timer.Stop()
	select {
	case a.queue <- archiveCommand{action: action, cursor: cursor, reply: ch}:
	case <-timer.C:
		return nil
	}
	select {
	case reply := <-ch:
		return reply
	case <-timer.C:
		return nil
	}
}

type eventFiles struct {
	dir     string
	pages   []uint64
	last    uint64
	file    *os.File
	written int
	pending []byte
	oldest  uint64
}

func (s *eventFiles) path(id uint64) string {
	return filepath.Join(s.dir, strconv.FormatUint(id, 10)+".log")
}

func (s *eventFiles) load() error {
	// A process may have been terminated during an atomic expiry rewrite.
	if err := os.Remove(filepath.Join(s.dir, ".prune")); err != nil && !os.IsNotExist(err) {
		return err
	}
	// ReadDir sorts fixed-width Unix nanosecond filenames.
	list, err := os.ReadDir(s.dir)
	if err != nil {
		return err
	}
	for _, item := range list {
		name := item.Name()
		if !item.Type().IsRegular() || len(name) != 23 || !strings.HasSuffix(name, ".log") {
			continue
		}
		id, err := strconv.ParseUint(name[:19], 10, 63)
		if err != nil || name != filepath.Base(s.path(id)) {
			continue
		}
		s.pages = append(s.pages, id)
		s.last = max(s.last, id)
	}
	return nil
}

func (s *eventFiles) flush() error {
	if s.file == nil || len(s.pending) == 0 {
		return nil
	}
	n, err := s.file.Write(s.pending)
	s.written += n
	s.pending = s.pending[:0]
	return err
}
func (s *eventFiles) finishPage() error {
	if s.file == nil {
		return nil
	}
	err := s.flush()
	closeErr := s.file.Close()
	s.file = nil
	if err != nil {
		return err
	}
	return closeErr
}

// A clear command may be delivered after a reconnect, when the boundary
// page already contains newer events. Only that page needs a partial rewrite.
func (s *eventFiles) keepNewer(path string, through uint64) (bool, error) {
	info, err := os.Lstat(path)
	if err != nil || !info.Mode().IsRegular() || info.Size() > pageSize {
		return false, os.ErrInvalid
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return false, err
	}
	cut := time.Unix(0, int64(through)).UTC().AppendFormat(nil, logStamp)
	kept := data[:0]
	oldest := uint64(0)
	for line := range bytes.SplitAfterSeq(data, []byte{'\n'}) {
		if len(line) <= len(cut) || line[len(line)-1] != '\n' || bytes.Compare(line[:len(cut)], cut) <= 0 {
			continue
		}
		if oldest == 0 {
			stamp, err := time.Parse(logStamp, string(line[:len(cut)]))
			if err != nil {
				return false, err
			}
			oldest = uint64(stamp.UnixNano())
		}
		kept = append(kept, line...)
	}
	if len(kept) == 0 {
		return false, nil
	}
	if len(kept) != len(data) {
		temp := filepath.Join(s.dir, ".prune")
		if err := os.WriteFile(temp, kept, 0600); err != nil {
			return false, err
		}
		if err := os.Rename(temp, path); err != nil {
			return false, err
		}
	}
	s.oldest = oldest
	return true, nil
}

func (s *eventFiles) prune(through uint64, limit int) error {
	for len(s.pages) > 0 && (max(s.oldest, s.pages[0]) <= through || len(s.pages) > limit) {
		if len(s.pages) == 1 {
			if err := s.finishPage(); err != nil {
				return err
			}
		}
		if len(s.pages) <= limit && (len(s.pages) == 1 || s.pages[1] > through) &&
			through-s.pages[0] < uint64(10*time.Minute) {
			if keep, err := s.keepNewer(s.path(s.pages[0]), through); err != nil || keep {
				return err
			}
		}
		if err := os.Remove(s.path(s.pages[0])); err != nil && !os.IsNotExist(err) {
			return err
		}
		s.pages = s.pages[1:]
		s.oldest = 0
	}
	return nil
}

func (s *eventFiles) append(at time.Time, line string) error {
	// Rotate by both size and age so expiry never needs a full-file scan.
	if len(line) > 1024 || strings.ContainsAny(line, "\r\n") {
		return os.ErrInvalid
	}
	if s.file != nil && (s.written+len(s.pending)+len(line)+26 > pageSize ||
		at.UnixNano()-int64(s.last) >= int64(10*time.Minute)) {
		if err := s.finishPage(); err != nil {
			return err
		}
	}
	if s.file == nil {
		if err := s.prune(uint64(at.Add(-pageAge).UnixNano()), pageCount-1); err != nil {
			return err
		}
		key := max(uint64(at.UnixNano()), s.last+1)
		file, err := os.OpenFile(s.path(key), os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
		if err != nil {
			return err
		}
		s.last, s.file, s.written = key, file, 0
		s.pages = append(s.pages, key)
	}
	s.pending = at.UTC().AppendFormat(s.pending, logStamp)
	s.pending = append(s.pending, ' ')
	s.pending = append(s.pending, line...)
	s.pending = append(s.pending, '\n')
	if len(s.pending) >= 8192 {
		return s.flush()
	}
	return nil
}

func (s *eventFiles) page(before uint64) ([]byte, error) {
	if err := s.flush(); err != nil {
		return nil, err
	}
	if err := s.prune(uint64(time.Now().Add(-pageAge).UnixNano()), pageCount); err != nil {
		return nil, err
	}
	for i := len(s.pages) - 1; i >= 0; i-- {
		key := s.pages[i]
		if before != 0 && key >= before {
			continue
		}
		next := key
		if i == 0 {
			next = 0
		}
		path := s.path(key)
		info, err := os.Lstat(path)
		if err != nil || !info.Mode().IsRegular() || info.Size() > pageSize {
			return nil, os.ErrInvalid
		}
		data, err := os.ReadFile(path)
		if err != nil {
			return nil, err
		}
		// A killed process may leave one partial final line. Emit newest first.
		out := strconv.AppendUint(make([]byte, 0, len(data)+24), next, 10)
		out = append(out, '\n')
		for end := bytes.LastIndexByte(data, '\n'); end > 0; {
			start := bytes.LastIndexByte(data[:end], '\n')
			out = append(out, data[start+1:end+1]...)
			end = start
		}
		return out, nil
	}
	return []byte("0\n"), nil
}

func (a *eventArchive) run(dir string) {
	defer archive.CompareAndSwap(a, nil)
	s := eventFiles{dir: dir}
	if s.load() != nil {
		return
	}
	defer s.finishPage()
	var tick <-chan time.Time
	var timer *time.Timer
	defer func() {
		if timer != nil {
			timer.Stop()
		}
	}()
	for {
		select {
		case <-tick:
			tick = nil
			if s.flush() != nil {
				a.missed.Add(1)
			}
		case cmd := <-a.queue:
			if cmd.action == 'x' {
				_ = s.finishPage()
				cmd.reply <- []byte("ok")
				return
			}
			if cmd.action == 'c' {
				if a.pruneCheckpoints != nil && !a.pruneCheckpoints(cmd.cursor/1_000_000) {
					cmd.reply <- nil
					continue
				}
				if err := s.prune(cmd.cursor, pageCount); err != nil {
					cmd.reply <- nil
					continue
				}
				a.missed.Store(0)
				cmd.reply <- []byte("ok")
				continue
			}
			if n := a.missed.Swap(0); n != 0 {
				at := cmd.at
				if at.IsZero() {
					at = time.Now()
				}
				if s.append(at, fmt.Sprintf("archive missed=%d", n)) != nil {
					a.missed.Add(n)
				}
			}
			if cmd.action == 'r' {
				page, err := s.page(cmd.cursor)
				if err != nil || a.missed.Load() != 0 {
					page = nil
				}
				cmd.reply <- page
				continue
			}
			if cmd.action == 'f' {
				if s.flush() != nil {
					a.missed.Add(1)
				}
				continue
			}
			if s.append(cmd.at, cmd.text) != nil {
				a.missed.Add(1)
				continue
			}
			// A one-shot flush only while bytes are pending. No idle polling.
			if tick == nil && len(s.pending) > 0 {
				if timer == nil {
					timer = time.NewTimer(2 * time.Second)
				} else {
					timer.Reset(2 * time.Second)
				}
				tick = timer.C
			}
		}
	}
}

//export DrugOpenHistory
func DrugOpenHistory(directory *C.char, prune C.DrugPruneCheckpoints) {
	if directory == nil || archive.Load() != nil {
		return
	}
	dir := C.GoString(directory)
	if !filepath.IsAbs(dir) {
		return
	}
	a := &eventArchive{queue: make(chan archiveCommand, 256)}
	if prune != nil {
		a.pruneCheckpoints = func(ms uint64) bool { return C.drugPrune(prune, C.uint64_t(ms)) != 0 }
	}
	if archive.CompareAndSwap(nil, a) {
		go a.run(dir)
	}
}

func historyReply(operation byte, arg string) []byte {
	value, err := strconv.ParseUint(arg, 10, 63)
	if err != nil {
		return nil
	}
	switch operation {
	case 'r':
		return archive.Load().request('r', value)
	case 'c':
		// Inclusive Unix milliseconds, never a path or a raw log query.
		if value == 0 || value > uint64(time.Now().UnixMilli()+1000) {
			return nil
		}
		return archive.Load().request('c', (value+1)*1_000_000-1)
	}
	return nil
}

//export DrugHistoryPage
func DrugHistoryPage(action C.int, cursor C.uint64_t, buf unsafe.Pointer, size C.int) C.int {
	if buf == nil || size <= 0 || (action != 7 && action != 8) {
		return 0
	}
	op := byte('r')
	if action == 8 {
		op = 'c'
	}
	body := historyReply(op, strconv.FormatUint(uint64(cursor), 10))
	if len(body) > int(size) {
		return 0
	}
	return C.int(copy(unsafe.Slice((*byte)(buf), int(size)), body))
}

//export DrugRecordWriteRetry
func DrugRecordWriteRetry(epoch C.uint64_t, count C.int, failed C.int) {
	if uint64(epoch) != startGen.Load() {
		return
	}
	archive.Load().add(fmt.Sprintf("packetFlow retry packets=%d dropped=%d", int(count), int(failed)))
}

// This store never receives arbitrary Xray text, addresses, identities or URLs.
func eventKind(line string) string {
	for _, tag := range []string{"net up", "net down", "pressure off", "pressure L2", "stopped", "sleep", "wake", "wire started", "wire start failed", "wire prepare failed", "start aborted", "log level", "start failed"} {
		if strings.HasPrefix(line, tag) {
			return tag
		}
	}
	for _, tag := range []string{"context deadline exceeded", "context canceled", "i/o timeout", "timeout", "connection reset", "connection refused", "no route to host", "unexpected EOF", "broken pipe", "TLS handshake", "failed to dial", "failed to send upload", "failed to query", "failed to lookup", "failed to process", "failed to read", "failed to write", "failed to connect", "DNS", "XHTTP", "REALITY", "tcp:", "udp:"} {
		if strings.Contains(line, tag) {
			return tag
		}
	}
	return "event"
}

func recordTrafficHistory(physical uint64, action int) {
	a := archive.Load()
	if a == nil {
		return
	}
	s := coreStats()
	p := s.Perf
	if p == nil {
		a.add(fmt.Sprintf("sample phys=%d tx=%d rx=%d action=%d", physical, s.Sent, s.Received, action))
		return
	}
	var admissionDNS, admissionOther, queueDNS, queueOther uint64
	if port := tun.Active.Load(); port != nil {
		admissionDNS, admissionOther, queueDNS, queueOther = port.UDPRejections()
	}
	a.add(fmt.Sprintf("sample phys=%d live=%d managed=%d goal=%d limit=%d tx=%d rx=%d tcp=%d udp=%d "+
		"gc=%d forced=%d gcMs=%d assistMs=%d trims=%d trimUs=%d inFull=%d outFull=%d shortDrop=%d rto=%d action=%d "+
		"dnsPending=%d connectPending=%d headersPending=%d postHeadersPending=%d postBodyPending=%d alloc=%d goroutines=%d "+
		"udpAdmissionDNS=%d udpAdmissionOther=%d udpQueueDNS=%d udpQueueOther=%d",
		physical, p.LiveBytes, p.ManagedBytes, p.GoalBytes, p.LimitBytes, s.Sent, s.Received, s.TCP, s.UDP,
		p.GCCycles, p.GCForced, p.GCCPUMs, p.GCAssistMs, p.Trims, p.TrimUs, p.InFull, p.OutFull, p.ShortDrop, p.TCPTimeouts, action,
		mobileevents.DNS.Waiting(), mobileevents.Connect.Waiting(), mobileevents.Headers.Waiting(),
		mobileevents.Post.Waiting(), mobileevents.PostBody.Waiting(), p.AllocBytes, s.Goroutines,
		admissionDNS, admissionOther, queueDNS, queueOther))
}

//export DrugHistoryStage
func DrugHistoryStage(name *C.char, attempt C.int, physical C.uint64_t, code C.int) {
	if name == nil {
		return
	}
	stage := C.GoString(name)
	switch stage {
	case "start", "invalidConfig", "checksumFailed", "readFailed", "loaded", "coreStart", "coreFailed", "coreReady", "settingsStart", "settingsFailed", "ready", "memoryPressure", "memoryEmergency", "cancelled", "outputStopped", "stop":
		archive.Load().add(fmt.Sprintf("provider stage=%s attempt=%d phys=%d code=%d", stage, int(attempt), uint64(physical), int(code)))
	}
}

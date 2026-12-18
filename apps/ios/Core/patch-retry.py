"""Apply only to the pinned iOS copy of Xray, before compilation."""
from pathlib import Path
import shutil


def replace_exact(path_str, before, after, expected=1):
    path = Path(path_str)
    source = path.read_text(encoding="utf-8")
    count = source.count(before)
    if count != expected:
        raise SystemExit(f"Expected {expected} match(es) in {path}, found {count}:\n{before!r}")
    path.write_text(source.replace(before, after), encoding="utf-8")


# 1. Cancel dial backoff retries promptly on mobile path switches/shutdown.
shutil.copyfile(Path(__file__).with_name("mobile_retry.go"), "common/retry/mobile_retry.go")
for proto in ("vless", "vmess", "socks", "shadowsocks", "http", "trojan"):
    outbound = proto in ("vless", "vmess")
    path = Path("proxy", proto, "outbound/outbound.go" if outbound else "client.go")
    step = 200 if outbound else 100
    before = f"retry.ExponentialBackoff(5, {step}).On(func() error {{"
    after = f"retry.MobileDial(ctx, 5, {step}, func() error {{"
    replace_exact(path, before, after)


# 2. The pinned TUN stack closes TCP and bound sockets but not the full-cone
# handler. Wake blocked readers, reject late packets, and cancel dispatches.
def replace_once(name, before, after):
    replace_exact(Path("proxy/tun", name), before, after)


replace_once("udp_fullcone.go", "\tconn, found = u.udpConns[src]", """
	if u.udpConns == nil {
		data.Release()
		return
	}
	conn, found = u.udpConns[src]""")
replace_once("stack.go", "\ts.sockets = nil\n\ts.mu.Unlock()", """	s.sockets = nil
	s.mu.Unlock()
	if u := s.udp; u != nil {
		u.Lock()
		flows := u.udpConns
		u.udpConns = nil
		u.Unlock()
		for _, flow := range flows {
			flow.queue.close()
		}
	}""")
replace_once("handler.go", "type Handler struct {",
             "type Handler struct {\n\tstopFlows context.CancelFunc")
replace_once("handler.go", "t.ctx = core.ToBackgroundDetachedContext(ctx)",
             "t.ctx, t.stopFlows = context.WithCancel(core.ToBackgroundDetachedContext(ctx))")
replace_once("handler.go", "func (t *Handler) Close() error {", """func (t *Handler) Close() error {
	if t.stopFlows != nil {
		t.stopFlows()
	}""")

# 3. Hook in-band TUN IPC (198.18.0.10:<port>) directly before Xray routing/dispatch.
replace_once("handler.go", "\tsource := net.DestinationFromAddr(conn.RemoteAddr())\n", """\tsource := net.DestinationFromAddr(conn.RemoteAddr())
	if tryHandleMobileIPC(conn, source, destination) {
		return
	}
""")

# 4. Charge UDP buffers until consumed and enforce mobileMaxUDPFlows ceiling.
replace_once("udp_fullcone.go", "if q.closed || len(q.items) >= q.limit {",
             "if q.closed || len(q.items) >= q.limit || !reserveUDP(b.Cap(), len(q.items) == 0) {")
replace_once("udp_fullcone.go", "b := q.items[0]", "b := q.items[0]\n\t\t\treleaseUDP(b.Cap())")
replace_once("udp_fullcone.go", """\t\tconn = &udpConn{handler: u, queue: newPacketQueue(udpQueueLimit), src: src, dst: dst}
		u.udpConns[src] = conn

		go u.handleConnection(conn, dst)""", """\t\tisDNS := dst.Port == 53
		if !reserveUDPHandler(isDNS) {
			data.Release()
			return
		}
		conn = &udpConn{handler: u, queue: newPacketQueue(udpQueueLimit), src: src, dst: dst}
		conn.trackDNS(data, len(u.udpConns))
		if !conn.queue.push(data) {
			releaseUDPHandler(isDNS)
			data.Release()
			return
		}
		u.udpConns[src] = conn
		go func() {
			defer releaseUDPHandler(isDNS)
			u.handleConnection(conn, dst)
		}()
		return""")
replace_once("udp_fullcone.go", "conn.queue.close()", "conn.queue.discard()")
replace_once("stack.go", "flow.queue.close()", "flow.queue.discard()")
replace_once("stack.go", "u.queue.close()\n\t}", "u.queue.discard()\n\t}")
replace_once("stack.go", "u.queue.close()\n\treturn nil", "u.queue.discard()\n\treturn nil")
for source in ("udp_mobile.go", "udp_budget_test.go", "udp_admission_test.go", "tcp_load_test.go"):
    shutil.copyfile(Path(__file__).with_name(source), Path("proxy/tun", source))

# 5. Retire one-shot DNS flows above the tiny hot set immediately on reply.
replace_once("udp_fullcone.go", '"sync"', '"sync"\n\t"sync/atomic"')
replace_once("udp_fullcone.go", "type udpConn struct {",
             "type udpConn struct {\n\tsingleDNS atomic.Uint32")
replace_once("udp_fullcone.go", "if found {\n\t\tif !conn.queue.push(data)",
             "if found {\n\t\tif dst.Port == 53 || conn.dst.Port == 53 { conn.singleDNS.Store(0) }\n\t\tif !conn.queue.push(data)")
replace_once("udp_fullcone.go", "// queue the packet for the reader",
             "conn.singleDNS.Store(0)\n\t// queue the packet for the reader")
replace_once("udp_fullcone.go", "err := c.handler.writePacket(b.Bytes(), dst, c.src)",
             "err := c.handler.writePacket(b.Bytes(), dst, c.src)\n\t\tif err == nil && dst.Port == 53 { c.retireAnsweredDNS(b.Bytes()) }")
replace_once("udp_fullcone.go", "\treturn len(p), nil", "\tc.retireAnsweredDNS(p)\n\treturn len(p), nil")

# 6. Bound lightweight TUN TCP window (local utun RTT < 1ms: 32 KiB supports 250+ Mbps/flow
# while cutting per-connection buffered RAM 8x from 512 KiB -> 64 KiB bidirectional),
# cap half-open SYN handshakes, and enforce mobileTCPCap() admission control.
replace_once("tcp_lightweight.go", "\ttcpWindow = 256 << 10", "\ttcpWindow = 32 << 10")
replace_once("tcp_lightweight.go", "\ttcpHeld = 1024", "\ttcpHeld = 128")
replace_once("tcp_lightweight.go", "\ttcpOpening = 65535", "\ttcpOpening = 64")
replace_once("tcp_lightweight.go", "\ttcpGiveUpTicks    = 4 * tcpMinuteTicks", "\ttcpGiveUpTicks    = 450")
replace_once("tcp_lightweight.go", "\ttcpLinger = 30 * time.Second", "\ttcpLinger = 5 * time.Second")
replace_once("stack.go", """\tif s.opening.Load() >= tcpOpening {
\t\treturn
\t}
\tc = newTCPConn(s, f)
\tc.synchronize(seg)
\ts.mu.Lock()
\tif s.closed {
\t\ts.mu.Unlock()
\t\treturn
\t}
\ts.conns[f] = c
\ts.mu.Unlock()
\ts.opening.Add(1)
\tc.mu.Lock()""", """\tipc := isMobileIPCAddr(f.dst)
\tif !ipc && (s.opening.Load() >= tcpOpening || int(activeTCPFlows.Load()) >= mobileTCPCap()) {
\t\ts.refuse(f, seg)
\t\treturn
\t}
\tc = newTCPConn(s, f)
\tc.synchronize(seg)
\ts.mu.Lock()
\tif s.closed {
\t\ts.mu.Unlock()
\t\treturn
\t}
\tif s.conns[f] != nil {
\t\ts.mu.Unlock()
\t\treturn
\t}
\tif (!ipc && s.opening.Load() >= tcpOpening) || !reserveMobileTCP(ipc) {
\t\ts.mu.Unlock()
\t\ts.refuse(f, seg)
\t\treturn
\t}
\t// Lock the unpublished connection before exposing it to Close or RST.
\tc.mu.Lock()
\tc.mobileRefs = 1
\ts.opening.Add(1)
\ts.conns[f] = c
\ts.mu.Unlock()""")
# Only inbound flows own a slot. An RST may remove the connection before
# its dispatch returns, or a FIN may outlive the dispatch. Account for both.
replace_once("tcp_lightweight.go", "\testablished bool", "\testablished bool\n\tmobileRefs uint8")
replace_once("tcp_lightweight.go", "\t\tgo c.stack.handle(c, c.dst)",
             "\t\tc.mobileRefs++\n\t\tgo c.handleMobileTCP()")
replace_once("tcp_lightweight.go", "\tc.stack.remove(c)", "\tc.stack.remove(c)\n\tc.releaseMobileTCP()")
replace_once("tcp_lightweight.go", """\t\tc.sndQueue[0].Release()
\t\tc.sndQueue[0] = nil
\t\tc.sndQueue = c.sndQueue[1:]
\t\tc.sndBase = end
\t}""", """\t\tc.sndQueue[0].Release()
\t\tc.sndQueue[0] = nil
\t\tc.sndQueue = c.sndQueue[1:]
\t\tc.sndBase = end
\t}
\tif len(c.sndQueue) == 0 {
\t\tc.sndQueue = nil
\t}""")
replace_once("tcp_lightweight.go", """\t\th.data.Release()
\t\tc.rcvHeld = c.rcvHeld[1:]
\t}""", """\t\th.data.Release()
\t\tc.rcvHeld = c.rcvHeld[1:]
\t}
\tif len(c.rcvHeld) == 0 {
\t\tc.rcvHeld = nil
\t}""")

# 7. On POSIX a nonblocking read waits in the poller BEFORE allocating buffers,
# including when alloc.Current() == 1 (fresh/idle direct TCP sockets).
replace_exact("common/buf/readv_reader.go", """\tbs := r.alloc.Alloc()

\tr.mr.Init(bs)
\tvar nBytes int32
\terr := r.rawConn.Read(func(fd uintptr) bool {
\t\tn := r.mr.Read(fd)
\t\tif n < 0 {
\t\t\treturn false
\t\t}

\t\tnBytes = n
\t\treturn true
\t})
\tr.mr.Clear()""", """\tvar bs MultiBuffer
\tvar nBytes int32
\terr := r.rawConn.Read(func(fd uintptr) bool {
\t\tbs = r.alloc.Alloc()
\t\tr.mr.Init(bs)
\t\tn := r.mr.Read(fd)
\t\tr.mr.Clear()
\t\tif n < 0 {
\t\t\t// Return up to 64 KiB before the poller parks this stream.
\t\t\tbs = ReleaseMulti(bs)
\t\t\treturn false
\t\t}
\t\tnBytes = n
\t\treturn true
\t})""")
replace_exact("common/buf/readv_reader.go", """\tif s.current > 8 {
\t\ts.current = 8
\t}""", """\tif s.current > 3 {
\t\ts.current = 3
\t}""")
replace_exact("common/buf/readv_reader.go", """func (r *ReadVReader) ReadMultiBuffer() (MultiBuffer, error) {
\tif r.alloc.Current() == 1 {
\t\tb, err := ReadBuffer(r.Reader)
\t\tif b.IsFull() {
\t\t\tr.alloc.Adjust(1)
\t\t}
\t\tif r.counter != nil && b != nil {
\t\t\tr.counter.Add(int64(b.Len()))
\t\t}
\t\treturn MultiBuffer{b}, err
\t}

\tmb, err := r.readMulti()""", """func (r *ReadVReader) ReadMultiBuffer() (MultiBuffer, error) {
\tmb, err := r.readMulti()""")

# 8. Replace uncancellable time.Sleep timeout goroutine in common/buf/io.go with time.NewTimer.
replace_exact("common/buf/io.go", """\ttimeout := make(chan struct{})
\tgo func() {
\t\ttime.Sleep(duration)
\t\tclose(timeout)
\t}()
\tselect {
\tcase <-r.done:
\t\tr.done = nil
\t\tif r.Counter != nil {
\t\t\tr.Counter.Add(int64(r.mb.Len()))
\t\t}
\t\treturn r.mb, r.err
\tcase <-timeout:
\t\treturn nil, nil
\t}""", """\ttimer := time.NewTimer(duration)
\tdefer timer.Stop()
\tselect {
\tcase <-r.done:
\t\tr.done = nil
\t\tif r.Counter != nil {
\t\t\tr.Counter.Add(int64(r.mb.Len()))
\t\t}
\t\treturn r.mb, r.err
\tcase <-timer.C:
\t\treturn nil, nil
\t}""")

# 9. Cap XHTTP HTTP/2 flow-control windows (32 KiB/stream, 256 KiB/conn, 16 KiB frame, 60s idle,
# dead-socket Ping/WriteByte timeouts, bounded pool) + clamp XMUX fanout & bounded lifetime teardown.
replace_exact("transport/internet/splithttp/dialer.go", """\t} else if httpVersion == "2" {
\t\tif keepAlivePeriod == 0 {
\t\t\tkeepAlivePeriod = net.ChromeH2KeepAlivePeriod
\t\t}
\t\tif keepAlivePeriod < 0 {
\t\t\tkeepAlivePeriod = 0
\t\t}
\t\ttransport = &http2.Transport{
\t\t\tDialTLSContext: func(ctxInner context.Context, network string, addr string, cfg *gotls.Config) (net.Conn, error) {
\t\t\t\treturn dialContext(ctxInner)
\t\t\t},
\t\t\tIdleConnTimeout: net.ConnIdleTimeout,
\t\t\tReadIdleTimeout: keepAlivePeriod,
\t\t}""", """\t} else if httpVersion == "2" {
\t\tpingInterval := keepAlivePeriod
\t\tif pingInterval <= 0 || pingInterval > 30*time.Second {
\t\t\tpingInterval = 30 * time.Second
\t\t}
\t\tvar h2Only http.Protocols
\t\th2Only.SetHTTP2(true)
\t\ttransport = &http.Transport{
\t\t\tDialTLSContext: func(ctxInner context.Context, network string, addr string) (net.Conn, error) {
\t\t\t\tc, err := dialContext(ctxInner)
\t\t\t\tif err != nil {
\t\t\t\t\treturn nil, err
\t\t\t\t}
\t\t\t\treturn mobileH2Conn{Conn: c}, nil
\t\t\t},
\t\t\tProtocols:           &h2Only,
\t\t\tMaxIdleConns:        2,
\t\t\tMaxIdleConnsPerHost: 2,
\t\t\tMaxConnsPerHost:     3,
\t\t\tIdleConnTimeout:     60 * time.Second,
\t\t\tHTTP2: &http.HTTP2Config{
\t\t\t\tMaxReadFrameSize:              16 << 10,
\t\t\t\tMaxReceiveBufferPerConnection: 256 << 10,
\t\t\t\tMaxReceiveBufferPerStream:     32 << 10,
\t\t\t\tMaxDecoderHeaderTableSize:     4096,
\t\t\t\tMaxEncoderHeaderTableSize:     4096,
\t\t\t\tSendPingTimeout:               pingInterval,
\t\t\t\tPingTimeout:                   10 * time.Second,
\t\t\t\tWriteByteTimeout:              20 * time.Second,
\t\t\t},
\t\t}""")
replace_exact("transport/internet/splithttp/dialer.go", '\t"golang.org/x/net/http2"\n', '')
# Clamp XMUX on 50 MiB mobile so bursts reuse 1 HTTP/2 transport instead of multiplying REALITY+H2 pools.
replace_exact("transport/internet/splithttp/mux.go", """func NewXmuxManager(xmuxConfig XmuxConfig, newConnFunc func() XmuxConn) *XmuxManager {
\treturn &XmuxManager{
\t\txmuxConfig:  xmuxConfig,
\t\tconcurrency: xmuxConfig.GetNormalizedMaxConcurrency().rand(),
\t\tconnections: xmuxConfig.GetNormalizedMaxConnections().rand(),
\t\tnewConnFunc: newConnFunc,
\t\txmuxClients: make([]*XmuxClient, 0),
\t}
}""", """func NewXmuxManager(xmuxConfig XmuxConfig, newConnFunc func() XmuxConn) *XmuxManager {
\tconc := xmuxConfig.GetNormalizedMaxConcurrency().rand()
\tif conc > 0 && conc < 64 {
\t\tconc = 64
\t}
\tconns := xmuxConfig.GetNormalizedMaxConnections().rand()
\tif conns > 1 {
\t\tconns = 1
\t}
\treturn &XmuxManager{
\t\txmuxConfig:  xmuxConfig,
\t\tconcurrency: conc,
\t\tconnections: conns,
\t\tnewConnFunc: newConnFunc,
\t\txmuxClients: make([]*XmuxClient, 0),
\t}
}""")
# Reclaim only truly idle pools on pressure/sleep. Detaching a busy client
# would leave its existing streams alive AND allocate a second pool on reuse.
split_runtime = "transport/internet/splithttp/idrug_runtime.go"
grpc_runtime = "transport/internet/grpc/idrug_runtime.go"
replace_exact(split_runtime, "func RetireRuntimeDialers() int {", """func RetireRuntimeDialers() int {
	return retireRuntimeDialers(false)
}

func TrimIdleRuntimeDialers() int {
	return retireRuntimeDialers(true)
}

func retireRuntimeDialers(idleOnly bool) int {""")
replace_exact(split_runtime, """	for _, manager := range globalDialerMap {
		for _, client := range manager.xmuxClients {
			client.NotUsed.Store(true)
			clients = append(clients, client)
		}
		manager.xmuxClients = nil
	}
	globalDialerMap = nil""", """	for key, manager := range globalDialerMap {
		kept := manager.xmuxClients[:0]
		for _, client := range manager.xmuxClients {
			if idleOnly && client.Running.Load() > 0 {
				kept = append(kept, client)
				continue
			}
			client.NotUsed.Store(true)
			clients = append(clients, client)
		}
		clear(manager.xmuxClients[len(kept):])
		manager.xmuxClients = kept
		if len(kept) == 0 { delete(globalDialerMap, key) }
	}""")
replace_exact(split_runtime, "\t// A new acquisition now uses a new manager. Existing leases can only",
              "\t// Detached clients cannot be acquired again. Existing leases can only")
replace_exact(grpc_runtime, "func RetireRuntimeDialers() int {", """func RetireRuntimeDialers() int {
	return retireRuntimeDialers(false)
}

func TrimIdleRuntimeDialers() int {
	return retireRuntimeDialers(true)
}

func retireRuntimeDialers(idleOnly bool) int {""")
replace_exact(grpc_runtime, """	count := len(globalDialerMap)
	for _, client := range globalDialerMap {
		if lifetime := runtimeDialers[client]; lifetime != nil {""", """	count := 0
	for key, client := range globalDialerMap {
		lifetime := runtimeDialers[client]
		if idleOnly && (lifetime == nil || lifetime.streams != 0) { continue }
		delete(globalDialerMap, key)
		count++
		if lifetime != nil {""")
replace_exact(grpc_runtime, "\tglobalDialerMap = nil\n\tglobalDialerAccess.Unlock()\n\tfor client, lifetime := range idle {",
              "\tglobalDialerAccess.Unlock()\n\tfor client, lifetime := range idle {")
# Bound the extra gRPC dial join too. Release the pool lock before waiting.
replace_exact(grpc_runtime, '\t"sync"', '\t"sync"\n\t"time"')
replace_exact(grpc_runtime, "pending sync.WaitGroup", "pending int\n\tdrained chan struct{}")
replace_exact(grpc_runtime, "r.pending.Add(1)", "r.pending++")
replace_exact("transport/internet/grpc/dial.go", "defer lifetime.pending.Done()", "defer lifetime.finishDial()")
replace_exact(grpc_runtime, "func closeRuntimeClient(", """func (r *runtimeDialer) finishDial() {
    r.mu.Lock()
    r.pending--
    if r.pending == 0 && r.drained != nil { close(r.drained) }
    r.mu.Unlock()
}

func (r *runtimeDialer) waitForDials() {
    r.mu.Lock()
    if r.pending == 0 {
        r.mu.Unlock()
        return
    }
    if r.drained == nil { r.drained = make(chan struct{}) }
    done := r.drained
    r.mu.Unlock()
    timer := time.NewTimer(750 * time.Millisecond)
    defer timer.Stop()
    select {
    case <-done:
    case <-timer.C:
    }
}

func closeRuntimeClient(""")
replace_exact(grpc_runtime, "lifetime.pending.Wait()", "lifetime.waitForDials()")
for transport in ("splithttp", "grpc"):
    source = f"mobile_{transport}_test.go"
    shutil.copyfile(Path(__file__).with_name(source), Path("transport/internet", transport, source))

# A stuck dial must not retain an additional Wait goroutine after timeout.
# Register the completion under the same lock as dial admission, allocating
# nothing on close when no dial is pending.
replace_exact(split_runtime, "pending     sync.WaitGroup", "pending     int\n\tdrained     chan struct{}")
replace_exact(split_runtime, "lifetime.pending.Add(1)", "lifetime.pending++")
replace_exact(split_runtime, "defer lifetime.pending.Done()", "defer lifetime.finishDial()")
replace_exact("transport/internet/splithttp/idrug_runtime.go", """func (l *runtimeLifetime) Close() {
\tl.mu.Lock()
\tl.closed = true
\tl.cancel()
\tl.mu.Unlock()
\t// No new Add can pass the closed check. Wait for pre-connect callbacks and
\t// cancelled dials before publishing the next Android network generation.
\tl.pending.Wait()
\tl.mu.Lock()
\tconnections := l.connections
\tl.connections = make(map[io.Closer]struct{})
\tl.mu.Unlock()
\tfor conn := range connections {
\t\t_ = conn.Close()
\t}
}""", """func (l *runtimeLifetime) finishDial() {
	l.mu.Lock()
	l.pending--
	if l.pending == 0 && l.drained != nil {
		close(l.drained)
	}
	l.mu.Unlock()
}

func (l *runtimeLifetime) Close() {
	l.mu.Lock()
	if l.closed {
		l.mu.Unlock()
		return
	}
	l.closed = true
	l.cancel()
	connections := l.connections
	l.connections = nil
	if l.pending > 0 {
		l.drained = make(chan struct{})
	}
	done := l.drained
	l.mu.Unlock()
	for conn := range connections {
		_ = conn.Close()
	}
	if done == nil { return }
	timer := time.NewTimer(750 * time.Millisecond)
	defer timer.Stop()
	select {
	case <-done:
	case <-timer.C:
	}
}""")
Path("transport/internet/splithttp/mobile_h2.go").write_text("""package splithttp

import (
\tgotls "crypto/tls"
\t"net"
)

// mobileH2Conn advertises ALPN h2 to Go 1.27 net/http.Transport so REALITY/uTLS
// connections use HTTP2Config's tight mobile flow-control limits directly.
type mobileH2Conn struct {
\tnet.Conn
}

func (mobileH2Conn) ConnectionState() gotls.ConnectionState {
\treturn gotls.ConnectionState{NegotiatedProtocol: "h2", HandshakeComplete: true}
}
""", encoding="utf-8")

# Clamp XHTTP packet-up upload chunk size & buffered post queue for 50 MiB NE.
replace_exact("transport/internet/splithttp/config.go", """func (c *Config) GetNormalizedScMaxEachPostBytes() *RangeConfig {
\tif c.ScMaxEachPostBytes == nil || c.ScMaxEachPostBytes.To == 0 {
\t\treturn &RangeConfig{
\t\t\tFrom: 1000000,
\t\t\tTo:   1000000,
\t\t}
\t}

\treturn c.ScMaxEachPostBytes
}""", """func (c *Config) GetNormalizedScMaxEachPostBytes() *RangeConfig {
\tif c.ScMaxEachPostBytes == nil || c.ScMaxEachPostBytes.To == 0 {
\t\treturn &RangeConfig{
\t\t\tFrom: 65536,
\t\t\tTo:   65536,
\t\t}
\t}
\tfrom, to := c.ScMaxEachPostBytes.From, c.ScMaxEachPostBytes.To
\tif to > 131072 {
\t\tto = 131072
\t}
\tif from > to {
\t\tfrom = to
\t}
\treturn &RangeConfig{From: from, To: to}
}""")
replace_exact("transport/internet/splithttp/config.go", """func (c *Config) GetNormalizedScMaxBufferedPosts() int {
\tif c.ScMaxBufferedPosts == 0 {
\t\treturn 30
\t}""", """func (c *Config) GetNormalizedScMaxBufferedPosts() int {
\tif c.ScMaxBufferedPosts == 0 {
\t\treturn 8
\t}
\tif c.ScMaxBufferedPosts > 8 {
\t\treturn 8
\t}""")

# Cancel stalled OpenStream HTTP/2 header requests when splitConn closes.
replace_exact("transport/internet/splithttp/client.go", """\treq, err := http.NewRequestWithContext(c.requestContext(ctx), method, url, body)
\tif err != nil {
\t\terrors.LogInfoInner(ctx, err, "failed to create HTTP request for "+url)
\t\treturn nil, nil, nil, err
\t}
\tc.transportConfig.FillStreamRequest(req, sessionId, "")

\twrc = &WaitReadCloser{wait: done.New()}""", """\tstreamCtx, streamCancel := context.WithCancel(c.requestContext(ctx))
\treq, err := http.NewRequestWithContext(streamCtx, method, url, body)
\tif err != nil {
\t\tstreamCancel()
\t\terrors.LogInfoInner(ctx, err, "failed to create HTTP request for "+url)
\t\treturn nil, nil, nil, err
\t}
\tc.transportConfig.FillStreamRequest(req, sessionId, "")

\twrc = &WaitReadCloser{wait: done.New(), cancel: streamCancel}""")
replace_exact("transport/internet/splithttp/client.go", """\t<-gotConn.Wait()
\treturn""", """\tselect {
\tcase <-gotConn.Wait():
\tcase <-ctx.Done():
\t\twrc.Close()
\t\treturn nil, nil, nil, ctx.Err()
\t}
\treturn""")
replace_exact("transport/internet/splithttp/client.go", """type WaitReadCloser struct {
    wait *done.Instance
    mu sync.Mutex
    reader io.ReadCloser
    closed bool
}""", """type WaitReadCloser struct {
    wait *done.Instance
    cancel context.CancelFunc
    mu sync.Mutex
    reader io.ReadCloser
    closed bool
}""")
replace_exact("transport/internet/splithttp/client.go", """    w.mu.Lock()
    w.closed = true
    rc := w.reader
    w.reader = nil
    w.mu.Unlock()
    w.wait.Close()
    if rc != nil { return rc.Close() }
    return nil""", """    w.mu.Lock()
    w.closed = true
    rc := w.reader
    w.reader = nil
    cancel := w.cancel
    w.cancel = nil
    w.mu.Unlock()
    w.wait.Close()
    if cancel != nil { cancel() }
    if rc != nil { return rc.Close() }
    return nil""")

# 10. Cap DoH HTTP/2 buffers (64 KiB conn / 16 KiB stream / 16 KiB frame) + fix 8 KiB b.Release() leak.
replace_exact("app/dns/nameserver_doh.go", """\ts.httpClient = &http.Client{
\t\tTransport: &http2.Transport{
\t\t\tIdleConnTimeout: net.ConnIdleTimeout,
\t\t\tReadIdleTimeout: net.ChromeH2KeepAlivePeriod,
\t\t\tDialTLSContext: func(ctx context.Context, network, addr string, cfg *tls.Config) (net.Conn, error) {""", """\tvar dohH2 http.Protocols
\tdohH2.SetHTTP2(true)
\ts.httpClient = &http.Client{
\t\tTransport: &http.Transport{
\t\t\tProtocols:           &dohH2,
\t\t\tMaxIdleConns:        1,
\t\t\tMaxIdleConnsPerHost: 1,
\t\t\tMaxConnsPerHost:     2,
\t\t\tIdleConnTimeout:     45 * time.Second,
\t\t\tHTTP2: &http.HTTP2Config{
\t\t\t\tStrictMaxConcurrentRequests:   true,
\t\t\t\tMaxReadFrameSize:              16 << 10,
\t\t\t\tMaxReceiveBufferPerConnection: 64 << 10,
\t\t\t\tMaxReceiveBufferPerStream:     16 << 10,
\t\t\t\tMaxDecoderHeaderTableSize:     4096,
\t\t\t\tMaxEncoderHeaderTableSize:     4096,
\t\t\t\tSendPingTimeout:               30 * time.Second,
\t\t\t\tPingTimeout:                   10 * time.Second,
\t\t\t\tWriteByteTimeout:              10 * time.Second,
\t\t\t},
\t\t\tDialTLSContext: func(ctx context.Context, network, addr string) (net.Conn, error) {""")
replace_exact("app/dns/nameserver_doh.go", """\t\t\t\tif !h2c {
\t\t\t\t\tconn = utls.UClient(conn, &utls.Config{ServerName: url.Hostname()}, utls.HelloChrome_Auto)
\t\t\t\t\tif err := conn.(*utls.UConn).HandshakeContext(ctx); err != nil {
\t\t\t\t\t\tconn.Close()
\t\t\t\t\t\treturn nil, err
\t\t\t\t\t}
\t\t\t\t}
\t\t\t\treturn s.runtime.track(conn)""", """\t\t\t\tif !h2c {
\t\t\t\t\tuc := utls.UClient(conn, &utls.Config{ServerName: url.Hostname()}, utls.HelloChrome_Auto)
\t\t\t\t\tif err := uc.HandshakeContext(ctx); err != nil {
\t\t\t\t\t\tuc.Close()
\t\t\t\t\t\treturn nil, err
\t\t\t\t\t}
\t\t\t\t\tuc.Extensions = nil
\t\t\t\t\tuc.HandshakeState = utls.PubClientHandshakeState{}
\t\t\t\t\tconn = uc
\t\t\t\t}
\t\t\t\ttracked, err := s.runtime.track(conn)
\t\t\t\tif err != nil {
\t\t\t\t\treturn nil, err
\t\t\t\t}
\t\t\t\treturn mobileDoH2Conn{Conn: tracked}, nil""")
replace_exact("app/dns/nameserver_doh.go", '\t"crypto/tls"\n', '')
replace_exact("app/dns/nameserver_doh.go", '\t"golang.org/x/net/http2"\n', '')
Path("app/dns/mobile_doh_h2.go").write_text("""package dns

import (
\t"crypto/tls"
\t"net"
)

type mobileDoH2Conn struct {
\tnet.Conn
}

func (mobileDoH2Conn) ConnectionState() tls.ConnectionState {
\treturn tls.ConnectionState{NegotiatedProtocol: "h2", HandshakeComplete: true}
}
""", encoding="utf-8")
replace_exact("app/dns/nameserver_doh.go", """\t\t\tb, err := dns.PackMessage(r.msg)
\t\t\tif err != nil {
\t\t\t\terrors.LogErrorInner(ctx, err, "failed to pack dns query for ", fqdn)
\t\t\t\tif noResponseErrCh != nil {
\t\t\t\t\tnoResponseErrCh <- err
\t\t\t\t}
\t\t\t\treturn
\t\t\t}
\t\t\tresp, err := s.dohHTTPSContext(dnsCtx, b.Bytes())""", """\t\t\tb, err := dns.PackMessage(r.msg)
\t\t\tif err != nil {
\t\t\t\terrors.LogErrorInner(ctx, err, "failed to pack dns query for ", fqdn)
\t\t\t\tif noResponseErrCh != nil {
\t\t\t\t\tnoResponseErrCh <- err
\t\t\t\t}
\t\t\t\treturn
\t\t\t}
\t\t\tresp, err := s.dohHTTPSContext(dnsCtx, b.Bytes())
\t\t\tb.Release()""")

# 11. Shrink DNS cache proactively on mobile instead of waiting for 10,240 entries.
replace_exact("app/dns/cache_controller.go", """const (
\tminSizeForEmptyRebuild  = 512
\tshrinkAbsoluteThreshold = 10240
\tshrinkRatioThreshold    = 0.65
\tmigrationBatchSize      = 4096
)""", """const (
\tminSizeForEmptyRebuild  = 128
\tshrinkAbsoluteThreshold = 256
\tshrinkRatioThreshold    = 0.50
\tmigrationBatchSize      = 256
)""")
replace_exact("app/dns/cache_controller.go", "Interval: 300 * time.Second,", "Interval: 60 * time.Second,")

# 12. Bound proxy/dns idle timeout (10s), cap concurrent hijacked IP lookups (24),
# skip spawning response goroutine unless upstream conn is actually used, and fix error return.
shutil.copyfile(Path(__file__).with_name("mobile_dns_test.go"), "proxy/dns/mobile_dns_test.go")
replace_exact("proxy/dns/dns.go", """func (c *outboundConn) Close() error {
\tc.access.Lock()
\tc.closed = true""", """func (c *outboundConn) Close() error {
\tc.access.Lock()
\tif c.closed {
\t\tc.access.Unlock()
\t\treturn nil
\t}
\tc.closed = true""")
replace_exact("proxy/dns/dns.go", """type Handler struct {""", """var mobileDNSSem = make(chan struct{}, 24)

type Handler struct {""")
replace_exact("proxy/dns/dns.go", """\th.timeout = policyManager.ForLevel(config.UserLevel).Timeouts.ConnectionIdle""", """\th.timeout = policyManager.ForLevel(config.UserLevel).Timeouts.ConnectionIdle
\tif h.timeout <= 0 || h.timeout > 10*time.Second {
\t\th.timeout = 10 * time.Second
\t}""")
replace_exact("proxy/dns/dns.go", """\trequest := func() error {
\t\tdefer timer.SetTimeout(0)
\t\tfor {
\t\t\tb, err := reader.ReadMessage()
\t\t\tif err == io.EOF {
\t\t\t\treturn nil
\t\t\t}
\t\t\tif err != nil {
\t\t\t\treturn err
\t\t\t}

\t\t\ttimer.Update()

\t\t\tif h.isOwnLink(ctx) {
\t\t\t\tif err := connWriter.WriteMessage(b); err != nil {
\t\t\t\t\treturn err
\t\t\t\t}
\t\t\t\tcontinue
\t\t\t}

\t\t\tid, qType, domain, ok := parseQuery(b.Bytes())
\t\t\tif !ok {
\t\t\t\tb.Release()
\t\t\t\tcontinue
\t\t\t}

\t\t\taction, rCode := h.applyRules(qType, domain)
\t\t\tswitch action {
\t\t\tcase RuleAction_Drop:
\t\t\t\tb.Release()
\t\t\t\terrors.LogInfo(ctx, "blocked type ", qType, " query for domain ", domain)
\t\t\tcase RuleAction_Return:
\t\t\t\tb.Release()
\t\t\t\terrors.LogInfo(ctx, "rejected type ", qType, " query for domain ", domain)
\t\t\t\tif err := h.rejectNonIPQuery(id, qType, domain, writer, rCode); err != nil {
\t\t\t\t\treturn err
\t\t\t\t}
\t\t\tcase RuleAction_Hijack:
\t\t\t\tb.Release()
\t\t\t\tif qType != dnsmessage.TypeA && qType != dnsmessage.TypeAAAA {
\t\t\t\t\terrors.LogError(ctx, "can only hijack A/AAAA records")
\t\t\t\t\tif err := h.rejectNonIPQuery(id, qType, domain, writer, rCode); err != nil {
\t\t\t\t\t\treturn err
\t\t\t\t\t}
\t\t\t\t} else {
\t\t\t\t\tgo h.handleIPQuery(id, qType, domain, writer, timer)
\t\t\t\t}
\t\t\tcase RuleAction_Direct:
\t\t\t\tif err := connWriter.WriteMessage(b); err != nil {
\t\t\t\t\treturn err
\t\t\t\t}
\t\t\tdefault:
\t\t\t\tpanic("unknown rule action")
\t\t\t}
\t\t}
\t}

\tresponse := func() error {
\t\tdefer timer.SetTimeout(0)
\t\tfor {
\t\t\tb, err := connReader.ReadMessage()
\t\t\tif err == io.EOF {
\t\t\t\treturn nil
\t\t\t}

\t\t\tif err != nil {
\t\t\t\treturn err
\t\t\t}

\t\t\ttimer.Update()

\t\t\tif err := writer.WriteMessage(b); err != nil {
\t\t\t\treturn err
\t\t\t}
\t\t}
\t}

\tif err := task.Run(ctx, request, response); err != nil {""", """\tresponse := func() error {
\t\tdefer timer.SetTimeout(0)
\t\tselect {
\t\tcase <-conn.connReady:
\t\tcase <-ctx.Done():
\t\t\treturn nil
\t\t}
\t\tfor {
\t\t\tb, err := connReader.ReadMessage()
\t\t\tif err == io.EOF {
\t\t\t\treturn nil
\t\t\t}

\t\t\tif err != nil {
\t\t\t\treturn err
\t\t\t}

\t\t\ttimer.Update()

\t\t\tif err := writer.WriteMessage(b); err != nil {
\t\t\t\treturn err
\t\t\t}
\t\t}
\t}

\tvar startResponseOnce sync.Once
\tstartResponse := func() {
\t\tstartResponseOnce.Do(func() {
\t\t\t// response retires the shared inactivity timer, which calls terminate once.
\t\t\tgo response()
\t\t})
\t}

\trequest := func() error {
\t\tdefer timer.SetTimeout(0)
\t\tfor {
\t\t\tb, err := reader.ReadMessage()
\t\t\tif err == io.EOF {
\t\t\t\treturn nil
\t\t\t}
\t\t\tif err != nil {
\t\t\t\treturn err
\t\t\t}

\t\t\ttimer.Update()

\t\t\tif h.isOwnLink(ctx) {
\t\t\t\tstartResponse()
\t\t\t\tif err := connWriter.WriteMessage(b); err != nil {
\t\t\t\t\treturn err
\t\t\t\t}
\t\t\t\tcontinue
\t\t\t}

\t\t\tid, qType, domain, ok := parseQuery(b.Bytes())
\t\t\tif !ok {
\t\t\t\tb.Release()
\t\t\t\tcontinue
\t\t\t}

\t\t\taction, rCode := h.applyRules(qType, domain)
\t\t\tswitch action {
\t\t\tcase RuleAction_Drop:
\t\t\t\tb.Release()
\t\t\t\terrors.LogInfo(ctx, "blocked type ", qType, " query for domain ", domain)
\t\t\tcase RuleAction_Return:
\t\t\t\tb.Release()
\t\t\t\terrors.LogInfo(ctx, "rejected type ", qType, " query for domain ", domain)
\t\t\t\tif err := h.rejectNonIPQuery(id, qType, domain, writer, rCode); err != nil {
\t\t\t\t\treturn err
\t\t\t\t}
\t\t\tcase RuleAction_Hijack:
\t\t\t\tb.Release()
\t\t\t\tif qType != dnsmessage.TypeA && qType != dnsmessage.TypeAAAA {
\t\t\t\t\terrors.LogError(ctx, "can only hijack A/AAAA records")
\t\t\t\t\tif err := h.rejectNonIPQuery(id, qType, domain, writer, rCode); err != nil {
\t\t\t\t\t\treturn err
\t\t\t\t\t}
\t\t\t\t} else {
\t\t\t\t\tselect {
\t\t\t\t\tcase mobileDNSSem <- struct{}{}:
\t\t\t\t\t\tgo func() {
\t\t\t\t\t\t\tdefer func() { <-mobileDNSSem }()
\t\t\t\t\t\t\th.handleIPQuery(ctx, id, qType, domain, writer, timer)
\t\t\t\t\t\t}()
\t\t\t\t\tcase <-ctx.Done():
\t\t\t\t\t\treturn ctx.Err()
\t\t\t\t\t}
\t\t\t\t}
\t\t\tcase RuleAction_Direct:
\t\t\t\tstartResponse()
\t\t\t\tif err := connWriter.WriteMessage(b); err != nil {
\t\t\t\t\treturn err
\t\t\t\t}
\t\t\tdefault:
\t\t\t\tpanic("unknown rule action")
\t\t\t}
\t\t}
\t}

\tif err := task.Run(ctx, request); err != nil {""")
replace_exact("proxy/dns/dns.go", """func (h *Handler) handleIPQuery(id uint16, qType dnsmessage.Type, domain string, writer dns_proto.MessageWriter, timer *signal.ActivityTimer) {
\tvar ips []net.IP""", """func (h *Handler) handleIPQuery(ctx context.Context, id uint16, qType dnsmessage.Type, domain string, writer dns_proto.MessageWriter, timer *signal.ActivityTimer) {
\tif ctx.Err() != nil {
\t\treturn
\t}
\tvar ips []net.IP""")
replace_exact("proxy/dns/dns.go", """\tif rCode == 0 && len(ips) == 0 && !go_errors.Is(err, dns.ErrEmptyResponse) {
\t\terrors.LogInfoInner(context.Background(), err, "ip query")
\t\treturn
\t}

\tb := buf.New()""", """\tif rCode == 0 && len(ips) == 0 && !go_errors.Is(err, dns.ErrEmptyResponse) {
\t\terrors.LogInfoInner(context.Background(), err, "ip query")
\t\treturn
\t}
\tif ctx.Err() != nil {
\t\treturn
\t}

\tb := buf.New()""")
replace_exact("proxy/dns/dns.go", """\tif err != nil {
\t\terrors.LogInfoInner(context.Background(), err, "pack message")
\t\tb.Release()
\t\ttimer.SetTimeout(0)
\t}""", """\tif err != nil {
\t\terrors.LogInfoInner(context.Background(), err, "pack message")
\t\tb.Release()
\t\ttimer.SetTimeout(0)
\t\treturn
\t}""")

# 13. Validate QUIC long-header + version BEFORE allocating 32 KiB + 8 KiB buffers on every UDP/DNS packet.
replace_exact("common/protocol/quic/sniff.go", """func SniffQUIC(b []byte) (*SniffHeader, error) {
\tif len(b) == 0 {
\t\treturn nil, common.ErrNoClue
\t}

\t// Crypto data separated across packets
\tcryptoLen := int32(0)
\tcryptoDataBuf := buf.NewWithSize(32767)
\tdefer cryptoDataBuf.Release()
\tcache := buf.New()
\tdefer cache.Release()""", """func SniffQUIC(b []byte) (*SniffHeader, error) {
\tif len(b) < 5 {
\t\treturn nil, common.ErrNoClue
\t}
\tif b[0]&0x80 == 0 || b[0]&0x40 == 0 {
\t\treturn nil, errNotQUICInitial
\t}
\tif _, ok := quicVersionSpecMap[binary.BigEndian.Uint32(b[1:5])]; !ok {
\t\treturn nil, errNotQUIC
\t}

\t// Crypto data separated across packets
\tcryptoLen := int32(0)
\tcryptoDataBuf := buf.NewWithSize(4096)
\tdefer cryptoDataBuf.Release()
\tcache := buf.New()
\tdefer cache.Release()""")

# 14. Shrink sniffer scratch buffer from 32 KiB -> 4 KiB, skip sniffing port 53 DNS flows,
# and avoid double-wrapping TimeoutWrapperReader already created by proxy/tun/handler.go.
replace_exact("app/dispatcher/default.go",
              "\tlink.Reader = &buf.TimeoutWrapperReader{Reader: link.Reader}",
              "\tif _, ok := link.Reader.(*buf.TimeoutWrapperReader); !ok {\n\t\tlink.Reader = &buf.TimeoutWrapperReader{Reader: link.Reader}\n\t}")
replace_exact("app/dispatcher/default.go",
              "\tif !sniffingRequest.Enabled {",
              "\tif !sniffingRequest.Enabled || destination.Port == 53 {",
              expected=2)
replace_exact("app/dispatcher/default.go",
              "\tpayload := buf.NewWithSize(32767)",
              "\tpayload := buf.NewWithSize(4096)")

# 15. Use Apple native system roots by default on iOS instead of parsing 1.5 MiB fallback CA bundle into Go heap.
replace_exact("transport/internet/tls/config_other.go",
              "\tif len(c.Certificate) == 0 {\n\t\treturn loadCA(c.UseSystemCa), nil\n\t}\n\n\tpool := loadCA(c.UseSystemCa).Clone()",
              "\tif len(c.Certificate) == 0 {\n\t\treturn loadCA(true), nil\n\t}\n\n\tpool := loadCA(true).Clone()")

# 16. Release uTLS post-handshake state (ClientHello / ML-KEM-768 buffers) after REALITY handshake succeeds.
replace_exact("transport/internet/reality/reality.go", """\tif err := uConn.HandshakeContext(ctx); err != nil {
\t\treturn nil, err
\t}""", """\tif err := uConn.HandshakeContext(ctx); err != nil {
\t\treturn nil, err
\t}
\tuConn.Extensions = nil
\tuConn.HandshakeState = utls.PubClientHandshakeState{}""")

# 17. Observatory probes: disable keep-alives & HTTP/2, and enforce a 60s minimum gap
# between sweeps so brief network/sleep flaps never trigger back-to-back probe storms.
replace_exact("app/observatory/observer.go", """ interval:=time.Second*10
 if o.config.ProbeInterval!=0 { interval=time.Duration(o.config.ProbeInterval) }
 for o.ctx.Err()==nil {
  epoch, changed, available:=idrugpath.Physical.Snapshot()
  if !available {select {case <-changed:continue; case <-o.ctx.Done():return}}
  hs,ok:=o.ohm.(outbound.HandlerSelector); if !ok{return}""", """ interval:=time.Second*10
 if o.config.ProbeInterval!=0 { interval=time.Duration(o.config.ProbeInterval) }
 var lastProbe time.Time
 for o.ctx.Err()==nil {
  epoch, changed, available:=idrugpath.Physical.Snapshot()
  if !available {select {case <-changed:continue; case <-o.ctx.Done():return}}
  if !lastProbe.IsZero() {
   if wait := 60*time.Second - time.Since(lastProbe); wait > 0 {
    cool := time.NewTimer(wait)
    select {case <-cool.C: case <-o.ctx.Done(): cool.Stop(); return}
    cool.Stop()
    epoch, changed, available = idrugpath.Physical.Snapshot()
    if !available { continue }
   }
  }
  lastProbe = time.Now()
  hs,ok:=o.ohm.(outbound.HandlerSelector); if !ok{return}""")
replace_exact("app/observatory/observer.go", """\thttpTransport := http.Transport{
\t\tProxy: func(*http.Request) (*url.URL, error) {
\t\t\treturn nil, nil
\t\t},""", """\thttpTransport := http.Transport{
\t\tDisableKeepAlives: true,
\t\tForceAttemptHTTP2: false,
\t\tProxy: func(*http.Request) (*url.URL, error) {
\t\t\treturn nil, nil
\t\t},""")

# 18. Route access/DNS through the mobile handler only during opt-in diagnostics.
replace_exact("app/log/log.go", "switch msg := msg.(type) {", """switch msg.(type) {
    case *log.AccessMessage, *log.DNSLog:
        if g.errorLogger != nil && g.severityLocked() >= log.Severity_Info {
            g.errorLogger.Handle(Msg)
        }
        return
    }
    switch msg := msg.(type) {""")
# GetSeverity may run during start/stop on a packet reader. Handle already
# owns RLock, and recursive RLock can deadlock behind a waiting writer.
replace_exact("app/log/log.go", """\tcase *log.GeneralMessage:
\t\tif g.errorLogger != nil && msg.Severity <= g.config.ErrorLogLevel {
\t\t\tg.errorLogger.Handle(Msg)
\t\t}""", """\tcase *log.GeneralMessage:
\t\tif g.errorLogger != nil && msg.Severity <= g.severityLocked() {
\t\t\tg.errorLogger.Handle(Msg)
\t\t}""")
replace_exact("app/log/log.go", """func (g *Instance) Severity() log.Severity {
\treturn g.config.ErrorLogLevel
}""", """func (g *Instance) Severity() log.Severity {
    g.RLock()
    defer g.RUnlock()
    return g.severityLocked()
}

func (g *Instance) severityLocked() log.Severity {
    level := g.config.ErrorLogLevel
    if sl, ok := g.errorLogger.(log.SeverityLogger); ok {
        if severity := sl.Severity(); severity > level {
            return severity
        }
    }
\treturn level
}""")

print("patch-retry.py: all 18 mobile memory/logger/IPC patches applied cleanly.")

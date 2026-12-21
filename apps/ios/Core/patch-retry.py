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


# Shared by the tunnel and the offline HTTP/2 pacing tests.
Path("common/mobilebudget").mkdir(exist_ok=True)
shutil.copyfile(Path(__file__).with_name("memory_budget.go"), "common/mobilebudget/budget.go")
Path("mobile").mkdir(exist_ok=True)
shutil.copyfile(Path(__file__).with_name("diagnostic_archive.go"), "mobile/diagnostic_archive.go")
Path("common/mobileevents").mkdir(exist_ok=True)
shutil.copyfile(Path(__file__).with_name("mobile_events.go"), "common/mobileevents/events.go")
for source in ("proxy/dns/dns.go", "transport/internet/splithttp/client.go"):
    replace_exact(source, 'import (\n', 'import (\n\t"github.com/xtls/xray-core/common/mobileevents"\n')

# 1. Cancel dial backoff retries promptly on mobile path switches/shutdown (including direct freedom).
shutil.copyfile(Path(__file__).with_name("mobile_retry.go"), "common/retry/mobile_retry.go")
for proto in ("vless", "vmess", "socks", "shadowsocks", "http", "trojan", "freedom"):
    if proto in ("vless", "vmess"):
        path = Path("proxy", proto, "outbound/outbound.go")
        step = 200
    elif proto == "freedom":
        path = Path("proxy/freedom/freedom.go")
        step = 100
    else:
        path = Path("proxy", proto, "client.go")
        step = 100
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
# Local saturation drops that datagram only. Keep the error visible to the
# DNS retirement check below, which requires an actually queued response.
replace_once("udp_fullcone.go", "type udpConnectionHandler struct {",
             "type udpConnectionHandler struct {\n\tmobilePort *PacketPort")
replace_once("stack.go", "s.udp = newUdpConnectionHandler(s.handle, s.writeUDP)",
             "s.udp = newUdpConnectionHandler(s.handle, s.writeUDP)\n\t\ts.udp.mobilePort, _ = s.tun.(*PacketPort)")
replace_once("udp_fullcone.go", "if err != nil {\n\t\t\tbuf.ReleaseMulti(mb[i:])",
             "if err != nil && !c.handler.mobileDatagramLost(err) {\n\t\t\tbuf.ReleaseMulti(mb[i:])")
replace_once("udp_fullcone.go", "err := c.handler.writePacket(p, c.dst, c.src)",
             "err := c.handler.writePacket(p, c.dst, c.src)\n\tif c.handler.mobileDatagramLost(err) { return len(p), nil }")
replace_once("udp_fullcone.go", "type packetQueue struct {",
             "type packetQueue struct {\n\tfirst [1]*buf.Buffer")
replace_once("udp_fullcone.go", "q.items = append(q.items, b)", "q.appendMobilePacket(b)")
replace_once("udp_fullcone.go", "if q.closed || len(q.items) >= q.limit {",
             "if q.closed || len(q.items) >= q.limit || !reserveUDP(b.Cap(), len(q.items) == 0) {")
replace_once("udp_fullcone.go", "b := q.items[0]", "b := q.items[0]\n\t\t\treleaseUDP(b.Cap())")
replace_once("udp_fullcone.go", """\t\tconn = &udpConn{handler: u, queue: newPacketQueue(udpQueueLimit), src: src, dst: dst}
		u.udpConns[src] = conn

		go u.handleConnection(conn, dst)""", """\t\tisDNS := dst.Port == 53
		if !reserveUDPHandler(isDNS) {
			if p := u.mobilePort; p != nil { p.udpRejections.admission.add(isDNS) }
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
for source in ("tcp_mobile.go", "udp_mobile.go", "udp_budget_test.go", "udp_admission_test.go", "tcp_load_test.go"):
    shutil.copyfile(Path(__file__).with_name(source), Path("proxy/tun", source))

# 5. Retire one-shot DNS flows above the tiny hot set immediately on reply.
replace_once("udp_fullcone.go", '"sync"', '"sync"\n\t"sync/atomic"')
replace_once("udp_fullcone.go", "type udpConn struct {",
             "type udpConn struct {\n\tsingleDNS atomic.Uint32")
replace_once("udp_fullcone.go", "if found {\n\t\tif !conn.queue.push(data)",
             "if found {\n\t\tif dst.Port == 53 || conn.dst.Port == 53 { conn.singleDNS.Store(0) }\n\t\tif !conn.queue.push(data)")
replace_once("udp_fullcone.go", "// queue the packet for the reader",
             "conn.singleDNS.Store(0)\n\t// queue the packet for the reader")
# First datagram, existing flow, or a concurrent creator that won the lock.
replace_exact("proxy/tun/udp_fullcone.go", "if !conn.queue.push(data) {",
              "if !conn.queue.push(data) {\n\t\t\tif p := u.mobilePort; p != nil { p.udpRejections.queue.add(dst.Port == 53) }",
              expected=3)
replace_once("udp_fullcone.go", "err := c.handler.writePacket(b.Bytes(), dst, c.src)",
             "err := c.handler.writePacket(b.Bytes(), dst, c.src)\n\t\tif err == nil && dst.Port == 53 { c.retireAnsweredDNS(b.Bytes()) }")
replace_once("udp_fullcone.go", "\treturn len(p), nil", "\tc.retireAnsweredDNS(p)\n\treturn len(p), nil")

# 6. Retain the local 32 KiB window only on the provider port. Other
# links can carry >64 KiB segments or open connections to remote systems.
replace_once("stack.go", "if t, ok := options.Tun.(segmenter); ok && t.Segments() {",
             """if _, mobile := options.Tun.(*PacketPort); mobile {
		s.window = 32 << 10
	}
	if t, ok := options.Tun.(segmenter); ok && t.Segments() {""")
# UDP replies use the same synchronous PacketPort copy as TCP.
replace_once("stack.go", "return s.tun.WritePacket(header, payload)",
             """if port, ok := s.tun.(*PacketPort); ok {
		return port.WritePacket(header, payload)
	}
	return s.tun.WritePacket(slices.Clone(header), payload)""")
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
# Pack small writes only after the port has copied the original segments.
replace_once("tcp_lightweight.go", '\tc.release()\n\treturn nil\n}\n\n// Write implements net.Conn',
             '\tc.release()\n\tc.compactMobileTail(len(mb))\n\treturn nil\n}\n\n// Write implements net.Conn')
# Track only an unsent local head segment, independently from RTO backoff.
# Fast recovery, path-MTU retransmission or an ACK may precede the timer.
replace_once("tcp_lightweight.go", "\testablished bool", "\testablished bool\n\tlocalHeadDrop bool")
replace_once("tcp_lightweight.go", "\t\tc.sndUna = s.ack\n\t\tc.dupAcks,",
             "\t\tc.localHeadDrop = false\n\t\tc.sndUna = s.ack\n\t\tc.dupAcks,")
replace_once("tcp_lightweight.go", "func (c *tcpConn) retransmit(seq, end uint32) {",
             """func (c *tcpConn) retransmit(seq, end uint32) {
	if seq == c.sndUna {
		c.localHeadDrop = false
	}""")
# PacketPort copies the bytes before it returns. Keep the header and the list
# of payload spans on the stack, even though generic TUNs may retain them.
replace_once("tcp_lightweight.go", "func (c *tcpConn) write(h, payload []byte) {",
             "func (c *tcpConn) write(h, payload []byte) error {")
replace_once("tcp_lightweight.go", "\t_ = c.stack.tun.WritePacket(h, payload)\n}", """
	if port, ok := c.stack.tun.(*PacketPort); ok {
		return port.WritePacket(h, payload)
	}
	return c.stack.tun.WritePacket(slices.Clone(h), payload)
}""")
replace_once("tcp_lightweight.go", """		c.sending = true
		c.mu.Unlock()
		if s := c.stack.segmenter; s != nil {""", """		c.sending = true
		mss, seq := c.mss, c.sndNxt-uint32(n)
		c.mu.Unlock()
		var writeErr error
		if s := c.stack.segmenter; s != nil {""")
replace_once("tcp_lightweight.go", """			_ = s.WriteSegment(h, p, c.mss)
		} else {
			c.write(h, p[0])
		}
		c.mu.Lock()
		c.sending = false""", """			_ = s.WriteSegment(slices.Clone(h), slices.Clone(p), mss)
		} else {
			writeErr = c.write(h, p[0])
		}
		c.mu.Lock()
		c.sending = false
		// The first outstanding segment provably never entered the local
		// FIFO. Recover at the next tick without sleeping under either lock.
		// Do not accelerate genuine network loss or a retry already in flight.
		if writeErr == io.ErrShortWrite && c.err == nil && c.sndUna == seq && c.retransmits == 0 {
			if _, mobile := c.stack.tun.(*PacketPort); mobile {
				c.localHeadDrop = true
			}
		}""")
# Release grown rcvQueue/sacked backing arrays when drained, and stop 10 Hz tcpTick polling
# during long retransmit backoffs or frozen background-app zero-window probes.
replace_once("tcp_lightweight.go", """\ttimer *time.Timer
\tarmed bool""", """\ttimer        *time.Timer
\tarmed        bool
\tarmedFor     time.Duration
\tlastTickStep int""")
replace_once("tcp_lightweight.go", """\tc.sacked = slices.Delete(c.sacked, 0, n)""", """\tc.sacked = slices.Delete(c.sacked, 0, n)
\tif len(c.sacked) == 0 && cap(c.sacked) > 8 {
\t\tc.sacked = nil
\t}""")
replace_once("tcp_lightweight.go", """\tc.rcvQueue, n = buf.SplitBytes(c.rcvQueue, p)
\tc.taken(int32(n))""", """\tc.rcvQueue, n = buf.SplitBytes(c.rcvQueue, p)
\tif len(c.rcvQueue) == 0 {
\t\tc.rcvQueue = nil
\t}
\tc.taken(int32(n))""")
replace_once("tcp_lightweight.go", """func (c *tcpConn) arm(d time.Duration) {
\tif c.armed {
\t\treturn
\t}
\tc.armed = true
\tif c.timer == nil {
\t\tc.timer = time.AfterFunc(d, c.tick)
\t} else {
\t\tc.timer.Reset(d)
\t}
}

// tick does what was put off and what has to be done again
func (c *tcpConn) tick() {
\tc.mu.Lock()
\tdefer c.mu.Unlock()
\tc.armed = false
\tif c.err != nil {
\t\treturn
\t}
\tif c.rcvAcked != c.rcvNxt {
\t\tc.sendAck()
\t}
\tswitch {
\tcase c.sndUna != c.sndNxt:
\t\tc.stalled++
\t\tdue := c.stalled >= c.retransmitTicks
\t\tif c.established && c.retransmits > 0 {
\t\t\tdue = due || c.stalled >= max(tcpRetransmitTicksOpen, c.answerTicks())<<(c.lostTicks/tcpMinuteTicks)
\t\t}
\t\tif due {
\t\t\tif c.retransmits++; c.retransmits == 1 {
\t\t\t\tc.lostTicks = 0
\t\t\t} else {
\t\t\t\tc.lostTicks += c.stalled
\t\t\t}
\t\t\tif c.established && c.lostTicks > tcpGiveUpTicks || !c.established && c.retransmits > tcpSynRetransmits {
\t\t\t\tc.abort(errTCPTimeout)
\t\t\t\treturn
\t\t\t}
\t\t\tc.stalled = 0
\t\t\tc.retransmitTicks = min(c.retransmitTicks*2, tcpRetransmitTicksMost)
\t\t\tif !c.established {
\t\t\t\tc.sendSyn()
\t\t\t\tc.timedAt = time.Time{}
\t\t\t} else {
\t\t\t\t// what the system does not say it has is lost, and the way to it is tried with a segment again.
\t\t\t\t// It takes half of what it took before the loss, not half of that again if the loss was seen already
\t\t\t\tssthresh, recovering := c.ssthresh, c.recovering
\t\t\t\tc.congested()
\t\t\t\tif recovering {
\t\t\t\t\tc.ssthresh = ssthresh
\t\t\t\t}
\t\t\t\tc.cwnd, c.lost = uint32(c.mss), c.sndNxt
\t\t\t\tc.resend()
\t\t\t}
\t\t}
\t\tc.arm(tcpTick)
\tcase c.blocked:
\t\t// the segment that opens the window may have been lost, this one is answered with the window
\t\tif c.stalled++; c.stalled%tcpProbeTicks == 0 {
\t\t\tc.send(c.sndUna-1, tcpAck, nil, nil)
\t\t}
\t\tc.arm(tcpTick)
\tcase c.closed:""", """func (c *tcpConn) arm(d time.Duration) {
\tif c.armed && d >= c.armedFor {
\t\treturn
\t}
\tc.armed = true
\tc.armedFor = d
\tif d <= tcpTick {
\t\tc.lastTickStep = 1
\t}
\tif c.timer == nil {
\t\tc.timer = time.AfterFunc(d, c.tick)
\t} else {
\t\tc.timer.Reset(d)
\t}
}

// tick does what was put off and what has to be done again
func (c *tcpConn) tick() {
\tc.mu.Lock()
\tdefer c.mu.Unlock()
\tc.armed = false
\tc.armedFor = 0
\tstep := c.lastTickStep
\tif step < 1 {
\t\tstep = 1
\t}
\tc.lastTickStep = 1
\tif c.err != nil {
\t\treturn
\t}
\tif c.rcvAcked != c.rcvNxt {
\t\tc.sendAck()
\t}
\tswitch {
\tcase c.sndUna != c.sndNxt:
\t\tc.stalled += step
\t\ttarget := c.retransmitTicks
		if c.localHeadDrop {
			target = 1
		}
\t\tif c.established && c.retransmits > 0 {
\t\t\topenLimit := max(tcpRetransmitTicksOpen, c.answerTicks()) << (c.lostTicks / tcpMinuteTicks)
\t\t\tif openLimit < target {
\t\t\t\ttarget = openLimit
\t\t\t}
\t\t}
\t\tif c.stalled >= target {
\t\t\tif c.retransmits++; c.retransmits == 1 {
\t\t\t\tc.lostTicks = 0
\t\t\t} else {
\t\t\t\tc.lostTicks += c.stalled
\t\t\t}
\t\t\tif c.established && c.lostTicks > tcpGiveUpTicks || !c.established && c.retransmits > tcpSynRetransmits {
\t\t\t\tc.abort(errTCPTimeout)
\t\t\t\treturn
\t\t\t}
\t\t\tc.stalled = 0
			if port, ok := c.stack.tun.(*PacketPort); ok {
				port.recordTCPTimeout()
			}
			if c.localHeadDrop {
				c.localHeadDrop = false
				// Only the confirmed local loss gets one early retry.
				c.retransmitTicks = c.answerTicks()
			} else {
				c.retransmitTicks = min(c.retransmitTicks*2, tcpRetransmitTicksMost)
			}
\t\t\tif !c.established {
\t\t\t\tc.sendSyn()
\t\t\t\tc.timedAt = time.Time{}
\t\t\t} else {
\t\t\t\tssthresh, recovering := c.ssthresh, c.recovering
\t\t\t\tc.congested()
\t\t\t\tif recovering {
\t\t\t\t\tc.ssthresh = ssthresh
\t\t\t\t}
\t\t\t\tc.cwnd, c.lost = uint32(c.mss), c.sndNxt
\t\t\t\tc.resend()
\t\t\t}
\t\t\ttarget = c.retransmitTicks
\t\t\tif c.established && c.retransmits > 0 {
\t\t\t\topenLimit := max(tcpRetransmitTicksOpen, c.answerTicks()) << (c.lostTicks / tcpMinuteTicks)
\t\t\t\tif openLimit < target {
\t\t\t\t\ttarget = openLimit
\t\t\t\t}
\t\t\t}
\t\t}
\t\twait := min(max(target-c.stalled, 1), 100)
\t\tc.lastTickStep = wait
\t\tc.arm(time.Duration(wait) * tcpTick)
\tcase c.blocked:
\t\t// Probe zero-window flows at 1s -> 5s instead of 10 Hz, and give up after tcpGiveUpTicks.
\t\tc.stalled += step
\t\tif c.stalled > tcpGiveUpTicks {
\t\t\tc.abort(errTCPTimeout)
\t\t\treturn
\t\t}
\t\tif c.stalled >= tcpProbeTicks {
\t\t\tc.send(c.sndUna-1, tcpAck, nil, nil)
\t\t}
\t\twait := tcpProbeTicks
\t\tif c.stalled >= 50 {
\t\t\twait = 50
\t\t}
\t\tc.lastTickStep = wait
\t\tc.arm(time.Duration(wait) * tcpTick)
\tcase c.closed:""")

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

# 9. Cap XHTTP HTTP/2 flow-control windows (64 KiB/stream, 256 KiB/conn, 16 KiB frame, 60s idle,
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
\t\t// Disable idle HTTP/2 PING wakeups on mobile (WriteByteTimeout + NWPathMonitor detect dead paths).
\t\tpingInterval := time.Duration(0)
\t\tif keepAlivePeriod > 0 {
\t\t\tpingInterval = max(keepAlivePeriod, 120*time.Second)
\t\t}
\t\tvar h2Only http.Protocols
\t\th2Only.SetHTTP2(true)
\t\ttransport = &http.Transport{
\t\t\tDialTLSContext: func(ctxInner context.Context, network string, addr string) (net.Conn, error) {
\t\t\t\tc, err := dialContext(ctxInner)
\t\t\t\tif err != nil {
\t\t\t\t\treturn nil, err
\t\t\t\t}
\t\t\t\treturn client.mobileConn(c), nil
\t\t\t},
\t\t\tProtocols:           &h2Only,
\t\t\tMaxIdleConns:        2,
\t\t\tMaxIdleConnsPerHost: 2,
\t\t\tMaxConnsPerHost:     3,
\t\t\tIdleConnTimeout:     60 * time.Second,
\t\t\tHTTP2: &http.HTTP2Config{
\t\t\t\tMaxReadFrameSize:              16 << 10,
\t\t\t\tMaxReceiveBufferPerConnection: 256 << 10,
\t\t\t\tMaxReceiveBufferPerStream:     64 << 10,
\t\t\t\tMaxDecoderHeaderTableSize:     4096,
\t\t\t\tMaxEncoderHeaderTableSize:     4096,
\t\t\t\tSendPingTimeout:               pingInterval,
\t\t\t\tPingTimeout:                   10 * time.Second,
\t\t\t\tWriteByteTimeout:              20 * time.Second,
\t\t\t},
\t\t}""")
replace_exact("transport/internet/splithttp/dialer.go", '\t"golang.org/x/net/http2"\n', '')
# Close raw TCP socket on uTLS handshake failure in splithttp, and release remainder on packet-up abort.
replace_exact("transport/internet/splithttp/dialer.go", """\t\t\t\tif err := conn.(*tls.UConn).HandshakeContext(ctxInner); err != nil {
\t\t\t\t\treturn nil, err
\t\t\t\t}""", """\t\t\t\tif err := conn.(*tls.UConn).HandshakeContext(ctxInner); err != nil {
\t\t\t\t\t_ = conn.Close()
\t\t\t\t\treturn nil, err
\t\t\t\t}""")
replace_exact("transport/internet/splithttp/dialer.go", """\t\t\t\tif _, ok := dynamicHTTPClient.(*DefaultDialerClient); ok {
\t\t\t\t\t<-wroteRequest.Wait()
\t\t\t\t}
\t\t\t}
\t\t}""", """\t\t\t\tif _, ok := dynamicHTTPClient.(*DefaultDialerClient); ok {
\t\t\t\t\t<-wroteRequest.Wait()
\t\t\t\t}
\t\t\t}
\t\t\tbuf.ReleaseMulti(remainder)
\t\t}""")
# Do not copy protobuf MessageState on pool creation. Only the pinned
# work copy is affected. Transfer the existing immutable config pointer and
# keep the mobile limits on every transport that used the patched constructor.
mux = "transport/internet/splithttp/mux.go"
replace_exact(mux, "xmuxConfig  XmuxConfig", "xmuxConfig  *XmuxConfig")
replace_exact(mux, "func NewXmuxManager(xmuxConfig XmuxConfig, newConnFunc func() XmuxConn) *XmuxManager {",
              """func NewMobileXmuxManager(config *XmuxConfig, newConn func() XmuxConn) *XmuxManager {
	m := NewXmuxManager(config, newConn)
	if m.concurrency > 0 && m.concurrency < 64 { m.concurrency = 64 }
	if m.connections > 1 { m.connections = 1 }
	return m
}

func NewXmuxManager(xmuxConfig *XmuxConfig, newConnFunc func() XmuxConn) *XmuxManager {
	if xmuxConfig == nil { xmuxConfig = &XmuxConfig{} }""")
replace_exact("transport/internet/splithttp/dialer.go", """		var xmuxConfig XmuxConfig
		if transportConfig.Xmux != nil {
			xmuxConfig = *transportConfig.Xmux
		}

		xmuxManager = NewXmuxManager(xmuxConfig,""",
              """		xmuxManager = NewMobileXmuxManager(transportConfig.Xmux,""")
replace_exact("transport/internet/xdrive/client.go", """	var xmuxConfig splithttp.XmuxConfig
	if config != nil {
		xmuxConfig = *config
	}
	return &connPool{xmux: splithttp.NewXmuxManager(xmuxConfig,""",
              """	return &connPool{xmux: splithttp.NewMobileXmuxManager(config,""")
replace_exact("proxy/masque/client.go", "splithttp.NewXmuxManager(*xmuxConfig,",
              "splithttp.NewMobileXmuxManager(xmuxConfig,")
# Adapt upstream test callers to the pointer signature, preserving assertions.
replace_exact("proxy/masque/client_test.go", "NewXmuxManager(splithttp.XmuxConfig{",
              "NewXmuxManager(&splithttp.XmuxConfig{")
replace_exact("transport/internet/splithttp/mux_test.go", "NewXmuxManager(xmuxConfig,",
              "NewXmuxManager(&xmuxConfig,", expected=5)
# Erase references beyond len, including the last client when only looking up
# an existing pool. The common single eligible client needs no random choice.
replace_exact(mux, '"math/big"', '"math/big"\n\t"slices"')
replace_exact(mux, "append(m.xmuxClients[:i], m.xmuxClients[i+1:]...)",
              "slices.Delete(m.xmuxClients, i, i+1)")
replace_exact(mux, "xmuxClients := make([]*XmuxClient, 0)",
              "var candidates [4]*XmuxClient\n\txmuxClients := candidates[:0]")
replace_exact(mux, """	i, _ := rand.Int(rand.Reader, big.NewInt(int64(len(xmuxClients))))
	xmuxClient := xmuxClients[i.Int64()]""", """	xmuxClient := xmuxClients[0]
	if len(xmuxClients) > 1 {
		i, _ := rand.Int(rand.Reader, big.NewInt(int64(len(xmuxClients))))
		xmuxClient = xmuxClients[i.Int64()]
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
replace_exact(split_runtime, "func (c runtimeRequestContext) Done() <-chan struct{}",
              """// WithoutCancel preserves the stream's trace and session. Fall back to
// the owner for its cancellation chain so WithCancel can attach directly
// without a separate propagation goroutine for every live HTTP stream.
func (c runtimeRequestContext) Value(key any) any {
	if v := c.Context.Value(key); v != nil {
		return v
	}
	return c.lifetime.Value(key)
}

func (c runtimeRequestContext) Done() <-chan struct{}""")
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

# A canceled OpenStream used to overwrite its named return values while the
# HTTP goroutine still referenced them. GotConn may also run again on retry.
split_client = "transport/internet/splithttp/client.go"
replace_exact(split_client, "(wrc io.ReadCloser, remoteAddr, localAddr net.Addr, err error)",
              "(io.ReadCloser, net.Addr, net.Addr, error)")
replace_exact(split_client, """\tgotConn := done.New()
\tctx = httptrace.WithClientTrace(ctx, &httptrace.ClientTrace{
\t\tGotConn: func(connInfo httptrace.GotConnInfo) {
\t\t\tremoteAddr = connInfo.Conn.RemoteAddr()
\t\t\tlocalAddr = connInfo.Conn.LocalAddr()
\t\t\tgotConn.Close()
\t\t},
\t})""", """\ttype result struct {
\t\tremote, local net.Addr
\t\terr error
\t}
\tready := make(chan result, 1)
\tvar once sync.Once
\tconnecting := mobileevents.Connect.Start()
\treport := func(r result) { once.Do(func() {
\t\tcode := 0
\t\tif r.err == context.Canceled { code = -2 } else if r.err != nil { code = -1 }
\t\tready <- r
\t\tmobileevents.Connect.End(connecting, code)
\t}) }
\tctx = httptrace.WithClientTrace(ctx, &httptrace.ClientTrace{
\t\tGotConn: func(info httptrace.GotConnInfo) {
\t\t\tif upload, ok := body.(*mobileH2Reader); ok {
\t\t\t\tupload.progress.attach(info.Conn)
\t\t\t}
\t\t\treport(result{remote: info.Conn.RemoteAddr(), local: info.Conn.LocalAddr()})
\t\t},
\t})""")
replace_exact(split_client, """\treq, err := http.NewRequestWithContext(c.requestContext(ctx), method, url, body)
\tif err != nil {
\t\terrors.LogInfoInner(ctx, err, "failed to create HTTP request for "+url)
\t\treturn nil, nil, nil, err
\t}
\tc.transportConfig.FillStreamRequest(req, sessionId, "")

\twrc = &WaitReadCloser{wait: done.New()}""", """\tstreamCtx, streamCancel := context.WithCancel(c.requestContext(ctx))
\treq, err := http.NewRequestWithContext(streamCtx, method, url, body)
\tif err != nil {
\t\treport(result{err: err})
\t\tstreamCancel()
\t\terrors.LogInfoInner(ctx, err, "failed to create HTTP request for "+url)
\t\treturn nil, nil, nil, err
\t}
\tc.transportConfig.FillStreamRequest(req, sessionId, "")

\twrc := &WaitReadCloser{wait: done.New(), cancel: streamCancel}""")
replace_exact(split_client, """\tgo func() {
\t\tresp, err := c.client.Do(req)""", """\tgo func() {
\t\tresp, err := c.mobileResponse(req, mobileevents.Headers, uploadOnly)""")
replace_exact(split_client, """if c.httpVersion != "1.1" {
\t\tresp, err := c.client.Do(req)""", """if c.httpVersion != "1.1" {
\t\tresp, err := c.mobileResponse(req, mobileevents.Post, false)""")
replace_exact(split_client, """\t\tio.Copy(io.Discard, resp.Body)
\t\tdefer resp.Body.Close()""", """\t\t_ = drainMobileReply(postCtx, resp)
\t\tdefer resp.Body.Close()""")
replace_exact(split_client, "if !uploadOnly { // stream-down is enough",
              "if !uploadOnly && streamCtx.Err() == nil { // don't retire a sibling on local close")
replace_exact(split_client, "gotConn.Close()", """if streamCtx.Err() != nil {
\t\t\t\treport(result{err: streamCtx.Err()})
\t\t\t} else {
\t\t\t\treport(result{err: err})
\t\t\t}""")
replace_exact(split_client, "wrc.(*WaitReadCloser).Set(resp.Body)", "wrc.Set(resp.Body)")
replace_exact(split_client, """\t<-gotConn.Wait()
\treturn""", """\tselect {
\tcase r := <-ready:
\t\tif r.err != nil { return nil, nil, nil, r.err }
\t\tif ctx.Err() == nil { return wrc, r.remote, r.local, nil }
\tcase <-ctx.Done():
\t}
\twrc.Close()
\treturn nil, nil, nil, ctx.Err()""")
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

# A POST can be stuck waiting for headers or EOF long after its stream has
# closed. Keep WroteRequest pacing, detached callers, and per-client leases.
shutil.copyfile(Path(__file__).with_name("mobile_http.go"), "transport/internet/splithttp/mobile_http.go")
split_dialer = "transport/internet/splithttp/dialer.go"
shutil.copyfile(Path(__file__).with_name("mobile_h2_progress.go"), "transport/internet/splithttp/mobile_h2_progress.go")
shutil.copyfile(Path(__file__).with_name("mobile_h2_pipe.go"), "transport/internet/splithttp/mobile_h2_pipe.go")
replace_exact(split_client, "type DefaultDialerClient struct {",
              "type DefaultDialerClient struct {\n\tmobileSockets mobileH2Group")
replace_exact(split_dialer, "var transport http.RoundTripper",
              "var client *DefaultDialerClient\n\tvar transport http.RoundTripper")
replace_exact(split_dialer, "client := &DefaultDialerClient{", "client = &DefaultDialerClient{")
replace_exact(split_dialer, "reader, writer := io.Pipe()", """var reader io.ReadCloser
	var writer io.WriteCloser
	if _, native := httpClient.(*DefaultDialerClient); native && httpVersion == "2" && (mode == "stream-one" || mode == "stream-up") {
		reader, writer = newMobileH2Pipe()
	} else {
		reader, writer = io.Pipe()
	}""")
# stream-up owns a second request in addition to the download. Retain its
# cancel handle until the logical connection is fully closed.
replace_exact("transport/internet/splithttp/connection.go", "type splitConn struct {",
              "type splitConn struct {\n\tupload io.ReadCloser")
replace_exact("transport/internet/splithttp/connection.go", "err := common.Close(c.writer)",
              "err := common.Close(c.writer)\n\tcommon.Close(c.upload)")
replace_exact(split_dialer, "_, _, _, err = httpClient.OpenStream(",
              "conn.upload, _, _, err = httpClient.OpenStream(")
replace_exact(split_dialer, "var closed atomic.Int32", """var closed atomic.Int32
\tvar posts *mobilePostDrain""")
replace_exact(split_dialer, """\t\t\tif xmuxClient != nil {
\t\t\t\txmuxClient.DoneRunning()""", """\t\t\tif posts != nil {
\t\t\t\tposts.finish(false)
\t\t\t} else if xmuxClient != nil {
\t\t\t\txmuxClient.DoneRunning()""")
replace_exact(split_dialer, """\tgo func() {
\t\tvar seq int64""", """\tposts = newMobilePostDrain(xmuxClient)
\tgo func() {
\t\tdefer posts.finish(true)
\t\tctx := context.WithValue(ctx, mobilePostKey{}, posts)
\t\tvar seq int64""")
replace_exact(split_dialer, """\t\t\t\tif scMinPostsIntervalMs.From > 0 {
\t\t\t\t\ttime.Sleep(time.Duration(scMinPostsIntervalMs.rand())*time.Millisecond - time.Since(lastWrite))
\t\t\t\t}""", """\t\t\t\tvar delay time.Duration
\t\t\t\tif scMinPostsIntervalMs.From > 0 {
\t\t\t\t\tdelay = time.Duration(scMinPostsIntervalMs.rand())*time.Millisecond - time.Since(lastWrite)
\t\t\t\t}
\t\t\t\tif !posts.wait(delay) {
\t\t\t\t\tbuf.ReleaseMulti(chunk)
\t\t\t\t\tbuf.ReleaseMulti(remainder)
\t\t\t\t\tuploadPipeReader.Interrupt()
\t\t\t\t\treturn
\t\t\t\t}""")
replace_exact(split_dialer, """\t\t\t\t\t\terrors.LogInfoInner(ctx, err, "failed to send upload")""",
              """\t\t\t\t\t\tif !posts.timedOut() { errors.LogInfoInner(ctx, err, "failed to send upload") }""")
replace_exact(split_client, """\treq, err := http.NewRequestWithContext(c.requestContext(ctx), method, url, nil)
\tif err != nil {
\t\treturn err""", """\tpostCtx, finish := c.mobilePostContext(ctx)
\tdefer finish()
\treq, err := http.NewRequestWithContext(postCtx, method, url, nil)
\tif err != nil {
\t\tbuf.ReleaseMulti(payload)
\t\treturn err""")
replace_exact(split_client, """\t\t\tc.closed.Store(true)
\t\t\treturn err""", """\t\t\tif postCtx.Err() == nil { c.closed.Store(true) }
\t\t\treturn err""")
# Raw H1 uploads used a GC-discardable sync.Pool of live sockets, never
# counted pending replies, and fired WroteRequest before starting a dial.
for dep in ("bytes", "fmt"):
    replace_exact(split_client, f'\t"{dep}"\n', '')
replace_exact(split_client, """\t// pool of net.Conn, created using dialUploadConn
\tuploadRawPool  *sync.Pool""", "\th1Uploads mobileH1Uploads")
replace_exact(split_dialer, "\t\tuploadRawPool:  &sync.Pool{},\n", "")
h1_source = Path(split_client).read_text(encoding="utf-8")
h1_start = h1_source.index("\t\t// stringify the entire HTTP/1.1 request")
h1_last = "\t\tc.uploadRawPool.Put(uploadConn)"
h1_end = h1_source.index(h1_last, h1_start) + len(h1_last)
replace_exact(split_client, h1_source[h1_start:h1_end], "\t\treturn c.postMobileH1(req)")
replace_exact(split_client, "\t\tc.client.CloseIdleConnections()",
              "\t\tc.h1Uploads.close()\n\t\tc.client.CloseIdleConnections()")

# The upload pipe accounts for payload bytes. Avoid retaining one full
# Xray buffer for every short write while the HTTP client is backlogged.
for source in ("mobile_upload.go", "mobile_upload_test.go"):
    shutil.copyfile(Path(__file__).with_name(source), Path("transport/internet/splithttp", source))
replace_exact("transport/internet/splithttp/dialer.go", """func (w uploadWriter) Write(b []byte) (int, error) {
\t/*
\t\tcapacity := int(w.maxLen - w.Len())
\t\tif capacity > 0 && capacity < len(b) {
\t\t\tb = b[:capacity]
\t\t}
\t*/

\tbuffer := buf.MultiBufferContainer{}
\tcommon.Must2(buffer.Write(b))

\tvar writed int
\tfor _, buff := range buffer.MultiBuffer {
\t\tn := int(buff.Len())
\t\terr := w.WriteMultiBuffer(buf.MultiBuffer{buff})
\t\tif err != nil {
\t\t\treturn writed, err
\t\t}
\t\twrited += n
\t}
\treturn writed, nil
}""", """func (w uploadWriter) Write(b []byte) (int, error) {
\treturn w.writeMobileUpload(b)
}""")

# 9b. Cap gRPC HTTP/2 windows (disabling 16 MiB dynamic BDP growth), disable PermitWithoutStream wakelock,
# and clear retained protobuf backing slices in hunkconn/multiconn once handed off.
replace_exact("transport/internet/grpc/dial.go", """\tif grpcSettings.IdleTimeout > 0 || grpcSettings.HealthCheckTimeout > 0 || grpcSettings.PermitWithoutStream {
\t\tdialOptions = append(dialOptions, grpc.WithKeepaliveParams(keepalive.ClientParameters{
\t\t\tTime:                time.Second * time.Duration(grpcSettings.IdleTimeout),
\t\t\tTimeout:             time.Second * time.Duration(grpcSettings.HealthCheckTimeout),
\t\t\tPermitWithoutStream: grpcSettings.PermitWithoutStream,
\t\t}))
\t}

\tif grpcSettings.InitialWindowsSize > 0 {
\t\tdialOptions = append(dialOptions, grpc.WithInitialWindowSize(grpcSettings.InitialWindowsSize))
\t}""", """\tif grpcSettings.IdleTimeout > 0 || grpcSettings.HealthCheckTimeout > 0 {
\t\tidleSec := grpcSettings.IdleTimeout
\t\tif idleSec > 0 && idleSec < 120 {
\t\t\tidleSec = 120
\t\t}
\t\tdialOptions = append(dialOptions, grpc.WithKeepaliveParams(keepalive.ClientParameters{
\t\t\tTime:                time.Second * time.Duration(idleSec),
\t\t\tTimeout:             time.Second * time.Duration(grpcSettings.HealthCheckTimeout),
\t\t\tPermitWithoutStream: false,
\t\t}))
\t}

\tstreamWin := int32(32 << 10)
\tif grpcSettings.InitialWindowsSize > 0 && grpcSettings.InitialWindowsSize < streamWin {
\t\tstreamWin = grpcSettings.InitialWindowsSize
\t}
\tdialOptions = append(dialOptions,
\t\tgrpc.WithInitialConnWindowSize(256<<10),
\t\tgrpc.WithInitialWindowSize(streamWin),
\t\tgrpc.WithReadBufferSize(16<<10),
\t\tgrpc.WithWriteBufferSize(16<<10),
\t)""")
replace_exact("transport/internet/grpc/encoding/hunkconn.go", """\tif cap(h.buf) >= buf.Size {
\t\tb := h.buf
\t\th.index = len(h.buf)
\t\treturn buf.MultiBuffer{buf.NewExisted(b)}, nil
\t}""", """\tif cap(h.buf) >= buf.Size {
\t\tb := h.buf
\t\th.buf = nil
\t\th.index = 0
\t\treturn buf.MultiBuffer{buf.NewExisted(b)}, nil
\t}""")
replace_exact("transport/internet/grpc/encoding/multiconn.go", """\t\t\tmb = append(mb, nb)
\t\t}

\t}
\treturn mb, nil""", """\t\t\tmb = append(mb, nb)
\t\t}

\t}
\th.buf = nil
\treturn mb, nil""")

# 10. Cap DoH HTTP/2 buffers (64 KiB conn / 16 KiB stream / 16 KiB frame), disable idle 30s PING wakeup,
# cap response body size (64 KiB), bound dohRuntime.close() wait to 750ms, and register DoH servers for trim/reset.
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
\t\t\t\tSendPingTimeout:               0,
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
replace_exact("app/dns/nameserver_doh.go", "\treturn io.ReadAll(resp.Body)", "\treturn io.ReadAll(io.LimitReader(resp.Body, 64<<10))")
replace_exact("app/dns/nameserver_doh.go", "\treturn s\n}", "\tregisterDoHServer(s)\n\treturn s\n}")
replace_exact("app/dns/idrug_runtime.go", """import (
\t"context"
\t"errors"
\t"net"
\t"sync"
)""", """import (
\t"context"
\t"errors"
\t"net"
\t"sync"
\t"time"
)""")
replace_exact("app/dns/idrug_runtime.go", """\tconnections map[*dohRuntimeConn]struct{}
\tpending     sync.WaitGroup
}""", """\tconnections map[*dohRuntimeConn]struct{}
\tpending     int
\tdrained     chan struct{}
}""")
replace_exact("app/dns/idrug_runtime.go", """\tr.pending.Add(1)
\tr.mu.Unlock()
\tchild, cancel := context.WithCancel(ctx)
\tstop := context.AfterFunc(r.ctx, cancel)
\treturn child, func() { stop(); cancel(); r.pending.Done() }, nil""", """\tr.pending++
\tr.mu.Unlock()
\tchild, cancel := context.WithCancel(ctx)
\tstop := context.AfterFunc(r.ctx, cancel)
\treturn child, func() {
\t\tstop()
\t\tcancel()
\t\tr.mu.Lock()
\t\tr.pending--
\t\tdrained := r.drained
\t\tif r.pending == 0 && drained != nil {
\t\t\tr.drained = nil
\t\t} else {
\t\t\tdrained = nil
\t\t}
\t\tr.mu.Unlock()
\t\tif drained != nil {
\t\t\tclose(drained)
\t\t}
\t}, nil""")
replace_exact("app/dns/idrug_runtime.go", """func (r *dohRuntime) close() {
\tr.mu.Lock()
\tr.closed = true
\tr.cancel()
\tconnections := make([]*dohRuntimeConn, 0, len(r.connections))
\tfor conn := range r.connections {
\t\tconnections = append(connections, conn)
\t}
\tr.mu.Unlock()
\tfor _, conn := range connections {
\t\tconn.Close()
\t}
\tr.pending.Wait()
}""", """func (r *dohRuntime) resetConnections() {
\tr.mu.Lock()
\tconnections := make([]*dohRuntimeConn, 0, len(r.connections))
\tfor conn := range r.connections {
\t\tconnections = append(connections, conn)
\t}
\tr.mu.Unlock()
\tfor _, conn := range connections {
\t\t_ = conn.Close()
\t}
}

func (r *dohRuntime) close() {
\tr.mu.Lock()
\tr.closed = true
\tr.cancel()
\tconnections := make([]*dohRuntimeConn, 0, len(r.connections))
\tfor conn := range r.connections {
\t\tconnections = append(connections, conn)
\t}
\tvar drained chan struct{}
\tif r.pending > 0 {
\t\tif r.drained == nil {
\t\t\tr.drained = make(chan struct{})
\t\t}
\t\tdrained = r.drained
\t}
\tr.mu.Unlock()
\tfor _, conn := range connections {
\t\tconn.Close()
\t}
\tif drained == nil {
\t\treturn
\t}
\ttimer := time.NewTimer(750 * time.Millisecond)
\tdefer timer.Stop()
\tselect {
\tcase <-drained:
\tcase <-timer.C:
\t}
}""")
replace_exact("app/dns/idrug_runtime.go", """func (s *DoHNameServer) Close() error {
\ts.runtime.close()
\ts.httpClient.CloseIdleConnections()
\treturn nil
}""", """func (s *DoHNameServer) Close() error {
\tunregisterDoHServer(s)
\ts.runtime.close()
\ts.httpClient.CloseIdleConnections()
\treturn nil
}""")
Path("app/dns/mobile_doh_h2.go").write_text("""package dns

import (
\t"crypto/tls"
\t"net"
\t"sync"
)

type mobileDoH2Conn struct {
\tnet.Conn
}

func (mobileDoH2Conn) ConnectionState() tls.ConnectionState {
\treturn tls.ConnectionState{NegotiatedProtocol: "h2", HandshakeComplete: true}
}

var mobileDoHServers = struct {
\tsync.Mutex
\tset map[*DoHNameServer]struct{}
}{set: make(map[*DoHNameServer]struct{})}

func registerDoHServer(s *DoHNameServer) {
\tmobileDoHServers.Lock()
\tmobileDoHServers.set[s] = struct{}{}
\tmobileDoHServers.Unlock()
}

func unregisterDoHServer(s *DoHNameServer) {
\tmobileDoHServers.Lock()
\tdelete(mobileDoHServers.set, s)
\tmobileDoHServers.Unlock()
}

func snapshotDoHServers() []*DoHNameServer {
\tmobileDoHServers.Lock()
\tout := make([]*DoHNameServer, 0, len(mobileDoHServers.set))
\tfor s := range mobileDoHServers.set {
\t\tout = append(out, s)
\t}
\tmobileDoHServers.Unlock()
\treturn out
}

// TrimIdleTransports closes idle DoH HTTP/2 connections during sleep/pressure.
func TrimIdleTransports() {
\tfor _, s := range snapshotDoHServers() {
\t\ts.httpClient.CloseIdleConnections()
\t}
}

// CloseRuntimeTransports closes active + idle DoH sockets on physical path changes.
func CloseRuntimeTransports() {
\tfor _, s := range snapshotDoHServers() {
\t\ts.runtime.resetConnections()
\t\ts.httpClient.CloseIdleConnections()
\t}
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
# Avoid per-DNS-lookup debug slice & fmt.Sprintf allocations in sortClients unless Debug logging is enabled.
replace_exact("app/dns/dns.go", '\t"github.com/xtls/xray-core/common/errors"\n', '\t"github.com/xtls/xray-core/common/errors"\n\t"github.com/xtls/xray-core/common/log"\n')
replace_exact("app/dns/dns.go", """func (s *DNS) sortClients(domain string) []*Client {
\tclients := make([]*Client, 0, len(s.clients))
\tclientUsed := make([]bool, len(s.clients))
\tclientNames := make([]string, 0, len(s.clients))
\tdomainRules := []string{}

\t// Priority domain matching
\thasMatch := false
\tif s.domainMatcher != nil {
\t\tmatchSlice := s.domainMatcher.Match(strings.ToLower(domain))
\t\tsort.Slice(matchSlice, func(i, j int) bool {
\t\t\treturn matchSlice[i] < matchSlice[j]
\t\t})
\t\tfor _, match := range matchSlice {
\t\t\tinfo := s.matcherInfos[match]
\t\t\tclient := s.clients[info.clientIdx]
\t\t\tdomainRule := info.domainRule
\t\t\tdomainRules = append(domainRules, fmt.Sprintf("%s(DNS idx:%d)", domainRule, info.clientIdx))
\t\t\tif clientUsed[info.clientIdx] {
\t\t\t\tcontinue
\t\t\t}
\t\t\tclientUsed[info.clientIdx] = true
\t\t\tclients = append(clients, client)
\t\t\tclientNames = append(clientNames, client.Name())
\t\t\thasMatch = true
\t\t\tif client.finalQuery {
\t\t\t\tlogDecision(s.ctx, domain, domainRules, clientNames)
\t\t\t\treturn clients
\t\t\t}
\t\t}
\t}

\tif !(s.disableFallback || s.disableFallbackIfMatch && hasMatch) {
\t\t// Default round-robin query
\t\tfor idx, client := range s.clients {
\t\t\tif clientUsed[idx] || client.skipFallback {
\t\t\t\tcontinue
\t\t\t}
\t\t\tclientUsed[idx] = true
\t\t\tclients = append(clients, client)
\t\t\tclientNames = append(clientNames, client.Name())
\t\t\tif client.finalQuery {
\t\t\t\tlogDecision(s.ctx, domain, domainRules, clientNames)
\t\t\t\treturn clients
\t\t\t}
\t\t}
\t}

\tlogDecision(s.ctx, domain, domainRules, clientNames)""", """func (s *DNS) sortClients(domain string) []*Client {
\tdebugLog := log.GetSeverity() >= log.Severity_Debug
\tclients := make([]*Client, 0, len(s.clients))
\tclientUsed := make([]bool, len(s.clients))
\tvar clientNames []string
\tvar domainRules []string

\t// Priority domain matching
\thasMatch := false
\tif s.domainMatcher != nil {
\t\tmatchSlice := s.domainMatcher.Match(strings.ToLower(domain))
\t\tsort.Slice(matchSlice, func(i, j int) bool {
\t\t\treturn matchSlice[i] < matchSlice[j]
\t\t})
\t\tfor _, match := range matchSlice {
\t\t\tinfo := s.matcherInfos[match]
\t\t\tclient := s.clients[info.clientIdx]
\t\t\tif debugLog {
\t\t\t\tdomainRules = append(domainRules, fmt.Sprintf("%s(DNS idx:%d)", info.domainRule, info.clientIdx))
\t\t\t}
\t\t\tif clientUsed[info.clientIdx] {
\t\t\t\tcontinue
\t\t\t}
\t\t\tclientUsed[info.clientIdx] = true
\t\t\tclients = append(clients, client)
\t\t\tif debugLog {
\t\t\t\tclientNames = append(clientNames, client.Name())
\t\t\t}
\t\t\thasMatch = true
\t\t\tif client.finalQuery {
\t\t\t\tif debugLog {
\t\t\t\t\tlogDecision(s.ctx, domain, domainRules, clientNames)
\t\t\t\t}
\t\t\t\treturn clients
\t\t\t}
\t\t}
\t}

\tif !(s.disableFallback || s.disableFallbackIfMatch && hasMatch) {
\t\t// Default round-robin query
\t\tfor idx, client := range s.clients {
\t\t\tif clientUsed[idx] || client.skipFallback {
\t\t\t\tcontinue
\t\t\t}
\t\t\tclientUsed[idx] = true
\t\t\tclients = append(clients, client)
\t\t\tif debugLog {
\t\t\t\tclientNames = append(clientNames, client.Name())
\t\t\t}
\t\t\tif client.finalQuery {
\t\t\t\tif debugLog {
\t\t\t\t\tlogDecision(s.ctx, domain, domainRules, clientNames)
\t\t\t\t}
\t\t\t\treturn clients
\t\t\t}
\t\t}
\t}

\tif debugLog {
\t\tlogDecision(s.ctx, domain, domainRules, clientNames)
\t}""")

# 11. Shrink DNS cache proactively on mobile, keep 300s interval (avoid 60s overnight wakeups) and skip while sleeping.
replace_exact("app/dns/cache_controller.go", """\t"github.com/xtls/xray-core/common/errors\"""", """\t"github.com/xtls/xray-core/common/errors"
\t"github.com/xtls/xray-core/common/idrugpath\"""")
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
replace_exact("app/dns/cache_controller.go", """func (c *CacheController) CacheCleanup() error {
\texpiredKeys, err := c.collectExpiredKeys()""", """func (c *CacheController) CacheCleanup() error {
\tif _, _, avail := idrugpath.Physical.Snapshot(); !avail {
\t\treturn nil
\t}
\texpiredKeys, err := c.collectExpiredKeys()""")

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

type syncDNSWriter struct {
\tmu sync.Mutex
\tw  dns_proto.MessageWriter
}

func (s *syncDNSWriter) WriteMessage(b *buf.Buffer) error {
\ts.mu.Lock()
\tdefer s.mu.Unlock()
\treturn s.w.WriteMessage(b)
}

type Handler struct {""")
replace_exact("proxy/dns/dns.go", """\tif srcNetwork == net.Network_TCP {
\t\treader = dns_proto.NewTCPReader(link.Reader)
\t\twriter = &dns_proto.TCPWriter{
\t\t\tWriter: link.Writer,
\t\t}
\t}""", """\tif srcNetwork == net.Network_TCP {
\t\treader = dns_proto.NewTCPReader(link.Reader)
\t\twriter = &syncDNSWriter{w: &dns_proto.TCPWriter{
\t\t\tWriter: link.Writer,
\t\t}}
\t}""")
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

\tvar inflight sync.WaitGroup
\trequest := func() error {
\t\tfor {
\t\t\tb, err := reader.ReadMessage()
\t\t\tif err == io.EOF {
\t\t\t\tif srcNetwork == net.Network_TCP {
\t\t\t\t\twaitDone := make(chan struct{})
\t\t\t\t\tgo func() {
\t\t\t\t\t\tinflight.Wait()
\t\t\t\t\t\tclose(waitDone)
\t\t\t\t\t}()
\t\t\t\t\tdrain := time.NewTimer(4 * time.Second)
\t\t\t\t\tselect {
\t\t\t\t\tcase <-waitDone:
\t\t\t\t\tcase <-drain.C:
\t\t\t\t\tcase <-ctx.Done():
\t\t\t\t\t}
\t\t\t\t\tdrain.Stop()
\t\t\t\t}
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
\t\t\t\t\t\tinflight.Add(1)
\t\t\t\t\t\tgo func() {
\t\t\t\t\t\t\tdefer inflight.Done()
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
\tlookupStarted := mobileevents.DNS.Start()
\tvar ips []net.IP""")
replace_exact("proxy/dns/dns.go", """\tif rCode == 0 && len(ips) == 0 && !go_errors.Is(err, dns.ErrEmptyResponse) {
\t\terrors.LogInfoInner(context.Background(), err, "ip query")
\t\treturn
\t}

\tb := buf.New()""", """\tif ctx.Err() != nil {
\t\tmobileevents.DNS.End(lookupStarted, -2)
\t\treturn
\t}
\t// LookupIP has already exhausted its fallback policy. Don't leave
\t// a live client waiting for a lost packet on a resolver failure.
\tlookupFailed := err != nil && rCode == 0 && len(ips) == 0 && !go_errors.Is(err, dns.ErrEmptyResponse)
\tif lookupFailed {
\t\terrors.LogInfoInner(context.Background(), err, "ip query")
\t\trCode = uint16(dnsmessage.RCodeServerFailure)
\t}
\tmobileevents.DNS.End(lookupStarted, int(rCode))

\tb := buf.New()""")
replace_exact("proxy/dns/dns.go", """\t\tAuthoritative:      true,
\t})
\tbuilder.EnableCompression()
\tcommon.Must(builder.StartQuestions())
\tcommon.Must(builder.Question(""", """\t\tAuthoritative:      !lookupFailed,
\t})
\tbuilder.EnableCompression()
\tcommon.Must(builder.StartQuestions())
\tcommon.Must(builder.Question(""")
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

# 15. Use Apple native system roots by default on iOS instead of parsing 1.5 MiB fallback CA bundle into Go heap,
# shrink TLS session cache, clear uTLS post-handshake state centrally, and close raw sockets on handshake failure.
replace_exact("transport/internet/tls/config_other.go",
              "\tif len(c.Certificate) == 0 {\n\t\treturn loadCA(c.UseSystemCa), nil\n\t}\n\n\tpool := loadCA(c.UseSystemCa).Clone()",
              "\tif len(c.Certificate) == 0 {\n\t\treturn loadCA(true), nil\n\t}\n\n\tpool := loadCA(true).Clone()")
replace_exact("transport/internet/tls/config.go",
              "var globalSessionCache = tls.NewLRUClientSessionCache(128)",
              "var globalSessionCache = tls.NewLRUClientSessionCache(16)")
replace_exact("transport/internet/tls/tls.go", """func (c *UConn) HandshakeContextServerName(ctx context.Context) string {""", """func (c *UConn) HandshakeContext(ctx context.Context) error {
\terr := c.UConn.HandshakeContext(ctx)
\tif err == nil {
\t\tc.Extensions = nil
\t\tc.HandshakeState = utls.PubClientHandshakeState{}
\t}
\treturn err
}

func (c *UConn) HandshakeContextServerName(ctx context.Context) string {""")
replace_exact("transport/internet/tcp/dialer.go", """\t\tif err != nil {
\t\t\tif isFromMitmVerify {
\t\t\t\treturn nil, errors.New("MITM freedom RAW TLS: failed to verify Domain Fronting certificate from " + mitmServerName).Base(err)
\t\t\t}
\t\t\treturn nil, err
\t\t}""", """\t\tif err != nil {
\t\t\t_ = conn.Close()
\t\t\tif isFromMitmVerify {
\t\t\t\treturn nil, errors.New("MITM freedom RAW TLS: failed to verify Domain Fronting certificate from " + mitmServerName).Base(err)
\t\t\t}
\t\t\treturn nil, err
\t\t}""")
replace_exact("transport/internet/websocket/dialer.go", """\t\t\t\tif err := cn.WebsocketHandshakeContext(ctx); err != nil {
\t\t\t\t\terrors.LogErrorInner(ctx, err, "failed to dial to "+addr)
\t\t\t\t\treturn nil, err
\t\t\t\t}
\t\t\t\tif !tlsConfig.InsecureSkipVerify {
\t\t\t\t\tif err := cn.VerifyHostname(tlsConfig.ServerName); err != nil {
\t\t\t\t\t\terrors.LogErrorInner(ctx, err, "failed to dial to "+addr)
\t\t\t\t\t\treturn nil, err
\t\t\t\t\t}
\t\t\t\t}""", """\t\t\t\tif err := cn.WebsocketHandshakeContext(ctx); err != nil {
\t\t\t\t\t_ = cn.Close()
\t\t\t\t\terrors.LogErrorInner(ctx, err, "failed to dial to "+addr)
\t\t\t\t\treturn nil, err
\t\t\t\t}
\t\t\t\tif !tlsConfig.InsecureSkipVerify {
\t\t\t\t\tif err := cn.VerifyHostname(tlsConfig.ServerName); err != nil {
\t\t\t\t\t\t_ = cn.Close()
\t\t\t\t\t\terrors.LogErrorInner(ctx, err, "failed to dial to "+addr)
\t\t\t\t\t\treturn nil, err
\t\t\t\t\t}
\t\t\t\t}""")
replace_exact("transport/internet/httpupgrade/dialer.go", """\t\t\tif err := conn.(*tls.UConn).WebsocketHandshakeContext(ctx); err != nil {
\t\t\t\treturn nil, err
\t\t\t}""", """\t\t\tif err := conn.(*tls.UConn).WebsocketHandshakeContext(ctx); err != nil {
\t\t\t\t_ = conn.Close()
\t\t\t\treturn nil, err
\t\t\t}""")

# 16. Release uTLS post-handshake state after REALITY handshake succeeds AND disable unbounded
# fallback Spider (io.ReadAll + leaked H2 conn + global maps) that Jetsam-kills 50 MiB NE on captive portals.
replace_exact("transport/internet/reality/reality.go", """\tif err := uConn.HandshakeContext(ctx); err != nil {
\t\treturn nil, err
\t}""", """\tif err := uConn.HandshakeContext(ctx); err != nil {
\t\t_ = uConn.Close()
\t\treturn nil, err
\t}
\tuConn.Extensions = nil
\tuConn.HandshakeState = utls.PubClientHandshakeState{}""")
replace_exact("transport/internet/reality/reality.go", """\tif !uConn.Verified {
\t\terrors.LogError(ctx, "REALITY: received real certificate (potential MITM or redirection)")
\t\tgo func() {""", """\tif !uConn.Verified {
\t\terrors.LogError(ctx, "REALITY: received real certificate (potential MITM or redirection)")
\t\t_ = uConn.Close()
\t\treturn nil, errors.New("REALITY: processed invalid connection")
\t}
\tif false {
\t\tgo func() {""")

# 17. Observatory probes: disable keep-alives & HTTP/2, and enforce max(interval, 60s) minimum gap
# between sweeps so brief pocket wakes never probe every 61s when probeInterval is 300s.
replace_exact("app/observatory/observer.go", """ interval:=time.Second*10
 if o.config.ProbeInterval!=0 { interval=time.Duration(o.config.ProbeInterval) }
 for o.ctx.Err()==nil {
  epoch, changed, available:=idrugpath.Physical.Snapshot()
  if !available {select {case <-changed:continue; case <-o.ctx.Done():return}}
  hs,ok:=o.ohm.(outbound.HandlerSelector); if !ok{return}""", """ interval:=time.Second*10
 if o.config.ProbeInterval!=0 { interval=time.Duration(o.config.ProbeInterval) }
 minGap := max(interval, 60*time.Second)
 var lastProbe time.Time
 for o.ctx.Err()==nil {
  epoch, changed, available:=idrugpath.Physical.Snapshot()
  if !available {select {case <-changed:continue; case <-o.ctx.Done():return}}
  if !lastProbe.IsZero() {
   if wait := minGap - time.Since(lastProbe); wait > 0 {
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

print("patch-retry.py: applying mobile radio/policy/timer hardening (patches 19-20)...")

# 19. Disable Chrome's hardcoded 45s OS SO_KEEPALIVE on outbound TCP sockets (major standby radio wakelock)
# and fix upstream Xray's swapped TCP_KEEPALIVE / sysTCP_KEEPINTVL bug on Darwin.
replace_exact("transport/internet/system_dialer.go", """\t// Chrome defaults
\tkeepAliveConfig := net.KeepAliveConfig{
\t\tEnable:   true,
\t\tIdle:     45 * time.Second,
\t\tInterval: 45 * time.Second,
\t\tCount:    -1,
\t}
\tkeepAlive := time.Duration(0)""", """\t// Disable OS TCP keepalive probes by default on iOS to prevent 45s cellular/Wi-Fi standby wakeups.
\tkeepAliveConfig := net.KeepAliveConfig{
\t\tEnable:   false,
\t\tIdle:     45 * time.Second,
\t\tInterval: 45 * time.Second,
\t\tCount:    -1,
\t}
\tkeepAlive := time.Duration(-1)""")
replace_exact("transport/internet/system_dialer.go", """\t\tif sockopt.TcpKeepAliveIdle > 0 {
\t\t\tkeepAliveConfig.Idle = time.Duration(sockopt.TcpKeepAliveIdle) * time.Second
\t\t}""", """\t\tif sockopt.TcpKeepAliveIdle > 0 {
\t\t\tkeepAlive = 0
\t\t\tkeepAliveConfig.Enable = true
\t\t\tkeepAliveConfig.Idle = time.Duration(sockopt.TcpKeepAliveIdle) * time.Second
\t\t}""")
replace_exact("transport/internet/sockopt_darwin.go", """\t\t\tif config.TcpKeepAliveIdle > 0 {
\t\t\t\tif err := unix.SetsockoptInt(int(fd), unix.IPPROTO_TCP, unix.TCP_KEEPALIVE, int(config.TcpKeepAliveInterval)); err != nil {
\t\t\t\t\treturn errors.New("failed to set TCP_KEEPINTVL", err)
\t\t\t\t}
\t\t\t}
\t\t\tif config.TcpKeepAliveInterval > 0 {
\t\t\t\tif err := unix.SetsockoptInt(int(fd), unix.IPPROTO_TCP, sysTCP_KEEPINTVL, int(config.TcpKeepAliveIdle)); err != nil {
\t\t\t\t\treturn errors.New("failed to set TCP_KEEPIDLE", err)
\t\t\t\t}
\t\t\t}""", """\t\t\tif config.TcpKeepAliveIdle > 0 {
\t\t\t\tif err := unix.SetsockoptInt(int(fd), unix.IPPROTO_TCP, unix.TCP_KEEPALIVE, int(config.TcpKeepAliveIdle)); err != nil {
\t\t\t\t\treturn errors.New("failed to set TCP_KEEPALIVE", err)
\t\t\t\t}
\t\t\t}
\t\t\tif config.TcpKeepAliveInterval > 0 {
\t\t\t\tif err := unix.SetsockoptInt(int(fd), unix.IPPROTO_TCP, sysTCP_KEEPINTVL, int(config.TcpKeepAliveInterval)); err != nil {
\t\t\t\t\treturn errors.New("failed to set TCP_KEEPINTVL", err)
\t\t\t\t}
\t\t\t}""", expected=2)

# 20. Apply mobile SessionDefault policy (so level!=0 profiles cannot escape 45s idle / 4s handshake),
# stop UDP blackhole from hoarding QUIC goroutines & UDP slots for 30-90s, and always stop ActivityTimer on exit.
replace_exact("features/policy/policy.go", """\t\t\tHandshake:      time.Second * 60,
\t\t\tConnectionIdle: time.Second * 300,
\t\t\tUplinkOnly:     time.Second * 1,
\t\t\tDownlinkOnly:   time.Second * 1,""", """\t\t\tHandshake:      time.Second * 4,
\t\t\tConnectionIdle: time.Second * 45,
\t\t\tUplinkOnly:     time.Second * 1,
\t\t\tDownlinkOnly:   time.Second * 2,""")
replace_exact("proxy/blackhole/blackhole.go", """\t// wait to drain all the possible incoming UDP data
\tif ob.Target.Network == net.Network_UDP {
\t\tctx, cancel := context.WithCancel(ctx)
\t\ttimer := signal.CancelAfterInactivity(ctx, func() {
\t\t\tcancel()
\t\t}, time.Duration(30+dice.Roll(61))*time.Second)
\t\tgo buf.Copy(link.Reader, buf.Discard, buf.UpdateActivity(timer))
\t\t<-ctx.Done()
\t}""", """\t// On mobile, release blocked UDP (e.g. QUIC/443) immediately instead of hoarding
\t// a goroutine, timer, and UDP admission slot for 30-90s.
\t_ = ob""")
replace_exact("proxy/blackhole/blackhole.go", '\t"github.com/xtls/xray-core/common/dice"\n', '')
replace_exact("proxy/blackhole/blackhole.go", '\t"github.com/xtls/xray-core/common/net"\n', '')
replace_exact("proxy/blackhole/blackhole.go", '\t"github.com/xtls/xray-core/common/signal"\n', '')
for proxy_path, tail in (
    ("proxy/vless/outbound/outbound.go", "}, sessionPolicy.Timeouts.ConnectionIdle)"),
    ("proxy/vmess/outbound/outbound.go", "}, sessionPolicy.Timeouts.ConnectionIdle)"),
    ("proxy/trojan/client.go", "}, sessionPolicy.Timeouts.ConnectionIdle)"),
    ("proxy/shadowsocks/client.go", "}, sessionPolicy.Timeouts.ConnectionIdle)"),
    ("proxy/freedom/freedom.go", "}, plcy.Timeouts.ConnectionIdle)"),
    ("proxy/socks/client.go", "}, p.Timeouts.ConnectionIdle)"),
    ("proxy/http/client.go", "}, p.Timeouts.ConnectionIdle)"),
):
    replace_exact(proxy_path, tail, tail + "\n\tdefer timer.SetTimeout(0)")

print("patch-retry.py: all 20 mobile memory/CPU/wakelock/logger/IPC patches applied cleanly.")

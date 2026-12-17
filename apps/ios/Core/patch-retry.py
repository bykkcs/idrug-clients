"""Apply only to the pinned iOS copy of Xray, before compilation."""
from pathlib import Path
import shutil

shutil.copyfile(Path(__file__).with_name("mobile_retry.go"), "common/retry/mobile_retry.go")
for proto in ("vless", "vmess", "socks", "shadowsocks", "http", "trojan"):
    outbound = proto in ("vless", "vmess")
    path = Path("proxy", proto, "outbound/outbound.go" if outbound else "client.go")
    step = 200 if outbound else 100
    before = f"retry.ExponentialBackoff(5, {step}).On(func() error {{"
    after = f"retry.MobileDial(ctx, 5, {step}, func() error {{"
    source = path.read_text()
    if source.count(before) != 1:
        raise SystemExit(f"Review dial cancellation in {path}")
    path.write_text(source.replace(before, after))


# The pinned TUN stack closes TCP and bound sockets but not the full-cone
# handler. Wake blocked readers, reject late packets, and cancel dispatches.
def replace_once(name, before, after):
    path = Path("proxy/tun", name)
    source = path.read_text()
    if source.count(before) != 1:
        raise SystemExit(f"Review TUN shutdown in {path}")
    path.write_text(source.replace(before, after))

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

# Charge buffers until consumed. Only teardown discards unread packets.
replace_once("udp_fullcone.go", "if q.closed || len(q.items) >= q.limit {",
             "if q.closed || len(q.items) >= q.limit || !reserveUDP(b.Cap(), len(q.items) == 0) {")
replace_once("udp_fullcone.go", "b := q.items[0]", "b := q.items[0]\n\t\t\treleaseUDP(b.Cap())")
replace_once("udp_fullcone.go", "\t\tu.udpConns[src] = conn", """\t\tconn.trackDNS(data, len(u.udpConns))
		if !conn.queue.push(data) {
			data.Release()
			return
		}
		u.udpConns[src] = conn""")
replace_once("udp_fullcone.go", "\t\tgo u.handleConnection(conn, dst)",
             "\t\tgo u.handleConnection(conn, dst)\n\t\treturn")
replace_once("udp_fullcone.go", "conn.queue.close()", "conn.queue.discard()")
replace_once("stack.go", "flow.queue.close()", "flow.queue.discard()")
replace_once("stack.go", "u.queue.close()\n\t}", "u.queue.discard()\n\t}")
replace_once("stack.go", "u.queue.close()\n\treturn nil", "u.queue.discard()\n\treturn nil")
for source in ("udp_mobile.go", "udp_budget_test.go", "tcp_load_test.go"):
    shutil.copyfile(Path(__file__).with_name(source), Path("proxy/tun", source))

# The system resolver rotates UDP source ports. Keep the hot set, then retire
# only single-query DNS flows after a matching reply has been written.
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

# On POSIX a nonblocking read may have to wait for the next burst. Keep
# adaptive readv throughput without pinning its buffers on every idle stream.
p = Path("common/buf/readv_reader.go")
text = p.read_text()
old = """	bs := r.alloc.Alloc()

	r.mr.Init(bs)
	var nBytes int32
	err := r.rawConn.Read(func(fd uintptr) bool {
		n := r.mr.Read(fd)
		if n < 0 {
			return false
		}

		nBytes = n
		return true
	})
	r.mr.Clear()"""
new = """	var bs MultiBuffer
	var nBytes int32
	err := r.rawConn.Read(func(fd uintptr) bool {
		bs = r.alloc.Alloc()
		r.mr.Init(bs)
		n := r.mr.Read(fd)
		r.mr.Clear()
		if n < 0 {
			// Return up to 64 KiB before the poller parks this stream.
			bs = ReleaseMulti(bs)
			return false
		}
		nBytes = n
		return true
	})"""
if text.count(old) != 1:
    raise SystemExit(f"Review POSIX readv buffer lifetime in {p}")
p.write_text(text.replace(old, new))

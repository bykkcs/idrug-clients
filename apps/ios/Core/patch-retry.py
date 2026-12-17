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

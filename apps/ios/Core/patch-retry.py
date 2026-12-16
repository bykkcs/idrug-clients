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

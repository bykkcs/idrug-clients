"""Connect the PacketTunnel streaming source to Go's HTTP/2 writer and pool."""

import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile


GO_VERSION = "go1.27.5"
TRANSPORT_SHA256 = "a9159a4e9d269dcd9f2523b6dc115c33a18274fbf0c6031b80f473daa61471cf"


def adapt_transport(data):
    """Keep normal requests on the original reader, retransmission and EOF paths."""
    text = data.decode("utf-8")
    reserve = "\tcc.streamsReserved++\n\treturn true\n}"
    start = text.index("\t// Scratch buffer for reading into & writing from.")
    end = text.index("\tvar sawEOF bool", start)
    original = text[start:end]
    read = "\t\tn, err := body.Read(buf)\n"
    finish = "\t}\n\n\tif sentEnd {"
    for needle in (reserve, original, read, finish):
        if text.count(needle) != 1:
            raise SystemExit(f"Unexpected HTTP/2 source at {needle[:40]!r}")
    # Keep existing reservations valid. Setting doNotReuse here would also
    # reject uploads already waiting for reqHeaderMu on this connection.
    field = "\tdoNotReuse       bool"
    can_take = "\treturn cc.canTakeNewRequestLocked()\n}"
    idle = "closeOnIdle := cc.singleUse || cc.doNotReuse ||"
    if text.count(field) != 1 or text.count(can_take) != 1 or text.count(idle) != 2:
        raise SystemExit("Unexpected HTTP/2 reservation lifecycle")
    text = text.replace(field, "\tmobileDraining   bool        // stop new reservations and drain existing streams\n" + field)
    text = text.replace(can_take, "\treturn !cc.mobileDraining && cc.canTakeNewRequestLocked()\n}")
    text = text.replace(idle, "closeOnIdle := cc.mobileDraining || cc.singleUse || cc.doNotReuse ||")
    text = text.replace(reserve, """\tif cc.mobileDraining {
		return false
	}
	if socket, ok := cc.tconn.(interface{ HTTP2CanReuse() bool }); ok && !cc.closed && !socket.HTTP2CanReuse() {
		cc.mobileDraining = true
		return false
	}
""" + reserve)
    # The body still goes through net/http's readTrackingBody. The extension
    # lends scratch only while the normal writer is moving actual bytes.
    fallback = "\n".join("\t" + line for line in original.replace("\tvar buf []byte\n", "").rstrip().splitlines())
    text = text.replace(original, """\tvar buf []byte
	source, streaming := req.Context.(interface {
		HTTP2UploadBuffer(int) []byte
		ReleaseHTTP2UploadBuffer()
	})
	streaming = streaming && !hasContentLen && req.GetBody == nil
	if streaming {
		defer source.ReleaseHTTP2UploadBuffer()
	} else {
""" + fallback + "\n\t}\n\n")
    text = text.replace(read, """\t\tif streaming {
			buf = source.HTTP2UploadBuffer(maxFrameSize)
		}
""" + read)
    text = text.replace(finish, """\t\tif streaming {
			buf = nil
			source.ReleaseHTTP2UploadBuffer()
		}
""" + finish)
    return text.encode("utf-8")


def publish(path, data):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as out:
        out.write(data)
    Path(out.name).replace(path)


def main(output):
    env = json.loads(subprocess.check_output(
        ["go", "env", "-json", "GOVERSION", "GOROOT", "GOMODCACHE"]
    ))
    if env["GOVERSION"] != GO_VERSION:
        raise SystemExit(f"Review the HTTP/2 overlay for {env['GOVERSION']}, expected {GO_VERSION}")
    goroot = Path(env["GOROOT"])
    cache = Path(env["GOMODCACHE"]).resolve()
    if cache == goroot.resolve() or cache in goroot.resolve().parents:
        raise SystemExit("Go forbids overlays in GOMODCACHE. Use a standalone Go 1.27.5 toolchain.")
    for protected in (goroot.resolve(), cache):
        if output == protected or protected in output.parents:
            raise SystemExit("The overlay output must be outside GOROOT and GOMODCACHE")

    source = goroot / "src/net/http/internal/http2/transport.go"
    data = source.read_bytes()
    if hashlib.sha256(data).hexdigest() != TRANSPORT_SHA256:
        raise SystemExit(f"Unexpected {GO_VERSION} HTTP/2 implementation in {source}")

    patched = adapt_transport(data)
    output.mkdir(parents=True, exist_ok=True)
    replacement = output / "transport.go"
    publish(replacement, patched)
    overlay = {"Replace": {str(source): str(replacement)}}
    publish(output / "overlay.json", json.dumps(overlay).encode("utf-8"))


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("usage: prepare-h2-overlay.py OUTPUT_DIRECTORY")
    main(Path(sys.argv[1]).resolve())

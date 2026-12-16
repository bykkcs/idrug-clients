"""Add timing to the pinned ZedSecure Windows helper without changing its commands."""
import sys
from pathlib import Path

path = Path(sys.argv[1])
source = path.read_text()
# Keep individual status checks for IPv4 routes and tracked bypass routes.
old_ipv6 = """                runCommand("netsh", "interface", "ipv6", "set", "interface", "interface=$index", "metric=1")
                routes6.forEach { netsh("interface", "ipv6", "add", "route", "prefix=$it", "interface=$index", "metric=1", "store=active") }"""
new_ipv6 = r"""                val commands = listOf("interface ipv6 set interface interface=$index metric=1") +
                    routes6.map { "interface ipv6 add route prefix=$it interface=$index metric=1 store=active" }
                val batched = runCatching {
                    val script = File.createTempFile("hev-ipv6-", ".txt", dir)
                    try {
                        script.writeText(commands.joinToString("\r\n", postfix = "\r\n"))
                        runCommand("netsh", "-f", script.absolutePath) == 0
                    } finally {
                        script.delete()
                    }
                }.getOrDefault(false)
                if (!batched) {
                    runCommand("netsh", "interface", "ipv6", "set", "interface", "interface=$index", "metric=1")
                    routes6.forEach { netsh("interface", "ipv6", "add", "route", "prefix=$it", "interface=$index", "metric=1", "store=active") }
                }"""
if old_ipv6 not in source:
    raise SystemExit("Unexpected upstream IPv6 route setup")
source = source.replace(old_ipv6, new_ipv6, 1)
start = source.index("        private fun hevUp(")
end = source.index("        private fun ", start + 25)
section = source[start:end]
if section.count("Thread.sleep(POLL_MS)") != 1:
    raise SystemExit("Unexpected upstream HEV adapter polling")
section = section.replace("Thread.sleep(POLL_MS)", "Thread.sleep(25L)", 1)
for anchor, label in (
    ("            stopHev()", "prepare"),
    ("            val deadline", "adapter"),
    ("            val index = adapter.index", "routes"),
    ("            if (dns.isNotEmpty())", "dns"),
):
    if anchor not in section:
        raise SystemExit(f"Unexpected upstream HEV code at {label}")
    section = section.replace(anchor, f'            mark("{label}")\n{anchor}', 1)
section = section.replace('            mark("prepare")', '''            var previous = System.nanoTime()
            var phase = "prepare"
            fun mark(next: String) {
                val now = System.nanoTime()
                runCatching {
                    val log = File(File(System.getenv("APPDATA"), "idrug-connections-rust"), "zedsecure-hev-timing.log")
                    log.parentFile.mkdirs()
                    log.appendText("${System.currentTimeMillis()} hevUp phase=$phase elapsedMs=${(now - previous) / 1_000_000}\\n")
                }
                phase = next
                previous = now
            }
            try {''', 1)
closing = section.rindex("        }")
section = section[:closing] + '''            } finally {
                mark("done")
            }
''' + section[closing:]
a = section.index("            try {\n") + len("            try {\n")
b = section.rindex("            } finally")
section = section[:a] + "".join("    " + line if line.strip() else line for line in section[a:b].splitlines(keepends=True)) + section[b:]
source = source[:start] + section + source[end:]
anchor = '                stop(p, HEV_STOP_WAIT_MS)\n                runCommand("ipconfig", "/flushdns")'
if anchor not in source:
    raise SystemExit("Unexpected upstream HEV shutdown code")
source = source.replace(anchor, """                val stopping = System.nanoTime()
                stop(p, HEV_STOP_WAIT_MS)
                val flushing = System.nanoTime()
                runCommand("ipconfig", "/flushdns")
                val done = System.nanoTime()
                runCatching {
                    val log = File(File(System.getenv("APPDATA"), "idrug-connections-rust"), "zedsecure-hev-timing.log")
                    log.parentFile.mkdirs()
                    log.appendText("${System.currentTimeMillis()} hevDown stopMs=${(flushing - stopping) / 1_000_000} flushDnsMs=${(done - flushing) / 1_000_000}\\n")
                }""", 1)
path.write_text(source)

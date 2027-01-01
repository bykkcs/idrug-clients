"""Bundle the same local scripts, in page order, for the offline demo."""
import base64
import gzip
import re
from pathlib import Path

root = Path(__file__).resolve().parents[1]
web = root / "web"


def uri(name, mime):
    encoded = base64.b64encode((web / name).read_bytes()).decode()
    return f"data:{mime};base64,{encoded}"


html = (web / "index.html").read_text().replace("brand.svg", uri("brand.svg", "image/svg+xml"))
def bundle_style(match):
    css = (web / match.group(1)).read_text()
    for font in ("latin.woff2", "cyrillic.woff2"):
        if font in css:
            css = css.replace(font, uri(font, "font/woff2"))
    return "<style>" + css + "</style>"


html = re.sub(r'<link rel="stylesheet" href="([a-z0-9-]+\.css)">', bundle_style, html)

adapter = (root / "scripts" / "offline.js").read_text()
adapter = adapter.replace("DEMO_FIXTURE", (web / "demo.json").read_text())
adapter = adapter.replace("SERVICE_CATALOG", (root / "internal/policy/catalog.json").read_text())
adapter += "\nconst portablePresets = " + (root / "presets.json").read_text() + ";"
sites = (root / "internal/policy/blocked.txt").read_bytes()
payload = base64.b64encode(gzip.compress(sites, compresslevel=9, mtime=0)).decode()
adapter += """
async function portableSmartSites() {
  const packed = Uint8Array.from(atob('DATA'), c => c.charCodeAt(0));
  const decoded = new Blob([packed]).stream().pipeThrough(new DecompressionStream("gzip"));
  return new Response(decoded).text();
}
""".replace('DATA',payload)
script_tag = re.compile(r'<script defer src="([a-z0-9-]+\.js)"></script>')
files = script_tag.findall(html)
if not files or files[-1] != "app.js":
    raise ValueError("Check local scripts in web/index.html")
html = script_tag.sub("", html)
code = "\n".join([adapter] + [(web / name).read_text() for name in files])
code = "const cudyPhoto = '" + uri("wr3000s.png", "image/png") + "';\n" + code
if "</script" in code.lower():
    raise ValueError("Unsafe closing tag in embedded script")
html = html.replace("</body>", "<script>" + code + "</script></body>")
for license_file in sorted(web.glob("*-LICENSE.txt")):
    html += "\n<!-- " + license_file.name + "\n" + license_file.read_text().replace("--", "—") + " -->"

out = root / "build" / "iDrug-Home.html"
out.parent.mkdir(exist_ok=True)
out.write_text(html)

"""Generate a private owner key once and stage its verifier for the local packages."""
import base64
import hashlib
import os
from pathlib import Path
import re
import secrets
import stat

os.umask(0o077)
root = Path(__file__).resolve().parents[1]
private = root / "build" / "private"
owner = Path(os.environ.get("IDRUG_OWNER_DIR", Path.home() / ".local" / "state" / "idrug-home"))
for folder in [owner, private]:
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    s = folder.lstat()
    if not stat.S_ISDIR(s.st_mode) or s.st_mode & 0o077 or s.st_uid != os.getuid():
        raise SystemExit("Нужна личная папка с правами 0700")
keyfile = owner / "iDrug-Home-key.txt"
verifier = private / "owner.sha256"
if keyfile.is_symlink() or verifier.is_symlink():
    raise SystemExit("Используйте обычные файлы")
if not keyfile.exists():
    if verifier.exists():
        raise SystemExit("Нет исходного ключа владельца. Существующая сборка не изменена.")
    raw = base64.b32encode(secrets.token_bytes(20)).decode("ascii")
    with keyfile.open("x", encoding="ascii") as output:
        os.fchmod(output.fileno(), 0o600)
        output.write("-".join(raw[i:i + 8] for i in range(0, 32, 8)) + "\n")

s = keyfile.stat()
if not stat.S_ISREG(s.st_mode) or s.st_mode & 0o077 or s.st_uid != os.getuid():
    raise SystemExit("Нужен личный файл ключа с правами 0600")
key = keyfile.read_text(encoding="ascii").strip().replace("-", "")
if not re.fullmatch("[A-Z2-7]{32}", key):
    raise SystemExit("Повреждён исходный ключ")
expected = hashlib.sha256(key.encode("ascii")).hexdigest() + "\n"
if verifier.exists():
    if verifier.read_text() != expected:
        raise SystemExit("Ключ отличается от прежнего, сборка остановлена")
else:
    with verifier.open("x", encoding="ascii") as out:
        os.fchmod(out.fileno(), 0o600)
        out.write(expected)
print("Местоположение ключа", keyfile)

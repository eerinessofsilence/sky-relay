#!/usr/bin/env python3
"""Проверки исходников и оболочки без доступа к экрану, службам и ключам."""
from pathlib import Path
import os
import plistlib
import re
import shutil
import subprocess
import tempfile
from urllib.parse import unquote

root = Path(__file__).resolve().parents[1]
os.chdir(root)
files = subprocess.check_output(["git", "ls-files", "-co", "--exclude-standard", "-z"]).decode().split("\0")
problems = []
secret = re.compile(rb"(?:\bsk[_-][a-zA-Z0-9_-]{20,}|gh[pousr]_[a-zA-Z0-9]{30,}|github_pat_[A-Za-z0-9_]{40,}|-----BEGIN [A-Z ]*PRIVATE KEY-----|/Users/[a-zA-Z0-9_.-]+/)")
for path in map(Path, filter(None, files)):
    if not path.exists():
        continue
    if path.is_symlink() or path.suffix in {".sqlite", ".key", ".pem", ".p12", ".png", ".wav", ".pcm"}:
        problems.append(f"Проверьте файл {path}")
        continue
    content = path.read_bytes()
    if secret.search(content):
        problems.append(f"Возможные частные данные в {path}")
    if path.suffix == ".md":
        for local in re.findall(r"\]\(([^)\s]+)\)", content.decode()):
            name = unquote(local.partition("#")[0])
            if not name or ":" in name:
                continue
            target = (path.parent / name).resolve()
            if root not in (target, *target.parents) or not target.exists():
                problems.append(f"Ссылка из {path} на {name}")
if problems:
    raise SystemExit("\n".join(problems))

version = plistlib.loads(Path("Packaging/Info.plist").read_bytes())["CFBundleShortVersionString"]
for page in ("README.md", "CHANGELOG.md", "SPEC.md", "docs/LIVE.md"):
    assert version in Path(page).read_text(), page
for command in ("skydive", "Packaging/build-app.sh"):
    subprocess.run(["/bin/sh", "-n", command], check=True)

with tempfile.TemporaryDirectory() as work:
    stub = Path(work) / ".build/Skydive Voice.app/Contents/MacOS/skydive-voice"
    stub.parent.mkdir(parents=True)
    stub.write_text('#!/bin/sh\nprintf "%s\\n" "$1"\n')
    stub.chmod(0o700)
    cli = Path(work) / "skydive"
    shutil.copy2("skydive", cli)
    # Даже ошибочный запуск open в этом тесте не должен открыть приложение.
    fake_open = Path(work) / "open"
    fake_open.write_text("#!/bin/sh\nexit 70\n")
    fake_open.chmod(0o700)
    env = {"PATH": work + ":/usr/bin:/bin"}
    cases = {"--stats --json": "stats-json", "--new-only": "new-only", "--on": "listen",
             "--off": "stop", "--version": "version", "--speed-en 1.05": "speed-en-1.05",
             "--volume-ru 0": "volume-ru-0", "--watch": "watch", "--doctor": "doctor",
             "--skip": "skip", "--queue latest": "queue-latest", "--codex on": "codex-on",
             "--hotkeys status": "hotkeys-status", "--output headphones": "output-headphones",
             "--voices": "voices", "--cache-clear": "cache-clear"}
    for args, expected in cases.items():
        assert subprocess.check_output([cli, *args.split()], env=env).decode().strip() == expected, args
    for args in ["--speed-ru 3", "--volume-en -1", "--off x", "--stats --verbose", "--output speaker",
                 "--queue unknown", "--codex enable", "--limit 150001", "--hotkeys"]:
        assert subprocess.run([cli, *args.split()], env=env, capture_output=True).returncode == 64, args
print("Версии, локальные ссылки, файлы и 24 сценария CLI проверены")

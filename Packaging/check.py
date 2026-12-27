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


def section_ids(markdown):
    """Простые ATX-заголовки наших руководств, включая повторяющиеся имена."""
    ids = set()
    for title in re.findall(r"^#{1,6} +(.+)$", markdown, re.MULTILINE):
        base = re.sub(r"[^\w -]", "", title.strip().lower()).replace(" ", "-")
        anchor = base
        suffix = 0
        while anchor in ids:
            suffix += 1
            anchor = f"{base}-{suffix}"
        ids.add(anchor)
    return ids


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
            link, _, section = local.partition("#")
            name = unquote(link)
            if ":" in name:
                continue
            target = (path.parent / name if name else path).resolve()
            if root not in (target, *target.parents) or not target.exists():
                problems.append(f"Ссылка из {path} на {name}")
            elif section and target.suffix == ".md" and unquote(section) not in section_ids(target.read_text()):
                problems.append(f"Раздел по ссылке из {path} не найден · {local}")
if problems:
    raise SystemExit("\n".join(problems))

version = plistlib.loads(Path("Packaging/Info.plist").read_bytes())["CFBundleShortVersionString"]
readmes = ("README.md", "README.ru.md", "README.uk.md")
examples = {}
for page in readmes:
    markdown = Path(page).read_text()
    selector = markdown.split("\n\n")[1]
    for other in readmes:
        if other != page:
            assert f"]({other})" in selector, f"Нет перехода из {page} в {other}"
    examples[page] = re.findall(r"```sh\n(.*?)\n```", markdown, re.S)
    assert examples[page] and examples[page] == examples[readmes[0]], f"Сверьте команды в {page}"
    for block in examples[page]:
        subprocess.run(["/bin/sh", "-n"], input=block, text=True, check=True)

for page in (*readmes, "CHANGELOG.md", "SPEC.md", "docs/LIVE.md"):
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
    help_text = subprocess.check_output([cli, "--help"], env=env, text=True)
    guide = Path("docs/LIVE.md").read_text()
    options = set(re.findall(r"--[a-z][a-z-]*", help_text))
    documented = set(re.findall(r"--[a-z][a-z-]*", guide))
    assert options <= documented, f"Нет в справочнике CLI · {options - documented}"
    fake_swift = Path(work) / "swift"
    fake_swift.write_text('#!/bin/sh\nprintf "%s\\n" "$*"\n')
    fake_swift.chmod(0o700)
    for mode in ("", "--silent", "--render-only"):
        args = [cli, "--demo"] + ([mode] if mode else [])
        expected = ("run -c release sky-relay-demo " + mode).strip()
        assert subprocess.check_output(args, env=env, text=True).strip() == expected
        assert mode in options or not mode, f"Нет в --help · {mode}"
    cases = {"--stats --json": "stats-json", "--new-only": "new-only", "--on": "listen",
             "--off": "stop", "--version": "version", "--speed-en 1.05": "speed-en-1.05",
             "--volume-ru 0": "volume-ru-0", "--watch": "watch", "--doctor": "doctor",
             "--skip": "skip", "--queue latest": "queue-latest", "--codex on": "codex-on",
             "--hotkeys status": "hotkeys-status", "--output headphones": "output-headphones",
             "--engine local": "engine-local", "--engine auto": "engine-auto", "--monitor": "monitor",
             "--explain": "explain", "--benchmark": "benchmark", "--replay --slow": "replay-slow",
             "--replay 2 --slow": "replay-2-slow", "--dictionary add ABC Эй": "dictionary",
             "--voices": "voices", "--cache-clear": "cache-clear"}
    cases.update({"--check": "check", "--setup": "setup", "--access": "access", "--status": "status",
                  "--once": "once", "--stop": "stop", "--pause": "pause", "--resume": "resume",
                  "--quit": "quit", "--usage": "usage", "--limit 120": "limit-120", "--stats": "stats",
                  "--queue sequential": "queue-sequential", "--output any": "output-any",
                  "--volume 35": "volume-35", "--volume-en 40": "volume-en-40",
                  "--speed 1.2": "speed-1.2", "--speed-ru 1.15": "speed-ru-1.15",
                  "--engine elevenlabs": "engine-elevenlabs", "--autostart status": "autostart-status",
                  "--replay": "replay"})
    tested = {args.split()[0] for args in cases} | {"--demo", "--help"}
    modifiers = {"--slow", "--silent", "--render-only", "--json"}
    missing = options ^ (tested | modifiers)
    assert not missing, f"Сверьте --help и тесты · {sorted(missing)}"
    for args, expected in cases.items():
        assert subprocess.check_output([cli, *args.split()], env=env).decode().strip() == expected, args
    for args in ["--engine invalid", "--dictionary", "--replay 17", "--replay 2 x", "--demo x",
                 "--speed-ru 3", "--volume-en -1", "--off x", "--stats --verbose", "--output speaker",
                 "--queue unknown", "--codex enable", "--limit 150001", "--hotkeys"]:
        assert subprocess.run([cli, *args.split()], env=env, capture_output=True).returncode == 64, args
    stub.write_text("""#!/bin/sh
if [ "$1" = status ]; then test -f ready; exit $?; fi
echo "$1" >> requests
""")
    fake_open.write_text("""#!/bin/sh
echo launch >> attempts
if [ ! -f failed ]; then
    touch failed
    echo "_LSOpenURLsWithCompletionHandler() failed with error -600." >&2
    exit 1
fi
touch ready
""")
    result = subprocess.run([cli, "--on"], env=env, capture_output=True)
    assert result.returncode == 0, result.stderr
    assert (Path(work) / "requests").read_text().splitlines() == ["listen"]
    assert len((Path(work) / "attempts").read_text().splitlines()) == 2
    (Path(work) / "ready").unlink()
    fake_open.write_text("#!/bin/sh\necho launch >> attempts\nexit 1\n")
    assert subprocess.run([cli, "--on"], env=env, capture_output=True).returncode != 0
    assert len((Path(work) / "attempts").read_text().splitlines()) == 3
    assert (Path(work) / "requests").read_text().splitlines() == ["listen"]
print(f"Проверены версии, файлы, локальные ссылки и {len(tested)} команд CLI")

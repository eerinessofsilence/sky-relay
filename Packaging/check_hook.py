#!/usr/bin/env python3
"""Изолированная проверка установки и отката, без чтения пользовательских настроек."""
import json
from pathlib import Path
import runpy
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
apply = runpy.run_path(str(root / "integration/codex_hook.py"))["apply"]
source = root / ".build/release/sky-relay-hook"
with tempfile.TemporaryDirectory() as work:
    home = Path(work) / "fixture home"
    folder = home / ".codex"
    folder.mkdir(mode=0o700, parents=True)
    file = folder / "hooks.json"
    initial = {"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "existing"}]}],
                         "SessionStart": []}, "description": "synthetic"}
    file.write_text(json.dumps(initial))
    file.chmod(0o600)
    apply("install", home, folder, source)
    current = file.read_bytes()
    assert len(json.loads(current)["hooks"]["Stop"]) == 2
    assert file.stat().st_mode & 0o777 == 0o600
    apply("install", home, folder, source)
    assert file.read_bytes() == current
    command = json.loads(current)["hooks"]["Stop"][-1]["hooks"][0]["command"]
    installed = next((home / ".local/libexec/sky-relay").glob("stop-*"))
    assert str(installed) in command and str(root) not in command
    assert subprocess.check_output(["/bin/sh", "-c", command], input=b"{}") == b"{}\n"
    installed.chmod(0o700)
    installed.write_text("#!/bin/sh\nexit 48\n")
    installed.chmod(0o500)
    assert subprocess.check_output(["/bin/sh", "-c", command], input=b"{}") == b"{}\n"
    apply("remove", home, folder, source)
    assert json.loads(file.read_bytes()) == initial
    assert len(list(folder.glob("*.bak"))) == 2
    for invalid in [b"{}", b"not-json", b'{"hook_event_name":"Stop","session_id":"x"}']:
        result = subprocess.run([source], input=invalid, capture_output=True, timeout=5, check=True)
        assert result.stdout == b"{}\n" and not result.stderr
    file.write_text('{"hooks":{},"hooks":{}}')
    try:
        apply("install", home, folder, source)
        raise AssertionError("Принят дублированный ключ")
    except ValueError:
        pass
    file.unlink()
    file.symlink_to(source)
    try:
        apply("install", home, folder, source)
        raise AssertionError("Принята ссылка")
    except ValueError:
        pass
print("Хук · установка, повтор, откат, неверный ввод, дубли и ссылка проверены")

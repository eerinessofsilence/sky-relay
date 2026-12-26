#!/usr/bin/env python3
"""Установка отдельного локального сигнала Stop. Доверие определяет Codex."""
import hashlib
import json
import os
import re
from pathlib import Path
import shlex
import stat
import subprocess
import sys
import tempfile


def check(path, directory=False):
    info = path.lstat()
    correct = stat.S_ISDIR(info.st_mode) if directory else stat.S_ISREG(info.st_mode)
    if not correct or info.st_uid != os.getuid() or info.st_mode & 0o022:
        raise ValueError("Небезопасный путь или владелец")
    if not directory and info.st_nlink != 1:
        raise ValueError("Обнаружена дополнительная ссылка")


def unique(items):
    result = dict(items)
    if len(result) != len(items):
        raise ValueError("Повторяющийся ключ JSON")
    return result


def atomic(path, content, expected):
    fd, temporary = tempfile.mkstemp(dir=path.parent, prefix=".sky-relay-")
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(content)
            stream.flush()
            os.fsync(stream.fileno())
        if expected is not None:
            check(path)
            if path.read_bytes() != expected:
                raise ValueError("Файл изменился параллельно")
            os.replace(temporary, path)
        else:
            os.link(temporary, path)
    finally:
        Path(temporary).unlink(missing_ok=True)


def apply(action, home, codex, source):
    check(home, True)
    check(codex, True)
    config = codex / "hooks.json"
    previous = None
    data = {}
    if os.path.lexists(config):
        check(config)
        previous = config.read_bytes()
        data = json.loads(previous, object_pairs_hook=unique)
    entries = data.setdefault("hooks", {}).setdefault("Stop", [])
    if not isinstance(entries, list):
        raise ValueError("Неизвестный формат")
    folder = home / ".local" / "libexec" / "sky-relay"
    prefix = str(folder / "stop-")

    def record(path):
        # Доверие относится к конкретной версии и контрольной сумме. При
        # изменении файла даже доступный для запуска бинарник не выполняется.
        quoted = shlex.quote(str(path))
        expected = Path(path).name.removeprefix("stop-")
        command = (f'if [ "$(/usr/bin/shasum -a 256 < {quoted})" = "{expected}  -" ]; '
                   f"then exec {quoted}; else printf '{{}}\\n'; fi")
        return {"hooks": [{"type": "command", "command": command, "timeout": 4}]}

    owned = []
    for entry in entries:
        for item in entry["hooks"]:
            command = item.get("command", "")
            if prefix not in command:
                continue
            identity = re.search(re.escape(prefix) + r"[0-9a-f]{64}", command)
            if identity is None or entry != record(identity.group()):
                raise ValueError("Обнаружено ручное изменение хука")
            owned.append(entry)
    if len(owned) > 1:
        raise ValueError("Больше одного хука sky-relay")
    if action == "status":
        return "Запись Stop есть" if owned else "Записи Stop нет"
    if action == "remove":
        if not owned:
            return "Записи Stop нет"
        entries.remove(owned[0])
    elif action == "install":
        check(source)
        payload = source.read_bytes()
        destination = Path(prefix + hashlib.sha256(payload).hexdigest())
        for directory in [folder.parent.parent, folder.parent, folder]:
            directory.mkdir(mode=0o700, exist_ok=True)
            check(directory, True)
        if folder.stat().st_mode & 0o077:
            raise ValueError("Каталог программы должен быть закрытым")
        if not os.path.lexists(destination):
            with destination.open("xb") as binary:
                binary.write(payload)
            destination.chmod(0o500)
        check(destination)
        if destination.read_bytes() != payload or stat.S_IMODE(destination.stat().st_mode) != 0o500:
            raise ValueError("Установленный файл отличается от сборки")
        subprocess.run(["/usr/bin/codesign", "--verify", "--strict", str(destination)], check=True)
        desired = record(destination)
        if owned == [desired]:
            return "Та же сборка уже подключена"
        if owned:
            entries[entries.index(owned[0])] = desired
        else:
            entries.append(desired)
    else:
        raise ValueError("Неизвестная команда")
    if previous is not None:
        backup = codex / ("hooks.json.sky-relay-" + hashlib.sha256(previous).hexdigest()[:16] + ".bak")
        if not os.path.lexists(backup):
            atomic(backup, previous, None)
        check(backup)
        if backup.read_bytes() != previous:
            raise ValueError("Не совпадает копия настроек")
    new = (json.dumps(data, ensure_ascii=False, indent=2, allow_nan=False) + "\n").encode()
    atomic(config, new, previous)
    return "Запись Stop удалена" if action == "remove" else "Запись Stop добавлена. Проверьте /hooks в Codex."


if __name__ == "__main__":
    if len(sys.argv) != 2 or sys.argv[1] not in ("status", "install", "remove"):
        sys.exit("codex_hook.py status|install|remove")
    os.umask(0o077)
    home = Path.home()
    codex = Path(os.environ.get("CODEX_HOME", home / ".codex"))
    if codex != home / ".codex":
        sys.exit("Поддерживается только стандартный личный каталог Codex")
    source = Path(__file__).resolve().parents[1] / ".build/release/sky-relay-hook"
    try:
        print(apply(sys.argv[1], home, codex, source))
    except (OSError, ValueError, KeyError, TypeError, AttributeError, subprocess.CalledProcessError):
        sys.exit("Не удалось безопасно обновить hooks.json. Проверьте права, формат и подпись сборки.")

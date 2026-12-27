# sky-relay

**English** · [Русский](README.ru.md) · [Українська](README.uk.md)

**Hear Skydive replies while you keep working on your Mac.** A background service reads the text Skydive puts on screen, waits for it to settle, and speaks it in Russian or English. Control it from the terminal. No menu bar app to manage, no window picker.

Replies can span lines, end without a period or appear on colored, highlighted or transparent backgrounds. In sequential mode, separate captions play one at a time. If the service cannot reliably separate a reply from other content, it can skip it.

[Try the demo](#try-the-demo) · [Set up local speech](#read-your-first-reply) · [Commands](#everyday-controls) · [Contribute](#contribute) · [CI](https://github.com/eerinessofsilence/sky-relay/actions/workflows/ci.yml) · [MIT](LICENSE)

**0.14.0 · source build**  /  Swift  /  macOS 14+ target  /  Apple Vision  /  macOS voices or ElevenLabs

## Try the demo

On a Mac with Xcode, run these commands in Terminal. The first run builds the Swift package. It has no external package dependencies.

```sh
git clone https://github.com/eerinessofsilence/sky-relay.git
cd sky-relay
./skydive --demo --silent
```

The demo draws synthetic text, runs real Vision OCR, checks the language, plays a repeat from memory and rejects a sensitive sample. `--silent` simulates speech and playback. It needs **no Skydive, screen access, account or API key**.

| To try | Run from the project directory |
|---|---|
| Render both system voices in memory without playing audio | `./skydive --demo --render-only` |
| Hear the demo on the current audio output | `./skydive --demo` |
| See all options, including those that can send text | `./skydive --help` |

The two speech demos need Apple voices for `ru-RU` and `en-US`. The CLI currently prints messages in Russian. The phrase `Проверка не пройдена.` (“The check failed”) is test content that exercises negation. Look for `готово` (ready) on both languages and `повтор из памяти` (cached replay). A successful demo ends with `отправок 0`, meaning zero submissions.

## Read your first reply

For live reading you need a compatible, running copy of Skydive. This independent project relies on its signed reply overlay. A Skydive update can change that layout. The tested build environment is Apple Silicon, macOS 26.5.2, Xcode 26.4.1 and Swift 6.3.1. The minimum deployment target is macOS 14. Runtime checks on macOS 14, macOS 15 and Intel Macs are still open.

**1. Build and choose local speech.** Keep the checkout at a stable path. The first command creates a locally signed `.build/Skydive Voice.app`. If you have exactly one valid Apple Development identity, you can use `Packaging/build-app.sh --development` instead for a consistent signature across updates.

```sh
Packaging/build-app.sh
./skydive --engine local
./skydive --access
```

**2. Grant access and check the source.** In macOS Privacy & Security, allow screen recording for **Skydive Voice**. If the service is still running, run `./skydive --quit` after granting access. Open Skydive yourself and leave one harmless reply visible. Run the check, wait a few seconds, then read the status.

```sh
./skydive --check
```

```sh
./skydive --status
```

Look for `Плашка подтверждена` (reply confirmed). This check takes up to 30 seconds and never sends text. If it fails, try `./skydive --doctor` and check the permission, the app signature and the visible reply.

**3. Start listening.** Check your audio output. Run the following commands from the checkout. The monitor stays in the foreground. Press **Q** to leave the monitor while speech continues.

```sh
./skydive --new-only
./skydive --monitor
```

The initial captions are skipped. Leave the test reply visible until the service has processed the first frame. Then ask Skydive for one new Russian reply and one new English reply. Watch the RU and EN counts. To stop capture and playback, run **`./skydive --off`**. Use `./skydive --quit` to exit the service.

<details>
<summary>Use skydive from any directory</summary>

First run `command -v skydive`. If the name is taken, keep using `./skydive` from the checkout. Otherwise, run the following from the project root.

```sh
mkdir -p "$HOME/.local/bin"
ln -s "$PWD/skydive" "$HOME/.local/bin/skydive"
export PATH="$HOME/.local/bin:$PATH"
```

The export applies to the current shell. Add the export line to your shell configuration if needed. The link points to the checkout, so keep the directory in place.

</details>

## Choose who receives the text

Select an engine while reading is off. The selection persists. **The initial default is `elevenlabs`.** The walkthrough above explicitly switches to `local`.

| Engine | What happens to an approved reply |
|---|---|
| `--engine local` | macOS renders speech on your Mac. No provider key or usage ledger required. |
| `--engine elevenlabs` | The configured voice receives the text through ElevenLabs. Usage can be billed. |
| `--engine auto` | Network use is allowed. Without a profile or key, when offline, or after an explicit HTTP refusal before audio starts, macOS takes over for the rest of the session. |

The service captures only a verified Skydive window. It uses no microphone or system audio. Images stay on the Mac. OCR and privacy checks can miss sensitive text. **Keep private replies out of network sessions.** These choices govern sky-relay only. Skydive has its own data handling.

One voice is selected per reply. Cyrillic selects Russian, Latin without Cyrillic selects English, and numbers alone select Russian. There is no translation or separate Ukrainian voice routing.

<details>
<summary>Set up ElevenLabs and cap usage</summary>

1. Close the running service with `./skydive --quit`. In an interactive terminal run `./skydive --setup`. Enter two distinct 20-character voice IDs, Russian first and English second, then a key with text-to-speech permission. Input is hidden. The key goes into macOS Keychain. Never put it in command arguments or an issue.
2. Run `./skydive --engine elevenlabs`, then `./skydive --usage`. New profiles start with **30 UTF-16 units per calendar month**. To set a different total while reading is off, use e.g. `./skydive --limit 120`. This includes earlier usage. Provider credits can differ.
3. Leave a single short, shareable reply visible. `./skydive --once` can send it immediately. Check `./skydive --usage` afterwards. `--on` includes visible replies, while `--new-only` skips the initial set.
4. For a refusal, use `./skydive --explain`. A 401 alone does not identify the cause. A timeout or a partial stream stops the session. Check usage before starting again. An uncertain request is never retried automatically.

The profile labels **Nik** and **Hope** mean the configured Russian and English slots. Your voice IDs determine the voices you hear.

</details>

## Everyday controls

Run one option at a time after `./skydive`. In the monitor, **P** pauses or resumes, **N** skips and **R** replays.

| Goal | Options |
|---|---|
| Read visible and new replies, or just one | `--on` · `--once` |
| Pause without clearing the session | `--pause` · `--resume` |
| Skip this reply or repeat the previous one at 75% speed | `--skip` · `--replay 2 --slow` |
| Tune playback per language | `--volume-ru 35` · `--speed-en 1.15` |
| Read in order or prefer the newest reply | `--queue sequential` · `--queue latest` |
| Wait for headphones | `--output headphones` |
| Teach a pronunciation while off | `--dictionary add SQL ЭсКьюЭл` · `--dictionary list` |
| Inspect a delay or possible miss | `--explain` · `--stats --json` · `--benchmark` |
| Clear replay history | `--cache-clear` clears the cache. `--off` also ends the session. |

<details>
<summary>More controls, limits and recovery</summary>

- `--volume 35` and `--speed 1.2` reset the corresponding language overrides. Use `--voices` to inspect them. Volume ranges from 0 to 100 and speed from 0.5 to 2.0. `--output any` allows any initial device. Losing headphones can suspend playback.
- `--replay` selects the last completed reply. Positions 1–16 refer to available history, newest first. During continuous reading, the in-memory cache holds up to 16 clips and 12 MiB. An exact repeat can avoid another request. Stopping clears the cache. Skipping cannot undo a submitted request.
- The dictionary matches whole words with exact case. Use only public terms. Rules persist, can appear in shell history, and change the text sent for synthesis. Use `--dictionary remove SQL` or `--dictionary clear` while off.
- `--watch` streams state changes. `--hotkeys on` registers Control + Option + Command with P, N, R or S for pause/resume, skip, replay or stop. `--autostart on` starts the idle service at login. Both accept `off` and `status`. The optional [Codex Stop hook](docs/CODEX.md) signals the end of a turn. It cannot confirm task success.
- If the window disappears, continuous reading waits for it to return. Use `--doctor` after updates. A changed signature may require granting access again. Before replacing the build, quit the service and keep the old app and matching CLI together for rollback. Preserve Keychain and the usage ledger.
- To remove the service, disable login startup if enabled, remove any optional hook, quit the service and revoke screen access. Remove only the symlink you created. See [storage locations](SECURITY.md) before deleting local data.

</details>

## What the timing numbers mean

In one live check of 0.14.0, **all four replies were heard** in the expected order, two Russian followed by two English. From the first frame of the final text to the first audio buffer, the mean was **1.69 s** and the range was **1.10–2.39 s**. Three of four starts were within two seconds. This small sample excludes speaker or headphone latency.

Vision took 56 ms on average. Waiting for text to settle took 1,139 ms and overlapped recognition. A passive comparison suggested that a shorter wait could save **221 ms** on these four replies. The production thresholds are unchanged. A 300–500 ms reduction remains an experiment, especially for replies with pauses, numbers or negations.

## Contribute

Start with a synthetic example. See [ideas for contributors](ROADMAP.md#куда-можно-внести-вклад). A useful first PR could add a text layout to [OverlayTests](Tests/VoiceControlTests/OverlayTests.swift), a slow edit to [CaptionCompletionTests](Tests/VoiceControlTests/CaptionCompletionTests.swift), or a failure case to [OptionsTests](Tests/SpeechTests/OptionsTests.swift).

```sh
swift build -c release
swift test -c release --no-parallel
python3 -I -B Packaging/check.py
python3 -I -B Packaging/check_hook.py
git diff --check
```

Fork the repository, use a branch and open a pull request against `main`. Include the expected behavior, a minimal reproduction and test results. Use invented text. Keep real screenshots, audio, keys, IDs and private logs out of public issues and commits.

[Installation and rollback](docs/INSTALL.md) · [CLI reference](docs/LIVE.md) · [Troubleshooting](docs/TROUBLESHOOTING.md)

[Developer guide](CONTRIBUTING.md) · [Architecture](TECH.md) · [Performance](docs/PERFORMANCE.md) · [User guides](docs/README.md) · [Security](SECURITY.md) · [Changes](CHANGELOG.md) — detailed guides are in Russian.

[MIT](LICENSE) covers the code in this repository. Skydive, third-party services and voices are separate.

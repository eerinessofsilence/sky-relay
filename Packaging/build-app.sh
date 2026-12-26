#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
identity=-
destination="$PWD/.build"
if [ "${1:-}" = --candidate ]; then
    destination="$destination/candidate"
    shift
fi
[ "$#" -le 1 ] || exit 64
case "${1:-}" in
    --development)
        identity=$(security find-identity -v -p codesigning | awk '/"Apple Development:/ {print $2}')
        if [ "${#identity}" -ne 40 ]; then
            echo "Нужен один действующий сертификат Apple Development" >&2
            exit 1
        fi ;;
    "") ;;
    *) exit 64 ;;
esac
swift build -c release --product skydive-voice
bin=$(swift build -c release --show-bin-path)
app="$destination/Skydive Voice.app"
if [ -e "$app" ] && [ "$destination" = "$PWD/.build" ]; then
    if /usr/bin/pgrep -x skydive-voice >/dev/null; then
        echo "Завершите процесс через skydive --quit или укажите --candidate." >&2
        exit 1
    else
        [ "$?" -eq 1 ] || { echo "Не удалось проверить процесс." >&2; exit 1; }
    fi
    if [ "$identity" = - ] && codesign -dv "$app" 2>&1 | grep -q '^TeamIdentifier=[A-Z0-9]'; then
        echo "Сохраните действующую подпись через --development." >&2
        exit 1
    fi
fi
mkdir -p "$app/Contents/MacOS"
plutil -lint Packaging/Info.plist
cp Packaging/Info.plist "$app/Contents/Info.plist"
cp "$bin/skydive-voice" "$app/Contents/MacOS/skydive-voice"
codesign --force --sign "$identity" --timestamp=none "$app"
codesign --verify --strict --verbose=2 "$app"
codesign -dv "$app" 2>&1 | grep -E "^(Identifier|Signature|CodeDirectory)="
printf '%s\n' "$app"

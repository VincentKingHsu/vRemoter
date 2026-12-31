#!/bin/zsh -f
set -eu
cd "${0:A:h}"
[[ "$EUID" != 0 ]] || exit 1
app="${PWD:h:h}/dist/dev/A2540-Link.app"
bin="$app/Contents/MacOS/A2540-Link"
for src in a2540-mic-device.h a2540-link.m Link-Info.plist Daily-Link.command; do
    if [[ ! -x "$bin" || "$src" -nt "$bin" ]]; then
        mkdir -p "${bin:h}"
        xcrun clang -O2 -Wall -Wextra -Werror -Wno-unused-function -std=gnu11 -fobjc-arc -fblocks \
            -mmacosx-version-min=12.0 a2540-link.m -framework Cocoa -framework IOKit -framework CoreBluetooth -o "$bin"
        cp Link-Info.plist "$app/Contents/Info.plist"
        codesign --force --sign - --timestamp=none "$app"
        break
    fi
done
codesign --verify --strict "$app"
case "${1:-}" in
    --build-only) echo "$app" ;;
    --test) exec "$bin" --test ;;
    '')
        umask 077
        dir=$(mktemp -d /private/tmp/a2540-link.XXXXXXXX)
        touch "$dir/counts.txt"
        open --stdout "$dir/counts.txt" "$app" ;;
    *) exit 2 ;;
esac

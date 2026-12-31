#!/bin/zsh -f
set -eu
cd "${0:A:h}"
[[ $EUID != 0 ]] || exit 1
out="${PWD:h:h}/dist/dev/daily-build"
app="${PWD:h:h}/dist/dev/A2540-Daily.app"
bin="$app/Contents/MacOS/A2540-Daily"
arch=$(/usr/bin/uname -m)
for src in *.h a2540-mic-probe.m DailyHID.swift a2540-daily.m Daily-HID.command Info.plist; do
    if [[ ! -x "$bin" || "$src" -nt "$bin" ]]; then
        mkdir -p "$out" "${bin:h}"
        opts=(-module-cache-path "$out/Modules" -target "$arch-apple-macosx15.0")
        xcrun swiftc "${opts[@]}" -parse-as-library -O -swift-version 5 -emit-object \
            -emit-objc-header-path "$out/DailyHID-Swift.h" -module-name DailyHID DailyHID.swift -o "$out/DailyHID.o"
        xcrun clang -std=gnu11 -fobjc-arc -fblocks -mmacosx-version-min=15.0 -O2 -Wall -Wextra -Werror \
            -I "$out" -c a2540-daily.m -o "$out/daily.o"
        xcrun swiftc "${opts[@]}" "$out/DailyHID.o" "$out/daily.o" -framework CoreHID \
            -framework Cocoa -framework IOKit -framework AudioToolbox -framework Security -o "$bin"
        info="$app/Contents/Info.plist"
        cp Info.plist "$info"
        plutil -replace CFBundleIdentifier -string local.vremoter.A2540Daily "$info"
        plutil -replace CFBundleName -string A2540-Daily "$info"
        plutil -replace CFBundleExecutable -string A2540-Daily "$info"
        plutil -replace LSMinimumSystemVersion -string 15.0 "$info"
        codesign --force --sign - --timestamp=none "$app"
        break
    fi
done
codesign --verify --strict "$app"
case "${1:-}" in
    --build-only) echo "$app" ;;
    --test|--check) exec "$bin" "$1" ;;
    '')
        umask 077
        dir=$(mktemp -d /private/tmp/a2540-daily.XXXXXXXX)
        touch "$dir/counts.txt"
        open --stdout "$dir/counts.txt" "$app" ;;
    *) exit 2 ;;
esac

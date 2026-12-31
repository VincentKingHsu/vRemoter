#!/bin/zsh -f
set -eu
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
cd "${0:A:h}"
[[ $EUID != 0 ]] || exit 1
app="${PWD:h:h:h}/dist/dev/A2540-Dictation.app"
bin="$app/Contents/MacOS/A2540-Dictation"
for src in *.h *.m ../*.h ../a2540-{live,mic-probe}.m ../Info.plist Build.command; do
    if [[ ! -x "$bin" || "$src" -nt "$bin" ]]; then
        mkdir -p "${bin:h}"
        xcrun clang -O2 -Wall -Wextra -Werror -std=gnu11 -fobjc-arc -fblocks -mmacosx-version-min=14.2 \
          main.m -framework Cocoa -framework ApplicationServices -framework Carbon -framework IOKit \
          -framework Security -framework AudioToolbox -framework CoreAudio -o "$bin"
        info="$app/Contents/Info.plist"
        cp ../Info.plist "$info"
        plutil -replace CFBundleIdentifier -string local.vremoter.A2540Dictation "$info"
        plutil -replace CFBundleName -string A2540-Dictation "$info"
        plutil -replace CFBundleExecutable -string A2540-Dictation "$info"
        plutil -replace LSMinimumSystemVersion -string 14.2 "$info"
        codesign --force --sign - --timestamp=none "$app"
        break
    fi
done
codesign --verify --strict "$app"
case "${1:-}" in
 --build-only) echo "$app" ;;
 --test) exec "$bin" --test ;;
 ''|--option) umask 077
     dir=$(mktemp -d /private/tmp/a2540-pre.XXXXXXXX)
     touch "$dir/counts.txt"
     open --stdout "$dir/counts.txt" "$app" --args "$@" ;;
 *) exit 2 ;;
esac

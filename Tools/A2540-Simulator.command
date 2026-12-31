#!/bin/zsh
# Launch a separate, locally signed test app. Keep its path and binary
# stable across unchanged launches. All output modes start OFF.
set -eu
cd "${0:A:h}"
app="${PWD:h}/dist/dev/A2540-Test.app"
bin="$app/Contents/MacOS/A2540-Test"
receiver="$app/Contents/Helpers/A2540-Drop.app"
dest="$receiver/Contents/MacOS/A2540-Drop"
for input in A2540-{Test,Drop}-Info.plist A2540-Page.html A2540-Simulator.command a2540-{simulator,drop}.m a2540-*.h; do
    if [[ ! -x "$bin" || ! -x "$dest" || ! -f "$app/Contents/Resources/A2540-Page.html" || "$input" -nt "$bin" ]]; then
        mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$receiver/Contents/MacOS"
        cp A2540-Page.html "$app/Contents/Resources/"
        xcrun clang -std=gnu11 -fobjc-arc -fblocks -O2 -Wall -Wextra \
          -mmacosx-version-min=12.0 a2540-drop.m -framework Cocoa -o "$dest"
        cp A2540-Drop-Info.plist "$receiver/Contents/Info.plist"
        codesign --force --sign - --timestamp=none "$receiver"
        xcrun clang -std=gnu11 -fobjc-arc -fblocks -O2 -Wall -Wextra \
          -mmacosx-version-min=12.0 a2540-simulator.m -framework Cocoa \
          -framework IOKit -framework CoreGraphics -framework ApplicationServices -framework Carbon -o "$bin"
        cp A2540-Test-Info.plist "$app/Contents/Info.plist"
        codesign --force --sign - --timestamp=none "$app"
        break
    fi
done
codesign --verify --deep --strict "$app"
case "${1:-}" in
    --build-only) printf '%s\n' "$app" ;;
    --preview) "$bin" "$@" ;;
    *) open "$app" --args "$@" ;;
esac

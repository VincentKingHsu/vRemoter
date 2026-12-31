#!/bin/zsh
set -eu
cd "${0:A:h}/A2540Mic"
app="${PWD:h:h}/dist/dev/A2540-Mic.app"
bin="$app/Contents/MacOS/A2540-Mic"
flags=(-O2 -Wall -Wextra -Werror -mmacosx-version-min=12.0)
case "${1:-}" in
  --test)
    mkdir -p "${app:h}"
    xcrun clang -std=c11 "${flags[@]}" a2540-mic-tests.c -framework AudioToolbox -o "${app:h}/a2540-mic-tests"
    "${app:h}/a2540-mic-tests"
    xcrun clang -std=gnu11 -fobjc-arc -fblocks "${flags[@]}" a2540-mic-diagnostic-tests.m \
      -framework Cocoa -framework IOKit -framework Security -framework AudioToolbox -o "${app:h}/a2540-mic-diagnostic-tests"
    exec "${app:h}/a2540-mic-diagnostic-tests"
    ;;
  --diagnostic|--inspect|--build-only|--pklg|--tpdr|--check-hold|--hold-hid|'') ;;
  *) echo 'Usage: A2540-Mic.command [--test|--inspect|--build-only|--diagnostic|--pklg|--tpdr|--check-hold|--hold-hid]' >&2; exit 2 ;;
esac
for src in *.h a2540-mic-probe.m Info.plist ../A2540-Mic.command; do
  if [[ ! -x "$bin" || "$src" -nt "$bin" ]]; then
    mkdir -p "${bin:h}"
    xcrun clang -std=gnu11 -fobjc-arc -fblocks "${flags[@]}" a2540-mic-probe.m \
      -framework Cocoa -framework IOKit -framework Security -framework AudioToolbox -o "$bin"
    cp Info.plist "$app/Contents/"
    codesign --force --sign - --timestamp=none "$app"
    break
  fi
done
codesign --verify --strict "$app"
case "${1:-}" in
  --build-only) echo "$app" ;;
  --inspect) exec "$bin" --inspect ;;
  --pklg|--tpdr|--check-hold) exec "$bin" "$1" ;;
  --hold-hid) open "$app" --args --hold-hid ;;
  --diagnostic) open "$app" --args --diagnostic ;;
  *) open "$app" ;;
esac

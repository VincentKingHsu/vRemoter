#!/bin/zsh -f
set -eu
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
cd "${0:A:h}"
[[ $EUID != 0 ]] || exit 1
dest="${PWD:h:h}/dist/dev"
type="${1:-meter}"
case "$type" in
  meter) name=A2540-Meter; sourceFile=a2540-meter.m; deps=(live-{device,output}.h); frameworks=(-framework AVFoundation) ;;
  live) name=A2540-Live; sourceFile=a2540-live.m; deps=(*.h a2540-mic-probe.m); frameworks=(-framework IOKit -framework Security) ;;
  *) exit 2 ;;
esac
app="$dest/$name.app"
bin="$app/Contents/MacOS/$name"
for src in "$sourceFile" "${deps[@]}" Live-Build.command Info.plist; do
    if [[ ! -x "$bin" || "$src" -nt "$bin" ]]; then
        mkdir -p "${bin:h}"
        xcrun clang -O2 -Wall -Wextra -Werror -std=gnu11 -fobjc-arc -fblocks -mmacosx-version-min=12.0 \
            "$sourceFile" -framework Cocoa -framework AudioToolbox -framework CoreAudio "${frameworks[@]}" -o "$bin"
        info="$app/Contents/Info.plist"
        cp Info.plist "$info"
        plutil -replace CFBundleIdentifier -string "local.vremoter.$name" "$info"
        plutil -replace CFBundleName -string "$name" "$info"
        plutil -replace CFBundleExecutable -string "$name" "$info"
        if [[ "$type" == meter ]]; then
            plutil -insert NSMicrophoneUsageDescription -string '只读取 vRemoteDr 2ch 虚拟麦克风的电平，核对按住有声和松开静音。不打开 Mac 内置麦克风，不保存录音。' "$info"
        fi
        codesign --force --sign - --timestamp=none "$app"
        break
    fi
done
codesign --verify --strict "$app"
echo "$app"

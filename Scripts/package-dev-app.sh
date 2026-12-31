#!/bin/zsh -f
# Build a separate development bundle. This script never runs the app.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
root="${0:A:h:h}"
binary="${1:-$root/.build/debug/vRemote}"
app="${2:-$root/dist/dev/vRemote Dev.app}"
identifier="local.simaqingfeng.vRemote.dev"
[[ -x "$binary" && ! -e "$app" && ! -L "$app" ]] || {
    print -ru2 -- "需要已编译的 Debug 文件和空闲的输出路径 $app"
    exit 1
}

contents="$app/Contents"
resources="$contents/Resources"
mkdir -p "$contents/MacOS" "$resources"
cp "$binary" "$contents/MacOS/vRemote"
mkdir -p "$contents/Helpers"
xcrun clang -std=gnu11 -mmacosx-version-min=14.2 -Wall -Wextra -Werror -O2 \
    "$root/Tools/A2540Mic/voice-session.c" -framework Security -framework CoreFoundation \
    -o "$contents/Helpers/vRemoteVoice"
codesign --force --options runtime --identifier "$identifier.voice" \
    --sign "${VREMOTER_DEV_SIGN_IDENTITY:--}" --timestamp=none "$contents/Helpers/vRemoteVoice"
cp "$root/Scripts/A2540-Voice.command" "$root/Tools/A2540Mic/packetlogger-verify.zsh" "$resources/"
plist="$contents/Info.plist"
cp "$root/Packaging/Info.plist" "$plist"
plutil -replace CFBundleIdentifier -string "$identifier" "$plist"
plutil -replace CFBundleName -string "vRemote Dev" "$plist"
plutil -replace CFBundleDisplayName -string "vRemote Dev" "$plist"
plutil -replace CFBundleShortVersionString -string "$(cat "$root/VERSION")" "$plist"
# Keep bare Debug's default of no release analytics.
plutil -remove VRTelemetryDeckAppID "$plist"
plutil -remove VRTelemetryDeckNamespace "$plist"
for item in "$root/.build/debug/"*.bundle(N) "$root/Packaging/"*.lproj; do
    ditto "$item" "$resources/${item:t}"
done
for item in PermissionGuides Commerce RemoteImages buymeacoffee; do
    name="$item"
    if [[ "$item" == buymeacoffee ]]; then name=BuyMeACoffee; fi
    ditto "$root/Resources/$item" "$resources/$name"
done
cp "$root/Design/vRemoter-Logo-v1/vRemoter-app-icon-v9.png" "$resources/vRemoterLogo.png"
icons="$resources/vRemoter.iconset"
mkdir "$icons"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$resources/vRemoterLogo.png" --out "$icons/icon_${size}x${size}.png" >/dev/null
    sips -z "$((size*2))" "$((size*2))" "$resources/vRemoterLogo.png" --out "$icons/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$icons" -o "$resources/vRemoter.icns"
rm "$icons/"*.png
rmdir "$icons"
chmod -R u+w "$app"
# Keep the default designated requirement. Never make an identifier alone
# sufficient to impersonate a build that has been granted input privileges.
codesign --force --sign "${VREMOTER_DEV_SIGN_IDENTITY:--}" --timestamp=none "$app"
codesign --verify --deep --strict "$app"
print -r -- "开发版已打包 $app"

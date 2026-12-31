#!/bin/zsh -f
set -euo pipefail
cd "${0:A:h:h}"
out="$PWD/.build/console-navigation"
mkdir -p "$out"
unset VREMOTER_COMMERCE_CONFIG_URL
sdk=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
if [[ ! -d "$sdk" ]]; then sdk=$(xcrun --sdk macosx --show-sdk-path); fi
# No app entry point, permission checks, BLE, HID, audio or telemetry.
typeset -a mouse
variant="${1:-}"
if [[ "$variant" == --mouse || "$variant" == --voice ]]; then
    shift
    # Test the developer controls with an inert bridge, no live HID startup.
    printf 'module A2540Mouse { header "%s/Sources/A2540Mouse/include/A2540Mouse.h" export * }\n' "$PWD" > "$out/module.modulemap"
    xcrun clang -fobjc-arc -fblocks -DVR_DEV_MOUSE -isysroot "$sdk" -mmacosx-version-min=12.0 \
        -ISources/A2540Mouse/include -c Sources/A2540Mouse/A2540Mouse.m -o "$out/mouse.o"
    mouse=(-D VR_DEV_MOUSE -I "$out" "$out/mouse.o" -framework Carbon
        "$PWD"/Sources/vRemote/{SiriRemoteMouse,SiriMouseButtons,SiriRemoteHIDBridge}.swift)
fi
if [[ "$variant" == --voice ]]; then
    printf 'module A2540Voice { header "%s/Sources/A2540Voice/include/A2540Voice.h" export * }\n' "$PWD" >> "$out/module.modulemap"
    xcrun clang -fobjc-arc -fblocks -DVR_DEV_VOICE -isysroot "$sdk" -mmacosx-version-min=12.0 \
        -ISources/A2540Voice/include -c Sources/A2540Voice/A2540Voice.m -o "$out/voice.o"
    mouse+=(-D VR_DEV_VOICE "$out/voice.o"
        "$PWD"/Sources/vRemote/{SiriRemoteVoice,SiriVoiceChannel,AudioPipe,VRemoteAudioDevice,DoubaoAudioStateMonitor,X6SessionCoordinator}.swift)
fi
swiftc -D DEBUG "${mouse[@]}" -swift-version 5 -target "$(uname -m)-apple-macosx12.0" -sdk "$sdk" \
    -module-cache-path "$PWD/.build/ModuleCache" \
    "$PWD"/Sources/vRemote/{BuildVersion,Localization,InputTrigger,RemoteConnection,SiriRemoteInput,RemoteMappingSupport,AppStorage,DonationSupport,CommerceSupport,DebugWindowController}.swift \
    "$PWD/SelfTests/ConsoleNavigation/main.swift" -o "$out/navigation-test"
"$out/navigation-test" -vRemoter.appLanguage zh-Hans "$@"

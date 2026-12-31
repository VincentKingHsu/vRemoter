#!/bin/zsh -f
# Offline. No MT/HID listener or posts to the system event queue.
set -euo pipefail
cd "${0:A:h:h}"
out="$PWD/.build/a2540-mouse-tests"
mkdir -p "$out"
swiftc -D VR_DEV_MOUSE -D VR_DEV_VOICE -module-cache-path "$PWD/.build/ModuleCache" \
    Sources/vRemote/{SiriRemoteInput,SiriMouseButtons}.swift SelfTests/A2540Mouse/main.swift -o "$out/buttons"
"$out/buttons"
for test in Tools/a2540-*-tests.c; do
    xcrun clang -std=gnu11 -Wall -Wextra "$test" -o "$out/${test:t:r}"
    "$out/${test:t:r}"
done
for test in Tools/a2540-stop-tests.m SelfTests/A2540Mouse/stop.m; do
    xcrun clang -std=gnu11 -fobjc-arc -fblocks -ISources/A2540Mouse/include "$test" \
        -framework Cocoa -framework IOKit -framework CoreGraphics -framework Carbon -o "$out/${test:t:r}"
    "$out/${test:t:r}" >"$out/${test:t:r}.log"
    tail -2 "$out/${test:t:r}.log"
done

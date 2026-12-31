#!/bin/zsh -f
set -euo pipefail
cd "${0:A:h:h}"
out="$PWD/.build/a2540-voice-tests"
mkdir -p "$out"
zsh -n Scripts/A2540-Voice.command
for c in Tools/A2540Mic/{a2540-mic-tests,live-tests}.c; do
    xcrun clang -std=gnu11 "$c" -framework CoreAudio -framework AudioToolbox -framework CoreFoundation -o "$out/${c:t:r}"
    "$out/${c:t:r}"
done
for test in Tools/A2540Mic/Dictation/main.m SelfTests/A2540Voice/offline.m; do
    xcrun clang -std=gnu11 -fobjc-arc -fblocks -ISources/A2540Voice/include \
        -mmacosx-version-min=14.2 "$test" -framework Cocoa -framework Carbon -framework IOKit \
        -framework Security -framework ApplicationServices -framework AudioToolbox -framework CoreAudio -o "$out/${test:t:r}"
    "$out/${test:t:r}" --test > "$out/${test:t:r}.log"
    tail -3 "$out/${test:t:r}.log"
done
xcrun clang -Wall -Werror SelfTests/A2540VoiceChannel/source.c -o "$out/fixture"
function compile_session_test() {
    local target="$1"
    shift
    xcrun clang -std=gnu11 -Wall -Wextra -Werror "-DTOOL=\"$out/fixture\"" "$@" \
        SelfTests/A2540VoiceChannel/session.c -o "$out/$target"
}
compile_session_test session
compile_session_test expired -DSESSION_MS=350
compile_session_test watchdog -DWATCH_MS=320
compile_session_test limit -DPRESS_MS=1300
swiftc -D VR_DEV_VOICE -module-cache-path "$PWD/.build/ModuleCache" \
    Sources/vRemote/SiriVoiceChannel.swift SelfTests/A2540VoiceChannel/main.swift -o "$out/channel"
"$out/channel"

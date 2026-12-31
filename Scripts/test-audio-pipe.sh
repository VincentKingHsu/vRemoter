#!/bin/zsh -f
set -euo pipefail
cd "${0:A:h:h}"
mkdir -p .build
swiftc -D AUDIO_PIPE_TEST -module-cache-path "$PWD/.build/ModuleCache" \
  Sources/vRemote/{VRemoteAudioDevice,AudioPipe}.swift SelfTests/AudioPipe/main.swift \
  -o .build/test-audio-pipe
.build/test-audio-pipe

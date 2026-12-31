#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="${0:A:h}"
# 2026-11-09: 脚本已移入 Scripts/，回退一层到项目根
SCRIPT_DIR="${SCRIPT_DIR:h}"
OUTPUT="$SCRIPT_DIR/.build/vremote-self-test"

mkdir -p "${OUTPUT:h}"
swiftc -D DEBUG -module-cache-path "$SCRIPT_DIR/.build/ModuleCache" \
  "$SCRIPT_DIR/Sources/vRemote/BuildVersion.swift" \
  "$SCRIPT_DIR/Sources/vRemote/Localization.swift" \
  "$SCRIPT_DIR/Sources/vRemote/RemoteConnection.swift" \
  "$SCRIPT_DIR/Sources/vRemote/SiriRemoteInput.swift" \
  "$SCRIPT_DIR/Sources/vRemote/ATVV/BridgeError.swift" \
  "$SCRIPT_DIR/Sources/vRemote/ATVV/ADPCMDecoder.swift" \
  "$SCRIPT_DIR/Sources/vRemote/ATVV/ATVVProtocol.swift" \
  "$SCRIPT_DIR/SelfTests/main.swift" \
  -o "$OUTPUT"
"$OUTPUT"

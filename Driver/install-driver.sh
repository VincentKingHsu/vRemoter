#!/bin/zsh -f
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin

SCRIPT_DIR="${0:A:h}"
SOURCE="$SCRIPT_DIR/build/vRemoteDriver.driver"
DESTINATION="/Library/Audio/Plug-Ins/HAL/vRemoteDriver.driver"

if [[ ! -d "$SOURCE" || -L "$SOURCE" || ! -f "$SCRIPT_DIR/build/verified.sha256" ]]; then
  print -u2 "Run Driver/build-driver.sh and pass the loopback test first."
  exit 1
fi

(
  cd "$SCRIPT_DIR/build"
  shasum -a 256 vRemoteDriver.driver/Contents/{Info.plist,MacOS/BlackHole} |
    cmp - verified.sha256
) || { print -u2 "Driver changed after verification. Rebuild before installing."; exit 1; }
codesign --verify --strict --all-architectures -R='identifier "audio.local.vRemoteDriver2chXX"' "$SOURCE"

if [[ "$#" == 1 && "$1" == --check ]]; then
  print "Verified for installation: $SOURCE"
  exit 0
fi
if (( $# != 0 || EUID != 0 )); then
  print -u2 "Use --check to verify only, or run as administrator to install."
  exit 1
fi
if [[ -e "$DESTINATION" || -L "$DESTINATION" ]]; then
  print -u2 "Refusing to overwrite existing path: $DESTINATION"
  exit 2
fi

ditto "$SOURCE" "$DESTINATION"
chown -R root:wheel "$DESTINATION"
find "$DESTINATION" -type d -exec chmod 755 {} \;
find "$DESTINATION" -type f -exec chmod 644 {} \;
chmod 755 "$DESTINATION/Contents/MacOS/BlackHole"

print "Installed: $DESTINATION"
print "Audio services were not restarted. If the device is absent, reload audio later."

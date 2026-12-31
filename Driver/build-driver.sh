#!/bin/zsh -f
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin

SOURCE_DRIVER="/Library/Audio/Plug-Ins/HAL/BlackHole2ch.driver"
SCRIPT_DIR="${0:A:h}"
BUILD_DIR="$SCRIPT_DIR/build"
NAME=vRemoteDriver.driver
OUTPUT_DRIVER="$BUILD_DIR/$NAME"

[[ -d "$SOURCE_DRIVER" ]] || { print -u2 "Missing source driver: $SOURCE_DRIVER"; exit 1; }
mkdir -p "$BUILD_DIR"
stage=$(mktemp -d "$BUILD_DIR/.stage.XXXXXX")
trap 'rm -rf "$stage"' EXIT

driver="$stage/$NAME"
ditto "$SOURCE_DRIVER" "$driver"
codesign --verify --strict --all-architectures --verbose=2 "$driver"
python3 -I "$SCRIPT_DIR/prepare-driver.py" "$driver"
plutil -lint "$driver/Contents/Info.plist"
codesign --force --sign - --timestamp=none "$driver"
codesign --verify --strict --all-architectures --verbose=2 "$driver"
archs=$(lipo -archs "$driver/Contents/MacOS/BlackHole")
[[ "$archs" == "x86_64 arm64" || "$archs" == "arm64 x86_64" ]] ||
  { print -u2 "Unexpected architectures: $archs"; exit 1; }

# A private test host exercises the staged plug-in without registering it in HAL.
clang -Wall -Werror "$SCRIPT_DIR/verify-driver.c" -framework CoreAudio \
  -framework CoreFoundation -o "$stage/verify-driver"
"$stage/verify-driver" "$driver"
(
  cd "$stage"
  shasum -a 256 "$NAME/Contents/Info.plist" "$NAME/Contents/MacOS/BlackHole" > verified.sha256
)

# Retain earlier builds, including partial output from the old in-place builder.
# Only verified builds get a matching receipt for install-driver.sh.
if [[ -e "$OUTPUT_DRIVER" || -L "$OUTPUT_DRIVER" ]]; then
  previous=$(mktemp -d "$BUILD_DIR/previous.XXXXXX")
  mv "$OUTPUT_DRIVER" "$previous/bundle"
  if [[ -f "$BUILD_DIR/verified.sha256" ]]; then
    mv "$BUILD_DIR/verified.sha256" "$previous/"
  fi
  print "Previous output set aside at $previous/bundle"
fi

mv "$driver" "$OUTPUT_DRIVER"
mv "$stage/verified.sha256" "$BUILD_DIR/verified.sha256"
print "Verified: $OUTPUT_DRIVER"

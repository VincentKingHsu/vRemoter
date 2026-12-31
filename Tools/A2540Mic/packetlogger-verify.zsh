# Sourced only by the unprivileged, interactive launchers. Restrict this
# experiment to Apple's command on the user's read-only Additional Tools DMG.
[[ $EUID != 0 && -t 0 && -t 1 && -x /usr/bin/timeout ]] || {
  echo '请在普通用户的本机终端中运行，系统必须提供 timeout。' >&2
  exit 1
}
readonly image='/Volumes/Additional Tools'
readonly packetlogger="$image/Hardware/PacketLogger.app/Contents/Resources/packetlogger"
[[ -x "$packetlogger" && "${packetlogger:A}" == "$packetlogger" &&
   "$(/usr/sbin/diskutil info -plist "$image" | /usr/bin/plutil -extract Writable raw -)" == false ]] || {
  echo '未找到只读的 Apple Additional Tools 镜像，已停止。' >&2
  exit 1
}
/usr/bin/codesign --verify --strict -R='anchor apple and identifier "com.apple.packetlogger"' "$packetlogger"

# The CLI can send zero formatted rows while bluetoothd reports the actual
# reason. Only test for that specific system status. A match in this short
# interval may also reflect another PacketLogger instance.
packetlogger_profile_status() {
  /usr/bin/timeout -k 0.2 4 /usr/bin/log show --last 14s --style compact --info \
    --predicate 'process == "bluetoothd" AND eventMessage CONTAINS[c] "Bluetooth Profile Required"' 2>/dev/null |
    /usr/bin/awk '/^[0-9][0-9][0-9][0-9]-/ && tolower($0) ~ /bluetooth profile required/ {seen=1}
      END {if (seen) print "系统在最近 14 秒提示 Bluetooth Profile Required。请停止测试并核对 Apple 官方说明。"}'
}

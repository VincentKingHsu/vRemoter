#!/bin/zsh -f
# Open all user IPC before privilege elevation. sudo reads the password
# from its controlling tty. stdin and stdout carry only the private protocol.
set -eu
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077
cd "${0:A:h}"
[[ "$PWD" == /private/tmp/vremote-voice.???????? && -O . && ! -L . ]] || exit 1
for item in events request; do
    [[ -p $item && -O $item && ! -L $item ]] || exit 1
done
zmodload zsh/system
sysopen -w -o nofollow -u 3 events
sysopen -r -o nofollow -u 4 request
[[ -p /dev/fd/3 && -p /dev/fd/4 ]] || exit 1
/bin/unlink events
/bin/unlink request
source ./packetlogger-verify.zsh

readonly session="${PWD}/session"
readonly helper="${session:A}"
[[ -L "$session" && -x "$helper" && "$helper" == */'vRemote Dev.app/Contents/Helpers/vRemoteVoice' ]] || exit 1
/usr/bin/codesign --verify --strict --deep "${helper:h:h:h}"
/usr/bin/codesign --verify --strict -R='identifier "local.simaqingfeng.vRemote.dev.voice"' "$helper"

echo 'vRemote Dev · 仅本次会话，最长 8 小时。每次按住 Siri 可说 60 秒。'
echo '专用管理员进程待命时不启动诊断。每句最多 65 秒整机蓝牙诊断，仅在内存中过滤。'
echo '只保留所选语音应用使用 vRemoteDr 2ch。授权后再开启 Skydive 语音或切回豆包输入框。'
echo '按 Esc 或关闭此终端结束遥控器会话。使用 Skydive 时还需在该应用内静音。'
cd /
# -k with a command ignores the timestamp and does not refresh it. Do not
# grant/revalidate a reusable Terminal ticket. This process has no shell loop.
exec /usr/bin/sudo -k -- /usr/bin/timeout -k 0.2 28799.7 "$helper" <&4 >&3 3>&- 4<&-

#!/bin/zsh -f
# The user authorizes the original, time-limited Apple program in Terminal.
# The decoder and the independent input meter always run as the user.
set -eu
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
cd "${0:A:h}"
source ./packetlogger-verify.zsh
app="$(./Live-Build.command live)"
bin="$app/Contents/MacOS/A2540-Live"
meter="$(./Live-Build.command meter)"
"$bin" --check || { echo '请先检查遥控器、映射冲突及虚拟设备是否空闲。'; exit 1; }
umask 077
dir=$(mktemp -d /private/tmp/a2540-live.XXXXXXXX)
touch "$dir/meter.txt" "$dir/counts.txt"
trap 'touch "$dir/stop"' EXIT
printf '%s\n' '仅向 vRemoteDr 2ch 发送遥控器声音。请暂停使用此输入的其他应用。' \
 'A2540-Meter 只测虚拟设备的电平，最多 45 秒。Apple 蓝牙诊断最多 10 秒，涉及整机流量。' \
 '测试工具仅保留计数，不保存音频或原始流量。今天收工后移除蓝牙诊断配置。' \
 '确认开始请按一次回车。按 Ctrl+C 可取消。'
read -r answer
[[ -z "$answer" ]] || exit 1
open -g -n --stdout "$dir/meter.txt" "$meter" --args --watch "$dir"
for i in {1..50}; do
    if grep -q '^METER READY' "$dir/meter.txt"; then break; fi
    sleep .1
done
grep -q '^METER READY' "$dir/meter.txt" || { echo '独立电平表未就绪，未开麦。请先完成自检。'; exit 1; }
printf '%s\n' '请在 Password 提示处授权，然后轻划遥控器。独立窗口绿色就绪后按住 Siri 键说话，松开即静音。'
set +e
/usr/bin/sudo -k -- /usr/bin/timeout -s INT -k 0.2 9.7 "$packetlogger" convert -s -f tpdr 2>&1 |
    "$bin" --live | /usr/bin/tee "$dir/counts.txt"
result=("${pipestatus[@]}")
sleep .45
touch "$dir/stop"
printf 'Apple 退出码 %s，独立工具退出码 %s。124 表示到时停止。\n' "${result[1]}" "${result[2]}" | tee -a "$dir/counts.txt"
for i in {1..20}; do
    if grep -q '^Meter end ' "$dir/meter.txt"; then break; fi
    sleep .1
done
/usr/bin/awk -f ./live-verify.awk "$dir/counts.txt" "$dir/meter.txt"

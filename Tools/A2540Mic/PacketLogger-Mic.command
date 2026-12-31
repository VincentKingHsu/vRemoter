#!/bin/zsh -f
# Interactive one-shot test. Only system timeout and the verified Apple CLI
# are elevated. Nothing from the Bluetooth stream goes to the terminal/log.
set -eu
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
cd "${0:A:h}"
source ./packetlogger-verify.zsh
app="$(../A2540-Mic.command --build-only)"
bin="$app/Contents/MacOS/A2540-Mic"
case "${1:-}" in
  --hold)
    mode=--hold-packet
    "$bin" --check-hold || { echo '侧键不可用或有映射冲突，未启动诊断。'; exit 1; }
    instructions='出现绿色「已就绪」后，按住 Siri 侧键说话。每次最多 4 秒，最多两次，松开关麦。'
    ;;
  '')
    mode=--packetlogger
    "$bin" --inspect >/dev/null || { echo '未找到唯一匹配的 A2540。已停止。'; exit 1; }
    instructions='出现独立窗口请立即点「开始本轮」。红色倒计时期间才需要说话。'
    ;;
  *) exit 2 ;;
esac
umask 077
summary=$(/usr/bin/mktemp -d /private/tmp/a2540-summary.XXXXXXXX)
printf '%s\n' '一次 Apple 蓝牙诊断，独立工具在内存中过滤整机蓝牙流量，限时 10 秒。' \
  '蓝牙描述文件可能持续写入系统私密日志。测试结束后请及时移除。' \
  '在 Password 提示处完成授权后，轻划圆盘几下，不要按键。' \
  "$instructions" \
  '若未进入窗口，结束后只核对系统是否提示需要蓝牙描述文件。' \
  '仅显示并记录计数和测试状态。终端中按 Ctrl+C 可以取消。'
set +e
/usr/bin/sudo -k -- /usr/bin/timeout -s INT -k 0.2 9.7 "$packetlogger" convert -s -f tpdr 2>&1 |
  "$bin" "$mode" | /usr/bin/tee "$summary/counts.txt"
result=("${pipestatus[@]}")
printf 'PacketLogger 退出码 %s，独立工具退出码 %s。124 表示到时停止。\n' "${result[1]}" "${result[2]}" |
  /usr/bin/tee -a "$summary/counts.txt"
if [[ "${result[2]}" == 1 ]]; then
  packetlogger_profile_status | /usr/bin/tee -a "$summary/counts.txt"
fi

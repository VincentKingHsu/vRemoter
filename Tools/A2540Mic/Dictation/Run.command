#!/bin/zsh -f
# Terminal handles the password. The app is launched normally through
# LaunchServices so only its own Accessibility grant is used for the trigger.
set -eu
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
cd "${0:A:h}"
trigger=()
label='按住 Fn'
case "${1:-}" in
    '') source ../packetlogger-verify.zsh ;;
    --option) source ../packetlogger-verify.zsh; trigger=(--option); label='单按 Option 切换' ;;
    --pipe-check) ;;
    *) exit 2 ;;
esac
[[ $EUID != 0 ]] || exit 1
app="$(./Build.command --build-only)"
if /usr/bin/pgrep -x 'A2540-Dictation' >/dev/null; then
    echo '请先关闭上一个 A2540-Dictation 窗口。'
    exit 1
fi
if [[ "${1:-}" != --pipe-check ]]; then
    live="$(../Live-Build.command live)"
    "$live/Contents/MacOS/A2540-Live" --check || { echo '请核对遥控器及虚拟设备。'; exit 1; }
    printf '%s\n' "豆包快捷键模式为 $label。设置不符请取消。" \
        '只在听写测试框中使用豆包输入法。请先暂停使用 vRemoteDr 2ch 的其他应用。' \
        '豆包会处理测试语音。请只说“小猫坐在窗边”和“明天去公园”。' \
        'Apple 整机蓝牙诊断不超过 25 秒。工具只记录计数，不写入原始流量、录音或听写内容。' \
        '请按回车准备，或按 Ctrl+C 取消。'
    read -r answer
    [[ -z "$answer" ]] || exit 1
fi
umask 077
dir=$(mktemp -d /private/tmp/a2540-ime.XXXXXXXX)
touch "$dir/counts.txt"
mkfifo -m 600 "$dir/input"
trap 'if [[ -p "$dir/input" ]]; then /bin/unlink "$dir/input"; fi' EXIT
exec 3<>"$dir/input"
open -g -n --stdout "$dir/counts.txt" "$app" --args --session "$dir/input" "${trigger[@]}" 3>&- &
for i in {1..70}; do
    if grep -q '^Reader ready' "$dir/counts.txt"; then break; fi
    if grep -q '^Preflight rejected' "$dir/counts.txt"; then break; fi
    sleep .1
done
grep -q '^Reader ready' "$dir/counts.txt" || {
    echo '未启动诊断。请检查辅助功能授权、豆包、虚拟设备和按键冲突。'
    exit 1
}
/bin/unlink "$dir/input"
if [[ "${1:-}" == --pipe-check ]]; then
    # Wake poll(2) even on systems that do not report an empty FIFO hangup.
    printf '\n' >&3
    exec 3>&-
    for i in {1..30}; do
        if grep -q '^No live input' "$dir/counts.txt"; then
            echo '管道已建立并关闭。没有诊断输入。'
            exit 0
        fi
        sleep .1
    done
    echo '未确认空管道退出。'
    exit 1
fi
printf '%s\n' '授权后马上轻划圆盘唤醒。窗口就绪再按住 Siri 键，见「请说」再读。松开完成。'
set +e
/usr/bin/sudo -k -- /usr/bin/timeout -s INT -k 0.2 24.7 "$packetlogger" convert -s -f tpdr >&3 2>&1 3>&-
code=$?
exec 3>&-
printf 'Apple 退出码 %s。124 表示到时停止。\n' "$code" | tee "$dir/status.txt"
printf '%s\n' '确认豆包已停止录音，若仍显示录音请在豆包中停止。'

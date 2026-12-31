#!/bin/zsh -f
# Explicitly launched by the tester. No rebuild, installation, sudo,
# microphone command, automatic mouse output or system preference write.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
cd -P -- "${0:A:h:h}"
readonly app="$PWD/dist/dev/vRemote Dev.app"
readonly resources="$app/Contents/Resources"
function acceptanceFailure() {
    print -ru2 -- "$1"
    if [[ -t 0 && "$mode" != --check ]]; then
        read -r "?按回车键关闭…" || :
    fi
    exit 1
}
readonly mode="${1:-}"
[[ -z "$mode" || "$mode" == --check ]] || exit 2
check=$("$PWD/Start-vRemoter-Dev.command" --check) || acceptanceFailure '开发版签名检查未通过。请先检查已打包的 vRemote Dev。'
print -r -- "$check"
cmp -s Scripts/A2540-Voice.command "$resources/A2540-Voice.command" &&
    cmp -s Tools/A2540Mic/packetlogger-verify.zsh "$resources/packetlogger-verify.zsh" ||
    acceptanceFailure '开发版内的诊断脚本与当前源码不一致，请先核对开发包。'
[[ -x "$resources/A2540-Voice.command" ]] || acceptanceFailure '开发包缺少可执行的听写脚本。'
/usr/bin/codesign --verify --strict -R='identifier "local.simaqingfeng.vRemote.dev.voice"' "$app/Contents/Helpers/vRemoteVoice" ||
    acceptanceFailure '开发包缺少已签名的听写会话程序。'
[[ "$mode" != --check ]] || exit 0
[[ "$check" == *"当前开发版 PID 无"* ]] || acceptanceFailure '请先正常退出已运行的 vRemote Dev，再双击此入口。'
print '本次开发版临时关闭 Mac 麦克风采集，不改变已保存的遥控器按键映射。'
print '豆包请选 vRemoteDr 2ch 和「按住 Fn 说话」。确认其他录音应用已暂停。'
print '选中「豆包听写」，仅在点「启动遥控器」后出现的新终端里授权。此窗口可以关闭。'
/usr/bin/open -a TextEdit -f <<'TEXT'
A2540 日常模式验收（临时文稿，无需保存）
保持豆包输入法，先把插入点放到文末。每次等「就绪」再按住 Siri，见「请说」才开口，读完松手。

第一句　小猫坐在窗边。
第二句　明天去公园。
第三句　今天阳光很好。
第四句　出发前记得带水。
第五句　傍晚一起回家。

长句　今天早晨，我先整理了书桌，然后给窗台上的花浇水。午后我和朋友沿着河边散步，经过一座小桥，最后在公园门口买了两个苹果。

一分钟测试　按住一次，读下文。提前读完可从第二段再读。看“请说”旁的本句秒数，剩 5 秒时说“长句测试结束”，继续按到自动停录才松手。

长句开始。今天早晨，我沿着河边的小路向前走。草地上还有露水，桥下的小船刚刚靠岸。船上的人把几个蓝色的箱子搬到岸边，又把一捆绳子整齐地放在木板上。

过了小桥，我在街角的早餐店买了一杯豆浆和两个包子。店门口有一棵很高的树，几只麻雀正在树枝上跳来跳去。旁边的书店刚开门，老板把新到的书摆在窗边。

我挑了一本介绍植物的书，准备周末带去公园。回家的路上，阳光穿过树叶，照在路边的长椅上。一只小猫安静地趴在那里，偶尔抬头看看来往的行人。

跨时段复测　小船已经靠岸。窗边开了三朵花。今天的散步结束了。
自然到期和急停分开测试。急停时按 Mac 的 Esc，等浮条消失才松开侧键。

请在这一行末尾开始听写　→　
TEXT
/usr/bin/open "$app" --args --mapping-window-demo -vRemoter.selectedRemoteModel siriRemote2 -macInputEnabled NO

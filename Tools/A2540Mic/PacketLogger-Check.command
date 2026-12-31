#!/bin/zsh -f
# No microphone or HID calls. Only the Apple-signed CLI and system timeout
# run under sudo. Do not move the filter into the privileged command.
set -eu
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
cd "${0:A:h}"
source ./packetlogger-verify.zsh
printf '%s\n' '只检查 3 秒 Apple 蓝牙诊断。不开麦，脚本不保存原始流量。' \
  '蓝牙描述文件可能持续写入系统私密日志。测试结束后请及时移除。' \
  '结束后只核对系统是否提示需要蓝牙描述文件。' \
  '如同意，请在系统 Password 提示处完成授权。按 Ctrl+C 可取消。'
set +e
/usr/bin/sudo -k -- /usr/bin/timeout -k 0.15 2.8 "$packetlogger" convert -s -f tpdr 2>&1 |
  LC_ALL=C /usr/bin/awk -F '\t' '
    /Bluetooth Profile Required/ || ($2=="Note" && $4 ~ /^42 6[Cc] 75 65 74 6[Ff] 6[Ff] 74 68 20 50 72 6[Ff] 66 69 6[Cc] 65 20 52 65 71 75 69 72 65 64/) {profile=1; exit}
    NF>=4 && $2!="" && $2!="Note" && $4!="" && ($3=="RECV" || $3=="SEND") {
      rows++
      if ($3=="RECV" && ($2=="ACL Receive" || $2=="ATT Receive")) acl++
      if ($3=="RECV" && $2=="L2CAP Receive") l2cap++
      next
    }
    NF<4 && tolower($0) ~ /privilege|permission|unauthorized|not permitted|authenticat/ {denied=1}
    END {
      if (profile) print "需要蓝牙描述文件，停止"
      else if (denied) print "权限未通过，停止"
      else if (rows) printf "收到诊断记录 %d 条，入站 ACL 或 ATT %d 条，L2CAP %d 条\n",rows,acl,l2cap
      else print "没有收到可识别的记录"
    }'
result=("${pipestatus[@]}")
printf 'PacketLogger 退出码 %s，筛选器退出码 %s。124 表示到时停止。\n' "${result[1]}" "${result[2]}"
packetlogger_profile_status

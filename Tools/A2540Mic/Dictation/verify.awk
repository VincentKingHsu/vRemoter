# Read one session's numeric counters only, after the final IME commit.
function number(name,    k,a) {
    for (k=1;k<=NF;k++) {
        split($k,a,"=")
        if (a[1]==name) return a[2]+0
    }
    return -1
}
$1 ~ /^Trigger=/ { split($1,m,"="); mode=m[2] }
$1=="Gate" && $2=="down" { i=number("take"); down[i]=number("t"); presses++ }
$1=="Gate" && $2=="up" { i=number("take"); up[i]=number("t"); releases++ }
($1=="Option" || $1=="Fn") && $2=="start" { start[number("take")]++; key[number("take")]=$1 }
($1=="Option" || $1=="Fn") && $2=="finish" {
    if ($1!=key[number("take")] || ($1=="Fn" && number("released")!=1)) bad++
    fnDelay[number("take")]=number("delay")
    stop[number("take")]++
}
$1=="Fn" && ($2=="deadline" || $2=="tail") { bad++ }
$1=="Head" {
    i=number("take"); head[i]=number("sent"); early[i]=number("decoded"); starts[i]++
}
$1=="Frozen" { i=number("take"); frozen[i]=number("frames"); queued[i]=number("queued"); freezes[i]++ }
$1=="Delivered" { i=number("take"); drained[i]=number("frames"); trail[i]=number("quietBeforeFn"); deliveries[i]++ }
$1=="Doubao" && $2=="active" && number("targetUID")==1 { target[number("take")]++ }
$1=="Doubao" && $2=="stopped" && number("sentStop")==1 { idle[number("take")]++ }
$1=="Hold" && $3 ~ /^duration=/ { physical[$2]=number("physicalRelease") }
$1=="Hold" && $3 ~ /^upToSend=/ { offRequest[$2]=number("upToSend"); offSent[$2]++ }
$1=="Hold" && $3 ~ /^received=/ {
    frames[$2]=number("decoded"); missing[$2]=number("missing")
    if (number("bad") || number("errors") || number("off")) bad++
}
$1=="A2540" && $2=="feature" && $3=="OFF" && $4=="result=00000000" { closed++ }
$1=="A2540" && $2=="feature" && $3=="ON" && $4=="result=00000000" { opened++ }
$1=="Output" {
    i=number("take"); signal[i]=number("signal"); cut[i]=number("cut")
    written[i]=number("written"); rendered[i]=number("rendered"); last[i]=number("last")
    first[i]=number("first"); quiet[i]=number("silence")
}
$1=="Comparison" {
    i=number("take"); matchFirst[i]=number("first"); matchLast[i]=number("last")
    full[i]=number("full"); lengthOK[i]=number("chars")== (i==1 ? 6 : 5)
}
$1=="Live" && $2=="stopped" { halted=(number("routeLost")==0 && number("fault")==0) }
END {
    if (presses!=2 || releases!=2 || !halted || opened!=2 || closed!=2 || up[1]>=down[2]) bad++
    for (i=1;i<=2;i++) {
        fn=(key[i]=="Fn")
        endOK=!fn || (starts[i]==1 && head[i]>=0 && early[i]>=0 && head[i]==(early[i]>3840?3840:early[i]) &&
            freezes[i]==1 && deliveries[i]==1 && queued[i]>=0 && queued[i]<=frozen[i] &&
            frozen[i]==written[i] && written[i]==rendered[i] && drained[i]==rendered[i] && cut[i]==0 &&
            trail[i]>=.070 && fnDelay[i]>=trail[i]-.001 && fnDelay[i]<=.241 &&
            last[i]>=first[i] && quiet[i]>=last[i] && quiet[i]<=up[i]+fnDelay[i]+.002)
        ok=endOK && mode==key[i] && offSent[i]==1 && offRequest[i]>=0 &&
            start[i]==1 && target[i]==1 && stop[i]==1 && idle[i]==1 &&
            down[i]>0 && up[i]>down[i] && physical[i]==1 && frames[i]>0 && signal[i]>0 &&
            first[i]>=down[i] && first[i]<=up[i] && quiet[i]>=up[i] && quiet[i]<=up[i]+(fn?.241:.10) &&
            matchFirst[i]==1 && matchLast[i]==1 && full[i]==1 && lengthOK[i]
        if (!ok) bad++
        printf "第 %d 句  解码 %d 帧  缺帧 %d  松开丢弃 %.1f ms  首/尾/全文匹配 %d/%d/%d  %s\n",
            i,frames[i],missing[i],cut[i]/48,matchFirst[i],matchLast[i],full[i],ok?"通过":"未通过或记录不全"
        if (fn) printf "  开头补送 %.1f ms  开头超限 %.1f ms  松手待发 %.1f ms  Fn 延后 %.0f ms  收尾核对 %s\n",
            head[i]/48,(early[i]-head[i])/48,queued[i]/48,fnDelay[i]*1000,endOK?"通过":"未通过"
    }
    if (bad) { print "本轮不足以确认连续两句听写成功。"; exit 1 }
    print "两次独立按下与松开、虚拟设备、豆包启停、文字比对和虚拟输出静音均通过。"
}

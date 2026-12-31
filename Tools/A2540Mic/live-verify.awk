# Compare exported counters only. Times use the same monotonic clock.
# Input order: the writer's counts.txt, then the independent meter's meter.txt.
function field(name,   k,a) {
    for (k=1;k<=NF;k++) {
        split($k,a,"=")
        if (a[1]==name) return a[2]+0
    }
    return -1
}
FNR==NR {
    if ($1=="Gate" && $2=="down") { i=field("take"); down[i]=field("t"); presses++ }
    if ($1=="Gate" && $2=="up") { i=field("take"); up[i]=field("t"); releases++ }
    if ($1=="Output") {
        i=field("take")
        sent[i]=field("signal"); delivered[i]=field("rendered")
        cut[i]=field("cut"); first[i]=field("first"); quiet[i]=field("silence")
    }
    if ($1=="Hold" && $3 ~ /^received=/) {
        decoded[$2]=field("decoded"); lost[$2]=field("missing")
        if (field("bad") || field("errors") || field("off")) bad++
    }
    if ($1=="A2540" && $2=="feature" && $3=="OFF" && $4=="result=00000000") closed++
    if ($1=="Live" && $2=="stopped") halted=(field("routeLost")==0 && field("fault")==0)
    next
}
$1=="Window" {
    t=field("t"); signal=field("signal")
    if (t<down[1] && field("peak")==0) baseline++
    if (t>up[presses]+.25 && field("peak")==0) tail++
    if (signal==0) next
    matches=0
    for (i=1;i<=presses;i++) {
        # The meter publishes counts for the preceding ~100 ms.
        if (t>=down[i] && t<=up[i]+.18) { got[i]+=signal; matches++ }
    }
    if (matches!=1) bad++
}
$1=="Meter" && $2=="end" {
    measured=field("signal")
    finished=(field("stop")==1 && field("stereoDiff")==0 && field("errors")==0 &&
              field("lastSignal")<=up[presses]+.10)
}
END {
    if (presses<1 || presses>2 || releases!=presses || closed!=presses ||
        !baseline || !tail || !halted || !finished) bad++
    for (i=1;i<=presses;i++) {
        if (!decoded[i] || sent[i]<480 || got[i]!=sent[i] || down[i]<=0 ||
            up[i]<=down[i] || first[i]<down[i] || first[i]>up[i] ||
            quiet[i]<up[i] || quiet[i]>up[i]+.10) bad++
        total+=sent[i]
        printf "第 %d 次  送出 %.3f 秒  有效电平采样 %.0f / %.0f  缺帧 %d  松开丢弃 %.1f ms\n",
            i,delivered[i]/48000,got[i],sent[i],lost[i],cut[i]/48
    }
    if (bad || measured!=total) {
        print "核对未通过或记录不全，请检查电平、松键和停止状态。"
        exit 1
    }
    print "通过 · 虚拟输入与发送计数吻合，已松键并恢复静音。"
}

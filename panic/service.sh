#!/system/bin/sh
# 模块开机钩子：KernelSU / Magisk 在 late_start 执行本文件（不带参数）
#
# 两道闸，缺一不可：
#   1) 没武装过（无 .panic.armed）→ 不起。刷入不自启，这是用户的明确要求：
#      不希望刷个包就有一堆守护进程在后台跑着自己不知道的事。
#   2) 已熔断（有 PANIC.lock）→ 不起。否则用户按了急停，重启一次又自己回来了，
#      那个停止就是假的。

MODDIR=${0%/*}
DSH_ROOT=${DSH_ROOT:-/data/local/dsh}

# 优先用稳定副本（模块目录可能在某些时机不可读），没有就退回包内自带的那份
WATCH=$DSH_ROOT/bin/dsh-panic.sh
[ -f "$WATCH" ] || WATCH=$MODDIR/bin/dsh-panic.sh
[ -f "$WATCH" ] || exit 1

[ -f "$DSH_ROOT/.panic.armed" ] || exit 0
[ -f "$DSH_ROOT/PANIC.lock" ] && exit 0

mkdir -p "$DSH_ROOT/log" "$DSH_ROOT/run/watch" 2>/dev/null

# setsid：脱离当前会话，别让管理器的执行环境退出时把它们带走。
# 个别精简 ROM 的 toybox 没编 setsid，退化成本进程的子进程 —— 差一点，
# 但总比「命令不存在 → 静默没启动」好，那种情况用户会以为自己有保护。
spawn() {
    if command -v setsid >/dev/null 2>&1; then
        setsid sh "$WATCH" --daemon "$1" </dev/null >/dev/null 2>&1 &
    else
        sh "$WATCH" --daemon "$1" </dev/null >/dev/null 2>&1 &
    fi
}

# 刻意不 sleep 等它起来：这个钩子跑得越久，开机越容易被拖慢；
# 守护自己有单例锁，重复调用也只会有一个活下来。
spawn a
spawn b

exit 0

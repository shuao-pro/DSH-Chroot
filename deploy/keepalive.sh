#!/system/bin/sh
# keepalive.sh —— dsh web 的后台保活：抗 LMK + 死了自动拉起
# 仓库位置：deploy/keepalive.sh（随包发布时的名字是 dsh-keepalive.sh）
#
# 解决两件事：
#   1) 被系统杀掉：把 dsh 主进程的 oom_score_adj 钉到 -1000，LMK 不再按内存压力挑它。
#      每次巡检都重新钉一遍（进程重启后这个值会复位）。
#   2) 自己死掉：每 30 秒看一次，进程没了就重新拉起，带节流（防重启风暴）。
#
# 刻意不做的事：
#   · 急停熔断期间绝不拉起 —— 见到 $DSH_ROOT/PANIC.lock 就只空转。
#     否则你按了急停，保活会立刻把 agent 拉回来，急停等于失效。
#   · 不碰端口、不碰 token、不碰挂载 —— 那是 service.sh 的职责，这里只管"活着"。
#
# 用法（必须 root）：
#     su -c 'sh /path/to/keepalive.sh'            # 启动保活（已在跑则只报告状态）
#     su -c 'sh /path/to/keepalive.sh status'     # 看状态
#     su -c 'sh /path/to/keepalive.sh stop'       # 停保活（dsh 本身不动）
#     su -c 'sh /path/to/keepalive.sh pause'      # 临时不拉起（要手动停 dsh 时先 pause）
#     su -c 'sh /path/to/keepalive.sh resume'     # 恢复拉起
#
# 开机自启：把本文件放到 /data/adb/service.d/（KernelSU 开机执行该目录下的 *.sh）。
#           它是普通文件，模块升级不会覆盖；想撤就删掉。

# 开机由 service.d 拉起时 PATH 可能很短，先兜一个基本的
PATH=/system/bin:/system/xbin:$PATH; export PATH

P=${DSH_ROOT:-/data/local/dsh}
J="$P/run/dsh.json"
LOG="$P/log/keepalive.log"
PANIC="$P/PANIC.lock"
HOLD="$P/run/.keepalive.hold"
STATE="$P/run/.keepalive.state"
LOCKD="$P/run/.keepalive.d"

INTERVAL=${KEEPALIVE_INTERVAL:-30}     # 巡检间隔（秒）
MIN_GAP=${KEEPALIVE_MIN_GAP:-120}      # 两次拉起之间至少隔多久（秒）
MAX_FAIL=${KEEPALIVE_MAX_FAIL:-5}      # 连续失败几次后进入 10 分钟冷却

SELF=$0

say() { echo "$*"; }
log() {
    mkdir -p "$P/log" 2>/dev/null
    printf '%s %s\n' "$(date '+%m-%d %H:%M:%S' 2>/dev/null)" "$*" >>"$LOG" 2>/dev/null
}
now() { date +%s 2>/dev/null || echo 0; }

# 当前 dsh web 的 pid：先信 dsh.json，不活再扫 /proc（扫描很贵，只在必要时做）
dsh_pid() {
    _p=$(sed -n 's/.*"pid"[^0-9]*\([0-9][0-9]*\).*/\1/p' "$J" 2>/dev/null | head -1)
    if [ -n "$_p" ] && kill -0 "$_p" 2>/dev/null; then printf '%s' "$_p"; return 0; fi
    _p=$(ps -A -o PID,ARGS 2>/dev/null | grep 'dsh web' | grep -v grep | awk '{print $1}' | head -1)
    [ -n "$_p" ] && { printf '%s' "$_p"; return 0; }
    return 1
}

# 钉住一个进程的抗杀优先级。-1000 = 同等条件下 LMK 最后才考虑它。
pin() {
    [ -n "$1" ] || return 1
    { echo -1000 >"/proc/$1/oom_score_adj"; } 2>/dev/null && return 0
    return 1
}

# 守护自身是否在跑：先看锁里的 pid（脚本被改名也能认），再退回 cmdline 扫描
daemon_pid() {
    _x=$(sed -n '1p' "$LOCKD/pid" 2>/dev/null)
    if [ -n "$_x" ] && kill -0 "$_x" 2>/dev/null; then printf '%s' "$_x"; return 0; fi
    _x=$(ps -A -o PID,ARGS 2>/dev/null | grep -F '__keepalive_daemon' | grep -v grep | awk '{print $1}' | head -1)
    [ -n "$_x" ] && { printf '%s' "$_x"; return 0; }
    return 1
}

read_state() {
    _t=0; _f=0
    if [ -f "$STATE" ]; then
        _t=$(sed -n '1p' "$STATE" 2>/dev/null)
        _f=$(sed -n '2p' "$STATE" 2>/dev/null)
    fi
    case $_t in ''|*[!0-9]*) _t=0 ;; esac
    case $_f in ''|*[!0-9]*) _f=0 ;; esac
}
write_state() { ( umask 077; printf '%s\n%s\n' "$1" "$2" >"$STATE" ) 2>/dev/null; }

# ---------------- 守护主体 ----------------
run_daemon() {
    if ! mkdir "$LOCKD" 2>/dev/null; then
        # 拿不到锁：可能是别人刚拿到还没写 pid（有几十毫秒窗口），先等它写完。
        # 这里**不能立刻删锁重抢** —— 那会把正在启动那个实例的锁删掉，出现双实例。
        _old=""; _i=0
        while [ "$_i" -lt 5 ]; do
            _old=$(sed -n '1p' "$LOCKD/pid" 2>/dev/null)
            [ -n "$_old" ] && break
            sleep 1
            _i=$((_i + 1))
        done
        if [ -n "$_old" ] && kill -0 "$_old" 2>/dev/null; then
            say "已有保活在跑（pid $_old），不重复启动。"
            return 0
        fi
        rm -rf "$LOCKD" 2>/dev/null
        mkdir "$LOCKD" 2>/dev/null || { say "拿不到锁 $LOCKD"; return 1; }
    fi
    printf '%s\n' "$$" >"$LOCKD/pid" 2>/dev/null
    trap 'rm -rf "$LOCKD" 2>/dev/null' EXIT INT TERM

    log "keepalive 启动 pid=$$ 间隔=${INTERVAL}s 最小拉起间隔=${MIN_GAP}s"
    read_state

    while :; do
        if [ -f "$HOLD" ]; then
            _p=$(dsh_pid) && pin "$_p"
            sleep "$INTERVAL"
            continue
        fi

        _p=$(dsh_pid)
        if [ -n "$_p" ]; then
            pin "$_p"
            if [ "$_f" -ne 0 ]; then
                _f=0
                write_state "$_t" 0
                log "dsh 在跑了 pid=$_p，失败计数归零"
            fi
            sleep "$INTERVAL"
            continue
        fi

        # dsh 不在。三道闸：急停熔断 / 挂起 / 节流
        if [ -f "$PANIC" ]; then
            log "熔断锁存在，不拉起 —— 这是急停后的正确状态"
            sleep "$INTERVAL"
            continue
        fi

        _now=$(now)
        if [ "$_t" -gt 0 ] && [ "$((_now - _t))" -lt "$MIN_GAP" ]; then
            sleep "$INTERVAL"
            continue
        fi

        if [ "$_f" -ge "$MAX_FAIL" ]; then
            if [ "$((_now - _t))" -lt 600 ]; then   # 连败太多次，冷却 10 分钟
                sleep "$INTERVAL"
                continue
            fi
            log "冷却结束，再试一次"
            _f=0
        fi

        log "dsh 不在（第 $((_f + 1)) 次拉起）"
        _f=$((_f + 1)); _t=$_now
        write_state "$_t" "$_f"

        DSH_RUNTIME=real "$P/dsh-ctl" start >>"$LOG" 2>&1
        sleep 5
        _p=$(dsh_pid)
        if [ -n "$_p" ]; then
            pin "$_p"
            log "拉起成功 pid=$_p"
            _f=0; write_state "$_t" 0
        else
            log "拉起失败（第 $_f 次），看 $P/log/dsh.log"
        fi
        sleep "$INTERVAL"
    done
}

# ---------------- 动词 ----------------
case ${1:-start} in
    __keepalive_daemon) run_daemon ;;
    start)
        if [ "$(id -u 2>/dev/null)" != "0" ]; then say "需要 root：su -c 'sh $SELF'"; exit 1; fi
        if _x=$(daemon_pid); then
            say "保活已在跑（pid $_x）。"
            sh "$SELF" status
            exit 0
        fi
        mkdir -p "$P/run" "$P/log" 2>/dev/null
        setsid sh "$SELF" __keepalive_daemon </dev/null >>"$LOG" 2>&1 &
        sleep 2
        if _x=$(daemon_pid); then
            say "保活已启动（pid $_x）"
            say "巡检 ${INTERVAL}s；两次拉起最小间隔 ${MIN_GAP}s；日志 $LOG"
            say ""
            say "注意：急停熔断期间不会拉起；要手动停 dsh 请先 'sh $SELF pause'。"
        else
            say "没起来，看 $LOG"
            exit 1
        fi
        ;;
    stop)
        _k=0
        for _p in $(ps -A -o PID,ARGS 2>/dev/null | grep -F '__keepalive_daemon' | grep -v grep | awk '{print $1}'); do
            kill -TERM "$_p" 2>/dev/null && _k=$((_k + 1))
        done
        # 等它真的退出再删锁：立刻删会让紧随其后的 start 误判成"还在跑"
        _w=0
        while [ "$_w" -lt 6 ]; do
            _alive=$(ps -A -o PID,ARGS 2>/dev/null | grep -F '__keepalive_daemon' | grep -v grep | head -1)
            [ -z "$_alive" ] && break
            sleep 1
            _w=$((_w + 1))
        done
        rm -rf "$LOCKD" 2>/dev/null
        log "keepalive 停止（终止 $_k 个）"
        say "已停保活（终止 $_k 个）。dsh 本身没动。"
        ;;
    status)
        _x=$(daemon_pid)
        _p=$(dsh_pid)
        say "保活进程 : ${_x:-未运行}"
        say "dsh 进程 : ${_p:-未运行}"
        [ -n "$_p" ] && say "oom_score_adj : $(cat "/proc/$_p/oom_score_adj" 2>/dev/null || echo '?')（-1000 = LMK 最后才碰它）"
        [ -f "$PANIC" ] && say "急停熔断 : 已落锁（保活不会拉起）"
        [ -f "$HOLD" ] && say "挂起标记 : 存在（保活不会拉起）"
        if [ -f "$STATE" ]; then
            say "上次拉起 : $(sed -n '1p' "$STATE")  连败: $(sed -n '2p' "$STATE")"
        fi
        if [ -f "$LOG" ]; then say ""; say "最近日志："; tail -6 "$LOG"; fi
        ;;
    pause)
        mkdir -p "$P/run" 2>/dev/null
        printf 'paused\n' >"$HOLD" 2>/dev/null
        say "已挂起：即使 dsh 死了也不会被拉起。恢复：sh $SELF resume"
        ;;
    resume)
        rm -f "$HOLD" 2>/dev/null
        say "已恢复拉起。"
        ;;
    *)
        say "用法：sh $SELF [start|status|stop|pause|resume]"
        ;;
esac

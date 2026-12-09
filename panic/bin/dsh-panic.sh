#!/system/bin/sh
# dsh-panic.sh —— DSH 紧急停止核心（模块 panic/ 的 bin，也可脱离模块单独跑）
#
# 用法（模块装好后 $DSH_ROOT/panic-ctl 就是这个脚本的软链，少打字）：
#     su -c '/data/local/dsh/panic-ctl'        # 交互：看一眼目标，输入 y 武装
#     su -c '/data/local/dsh/panic-ctl' fire   # 立刻拉闸（不问，急停不能卡在提示上）
#     su -c '/data/local/dsh/panic-ctl' status # 看状态
#     su -c '/data/local/dsh/panic-ctl' stop   # 撤防（停掉守护，取消开机自恢复）
#     su -c '/data/local/dsh/panic-ctl' unlock # 解除熔断
#
# 武装之后三条触发通道，任意一条即可：
#   · 放一个空文件 /sdcard/DSH-PANIC（文件管理器就能做，不需要 root、不需要终端）
#   · nc <手机IP> 4711     或浏览器开 http://<手机IP>:4711
#   · 再跑一次本脚本并带 fire     （KernelSU 管理器里本模块的 WebUI 也有按钮）
#
# ============================ 设计取舍 ============================
# 威胁模型：agent 在 chroot 里以 root 跑，和你在同一信任域。它能杀进程、删文件，
# 所以"点按钮式停止"不成立。能成立的只有两条：
#   1) 触发通道不经过 Web 控制台（控制台不可达正是要停的场景）
#   2) 停止逻辑常驻内存（mksh 启动时已解析完函数，删脚本杀不死已加载的代码）
#
# 武装是**显式**的：刷模块不会自动起守护，必须有人跑一次并输入 y。
# 武装成功会写 $DSH_ROOT/.panic.armed，此后开机（service.sh）才会自动恢复。
# 这样既不会"刷完就偷偷跑起来"，也不会"重启一次保护就没了"。
# =================================================================

set -u

DSH_ROOT=${DSH_ROOT:-/data/local/dsh}
ROOTFS=${ROOTFS:-/data/local/chroot-distro/ubuntu}
PORT=${PANIC_PORT:-4711}
USE_TCP=${PANIC_TCP:-1}

RUN=$DSH_ROOT/run
LOGDIR=$DSH_ROOT/log
LOCK=$DSH_ROOT/PANIC.lock
ARMED=$DSH_ROOT/.panic.armed     # 武装过才允许开机自恢复（刷入不自启）
FIRING=$DSH_ROOT/.panic.firing.d    # 拉闸互斥（原子 mkdir），防止两个实例同时动手
AUDIT=$LOGDIR/panic.log
PIDS=$RUN/watch
STABLE_DIR=$DSH_ROOT/bin      # 放 bin/ 而不是 panic/：别和哨兵 $DSH_ROOT/PANIC 撞名
STABLE=$STABLE_DIR/dsh-panic.sh
SHORT=$DSH_ROOT/panic-ctl     # 给人打的短路径（customize.sh 建的软链）
# 刻意不叫 $DSH_ROOT/panic：那和哨兵 file $DSH_ROOT/PANIC 只差大小写，
# 在大小写不敏感的环境（MTP、部分文件管理器）里哨兵检查会匹配到软链本身。

# 身份标识用**常驻副本**的文件名，不是 $0。
# 原因：脚本可能被改名、可能从 /sdcard 跑，但守护一律从 $STABLE 重启自己；
# 用 $0 判定"自己人"会在改名后失效，导致 any_instance 永远认为没起来，
# 于是反复拉起 —— 这正是 1.0.0 进程增殖的同类问题。
SELF_NAME=$(basename "$STABLE")

MODE=ui
ROLE=a
DRY=0
FORCE=0

# ---------------------------------------------------------------- 工具

log() {
    mkdir -p "$LOGDIR" 2>/dev/null
    printf '%s [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo -)" \
        "$$" "$*" >>"$AUDIT" 2>/dev/null
}

say() { printf '%s\n' "$*"; }
hr()  { say "------------------------------------------------------------"; }

# DSH 模块目录：按 module.prop 探测，不写死 id
find_dsh_module() {
    for _p in /data/adb/modules/*/module.prop; do
        [ -f "$_p" ] || continue
        _id=$(sed -n 's/^id=//p' "$_p" 2>/dev/null | head -n 1)
        case $_id in
            ''|*panic*) continue ;;
            *DSH*|*Dsh*|*dsh*) printf '%s\n' "${_p%/module.prop}"; return 0 ;;
        esac
    done
    return 1
}

# 收集要停的 PID，三类取并集：
#   1) run/dsh.pid 记录的
#   2) /proc/PID/root 指向 rootfs 的（容器内所有进程）
#   3) 命令行里出现 DSH_ROOT 的（兜底）
target_pids() {
    _out=""
    _add() {
        case ${1:-} in ''|*[!0-9]*) return 0 ;; esac
        case " $_out " in *" $1 "*) return 0 ;; esac
        _out="$_out $1"
    }

    if [ -f "$RUN/dsh.pid" ]; then
        _add "$(sed -n '1p' "$RUN/dsh.pid" 2>/dev/null)"
    fi

    for _d in /proc/[0-9]*; do
        _pid=${_d#/proc/}
        [ "$_pid" = "$$" ] && continue
        _cmd=$( { tr '\000' ' ' <"$_d/cmdline"; } 2>/dev/null ) || _cmd=""
        case $_cmd in
            *panic*|*"$SELF_NAME"*) continue ;;
        esac
        _rt=$(readlink "$_d/root" 2>/dev/null) || _rt=""
        case $_rt in
            "$ROOTFS"|"$ROOTFS"/*) _add "$_pid"; continue ;;
        esac
        case $_cmd in
            *"$DSH_ROOT"*) _add "$_pid" ;;
        esac
    done

    printf '%s\n' "$_out"
}

show_targets() {   # $1 = 标题
    say "$1"
    _pids=$(target_pids)
    _n=0
    for _p in $_pids; do _n=$((_n + 1)); done
    if [ "$_n" = 0 ]; then
        say "  （当前没有 DSH 进程在跑 —— 现在武装也有意义，之后起来的会被抓）"
    else
        for _p in $_pids; do
            _c=$( { tr '\000' ' ' <"/proc/$_p/cmdline"; } 2>/dev/null | cut -c1-64 )
            say "  pid $_p  $_c"
        done
        say "  共 $_n 个"
    fi
}

# ---------------------------------------------------------------- 停止动作

do_panic() {
    _trig=${1:-unknown}
    _t=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo -)

    # 演练：只看不动手，且**必须在落锁之前**返回 —— 演练一次就把自己锁死，
    # 那这个命令就没人敢用了。
    if [ "$DRY" = 1 ]; then
        say ""
        hr
        say "DSH 紧急停止 · 演练（不会动手）"
        hr
        show_targets "会被终止的进程："
        hr
        return 0
    fi

    # 第一件事就是落锁。**不能等扫描完**：扫 /proc 要遍历几百个进程，
    # 慢的时候好几秒（2026-12-09 本地实测 5s）。而"已熔断"这个事实比
    # 后面所有动作都重要 —— 锁一写，守护就不再自愈，用户随时可以看状态。
    mkdir -p "$RUN" 2>/dev/null
    if printf 'trigger=%s\ntime=%s\nrole=%s\n' "$_trig" "$_t" "$ROLE" >"$LOCK" 2>/dev/null; then
        log "熔断锁已写 $LOCK"
    else
        say "  警告：熔断锁写不进 $LOCK —— 重启后可能自愈"
    fi

    say ""
    hr
    say "DSH 紧急停止"
    say "触发源：$_trig"
    say "时间：$_t"
    hr

    _pids=$(target_pids)
    _n=0
    for _p in $_pids; do _n=$((_n + 1)); done
    say "命中进程：$_n 个"
    for _p in $_pids; do
        _c=$( { tr '\000' ' ' <"/proc/$_p/cmdline"; } 2>/dev/null | cut -c1-64 )
        say "  pid $_p  $_c"
    done

    # 先 TERM，给 dsh 时间把状态写盘，避免半截文件
    for _p in $_pids; do kill -TERM "$_p" 2>/dev/null; done
    _i=0
    while [ "$_i" -lt 3 ]; do
        _alive=""
        for _p in $_pids; do
            kill -0 "$_p" 2>/dev/null && _alive="$_alive $_p"
        done
        [ -z "$_alive" ] && break
        sleep 1
        _i=$((_i + 1))
    done

    # 还活着的硬杀（连进程组：dsh 是 setsid 起的，pgid == pid）
    _killed=0
    for _p in $_pids; do
        if kill -0 "$_p" 2>/dev/null; then
            kill -KILL "-$_p" 2>/dev/null || kill -KILL "$_p" 2>/dev/null
            kill -0 "$_p" 2>/dev/null && say "  警告：pid $_p 杀不掉"
            _killed=$((_killed + 1))
        fi
    done
    say "强制终止：$_killed 个"

    # 卸容器挂载，深的先卸，-l 懒卸载不阻塞
    _um=0
    for _m in "$ROOTFS/dev/pts" "$ROOTFS/dev" "$ROOTFS/proc" "$ROOTFS/sys" "$ROOTFS"; do
        umount -l "$_m" 2>/dev/null && _um=$((_um + 1))
    done
    say "已卸载挂载点：$_um 个"

    # 如果装过模块版，顺手写 disable，重启后不被拉起
    _mod=$(find_dsh_module) || _mod=""
    if [ -n "$_mod" ] && [ -d "$_mod" ]; then
        : >"$_mod/disable" 2>/dev/null && say "已禁用模块：$_mod"
    fi

    # 清运行态，避免残留 pid 被误判成"还在跑"
    rm -f "$RUN/dsh.json" "$RUN/dsh.pid" 2>/dev/null

    log "PANIC trigger=$_trig hits=$_n killed=$_killed umount=$_um module=${_mod:-none}"
    hr
    say "已熔断。守护会自动退出，不会再拉起 DSH。"
    say "恢复：su -c '$SHORT unlock'  然后  重新武装"
    return 0
}

# ---------------------------------------------------------------- 触发通道

# 通道 1：哨兵文件。最朴素也最可靠 —— 任何文件管理器都能创建
#
# 两个实例会同时看到哨兵（这是正常的），但拉闸只能有一次：mkdir 原子抢锁，
# 抢到的那个负责动手，另一个直接退出。没有这把锁会出现"双杀 + 双卸载 +
# 两份输出交错"，2026-12-09 本地实测就是这么撞的。
check_sentinels() {
    for _s in "$DSH_ROOT/PANIC" /sdcard/DSH-PANIC /storage/emulated/0/DSH-PANIC /data/local/tmp/DSH-PANIC; do
        if [ -e "$_s" ]; then
            if ! mkdir "$FIRING" 2>/dev/null; then
                log "哨兵命中但他人已抢到（$_s），本实例退出"
                exit 0
            fi
            rm -f "$_s" 2>/dev/null
            log "哨兵命中 $_s"
            do_panic "file:$_s"
            return 0
        fi
    done
    return 1
}

# 通道 2：TCP。给人不在设备旁的场景。故意不鉴权 —— 宁可被误触，
# 也不能因为忘了密码而漏停。
tcp_channel() {
    while :; do
        [ -f "$LOCK" ] && return 0
        command -v nc >/dev/null 2>&1 || return 0
        if printf 'DSH-PANIC FIRED\n' | nc -l -p "$PORT" >/dev/null 2>&1; then
            do_panic "tcp:$PORT"
            return 0
        fi
        sleep 2
    done
}

# 扫 /proc 判断某个 role 是否真有活实例。
# 不看 pid 文件：新实例从 fork 到写 pid 之间有窗口期，检测必然失败，
# 而"检测失败 → 拉起新实例"一旦闭环就是指数扩散（1.0.0 长到 6 个就是这么来的）。
any_instance() {
    _want="--daemon $1"
    for _d in /proc/[0-9]*; do
        _pid=${_d#/proc/}
        [ "$_pid" = "$$" ] && continue
        [ -r "$_d/cmdline" ] || continue
        _c=$( { tr '\000' ' ' <"$_d/cmdline"; } 2>/dev/null )
        case $_c in
            *"$SELF_NAME"*)
                case $_c in *"$_want"*) return 0 ;; esac ;;
        esac
    done
    return 1
}

start_peer() {
    _other=$1
    any_instance "$_other" && return 0
    _ts="$PIDS/.spawn.$_other"
    _now=$(date +%s 2>/dev/null || echo 0)
    _last=$(sed -n '1p' "$_ts" 2>/dev/null)
    case $_last in ''|*[!0-9]*) _last=0 ;; esac
    # 10 秒冷却：即使误判也只多一个进程
    if [ "$_now" -gt 0 ] && [ $((_now - _last)) -lt 10 ]; then return 0; fi
    printf '%s\n' "$_now" >"$_ts" 2>/dev/null
    # 脱离会话，否则本进程一死它也受牵连
    if command -v setsid >/dev/null 2>&1; then
        setsid sh "$STABLE" --daemon "$_other" </dev/null >/dev/null 2>&1 &
    else
        sh "$STABLE" --daemon "$_other" </dev/null >/dev/null 2>&1 &
    fi
    log "peer $_other 已重启"
}

# ---------------------------------------------------------------- 守护模式

run_daemon() {
    mkdir -p "$RUN" "$LOGDIR" "$PIDS" 2>/dev/null

    [ -f "$LOCK" ] && exit 0     # 已熔断，不起

    # 同一 role 只允许一个实例。mkdir 原子，抢不到就说明已有活实例
    SLOCK="$PIDS/$ROLE.d"
    if ! mkdir "$SLOCK" 2>/dev/null; then
        _hp=$(sed -n '1p' "$SLOCK/pid" 2>/dev/null)
        _alive=0
        case $_hp in
            ''|*[!0-9]*) _alive=0 ;;
            *) kill -0 "$_hp" 2>/dev/null && _alive=1 ;;
        esac
        [ "$_alive" = 1 ] && exit 0
        rm -rf "$SLOCK" 2>/dev/null
        mkdir "$SLOCK" 2>/dev/null || exit 0
    fi
    printf '%s\n' "$$" >"$SLOCK/pid" 2>/dev/null
    trap 'rm -rf "$SLOCK" 2>/dev/null' EXIT INT TERM HUP
    printf '%s\n' "$$" >"$PIDS/$ROLE.pid" 2>/dev/null

    case $ROLE in a) _peer=b ;; *) _peer=a ;; esac
    log "watch 启动 role=$ROLE pid=$$ port=$PORT"

    # 只有 role a 绑端口：两个实例抢 4711 时后者必然失败，会空转
    if [ "$ROLE" = a ] && [ "$USE_TCP" = 1 ]; then
        ( tcp_channel ) &
    fi

    while :; do
        [ -f "$LOCK" ] && exit 0
        check_sentinels && exit 0
        any_instance "$_peer" || start_peer "$_peer"
        sleep 1
    done
}

# ---------------------------------------------------------------- 交互模式

do_arm() {
    if [ -f "$LOCK" ]; then
        say "已处于熔断状态：$LOCK"
        say "先解除：su -c '$SHORT unlock'"
        return 1
    fi

    say ""
    hr
    say "DSH 紧急停止 · 武装前确认"
    hr
    rm -rf "$FIRING" 2>/dev/null   # 清掉上次拉闸留下的互斥残留
    show_targets "现在会被停止的进程："
    say ""
    say "武装后三条触发通道（任意一条即拉闸）："
    say "  1) 放一个空文件  /sdcard/DSH-PANIC"
    say "  2) nc <手机IP> $PORT    或浏览器开 http://<手机IP>:$PORT"
    say "  3) su -c '$SHORT fire'"
    say ""
    say "拉闸动作：TERM 全部 DSH 进程 → 3 秒后 KILL → 卸容器挂载 → 清运行态"
    say "        并写熔断锁，守护随即退出，不会被自动拉起"
    say ""
    say "武装后重启会自动恢复（写 $ARMED）；stop 撤防则取消该标记。"
    hr

    if [ "$FORCE" = 1 ]; then
        say "（-y：跳过确认）"
    else
        printf '输入 y 启动，其它任意键退出：'
        _ans=""
        if ! read -r _ans; then
            say ""
            say "读不到输入（非交互环境）。改用：$SHORT -y"
            return 1
        fi
        case $_ans in
            [yY]*) : ;;
            *) say ""; say "已取消，未做任何改动。"; return 1 ;;
        esac
    fi

    # 装到稳定位置：/sdcard 可能被卸载，守护必须从固定路径重启自己。
    # 用「写 .new 再 mv」而不是直接 cp -f 到 $STABLE：从软链（$DSH_ROOT/panic）
    # 调进来时 $0 指向的就是 $STABLE 本身，直接 cp 会边读边截断，把脚本写坏。
    mkdir -p "$STABLE_DIR" 2>/dev/null
    _src=$0
    [ -L "$_src" ] && _src=$(readlink "$_src" 2>/dev/null || echo "$_src")
    if [ "$_src" != "$STABLE" ]; then
        if ! cmp -s "$_src" "$STABLE" 2>/dev/null; then
            if cp -f "$_src" "$STABLE.new" 2>/dev/null; then
                chmod 755 "$STABLE.new" 2>/dev/null
                mv -f "$STABLE.new" "$STABLE" 2>/dev/null || rm -f "$STABLE.new" 2>/dev/null
            else
                say "无法写入 $STABLE（需要 root）"; return 1
            fi
        fi
    fi

    # 清掉旧模块版守护，避免两套并存互相打架
    _old=$(ps -A -o PID,ARGS 2>/dev/null | sed -n '/panic-watch\.sh/p' | sed -n 's/^ *\([0-9][0-9]*\).*/\1/p')
    for _p in $_old; do kill -9 "$_p" 2>/dev/null; done
    [ -n "$_old" ] && say "已清理旧模块守护：$(printf '%s' $_old)"

    say ""
    say "正在启动守护…"
    mkdir -p "$PIDS" 2>/dev/null
    for _r in a b; do
        if command -v setsid >/dev/null 2>&1; then
            setsid sh "$STABLE" --daemon "$_r" </dev/null >/dev/null 2>&1 &
        else
            sh "$STABLE" --daemon "$_r" </dev/null >/dev/null 2>&1 &
        fi
    done
    sleep 2

    _ok=0
    for _r in a b; do
        if any_instance "$_r"; then
            _p=$(sed -n '1p' "$PIDS/$_r.pid" 2>/dev/null)
            say "  守护 $_r 已就位  pid=${_p:-?}"
            _ok=$((_ok + 1))
        else
            say "  守护 $_r 启动失败"
        fi
    done

    hr
    if [ "$_ok" = 2 ]; then
        # 只有真起来一对才写 armed 标记。写了它，service.sh 才会在开机时恢复武装。
        printf 'armed_at=%s\nrole_pair=a,b\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo -)" >"$ARMED" 2>/dev/null
        say "武装完成（已记录，重启后自动恢复）。验证："
        say "  su -c 'touch /sdcard/DSH-PANIC'"
        say "（正常的话 1 秒内就会拉闸并打印停止过程）"
        say ""
        say "只看不动手：$SHORT test"
        say "撤防：       $SHORT stop"
    else
        rm -f "$ARMED" 2>/dev/null
        say "只有 $_ok/2 起来了 —— 别信它，先看 $AUDIT"
        return 1
    fi
    return 0
}

# ---------------------------------------------------------------- 其它动词

do_status() {
    say ""
    hr
    say "DSH 急停状态"
    hr
    if [ -f "$LOCK" ]; then
        say "熔断：已触发"
        cat "$LOCK" 2>/dev/null | sed 's/^/  /'
    else
        say "熔断：未触发"
    fi
    say ""
    say "守护："
    _n=0
    for _r in a b; do
        if any_instance "$_r"; then
            _p=$(sed -n '1p' "$PIDS/$_r.pid" 2>/dev/null)
            say "  $_r 运行中  pid=${_p:-?}"
            _n=$((_n + 1))
        fi
    done
    [ "$_n" = 0 ] && say "  无（未武装）"
    if [ -f "$ARMED" ]; then
        say "开机自恢复：已登记（$(sed -n 's/^armed_at=//p' "$ARMED" 2>/dev/null)）"
    else
        say "开机自恢复：未登记（重启后不会自动武装）"
    fi
    _mod=$(find_dsh_module) || _mod=""
    say "DSH 模块：${_mod:-未找到}"
    if ps -A -o ARGS 2>/dev/null | grep -q panic-watch.sh; then
        say "  ⚠ 还有旧模块版 panic-watch 在跑，建议 $SHORT stop 清理"
    fi
    say ""
    say "DSH 本体："
    if [ -f "$RUN/dsh.json" ]; then
        sed 's/^/  /' "$RUN/dsh.json" 2>/dev/null
    else
        say "  未运行（无 run/dsh.json）"
    fi
    say ""
    say "哨兵路径（放任意一个即拉闸）："
    say "  /sdcard/DSH-PANIC"
    say "  /storage/emulated/0/DSH-PANIC"
    say "  $DSH_ROOT/PANIC"
    return 0
}

do_stop() {
    _n=0
    for _r in a b; do
        _p=$(sed -n '1p' "$PIDS/$_r.pid" 2>/dev/null)
        case $_p in
            ''|*[!0-9]*) : ;;
            *) kill -9 "$_p" 2>/dev/null && _n=$((_n + 1)) ;;
        esac
    done
    # 再扫一遍 /proc，防止 pid 文件丢了还有残兵
    for _d in /proc/[0-9]*; do
        _pid=${_d#/proc/}
        [ "$_pid" = "$$" ] && continue
        _c=$( { tr '\000' ' ' <"$_d/cmdline"; } 2>/dev/null ) || _c=""
        case $_c in
            *"$SELF_NAME"*" --daemon "*) kill -9 "$_pid" 2>/dev/null && _n=$((_n + 1)) ;;
            *panic-watch.sh*) kill -9 "$_pid" 2>/dev/null && _n=$((_n + 1)) ;;
        esac
    done
    rm -rf "$PIDS" 2>/dev/null
    rm -f "$ARMED" 2>/dev/null
    say "已撤防，终止守护进程 $_n 个。"
    say "已清除武装标记 —— 重启后不会自动恢复。"
    [ -f "$LOCK" ] && say "注意：熔断锁仍在（$LOCK），要解除请用 unlock。"
    return 0
}

do_unlock() {
    rm -f "$LOCK" 2>/dev/null
    rm -rf "$FIRING" 2>/dev/null
    say "熔断锁已清除：$LOCK"
    _mod=$(find_dsh_module) || _mod=""
    if [ -n "$_mod" ] && [ -e "$_mod/disable" ]; then
        rm -f "$_mod/disable" 2>/dev/null && say "已移除模块禁用标记：$_mod/disable"
    fi
    say "下一步：重新武装  su -c '$SHORT'"
    return 0
}

# ---------------------------------------------------------------- 主分发

while [ $# -gt 0 ]; do
    case $1 in
        --daemon) MODE=daemon; ROLE=${2:-a}; shift 2 ;;
        --role)   ROLE=${2:-a}; shift 2 ;;
        --dry-run) DRY=1; shift ;;
        -y|--yes) FORCE=1; [ "$MODE" = ui ] && MODE=arm; shift ;;
        fire)     MODE=fire; shift ;;
        test)     MODE=test; shift ;;
        status)   MODE=status; shift ;;
        stop|disarm) MODE=stop; shift ;;
        unlock)   MODE=unlock; shift ;;
        help|-h|--help) MODE=help; shift ;;
        *)        shift ;;
    esac
done

case $MODE in
    daemon)
        run_daemon
        ;;
    fire)
        # 不用互斥锁：急停允许重复触发（第一次若中途失败，人还能再按一次）。
        # do_panic 是幂等的 —— 锁重写、进程已死就跳过、卸载再执行一次无害。
        do_panic "manual"
        exit 0
        ;;
    test)
        DRY=1
        say ""
        show_targets "演练（不会动手）："
        say ""
        say "（演练模式：想真拉闸用 fire）"
        ;;
    status)
        do_status
        ;;
    stop)
        do_stop
        ;;
    unlock)
        do_unlock
        ;;
    arm|ui|"")
        do_arm
        ;;
    help)
        say "用法： $SHORT [动词]"
        say "  （不带动词）  交互武装：看一眼目标，输入 y 启动"
        say "  -y            跳过交互，直接武装"
        say "  fire          立刻拉闸"
        say "  test          演练：只列目标不动手"
        say "  status        看状态（含开机自恢复是否登记）"
        say "  stop          撤防（停守护 + 取消开机自恢复，不熔断）"
        say "  unlock        解除熔断"
        ;;
    *)
        do_arm
        ;;
esac

#!/system/bin/sh
# uninstall.sh —— 模块卸载钩子
#
# 停守护、清锁、清哨兵、清软链和稳定副本。**审计日志保留** —— 那是
# "谁在什么时候拉了闸"的唯一记录，卸载时抹掉等于销毁证据。
# 目录 $DSH_ROOT/log 里除了 panic.log 还有 DSH 自己的日志，更不能整目录删。

DSH_ROOT=${DSH_ROOT:-/data/local/dsh}
PIDS=$DSH_ROOT/run/watch

for r in a b; do
    f=$PIDS/$r.pid
    [ -f "$f" ] || continue
    v=$(sed -n '1p' "$f" 2>/dev/null)
    case $v in
        ''|*[!0-9]*) continue ;;
    esac
    kill -TERM "$v" 2>/dev/null && echo "- 已停守护 $r (pid $v)"
done

# pid 文件可能已丢，再扫 /proc 兜一遍，别留残兵
for p in $(ps -A -o PID,ARGS 2>/dev/null | sed -n '/dsh-panic\.sh/p' | sed -n '/--daemon/p' | sed -n 's/^ *\([0-9][0-9]*\).*/\1/p'); do
    kill -9 "$p" 2>/dev/null && echo "- 已强制停止 pid $p"
done
# 1.0.x 的旧守护
for p in $(ps -A -o PID,ARGS 2>/dev/null | sed -n '/panic-watch\.sh/p' | sed -n 's/^ *\([0-9][0-9]*\).*/\1/p'); do
    kill -9 "$p" 2>/dev/null && echo "- 已强制停止旧版守护 pid $p"
done

rm -rf "$PIDS" 2>/dev/null
rm -f "$DSH_ROOT/PANIC" /sdcard/DSH-PANIC /storage/emulated/0/DSH-PANIC /data/local/tmp/DSH-PANIC 2>/dev/null

# 熔断锁与武装标记都清掉，否则重装后守护会以为还在熔断 / 还在武装状态
rm -f "$DSH_ROOT/PANIC.lock" "$DSH_ROOT/.panic.armed" 2>/dev/null
rm -rf "$DSH_ROOT/.panic.firing.d" 2>/dev/null

# 稳定副本与软链是模块装的，一起清（审计日志不动）
rm -f "$DSH_ROOT/panic" "$DSH_ROOT/panic-ctl" "$DSH_ROOT/bin/dsh-panic.sh" 2>/dev/null
rmdir "$DSH_ROOT/bin" 2>/dev/null

# 重新启用 DSH 模块（如果是被 panic 禁用掉的）
for p in /data/adb/modules/*/module.prop; do
    [ -f "$p" ] || continue
    id=$(sed -n 's/^id=//p' "$p" 2>/dev/null | head -n 1)
    case $id in
        dsh-panic|'') continue ;;
        *DSH*|*Dsh*|*dsh*)
            if [ -f "${p%/module.prop}/disable" ]; then
                rm -f "${p%/module.prop}/disable" 2>/dev/null && echo "- 已重新启用 ${p%/module.prop}"
            fi
            ;;
    esac
done

echo "- 紧急停止能力已移除（守护不再运行）"
echo "- 审计日志保留在 $DSH_ROOT/log/panic.log"
exit 0

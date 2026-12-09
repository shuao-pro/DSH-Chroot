#!/system/bin/sh
# customize.sh —— 模块安装钩子（KernelSU / Magisk 的安装器 source 本文件）
#
# 包根故意**不放 install.sh**：管理器用「包根有无 install.sh」判断 legacy 模块，
# 命中就只解压几个固定路径、不解 bin/ —— 这个坑 DSH 模块踩过（docs/pitfalls.md A23）。
#
# 本版的核心变化：**装完不自动武装**。
# 1.0.x 在这里直接起守护，好处是"装完就有效"，坏处是刷包即静默常驻、用户不知道
# 有任何东西在跑。现在改成显式武装（跑一次 $DSH_ROOT/panic-ctl 并输 y），
# 武装成功才写 .panic.armed，之后开机才自动恢复。刷入 → 零副作用。

DSH_ROOT=${DSH_ROOT:-/data/local/dsh}

_fail() {
    if command -v abort >/dev/null 2>&1; then
        abort "$@"
    fi
    echo "! $*" >&2
    exit 1
}

[ -n "${MODPATH:-}" ] || _fail "customize.sh: 安装器未提供 MODPATH"
[ -f "$MODPATH/module.prop" ] || _fail "customize.sh: 找不到 module.prop"
[ -f "$MODPATH/bin/dsh-panic.sh" ] || _fail "customize.sh: 包内缺 bin/dsh-panic.sh"

# 安装器解包后统一设成 0644，执行位要自己补回来
for f in service.sh uninstall.sh bin/dsh-panic.sh; do
    if [ -e "$MODPATH/$f" ]; then
        set_perm 0 0 0755 "$MODPATH/$f" 2>/dev/null || chmod 0755 "$MODPATH/$f" 2>/dev/null || true
    fi
done

mkdir -p "$DSH_ROOT/log" "$DSH_ROOT/run/watch" "$DSH_ROOT/bin" 2>/dev/null || _fail "建目录失败: $DSH_ROOT"

# 稳定副本：守护重启自己、开机恢复都用这条路径。
# 不复用模块目录，是因为模块可能被 disable、升级时也会整体替换；
# 稳定副本在 $DSH_ROOT 下，不受模块生命周期影响（卸载时由 uninstall.sh 清）。
cp -f "$MODPATH/bin/dsh-panic.sh" "$DSH_ROOT/bin/dsh-panic.sh" 2>/dev/null || _fail "写入稳定副本失败"
chmod 0755 "$DSH_ROOT/bin/dsh-panic.sh" 2>/dev/null || true

# 短命令指向同一个文件。逻辑只有一份，避免"改了 A 忘了 B"。
# 名字用 panic-ctl 而不是 panic：后者和哨兵 $DSH_ROOT/PANIC 只差大小写，
# 在大小写不敏感的环境里会把软链自己当成哨兵命中并删掉。
ln -sf "$DSH_ROOT/bin/dsh-panic.sh" "$DSH_ROOT/panic-ctl" 2>/dev/null || true
rm -f "$DSH_ROOT/panic" 2>/dev/null   # 1.1.0 早期构建遗留的旧软链

# 升级场景：清掉 1.0.x 的 panic-watch 守护。不清会新旧两套并存，
# 同一份哨兵被两边各拉一次闸（双写锁、双卸载），而且旧版还有进程增殖问题。
for p in $(ps -A -o PID,ARGS 2>/dev/null | sed -n '/panic-watch\.sh/p' | sed -n 's/^ *\([0-9][0-9]*\).*/\1/p'); do
    kill -9 "$p" 2>/dev/null && echo "- 已清理旧版守护 pid $p"
done
rm -rf "$DSH_ROOT/run/watch/a.d" "$DSH_ROOT/run/watch/b.d" 2>/dev/null

echo "- 核心已装到 $DSH_ROOT/bin/dsh-panic.sh"
echo "- 短命令：$DSH_ROOT/panic-ctl"
echo ""
echo "- 现在**未武装**（刷入不自启，这是故意的）"
echo "- 武装：su -c '$DSH_ROOT/panic-ctl'   然后输入 y"
echo "- 状态：su -c '$DSH_ROOT/panic-ctl status'"
echo "- 也可以在 KernelSU 管理器里点本模块的「打开」，用 WebUI 的按钮"
echo "- 武装后重启自动恢复；stop 撤防则取消该标记"

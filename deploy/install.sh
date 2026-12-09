#!/system/bin/sh
# install.sh —— DSH Chroot 一键部署入口
#
# 这个脚本假定自己被打包在部署目录里，同目录下有：
#   DSH-Chroot-<version>.zip                模块包（KernelSU/Magisk），按通配符自动识别
#   ubuntu-base-24.04.3-base-arm64.tar.gz   Ubuntu 24.04 rootfs
#   node-24.21.0.tar.gz                     payload：node 层
#   dsh-0.2.1-rc.4.tar.gz                   payload：dsh 层
#   node.json / dsh.json                    两层清单（含 sha256）
#
# 用法（root shell）：
#   sh /sdcard/Download/dsh-deploy/install.sh
#
# 全过程不需要联网。已就绪的步骤会自动跳过，可以反复执行。
#
# 退出码：0 成功 · 10 前置不满足 · 11 需要重启后再跑 · 20 rootfs 失败
#         30 payload 失败 · 40 启动失败

set -u

# 脚本所在目录 = 部署目录（不依赖用户传参，也不依赖当前工作目录）
DIR=$(cd "$(dirname "$0")" 2>/dev/null && pwd)
[ -n "$DIR" ] || { printf '错误: 无法定位脚本所在目录\n' >&2; exit 10; }

DSH_ROOT=${DSH_ROOT:-/data/local/dsh}
ROOTFS=${ROOTFS:-/data/local/chroot-distro/ubuntu}

# DSH_RUNTIME：1.0.6.2 起 service.sh 的默认值已是 real，这里仍显式 export 一次，
# 作为"将来再改默认值"时的保险（fake 只起占位进程，不写 run/dsh.json、不建容器 /dev，
# diag 会把它误报成 SIG-NOT-ROOTFS —— 那是后果，不是根因）。
DSH_RUNTIME=${DSH_RUNTIME:-real}
export DSH_RUNTIME

# 模块包不写死版本号：部署目录里只有一个 DSH-Chroot-*.zip，认它就行。
# 写死的话，每次发版都要改这个脚本 —— 而"改了源码忘了改脚本"正是这类包最常见的坏法。
MODZIP=$(ls "$DIR"/DSH-Chroot-*.zip 2>/dev/null | head -n 1)
[ -n "$MODZIP" ] || { printf '错误: 部署目录里找不到 DSH-Chroot-*.zip\n' >&2; exit 10; }
ROOTFS_TGZ=$DIR/ubuntu-base-24.04.3-base-arm64.tar.gz
INBOX=$DSH_ROOT/inbox

say()  { printf '%s\n' "$*"; }
step() { printf '\n=== %s ===\n' "$*"; }
ok()   { printf '  ✓ %s\n' "$*"; }
no()   { printf '  ✗ %s\n' "$*"; }
die()  { printf '\n错误: %s\n' "$1" >&2; exit "${2:-1}"; }

sha_of() { sha256sum "$1" 2>/dev/null | cut -d' ' -f1; }

# json 里声明的 sha256 是否与文件实际值一致
layer_ok() {
    _w=$(sed -n 's/.*"sha256"[[:space:]]*:[[:space:]]*"\([0-9a-f]\{64\}\)".*/\1/p' "$2" 2>/dev/null)
    _g=$(sha_of "$1")
    [ -n "$_w" ] && [ "$_w" = "$_g" ]
}

# ---------------------------------------------------------------- 1. 前置

step "1. 前置检查"
[ "$(id -u 2>/dev/null)" = "0" ] || die "需要 root 权限，请先 su" 10
ok "root"

_abi=$(getprop ro.product.cpu.abi 2>/dev/null)
case $_abi in
    arm64-*) ok "架构 $_abi" ;;
    *) die "本项目只在 arm64 上验证过，当前: ${_abi:-未知}" 10 ;;
esac

say "  部署目录：$DIR"
[ -f "$MODZIP" ]     || die "缺模块包 $MODZIP" 10
[ -f "$ROOTFS_TGZ" ] || die "缺 rootfs $ROOTFS_TGZ" 10
for f in node.json dsh.json; do
    [ -f "$DIR/$f" ] || die "缺清单 $DIR/$f" 10
done
_nt=$(ls "$DIR"/node-*.tar.gz 2>/dev/null | head -n 1)
_dt=$(ls "$DIR"/dsh-*.tar.gz  2>/dev/null | head -n 1)
[ -n "$_nt" ] || die "缺 node 层 tarball" 10
[ -n "$_dt" ] || die "缺 dsh 层 tarball" 10
ok "部署文件齐全"

# 不用 awk：Android 的 toybox 不保证带 awk。tr/cut 是 toybox 必备的，更稳
_free=$(df -k /data 2>/dev/null | tail -n 1 | tr -s ' ' | cut -d' ' -f4)
case ${_free:-} in
    ''|*[!0-9]*) _free="" ;;
    *) _free=$(( _free / 1024 )) ;;
esac
[ -n "$_free" ] && say "  /data 可用约 ${_free} MB（需要 1024+）"
[ -n "$_free" ] && [ "$_free" -lt 1024 ] && die "空间不足" 10

# ---------------------------------------------------------------- 2. 模块

step "2. 模块"
if [ -x "$DSH_ROOT/dsh-ctl" ]; then
    ok "模块已装：$DSH_ROOT/dsh-ctl"
else
    say "  模块还没装上，尝试自动安装 $MODZIP"
    _done=""
    # KernelSU / ReSukiSU
    for c in /data/adb/ksud /data/adb/ksu/bin/ksud; do
        [ -x "$c" ] || continue
        say "  用 $c 安装…"
        "$c" module install "$MODZIP" && _done="ksud" && break
    done
    # Magisk
    if [ -z "$_done" ]; then
        for c in /data/adb/magisk/magisk /data/adb/magisk; do
            [ -x "$c" ] || continue
            say "  用 $c 安装…"
            "$c" --install-module "$MODZIP" && _done="magisk" && break
        done
    fi
    if [ -z "$_done" ]; then
        no "没有可用的自动安装通道（ksud / magisk 都没找到）"
        die "请到 Root 管理器里手动安装 $MODZIP，重启后再跑本脚本" 11
    fi
    say ""
    say "  模块已安装（通道：$_done），但开机脚本要等下次启动才生效。"
    say "  请【重启设备】，然后重新运行本脚本："
    say "    sh $DIR/install.sh"
    exit 11
fi

# ---------------------------------------------------------------- 3. rootfs

step "3. rootfs"
if [ -e "$ROOTFS/bin/sh" ]; then
    ok "已存在，跳过：$ROOTFS"
else
    say "  解包 $ROOTFS_TGZ"
    say "  （29 MB → 约 105 MB，几十秒）"
    mkdir -p "$ROOTFS" || die "无法创建 $ROOTFS" 20
    tar -xf "$ROOTFS_TGZ" -C "$ROOTFS" || die "解包失败" 20
    [ -e "$ROOTFS/bin/sh" ] || die "解包完但 $ROOTFS/bin/sh 不存在" 20
    ok "rootfs 就绪"
    # rootfs 来自 tarball，里面没有可用的 DNS：
    # 不写这个，容器里一切联网（含 dsh 调 API）都会卡在解析上
    printf 'nameserver 223.5.5.5\nnameserver 119.29.29.29\nnameserver 8.8.8.8\n' \
        > "$ROOTFS/etc/resolv.conf" 2>/dev/null && ok "已写 resolv.conf"
fi

# ---------------------------------------------------------------- 4. payload

step "4. payload"
mkdir -p "$INBOX" || die "无法创建 $INBOX" 30

if [ -f "$INBOX/node.json" ] && [ -f "$INBOX/dsh.json" ] \
   && ls "$INBOX"/node-*.tar.gz >/dev/null 2>&1 && ls "$INBOX"/dsh-*.tar.gz >/dev/null 2>&1 \
   && layer_ok "$(ls "$INBOX"/node-*.tar.gz | head -n 1)" "$INBOX/node.json" \
   && layer_ok "$(ls "$INBOX"/dsh-*.tar.gz  | head -n 1)" "$INBOX/dsh.json"; then
    ok "inbox 里已有两层且校验通过，跳过投递"
else
    # 不能只看"文件在不在"：上次失败可能留下半截文件，
    # bootstrap 会以 sha256 不符拒绝，而你会以为已经装好了
    # 不要用 "|" 当分隔符再靠 ${var#*|} 切分：
    # mksh（Android 的 sh）继承 ksh 的"模式分支"语义，把 | 当 alternation，
    # ${pair#*|} 会原样返回整个字符串 —— 真机上就是这样把路径拼成
    # "…/node-24.21.0.tar.gz|node.json" 的。改成按文件名判定，任何 shell 都无歧义。
    for _t in "$_nt" "$_dt"; do
        case $(basename "$_t") in
            node-*) _j=node.json ;;
            *)      _j=dsh.json ;;
        esac
        if layer_ok "$_t" "$DIR/$_j"; then
            ok "$(basename "$_t") sha256 匹配 $(sha_of "$_t" | cut -c1-12)…"
        else
            no "$(basename "$_t") sha256 与 $_j 不符"
            say "    声明：$(sed -n 's/.*"sha256"[[:space:]]*:[[:space:]]*"\([0-9a-f]\{64\}\)".*/\1/p' "$DIR/$_j")"
            say "    实际：$(sha_of "$_t")"
            die "部署包已损坏，请重新下载" 30
        fi
    done
    say "  投递进 inbox（约 215 MB，视存储速度一两分钟）"
    cp -f "$_nt" "$_dt" "$DIR/node.json" "$DIR/dsh.json" "$INBOX"/ || die "拷贝失败" 30
    ok "投递完成"
fi
ls -l "$INBOX" | sed 's/^/  /'

# ---------------------------------------------------------------- 5. 启动

step "5. bootstrap"
# 注意 rc 语义：service.sh 的 do_bootstrap 在已经 ready 时返回 10，不是 0。
# 若按"[ rc = 0 ] 否则失败"判，第二次跑本脚本会误报 "bootstrap 失败 rc=10"。
"$DSH_ROOT/dsh-ctl" bootstrap --offline
_rc=$?
case $_rc in
    0)  ok "bootstrap 完成" ;;
    10) ok "bootstrap 已就绪，跳过" ;;
    *)
        no "bootstrap 失败 rc=$_rc"
        tail -n 20 "$DSH_ROOT/log/service.log" 2>/dev/null | sed 's/^/    /'
        exit 30
        ;;
esac

step "6. start"
say "  运行时：DSH_RUNTIME=$DSH_RUNTIME"
# 上一轮可能留着进程（尤其 fake 占位那种）：do_start 见 pid 还活着会 return 10，
# 那并非失败，但会让下面的 rc 判断误判。先停干净再起（stop 自己也可能返回 10，忽略）。
"$DSH_ROOT/dsh-ctl" stop >/dev/null 2>&1 || true
"$DSH_ROOT/dsh-ctl" start
_rc=$?
case $_rc in
    0)  ok "start 完成" ;;
    10) ok "已在运行，未重启" ;;
    *)
        no "start 失败 rc=$_rc，诊断如下："
        "$DSH_ROOT/dsh-ctl" diag
        say ""
        say "壳日志 $DSH_ROOT/log/service.log（最后 20 行）："
        tail -n 20 "$DSH_ROOT/log/service.log" 2>/dev/null | sed 's/^/    /'
        say ""
        say "容器内日志 $DSH_ROOT/log/dsh.log（最后 30 行）："
        tail -n 30 "$DSH_ROOT/log/dsh.log" 2>/dev/null | sed 's/^/    /'
        exit 40
        ;;
esac

# start 返回 0 却没落 run/dsh.json：要么走了 fake 运行时，要么容器起来了但状态没写。
# fake 时 diag 会误报 SIG-NOT-ROOTFS（它看不到 /dev 和 current 挂载），容易带偏，
# 所以分两种情况说清楚。注意这里不能加 [ "$DSH_RUNTIME" != "real" ] 做前置条件：
# 文件头已强制 real，那样写等于把守卫关掉。
if [ ! -f "$DSH_ROOT/run/dsh.json" ]; then
    no "start 之后没有 run/dsh.json"
    if [ "$DSH_RUNTIME" = "real" ]; then
        say "  已是 real 运行时，说明容器启动了但没写状态文件，看诊断："
        "$DSH_ROOT/dsh-ctl" diag
    else
        say "  当前是 $DSH_RUNTIME 运行时（占位进程，本来就不写 dsh.json）"
        say "  重跑并强制真运行时："
        say "    DSH_RUNTIME=real sh $DIR/install.sh"
    fi
    exit 40
fi

# ---------------------------------------------------------------- 6. 访问

step "7. 访问地址"
_run=$DSH_ROOT/run/dsh.json
if [ -f "$_run" ]; then
    _port=$(sed -n 's/.*"port"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$_run")
    _tok=$(sed -n 's/.*"token"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$_run")
    say ""
    say "  在手机本机浏览器打开："
    say "    http://127.0.0.1:$_port/?token=$_tok"
    say ""
    say "  想在电脑上打开，先做端口转发："
    say "    adb forward tcp:$_port tcp:$_port"
    say "  然后用同一条地址"
else
    no "没生成 $_run"
    "$DSH_ROOT/dsh-ctl" diag
    exit 40
fi

step "完成"
"$DSH_ROOT/dsh-ctl" status
exit 0

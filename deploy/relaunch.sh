#!/system/bin/sh
# relaunch.sh —— 用固定端口重启 dsh web，抓住它自己打印的 URL 并交给浏览器
# 仓库位置：deploy/relaunch.sh（随包发布时的名字是 dsh-relaunch.sh）
#
# 为什么需要它：
#   dsh 的登录 token 是**进程内存里的 32 字节随机数**（dsh-client-connection 的
#   processLaunchToken → randomBytes(32) → base64url），不写盘、不在环境变量里，
#   进程重启就换。唯一来源是 dsh web 启动时往 stdout 打的那行 URL。
#   而 service.sh 用的是 `--port 0`，端口每次随机 —— 所以重启后 token 和端口一起变。
#
# 固定端口为什么是关键：
#   cookie 名 = dsh-auth-<sha256(authority)>，authority = 127.0.0.1:端口；
#   签名密钥持久化在 DSH_HOME（/data/local/dsh/data/.dsh），跨重启不变；
#   有效期默认 30 天（cookieMaxAgeDays）。
#   ⇒ 端口固定 + 换过一次 cookie，之后**即使重启也不用再要 token**，
#     直接开 http://127.0.0.1:PORT/ 就进。
#
# 用法（必须 root）：
#     su -c 'sh /path/to/relaunch.sh'          # 默认 41055
#     su -c 'sh /path/to/relaunch.sh 41234'    # 指定端口
#
# 关键：本脚本**不调用 dsh-ctl stop**。stop 会走 rt_mounts_down 卸掉 bind 挂载，
# 之后 chroot 里看不到 /opt/dsh，反而起不来。这里直接 kill 进程 ——
# bind mount 是全局的，进程死掉不影响挂载。

P=${DSH_ROOT:-/data/local/dsh}
PORT=${1:-41055}
OUT="$P/run/.manual.out"
ERR="$P/log/manual.log"
PIDF="$P/run/dsh.pid"
JSON="$P/run/dsh.json"
CK=/data/local/tmp/.dshck

say() { echo "$*"; }
hr() { echo "============================================================"; }

if [ "$(id -u 2>/dev/null)" != "0" ]; then
    say "需要 root：su -c 'sh $0'"
    exit 1
fi

# ---------- 1. 定位 rootfs ----------
ROOTFS=""
if [ -n "$DSH_CONTAINER_ROOTFS" ]; then
    ROOTFS=$DSH_CONTAINER_ROOTFS
elif [ -f "$P/manifest.json" ]; then
    ROOTFS=$(sed -n 's/.*"container_rootfs"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$P/manifest.json" | head -1)
fi
[ -n "$ROOTFS" ] || ROOTFS=/data/local/chroot-distro/ubuntu

hr
say "1. 环境与容器挂载"
hr
say "  DSH_ROOT : $P"
say "  rootfs   : $ROOTFS"
say "  目标端口 : $PORT"

dsh_in_container() { [ -x "$ROOTFS/opt/dsh/current/bin/dsh" ]; }

if ! dsh_in_container; then
    say ""
    say "  容器内看不到 /opt/dsh/current/bin/dsh —— bind 挂载没建。"
    say "  先跑一次 dsh-ctl start 让它把挂载建起来（顺带起个临时实例，稍后杀掉）…"
    if [ -x "$P/dsh-ctl" ]; then
        DSH_RUNTIME=real "$P/dsh-ctl" start >/dev/null 2>&1
        sleep 3
    fi
fi

if ! dsh_in_container; then
    say ""
    say "  ✗ 还是没有。容器挂载起不来，手动这条路走不通。"
    say "    需要刷 DSH-Chroot-1.0.6.2.zip 后重启，让 service.sh 重建挂载。"
    say "    或先看 $P/log/service.log 里挂载失败的记录。"
    exit 2
fi
say "  ✓ 容器内 dsh 可见（挂载正常）"

# ---------- 2. 杀掉旧实例（不调 stop，避免卸挂载） ----------
hr
say "2. 停止旧实例"
hr
n=0
for pid in $(ps -A -o PID,ARGS 2>/dev/null | grep 'dsh web' | grep -v grep | awk '{print $1}'); do
    kill -TERM "$pid" 2>/dev/null && n=$((n + 1))
done
say "  TERM 了 $n 个 dsh web 进程"
sleep 2
for pid in $(ps -A -o PID,ARGS 2>/dev/null | grep 'dsh web' | grep -v grep | awk '{print $1}'); do
    kill -KILL "$pid" 2>/dev/null
done
rm -f "$PIDF" "$OUT" 2>/dev/null
sleep 1
say "  ✓ 清理完成（挂载保持不动）"

# ---------- 3. 找一个空闲的固定端口 ----------
port_busy() {
    _h=$(printf '%04X' "$1" 2>/dev/null)
    [ -n "$_h" ] || return 1
    grep -qi ":$_h " /proc/net/tcp 2>/dev/null && return 0
    grep -qi ":$_h " /proc/net/tcp6 2>/dev/null && return 0
    return 1
}
_try=0
while [ "$_try" -lt 12 ]; do
    port_busy "$PORT" || break
    say "  端口 $PORT 仍被占用，试 $((PORT + 1))"
    PORT=$((PORT + 1))
    _try=$((_try + 1))
done
say "  使用端口 : $PORT"

# ---------- 4. 启动（stdout 落普通文件，不用 fifo） ----------
hr
say "3. 启动 dsh web"
hr
mkdir -p "$P/run" "$P/log" 2>/dev/null
( umask 077; : >"$OUT" ) 2>/dev/null

setsid sh -c 'printf "%s\n" "$$" >"$1"; shift; exec "$@"' sh "$PIDF" \
    chroot "$ROOTFS" /usr/bin/env -i \
    PATH=/opt/dsh/node/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    HOME=/root DSH_HOME=/root/.dsh TMPDIR=/tmp SHELL=/bin/bash LANG=C.UTF-8 TERM=xterm-256color \
    /opt/dsh/current/bin/dsh web --port "$PORT" --no-open --host 127.0.0.1 \
    </dev/null >"$OUT" 2>"$ERR" &

say "  已拉起，等它报端口…"

_i=0
LINE=""
while [ "$_i" -lt 90 ]; do
    LINE=$(grep -m1 'http://127.0.0.1:' "$OUT" 2>/dev/null)
    [ -n "$LINE" ] && break
    if [ -s "$PIDF" ]; then
        _p=$(cat "$PIDF" 2>/dev/null)
        if [ -n "$_p" ] && ! kill -0 "$_p" 2>/dev/null; then
            say "  ✗ 进程 $_p 已退出"
            break
        fi
    fi
    sleep 1
    _i=$((_i + 1))
done

if [ -z "$LINE" ]; then
    say ""
    say "  ✗ ${_i}s 内没有报出端口。"
    say "  ---- $OUT ----"
    head -20 "$OUT" 2>/dev/null
    say "  ---- $ERR（尾部 20 行）----"
    tail -20 "$ERR" 2>/dev/null
    say ""
    say "  那行 URL 的打印时机是「插件加载完之后」（dsh-web-app 的 announceReady 挂在"
    say "  loader.await() 上）。最常见原因是某个插件激活时卡住（如 api.deepseek.com"
    say "  no-response），而不是端口或权限问题。"
    exit 3
fi

PS_PORT=$(printf '%s' "$LINE" | sed -n 's#.*127\.0\.0\.1:\([0-9][0-9]*\).*#\1#p' | head -1)
TOKEN=$(printf '%s' "$LINE" | sed -n 's#.*[?&]token=\([A-Za-z0-9._~-]*\).*#\1#p' | head -1)
[ -n "$PS_PORT" ] || PS_PORT=$PORT
URL="http://127.0.0.1:$PS_PORT/?token=$TOKEN"

rm -f "$OUT" 2>/dev/null   # token 不留在盘上

# ---------- 5. 自检 ----------
hr
say "4. 自检"
hr
rm -f "$CK" 2>/dev/null
CODE=$(curl -sL --max-time 20 -c "$CK" -b "$CK" -o /data/local/tmp/.dshpg \
    -w '%{http_code}' "$URL" 2>/dev/null)
[ -z "$CODE" ] && CODE="000"
say "  curl(L) = $CODE   （200 = token 被接受且前端页已返回）"
say "  token 长度 = $(printf '%s' "$TOKEN" | wc -c)"
say "  pid = $(cat "$PIDF" 2>/dev/null)"

if [ -n "$TOKEN" ]; then
    ( umask 077
      printf '{"schema":1,"port":%s,"url":"http://127.0.0.1:%s/","token":"%s","pid":%s,"layer":"manual","runtime":"real","started_at":"%s"}\n' \
          "$PS_PORT" "$PS_PORT" "$TOKEN" "$(cat "$PIDF" 2>/dev/null)" \
          "$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo -)" >"$JSON.tmp" )
    chmod 600 "$JSON.tmp" 2>/dev/null
    mv "$JSON.tmp" "$JSON" 2>/dev/null
fi

# ---------- 6. 交给浏览器 ----------
hr
say "5. 打开"
hr
say "  这次用这个（换 cookie）："
say "    $URL"
say ""
say "  换过之后，30 天内 —— 包括重启之后 —— 直接开："
say "    http://127.0.0.1:$PS_PORT/"
say ""
am start -a android.intent.action.VIEW -d "$URL" >/dev/null 2>&1 \
    && say "  已交给系统打开默认浏览器。" \
    || say "  am start 没成功，请手动把上面带 token 的地址贴进浏览器。"
hr

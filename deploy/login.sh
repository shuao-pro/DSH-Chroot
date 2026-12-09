#!/system/bin/sh
# login.sh —— cookie 过期（30 天）或换了浏览器之后，一键重新登录
# 仓库位置：deploy/login.sh（随包发布时的名字是 dsh-login.sh）
#
# 背景：
#   端口固定之后（DSH-Chroot >= 1.0.7.2，读 /data/local/dsh/web-port），地址
#   http://127.0.0.1:<port>/ 就不变了。但浏览器那张 cookie 的
#   Max-Age 默认只有 30 天（client-connection 的 cookieMaxAgeDays=30），
#   到期后浏览器不再带它，服务端就回 401 页面「authentication required」。
#
#   这不是故障：签名密钥是持久 credential record，没变；只是"入场券"过期了，
#   拿一次新的就行 —— 端口不变、地址不变、书签不用改。
#
# 用法（必须 root）：
#     su -c 'sh /path/to/login.sh'
#
# 它做三件事：找到当前 token → 用 curl 自检 → 交给系统浏览器打开。
# 如果 dsh 已经死了，它会先按 real 运行时把实例拉起来，再走上面三步。
#
# 注意：token 只在 dsh 进程内存里，进程一重启就换。所以这里读的是
# run/dsh.json 里那份，并且**先确认 json 里的 pid 还活着**，否则那份是死值。

P=${DSH_ROOT:-/data/local/dsh}
J="$P/run/dsh.json"
PF="$P/web-port"
CK=/data/local/tmp/.dshlogin.ck
PG=/data/local/tmp/.dshlogin.pg

say() { echo "$*"; }

if [ "$(id -u 2>/dev/null)" != "0" ]; then
    say "需要 root：su -c 'sh $0'"
    exit 1
fi

read_port() {
    _p=$(sed -n 's/.*"port"[^0-9]*\([0-9][0-9]*\).*/\1/p' "$J" 2>/dev/null | head -1)
    [ -n "$_p" ] || _p=$(head -n1 "$PF" 2>/dev/null | tr -cd '0-9')
    printf '%s' "$_p"
}
read_tok() { sed -n 's/.*"token"[^"]*"\([^"]*\)".*/\1/p' "$J" 2>/dev/null | head -1; }
read_pid() { sed -n 's/.*"pid"[^0-9]*\([0-9][0-9]*\).*/\1/p' "$J" 2>/dev/null | head -1; }

alive() { _x=$1; [ -n "$_x" ] && kill -0 "$_x" 2>/dev/null; }

PID=$(read_pid)
PORT=$(read_port)
TOK=$(read_tok)

if ! alive "$PID"; then
    say "实例不在（run/dsh.json 里的 pid=${PID:-无} 已不存在），先拉起来…"
    if [ -x "$P/dsh-ctl" ]; then
        DSH_RUNTIME=real "$P/dsh-ctl" start >/dev/null 2>&1
    else
        say "  ✗ 找不到 $P/dsh-ctl"
        exit 2
    fi
    # 等 json 更新到新进程（启动行要等插件加载完才打印，留 60s）
    _i=0
    while [ "$_i" -lt 60 ]; do
        PID=$(read_pid)
        alive "$PID" && break
        sleep 1
        _i=$((_i + 1))
    done
    PORT=$(read_port)
    TOK=$(read_tok)
fi

if ! alive "$PID"; then
    say "  ✗ 60s 内没起来。看日志："
    tail -20 "$P/log/dsh.log" 2>/dev/null
    exit 3
fi

if [ -z "$TOK" ]; then
    say "  ✗ 进程在（pid=$PID）但 run/dsh.json 里没有 token。"
    say "    说明启动行没被读到。看 $P/log/service.log 或 dsh.log。"
    exit 4
fi

case $PORT in
    ''|*[!0-9]*) say "  ✗ 没解析出端口（web-port 和 dsh.json 都没有）"; exit 5 ;;
esac

URL="http://127.0.0.1:$PORT/?token=$TOK"

rm -f "$CK" 2>/dev/null
CODE=$(curl -sL --max-time 20 -c "$CK" -b "$CK" -o "$PG" \
    -w '%{http_code}' "$URL" 2>/dev/null)
[ -z "$CODE" ] && CODE=000

say "端口 : $PORT"
say "pid  : $PID（存活）"
say "自检 : http=$CODE"
if [ "$CODE" != "200" ]; then
    say ""
    say "  ⚠ 不是 200，浏览器可能也进不去。"
    say "    401 = token 与进程不匹配（json 是上一次的残留）→ 重启一次实例再跑本脚本"
    say "    000 = 端口没人监听 → ps -A -o PID,ETIME,ARGS | grep 'dsh web'"
    exit 6
fi

rm -f "$PG" 2>/dev/null
say ""
say "用下面这个地址换一次 cookie（换完 30 天有效，地址不变）："
say "  $URL"
say ""
am start -a android.intent.action.VIEW -d "$URL" >/dev/null 2>&1 \
    && say "已交给浏览器打开。看到界面就成了，之后直接开 http://127.0.0.1:$PORT/" \
    || say "am start 没成功，请手动把上面那行贴进浏览器。"

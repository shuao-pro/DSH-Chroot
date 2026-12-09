#!/system/bin/sh
# check.sh —— DSH web 控制台一次性体检（只读，不改任何东西）
# 仓库位置：deploy/check.sh（随包发布时的名字是 dsh-check.sh）
#
# 用法（必须 root）：
#     su -c 'sh /path/to/check.sh'
#
# 输出四段：运行态 / 进程 / 监听 / HTTP，最后打印可以直接贴进浏览器的 URL。
# 体检完如果发现已死，再执行：
#     su -c 'sh /path/to/check.sh -r'
# 会先 stop 再用 real 重启一次，然后重新体检。

P=/data/local/dsh
J=$P/run/dsh.json
CTL=$P/dsh-ctl
CK=/data/local/tmp/.dshck
PG=/data/local/tmp/.dshpg

say() { echo "$*"; }
hr()  { echo "------------------------------------------------------------"; }

DORESTART=0
[ "$1" = "-r" ] && DORESTART=1

if [ "$(id -u 2>/dev/null)" != "0" ]; then
    say "需要 root。改用： su -c 'sh $0'"
    exit 1
fi

if [ "$DORESTART" = "1" ]; then
    hr
    say "重启 dsh（stop -> DSH_RUNTIME=real start）"
    hr
    [ -x "$CTL" ] || { say "找不到 $CTL —— 这台机器上 DSH 没装好？"; exit 1; }
    "$CTL" stop >/dev/null 2>&1
    sleep 1
    DSH_RUNTIME=real "$CTL" start
    say "（start 返回 $?，10 表示已在运行，不是失败）"
    sleep 2
fi

hr
say "1. 运行态  $J"
hr
if [ -f "$J" ]; then
    cat "$J"
else
    say "  文件不存在 —— dsh 从来没有以 real 运行时成功启动过"
fi
say ""

hr
say "2. 进程"
hr
_hit=$(ps -A -o PID,ETIME,ARGS 2>/dev/null | grep -iE 'dsh|node' | grep -v grep)
if [ -n "$_hit" ]; then
    echo "$_hit"
else
    say "  无 dsh / node 进程 —— 已经死了"
fi
JPID=$(sed -n 's/.*"pid"[^0-9]*\([0-9][0-9]*\).*/\1/p' "$J" 2>/dev/null | head -1)
if [ -n "$JPID" ]; then
    if kill -0 "$JPID" 2>/dev/null; then
        say "  ✓ json 里的 pid=$JPID 仍存活 —— token 属于当前进程，可以用"
    else
        say "  ⚠ json 里的 pid=$JPID 已不存在 —— token 是上一次进程留下的，用它必 401"
    fi
fi
say ""

PORT=$(sed -n 's/.*"port"[^0-9]*\([0-9][0-9]*\).*/\1/p' "$J" 2>/dev/null | head -1)
TOK=$(sed -n 's/.*"token"[^"]*"\([^"]*\)".*/\1/p' "$J" 2>/dev/null | head -1)
URL=$(sed -n 's/.*"url"[^"]*"\([^"]*\)".*/\1/p' "$J" 2>/dev/null | head -1)
STAMP=$(sed -n 's/.*"started_at"[^"]*"\([^"]*\)".*/\1/p' "$J" 2>/dev/null | head -1)

hr
say "3. 解析 + 监听"
hr
say "  started_at : ${STAMP:-（无）}"
say "  port       : ${PORT:-（无）}"
say "  token 长度 : $(echo -n "$TOK" | wc -c)"
if [ -n "$PORT" ]; then
    hex=$(printf '%04X' "$PORT" 2>/dev/null)
    say "  端口十六进制 : $hex"
    for f in /proc/net/tcp /proc/net/tcp6; do
        [ -r "$f" ] || continue
        n=$(grep -ci ":$hex " "$f" 2>/dev/null)
        say "  $f 中匹配 : ${n:-0} 行"
    done
fi
say ""

hr
say "4. HTTP（跟随 303 换取 cookie）"
hr
if [ -z "$PORT" ]; then
    say "  没有端口可试 —— 跳过"
    CODE=""
else
    rm -f "$CK" "$PG" 2>/dev/null
    CODE=$(curl -sL --max-time 15 -c "$CK" -b "$CK" -o "$PG" \
        -w '%{http_code}' "http://127.0.0.1:$PORT/?token=$TOK" 2>/dev/null)
    [ -z "$CODE" ] && CODE="000"
    say "  http=$CODE  bytes=$(wc -c < "$PG" 2>/dev/null || echo 0)"
    TITLE=$(grep -o '<title>[^<]*</title>' "$PG" 2>/dev/null | head -1)
    say "  $TITLE"
fi
say ""

hr
say "结论"
hr
if [ "$CODE" = "200" ]; then
    say "  活着，token 被服务端接受。用下面这个**带 token** 的地址打开："
    say ""
    say "    http://127.0.0.1:$PORT/?token=$TOK"
    say ""
    say "  必须带 token：run/dsh.json 的 url 字段本身不含 token（service.sh 只写"
    say "  http://127.0.0.1:PORT/），照那个打开一定是 401。"
    say "  进过一次之后 cookie 管 30 天，以后直接开 http://127.0.0.1:$PORT/"
    say ""
    say "  浏览器仍打不开 -> 无痕窗口再试；仍 401 -> 你打开的是别的端口的旧实例。"
elif [ "$CODE" = "401" ]; then
    say "  HTTP 在应答但拒绝 token（401）。token 是进程内存里的随机数，"
    say "  进程只要重启过它就必须作废（不落盘、读不到）。重启一次拿新的："
    say "    su -c 'sh $0 -r'"
else
    say "  端口 $PORT 上没有可用服务（http=$CODE）。dsh 进程死了或端口不对。"
    say "  先看日志尾部有没有 SIGPIPE / no-response："
    say "    tail -30 $P/log/dsh.log"
    say ""
    say "  如果日志里只有一两行就没了，说明跑的还是 fifo 那版 service.sh ——"
    say "  必须刷 DSH-Chroot-1.0.6.2.zip 再重启，手动 start 一百次也治不好。"
fi
hr

say ""
say "5. dsh.log 尾部 10 行"
hr
tail -10 "$P/log/dsh.log" 2>/dev/null || say "  （读不到日志）"
hr

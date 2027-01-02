#!/system/bin/sh
# 后台探活:每5分钟由守护调用,只探节点在线的启用映射,只敲接口应答不真调MCP
DATA=/data/adb/universal_forward
STATE=$DATA/state
mkdir -p "$STATE"
# 单实例:已有探活在跑直接退出,慢轮次不叠罗汉互相覆盖结果
PLOCK="$STATE/.probe_bg.lock"
if ! mkdir "$PLOCK" 2>/dev/null; then
  _pp=$(cat "$PLOCK/pid" 2>/dev/null)
  if [ -z "$_pp" ]; then sleep 1; _pp=$(cat "$PLOCK/pid" 2>/dev/null); fi
  case "$_pp" in ''|*[!0-9]*) _pp="" ;; esac
  _pmt=$(stat -c %Y "$PLOCK" 2>/dev/null || echo 0); _pnow=$(date +%s)
  # 持锁 pid 是探活进程真 pid（独立脚本 $$ 即真 pid）且身份符：活锁不按
  # 锁龄抢（旧版锁龄>30分钟抢锁，慢轮次会被并发探活覆盖结果）；守护侧
  # timeout 240 兜底，持锁进程真死后身份校验不过、下面回收
  if [ -n "$_pp" ] && timeout 1 grep -qa 'probe-bg' "/proc/$_pp/cmdline" 2>/dev/null; then
    exit 0
  fi
  # 空pid且锁龄<=10秒:对方刚抢到还没写pid,不抢锁直接退出
  if [ -z "$_pp" ] && [ "$_pmt" -gt 0 ] && [ $((_pnow - _pmt)) -le 10 ]; then exit 0; fi
  # stale:持锁进程已死/身份不符；mv 原子摘走，防 rm 掉别人刚建的新锁
  if mv "$PLOCK" "$PLOCK.stale.$$" 2>/dev/null; then rm -rf "$PLOCK.stale.$$" 2>/dev/null; fi
  mkdir "$PLOCK" 2>/dev/null || exit 0
fi
echo $$ > "$PLOCK/pid" 2>/dev/null
PLOCK_INO=$(stat -c %i "$PLOCK" 2>/dev/null)
trap '[ "$(stat -c %i "$PLOCK" 2>/dev/null)" = "$PLOCK_INO" ] && rm -rf "$PLOCK" 2>/dev/null' EXIT
# TERM/INT 非零退出(timeout 杀不误判成功);mksh 前台等待中收信号时 EXIT trap 会改退出码,故先清 EXIT trap
trap '[ "$(stat -c %i "$PLOCK" 2>/dev/null)" = "$PLOCK_INO" ] && rm -rf "$PLOCK" 2>/dev/null; trap - EXIT INT TERM; exit 130' INT
trap '[ "$(stat -c %i "$PLOCK" 2>/dev/null)" = "$PLOCK_INO" ] && rm -rf "$PLOCK" 2>/dev/null; trap - EXIT INT TERM; exit 143' TERM
case "$0" in */*) MODDIR=${0%/*};; *) MODDIR=/data/adb/modules/universal_forward;; esac
. "$MODDIR/ts-find.sh"
STATUS=$(uf_ts_status)
SELF_IP=$(printf '%s\n' "$STATUS" | awk '$NF=="-"{print $1; exit}')
case "$SELF_IP" in 100.*) ;; *) SELF_IP=$(uf_ts_ip) ;; esac
case "$SELF_IP" in ''|*[!0-9.]*) SELF_IP="" ;; esac
NOW=$(date +%s%3N)
OUT="{"
FIRST=1
# listen_check <addr> <port> <tcp|udp>：查 /proc/net 本地监听表（net-mux/nc/rev-proxy 都算），
# addr 为 0.0.0.0 时任意地址命中；UDP 无 LISTEN 状态，按本地端口+地址命中
listen_check() {
  _lc_hex=$(printf '%04X' "$2")
  if [ "$3" = "udp" ]; then _lc_files="/proc/net/udp /proc/net/udp6"; else _lc_files="/proc/net/tcp /proc/net/tcp6"; fi
  # IPv4 地址转 /proc/net 小端十六进制
  _lc_addr=""
  case "$1" in
    *.*.*.*)
      _lc_o1=$(printf '%s' "$1" | cut -d. -f1); _lc_o2=$(printf '%s' "$1" | cut -d. -f2)
      _lc_o3=$(printf '%s' "$1" | cut -d. -f3); _lc_o4=$(printf '%s' "$1" | cut -d. -f4)
      _lc_addr=$(printf '%02X%02X%02X%02X' "$_lc_o4" "$_lc_o3" "$_lc_o2" "$_lc_o1")
      ;;
  esac
  awk -v h=":$_lc_hex" -v a="$_lc_addr" -v proto="$3" '
    $2 ~ h"$" {
      if (proto == "tcp" && $4 != "0A") next
      split($2, parts, ":")
      if (a == "" || a == "00000000" || parts[1] == a || parts[1] == "00000000") f=1
    }
    END { exit !f }' $_lc_files 2>/dev/null
}
while read -r name lport node tport enabled fallback bind proxy scheme hostrw upstream icon proto; do
  bind=$(printf '%s' "$bind" | tr -d '\r'); enabled=$(printf '%s' "$enabled" | tr -d '\r')
  proto=$(printf '%s' "$proto" | tr -d '\r')
  case "$proto" in udp|both) ;; *) proto=tcp ;; esac
  case "$name" in ''|'#'*) continue;; esac
  case "$name" in *[!A-Za-z0-9_-]*) continue;; esac
  [ "$enabled" = "1" ] || continue
  case "$lport" in ''|*[!0-9]*) continue;; esac
  case "$tport" in ''|*[!0-9]*) continue;; esac
  while case "$lport" in 0?*) true;; *) false;; esac; do lport=${lport#0}; done
  while case "$tport" in 0?*) true;; *) false;; esac; do tport=${tport#0}; done
  # 本地监听地址按 bind 口径：local/both 探回环，tailnet 探本机尾网 IP，显式 IP 探该 IP
  case "$bind" in
    tailnet) LOCAL_ADDR=$SELF_IP ;;
    both|local|''|0.0.0.0) LOCAL_ADDR=127.0.0.1 ;;
    *[!0-9.]*) LOCAL_ADDR=127.0.0.1 ;;
    *) LOCAL_ADDR=$bind ;;
  esac
  LINE=$(printf '%s\n' "$STATUS" | awk -v n="$node" '$2==n{print;exit}')
  IP=$(printf '%s' "$LINE" | awk '{print $1}')
  [ -n "$IP" ] || IP="$fallback"
  LASTOK=$(cat "$STATE/probe_lastok_$name.txt" 2>/dev/null)
  case "$LASTOK" in ''|*[!0-9]*) LASTOK=0;; esac
  if printf '%s' "$LINE" | grep -q offline; then
    ENTRY="\"$name\":{\"ok\":false,\"off\":true,\"at\":$NOW,\"lastOk\":$LASTOK,\"label\":\"未运行\",\"reason\":\"节点未上线（$node 不在尾网在线列表）\"}"
  elif [ -z "$LOCAL_ADDR" ]; then
    ENTRY="\"$name\":{\"ok\":false,\"at\":$NOW,\"lastOk\":$LASTOK,\"label\":\"异常\",\"reason\":\"本地监听地址未就绪（尾网 IP 未取到）\"}"
  elif [ "$proxy" = "1" ] && [ "$proto" != "udp" ]; then
    # 反代探本地监听地址（tailnet 单听不再误探 127），HTTP 应答同时验上游
    RESP=$(printf 'GET / HTTP/1.0\r\nHost: %s\r\n\r\n' "$LOCAL_ADDR" | timeout 6 /data/adb/ksu/bin/busybox nc -w 5 "$LOCAL_ADDR" "$lport" 2>/dev/null | head -n 1)
    CODE=$(printf '%s' "$RESP" | awk '{print $2}')
    _udp_ok=1
    if [ "$proto" = "both" ] && ! listen_check "$LOCAL_ADDR" "$lport" udp; then _udp_ok=0; fi
    # both 的尾网腿也要在听（只探回环会漏尾网腿 bind 失败）
    if [ "$bind" = "both" ] && [ -n "$SELF_IP" ] && ! listen_check "$SELF_IP" "$lport" tcp; then CODE=""; fi
    if [ -n "$CODE" ] && [ "$CODE" != "502" ] && [ "$_udp_ok" = "1" ]; then
      echo "$NOW" > "$STATE/probe_lastok_$name.txt"
      ENTRY="\"$name\":{\"ok\":true,\"off\":false,\"at\":$NOW,\"lastOk\":$NOW,\"label\":\"待机\",\"reason\":\"探活成功，暂无连接在跑\"}"
    elif [ "$_udp_ok" != "1" ]; then
      ENTRY="\"$name\":{\"ok\":false,\"at\":$NOW,\"lastOk\":$LASTOK,\"label\":\"异常\",\"reason\":\"本地 UDP 监听不在（$LOCAL_ADDR:$lport）\"}"
    else
      ENTRY="\"$name\":{\"ok\":false,\"at\":$NOW,\"lastOk\":$LASTOK,\"label\":\"异常\",\"reason\":\"接口不应答（反代上游无响应）\"}"
    fi
  else
    # 原始映射先验本地监听（含 net-mux 合并监听，mux 死/未绑不再被上游通掩盖），
    # TCP 再验上游应答；纯 UDP 只验本地监听（上游 UDP 服务不一定听 TCP）
    _local_ok=1; _local_what=""
    if [ "$proto" != "udp" ] && ! listen_check "$LOCAL_ADDR" "$lport" tcp; then _local_ok=0; _local_what=TCP; fi
    if [ "$proto" != "tcp" ] && ! listen_check "$LOCAL_ADDR" "$lport" udp; then _local_ok=0; _local_what=UDP; fi
    if [ "$bind" = "both" ] && [ -n "$SELF_IP" ]; then
      if [ "$proto" != "udp" ] && ! listen_check "$SELF_IP" "$lport" tcp; then _local_ok=0; _local_what=TCP; fi
      if [ "$proto" != "tcp" ] && ! listen_check "$SELF_IP" "$lport" udp; then _local_ok=0; _local_what=UDP; fi
    fi
    if [ "$_local_ok" != "1" ]; then
      ENTRY="\"$name\":{\"ok\":false,\"at\":$NOW,\"lastOk\":$LASTOK,\"label\":\"异常\",\"reason\":\"本地 $_local_what 监听不在（$LOCAL_ADDR:$lport，net-mux/监听进程未运行）\"}"
    elif [ "$proto" = "udp" ]; then
      echo "$NOW" > "$STATE/probe_lastok_$name.txt"
      ENTRY="\"$name\":{\"ok\":true,\"off\":false,\"at\":$NOW,\"lastOk\":$NOW,\"label\":\"待机\",\"reason\":\"本地 UDP 监听在，暂无连接在跑\"}"
    elif [ -n "$IP" ] && timeout 2 /data/adb/ksu/bin/busybox nc -z -w 1 "$IP" "$tport" 2>/dev/null; then
      echo "$NOW" > "$STATE/probe_lastok_$name.txt"
      ENTRY="\"$name\":{\"ok\":true,\"off\":false,\"at\":$NOW,\"lastOk\":$NOW,\"label\":\"待机\",\"reason\":\"探活成功，暂无连接在跑\"}"
    else
      ENTRY="\"$name\":{\"ok\":false,\"at\":$NOW,\"lastOk\":$LASTOK,\"label\":\"异常\",\"reason\":\"接口不应答（$node:$tport 连不上）\"}"
    fi
  fi
  [ $FIRST -eq 1 ] && FIRST=0 || OUT="$OUT,"
  OUT="$OUT$ENTRY"
done < "$DATA/mappings.conf"
OUT="$OUT}"
printf '%s' "$OUT" > "$STATE/.probe_bg.json.tmp.$$" && mv "$STATE/.probe_bg.json.tmp.$$" "$STATE/probe_bg.json"
date '+%F %T' > "$STATE/probe_last.txt"

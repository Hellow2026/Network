#!/system/bin/sh
# forward.sh <target_node> <target_port> [fallback_ip] [mapping_name] [local_port]
# 每条连接写转发日志：来源设备/接入者、映射、目标节点端口、结果、时长；旧 punt/Terminated 不再是唯一内容
case "$0" in */*) MODDIR=${0%/*};; *) MODDIR=/data/adb/modules/universal_forward;; esac
NODE=$1; PORT=$2; FALLBACK=$3; MAPNAME=${4:-未命名映射}; LPORT=$5
DATA=/data/adb/universal_forward
FWDLOG=$DATA/forward.log
case "$PORT" in ''|*[!0-9]*) exit 1;; esac
case "$NODE" in ''|*[!A-Za-z0-9._-]*) exit 1;; esac
case "$FALLBACK" in ''|*[!0-9.]*) FALLBACK="";; esac
case "$MAPNAME" in ''|*[!A-Za-z0-9_-]*) MAPNAME=未命名映射;; esac
case "$LPORT" in ''|*[!0-9]*) LPORT="?";; esac
START=$(date +%s)
# 来源：从 /proc/net/tcp 找本地监听端口的已建立连接对端（Serve 本地转入时为 127.0.0.1）
PEER=""; MULTI=0
if [ "$LPORT" != "?" ]; then
  HEX=$(printf '%04X' "$LPORT")
  RHS=$(awk -v p=":$HEX" '$2 ~ p"$" && $4=="01" {split($3,a,":"); print a[1]}' /proc/net/tcp 2>/dev/null)
  # 并发多条连接时无法判定本连接对端,不张冠李戴
  case "$RHS" in
    '') RH="" ;;
    *"
"*) RH=""; MULTI=1 ;;
    *) RH=$RHS ;;
  esac
  case "$RH" in
    ????????) PEER="$(printf '%d' "0x$(printf '%s' "$RH" | cut -c7-8)").$(printf '%d' "0x$(printf '%s' "$RH" | cut -c5-6)").$(printf '%d' "0x$(printf '%s' "$RH" | cut -c3-4)").$(printf '%d' "0x$(printf '%s' "$RH" | cut -c1-2)")" ;;
  esac
fi
case "$PEER" in ''|*[!0-9.]*) PEER="";; esac
# 来源设备名：尾网 IP 反查节点名；本机转入标注 Serve/本机
SRC="未知来源"; [ "$MULTI" = "1" ] && SRC="多连接无法判定"
if [ -n "$PEER" ]; then
  case "$PEER" in
    127.*) SRC="本机/Serve转入($PEER)" ;;
    100.*)
      NAME=$(timeout 3 /data/adb/modules/ts_ssh_gateway/bin/tailscale status 2>/dev/null | awk -v ip="$PEER" '$1==ip{print $2; exit}')
      case "$NAME" in ''|*[!A-Za-z0-9._-]*) SRC="尾网设备($PEER)";; *) SRC="$NAME($PEER)";; esac ;;
    *) SRC="局域网设备($PEER)" ;;
  esac
fi
fwlog() { # fwlog <结果>
  DUR=$(( $(date +%s) - START )); [ "$DUR" -lt 0 ] && DUR=0
  echo "$(date '+%F %T') TS转发 来源=$SRC 映射=$MAPNAME 本地端口=$LPORT 目标=$NODE:$PORT 内容=TCP连接转发 结果=$1 时长=${DUR}秒" >> "$FWDLOG"
  if [ "$(stat -c %s "$FWDLOG" 2>/dev/null || echo 0)" -gt 204800 ]; then
    tail -n 300 "$FWDLOG" > "$FWDLOG.tmp.$$" && cat "$FWDLOG.tmp.$$" > "$FWDLOG"; rm -f "$FWDLOG.tmp.$$"
  fi
}
IP=$(timeout 3 /data/adb/modules/ts_ssh_gateway/bin/tailscale status 2>/dev/null | awk -v n="$NODE" '$2==n{print $1; exit}')
case "$IP" in ''|*[!0-9.]*)
  # 目标填主机名（局域网设备名/域名）时走 DNS 解析，IP 变了自动跟随
  IP=$(ping -c 1 -W 1 "$NODE" 2>/dev/null | sed -n 's/.*(\([0-9][0-9.]*\)).*/\1/p' | head -n 1)
  case "$IP" in ''|*[!0-9.]*) IP="" ;; esac ;;
esac
[ -n "$IP" ] || IP=$FALLBACK
case "$IP" in ''|*[!0-9.]*) IP="";; esac
if [ -z "$IP" ]; then
  fwlog "失败(目标节点不在线)"
  sh "$MODDIR/stats.sh" fw 0 1 >/dev/null 2>&1; exit 1
fi
# 空闲超时 600 秒：半开连接最终回收 FD；正常长连接有数据往来不受影响
/data/adb/ksu/bin/busybox nc -w 600 "$IP" "$PORT"
rc=$?
if [ "$rc" -eq 0 ]; then
  fwlog "成功"
  sh "$MODDIR/stats.sh" fw 1 0 >/dev/null 2>&1
else
  fwlog "失败(nc退出码$rc)"
  sh "$MODDIR/stats.sh" fw 0 1 >/dev/null 2>&1
fi
exit "$rc"

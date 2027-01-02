#!/system/bin/sh
# 尾网反射保活：把虚拟地址流量反射回目标尾网节点（Loon/Surge/圈X 等通用，目标面板可改）
# 通用件：不写死个人 IP/节点名；面板可编辑目标节点/IP、反射地址与开关。
# 配置 $DATA/reflect.conf（不存在自动生成）：
#   reflect_enabled=1        总开关，0 关闭并删除反射规则/通告路由
#   reflect_virtual_ip=      反射地址，默认 10.7.0.1
#   reflect_peer_ip=         目标尾网 IP，空=自动发现（手填优先于自动）
#   reflect_peer_name=       目标尾网节点名，空=自动发现（手选优先于自动）
# 自动发现：代理类启用映射里只看尾网在线节点，短探映射端口应答选当前真在用的；
# 通了粘住（state/reflect.auto），粘住的还在线就不探其他，掉线才重探；离线节点不挨个长试。
#   reflect_self_ip=         本机尾网 IP，空=自动取 tailscale ip -4
#   reflect_card=1           面板卡片开关，0=删卡并关反射（右上角加号可加回）
# 用法：reflect.sh [apply|status]；service.sh 守护每 30 秒 apply，幂等。
# apply 持 uf_lock 串行锁（防守护 30 秒 apply 与面板手动 apply 并发改规则/state）；
# iptables 插入/复验失败不写 applied state 且 exit 非零（新参数半套规则回滚）；
# 关闭（enabled=0/card=0）时 apply 不探活对端，只按 applied state 精确删规则。
ARG=${1:-apply}
case "$0" in */*) MODDIR=${0%/*};; *) MODDIR=.;; esac
MODDIR=$(cd "$MODDIR" && pwd)
DATA=/data/adb/universal_forward
CONF="$DATA/reflect.conf"
MAPCONF="$DATA/mappings.conf"
STATE="$DATA/state/reflect.applied"
AUTO_STATE="$DATA/state/reflect.auto"
mkdir -p "$DATA/state" 2>/dev/null
# 复用 common.sh 的 uf_lock_* 任务锁原语（只用锁函数，不用其配置/推送逻辑）；
# 先钉死 DATA/MOD 再 source，source 后重定义 CONF/STATE 为反射自己的文件
UNIVERSAL_FORWARD_DATA=$DATA; UNIVERSAL_FORWARD_MOD=$MODDIR
[ -f "$MODDIR/common.sh" ] && . "$MODDIR/common.sh"
CONF="$DATA/reflect.conf"; STATE="$DATA/state/reflect.applied"
if [ ! -f "$CONF" ]; then
  cat > "$CONF" <<'EOF'
# 尾网反射配置：空值=自动发现，面板保存或守护 30 秒内生效
reflect_enabled=1
reflect_virtual_ip=10.7.0.1
reflect_peer_ip=
reflect_peer_name=
reflect_self_ip=
reflect_card=1
EOF
  chmod 600 "$CONF" 2>/dev/null
fi
conf_val() { grep -E "^$1=" "$CONF" 2>/dev/null | head -n 1 | cut -d= -f2- | tr -d ' \r'; }
is_ipv4() {
  case "$1" in *[!0-9.]*|'') return 1;; esac
  _oldifs=$IFS; IFS=.; set -- $1; IFS=$_oldifs
  [ $# -eq 4 ] || return 1
  for _o in "$@"; do case "$_o" in ''|*[!0-9]*) return 1;; esac; [ "$_o" -le 255 ] 2>/dev/null || return 1; done
  return 0
}
ENABLED=$(conf_val reflect_enabled); [ "$ENABLED" = "0" ] || ENABLED=1
CARD=$(conf_val reflect_card); [ "$CARD" = "0" ] || CARD=1
[ "$CARD" = "0" ] && ENABLED=0
VIRT=$(conf_val reflect_virtual_ip); is_ipv4 "$VIRT" || VIRT=10.7.0.1
PEER=$(conf_val reflect_peer_ip)
PEER_NAME=$(conf_val reflect_peer_name)
SELF=$(conf_val reflect_self_ip)
case "$PEER_NAME" in *[!A-Za-z0-9._-]*) PEER_NAME="";; esac
APPLY_DISABLED=0
[ "$ARG" = "apply" ] && [ "$ENABLED" = "0" ] && APPLY_DISABLED=1
# apply 串行锁（status 只读不加锁）：等锁最多 15 秒，超时 exit 3 不并发改规则；
# 持锁进程被杀时 uf_lock_stale 靠 pid 已死/心跳停滞回收，不会永久卡住
REFLECT_LOCK="$DATA/state/.reflect.lock"; REFLECT_LOCK_INO=""; REFLECT_LOCK_HB=""
reflect_unlock() {
  [ -n "$REFLECT_LOCK_INO" ] && uf_lock_release "$REFLECT_LOCK" "$REFLECT_LOCK_INO" "$REFLECT_LOCK_HB"
  REFLECT_LOCK_INO=""
}
if [ "$ARG" = "apply" ]; then
  _waited=0
  while ! mkdir "$REFLECT_LOCK" 2>/dev/null; do
    if uf_lock_stale "$REFLECT_LOCK" 'reflect[.]sh'; then uf_lock_steal "$REFLECT_LOCK"; continue; fi
    [ "$_waited" -ge 15 ] && { echo "reflect busy: 另一 apply 进行中，本轮跳过" >&2; exit 3; }
    sleep 1; _waited=$((_waited+1))
  done
  uf_lock_claim "$REFLECT_LOCK"; REFLECT_LOCK_INO=$UF_LOCK_INO; REFLECT_LOCK_HB=$UF_LOCK_HB_PID
  trap '_rc=$?; reflect_unlock; exit $_rc' EXIT
  trap 'reflect_unlock; trap - EXIT INT TERM; exit 130' INT
  trap 'reflect_unlock; trap - EXIT INT TERM; exit 143' TERM
fi
# tailscale 命令发现：ts-find.sh 统一自动发现+status 验证（合集优先，Shellscaled/独立模块其次）；
# 关闭时不探活：只 source 定义函数，不调 discover/status/ip，只按 applied state 删规则。
# uf_ts_discover 必须主壳直接调（$() 子壳里 UF_TS_BIN 传不回来，TS 会恒空致通告路由被跳过）
. "$MODDIR/ts-find.sh"
TS=""; TS_STATUS=""
if [ "$APPLY_DISABLED" != "1" ]; then
  uf_ts_discover; TS=$UF_TS_BIN; TS_STATUS=$UF_TS_STATUS
fi
is_ipv4 "$SELF" || SELF=$(printf '%s\n' "$TS_STATUS" | awk '$NF=="-"{print $1; exit}')
is_ipv4 "$SELF" || { [ "$APPLY_DISABLED" != "1" ] && SELF=$(uf_ts_ip); }
is_ipv4 "$SELF" || SELF=$(ip -4 addr show tailscale0 2>/dev/null | awk '/inet /{sub(/\/.*/,"",$2);print $2;exit}')
is_ipv4 "$SELF" || SELF=""
# 尾网状态只取一次（上面 discover 已取），在线判断与名字/IP 互查共用
ts_line_name() { printf '%s\n' "$TS_STATUS" | awk -v n="$1" '$2 == n {print; exit}'; }
ts_line_ip() { printf '%s\n' "$TS_STATUS" | awk -v n="$1" '$1 == n {print; exit}'; }
line_online() { [ -n "$1" ] && ! printf '%s' "$1" | grep -q 'offline'; }
map_fallback() { # $1=节点名 -> 映射表备用IP
  [ -f "$MAPCONF" ] && awk -v n="$1" '$3 == n && $6 ~ /^[0-9.]+$/ {print $6; exit}' "$MAPCONF" 2>/dev/null
}
map_name_by_ip() { # $1=IP -> 映射表目标节点名
  [ -f "$MAPCONF" ] && awk -v n="$1" '$6 == n {print $3; exit}' "$MAPCONF" 2>/dev/null
}
NC=""
for _c in /data/adb/ksu/bin/busybox "$(command -v busybox 2>/dev/null)"; do
  [ -n "$_c" ] && [ -x "$_c" ] && { NC="$_c nc"; break; }
done
[ -n "$NC" ] || NC=$(command -v nc 2>/dev/null)
probe_tcp() { # $1=IP $2=端口；短探 1 秒，映射接口应答才算通
  [ "$APPLY_DISABLED" = "1" ] && return 1 # 关闭时绝不探活对端
  is_ipv4 "$1" || return 1
  case "$2" in ''|*[!0-9]*) return 1;; esac
  [ -n "$NC" ] || return 1
  timeout 2 $NC -z -w 1 "$1" "$2" >/dev/null 2>&1
}
# 目标选择：手填 IP > 手选节点名 > 自动发现。旧逻辑拿映射表第一条备用IP，
# 离线的 Surge 也会被选上且盖掉手选的 Loon，现整段替换。
PEER_SRC=""; PEER_ONLINE=""; PEER_PROBE="skip"
CONF_PEER_IP=$PEER; CONF_PEER_NAME=$PEER_NAME
if [ "$APPLY_DISABLED" = "1" ]; then
  # 关闭：不发现不探活，目标只取手填 IP（自动发现的靠 applied state 清理）
  if is_ipv4 "$CONF_PEER_IP"; then PEER=$CONF_PEER_IP; else PEER=""; fi
  PEER_SRC="manual"; PEER_ONLINE=""
  is_ipv4 "$SELF" || SELF=$(awk '{print $3}' "$STATE" 2>/dev/null)
  is_ipv4 "$SELF" || SELF=""
elif is_ipv4 "$CONF_PEER_IP"; then
  PEER=$CONF_PEER_IP; PEER_SRC="manual"
  _line=$(ts_line_ip "$PEER")
  [ -n "$PEER_NAME" ] || PEER_NAME=$(printf '%s' "$_line" | awk '{print $2}')
  [ -n "$PEER_NAME" ] || PEER_NAME=$(map_name_by_ip "$PEER")
  line_online "$_line" && PEER_ONLINE=1 || PEER_ONLINE=0
elif [ -n "$CONF_PEER_NAME" ]; then
  PEER_NAME=$CONF_PEER_NAME; PEER_SRC="manual"
  _line=$(ts_line_name "$PEER_NAME")
  PEER=$(printf '%s' "$_line" | awk '{print $1}')
  is_ipv4 "$PEER" || PEER=$(map_fallback "$PEER_NAME")
  line_online "$_line" && PEER_ONLINE=1 || PEER_ONLINE=0
else
  PEER=""; PEER_NAME=""; PEER_SRC="auto"
  # 候选：代理类启用映射（名字/节点/图标任一命中），输出 节点名 备用IP 目标端口
  CANDS=""
  [ -f "$MAPCONF" ] && CANDS=$(awk '$5 == 1 && tolower($1" "$3" "$11) ~ /loon|surge|quanx|quantumult|pipe|egern|reflect/ {print $3, $6, $4}' "$MAPCONF" 2>/dev/null)
  STICKY_NAME=""; STICKY_IP=""
  if [ -f "$AUTO_STATE" ]; then
    STICKY_NAME=$(awk '{print $1}' "$AUTO_STATE" 2>/dev/null)
    STICKY_IP=$(awk '{print $2}' "$AUTO_STATE" 2>/dev/null)
    case "$STICKY_NAME" in *[!A-Za-z0-9._-]*) STICKY_NAME=""; STICKY_IP="";; esac
    is_ipv4 "$STICKY_IP" || STICKY_IP=""
  fi
  if [ "$ARG" = "status" ]; then
    # status 不探活不改粘住：优先报已生效规则的目标，其次粘住的，再次第一个在线候选
    _applied_ip=$(awk '{print $1}' "$STATE" 2>/dev/null)
    if is_ipv4 "$_applied_ip"; then
      PEER=$_applied_ip
      if [ "$STICKY_IP" = "$PEER" ] && [ -n "$STICKY_NAME" ]; then PEER_NAME=$STICKY_NAME
      else PEER_NAME=$(ts_line_ip "$PEER" | awk '{print $2}'); [ -n "$PEER_NAME" ] || PEER_NAME=$(map_name_by_ip "$PEER"); fi
    elif [ -n "$STICKY_NAME" ] && is_ipv4 "$STICKY_IP"; then
      PEER_NAME=$STICKY_NAME; PEER=$STICKY_IP
    else
      _oldifs=$IFS; IFS='
'
      for _cand in $CANDS; do
        IFS=$_oldifs
        _node=$(printf '%s' "$_cand" | awk '{print $1}'); _fb=$(printf '%s' "$_cand" | awk '{print $2}')
        _line=$(ts_line_name "$_node")
        if line_online "$_line"; then
          _ip=$(printf '%s' "$_line" | awk '{print $1}')
          is_ipv4 "$_ip" && [ "$_ip" != "$SELF" ] && { PEER_NAME=$_node; PEER=$_ip; break; }
        fi
        IFS='
'
      done
      IFS=$_oldifs
    fi
    if is_ipv4 "$PEER"; then line_online "$(ts_line_ip "$PEER")" && PEER_ONLINE=1 || PEER_ONLINE=0; fi
  else
    # apply：先看粘住的还在线吗，在线就继续用它（只短探它一个，不探其他）
    _sticky_ok=0
    if [ -n "$STICKY_NAME" ]; then
      _line=$(ts_line_name "$STICKY_NAME")
      if line_online "$_line"; then
        _ip=$(printf '%s' "$_line" | awk '{print $1}')
        is_ipv4 "$_ip" || _ip=$STICKY_IP
        if is_ipv4 "$_ip" && [ "$_ip" != "$SELF" ]; then
          # 粘住的须仍是代理类启用映射候选，映射删了就重探
          printf '%s\n' "$CANDS" | awk -v n="$STICKY_NAME" '$1 == n {f=1} END{exit !f}' && _sticky_ok=1
          if [ "$_sticky_ok" = "1" ]; then
            PEER_NAME=$STICKY_NAME; PEER=$_ip; PEER_ONLINE=1
            _tport=$(printf '%s\n' "$CANDS" | awk -v n="$STICKY_NAME" '$1 == n {print $3; exit}')
            if probe_tcp "$PEER" "$_tport"; then PEER_PROBE=ok; else PEER_PROBE=fail; fi
          fi
        fi
      fi
    fi
    if [ "$_sticky_ok" != "1" ]; then
      # 粘住的掉线/没有：只在尾网在线候选里短探应答，离线的不试
      _first_online_name=""; _first_online_ip=""
      _oldifs=$IFS; IFS='
'
      for _cand in $CANDS; do
        IFS=$_oldifs
        _node=$(printf '%s' "$_cand" | awk '{print $1}'); _fb=$(printf '%s' "$_cand" | awk '{print $2}'); _tport=$(printf '%s' "$_cand" | awk '{print $3}')
        _line=$(ts_line_name "$_node")
        if line_online "$_line"; then
          _ip=$(printf '%s' "$_line" | awk '{print $1}')
          is_ipv4 "$_ip" || _ip=$_fb
          if is_ipv4 "$_ip" && [ "$_ip" != "$SELF" ]; then
            [ -n "$_first_online_name" ] || { _first_online_name=$_node; _first_online_ip=$_ip; }
            if probe_tcp "$_ip" "$_tport"; then
              PEER_NAME=$_node; PEER=$_ip; PEER_ONLINE=1; PEER_PROBE=ok; break
            fi
          fi
        elif [ -z "$TS_STATUS" ] && is_ipv4 "$_fb" && [ "$_fb" != "$SELF" ]; then
          # 尾网状态取不到时退而只靠应答探活（仍短探，不长试）
          if probe_tcp "$_fb" "$_tport"; then
            PEER_NAME=$_node; PEER=$_fb; PEER_ONLINE=""; PEER_PROBE=ok; break
          fi
        fi
        IFS='
'
      done
      IFS=$_oldifs
      if ! is_ipv4 "$PEER" && [ -n "$_first_online_name" ]; then
        # 在线但映射端口不应答（如只开了入站没开接口）：仍选第一个在线，不选离线
        PEER_NAME=$_first_online_name; PEER=$_first_online_ip; PEER_ONLINE=1; PEER_PROBE=fail
      fi
      if is_ipv4 "$PEER" && [ -n "$PEER_NAME" ]; then
        printf '%s %s %s\n' "$PEER_NAME" "$PEER" "$(date +%s)" > "$AUTO_STATE.tmp.$$" && mv "$AUTO_STATE.tmp.$$" "$AUTO_STATE"
      fi
    elif [ "$PEER" != "$STICKY_IP" ]; then
      printf '%s %s %s\n' "$PEER_NAME" "$PEER" "$(date +%s)" > "$AUTO_STATE.tmp.$$" && mv "$AUTO_STATE.tmp.$$" "$AUTO_STATE"
    fi
  fi
fi
is_ipv4 "$PEER" || PEER=""

del_rules() { # $1=peer $2=virt $3=self；删全部重复，返回非零=没删干净/无法确认
  # 只按完整精确规格删（-i tailscale0 + 源/目的/目标全等）：不误删他人规则；
  # 本机 iptables 无 comment match，规格与他人完全相同的规则无法区分（残留风险）
  is_ipv4 "$1" && is_ipv4 "$2" || return 0
  _dr_fail=0
  while timeout 3 iptables -t nat -C PREROUTING -i tailscale0 -s "$1" -d "$2" -j DNAT --to-destination "$1" 2>/dev/null; do
    timeout 3 iptables -t nat -D PREROUTING -i tailscale0 -s "$1" -d "$2" -j DNAT --to-destination "$1" 2>/dev/null || { _dr_fail=1; break; }
  done
  while timeout 3 iptables -C FORWARD -i tailscale0 -o tailscale0 -s "$1" -d "$1" -j ACCEPT 2>/dev/null; do
    timeout 3 iptables -D FORWARD -i tailscale0 -o tailscale0 -s "$1" -d "$1" -j ACCEPT 2>/dev/null || { _dr_fail=1; break; }
  done
  if is_ipv4 "$3"; then
    while timeout 3 iptables -t nat -C POSTROUTING -o tailscale0 -s "$1" -d "$1" -j SNAT --to-source "$3" 2>/dev/null; do
      timeout 3 iptables -t nat -D POSTROUTING -o tailscale0 -s "$1" -d "$1" -j SNAT --to-source "$3" 2>/dev/null || { _dr_fail=1; break; }
    done
  fi
  # 复验：仍查得到=没删干净，报失败（调用方保留 applied state 下轮重试，不留无主残留）
  timeout 3 iptables -t nat -C PREROUTING -i tailscale0 -s "$1" -d "$2" -j DNAT --to-destination "$1" 2>/dev/null && _dr_fail=1
  timeout 3 iptables -C FORWARD -i tailscale0 -o tailscale0 -s "$1" -d "$1" -j ACCEPT 2>/dev/null && _dr_fail=1
  if is_ipv4 "$3"; then
    timeout 3 iptables -t nat -C POSTROUTING -o tailscale0 -s "$1" -d "$1" -j SNAT --to-source "$3" 2>/dev/null && _dr_fail=1
  fi
  [ "$_dr_fail" = "0" ]
}
dedupe_rules() { # 保留一条，删重复（不重置保留条计数）；删失败返回非零
  _dd_fail=0
  _peer_re=$(printf '%s' "$PEER" | sed 's/\./\\./g')
  _virt_re=$(printf '%s' "$VIRT" | sed 's/\./\\./g')
  _self_re=$(printf '%s' "$SELF" | sed 's/\./\\./g')
  _n=$(timeout 3 iptables -t nat -S PREROUTING 2>/dev/null | grep -c "^-A PREROUTING -s $_peer_re/32 -d $_virt_re/32 -i tailscale0 -j DNAT --to-destination $_peer_re\$")
  while [ "${_n:-0}" -gt 1 ]; do timeout 3 iptables -t nat -D PREROUTING -i tailscale0 -s "$PEER" -d "$VIRT" -j DNAT --to-destination "$PEER" 2>/dev/null || { _dd_fail=1; break; }; _n=$((_n-1)); done
  _n=$(timeout 3 iptables -S FORWARD 2>/dev/null | grep -c "^-A FORWARD -s $_peer_re/32 -d $_peer_re/32 -i tailscale0 -o tailscale0 -j ACCEPT\$")
  while [ "${_n:-0}" -gt 1 ]; do timeout 3 iptables -D FORWARD -i tailscale0 -o tailscale0 -s "$PEER" -d "$PEER" -j ACCEPT 2>/dev/null || { _dd_fail=1; break; }; _n=$((_n-1)); done
  _n=$(timeout 3 iptables -t nat -S POSTROUTING 2>/dev/null | grep -c "^-A POSTROUTING -s $_peer_re/32 -d $_peer_re/32 -o tailscale0 -j SNAT --to-source $_self_re\$")
  while [ "${_n:-0}" -gt 1 ]; do timeout 3 iptables -t nat -D POSTROUTING -o tailscale0 -s "$PEER" -d "$PEER" -j SNAT --to-source "$SELF" 2>/dev/null || { _dd_fail=1; break; }; _n=$((_n-1)); done
  [ "$_dd_fail" = "0" ]
}
ROUTES_OK=0; ROUTES_NOW=""
routes_now() { # 结果写全局 ROUTES_NOW（逗号分隔，不用 $() 子壳否则 ROUTES_OK 传不回来）；解析失败 ROUTES_OK=0，调用方必须不动路由
  ROUTES_OK=0; ROUTES_NOW=""
  [ -n "$TS" ] || return 0
  _prefs=$(UF_TS_TIMEOUT=5 uf_ts_run debug prefs) || return 0
  # prefs 里没有 AdvertiseRoutes 字段=解析失败（格式变了/输出残缺），不当成"无路由"
  case "$_prefs" in *'"AdvertiseRoutes"'*) ;; *) return 0 ;; esac
  ROUTES_OK=1
  # 提取已有通告路由须含 IPv6 CIDR（fd7a:.../48 等），只提 IPv4 再 set 会抹掉 IPv6 通告
  case "$_prefs" in *'"AdvertiseRoutes": null'*|*'"AdvertiseRoutes": []'*) ROUTES_NOW=""; return 0 ;; esac
  ROUTES_NOW=$(printf '%s' "$_prefs" | sed -n '/"AdvertiseRoutes": \[/,/\]/p' | grep -oE '"([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+|[0-9A-Fa-f]*:[0-9A-Fa-f:]*)/[0-9]+"' | tr -d '"' | tr '\n' ',' | sed 's/,$//')
}
advertise_add() { # 返回非零=通告失败（解析失败/set 失败），调用方 exit 非零下轮重试
  [ -n "$TS" ] || return 0
  routes_now; _routes=$ROUTES_NOW
  # 解析失败不动其它通告路由：误判为空再 set 会抹掉别人通告的路由
  [ "$ROUTES_OK" = "1" ] || return 1
  case ",$_routes," in *",$VIRT/32,"*) ;; *) UF_TS_TIMEOUT=10 uf_ts_run set --advertise-routes="${_routes:+$_routes,}$VIRT/32" >/dev/null 2>&1 || return 1;; esac
  return 0
}
advertise_del() { # $1=virt；返回非零=删除失败，调用方 exit 非零下轮重试
  [ -n "$TS" ] && is_ipv4 "$1" || return 0
  routes_now; _routes=$ROUTES_NOW
  [ "$ROUTES_OK" = "1" ] || return 1 # 解析失败不动其它通告路由
  case ",$_routes," in *",$1/32,"*) ;; *) return 0;; esac
  _new=$(echo "$_routes" | tr ',' '\n' | grep -vx "$1/32" | tr '\n' ',' | sed 's/,$//')
  UF_TS_TIMEOUT=10 uf_ts_run set --advertise-routes="$_new" >/dev/null 2>&1
}
old_applied() { [ -f "$STATE" ] && cat "$STATE" 2>/dev/null; }

if [ "$ARG" = "status" ]; then
  _pkts=0; _bytes=0; _fwd=0; _rules=0
  if is_ipv4 "$PEER"; then
    _line=$(timeout 3 iptables -t nat -L PREROUTING -v -n -x 2>/dev/null | awk -v v="$VIRT" -v p="$PEER" '$3=="DNAT" && $8==p && $9==v {print $1, $2; exit}')
    if [ -n "$_line" ]; then _rules=1; _pkts=$(echo "$_line"|awk '{print $1}'); _bytes=$(echo "$_line"|awk '{print $2}'); fi
    _fwd=$(timeout 3 iptables -L FORWARD -v -n -x 2>/dev/null | awk -v p="$PEER" '$3=="ACCEPT" && $8==p && $9==p {s+=$1} END{print s+0}')
  fi
  echo "enabled=$ENABLED"
  echo "card=$CARD"
  echo "virt=$VIRT"
  echo "peer=$PEER"
  echo "peer_name=$PEER_NAME"
  echo "peer_ip_conf=$(conf_val reflect_peer_ip)"
  echo "peer_name_conf=$(conf_val reflect_peer_name)"
  echo "peer_src=$PEER_SRC"
  echo "peer_online=$PEER_ONLINE"
  echo "peer_probe=$PEER_PROBE"
  echo "self=$SELF"
  echo "self_conf=$(conf_val reflect_self_ip)"
  echo "rules=$_rules"
  echo "pkts=$_pkts"
  echo "bytes=$_bytes"
  echo "fwd_pkts=$_fwd"
  exit 0
fi

# apply（默认）
OLD=$(old_applied)
OLD_PEER=$(echo "$OLD" | awk '{print $1}'); OLD_VIRT=$(echo "$OLD" | awk '{print $2}'); OLD_SELF=$(echo "$OLD" | awk '{print $3}')
FAILCNT_FILE="$DATA/state/reflect.failcount"
if [ "$ENABLED" = "0" ]; then
  _fail=0; _adv_fail=0
  del_rules "$OLD_PEER" "$OLD_VIRT" "$OLD_SELF" || _fail=1
  if [ "$PEER" != "$OLD_PEER" ] || [ "$VIRT" != "$OLD_VIRT" ]; then
    del_rules "$PEER" "$VIRT" "$SELF" || _fail=1
  fi
  advertise_del "$OLD_VIRT" || _adv_fail=1
  [ "$VIRT" = "$OLD_VIRT" ] || advertise_del "$VIRT" || _adv_fail=1
  if [ "$_fail" = "1" ]; then
    echo "reflect: 关闭时规则删除失败，保留 applied state 下轮重试" >&2; exit 1
  fi
  rm -f "$STATE" "$FAILCNT_FILE" 2>/dev/null
  [ "$_adv_fail" = "1" ] && { echo "reflect: 通告路由删除失败，下轮重试" >&2; exit 1; }
  exit 0
fi
# 瞬时发现失败（目标/本机 IP 发现不到、tailscale0 暂缺）不立即拆已有规则：
# 连续失败满 3 次（守护 30 秒一轮≈90 秒）才拆，防尾网抖动一轮就断反射
if ! is_ipv4 "$PEER" || ! is_ipv4 "$SELF" || ! timeout 3 ip link show tailscale0 >/dev/null 2>&1; then
  if [ -n "$OLD" ]; then
    _fc=$(cat "$FAILCNT_FILE" 2>/dev/null); case "$_fc" in ''|*[!0-9]*) _fc=0 ;; esac
    _fc=$((_fc+1)); echo "$_fc" > "$FAILCNT_FILE" 2>/dev/null
    if [ "$_fc" -ge 3 ]; then
      if del_rules "$OLD_PEER" "$OLD_VIRT" "$OLD_SELF"; then
        advertise_del "$OLD_VIRT"
        rm -f "$STATE" "$FAILCNT_FILE" 2>/dev/null
      else
        echo "reflect: 发现失败满3次但旧规则删除失败，保留 applied state 下轮重试" >&2; exit 1
      fi
    fi
  fi
  exit 0
fi
rm -f "$FAILCNT_FILE" 2>/dev/null # 发现成功清连续失败计数
# 参数变了先清旧规则/旧通告；清不掉就 exit 非零保留旧 state，下轮重试，不叠新规则
if [ -n "$OLD" ] && { [ "$OLD_PEER" != "$PEER" ] || [ "$OLD_VIRT" != "$VIRT" ] || [ "$OLD_SELF" != "$SELF" ]; }; then
  del_rules "$OLD_PEER" "$OLD_VIRT" "$OLD_SELF" || { echo "reflect: 旧规则删除失败，保留 applied state 下轮重试" >&2; exit 1; }
  if [ "$OLD_VIRT" != "$VIRT" ]; then
    advertise_del "$OLD_VIRT" || { echo "reflect: 旧通告路由删除失败，保留 applied state 下轮重试" >&2; exit 1; }
  fi
fi
_ipt_fail=0
dedupe_rules || _ipt_fail=1
if ! timeout 3 iptables -t nat -C PREROUTING -i tailscale0 -s "$PEER" -d "$VIRT" -j DNAT --to-destination "$PEER" 2>/dev/null; then
  timeout 3 iptables -t nat -I PREROUTING 1 -i tailscale0 -s "$PEER" -d "$VIRT" -j DNAT --to-destination "$PEER" 2>/dev/null || _ipt_fail=1
fi
if ! timeout 3 iptables -C FORWARD -i tailscale0 -o tailscale0 -s "$PEER" -d "$PEER" -j ACCEPT 2>/dev/null; then
  timeout 3 iptables -I FORWARD 1 -i tailscale0 -o tailscale0 -s "$PEER" -d "$PEER" -j ACCEPT 2>/dev/null || _ipt_fail=1
fi
if ! timeout 3 iptables -t nat -C POSTROUTING -o tailscale0 -s "$PEER" -d "$PEER" -j SNAT --to-source "$SELF" 2>/dev/null; then
  timeout 3 iptables -t nat -I POSTROUTING 1 -o tailscale0 -s "$PEER" -d "$PEER" -j SNAT --to-source "$SELF" 2>/dev/null || _ipt_fail=1
fi
# 复验三条都在才算 applied（插入报成功但规则不在也算失败）
timeout 3 iptables -t nat -C PREROUTING -i tailscale0 -s "$PEER" -d "$VIRT" -j DNAT --to-destination "$PEER" 2>/dev/null || _ipt_fail=1
timeout 3 iptables -C FORWARD -i tailscale0 -o tailscale0 -s "$PEER" -d "$PEER" -j ACCEPT 2>/dev/null || _ipt_fail=1
timeout 3 iptables -t nat -C POSTROUTING -o tailscale0 -s "$PEER" -d "$PEER" -j SNAT --to-source "$SELF" 2>/dev/null || _ipt_fail=1
if [ "$_ipt_fail" = "1" ]; then
  echo "reflect: iptables 插入/复验失败，不写 applied state" >&2
  # 新参数首次应用失败：回滚刚插入的半套规则不留残留；与 OLD 相同保留原有规则下轮补齐
  if [ "$OLD_PEER" != "$PEER" ] || [ "$OLD_VIRT" != "$VIRT" ] || [ "$OLD_SELF" != "$SELF" ]; then
    del_rules "$PEER" "$VIRT" "$SELF" || echo "reflect: 回滚删除亦失败，可能有残留，下轮 apply 按精确规格清理" >&2
  fi
  exit 1
fi
_adv_fail=0
advertise_add || _adv_fail=1
# state 只记 iptables 已生效的元组；通告失败不阻止写 state（清理跟踪要准），
# 但 exit 非零且每轮 apply 都会重试 advertise_add
printf '%s %s %s\n' "$PEER" "$VIRT" "$SELF" > "$STATE.tmp.$$" && mv "$STATE.tmp.$$" "$STATE" || exit 1
[ "$_adv_fail" = "1" ] && { echo "reflect: 通告路由添加失败，规则已生效下轮重试通告" >&2; exit 1; }
exit 0

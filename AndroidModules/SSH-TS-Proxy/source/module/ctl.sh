#!/system/bin/sh
# 尾网 SSH 网关控制（Tailscale + SSH 合并）：init/start/stop/restart/status/logs/set-enabled/set-autostart/set-port/
# set-password-enabled/set-bind-all/set-bfu-enabled/set-password-b64/add-key-b64/del-key/list-keys
MODDIR=/data/adb/modules/ts_ssh_gateway
DATA=/data/adb/ts_ssh_gateway/ssh
ROOT=/data/adb/ts_ssh_gateway
TSDATA=$ROOT/ts
BIN=$MODDIR/bin/sshgw
BB=/data/adb/ksu/bin/busybox
# 快速路径：目录已在就不 mkdir/chmod（面板每次查询都调 ctl，避免十几次 fork）
[ -d "$DATA/logs" ] && [ -d "$DATA/home" ] || { mkdir -p "$DATA/logs" "$DATA/home"; chmod 700 "$DATA" "$DATA/logs" "$DATA/home" 2>/dev/null; }

init_config() {
  [ -f "$DATA/enabled" ] && [ -f "$DATA/port" ] && [ -f "$DATA/authorized_keys" ] && return
  [ -f "$DATA/enabled" ] || echo 1 > "$DATA/enabled"
  [ -f "$DATA/autostart" ] || echo 1 > "$DATA/autostart"
  [ -f "$DATA/port" ] || echo 2222 > "$DATA/port"
  [ -f "$DATA/password_enabled" ] || echo 0 > "$DATA/password_enabled"
  [ -f "$DATA/bind_all" ] || echo 0 > "$DATA/bind_all"
  [ -f "$DATA/bfu_enabled" ] || echo 1 > "$DATA/bfu_enabled"
  [ -f "$DATA/authorized_keys" ] || : > "$DATA/authorized_keys"
  chmod 600 "$DATA/enabled" "$DATA/autostart" "$DATA/port" "$DATA/password_enabled" \
    "$DATA/bind_all" "$DATA/bfu_enabled" "$DATA/authorized_keys" 2>/dev/null
  [ -f "$DATA/password_hash" ] && chmod 600 "$DATA/password_hash"
  [ -f "$DATA/host_key" ] && chmod 600 "$DATA/host_key"
}
pid_alive() { [ -n "$1" ] && [ -d "/proc/$1" ]; }
pid_is() { pid_alive "$1" && tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null | grep -q "$2"; }
gw_pid() { cat "$DATA/ssh.pid" 2>/dev/null; }
gw_alive() { pid_is "$(gw_pid)" "sshgw"; }
# C 后端内存 = supervisor(sshgw) + dropbear 监听进程(pidfile 由 supervisor 指定)
gw_rss_kb() {
  _sum=0
  for _p in "$(gw_pid)" "$(cat "$DATA/logs/dropbear.pid" 2>/dev/null)"; do
    [ -n "$_p" ] || continue
    _kb=$(awk '/^VmRSS/{print $2}' "/proc/$_p/status" 2>/dev/null)
    case "$_kb" in ''|*[!0-9]*) ;; *) _sum=$((_sum + _kb));; esac
  done
  echo "$_sum"
}
wait_dead() { N=0; while pid_alive "$1" && [ $N -lt 25 ]; do sleep 0.2 2>/dev/null || sleep 1; N=$((N+1)); done; ! pid_alive "$1"; }
# 面板经 KSU 拉起的进程继承 KSU 应用 cgroup，切后台/锁屏会被 freezer 冻结；
# 启动后立刻迁回根 cgroup（系统组），与开机守护拉起一致。迁不动不报错，守护巡检会记警告。
migrate_cgroup() { [ -n "$1" ] && [ -d "/proc/$1" ] && echo "$1" > /sys/fs/cgroup/cgroup.procs 2>/dev/null; return 0; }
ssh_listening() { ss -tln 2>/dev/null | grep -qE "[:.]$(getf port)([[:space:]]|$)"; }
lan_ip() { ip -4 -o addr show scope global 2>/dev/null | awk '$2 ~ /^(wlan|eth|ap)/ {split($4,a,"/"); print a[1]; exit}'; }
getf() { _v=""; IFS= read -r _v < "$DATA/$1" 2>/dev/null; printf '%s' "$_v"; }
b64d() { if [ -x "$BB" ]; then printf '%s' "$1" | $BB base64 -d 2>/dev/null; else printf '%s' "$1" | base64 -d 2>/dev/null; fi; }
logmsg() { echo "$(date '+%F %T') $1" >> "$DATA/logs/ssh.log"; }
# ---- 精细事件日志：启动/停止/消失/冻结风险都记原因，面板长按读状态文件 ----
EVENTS="$ROOT/logs/events.log"
cg_of() { # $1=pid -> 中文落点
  CG=$(sed -n 's/^0:://p' "/proc/$1/cgroup" 2>/dev/null | head -1)
  case "$CG" in
    ""|"/") echo "系统组" ;;
    /apps/uid_10337*) echo "KSU组($CG，切后台/锁屏会被冻结)" ;;
    /apps/uid_*) echo "应用组($CG)" ;;
    *) echo "$CG" ;;
  esac
}
ctx_str() { # Wi-Fi/移动数据/屏幕，取不到写未知不编造
  W=$(settings get global wifi_on 2>/dev/null)
  case "$W" in 1) WS="Wi-Fi开";; 0) WS="Wi-Fi关";; *) WS="Wi-Fi未知";; esac
  if ip -o link show wlan0 2>/dev/null | grep -q "state UP"; then WS="$WS/wlan0已连接"; else WS="$WS/wlan0未连接"; fi
  if ip -o -4 addr show 2>/dev/null | grep -qE " rmnet"; then MS="移动数据有地址"; else MS="移动数据无地址"; fi
  SCR=$(dumpsys power 2>/dev/null | sed -n 's/.*mWakefulness=\([A-Za-z]*\).*/\1/p' | head -1)
  case "$SCR" in Awake) SS="屏幕亮";; Asleep|Dozing) SS="屏幕灭";; "") SS="屏幕未知";; *) SS="屏幕$SCR";; esac
  echo "$WS，$MS，$SS"
}
caller_str() {
  PP=$(awk '{print $4}' "/proc/$$/stat" 2>/dev/null)
  PC=$(tr '\0' ' ' < "/proc/$PP/cmdline" 2>/dev/null | cut -c1-60)
  echo "调用方pid=$PP ${PC:-未知}，调用方落点=$(cg_of $$)"
}
# record_event ssh|ts start|stop|warn <原因> [pid]
record_event() {
  SVC=$1; TYPE=$2; REASON=$3; EPID=${4:-}
  mkdir -p "$ROOT/logs" 2>/dev/null
  case "$SVC" in ssh) NAME=sshgw; SLOG="$DATA/logs/ssh.log";; *) NAME=tailscaled; SLOG="$ROOT/logs/tailscaled.log";; esac
  case "$TYPE" in start) ACT=启动;; stop) ACT=停止;; *) ACT=警告;; esac
  CG=""; [ -n "$EPID" ] && [ -d "/proc/$EPID" ] && CG="，落点=$(cg_of "$EPID")"
  LINE="$(date '+%F %T') [事件] $NAME $ACT：$REASON${EPID:+，pid=$EPID}$CG，$(ctx_str)"
  echo "$LINE" >> "$EVENTS" 2>/dev/null
  echo "$LINE" >> "$SLOG" 2>/dev/null
  # 状态文件供面板长按：只更新对应字段，保留另一半
  SF="$ROOT/last_event_$SVC"; TMP="$SF.tmp.$$"
  grep -v "^${TYPE}_" "$SF" 2>/dev/null > "$TMP" || : > "$TMP"
  if [ "$TYPE" = "start" ] || [ "$TYPE" = "stop" ]; then
    echo "${TYPE}_time=$(date '+%F %T')" >> "$TMP"
    echo "${TYPE}_reason=$REASON" >> "$TMP"
    echo "${TYPE}_pid=$EPID" >> "$TMP"
  fi
  mv "$TMP" "$SF" 2>/dev/null; chmod 600 "$SF" 2>/dev/null
  rotate_one "$EVENTS" 262144 131072
}


# 日志自动清理（长按面板日志图标开关）：守护每 15 秒调 update-desc 时顺带轮转，
# 超上限只留尾部。copy-truncate 保留原 inode，正在写的 sshgw/tailscaled/daemon
# 用追加模式打开，截断后继续写同一文件，不会写进已删除的旧 inode。
log_auto_clean() { [ "$(cat "$ROOT/log_auto_clean" 2>/dev/null)" = "1" ] && echo 1 || echo 0; }
rotate_one() { # $1=文件 $2=上限字节 $3=保留尾部字节
  [ -f "$1" ] || return 0
  SZ=$(stat -c %s "$1" 2>/dev/null); [ -n "$SZ" ] || SZ=$(wc -c < "$1" 2>/dev/null)
  case "$SZ" in ''|*[!0-9]*) return 0;; esac
  [ "$SZ" -gt "$2" ] || return 0
  TMP="$1.rot.$$"
  if tail -c "$3" "$1" > "$TMP" 2>/dev/null; then cat "$TMP" > "$1" 2>/dev/null; fi
  rm -f "$TMP"
}
rotate_logs() {
  rotate_one "$ROOT/logs/events.log" 262144 131072
  [ "$(log_auto_clean)" = "1" ] || return 0
  rotate_one "$DATA/logs/ssh.log" 262144 131072
  rotate_one "$ROOT/logs/tailscaled.log" 524288 262144
  rotate_one "$DATA/logs/daemon.log" 131072 65536
}

cpu_temp_c() {
  # 优先 cpu_therm；没有则取 cpu-<核> 区最大值（排除 cpu-hw-trip 跳闸阈值 95 度假温度）
  # 真机 98 个热区，逐个 cat type 扫到 zone72 实测约2.85秒，是 CPU 数据慢的根因；
  # 改 grep -l 一次扫完并缓存区路径，之后只读一个 temp 文件
  Z=""; [ -f "$ROOT/cpu_therm_zone" ] && IFS= read -r Z < "$ROOT/cpu_therm_zone" 2>/dev/null
  if [ -z "$Z" ] || [ ! -f "$Z/temp" ]; then
    Z=$(grep -l '^cpu_therm$' /sys/class/thermal/thermal_zone*/type 2>/dev/null | head -1); Z=${Z%/type}
    [ -n "$Z" ] && echo "$Z" > "$ROOT/cpu_therm_zone" 2>/dev/null
  fi
  if [ -n "$Z" ]; then
    V=$(cat "$Z/temp" 2>/dev/null)
    case "$V" in ''|*[!0-9]*) ;; *) awk -v t="$V" 'BEGIN{printf "%.1f", t/1000}'; return;; esac
  fi
  TMAX=0
  for T in $(grep -l '^cpu-[0-9]' /sys/class/thermal/thermal_zone*/type 2>/dev/null); do
    V=$(cat "${T%/type}/temp" 2>/dev/null); case "$V" in ''|*[!0-9]*) continue;; esac
    [ "$V" -gt "$TMAX" ] && TMAX=$V
  done
  [ "$TMAX" -gt 0 ] && awk -v t="$TMAX" 'BEGIN{printf "%.1f", t/1000}'
}
bat_temp_c() {
  V=$(cat /sys/class/power_supply/battery/temp 2>/dev/null)
  case "$V" in ''|*[!0-9-]*) return;; esac
  awk -v t="$V" 'BEGIN{printf "%.1f", t/10}'
}
start_gw() {
  init_config
  if gw_alive; then echo "ok=1"; echo "running=1"; return; fi
  GW_REASON=${1:-${GW_START_REASON:-手动/面板启动}}
  rm -f "$DATA/ssh.pid"
  # 日志超 200KB 截断保留尾部
  if [ -f "$DATA/logs/ssh.log" ]; then
    SZ=$(wc -c < "$DATA/logs/ssh.log" 2>/dev/null)
    [ "${SZ:-0}" -gt 204800 ] && { tail -c 102400 "$DATA/logs/ssh.log" > "$DATA/logs/.tmp" && mv "$DATA/logs/.tmp" "$DATA/logs/ssh.log"; }
  fi
  SSH_GATEWAY_DATA="$DATA" nohup "$BIN" >> "$DATA/logs/ssh.log" 2>&1 &
  echo $! > "$DATA/ssh.pid"
  migrate_cgroup "$(gw_pid)"
  N=0; while [ $N -lt 10 ]; do gw_alive && ssh_listening && break; sleep 0.2 2>/dev/null || sleep 1; N=$((N+1)); done
  if gw_alive; then record_event ssh start "$GW_REASON（$(caller_str)）" "$(gw_pid)"; echo "ok=1"; echo "running=1"; echo "listening=$(ssh_listening && echo 1 || echo 0)";
  else record_event ssh stop "启动失败，进程起来后随即退出（退出码未知，看上方 sshgw 输出）" ""; echo "ok=0"; echo "running=0"; fi
}
stop_gw() {
  P=$(gw_pid); GW_STOP_REASON=${1:-手动/面板停止}
  if pid_is "$P" "sshgw"; then
    record_event ssh stop "$GW_STOP_REASON（$(caller_str)）" "$P"
    kill "$P" 2>/dev/null
    if ! wait_dead "$P"; then record_event ssh warn "sshgw 未响应 SIGTERM，改用 SIGKILL 强杀" "$P"; kill -9 "$P" 2>/dev/null; fi
  fi
  rm -f "$DATA/ssh.pid"
  echo "ok=1"; echo "running=0"
}
restart_gw() { stop_gw "重启指令停止" >/dev/null; start_gw "重启指令拉起"; }

status() {
  init_config
  RUN=0; P=$(gw_pid); gw_alive && RUN=1
  UP=0; RSS=0
  if [ "$RUN" = "1" ]; then
    ST=$(awk '{print $22}' "/proc/$P/stat" 2>/dev/null)
    HZ=100; BOOT=$(awk '/^btime/{print $2}' /proc/stat 2>/dev/null); NOW=$(date +%s)
    [ -n "$ST" ] && [ -n "$BOOT" ] && UP=$((NOW - BOOT - ST / HZ))
    [ "$UP" -lt 0 ] && UP=0
    RSS=$(gw_rss_kb)
  fi
  KEYS=0; [ -f "$DATA/authorized_keys" ] && KEYS=$(grep -c . "$DATA/authorized_keys" 2>/dev/null)
  echo "running=$RUN"
  if [ "$RUN" = "1" ] && ssh_listening; then echo "listening=1"; else echo "listening=0"; fi
  echo "pid=${P:-}"
  echo "enabled=$(getf enabled)"
  echo "autostart=$(getf autostart)"
  echo "port=$(getf port)"
  echo "password_enabled=$(getf password_enabled)"
  [ -s "$DATA/password_hash" ] && echo "password_set=1" || echo "password_set=0"
  echo "bind_all=$(getf bind_all)"
  echo "bfu_enabled=$(getf bfu_enabled)"
  echo "ce_available=$(getprop sys.user.0.ce_available 2>/dev/null)"
  echo "keys=${KEYS:-0}"
  echo "uptime=$UP"
  echo "rss_kb=${RSS:-0}"
  echo "lan_ip=$(lan_ip)"
  echo "device=$(settings get global device_name 2>/dev/null)"
  # 指纹不变，缓存落盘；host_key 更新后自动失效，避免每次刷新都 exec sshgw
  if [ -s "$DATA/host_fp" ] && [ ! "$DATA/host_key" -nt "$DATA/host_fp" ]; then
    echo "host_fp=$(cat "$DATA/host_fp")"
  else
    FP=$(SSH_GATEWAY_DATA="$DATA" "$BIN" fingerprint 2>/dev/null)
    [ -n "$FP" ] && printf '%s' "$FP" > "$DATA/host_fp" && chmod 600 "$DATA/host_fp" 2>/dev/null
    echo "host_fp=$FP"
  fi
  echo "log_auto_clean=$(log_auto_clean)"
  ts_status_fields
}

# ---- Tailscale ----
ts_pid() { cat "$TSDATA/run/tailscaled.pid" 2>/dev/null; }
ts_alive() { pid_is "$(ts_pid)" "tailscaled"; }
ts_cli() { "$MODDIR/bin/tailscale" "$@" 2>/dev/null; }
ts_init() {
  [ -f "$ROOT/ts_enabled" ] && [ -d "$TSDATA/run" ] && return
  mkdir -p "$TSDATA/state" "$TSDATA/run" "$ROOT/logs"
  chmod 700 "$ROOT" "$TSDATA" "$TSDATA/state" "$TSDATA/run" "$ROOT/logs" 2>/dev/null
  [ -f "$ROOT/ts_enabled" ] || echo 1 > "$ROOT/ts_enabled"
  [ -f "$ROOT/ts_autostart" ] || echo 1 > "$ROOT/ts_autostart"
  [ -f "$ROOT/taildrop_auto" ] || echo 1 > "$ROOT/taildrop_auto"
  chmod 600 "$ROOT/ts_enabled" "$ROOT/ts_autostart" "$ROOT/taildrop_auto" 2>/dev/null
}
ts_start_daemon() {
  ts_init
  if ts_alive; then echo "ok=1"; echo "ts_running=1"; return; fi
  TS_REASON=${1:-${TS_START_REASON:-手动/面板启动}}
  rm -f "$TSDATA/run/tailscaled.pid" "$TSDATA/run/tailscaled.sock"
  if [ -f "$ROOT/logs/tailscaled.log" ]; then
    SZ=$(wc -c < "$ROOT/logs/tailscaled.log" 2>/dev/null)
    [ "${SZ:-0}" -gt 524288 ] && { tail -c 262144 "$ROOT/logs/tailscaled.log" > "$ROOT/logs/.tmp" && mv "$ROOT/logs/.tmp" "$ROOT/logs/tailscaled.log"; }
  fi
  nohup "$MODDIR/bin/tailscaled" --tun=tailscale0 \
    --state="$TSDATA/state/tailscaled.state" --statedir="$TSDATA/state" \
    --socket="$TSDATA/run/tailscaled.sock" --no-logs-no-support \
    >> "$ROOT/logs/tailscaled.log" 2>&1 &
  echo $! > "$TSDATA/run/tailscaled.pid"
  migrate_cgroup "$(ts_pid)"
  N=0; while [ $N -lt 50 ]; do [ -S "$TSDATA/run/tailscaled.sock" ] && break; ts_alive || break; sleep 0.2 2>/dev/null || sleep 1; N=$((N+1)); done
  if ts_alive; then record_event ts start "$TS_REASON（$(caller_str)）" "$(ts_pid)"; echo "ok=1"; echo "ts_running=1";
  else record_event ts stop "启动失败，进程起来后随即退出（退出码未知，看上方 tailscaled 输出）" ""; echo "ok=0"; echo "ts_running=0"; fi
}
ts_stop_daemon() {
  P=$(ts_pid); TS_STOP_REASON=${1:-手动/面板停止}
  if pid_is "$P" "tailscaled"; then
    record_event ts stop "$TS_STOP_REASON（$(caller_str)）" "$P"
    kill "$P" 2>/dev/null
    if ! wait_dead "$P"; then record_event ts warn "tailscaled 未响应 SIGTERM，改用 SIGKILL 强杀" "$P"; kill -9 "$P" 2>/dev/null; fi
  fi
  rm -f "$TSDATA/run/tailscaled.pid"
  echo "ok=1"; echo "ts_running=0"
}
# TS 启动后台化：tailscale up 要等控制服务器/打洞，同步等会让面板卡十几秒；
# 后台跑、面板先放行，状态靠 refresh 真探活（BackendState）显示连接中/已连接。
ts_up_bg() {
  nohup sh -c 'sh /data/adb/modules/ts_ssh_gateway/ctl.sh ts-start >/dev/null 2>&1; timeout 60 /data/adb/modules/ts_ssh_gateway/bin/tailscale up --accept-dns=false --netfilter-mode=off >/dev/null 2>&1' >/dev/null 2>&1 &
}
ts_status_fields() {
  ts_init
  echo "ts_enabled=$(cat "$ROOT/ts_enabled" 2>/dev/null)"
  echo "ts_autostart=$(cat "$ROOT/ts_autostart" 2>/dev/null)"
  if ts_alive; then echo "ts_running=1"; else echo "ts_running=0"; fi
  # status --json 关键字段用 grep 提取，避免依赖 jq
  J=$(ts_cli status --json)
  # Self 在 Peer 之前，第一个 100.x 即本机尾网 IP，省一次 tailscale ip fork
  echo "ts_ip=$(printf '%s' "$J" | grep -o '"100\.[0-9]*\.[0-9]*\.[0-9]*"' | head -1 | tr -d '"')"
  echo "ts_backend=$(printf '%s' "$J" | grep -o '"BackendState": *"[^"]*"' | head -1 | sed 's/.*: *"//;s/"//')"
  echo "ts_hostname=$(printf '%s' "$J" | grep -o '"DNSName": *"[^"]*"' | head -1 | sed 's/.*: *"//;s/"//;s/\.$//')"
  echo "ts_peers_online=$(printf '%s' "$J" | grep -c '"Online": true')"
  echo "ts_auth_url=$(printf '%s' "$J" | grep -o '"AuthURL": *"[^"]*"' | head -1 | sed 's/.*: *"//;s/"//')"
}

# ---- 设备列表 / 网络设置 / Taildrop（对照 Shellscaled 补齐）----
peers_awk() {
  awk '
    function val(   v){ v=$0; sub(/^[^:]*: */,"",v); gsub(/",?$/,"",v); sub(/^"/,"",v); return v }
    function flush(){ if(name!="") print name "|" dns "|" ip "|" online "|" os "|" last "|" conn "|" exitopt "|" exitact }
    /^  "Peer": \{/ {inpeer=1; next}
    inpeer && /^    "nodekey:/ {flush(); name=dns=ip=os=last=conn=""; online=exitopt=exitact=0; next}
    inpeer && /^  \}/ {flush(); inpeer=0; next}
    inpeer && /^      "HostName":/ {name=val()}
    inpeer && /^      "DNSName":/ {dns=val(); sub(/\.$/,"",dns)}
    inpeer && /^      "OS":/ {os=val()}
    inpeer && /^      "TailscaleIPs":/ {wantip=1; next}
    inpeer && wantip && /^        "/ {ip=$0; gsub(/[ ",]/,"",ip); wantip=0}
    inpeer && /^      "CurAddr":/ {c=val(); if(c!="") conn="直连 " c}
    inpeer && /^      "Relay":/ {r=val(); if(conn=="" && r!="") conn="中继 " r}
    inpeer && /^      "LastSeen":/ {last=val()}
    inpeer && /^      "Online": true/ {online=1}
    inpeer && /^      "ExitNodeOption": true/ {exitopt=1}
    inpeer && /^      "ExitNode": true/ {exitact=1}
    END { if(inpeer) flush() }'
}
ts_peers() { ts_cli status --json | peers_awk; }
# 面板概览下方一次取齐：SSH 连接/失败/最近登录 + 流量 + 在线设备 + Serve，
# 只调一次 status --json 和一次 serve，避免首屏并发多个 ctl

# 当前连接快照（仿通用转发接入）：SSH/Serve 已建立连接数、对端、距上次收发毫秒
conns_all() {
  init_config; ts_init
  PORT=$(getf port)
  SPORTS=$(cat "$ROOT/serve_ports" 2>/dev/null)
  if [ -z "$SPORTS" ]; then
    SPORTS=$(ts_cli serve status 2>/dev/null | grep -o '127\.0\.0\.1:[0-9]*' | cut -d: -f2 | tr '\n' ',' )
    [ -n "$SPORTS" ] && printf '%s' "$SPORTS" > "$ROOT/serve_ports"
  fi
  # Serve 的 443 连接在 tailscaled 内部 netstack，内核 ss 看不到；
  # 内核里只有 tailscaled 拨后端 127.0.0.1:<映射端口> 的出站 socket（对端端口=映射端口，
  # 旧写法看本地端口是后端接受侧，后端没起/请求短时就永远测不到）。
  OUT=$(ss -tin state established 2>/dev/null | awk -v port="$PORT" -v sports="$SPORTS" '
    BEGIN{ n=split(sports,a,","); for(i=1;i<=n;i++) if(a[i]!="") sp[a[i]]=1; kind=""; sc=0; vc=0; si=-1; vi=-1; peers=""; srx=0; stx=0 }
    /lastsnd:/ {
      idle=-1
      if(match($0,/lastsnd:[0-9]+/)) idle=substr($0,RSTART+8,RLENGTH-8)+0
      if(match($0,/lastrcv:[0-9]+/)){ v=substr($0,RSTART+8,RLENGTH-8)+0; if(idle<0||v<idle) idle=v }
      if(kind=="ssh"){ if(idle>=0&&(si<0||idle<si)) si=idle;
        if(match($0,/bytes_received:[0-9]+/)) srx+=substr($0,RSTART+15,RLENGTH-15)+0;
        if(match($0,/bytes_acked:[0-9]+/)) stx+=substr($0,RSTART+12,RLENGTH-12)+0 }
      if(kind=="serve"&&idle>=0&&(vi<0||idle<vi)) vi=idle
      kind=""; next }
    NF>=4 && $3 ~ /:[0-9]+$/ {
      lp=$3; sub(/.*:/,"",lp); peer=$4; pp=peer; sub(/.*:/,"",pp); sub(/:[0-9]+$/,"",peer); gsub(/[\[\]]/,"",peer)
      if(lp==port){ kind="ssh"; sc++; if(index(","peers",",","peer",")==0) peers=(peers==""?peer:peers","peer) }
      else if((pp in sp) && peer ~ /127\.0\.0\.1$/){ kind="serve"; vc++ }
      else kind=""
      next }
    { kind="" }
    END{ nd=(peers==""?0:split(peers,pa,","));
         print "ssh_conns="sc; print "ssh_peers="peers; print "ssh_idle_ms="si;
         print "ssh_devs="nd; print "ssh_rx="srx; print "ssh_tx="stx;
         print "serve_conns="vc; print "serve_idle_ms="vi }')
  VC=$(printf '%s\n' "$OUT" | sed -n 's/^serve_conns=//p'); VI=$(printf '%s\n' "$OUT" | sed -n 's/^serve_idle_ms=//p')
  # 再看 tailscaled 日志最近一条 443 Accept（UTC 时间戳）：短请求/后端没起时
  # 没有已建立的后端 socket，靠它显示接入；120 秒内算接入/空闲存活，idle=距该次接入毫秒
  LAST=$(tail -c 262144 "$ROOT/logs/tailscaled.log" 2>/dev/null | grep -E 'Accept: TCP\{[^ ]+ > [^ ]+:443\}' | tail -1)
  SPEER=${LAST#*TCP{}; SPEER=${SPEER%% >*}; SPEER=${SPEER%:*}; SPEER=$(printf '%s' "$SPEER" | tr -d '[]')
  [ "$SPEER" = "$LAST" ] && SPEER=""
  SLAST=""
  if [ -n "$LAST" ]; then
    TS=$(printf '%s' "$LAST" | cut -c1-19 | tr '/' '-')
    EP=$($BB date -u -d "$TS" +%s 2>/dev/null)
    if [ -n "$EP" ]; then
      SLAST=$($BB date -d "@$EP" '+%Y-%m-%d %H:%M' 2>/dev/null)
      [ -n "$SLAST" ] || SLAST=$(date -d "@$EP" '+%Y-%m-%d %H:%M' 2>/dev/null)
      AGE=$(( $(date +%s) - EP )); [ "$AGE" -lt 0 ] && AGE=0
      if [ "$AGE" -le 120 ]; then
        [ "${VC:-0}" -lt 1 ] && VC=1
        AMS=$((AGE * 1000))
        if [ "${VI:--1}" -lt 0 ] || [ "$AMS" -lt "$VI" ]; then VI=$AMS; fi
      else
        SPEER=""
      fi
    fi
  fi
  printf '%s\n' "$OUT" | grep -v '^serve_'
  echo "serve_conns=${VC:-0}"
  echo "serve_peers=${SPEER:-}"
  echo "serve_idle_ms=${VI:--1}"
  echo "serve_last_access=${SLAST:-}"
}
# CPU/温度快查：只读 /proc /sys，不调 tailscale/ss/日志（实测纯读约0.06秒；
# 原来埋在 extra/stats 尾部，要等 ts status/serve/ss 全跑完约0.65~0.91秒才出）
cpu_all() {
  awk '/^some/{for(i=1;i<=NF;i++){if($i~/^avg10=/)a=substr($i,7);if($i~/^avg60=/)b=substr($i,7);if($i~/^avg300=/)c=substr($i,8)}}END{printf "sys_cpu_psi=%s\nsys_cpu_psi60=%s\nsys_cpu_psi300=%s\n",a,b,c}' /proc/pressure/cpu 2>/dev/null
  awk '{printf "sys_load1=%s\nsys_load5=%s\nsys_load15=%s\n",$1,$2,$3}' /proc/loadavg 2>/dev/null
  echo "sys_ncpu=$(grep -c ^processor /proc/cpuinfo 2>/dev/null)"
  FMAX=0; FSUM=0; FN=0
  for F in /sys/devices/system/cpu/cpu[0-9]*/cpufreq/scaling_cur_freq; do
    V=$(cat "$F" 2>/dev/null); case "$V" in ''|*[!0-9]*) continue;; esac
    FSUM=$((FSUM+V)); FN=$((FN+1)); [ "$V" -gt "$FMAX" ] && FMAX=$V
  done
  [ "$FN" -gt 0 ] && echo "sys_cpu_freq_avg_khz=$((FSUM/FN))" || echo "sys_cpu_freq_avg_khz="
  echo "sys_cpu_freq_peak_khz=$FMAX"
  echo "sys_cpu_freq_max_khz=$(cat /sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_max_freq 2>/dev/null)"
  echo "sys_cpu_governor=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null)"
  echo "sys_cpu_temp_c=$(cpu_temp_c)"
  echo "sys_bat_temp_c=$(bat_temp_c)"
  echo "sys_uptime_s=$(cut -d. -f1 /proc/uptime 2>/dev/null)"
}

# 点CPU压力圆环:各核心占用+频率+占用最高进程(/proc两次采样0.4秒差分,真实数据)
cpu_top() {
  S1=$(grep '^cpu[0-9]' /proc/stat); P1=$(awk '{print $1, $14+$15}' /proc/[0-9]*/stat 2>/dev/null)
  sleep 0.25
  S2=$(grep '^cpu[0-9]' /proc/stat)
  CORES=$(printf '%s\n--\n%s\n' "$S1" "$S2" | awk '/^--$/{n=1;next}{t=0;for(i=2;i<=NF;i++)t+=$i;idle=$5+$6;if(!n){T1[$1]=t;I1[$1]=idle;a+=t}else{dt=t-T1[$1];di=idle-I1[$1];b+=t;printf "core=%s|%.1f\n",substr($1,4),(dt>0?(dt-di)*100/dt:0)}}END{printf "tot=%d\n",b-a}')
  printf '%s\n' "$CORES"
  TOT=${CORES##*tot=}
  for F in /sys/devices/system/cpu/cpu[0-9]*/cpufreq/scaling_cur_freq; do
    C=${F%/cpufreq/*}; echo "freq=${C##*cpu}|$(cat "$F" 2>/dev/null)"
  done
  printf '%s\n' "$P1" > /tmp/.cpu_p1.$$
  TOP=$(awk -v tot="$TOT" 'NR==FNR{old[$1]=$2;next}($1 in old){d=$14+$15-old[$1];if(d>0&&tot>0){p=d*100/tot;if(p>100)p=100;n=$2;gsub(/[()]/,"",n);printf "proc=%s|%.1f|%s\n",n,p,$1}}' /tmp/.cpu_p1.$$ /proc/[0-9]*/stat 2>/dev/null | sort -t'|' -k2 -rn | head -8)
  [ -n "$TOP" ] && printf '%s\n' "$TOP"
  # 咱们自己的进程闲时0.25秒内增量常为0会被过滤,固定补显(真实百分比,没跑则不显)
  for N in sshgw tailscaled; do
    case "$TOP" in "proc=$N|"*|*"
proc=$N|"*) continue;; esac
    awk -v tot="$TOT" -v want="$N" 'NR==FNR{old[$1]=$2;next}{n=$2;gsub(/[()]/,"",n);if(n==want&&($1 in old)){d=$14+$15-old[$1];if(d<0)d=0;if(d>=best){best=d;pid=$1}}}END{if(pid!=""){p=(tot>0?best*100/tot:0);if(p>100)p=100;printf "proc=%s|%.1f|%s\n",want,p,pid}}' /tmp/.cpu_p1.$$ /proc/[0-9]*/stat 2>/dev/null
  done
  rm -f /tmp/.cpu_p1.$$
}

# 最近两次认证失败原因（真实日志：Go版 auth fail pubkey/password，dropbear Bad password/不存在用户）
auth_reasons() {
  awk '
    function when(   t){ t=substr($0,1,19); if(t ~ /^[0-9]{4}\//) return t;
      if($0 ~ /[A-Z][a-z]{2} [0-9 ]{2} [0-9:]{8}/){ match($0,/[A-Z][a-z]{2} [0-9 ]{2} [0-9:]{8}/); return substr($0,RSTART,12) } return "" }
    /auth fail pubkey/ { r2=r1; r1=when()" 公钥未授权" }
    /auth fail password/ { r2=r1; r1=when()" 密码错误" }
    /Bad password attempt/ { r2=r1; r1=when()" 密码错误" }
    /nonexistent user|unknown user|invalid user/ { r2=r1; r1=when()" 用户不对" }
    END{ printf "ssh_auth_r1=%s\nssh_auth_r2=%s\n", r1, r2 }' "$DATA/logs/ssh.log" 2>/dev/null
}
extra_all() {
  init_config; ts_init
  PORT=$(getf port)
  conns_all
  df -k /data 2>/dev/null | awk 'NR==2{printf "sys_store_pct=%s\nsys_store_avail_gb=%.0f\nsys_store_total_gb=%.0f\n", $5, $4/1048576, $2/1048576}'
  cpu_all
  awk '/auth fail|Bad password attempt|nonexistent user/ {f++}
       /auth ok (pubkey|password)/ {meth[$NF]=$5}
       / login root from / {l=substr($0,1,16); ip=$6; sub(/:[0-9]+$/,"",ip);
         lr2=lr1; lr1=$1" "$2"|"ip"|"meth[$6]}
       END{printf "ssh_auth_fail=%d\nssh_last_login=%s\nssh_login_r1=%s\nssh_login_r2=%s\n", f, l, lr1, lr2}' "$DATA/logs/ssh.log" 2>/dev/null
  auth_reasons
  J=$(ts_cli status --json)
  printf '%s' "$J" | awk '/"RxBytes":/{gsub(/[^0-9]/,"",$2);rx+=$2} /"TxBytes":/{gsub(/[^0-9]/,"",$2);tx+=$2}
       END{printf "ts_rx=%d\nts_tx=%d\n", rx, tx}'
  echo "[peers]"
  printf '%s' "$J" | peers_awk
  echo "[serve]"
  SV=$(ts_cli serve status 2>/dev/null); printf '%s\n' "$SV"
  printf '%s' "$SV" | grep -o '127\.0\.0\.1:[0-9]*' | cut -d: -f2 | tr '\n' ',' > "$ROOT/serve_ports"
}
ts_prefs() {
  ts_init
  P=$(ts_cli debug prefs)
  getb() { printf '%s' "$P" | grep -o "\"$1\": *[a-z]*" | head -1 | sed 's/.*: *//'; }
  [ "$(getb RouteAll)" = "true" ] && echo "accept_routes=1" || echo "accept_routes=0"
  [ "$(getb ShieldsUp)" = "true" ] && echo "shields_up=1" || echo "shields_up=0"
  [ "$(getb CorpDNS)" = "true" ] && echo "accept_dns=1" || echo "accept_dns=0"
  [ "$(getb ExitNodeAllowLANAccess)" = "true" ] && echo "exit_allow_lan=1" || echo "exit_allow_lan=0"
  echo "exit_node_ip=$(printf '%s' "$P" | grep -o '"ExitNodeIP": *"[^"]*"' | head -1 | sed 's/.*: *"//;s/"//')"
  ROUTES=$(printf '%s' "$P" | sed -n '/"AdvertiseRoutes": \[/,/\]/p' | grep -o '"[0-9][^"]*"' | tr -d '"' | tr '\n' ',' | sed 's/,$//')
  echo "advertise_routes=$ROUTES"
  case ",$ROUTES," in *,0.0.0.0/0,*) echo "advertise_exit=1";; *) echo "advertise_exit=0";; esac
  echo "taildrop_auto=$(cat "$ROOT/taildrop_auto" 2>/dev/null)"
  echo "ts_version=$(ts_cli version 2>/dev/null | head -1)"
}
ts_file_recv() {
  mkdir -p /sdcard/Download 2>/dev/null
  OUT=$(timeout 30 "$MODDIR/bin/tailscale" file get --conflict=rename /sdcard/Download 2>&1)
  RC=$?
  echo "ok=$([ $RC -eq 0 ] && echo 1 || echo 0)"
  printf '%s\n' "$OUT" | tail -5
}

# KSU 模块列表介绍（module.prop description）动态状态：红绿灯 + SSH 端口(打码) + TS + BFU
# 守护每 15 秒调一次，只在内容变化时才写文件，避免反复刷盘/列表抖动
rss_mb() { # $1=pid，输出整数 MB，取不到输出空
  KB=$(awk '/^VmRSS/{print $2}' "/proc/$1/status" 2>/dev/null)
  [ -n "$KB" ] && echo "$(( (KB + 512) / 1024 ))"
}

# 守护巡检：进程消失/pid 变化/落入 KSU 组被冻结风险，都记原因。update-desc 每轮调用。
watch_one() { # $1=ssh|ts $2=当前pid(空=不在) $3=开关文件值
  WF="$ROOT/watch_$1"
  PREV=$(cat "$WF" 2>/dev/null); PPID_=$(printf '%s' "$PREV" | cut -d'|' -f1); PCG=$(printf '%s' "$PREV" | cut -d'|' -f2-)
  if [ -n "$2" ]; then
    CG=$(cg_of "$2")
    if [ "$PPID_" != "$2" ]; then
      # pid 变了：旧进程没了（若 ctl 停止时已记过同一 pid 就不重复记）
      if [ -n "$PPID_" ] && [ "$PPID_" != "$PREV" ]; then
        SP=$(sed -n 's/^stop_pid=//p' "$ROOT/last_event_$1" 2>/dev/null)
        SR=$(sed -n 's/^stop_reason=//p' "$ROOT/last_event_$1" 2>/dev/null)
        case "$SR" in *重启指令*|*开关*) SP="$PPID_";; esac
        if [ "$SP" != "$PPID_" ]; then
          if [ "$3" != "1" ]; then R="开关已关闭，进程随之停止（守护巡检发现）"
          else R="进程消失后已被重新拉起（非开关关闭；退出码未知，可能崩溃/被系统杀/被信号杀；旧落点=$PCG）"; fi
          record_event "$1" stop "$R" ""
          # record_event 用当前时间，旧 pid 单独补记到状态文件防重复
          sed -i "s/^stop_pid=.*/stop_pid=$PPID_/" "$ROOT/last_event_$1" 2>/dev/null
        fi
      fi
      echo "$2|$CG" > "$WF"
    fi
    case "$CG" in KSU组*)
      migrate_cgroup "$2"
      WP=$(sed -n 's/^warn_pid=//p' "$ROOT/last_event_$1" 2>/dev/null)
      if [ "$WP" != "$2" ]; then
        record_event "$1" warn "进程落在 KSU 组，切后台/锁屏会被系统冻结导致断连；建议经守护重启回到系统组" "$2"
        echo "warn_pid=$2" >> "$ROOT/last_event_$1" 2>/dev/null
      fi ;;
    esac
    # 冻结实测：cgroup.events frozen=1
    CGP=$(sed -n 's/^0:://p' "/proc/$2/cgroup" 2>/dev/null | head -1)
    if [ -n "$CGP" ] && grep -q '^frozen 1' "/sys/fs/cgroup$CGP/cgroup.events" 2>/dev/null; then
      FP=$(sed -n 's/^frozen_pid=//p' "$ROOT/last_event_$1" 2>/dev/null)
      if [ "$FP" != "$2" ]; then
        record_event "$1" warn "进程当前被系统 freezer 冻结（cgroup frozen=1），这就是断连原因" "$2"
        echo "frozen_pid=$2" >> "$ROOT/last_event_$1" 2>/dev/null
      fi
    fi
  else
    if [ -n "$PPID_" ]; then
      SP=$(sed -n 's/^stop_pid=//p' "$ROOT/last_event_$1" 2>/dev/null)
      if [ "$SP" != "$PPID_" ]; then
        if [ "$3" != "1" ]; then R="开关已关闭，进程随之停止（守护巡检发现）"
        else R="进程消失且尚未被拉起（非开关关闭；退出码未知，可能崩溃/被系统杀/被信号杀；旧落点=$PCG）"; fi
        record_event "$1" stop "$R" ""
        sed -i "s/^stop_pid=.*/stop_pid=$PPID_/" "$ROOT/last_event_$1" 2>/dev/null
      fi
      : > "$WF"
    fi
  fi
}
watch_events() {
  SP=""; gw_alive && SP=$(gw_pid)
  watch_one ssh "$SP" "$(getf enabled)"
  TP=""; ts_alive && TP=$(ts_pid)
  watch_one ts "$TP" "$(cat "$ROOT/ts_enabled" 2>/dev/null)"
}
update_desc() {
  init_config; ts_init; rotate_logs; watch_events
  PORT=$(getf port); [ -n "$PORT" ] || PORT=2222
  # 端口打码：只留首位，如 2222 -> 2***
  MPORT=$(printf '%s' "$PORT" | sed 's/^\(.\).*/\1***/')
  if gw_alive; then SSH_MB=$(( ($(gw_rss_kb) + 512) / 1024 )); SSH_T="🟢SSH $MPORT${SSH_MB:+ ${SSH_MB}MB}"
  elif [ "$(getf enabled)" = "1" ]; then SSH_T="🔴SSH 停止"
  else SSH_T="🔴SSH 关"; fi
  SERVE_L="🔴"
  if ts_alive; then
    J=$(timeout 3 "$MODDIR/bin/tailscale" status --json 2>/dev/null)
    BE=$(printf '%s' "$J" | grep -o '"BackendState": *"[^"]*"' | head -1 | sed 's/.*: *"//;s/"//')
    IP=$(printf '%s' "$J" | grep -o '"100\.[0-9]*\.[0-9]*\.[0-9]*"' | head -1 | tr -d '"')
    # IP 打码：100.64.1.2 -> 100.***.***.12
    MIP=$(printf '%s' "$IP" | sed -E 's/^([0-9]+)\.[0-9]+\.[0-9]+\.([0-9]+)$/\1.***.***.\2/')
    [ "$MIP" = "$IP" ] && [ -n "$IP" ] && MIP="***"
    TS_MB=$(rss_mb "$(ts_pid)")
    if [ "$BE" = "Running" ]; then
      TS_T="🟢TS${MIP:+ $MIP}${TS_MB:+ ${TS_MB}MB}"
      # Serve 灯：尾网 Running 且有 proxy 映射才绿；Running 但无映射黄
      if timeout 3 "$MODDIR/bin/tailscale" serve status 2>/dev/null | grep -q 'proxy '; then SERVE_L="🟢"; else SERVE_L="🟡"; fi
    else TS_T="🟡TS 连接中${TS_MB:+ ${TS_MB}MB}"; SERVE_L="🟡"; fi
  elif [ "$(cat "$ROOT/ts_enabled" 2>/dev/null)" = "1" ]; then TS_T="🔴TS 停止"
  else TS_T="🔴TS 关"; fi
  if [ "$(getf bfu_enabled)" = "0" ]; then BFU_T="🔴BFU  Disable"
  else BFU_T="🟢BFU  Enable"; fi
  # 运行时间：以守护进程为准，取不到退回 sshgw/tailscaled 中较长者
  DP=$(cat "$ROOT/daemon.lock/pid" 2>/dev/null)
  if pid_is "$DP" "ts_ssh_gateway/service.sh"; then UP=$(proc_uptime "$DP"); else UP=0; fi
  if [ "${UP:-0}" = "0" ]; then
    U1=$(proc_uptime "$(gw_pid)"); U2=$(proc_uptime "$(ts_pid)")
    UP=$U1; [ "${U2:-0}" -gt "${UP:-0}" ] && UP=$U2
  fi
  if [ "${UP:-0}" -ge 86400 ]; then UP_T="$((UP/86400))d$((UP%86400/3600))h$((UP%3600/60))m"
  elif [ "${UP:-0}" -ge 3600 ]; then UP_T="$((UP/3600))h$((UP%3600/60))m"
  elif [ "${UP:-0}" -ge 60 ]; then UP_T="$((UP/60))m"
  else UP_T="${UP:-0}s"; fi
  # 两行显示（\n 为 KSU 列表多行介绍写法）：上行 SSH/TS 带内存，下行 BFU 开关 + Serve 灯+运行时间
  # Serve 与上方 TS 对齐：BFU 段后补全角空格（宽度≈1em，不受比例字体空格窄影响），
  # 补量按 SSH 段与 BFU 段的字符数差估算（emoji 按 2 字符宽计）
  # 按 Roboto 比例字体实际字宽（千分 em）算两段宽度差，再用全角/窄/发丝空格凑齐，
  # 使上下两个 · 竖直对齐（旧版按字符数估算，下行点偏左约 0.27em）
  str_w() { printf '%s' "$1" | sed 's/🟢//g;s/🔴//g;s/🟡//g' | awk 'BEGIN{
    w[" "]=278;w["*"]=389;w["."]=278;w["-"]=333;
    for(d=0;d<=9;d++)w[d]=556;
    split("a556 b556 c500 d556 e556 f278 g556 h556 i278 j278 k500 l222 m889 n556 o556 p556 q556 r333 s500 t278 u556 v500 w778 x500 y500 z500",a," ");
    for(i in a){c=substr(a[i],1,1);w[c]=substr(a[i],2)}
    split("S667 H722 B667 F611 U722 E611 D722 M889 W944 T611 C722 G778 I278 J500 K667 L556 N722 O778 P667 Q778 R722 V667 X667 Y667 Z611",a," ");
    for(i in a){c=substr(a[i],1,1);w[c]=substr(a[i],2)}
  }{s=0;for(i=1;i<=length($0);i++){c=substr($0,i,1);s+=(c in w)?w[c]:556}print s}'; }
  DIFF=$(( $(str_w "$SSH_T") - $(str_w "$BFU_T") )); [ "$DIFF" -lt 0 ] && DIFF=0
  PAD=""
  while [ "$DIFF" -ge 900 ]; do PAD="$PAD　"; DIFF=$((DIFF - 1000)); done
  while [ "$DIFF" -ge 150 ]; do PAD="$PAD "; DIFF=$((DIFF - 200)); done
  while [ "$DIFF" -ge 30 ]; do PAD="$PAD "; DIFF=$((DIFF - 42)); done
  DESC="$SSH_T · $TS_T\n$BFU_T$PAD · ${SERVE_L}Conn $UP_T"
  for PROP in "$MODDIR/module.prop" "/data/adb/modules_update/ts_ssh_gateway/module.prop"; do
    [ -f "$PROP" ] || continue
    CUR=$(grep -a '^description=' "$PROP" 2>/dev/null | head -1 | cut -d= -f2-)
    [ "$CUR" = "$DESC" ] && continue
    TMP="$PROP.tmp.$$"
    # printf 写字面 \n（mksh echo 会把 \n 展开成真换行）；顺带清掉旧版真换行留下的第二行残行
    grep -a -v '^description=' "$PROP" 2>/dev/null | grep -v '^🟢BFU ' | grep -v '^🔴BFU ' | grep -v '^Serve · ' | grep -v '^Serve [0-9]' > "$TMP" 2>/dev/null
    printf 'description=%s\n' "$DESC" >> "$TMP"
    chmod 644 "$TMP" 2>/dev/null
    mv "$TMP" "$PROP" 2>/dev/null
  done
  printf 'description=%s\n' "$DESC"
}

proc_uptime() { # $1=pid
  ST=$(awk '{print $22}' "/proc/$1/stat" 2>/dev/null); BOOT=$(awk '/^btime/{print $2}' /proc/stat 2>/dev/null); NOW=$(date +%s)
  if [ -n "$ST" ] && [ -n "$BOOT" ]; then U=$((NOW-BOOT-ST/100)); [ "$U" -lt 0 ] && U=0; echo "$U"; else echo 0; fi
}
stats_all() {
  init_config; ts_init
  PORT=$(getf port)
  echo "ssh_uptime=$(proc_uptime "$(gw_pid)")"
  echo "ssh_rss_kb=$(gw_rss_kb)"
  echo "ssh_conns=$(ss -tn state established 2>/dev/null | awk -v p=":$PORT" '$3 ~ p"$" {n++} END{print n+0}')"
  awk '/ login root / {n++; l=substr($0,1,16)} /auth fail|Bad password attempt|nonexistent user/ {f++}
       END{printf "ssh_logins=%d\nssh_auth_fail=%d\nssh_last_login=%s\n", n, f, l}' "$DATA/logs/ssh.log" 2>/dev/null
  echo "ssh_keys=$(grep -c . "$DATA/authorized_keys" 2>/dev/null)"
  echo "ts_uptime=$(proc_uptime "$(ts_pid)")"
  echo "ts_rss_kb=$(awk '/^VmRSS/{print $2}' "/proc/$(ts_pid)/status" 2>/dev/null)"
  J=$(ts_cli status --json)
  echo "ts_peers_total=$(printf '%s' "$J" | grep -c '"HostName":')"
  echo "ts_peers_online=$(printf '%s' "$J" | grep -c '"Online": true')"
  printf '%s' "$J" | awk '/"RxBytes":/{gsub(/[^0-9]/,"",$2);rx+=$2} /"TxBytes":/{gsub(/[^0-9]/,"",$2);tx+=$2}
       END{printf "ts_rx=%d\nts_tx=%d\n", rx, tx}' 
  for SVC in ssh ts; do
    for K in stop_time stop_reason start_time start_reason; do
      echo "${SVC}_last_${K}=$(sed -n "s/^${K}=//p" "$ROOT/last_event_$SVC" 2>/dev/null | head -1)"
    done
  done
  echo "ts_serve=$(ts_cli serve status 2>/dev/null | grep -c 'proxy http')"
  echo "ts_version=$(ts_cli version 2>/dev/null | head -1)"
  df -k /data 2>/dev/null | awk 'NR==2{printf "sys_store_pct=%s\nsys_store_avail_gb=%.0f\n", $5, $4/1048576}'
  cpu_all
}

case "$1" in
  init) init_config; ts_init; SSH_GATEWAY_DATA="$DATA" "$BIN" fingerprint >/dev/null 2>&1; echo "ok=1" ;;
  update-desc) update_desc ;;
  start) echo 1 > "$DATA/enabled"; start_gw ;;
  stop) echo 0 > "$DATA/enabled"; stop_gw ;;
  restart) restart_gw ;;
  status) status ;;
  set-enabled)
    case "$2" in 0|1) ;; *) echo "ok=0"; exit 1;; esac
    echo "$2" > "$DATA/enabled"; chmod 600 "$DATA/enabled"
    if [ "$2" = "1" ]; then start_gw "SSH开关打开"; else stop_gw "SSH开关被关闭"; fi ;;
  set-autostart)
    case "$2" in 0|1) ;; *) echo "ok=0"; exit 1;; esac
    echo "$2" > "$DATA/autostart"; chmod 600 "$DATA/autostart"; echo "ok=1" ;;
  set-port)
    case "$2" in ''|*[!0-9]*) echo "ok=0"; exit 1;; esac
    if [ "$2" -lt 1024 ] || [ "$2" -gt 65535 ]; then echo "ok=0"; exit 1; fi
    echo "$2" > "$DATA/port"; chmod 600 "$DATA/port"
    logmsg "port set $2"
    if [ "$(getf enabled)" = "1" ]; then restart_gw; else echo "ok=1"; fi
    echo "port=$2" ;;
  set-password-enabled)
    case "$2" in 0|1) ;; *) echo "ok=0"; exit 1;; esac
    if [ "$2" = "1" ] && [ ! -s "$DATA/password_hash" ]; then echo "ok=0"; echo "err=nopassword"; exit 1; fi
    echo "$2" > "$DATA/password_enabled"; chmod 600 "$DATA/password_enabled"
    logmsg "password_enabled=$2"
    echo "ok=1" ;;
  set-bind-all)
    case "$2" in 0|1) ;; *) echo "ok=0"; exit 1;; esac
    echo "$2" > "$DATA/bind_all"; chmod 600 "$DATA/bind_all"
    logmsg "bind_all=$2"
    if [ "$(getf enabled)" = "1" ]; then restart_gw; else echo "ok=1"; fi ;;
  set-bfu-enabled)
    case "$2" in 0|1) ;; *) echo "ok=0"; exit 1;; esac
    echo "$2" > "$DATA/bfu_enabled"; chmod 600 "$DATA/bfu_enabled"
    logmsg "bfu_enabled=$2 (next reboot)"
    echo "ok=1" ;;
  set-password-b64)
    # 密码以 base64 传入（面板 exec 限制），解码后只存加盐哈希，不落明文
    PW=$(b64d "$2")
    if [ "${#PW}" -lt 6 ]; then echo "ok=0"; echo "err=short"; exit 1; fi
    printf '%s' "$PW" | SSH_GATEWAY_DATA="$DATA" "$BIN" hashpw > "$DATA/password_hash.tmp.$$" \
      && mv "$DATA/password_hash.tmp.$$" "$DATA/password_hash" && chmod 600 "$DATA/password_hash" \
      && { logmsg "password updated"; echo "ok=1"; } || echo "ok=0" ;;
  add-key-b64)
    if [ ! -x "$BIN" ]; then echo "ok=0"; echo "err=binfail"; exit 1; fi
    KEY=$(b64d "$2")
    # checkkey 容错归一化（去围栏/零宽/折行拼接）并输出规范单行，存这一行
    NORM=$(printf '%s' "$KEY" | SSH_GATEWAY_DATA="$DATA" "$BIN" checkkey 2>/dev/null)
    case "$NORM" in ssh-*|ecdsa-*|sk-*) ;; *) echo "ok=0"; echo "err=badkey"; exit 1;; esac
    FP=$(printf '%s' "$NORM" | SSH_GATEWAY_DATA="$DATA" "$BIN" keyinfo | cut -d'|' -f1)
    if SSH_GATEWAY_DATA="$DATA" "$BIN" keyinfo < "$DATA/authorized_keys" 2>/dev/null | cut -d'|' -f1 | grep -qx "$FP"; then
      echo "ok=1"; echo "dup=1"; exit 0
    fi
    printf '%s\n' "$NORM" >> "$DATA/authorized_keys"; chmod 600 "$DATA/authorized_keys"
    logmsg "key added $FP"
    echo "ok=1" ;;
  del-key)
    # $2 = 指纹（SHA256:...），按行重写
    TMP="$DATA/authorized_keys.tmp.$$"; : > "$TMP"
    while IFS= read -r LINE || [ -n "$LINE" ]; do
      [ -z "$LINE" ] && continue
      FP=$(printf '%s' "$LINE" | SSH_GATEWAY_DATA="$DATA" "$BIN" keyinfo | cut -d'|' -f1)
      [ "$FP" = "$2" ] || printf '%s\n' "$LINE" >> "$TMP"
    done < "$DATA/authorized_keys"
    mv "$TMP" "$DATA/authorized_keys"; chmod 600 "$DATA/authorized_keys"
    logmsg "key deleted $2"
    echo "ok=1" ;;
  list-keys)
    SSH_GATEWAY_DATA="$DATA" "$BIN" keyinfo < "$DATA/authorized_keys" 2>/dev/null ;;
  logs)
    tail -n 200 "$DATA/logs/ssh.log" 2>/dev/null ;;
  logs-clear)
    : > "$DATA/logs/ssh.log" 2>/dev/null && echo "ok=1" || echo "ok=0" ;;
  toggle-log-auto-clean)
    if [ "$(log_auto_clean)" = "1" ]; then V=0; else V=1; fi
    printf '%s\n' "$V" > "$ROOT/log_auto_clean" && chmod 600 "$ROOT/log_auto_clean" 2>/dev/null
    [ "$V" = "1" ] && rotate_logs
    echo "ok=1"; echo "log_auto_clean=$V" ;;
  ts-start) echo 1 > "$ROOT/ts_enabled"; ts_start_daemon ;;
  ts-stop) echo 0 > "$ROOT/ts_enabled"; timeout 5 "$MODDIR/bin/tailscale" down >/dev/null 2>&1; ts_stop_daemon ;;
  ts-restart)
    echo 1 > "$ROOT/ts_enabled"
    nohup sh -c 'sh /data/adb/modules/ts_ssh_gateway/ctl.sh ts-restart-sync >/dev/null 2>&1' >/dev/null 2>&1 &
    echo "ok=1"; echo "pending=1" ;;
  ts-restart-sync)
    ts_stop_daemon "重启指令停止" >/dev/null; ts_start_daemon "重启指令拉起" >/dev/null
    timeout 60 "$MODDIR/bin/tailscale" up --accept-dns=false --netfilter-mode=off >/dev/null 2>&1
    echo "ok=1" ;;
  ts-up)
    echo 1 > "$ROOT/ts_enabled"
    ts_up_bg
    echo "ok=1"; echo "pending=1" ;;
  ts-down) record_event ts warn "执行 tailscale down（尾网断开，tailscaled 进程不停）" "$(ts_pid)"; ts_cli down >/dev/null 2>&1; echo "ok=1" ;;
  set-ts-enabled)
    case "$2" in 0|1) ;; *) echo "ok=0"; exit 1;; esac
    ts_init; echo "$2" > "$ROOT/ts_enabled"; chmod 600 "$ROOT/ts_enabled"
    if [ "$2" = "1" ]; then ts_up_bg; echo "ok=1"; echo "pending=1"; else timeout 5 "$MODDIR/bin/tailscale" down >/dev/null 2>&1; ts_stop_daemon "TS开关被关闭"; fi ;;
  set-ts-autostart)
    case "$2" in 0|1) ;; *) echo "ok=0"; exit 1;; esac
    ts_init; echo "$2" > "$ROOT/ts_autostart"; chmod 600 "$ROOT/ts_autostart"; echo "ok=1" ;;
  ts-login-authkey-b64)
    KEY=$(b64d "$2")
    [ -n "$KEY" ] || { echo "ok=0"; exit 1; }
    ts_alive || ts_start_daemon >/dev/null
    if ts_cli up --accept-dns=false --netfilter-mode=off --authkey="$KEY" >/dev/null 2>&1; then echo "ok=1"; else echo "ok=0"; fi ;;
  stats) stats_all ;;
  cpu) cpu_all ;;
  cpu-top) cpu_top ;;
  ts-peers) ts_peers ;;
  extra) extra_all ;;
  conns) conns_all ;;
  ts-prefs) ts_prefs ;;
  ts-set)
    case "$2" in accept-routes|shields-up|accept-dns|exit-node-allow-lan-access|advertise-exit-node) ;; *) echo "ok=0"; exit 1;; esac
    case "$3" in 0|1) ;; *) echo "ok=0"; exit 1;; esac
    if ts_cli set --"$2"=$([ "$3" = "1" ] && echo true || echo false) >/dev/null 2>&1; then echo "ok=1"; else echo "ok=0"; fi ;;
  ts-set-exit)
    case "$2" in none) V="" ;; *[!0-9a-zA-Z.:-]*) echo "ok=0"; exit 1;; *) V="$2";; esac
    if ts_cli set --exit-node="$V" >/dev/null 2>&1; then echo "ok=1"; else echo "ok=0"; fi ;;
  ts-set-routes-b64)
    R=$(b64d "$2")
    case "$R" in *[!0-9a-fA-F:.,/]*) echo "ok=0"; echo "err=badroutes"; exit 1;; esac
    if ts_cli set --advertise-routes="$R" >/dev/null 2>&1; then echo "ok=1"; else echo "ok=0"; fi ;;
  ts-netcheck) timeout 30 "$MODDIR/bin/tailscale" netcheck 2>&1 | head -40 ;;
  ts-files-b64)
    D=$(b64d "$2"); [ -n "$D" ] || D=/sdcard/Download
    case "$D" in /sdcard|/sdcard/*) ;; *) echo "err=badpath"; exit 1;; esac
    case "$D" in *..*) echo "err=badpath"; exit 1;; esac
    [ -d "$D" ] || { echo "err=nodir"; exit 1; }
    ls -A "$D" 2>/dev/null | head -200 | while IFS= read -r N; do
      if [ -d "$D/$N" ]; then echo "d|$N|"
      else echo "f|$N|$(wc -c < "$D/$N" 2>/dev/null)"; fi
    done ;;
  ts-file-send-b64)
    case "$2" in *[!0-9a-zA-Z.:-]*) echo "ok=0"; exit 1;; esac
    F=$(b64d "$3")
    case "$F" in /sdcard/*) ;; *) echo "ok=0"; echo "err=badpath"; exit 1;; esac
    case "$F" in *..*) echo "ok=0"; exit 1;; esac
    [ -f "$F" ] || { echo "ok=0"; echo "err=nofile"; exit 1; }
    OUT=$(timeout 110 "$MODDIR/bin/tailscale" file cp "$F" "$2:" 2>&1); RC=$?
    echo "ok=$([ $RC -eq 0 ] && echo 1 || echo 0)"
    printf '%s\n' "$OUT" | tail -3 ;;
  ts-file-recv) ts_file_recv ;;
  set-taildrop-auto)
    case "$2" in 0|1) ;; *) echo "ok=0"; exit 1;; esac
    ts_init; echo "$2" > "$ROOT/taildrop_auto"; chmod 600 "$ROOT/taildrop_auto"; echo "ok=1"
    [ "$2" = "1" ] && ts_file_recv ;;
  ts-serve)
    ts_cli serve status 2>/dev/null ;;
  ts-logs)
    tail -n 200 "$ROOT/logs/tailscaled.log" 2>/dev/null ;;
  events)
    tail -n 200 "$ROOT/logs/events.log" 2>/dev/null ;;
  ts-logs-clear)
    : > "$ROOT/logs/tailscaled.log" 2>/dev/null && echo "ok=1" || echo "ok=0" ;;
  *) echo "ok=0"; echo "err=unknown"; exit 1 ;;
esac

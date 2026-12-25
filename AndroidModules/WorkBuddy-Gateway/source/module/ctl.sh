#!/system/bin/sh
# WorkBuddy 网关控制：start/stop/restart/status/stats/set-enabled/set-autostart/set-port/set-host/logs/apikey/init
MODDIR=/data/adb/modules/workbuddy_gateway
DATA=/data/adb/workbuddy_gateway
BIN=$MODDIR/bin/wb2api
BB=/data/adb/ksu/bin/busybox
mkdir -p "$DATA/auths" "$DATA/data" "$DATA/logs"
chmod 700 "$DATA" "$DATA/auths" "$DATA/data" "$DATA/logs" 2>/dev/null

init_config() {
  if [ ! -f "$DATA/config.json" ]; then
    KEY=$($BB hexdump -n 24 -e '1/1 "%02x"' /dev/urandom 2>/dev/null)
    [ -n "$KEY" ] || KEY=$(cat /proc/sys/kernel/random/uuid | tr -d -)
    cat > "$DATA/config.json" <<EOF
{
  "listen": "127.0.0.1:7863",
  "api_key": "wb-$KEY",
  "state_file": "$DATA/data/state.json",
  "auth_dir": "$DATA/auths",
  "dns_servers": ["223.5.5.5", "119.29.29.29"],
  "panel": { "path": "/panel" },
  "update": { "auto_enabled": false },
  "logging": {
    "request_archive_enabled": true,
    "request_retention_days": 7,
    "request_archive_max_mb": 50,
    "panel_log_enabled": true,
    "panel_log_retention_days": 7,
    "panel_log_max_mb": 20
  }
}
EOF
    chmod 600 "$DATA/config.json"
  fi
  [ -f "$DATA/enabled" ] || echo 1 > "$DATA/enabled"
  [ -f "$DATA/autostart" ] || echo 1 > "$DATA/autostart"
  chmod 600 "$DATA/enabled" "$DATA/autostart" 2>/dev/null
}

pid_alive() { [ -n "$1" ] && [ -d "/proc/$1" ]; }
# PID 会被系统复用:只认命令行对得上的进程,防误判运行/误杀无关进程
pid_is() { pid_alive "$1" && tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null | grep -q "$2"; }
wb_alive() { pid_is "$1" "wb2api"; }
fwd_alive() { pid_is "$1" "fwd.sh"; }
wait_dead() { N=0; while pid_alive "$1" && [ $N -lt 25 ]; do sleep 0.2 2>/dev/null || sleep 1; N=$((N+1)); done; ! pid_alive "$1"; }
wb_pid() { cat "$DATA/wb.pid" 2>/dev/null; }
fwd_pid() { cat "$DATA/fwd.pid" 2>/dev/null; }
# TS CLI:优先新合并模块,旧 Shellscaled 只在新模块不存在时兜底(旧 socket 已停,调用会等约2秒失败)
ts_bin() { if [ -x /data/adb/modules/ts_ssh_gateway/bin/tailscale ]; then echo /data/adb/modules/ts_ssh_gateway/bin/tailscale; elif [ -x /data/adb/modules/shellscaled/bin/tailscale ]; then echo /data/adb/modules/shellscaled/bin/tailscale; fi; }
ts_ip() { TS=$(ts_bin); [ -n "$TS" ] || return 0; "$TS" ip -4 2>/dev/null | head -1; }
ts_dns() { # 本机尾网域名（面板拼 HTTPS 接口地址用），缓存 5 分钟免频繁 fork
  CACHE="$DATA/ts_dns"; NOW=$(date +%s); MT=$(stat -c %Y "$CACHE" 2>/dev/null || echo 0)
  if [ -f "$CACHE" ] && [ $((NOW - MT)) -lt 300 ]; then cat "$CACHE"; return 0; fi
  TS=$(ts_bin); [ -n "$TS" ] || return 0
  DNS=$("$TS" status --json 2>/dev/null | sed -n 's/.*"DNSName":[[:space:]]*"\([^"]*\)".*/\1/p' | head -1 | sed 's/\.$//')
  case "$DNS" in ''|*[!A-Za-z0-9.-]*) return 0;; esac
  printf '%s' "$DNS" > "$CACHE"; chmod 600 "$CACHE" 2>/dev/null; printf '%s' "$DNS"
}
lan_ip() { # 优先 wlan/eth 真局域网地址，排除尾网与透明代理假地址段
  ip -4 -o addr show scope global 2>/dev/null | awk '$2 ~ /^(wlan|eth|ap)/ {split($4,a,"/"); print a[1]; exit}'
}

# 自定义主机地址（显示/跳转用）：存 $DATA/host，空=自动（尾网优先、局域网兜底）
get_host_override() { cat "$DATA/host" 2>/dev/null | head -1; }
get_host() { H=$(get_host_override); [ -n "$H" ] && { echo "$H"; return; }; IP=$(ts_ip); [ -n "$IP" ] || IP=$(lan_ip); echo "$IP"; }
is_local_ip() { ip -4 -o addr show 2>/dev/null | awk '{split($4,a,"/"); print a[1]}' | grep -qx "$1"; }
bind_ip() { # 转发绑定：自定义地址是本机IP才绑它，域名/非本机地址绑自动地址（显示仍用自定义）
  H=$(get_host_override)
  if [ -n "$H" ] && is_local_ip "$H"; then echo "$H"; return; fi
  IP=$(ts_ip); [ -n "$IP" ] || IP=$(lan_ip); echo "$IP"
}
set_host() {
  NEW="$1"; OLD=$(get_host_override)
  if [ "$NEW" = "auto" ] || [ -z "$NEW" ]; then
    rm -f "$DATA/host"; ensure_fwd
    echo "ok=1"; echo "host=$(get_host)"; echo "host_override=0"; return 0
  fi
  case "$NEW" in *[!A-Za-z0-9.-]*|.*|*.|*..*|-*|*-) echo "error=地址只能是IP或域名"; echo "host=$(get_host)"; return 1;; esac
  if [ ${#NEW} -gt 253 ]; then echo "error=地址太长"; echo "host=$(get_host)"; return 1; fi
  # 纯IPv4形态必须合法且是本机地址，否则绑不上、显示了也连不通，直接拒绝不改现状
  case "$NEW" in *[!0-9.]*)
    ;; # 含字母按域名处理
  *)
    OKIP=$(echo "$NEW" | awk -F. 'NF==4{for(i=1;i<=4;i++)if($i<0||$i>255)exit 1;print 1}')
    if [ "$OKIP" != "1" ]; then echo "error=IP格式不对"; echo "host=$(get_host)"; return 1; fi
    if ! is_local_ip "$NEW"; then echo "error=这个IP不是本机地址，绑不上"; echo "host=$(get_host)"; return 1; fi
    ;;
  esac
  if [ "$NEW" = "$OLD" ]; then echo "ok=1"; echo "host=$NEW"; echo "host_override=1"; return 0; fi
  # 先备份旧值，写新值后重起转发，转发起不来回退旧地址
  if [ -n "$OLD" ]; then echo "$OLD" > "$DATA/host.bak"; else rm -f "$DATA/host.bak"; fi
  echo "$NEW" > "$DATA/host"; chmod 600 "$DATA/host" 2>/dev/null
  ensure_fwd; sleep 1
  if fwd_alive "$(fwd_pid)"; then
    echo "ok=1"; echo "host=$NEW"; echo "host_override=1"; echo "bind=$(bind_ip)"; return 0
  fi
  if [ -f "$DATA/host.bak" ]; then cp "$DATA/host.bak" "$DATA/host"; else rm -f "$DATA/host"; fi
  ensure_fwd
  echo "error=转发起不来，已回退旧地址"; echo "host=$(get_host)"; return 1
}

# 当前端口以 config.json 的 listen 为准，缺失/非法回退 7863；改端口只改 listen 行，api_key 不变
get_port() {
  P=$(sed -n 's/.*"listen"[[:space:]]*:[[:space:]]*"[^"]*:\([0-9][0-9]*\)".*/\1/p' "$DATA/config.json" 2>/dev/null | head -1)
  case "$P" in ''|*[!0-9]*) echo 7863;; *) echo "$P";; esac
}
port_listening() { # $1=端口，看 /proc/net/tcp{,6} 是否有 LISTEN(0A)
  HEX=$(printf '%04X' "$1")
  awk -v h=":$HEX" '$2 ~ h"$" && $4=="0A"{f=1} END{exit !f}' /proc/net/tcp /proc/net/tcp6 2>/dev/null
}
sync_serve() { # Serve /wb -> 127.0.0.1:$1，只动 /wb 这一条，其余路径不动
  TS=$(ts_bin)
  [ -n "$TS" ] && [ -x "$TS" ] || return 1
  "$TS" serve --bg --yes --set-path=/wb "http://127.0.0.1:$1" >/dev/null 2>&1
}
ensure_fwd() {
  PORT=$(get_port); IP=$(bind_ip)
  [ -n "$IP" ] || return 0
  FP=$(fwd_pid); FIP=$(cat "$DATA/fwd.ip" 2>/dev/null); FPORT=$(cat "$DATA/fwd.port" 2>/dev/null)
  if fwd_alive "$FP" && [ "$FIP" = "$IP" ] && [ "$FPORT" = "$PORT" ]; then return 0; fi
  if fwd_alive "$FP"; then kill "$FP" 2>/dev/null; wait_dead "$FP" || kill -9 "$FP" 2>/dev/null; fi
  rm -f "$DATA/fwd.pid"
  nohup $BB nc -lk -s "$IP" -p "$PORT" -e /system/bin/sh "$MODDIR/fwd.sh" >/dev/null 2>&1 &
  echo $! > "$DATA/fwd.pid"; echo "$IP" > "$DATA/fwd.ip"; echo "$PORT" > "$DATA/fwd.port"
  sleep 0.3 2>/dev/null || sleep 1
  fwd_alive "$(fwd_pid)" || rm -f "$DATA/fwd.pid"
}
wait_up() { # $1=端口，等进程活且端口监听，最多约10秒
  N=0
  while [ $N -lt 20 ]; do
    if wb_alive "$(wb_pid)" && port_listening "$1"; then return 0; fi
    sleep 1; N=$((N+1))
  done
  return 1
}
set_port() {
  NEW="$1"; OLD=$(get_port)
  case "$NEW" in ''|*[!0-9]*) echo "error=端口必须是数字"; return 1;; esac
  if [ "$NEW" -lt 1024 ] || [ "$NEW" -gt 65535 ]; then echo "error=端口范围1024-65535"; return 1; fi
  if [ "$NEW" = "$OLD" ]; then echo "ok=1"; echo "port=$OLD"; echo "serve=$(sync_serve "$OLD" && echo 1 || echo 0)"; return 0; fi
  if port_listening "$NEW"; then echo "error=端口$NEW已被占用"; echo "port=$OLD"; return 1; fi
  # 只改 listen 行，api_key 与账号配置原样保留；先备份整份配置供回退
  cp "$DATA/config.json" "$DATA/config.json.bak-port" && chmod 600 "$DATA/config.json.bak-port"
  sed -i "s#\"listen\"[[:space:]]*:[[:space:]]*\"[^\"]*\"#\"listen\": \"127.0.0.1:$NEW\"#" "$DATA/config.json"
  if [ "$(get_port)" != "$NEW" ]; then
    cp "$DATA/config.json.bak-port" "$DATA/config.json"; chmod 600 "$DATA/config.json"
    echo "error=写配置失败，已回退"; echo "port=$OLD"; return 1
  fi
  WAS=$(cat "$DATA/enabled" 2>/dev/null)
  if [ "$WAS" != "1" ]; then echo "ok=1"; echo "port=$NEW"; echo "serve=$(sync_serve "$NEW" && echo 1 || echo 0)"; return 0; fi
  stop_wb; start_wb
  if wait_up "$NEW"; then
    if sync_serve "$NEW"; then SV=1; else SV=0; fi
    echo "ok=1"; echo "port=$NEW"; echo "serve=$SV"; return 0
  fi
  # 新端口起不来：回退旧配置旧端口，不弄断
  cp "$DATA/config.json.bak-port" "$DATA/config.json"; chmod 600 "$DATA/config.json"
  stop_wb; start_wb; wait_up "$OLD" >/dev/null 2>&1; sync_serve "$OLD" >/dev/null 2>&1
  echo "error=新端口启动失败，已回退$OLD"; echo "port=$OLD"; return 1
}

set_apikey() {
  NEW="$1"
  case "$NEW" in ''|*[!A-Za-z0-9._-]*) echo "error=密钥只能字母数字和._-"; return 1;; esac
  if [ ${#NEW} -lt 8 ] || [ ${#NEW} -gt 128 ]; then echo "error=密钥长度8-128"; return 1; fi
  OLD=$(sed -n 's/.*"api_key"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$DATA/config.json" | head -1)
  if [ "$NEW" = "$OLD" ]; then echo "ok=1"; return 0; fi
  cp "$DATA/config.json" "$DATA/config.json.bak-key" && chmod 600 "$DATA/config.json.bak-key"
  sed -i "s#\"api_key\"[[:space:]]*:[[:space:]]*\"[^\"]*\"#\"api_key\": \"$NEW\"#" "$DATA/config.json"
  NOW=$(sed -n 's/.*"api_key"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$DATA/config.json" | head -1)
  if [ "$NOW" != "$NEW" ]; then
    cp "$DATA/config.json.bak-key" "$DATA/config.json"; chmod 600 "$DATA/config.json"
    echo "error=写配置失败，已回退"; return 1
  fi
  # 改后重启生效；起不来回退旧key再重启
  if [ "$(cat "$DATA/enabled" 2>/dev/null)" = "1" ]; then
    stop_wb; start_wb
    if ! wait_up "$(get_port)"; then
      cp "$DATA/config.json.bak-key" "$DATA/config.json"; chmod 600 "$DATA/config.json"
      stop_wb; start_wb; wait_up "$(get_port)" >/dev/null 2>&1
      echo "error=重启失败，已回退旧密钥"; return 1
    fi
  fi
  echo "ok=1"; return 0
}

start_wb() {
  init_config
  if ! wb_alive "$(wb_pid)"; then
    cd "$DATA" || return 1
    TZ=CST-8 SSL_CERT_DIR=/system/etc/security/cacerts nohup "$BIN" -config "$DATA/config.json" >> "$DATA/logs/wb.log" 2>&1 &
    echo $! > "$DATA/wb.pid"
  fi
  # 尾网地址转发 100.x:端口 -> 127.0.0.1:端口（程序只听回环，不暴露局域网）
  ensure_fwd
}

stop_wb() {
  PIDS=""
  P=$(wb_pid); wb_alive "$P" && PIDS="$P"
  for Q in $(pidof wb2api 2>/dev/null); do case " $PIDS " in *" $Q "*) ;; *) PIDS="$PIDS $Q";; esac; done
  F=$(fwd_pid); fwd_alive "$F" && PIDS="$PIDS $F"
  for Q in $PIDS; do kill "$Q" 2>/dev/null; done
  for Q in $PIDS; do wait_dead "$Q" || kill -9 "$Q" 2>/dev/null; done
  rm -f "$DATA/wb.pid" "$DATA/fwd.pid"
}

cleanup_logs() {
  # 程序自身日志在 data/ 下按天落盘，保留 7 天；守护日志限大小
  find "$DATA/data" "$DATA/logs" -type f -name '*.log*' -mtime +7 -delete 2>/dev/null
  for f in "$DATA/logs/wb.log" "$DATA/logs/daemon.log"; do
    if [ -f "$f" ] && [ "$(stat -c %s "$f" 2>/dev/null || echo 0)" -gt 5242880 ]; then
      tail -n 500 "$f" > "$f.tmp" && cat "$f.tmp" > "$f"; rm -f "$f.tmp"
    fi
  done
}


# stats 三项真实统计：账号健康/积分（/status 按域汇总）、今日请求/错误（/panel/api/usage
# 本地自然日窗口）、模型数量（/v1/models）。只回聚合数字，不回账号标识。
# api_key 只从 config 读进变量、经 stdin 拼请求头，不进 argv、不写日志。
# 最近一次请求:解析 wb.log 最后一行表格日志 | #序号 | 时间 | 模型 | 模式 | 状态 | 账号 | ... | total=秒 |
# 只回时间/模型/状态/耗时,不回账号标识。
last_req() {
  # 国内/国际分开取各自最近一条:模型前缀 global: 为国际,cn: 或无前缀为国内
  tail -n 2000 "$DATA/logs/wb.log" 2>/dev/null | awk -F'|' '
    /^\| #[0-9]+ \| [0-9][0-9]:[0-9][0-9]:[0-9][0-9] \|/ {
      t=$3; m=$4; s=$6; tot=""
      gsub(/^ +| +$/, "", t); gsub(/^ +| +$/, "", m); gsub(/^ +| +$/, "", s)
      if (match($0, /total=[0-9.]+s/)) { tot=substr($0, RSTART+6, RLENGTH-7) }
      if (m ~ /^global:/) { gt=t; gm=m; gs=s; gtot=tot } else { ct=t; cm=m; cs=s; ctot=tot }
    }
    END {
      print "last_time=" t; print "last_model=" m; print "last_status=" s; print "last_total=" tot
      print "last_cn_time=" ct; print "last_cn_model=" cm; print "last_cn_status=" cs; print "last_cn_total=" ctot
      print "last_global_time=" gt; print "last_global_model=" gm; print "last_global_status=" gs; print "last_global_total=" gtot
    }'
}
stats() {
  echo "cn_total="; echo "cn_healthy="; echo "cn_credits="; echo "cn_quota="
  echo "global_total="; echo "global_healthy="; echo "global_credits="; echo "global_quota="
  echo "cn_expiry="; echo "cn_expiry_remain="; echo "global_expiry="; echo "global_expiry_remain="
  echo "today_requests="; echo "today_errors="; echo "models="
  last_req
}
stats_real() {
  wb_alive "$(wb_pid)" || { stats; return 0; }
  PORT=$(get_port)
  KEY=$(sed -n 's/.*"api_key"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$DATA/config.json" 2>/dev/null | head -1)
  fetch_local() {
    printf 'GET %s HTTP/1.0\r\nHost: 127.0.0.1\r\nAuthorization: Bearer %s\r\nConnection: close\r\n\r\n' "$1" "$KEY" \
      | $BB nc -w 6 127.0.0.1 "$PORT" 2>/dev/null | tr -d '\r\n'
  }
  seg_after() { printf '%s' "$1" | awk -v k="$2" '{i=index($0,k); if(i)print substr($0,i+length(k))}'; }
  # 按括号配平截取键对应的对象，避免缺区/缺字段时串到后面另一个区的数字
  obj_after() { printf '%s' "$1" | awk -v k="$2" '{i=index($0,k); if(!i)exit; s=substr($0,i+length(k)); j=index(s,"{"); if(!j)exit; s=substr(s,j); d=0; for(n=1;n<=length(s);n++){c=substr(s,n,1); if(c=="{")d++; else if(c=="}"){d--; if(d==0){print substr(s,1,n); exit}}}}'; }
  json_num() { printf '%s' "$1" | awk -v k="\"$2\":" '{i=index($0,k); if(!i)exit; s=substr($0,i+length(k)); if(match(s,/^-?[0-9]+/))print substr(s,RSTART,RLENGTH)}'; }
  S=$(fetch_local /status)
  RT=$(obj_after "$S" '"realm_totals":')
  CN=$(obj_after "$RT" '"cn":'); GL=$(obj_after "$RT" '"global":')
  BR=$(obj_after "$S" '"by_realm":')
  BCN=$(obj_after "$BR" '"cn":'); BGL=$(obj_after "$BR" '"global":')
  if [ -n "$RT" ]; then
    echo "cn_total=$(json_num "$CN" total)"; echo "cn_healthy=$(json_num "$CN" healthy)"; echo "cn_credits=$(json_num "$BCN" available)"; echo "cn_quota=$(json_num "$BCN" quota)"
    echo "global_total=$(json_num "$GL" total)"; echo "global_healthy=$(json_num "$GL" healthy)"; echo "global_credits=$(json_num "$BGL" available)"; echo "global_quota=$(json_num "$BGL" quota)"
  else
    echo "cn_total="; echo "cn_healthy="; echo "cn_credits="; echo "cn_quota="
    echo "global_total="; echo "global_healthy="; echo "global_credits="; echo "global_quota="
  fi
  # 积分最早过期:账号级 credits_earliest_expiry 按 realm 取最早,只回日期与该批剩余分
  printf '%s' "$S" | awk '
    { n=split($0,p,"\"uid\":"); for(i=2;i<=n;i++){ c=p[i];
      r=""; if(match(c,/"realm":"(cn|global)"/)) r=substr(c,RSTART+9,RLENGTH-10);
      e=""; if(match(c,/"credits_earliest_expiry":"[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]/)) e=substr(c,RSTART+27,10);
      m=""; if(match(c,/"credits_earliest_remaining":[0-9]+/)){ t=substr(c,RSTART+29); if(match(t,/^[0-9]+/)) m=substr(t,RSTART,RLENGTH) }
      if(r!=""&&e!=""){ if(r=="cn"){ if(cn==""||e<cn){cn=e;cnm=m} } else { if(gl==""||e<gl){gl=e;glm=m} } }
    } }
    END{ print "cn_expiry=" cn; print "cn_expiry_remain=" cnm; print "global_expiry=" gl; print "global_expiry_remain=" glm }'
  NOW=$(date +%s); H=$(date +%H | sed 's/^0//'); M=$(date +%M | sed 's/^0//'); SEC=$(date +%S | sed 's/^0//')
  [ -n "$H" ] || H=0; [ -n "$M" ] || M=0; [ -n "$SEC" ] || SEC=0
  FROM=$((NOW - H*3600 - M*60 - SEC))
  U=$(fetch_local "/panel/api/usage?from=$FROM&to=$NOW")
  T=$(seg_after "$U" '"totals":{')
  echo "today_requests=$(json_num "$T" requests)"; echo "today_errors=$(json_num "$T" errors)"
  MO=$(fetch_local /v1/models)
  case "$MO" in *'"object":"list"'*)
    echo "models=$(printf '%s' "$MO" | awk '{print gsub(/"object":"model"/,"x")}')" ;;
  *) echo "models=" ;;
  esac
  last_req
}

# KSU 模块列表介绍（module.prop description）动态状态：运行状态/端口/内存/运行时间/开机自启/转发
# desc-loop 每 30 秒调一次，只在内容变化时才写文件，避免反复刷盘
proc_uptime() { # $1=pid，输出秒，取不到输出 0
  ST=$(awk '{print $22}' "/proc/$1/stat" 2>/dev/null); BT=$(awk '/^btime/{print $2}' /proc/stat 2>/dev/null); NOW=$(date +%s)
  if [ -n "$ST" ] && [ -n "$BT" ]; then U=$((NOW - BT - ST / 100)); [ "$U" -lt 0 ] && U=0; echo "$U"; else echo 0; fi
}
rss_mb() { # $1=pid，输出整数 MB，取不到输出 0
  KB=$(awk '/^VmRSS/{print $2}' "/proc/$1/status" 2>/dev/null)
  if [ -n "$KB" ]; then echo "$(( (KB + 512) / 1024 ))"; else echo 0; fi
}
fmt_up() { # $1=秒
  if [ "$1" -ge 86400 ]; then echo "$(($1/86400))d$(($1%86400/3600))h$(($1%3600/60))m"
  elif [ "$1" -ge 3600 ]; then echo "$(($1/3600))h$(($1%3600/60))m"
  elif [ "$1" -ge 60 ]; then echo "$(($1/60))m"
  else echo "${1}s"; fi
}
update_desc() {
  PORT=$(get_port)
  EN=$(cat "$DATA/enabled" 2>/dev/null); AS=$(cat "$DATA/autostart" 2>/dev/null)
  # 横竖对齐：按 Roboto 实际字宽(千分em)把每列补到同一宽度，列间统一 " · "，
  # 四行各列点位竖直成线；emoji 按 1000 计。补空格用全角/窄/发丝空格凑宽。
  str_w() { printf '%s' "$1" | sed 's/🟢//g;s/🟡//g;s/🔴//g;s/⭐//g;s/🗑//g' | awk 'BEGIN{
    w[" "]=278;w["/"]=278;w["-"]=333;w["."]=278;
    for(d=0;d<=9;d++)w[d]=556;
    split("a556 b556 c500 d556 e556 f278 g556 h556 i278 j278 k500 l222 m889 n556 o556 p556 q556 r333 s500 t278 u556 v500 w778 x500 y500 z500",a," ");
    for(i in a){c=substr(a[i],1,1);w[c]=substr(a[i],2)}
    split("S667 H722 B667 F611 U722 E611 D722 M889 W944 T611 C722 G778 I278 J500 K667 L556 N722 O778 P667 Q778 R722 V667 X667 Y667 Z611",a," ");
    for(i in a){c=substr(a[i],1,1);w[c]=substr(a[i],2)}
  }{s=0;for(i=1;i<=length($0);i++){c=substr($0,i,1);s+=(c in w)?w[c]:556}print s}'; }
  pad_em() { # $1=要补的宽度(千分em)，输出空格串
    D="$1"; P=""
    while [ "$D" -ge 900 ]; do P="$P　"; D=$((D - 1000)); done
    while [ "$D" -ge 150 ]; do P="$P "; D=$((D - 200)); done
    while [ "$D" -ge 30 ]; do P="$P "; D=$((D - 42)); done
    printf '%s' "$P"
  }
  col() { # $1=文本 $2=列宽：左对齐补到列宽
    W=$(str_w "$1"); D=$(($2 - W)); [ "$D" -lt 0 ] && D=0
    printf '%s%s' "$1" "$(pad_em "$D")"
  }
  rcol() { # $1=文本 $2=列宽：右对齐补到列宽(数字列)
    W=$(str_w "$1"); D=$(($2 - W)); [ "$D" -lt 0 ] && D=0
    printf '%s%s' "$(pad_em "$D")" "$1"
  }
  if wb_alive "$(wb_pid)"; then
    MB=$(( $(rss_mb "$(wb_pid)") + $(rss_mb "$(fwd_pid)") ))
    LINE1="$(col "🟢Running" 4000)· $(col "$(fmt_up "$(proc_uptime "$(wb_pid)")")" 3000)· Mem ${MB}MB"
  elif [ "$EN" = "1" ]; then LINE1="🔴Stopped"
  else LINE1="🔴Disabled"; fi
  if fwd_alive "$(fwd_pid)"; then FWD_T="Fwd"; else FWD_T="🔴Fwd"; fi
  DESC="$LINE1\n$FWD_T"; HEALTH_DONE=0; HEALTH_LINE=""; CREDIT_LINES=""; CN_LINE=""; GL_LINE=""; CC=""; GC=""
  # 健康/积分/过期：stats 较重，缓存 5 分钟刷新一次，只取聚合数字
  if wb_alive "$(wb_pid)"; then
    CACHE="$DATA/desc_stats"; NOW=$(date +%s); MT=$(stat -c %Y "$CACHE" 2>/dev/null || echo 0)
    if [ ! -f "$CACHE" ] || [ $((NOW - MT)) -ge 300 ]; then
      stats_real 2>/dev/null | grep -E '^(cn|global)_(total|healthy|credits|expiry|expiry_remain)=' > "$CACHE.tmp.$$" 2>/dev/null
      # 全空（取数失败）不写缓存，避免把空结果缓存 5 分钟盖住旧数据
      if grep -qE '=[0-9]' "$CACHE.tmp.$$" 2>/dev/null; then mv "$CACHE.tmp.$$" "$CACHE"; chmod 600 "$CACHE" 2>/dev/null; else rm -f "$CACHE.tmp.$$"; fi
    fi
    if [ -f "$CACHE" ]; then
      gv() { sed -n "s/^$1=//p" "$CACHE" | head -1; }
      CT=$(gv cn_total); CH=$(gv cn_healthy); GT=$(gv global_total); GH=$(gv global_healthy)
      CC=$(gv cn_credits); GC=$(gv global_credits); CE=$(gv cn_expiry); GE=$(gv global_expiry)
      CER=$(gv cn_expiry_remain); GER=$(gv global_expiry_remain)
      # 国内/国际分类标清：健康、积分、过期都分开标，不合并
      case "$CT$CH$GT$GH" in *[!0-9]*) ;; *)
        if [ -n "$CT$GT" ]; then
          # 健康灯按真实条件：全健康绿、部分健康黄、无健康红（与面板一致），不恒绿
          HTOT=$((${CT:-0} + ${GT:-0})); HH=$((${CH:-0} + ${GH:-0}))
          if [ "$HTOT" -gt 0 ] && [ "$HH" -eq "$HTOT" ]; then HL="🟢"; elif [ "$HH" -gt 0 ]; then HL="🟡"; else HL="🔴"; fi
          HEALTH_LINE="$(col "${HL}Health" 4000)· $(col "CN${CH:-0}/${CT:-0}" 3000)· $(col "GL${GH:-0}/${GT:-0}" 4000)· $FWD_T"; HEALTH_DONE=1
        fi ;;
      esac
      # 积分两行：⭐CN/GL 分数 · 过期日期+该批分数·剩天数，星星小号不抢行
      days_left() { # $1=YYYY-MM-DD，输出距今天数（纯算术，不依赖 date -d）
        awk -v e="$1" -v t="$(date +%Y-%m-%d)" 'function dn(s,  a,y,m,d){split(s,a,"-");y=a[1];m=a[2];d=a[3];if(m<=2){y--;m+=12}return int(365.25*y)+int(30.6001*(m+1))+d} BEGIN{print dn(e)-dn(t)}'
      }
      case "$CC$CE" in *[!0-9-]*) ;; *)
        if [ -n "$CC" ]; then
          L="$(col "⭐CN" 4000)· $(rcol "$CC" 3000)"
          [ -n "$CE" ] && L="$L· $(col "$(printf '%s' "$CE" | cut -c6-10)🗑$(rcol "$CER" 1668)" 3000)· left$(rcol "$(days_left "$CE")" 1112)day"
          CN_LINE="$L"
        fi ;;
      esac
      case "$GC$GE" in *[!0-9-]*) ;; *)
        if [ -n "$GC" ]; then
          L="$(col "⭐GL" 4000)· $(rcol "$GC" 3000)"
          [ -n "$GE" ] && L="$L· $(col "$(printf '%s' "$GE" | cut -c6-10)🗑$(rcol "$GER" 1668)" 3000)· left$(rcol "$(days_left "$GE")" 1112)day"
          GL_LINE="$L"
        fi ;;
      esac
    fi
  fi
  # 固定顺序（状态对状态、积分对积分）：Running / Health+Fwd / GL积分 / CN积分
  # 健康行缺失时 Fwd 单独成行，不被积分行挤掉
  if [ -n "$CN_LINE$GL_LINE" ] || [ -n "$HEALTH_LINE" ]; then
    DESC="$LINE1"
    if [ -n "$HEALTH_LINE" ]; then DESC="$DESC\n$HEALTH_LINE"; else DESC="$DESC\n$FWD_T"; fi
    [ -n "$GL_LINE" ] && DESC="$DESC\n$GL_LINE"
    [ -n "$CN_LINE" ] && DESC="$DESC\n$CN_LINE"
  fi
  for PROP in "$MODDIR/module.prop" "/data/adb/modules_update/workbuddy_gateway/module.prop"; do
    [ -f "$PROP" ] || continue
    CUR=$(grep '^description=' "$PROP" 2>/dev/null | head -1 | cut -d= -f2-)
    [ "$CUR" = "$DESC" ] && continue
    TMP="$PROP.tmp.$$"
    grep -v '^description=' "$PROP" 2>/dev/null > "$TMP" 2>/dev/null
    printf 'description=%s\n' "$DESC" >> "$TMP"
    chmod 644 "$TMP" 2>/dev/null
    mv "$TMP" "$PROP" 2>/dev/null
  done
  printf 'description=%s\n' "$DESC"
}
desc_loop() {
  OLD=$(cat "$DATA/desc.pid" 2>/dev/null)
  if [ -n "$OLD" ] && [ "$OLD" != "$$" ] && pid_is "$OLD" "desc-loop"; then return 0; fi
  echo $$ > "$DATA/desc.pid"
  while [ -f "$MODDIR/module.prop" ]; do
    update_desc >/dev/null 2>&1
    sleep 30
  done
}

case "$1" in
  init) init_config; echo ok ;;
  update-desc) update_desc ;;
  desc-loop) desc_loop ;;
  start) echo 1 > "$DATA/enabled"; start_wb; update_desc >/dev/null 2>&1; echo ok ;;
  stop) echo 0 > "$DATA/enabled"; stop_wb; update_desc >/dev/null 2>&1; echo ok ;;
  restart) echo 1 > "$DATA/enabled"; stop_wb; start_wb; update_desc >/dev/null 2>&1; echo ok ;;
  set-enabled)
    case "$2" in 0|1) ;; *) echo "error=只能0或1"; exit 1;; esac
    echo "$2" > "$DATA/enabled"
    if [ "$2" = 1 ]; then start_wb; else stop_wb; fi
    update_desc >/dev/null 2>&1
    echo ok ;;
  set-autostart) case "$2" in 0|1) echo "$2" > "$DATA/autostart"; update_desc >/dev/null 2>&1; echo ok;; *) echo "error=只能0或1"; exit 1;; esac ;;
  set-port) set_port "$2" ;;
  set-host) set_host "$2" ;;
  set-apikey) set_apikey "$2" ;;
  apikey) sed -n 's/.*"api_key"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$DATA/config.json" | head -1 ;;
  stats) stats_real ;;
  logs) tail -n 80 "$DATA/logs/wb.log" 2>/dev/null ;;
  cleanup) cleanup_logs; echo ok ;;
  status)
    init_config
    echo "enabled=$(cat $DATA/enabled 2>/dev/null)"
    echo "autostart=$(cat $DATA/autostart 2>/dev/null)"
    if wb_alive "$(wb_pid)"; then
      echo "running=1"; echo "pid=$(wb_pid)"
      # 真实进程运行时长：/proc/<pid>/stat 第22字段 starttime(时钟滴答) + /proc/stat btime
      ST=$(awk '{print $22}' "/proc/$(wb_pid)/stat" 2>/dev/null)
      BT=$(awk '/^btime/{print $2}' /proc/stat 2>/dev/null)
      NOW=$(date +%s)
      if [ -n "$ST" ] && [ -n "$BT" ]; then
        UP=$((NOW - BT - ST / 100))
        [ "$UP" -lt 0 ] && UP=0
        echo "uptime=$UP"
      fi
    else echo "running=0"; fi
    if fwd_alive "$(fwd_pid)"; then echo "fwd=1"; else echo "fwd=0"; fi
    echo "port=$(get_port)"
    TSIP=$(ts_ip); LANIP=$(lan_ip)
    echo "ts_ip=$TSIP"
    echo "ts_dns=$(ts_dns)"
    echo "lan_ip=$LANIP"
    HOSTOVR=$(get_host_override)
    if [ -n "$HOSTOVR" ]; then echo "host=$HOSTOVR"; elif [ -n "$TSIP" ]; then echo "host=$TSIP"; else echo "host=$LANIP"; fi
    if [ -n "$(get_host_override)" ]; then echo "host_override=1"; else echo "host_override=0"; fi
    if wb_alive "$(wb_pid)"; then echo "size=$(awk '/^VmRSS:/{printf "%.0f", $2/1024}' "/proc/$(wb_pid)/status" 2>/dev/null)"; else echo "size="; fi
    ;;
  *) echo "usage: ctl.sh start|stop|restart|status|stats|set-enabled|set-autostart|set-port|set-host|logs|apikey|init" ;;
esac

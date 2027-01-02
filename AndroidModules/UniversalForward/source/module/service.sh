#!/system/bin/sh
# 通用转发单守护：service 本体合并原 service/sms/mail/autobackup/定位守卫/映射监督/尾网路由
# 多个常驻 sh 进程为一个调度进程。短信/邮件/备份/定位守卫以子壳任务并行执行(忙则跳过本轮,
# 不重叠),功能脚本保留可独立运行/被面板调用(loc-test/scan-once)。映射监听 nc/rev-proxy 与
# 关机 logcat 监听为外部工具进程,由守护监督拉起。暗号/转发/扫描/备份逻辑不变。
case "$0" in */*) MODDIR=${0%/*};; *) MODDIR=.;; esac
MODDIR=$(cd "$MODDIR" && pwd)
DATA=/data/adb/universal_forward
# 模块禁用(disable 标记):手动运行也不拉守护,与 watchdog/restart 口径一致
if [ -f "$MODDIR/disable" ]; then
  echo "$(date '+%F %T') service: disable 标记存在，不拉守护" >>"$DATA/forward.log" 2>/dev/null
  exit 0
fi
. "$MODDIR/ts-find.sh" # tailscale CLI 自动发现（合集/Shellscaled/独立模块），不写死合集目录
MAPCONF=$DATA/mappings.conf
mkdir -p "$DATA/wrappers" "$DATA/state"
# 主循环心跳：每轮 touch，watchdog 查 mtime 超 180 秒判假死重启（见 watchdog.sh）。
# 正常主循环 1 秒一轮；同步阻塞项都有界（unlock 计数 timeout 10、supervise 逐行
# touch、route/reflect/bootlog/reloc2 已后台化），180 秒阈值不会误杀正常长任务。
HB_FILE="$DATA/state/service.heartbeat"
hb_write() { printf '%s %s\n' "$$" "$(date +%s)" > "$HB_FILE.tmp.$$" 2>/dev/null && mv "$HB_FILE.tmp.$$" "$HB_FILE" 2>/dev/null; }
hb_touch() { touch "$HB_FILE" 2>/dev/null; }
# 旧数据迁移（surge_forward 为改名前旧路径，仅迁移兼容）：逐文件迁移，新目录缺哪个迁哪个、
# 已有不覆盖（任一配置存在不再整段跳过），旧目录保留不删
_mig=0
for _f in mappings.conf sms.conf webdav.conf reflect.conf; do
  if [ ! -f "$DATA/$_f" ] && [ -f "/data/adb/surge_forward/$_f" ]; then
    cp "/data/adb/surge_forward/$_f" "$DATA/$_f" && chmod 600 "$DATA/$_f" && _mig=1
  fi
done
for _f in stats.conf route-memory.conf loc_history.txt loc_last.txt reloc-state.json; do
  if [ ! -f "$DATA/state/$_f" ] && [ -f "/data/adb/surge_forward/state/$_f" ]; then
    cp "/data/adb/surge_forward/state/$_f" "$DATA/state/$_f" && chmod 600 "$DATA/state/$_f" && _mig=1
  fi
done
[ "$_mig" = "1" ] && echo "$(date '+%F %T') 已从旧 surge_forward 逐文件迁移配置（旧目录保留）" >>"$DATA/forward.log"
[ -f "$MAPCONF" ] || cp "$MODDIR/mappings.default" "$MAPCONF"
# 单实例：mkdir原子抢占(带stale回收)，已有守护在跑则退出，避免重复监听/重复推送
SLOCK="$DATA/state/.service.lock"
while ! mkdir "$SLOCK" 2>/dev/null; do
  old=$(cat "$SLOCK/pid" 2>/dev/null)
  if [ -z "$old" ]; then sleep 1; old=$(cat "$SLOCK/pid" 2>/dev/null); fi
  case "$old" in ''|*[!0-9]*) old="" ;; esac
  if [ -n "$old" ] && [ "$old" != "$$" ] && timeout 1 grep -qa 'universal_forward/service' "/proc/$old/cmdline" 2>/dev/null; then
    exit 0
  fi
  _smt=$(stat -c %Y "$SLOCK" 2>/dev/null || echo 0); _snow=$(date +%s)
  if [ -z "$old" ] && [ "$_smt" -gt 0 ] && [ $((_snow - _smt)) -le 10 ]; then
    sleep 1; continue # 对方刚抢到还没写pid,等它写完再判
  fi
  # stale:持锁守护已死；mv 原子摘走，多个回收者只有一个成功，防 rm 掉别人刚建的新锁
  if mv "$SLOCK" "$SLOCK.stale.$$" 2>/dev/null; then rm -rf "$SLOCK.stale.$$" 2>/dev/null; fi
done
echo $$ > "$SLOCK/pid" 2>/dev/null
SLOCK_INO=$(stat -c %i "$SLOCK" 2>/dev/null)
echo $$ > "$DATA/service.pid"
hb_write
# 等开机完成，最多 2 分钟（手动重启时不等死）；等待期间续心跳，watchdog 不误判假死
n=0
while [ "$(timeout 3 getprop sys.boot_completed 2>/dev/null)" != "1" ] && [ $n -lt 60 ]; do hb_touch; sleep 2; n=$((n+1)); done
# 看门狗开机拉起(此前只在 restart 结尾拉,开机后守护死了无人拉):disable/watchdog_disabled 时不拉;
# ps 查重复 + watchdog 自身 mkdir 单实例锁双防重复实例
if [ ! -f "$MODDIR/disable" ] && [ ! -f "$DATA/state/watchdog_disabled" ]; then
  if ! ps -A -o args 2>/dev/null | grep -q '[u]niversal_forward/watchdog.sh'; then
    setsid /system/bin/sh "$MODDIR/watchdog.sh" >>"$DATA/forward.log" 2>&1 < /dev/null &
  fi
fi
# 载入功能函数库(只加载函数,不进各自独立主循环)
UNIVERSAL_FORWARD_LIB=1; UNIVERSAL_FORWARD_MOD=$MODDIR; UNIVERSAL_FORWARD_DATA=$DATA; export UNIVERSAL_FORWARD_LIB UNIVERSAL_FORWARD_MOD UNIVERSAL_FORWARD_DATA
. "$MODDIR/sms.sh"
. "$MODDIR/mail.sh"
. "$MODDIR/autobackup.sh"
unset UNIVERSAL_FORWARD_LIB
# pid 文件兼容:短信/邮件/备份 pid 均指向守护(独立脚本单实例守卫据此不重复拉起)
echo $$ > "$DATA/sms.pid"; echo $$ > "$DATA/mail.pid"; echo $$ > "$DATA/autobackup.pid"
sms_init
autobackup_init
TASK_SEQ=0; SMS_TASK=""; MAIL_TASK=""; LOC_TASK=""; BACK_TASK=""
GUARD_TASK=""; REFLECT_TASK=""; RELOC_TASK=""
SMS_START=0; MAIL_START=0; LOC_START=0; BACK_START=0
GUARD_START=0; REFLECT_START=0; RELOC_START=0
SHUT_START=0; SHUT_FAIL=0; SHUT_NEXT=0
loopn=0; _gl_tick=0; _uf_base=""
task_alive() { [ -n "$1" ] && kill -0 "$1" 2>/dev/null; }
# tree_pids <pid>：输出该进程整棵子孙树 pid（含根）
tree_pids() {
  _tp_pids="$1"; _tp_frontier="$1"
  while [ -n "$_tp_frontier" ]; do
    _tp_next=""
    for _tp_p in $_tp_frontier; do
      for _tp_c in $(ps -A -o pid,ppid 2>/dev/null | awk -v g="$_tp_p" '$2==g{print $1}'); do
        case " $_tp_pids " in *" $_tp_c "*) ;; *) _tp_pids="$_tp_pids $_tp_c"; _tp_next="$_tp_next $_tp_c" ;; esac
      done
    done
    _tp_frontier=$_tp_next
  done
  printf '%s' "$_tp_pids"
}
# kill_tree <pid>：递归杀子孙进程（先 TERM 整棵树，等 2 秒未退再 KILL），防 logcat/curl 等孙进程残留
kill_tree() {
  case "$1" in ''|*[!0-9]*) return 0 ;; esac
  [ "$1" = "$$" ] && return 0
  _kt_pids=$(tree_pids "$1")
  for _kt_p in $_kt_pids; do kill "$_kt_p" 2>/dev/null; done
  _kt_n=0
  while [ $_kt_n -lt 20 ] && kill -0 "$1" 2>/dev/null; do sleep 0.1 2>/dev/null || sleep 1; _kt_n=$((_kt_n+1)); done
  for _kt_p in $_kt_pids; do kill -9 "$_kt_p" 2>/dev/null; done
}
# kill_trees <pid...>：多棵树先全体 TERM、统一等宽限、再 KILL 幸存者。
# cleanup 用：逐棵 kill_tree 顺序等根进程退，任务多时 cleanup 拖数秒，
# restart 宽限内跑不完就会被 -9 腰斩留孙进程；并行后只等最慢一棵
kill_trees() {
  _kts_all=""
  for _kts_r in "$@"; do
    case "$_kts_r" in ''|*[!0-9]*) continue ;; esac
    [ "$_kts_r" = "$$" ] && continue
    for _kts_p in $(tree_pids "$_kts_r"); do
      case " $_kts_all " in *" $_kts_p "*) ;; *) _kts_all="$_kts_all $_kts_p" ;; esac
    done
  done
  [ -n "$_kts_all" ] || return 0
  for _kts_p in $_kts_all; do kill "$_kts_p" 2>/dev/null; done
  _kts_n=0
  while [ $_kts_n -lt 20 ]; do
    _kts_alive=0
    for _kts_p in $_kts_all; do kill -0 "$_kts_p" 2>/dev/null && _kts_alive=1; done
    [ "$_kts_alive" = "0" ] && return 0
    sleep 0.1 2>/dev/null || sleep 1; _kts_n=$((_kts_n+1))
  done
  for _kts_p in $_kts_all; do kill -9 "$_kts_p" 2>/dev/null; done
}
# norm_port <纯数字>：去前导零规范化（08463 与 8463 是同一端口，冲突/判重按数值比）
norm_port() { _np=$1; while case "$_np" in 0?*) true;; *) false;; esac; do _np=${_np#0}; done; printf '%s' "${_np:-0}"; }
# kill_wait <pid...>：TERM 后等进程真死（最多约3秒），超时 KILL 再等约2秒；
# 换绑/重启监听前用，防旧进程还没死新进程抢端口 bind 失败空转
kill_wait() {
  for _kw_p in "$@"; do
    case "$_kw_p" in ''|*[!0-9]*) continue;; esac
    [ "$_kw_p" = "$$" ] && continue
    kill "$_kw_p" 2>/dev/null
  done
  _kw_n=0
  while [ $_kw_n -lt 30 ]; do
    _kw_alive=0
    for _kw_p in "$@"; do
      case "$_kw_p" in ''|*[!0-9]*) continue;; esac
      kill -0 "$_kw_p" 2>/dev/null && _kw_alive=1
    done
    [ "$_kw_alive" = "0" ] && return 0
    sleep 0.1 2>/dev/null || sleep 1; _kw_n=$((_kw_n+1))
  done
  for _kw_p in "$@"; do
    case "$_kw_p" in ''|*[!0-9]*) continue;; esac
    [ "$_kw_p" = "$$" ] && continue
    kill -9 "$_kw_p" 2>/dev/null
  done
  _kw_n=0
  while [ $_kw_n -lt 20 ]; do
    _kw_alive=0
    for _kw_p in "$@"; do
      case "$_kw_p" in ''|*[!0-9]*) continue;; esac
      kill -0 "$_kw_p" 2>/dev/null && _kw_alive=1
    done
    [ "$_kw_alive" = "0" ] && return 0
    sleep 0.1 2>/dev/null || sleep 1; _kw_n=$((_kw_n+1))
  done
  return 1
}
# wait_tcp_ports_free <port...>：等 TCP LISTEN 释放（最多约2秒）；仍被占也返回，
# 新监听 bind 失败有各自退避重试，不在此死等
wait_tcp_ports_free() {
  _wf_n=0
  while [ $_wf_n -lt 20 ]; do
    _wf_busy=0
    for _wf_port in "$@"; do
      case "$_wf_port" in ''|*[!0-9]*) continue;; esac
      _wf_hex=$(printf '%04X' "$_wf_port")
      if awk -v h=":$_wf_hex" '$2 ~ h"$" && $4=="0A"{f=1} END{exit !f}' /proc/net/tcp /proc/net/tcp6 2>/dev/null; then _wf_busy=1; fi
    done
    [ "$_wf_busy" = "0" ] && return 0
    sleep 0.1 2>/dev/null || sleep 1; _wf_n=$((_wf_n+1))
  done
  return 1
}
# is_tailnet_ip <ipv4>：100.64.0.0/10 尾网段
is_tailnet_ip() {
  case "$1" in 100.*.*.*) ;; *) return 1;; esac
  _it_o2=$(printf '%s' "$1" | cut -d. -f2)
  case "$_it_o2" in ''|*[!0-9]*) return 1;; esac
  [ "$_it_o2" -ge 64 ] && [ "$_it_o2" -le 127 ]
}
# forward.log 超 1MB 轮转（copytruncate 留 .1 一份，不换 inode，监听进程继续写同一文件）
rotate_forward_log() { rotate_log_copytruncate "$DATA/forward.log" 1048576; }
# 关机/电源菜单 logcat 监听(外部工具进程,守护子壳承载管线)
( TASK_ID=shutdown; shutdown_guard $$ ) >>"$DATA/sms.log" 2>&1 < /dev/null &
SHUT_PID=$!; SHUT_START=$(date +%s)
echo "$SHUT_PID" > "$STATE/locguard.pid"
# 有 tailnet 监听的映射时，等尾网地址就绪（最多 60 秒），避免开机抢跑绑成 127.0.0.1
TAILIP=""
if grep -qE ' (tailnet|both)( |$)' "$MAPCONF" 2>/dev/null; then
  n=0
  while [ $n -lt 30 ]; do
    hb_touch
    TAILIP=$(uf_ts_ip)
    [ -n "$TAILIP" ] && break
    sleep 2; n=$((n+1))
  done
fi
RUNTIME="$STATE/mappings.runtime"
# 原始 TCP+UDP 映射合并监听（net-mux 单进程代替每路 nc+wrapper 与每路 rev-proxy -proto udp；
# proxy/HTTP 反代仍走 rev-proxy 独立进程）；state/net_mux_legacy 存在
# 或 bin/net-mux 缺失时回退旧 nc/rev-proxy-udp 路径（回退开关：touch 该文件后 restart；
# 旧名 tcp_mux_legacy 兼容保留，已 touch 过的不用重 touch）
MUX_SPEC="$STATE/net-mux.spec"; MUX_PID=""
mux_enabled() { [ -x "$MODDIR/bin/net-mux" ] && [ ! -f "$STATE/net_mux_legacy" ] && [ ! -f "$STATE/tcp_mux_legacy" ]; }
mux_alive() { [ -n "$MUX_PID" ] && kill -0 "$MUX_PID" 2>/dev/null && timeout 1 grep -qa 'bin/net-mux' "/proc/$MUX_PID/cmdline" 2>/dev/null; }
# reloc2 端口冲突检查：reloc2 开着且映射听尾网/both 时，本地端口不得等于 reloc2 代理/选点页端口
reloc_ports() { # 输出 "<proxy> <ui>"，reloc2 未开输出空
  [ "$(cat "$STATE/reloc2.enabled" 2>/dev/null)" = "1" ] || return 0
  _rp=8463; _ru=8464
  _v=$(sed -n 's/^proxy_port=//p' "$STATE/reloc2.conf" 2>/dev/null | head -n 1)
  case "$_v" in ''|*[!0-9]*) ;; *) _v=$(norm_port "$_v"); [ "$_v" -ge 1024 ] && [ "$_v" -le 65535 ] && _rp=$_v;; esac
  _v=$(sed -n 's/^ui_port=//p' "$STATE/reloc2.conf" 2>/dev/null | head -n 1)
  case "$_v" in ''|*[!0-9]*) ;; *) _v=$(norm_port "$_v"); [ "$_v" -ge 1024 ] && [ "$_v" -le 65535 ] && _ru=$_v;; esac
  [ "$_rp" = "$_ru" ] && _ru=8464; [ "$_rp" = "$_ru" ] && _rp=8463
  echo "$_rp $_ru"
}
# build_mux_spec <runtime文件> <新尾网IP或空>：从 runtime 重建 spec（换绑时替换尾网地址）
# 收录：原始行（proxy=0）全部协议；proxy 行只收 both 的 UDP 路（上游取 upstream 列，空取 node），
# proxy 的 TCP/HTTP 路仍走 rev-proxy。spec 第 8 列 proto=tcp|udp|both
build_mux_spec() {
  # runtime 不存在/awk 失败时不覆盖旧 spec，防空 spec 把正在跑的监听配置抹掉
  [ -f "$1" ] || return 1
  awk -F'|' -v newip="$2" '($7==0 || ($7==1 && $13=="both")) {
    cur=$11; if (newip != "" && ($6=="tailnet" || $6=="both")) cur=newip;
    extra=($6=="both" && cur!="127.0.0.1") ? 1 : 0;
    node=$3; proto=$13;
    if ($7==1) { proto="udp"; if ($10!="" && $10!="-") node=$10 }
    printf "%s|%s|%s|%s|%s|%s|%d|%s\n", $1,$2,node,$4,$5,cur,extra,proto }' "$1" > "$MUX_SPEC.tmp.$$" 2>/dev/null || { rm -f "$MUX_SPEC.tmp.$$"; return 1; }
  mv "$MUX_SPEC.tmp.$$" "$MUX_SPEC" 2>/dev/null
}
# mux_handles <proxy> <proto>：该行是否有任一路归 net-mux（mux 开启时）
mux_handles() { [ "$1" != "1" ] || [ "$2" = "both" ]; }
start_mux() { # 按当前 MUX_SPEC 拉起 net-mux，pid 写 MUX_PID 与 state/net-mux.pid；无 spec 行则不拉
  MUX_PID=""
  if [ ! -s "$MUX_SPEC" ]; then rm -f "$STATE/net-mux.pid" 2>/dev/null; return 1; fi
  uf_ts_discover; NET_MUX_TAILSCALE=$UF_TS_BIN NET_MUX_TAILSCALE_SOCKET=$UF_TS_SOCK "$MODDIR/bin/net-mux" -spec "$MUX_SPEC" -log "$DATA/forward.log" -moddir "$MODDIR" >>"$DATA/forward.log" 2>&1 < /dev/null &
  MUX_PID=$!
  echo "$MUX_PID" > "$STATE/net-mux.pid" 2>/dev/null
  # 验活：秒退（bind 全失败/本体坏）清 stale pid 并报失败，调用方退避重试，不假报在跑
  sleep 0.3 2>/dev/null || sleep 1
  if ! mux_alive; then
    echo "$(date '+%F %T') net-mux 启动后退出 pid=$MUX_PID，下轮退避重试" >>"$DATA/forward.log"
    MUX_PID=""; rm -f "$STATE/net-mux.pid" 2>/dev/null
    return 1
  fi
  return 0
}
# start_mapping: 用 M_* 全局字段拉起一条监听,结果 pid 写 M_PID(失败为空)
start_udp() { # UDP 原始转发:rev-proxy -proto udp,上游主机名由其按会话解析跟随
  M_PID2=""
  [ -x "$MODDIR/bin/rev-proxy" ] || return 1
  _uhost=$M_NODE
  if [ "$M_PROXY" = "1" ] && [ -n "$M_UPSTREAM" ]; then _uhost=$M_UPSTREAM; fi
  uf_ts_discover; REV_PROXY_TAILSCALE=$UF_TS_BIN REV_PROXY_TAILSCALE_SOCKET=$UF_TS_SOCK "$MODDIR/bin/rev-proxy" -proto udp -listen "$M_CURBIND:$M_LPORT" -upstream "$_uhost:$M_TPORT" -fallback "$M_FALLBACK" -name "$M_NAME" >>"$DATA/forward.log" 2>&1 < /dev/null &
  M_PID2=$!
}
start_tcp_one() { # $1=监听地址;结果 pid 写 _ST_PID(反代用已解析的 UP,原始转发用 WRAP)
  _ST_PID=""
  if [ "$M_PROXY" = "1" ]; then
    uf_ts_discover; REV_PROXY_TAILSCALE=$UF_TS_BIN REV_PROXY_TAILSCALE_SOCKET=$UF_TS_SOCK "$MODDIR/bin/rev-proxy" -listen "$1:$M_LPORT" -upstream "$UP:$M_TPORT" -scheme "$M_SCHEME" -host "$M_HOSTRW" -name "$M_NAME" >>"$DATA/forward.log" 2>&1 < /dev/null &
  else
    /data/adb/ksu/bin/busybox nc -lk -s "$1" -p "$M_LPORT" -e "$WRAP" >>"$DATA/forward.log" 2>&1 < /dev/null &
  fi
  _ST_PID=$!
}
# tailscale status 每轮只取一次缓存：原先每条 proxy 映射各调一次 timeout 3，
# tailscale 卡住时 supervise 一轮 N 条映射堵 N*3 秒、主循环全停
TS_CACHE=""; TS_CACHE_DONE=0
ts_status_cached() { # 结果写全局 TS_CACHE；必须主壳直接调（$() 子壳缓存传不回来）
  if [ "$TS_CACHE_DONE" != "1" ]; then
    TS_CACHE=$(uf_ts_status)
    TS_CACHE_DONE=1
  fi
}
prep_mapping() { # 拉起TCP监听前的准备:反代解析上游UP/原始转发写WRAP;解析失败返回1
  if [ "$M_PROXY" = "1" ]; then
    ts_status_cached
    UP=$M_UPSTREAM
    # 上游写死尾网 IP 时节点 IP 会变(2026-12-26 pipe-ios 旧尾网IP->新尾网IP 连不上):
    # 节点名能解析就以解析结果为准,写死 IP 只作解析失败兜底
    case "$UP" in ''|100.*)
      _res=$(printf '%s\n' "$TS_CACHE" | awk -v n="$M_NODE" '$2==n{print $1; exit}')
      case "$_res" in ''|*[!0-9.]*) ;; *) UP=$_res ;; esac
      ;;
    esac
    if [ -z "$UP" ]; then
      UP=$(printf '%s\n' "$TS_CACHE" | awk -v n="$M_NODE" '$2==n{print $1; exit}')
      case "$UP" in ''|*[!0-9.]*) UP="" ;; esac
    fi
    if [ -z "$UP" ]; then
      UP=$(timeout 3 ping -c 1 -W 1 "$M_NODE" 2>/dev/null | sed -n 's/.*(\([0-9][0-9.]*\)).*/\1/p' | head -n 1)
      case "$UP" in ''|*[!0-9.]*) UP="" ;; esac
    fi
    [ -n "$UP" ] || UP=$M_FALLBACK
    if [ -z "$UP" ]; then
      echo "$(date '+%F %T') 反代 $M_NAME 上游解析失败 节点=$M_NODE 5秒后重试" >>"$DATA/forward.log"
      return 1
    fi
  else
    WRAP="$DATA/wrappers/$M_NAME.sh"
    printf '#!/system/bin/sh\nexec "%s/forward.sh" "%s" "%s" "%s" "%s" "%s"\n' "$MODDIR" "$M_NODE" "$M_TPORT" "$M_FALLBACK" "$M_NAME" "$M_LPORT" > "$WRAP"
    chmod 755 "$WRAP"
  fi
  return 0
}
start_mapping() {
  M_PID=""; M_PID2=""; M_PID3=""
  if mux_enabled; then
    # 原始 TCP+UDP（及 proxy both 的 UDP 路）由 net-mux 合并监听，
    # 初始循环后统一拉起、pid 回填 runtime；此处只拉 proxy 的 TCP/HTTP 路
    if [ "$M_PROXY" = "1" ] && [ "$M_PROTO" != "udp" ]; then
      prep_mapping || return 1
      start_tcp_one "$M_CURBIND"; M_PID=$_ST_PID
      if [ "$M_BIND" = "both" ] && [ "$M_CURBIND" != "127.0.0.1" ]; then
        start_tcp_one "127.0.0.1"; M_PID3=$_ST_PID
      fi
    fi
    return
  fi
  if [ "$M_PROTO" = "udp" ]; then
    start_udp; M_PID=$M_PID2; M_PID2=""; return
  fi
  prep_mapping || return 1
  start_tcp_one "$M_CURBIND"; M_PID=$_ST_PID
  # bind=both:尾网地址之外再听 127.0.0.1(Serve 本机回环走 127,不用 0.0.0.0 暴露局域网)
  if [ "$M_BIND" = "both" ] && [ "$M_CURBIND" != "127.0.0.1" ]; then
    start_tcp_one "127.0.0.1"; M_PID3=$_ST_PID
  fi
  if [ "$M_PROTO" = "both" ]; then start_udp; fi
}
: > "$RUNTIME.tmp.$$"; : > "$DATA/pids"
TS_CACHE_DONE=0
seen_names=" "; seen_ports=" "
while read -r name lport node tport enabled fallback bind proxy scheme hostrw upstream icon proto || [ -n "$name" ]; do
  hb_touch # 初始拉映射逐条续心跳（prep 解析每条最坏数秒）
  bind=$(printf '%s' "$bind" | tr -d '\r'); enabled=$(printf '%s' "$enabled" | tr -d '\r')
  upstream=$(printf '%s' "$upstream" | tr -d '\r')
  proto=$(printf '%s' "$proto" | tr -d '\r')
  case "$proto" in udp|both) ;; *) proto=tcp ;; esac
  case "$name" in ''|'#'*) continue;; esac
  [ "$enabled" = "1" ] || continue
  if [ "$name" = "pipe" ] && [ -z "$proxy" ]; then proxy=1; scheme=auto; hostrw=-; upstream=$fallback; fi
  case "$name" in *[!A-Za-z0-9_-]*) continue;; esac
  case "$lport" in ''|*[!0-9]*) continue;; esac
  case "$tport" in ''|*[!0-9]*) continue;; esac
  lport=$(norm_port "$lport"); tport=$(norm_port "$tport")
  [ "$lport" -ge 1 ] && [ "$lport" -le 65535 ] || continue
  [ "$tport" -ge 1 ] && [ "$tport" -le 65535 ] || continue
  case "$seen_names" in *" $name "*) continue;; esac
  case "$node" in ''|*[!A-Za-z0-9._-]*) continue;; esac
  case "$fallback" in ''|*[!0-9.]*) fallback="";; esac
  case "$bind" in local|tailnet|both|'') ;; *[!0-9.]*) bind=local;; esac
  case "$bind" in
    tailnet|both) BIND=${TAILIP:-127.0.0.1} ;;
    ''|local) BIND=127.0.0.1 ;;
    *) BIND=$bind ;;
  esac
  [ "$proto" = "udp" ] && proxy=0
  case "$proxy" in 1)
    case "$scheme" in auto|https|http) ;; *) scheme=auto ;; esac
    case "$hostrw" in ''|-) hostrw="" ;; keep) hostrw="-" ;; *[!A-Za-z0-9._:-]*) hostrw="" ;; esac
    case "$upstream" in ''|-|*[!A-Za-z0-9._-]*) upstream="" ;; esac
    [ -x "$MODDIR/bin/rev-proxy" ] || continue
    ;;
    *) proxy=0; scheme="-"; hostrw="-"; upstream="-" ;;
  esac
  # reloc2 端口冲突：reloc2 是 TCP 监听（只听尾网地址），纯 UDP 映射同端口不撞、不拦；
  # 含 TCP 路且听尾网/both/显式尾网 IP/0.0.0.0、本地端口撞代理/选点页端口则处理：
  # both 只降为回环单听（不误杀整条，Serve/本机路保留），其余跳过本条
  _bind_tail=0
  case "$bind" in
    tailnet|both) _bind_tail=1 ;;
    0.0.0.0) _bind_tail=1 ;;
    *) is_tailnet_ip "$BIND" && _bind_tail=1 ;;
  esac
  if [ "$proto" != "udp" ] && [ "$_bind_tail" = "1" ]; then
    _rl=$(reloc_ports)
    if [ -n "$_rl" ]; then
      _rp=${_rl% *}; _ru=${_rl#* }
      if [ "$lport" = "$_rp" ] || [ "$lport" = "$_ru" ]; then
        if [ "$bind" = "both" ]; then
          echo "$(date '+%F %T') 映射=$name 本地端口 $lport 与 Reloc2 端口 $_rp/$_ru 冲突，降为回环单听" >>"$DATA/forward.log"
          bind=local; BIND=127.0.0.1
        else
          echo "$(date '+%F %T') 映射=$name 本地端口 $lport 与 Reloc2 端口 $_rp/$_ru 冲突，跳过本条" >>"$DATA/forward.log"
          continue
        fi
      fi
    fi
  fi
  # seen_ports 按 bind 地址判重：同端口听不同地址（127 与尾网）可共存；
  # 0.0.0.0 与任意地址同端口同协议都撞。both 占尾网+回环两条腿
  _legs=$BIND
  if [ "$bind" = "both" ] && [ "$BIND" != "127.0.0.1" ]; then _legs="$BIND 127.0.0.1"; fi
  _dup=0
  for _leg in $_legs; do
    case "$proto" in tcp) _protos=tcp ;; udp) _protos=udp ;; both) _protos="tcp udp" ;; esac
    for _pr in $_protos; do
      case "$seen_ports" in *" $_leg:$lport/$_pr "*|*" 0.0.0.0:$lport/$_pr "*) _dup=1 ;; esac
      if [ "$_leg" = "0.0.0.0" ]; then
        case "$seen_ports" in *":$lport/$_pr "*) _dup=1 ;; esac
      fi
    done
  done
  [ "$_dup" = "1" ] && continue
  # 校验全通过才占用名字/端口,非法映射不挡后续合法映射
  seen_names="$seen_names$name "
  for _leg in $_legs; do
    case "$proto" in
      tcp) seen_ports="$seen_ports$_leg:$lport/tcp " ;;
      udp) seen_ports="$seen_ports$_leg:$lport/udp " ;;
      both) seen_ports="$seen_ports$_leg:$lport/tcp $_leg:$lport/udp " ;;
    esac
  done
  M_NAME=$name; M_LPORT=$lport; M_NODE=$node; M_TPORT=$tport; M_FALLBACK=$fallback
  M_BIND=$bind; M_PROXY=$proxy; M_SCHEME=$scheme; M_HOSTRW=$hostrw; M_UPSTREAM=$upstream; M_CURBIND=$BIND; M_PROTO=$proto
  start_mapping
  printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' "$name" "$lport" "$node" "$tport" "$fallback" "$bind" "$proxy" "$scheme" "$hostrw" "$upstream" "$BIND" "$M_PID" "$proto" "$M_PID2" "$M_PID3" >> "$RUNTIME.tmp.$$"
  [ -n "$M_PID" ] && echo "$M_PID" >> "$DATA/pids"
  [ -n "$M_PID2" ] && echo "$M_PID2" >> "$DATA/pids"
  [ -n "$M_PID3" ] && echo "$M_PID3" >> "$DATA/pids"
done < "$MAPCONF"
mv "$RUNTIME.tmp.$$" "$RUNTIME"
if mux_enabled; then
  build_mux_spec "$RUNTIME" ""
  if start_mux; then
    # runtime mux 路 pid 回填 mux pid：原始行 pid、both 的 UDP 路 pid2 与回环路 pid3、
    # proxy both 的 UDP 路 pid2；pids 只记一次防内存重复计
    awk -F'|' -v OFS='|' -v mp="$MUX_PID" '{
      if ($7==0) { $12=mp; if ($13=="both") $14=mp;
        if ($13!="udp" && $6=="both" && $11!="127.0.0.1") $15=mp }
      else if ($13=="both") $14=mp
    } { print }' "$RUNTIME" > "$RUNTIME.tmp.$$" && mv "$RUNTIME.tmp.$$" "$RUNTIME"
    grep -qx "$MUX_PID" "$DATA/pids" 2>/dev/null || echo "$MUX_PID" >> "$DATA/pids"
  fi
fi
if mux_enabled; then MUX_MODE=mux; else MUX_MODE=legacy; fi
# supervise_mappings <check_tailnet_ip 0|1>: 监听死了拉起;tailnet IP 变了换绑
supervise_mappings() {
  [ -f "$RUNTIME" ] || return 0
  TS_CACHE_DONE=0 # 本轮 status 缓存失效，首条需要时取一次
  _sm_newip=""
  if [ "$1" = "1" ]; then
    _sm_newip=$(uf_ts_ip)
    case "$_sm_newip" in ''|*[!0-9.]*) _sm_newip="";; esac
  fi
  # 回退开关运行时切换防双跑：mux<->legacy 切换时先杀另一路再拉本路，不等 restart
  _mode_switched=0; _old_mux_pid=""
  if mux_enabled; then _want_mode=mux; else _want_mode=legacy; fi
  if [ "$_want_mode" != "$MUX_MODE" ]; then
    _mode_switched=1
    echo "$(date '+%F %T') net-mux 回退开关切换 $MUX_MODE -> $_want_mode，停另一路监听" >>"$DATA/forward.log"
    if [ "$_want_mode" = "legacy" ]; then
      _old_mux_pid=$MUX_PID
      [ -n "$_old_mux_pid" ] || _old_mux_pid=$(cat "$STATE/net-mux.pid" 2>/dev/null)
      case "$_old_mux_pid" in ''|*[!0-9]*) _old_mux_pid="" ;; esac
      [ -n "$_old_mux_pid" ] && kill_wait "$_old_mux_pid"
      MUX_PID=""; rm -f "$STATE/net-mux.pid" "$STATE/respawn_net-mux" 2>/dev/null
    else
      # 切回 mux 前杀旧路原始监听（原始行全部 pid + proxy both 的 UDP pid2），
      # proxy 的 TCP 反代路 pid/pid3 不动；等真死再让下面 mux 预检拉起抢端口
      _legacy_pids=$(awk -F'|' '{ if ($7==0) print $12, $14, $15; else if ($13=="both") print $14 }' "$RUNTIME" 2>/dev/null)
      # shellcheck disable=SC2086
      kill_wait $_legacy_pids
      rm -f "$STATE/respawn_net-mux" 2>/dev/null
    fi
    MUX_MODE=$_want_mode
  fi
  # reloc2 后开/改端口巡检复查：本轮端口快照，逐行比对（见行内处理）
  _sm_rl=$(reloc_ports); _sm_rp=""; _sm_ru=""
  if [ -n "$_sm_rl" ]; then _sm_rp=${_sm_rl% *}; _sm_ru=${_sm_rl#* }; fi
  _mux_spec_dirty=0
  # net-mux 合并监听巡检：尾网 IP 变了换绑重启；进程死了按 respawn_net-mux 退避拉起
  _mux_raw=0
  if mux_enabled && awk -F'|' '$7==0 || ($7==1 && $13=="both") {f=1} END{exit !f}' "$RUNTIME" 2>/dev/null; then _mux_raw=1; fi
  if [ "$_mux_raw" = "1" ]; then
    [ -n "$MUX_PID" ] || MUX_PID=$(cat "$STATE/net-mux.pid" 2>/dev/null)
    case "$MUX_PID" in ''|*[!0-9]*) MUX_PID="" ;; esac
    _mux_rebind=0
    if [ -n "$_sm_newip" ] && awk -F'|' -v ip="$_sm_newip" '($7==0 || ($7==1 && $13=="both")) && ($6=="tailnet"||$6=="both") && $11!=ip {f=1} END{exit !f}' "$RUNTIME" 2>/dev/null; then
      _mux_rebind=1
    fi
    if [ "$_mux_rebind" = "1" ]; then
      echo "$(date '+%F %T') tailnet IP 变化 -> $_sm_newip net-mux 换绑监听" >>"$DATA/forward.log"
      _mux_ports=$(awk -F'|' '{print $2}' "$MUX_SPEC" 2>/dev/null)
      [ -n "$MUX_PID" ] && kill_wait "$MUX_PID"; MUX_PID=""
      # shellcheck disable=SC2086
      wait_tcp_ports_free $_mux_ports
      rm -f "$STATE/respawn_net-mux" 2>/dev/null
      build_mux_spec "$RUNTIME" "$_sm_newip"; start_mux
    elif mux_alive; then
      rm -f "$STATE/respawn_net-mux" 2>/dev/null
    else
      # mux 已死：清 stale pid 文件，面板/其它脚本不误判在跑（退避未到点也清）
      if [ -n "$MUX_PID" ]; then MUX_PID=""; rm -f "$STATE/net-mux.pid" 2>/dev/null; fi
      _rsp_cnt=0; _rsp_next=0
      [ -f "$STATE/respawn_net-mux" ] && read -r _rsp_cnt _rsp_next < "$STATE/respawn_net-mux"
      case "$_rsp_cnt" in ''|*[!0-9]*) _rsp_cnt=0 ;; esac
      case "$_rsp_next" in ''|*[!0-9]*) _rsp_next=0 ;; esac
      _rsp_now=$(date +%s)
      if [ "$_rsp_now" -ge "$_rsp_next" ]; then
        _rsp_cnt=$((_rsp_cnt+1)); _rsp_delay=5; _rsp_i=1
        while [ "$_rsp_i" -lt "$_rsp_cnt" ] && [ "$_rsp_delay" -lt 60 ]; do _rsp_delay=$((_rsp_delay*2)); _rsp_i=$((_rsp_i+1)); done
        [ "$_rsp_delay" -gt 60 ] && _rsp_delay=60
        printf '%s %s\n' "$_rsp_cnt" $((_rsp_now + _rsp_delay)) > "$STATE/respawn_net-mux" 2>/dev/null
        build_mux_spec "$RUNTIME" "$_sm_newip"; start_mux
      fi
    fi
  fi
  : > "$RUNTIME.tmp.$$"; : > "$DATA/pids.tmp.$$"
  while IFS='|' read -r M_NAME M_LPORT M_NODE M_TPORT M_FALLBACK M_BIND M_PROXY M_SCHEME M_HOSTRW M_UPSTREAM M_CURBIND M_PID M_PROTO M_PID2 M_PID3 || [ -n "$M_NAME" ]; do
    [ -n "$M_NAME" ] || continue
    hb_touch # supervise 逐行续心跳：多条映射同时换绑/重启时主循环虽忙但不假死
    case "$M_PROTO" in udp|both) ;; *) M_PROTO=tcp ;; esac
    case "$M_LPORT" in ''|*[!0-9]*) ;; *) M_LPORT=$(norm_port "$M_LPORT") ;; esac
    if [ "$_mode_switched" = "1" ] && [ -n "$_old_mux_pid" ]; then
      # 切到 legacy：清掉指向已杀 mux 的 pid，本轮按死路拉旧监听，不计退避
      [ "$M_PID" = "$_old_mux_pid" ] && M_PID=""
      [ "$M_PID2" = "$_old_mux_pid" ] && M_PID2=""
      [ "$M_PID3" = "$_old_mux_pid" ] && M_PID3=""
      rm -f "$STATE/respawn_$M_NAME" 2>/dev/null
    fi
    # reloc2 后开/改端口与本行撞：both 降回环单听，其余停本行（与初始检查同口径；
    # reloc2 关/改走后不自动恢复，restart 后按初始检查重新判定）
    if [ -n "$_sm_rp" ] && [ "$M_PROTO" != "udp" ] && { [ "$M_LPORT" = "$_sm_rp" ] || [ "$M_LPORT" = "$_sm_ru" ]; }; then
      _row_tail=0
      case "$M_BIND" in
        tailnet|both|0.0.0.0) _row_tail=1 ;;
        *) is_tailnet_ip "$M_CURBIND" && _row_tail=1 ;;
      esac
      if [ "$_row_tail" = "1" ]; then
        if [ "$M_BIND" = "both" ]; then
          echo "$(date '+%F %T') 映射=$M_NAME 本地端口 $M_LPORT 与 Reloc2 端口 $_sm_rp/$_sm_ru 冲突，降为回环单听" >>"$DATA/forward.log"
          if [ "$M_PROXY" = "1" ]; then
            # 杀尾网反代路，保留回环路 pid3 转正为 pid；UDP 路归 mux 时重建 spec 去尾网腿，
            # legacy UDP 路杀掉后本轮按死路在回环重拉
            [ -n "$M_PID" ] && [ "$M_PID" != "$M_PID3" ] && kill_wait "$M_PID"
            M_PID=$M_PID3; M_PID3=""
            if [ "$_mux_raw" = "1" ]; then _mux_spec_dirty=1
            elif [ -n "$M_PID2" ]; then kill_wait "$M_PID2"; M_PID2=""; fi
          elif [ "$_mux_raw" = "1" ]; then
            _mux_spec_dirty=1 # 原始行共享 mux：改 bind 后重建 spec 重启 mux
          else
            [ -n "$M_PID" ] && [ "$M_PID" != "$M_PID3" ] && kill_wait "$M_PID"
            M_PID=$M_PID3; M_PID3=""
            if [ -n "$M_PID2" ]; then kill_wait "$M_PID2"; M_PID2=""; fi
          fi
          M_BIND=local; M_CURBIND=127.0.0.1
          rm -f "$STATE/respawn_$M_NAME" 2>/dev/null
        else
          echo "$(date '+%F %T') 映射=$M_NAME 本地端口 $M_LPORT 与 Reloc2 端口 $_sm_rp/$_sm_ru 冲突，停本行" >>"$DATA/forward.log"
          if [ "$M_PROXY" != "1" ] && [ "$_mux_raw" = "1" ]; then
            _mux_spec_dirty=1 # 共享 mux 不逐行杀，删行后重建 spec 重启
          elif [ "$M_PROXY" = "1" ] && [ "$M_PROTO" = "both" ] && [ "$_mux_raw" = "1" ]; then
            kill_wait "$M_PID" "$M_PID3"; _mux_spec_dirty=1
          else
            kill_wait "$M_PID" "$M_PID2" "$M_PID3"
          fi
          continue
        fi
      fi
    fi
    if { [ "$M_BIND" = "tailnet" ] || [ "$M_BIND" = "both" ]; } && [ -n "$_sm_newip" ] && [ "$_sm_newip" != "$M_CURBIND" ]; then
      if [ "$M_PROXY" != "1" ] && [ "$_mux_raw" = "1" ]; then
        # 原始 TCP+UDP 已由 net-mux 预检换绑重启，本行只更新 curbind/pid，不逐行杀共享进程
        M_CURBIND=$_sm_newip; M_PID=$MUX_PID
        [ "$M_PROTO" = "both" ] && M_PID2=$MUX_PID
        [ "$M_BIND" = "both" ] && [ "$M_PROTO" != "udp" ] && M_PID3=$MUX_PID
      elif [ "$M_PROXY" = "1" ] && [ "$M_PROTO" = "both" ] && [ "$_mux_raw" = "1" ]; then
        # proxy both：UDP 路归 mux（预检已换绑），只杀 TCP 反代路换绑，绝不杀 pid2 的共享 mux
        echo "$(date '+%F %T') tailnet IP 变化 $M_CURBIND -> $_sm_newip 映射=$M_NAME 换绑监听" >>"$DATA/forward.log"
        kill_wait "$M_PID" "$M_PID3"; wait_tcp_ports_free "$M_LPORT"
        M_CURBIND=$_sm_newip; M_PID=""; M_PID3=""; M_PID2=$MUX_PID
        rm -f "$STATE/respawn_$M_NAME" 2>/dev/null
      else
        echo "$(date '+%F %T') tailnet IP 变化 $M_CURBIND -> $_sm_newip 映射=$M_NAME 换绑监听" >>"$DATA/forward.log"
        kill_wait "$M_PID" "$M_PID2" "$M_PID3"; wait_tcp_ports_free "$M_LPORT"
        M_CURBIND=$_sm_newip; M_PID=""; M_PID2=""; M_PID3=""
        rm -f "$STATE/respawn_$M_NAME" 2>/dev/null # 意图内换绑不计退避
      fi
    fi
    # 反代上游尾网 IP 变了(节点重连换 IP)自动换上游重启,不等手动重启模块
    # 仅upstream为空或写死尾网IP时检测(与start_mapping解析口径一致);
    # 写死局域网IP/主机名时上游以配置为准,不拿尾网解析结果比对免得每轮杀重启
    _chk_up=0; case "$M_UPSTREAM" in ''|100.*) _chk_up=1 ;; esac
    if [ "$_chk_up" = "1" ] && [ "$M_PROXY" = "1" ] && [ -n "$M_PID" ] && kill -0 "$M_PID" 2>/dev/null; then
      _cur=$(timeout 1 head -c 4096 "/proc/$M_PID/cmdline" 2>/dev/null | tr '\0' ' ' | sed -n 's/.*-upstream \([0-9.]*\):.*/\1/p') # 限长+超时,防 tr 读 cmdline 卡住空转
      ts_status_cached
      _res=$(printf '%s\n' "$TS_CACHE" | awk -v n="$M_NODE" '$2==n{print $1; exit}')
      case "$_res" in ''|*[!0-9.]*) _res="" ;; esac
      if [ -n "$_res" ] && [ -n "$_cur" ] && [ "$_res" != "$_cur" ]; then
        echo "$(date '+%F %T') 反代上游 IP 变化 $_cur -> $_res 映射=$M_NAME 重启反代" >>"$DATA/forward.log"
        kill_wait "$M_PID" "$M_PID3"; wait_tcp_ports_free "$M_LPORT"; M_PID=""; M_PID3=""
        rm -f "$STATE/respawn_$M_NAME" 2>/dev/null # 意图内换上游不计退避
      fi
    fi
    # 按组件判死只重启死的那路,健康路不陪杀(单路故障不每5秒flap正常连接)
    _dead1=0; _dead2=0; _dead3=0
    _is_mux=0
    if [ "$M_PROXY" != "1" ] && [ "$_mux_raw" = "1" ]; then _is_mux=1; fi
    if [ "$_is_mux" = "1" ]; then
      # 原始 TCP+UDP 路存活=mux 存活（单路 bind 失败由 mux 内部退避重试，不在此判死）
      if mux_alive; then
        M_PID=$MUX_PID
        [ "$M_PROTO" = "both" ] && M_PID2=$MUX_PID
        [ "$M_BIND" = "both" ] && [ "$M_CURBIND" != "127.0.0.1" ] && [ "$M_PROTO" != "udp" ] && M_PID3=$MUX_PID
      else
        M_PID=""; M_PID2=""; M_PID3=""
      fi
    else
      if [ -z "$M_PID" ] || ! kill -0 "$M_PID" 2>/dev/null; then _dead1=1; fi
      if [ "$M_BIND" = "both" ] && [ "$M_PROTO" != "udp" ] && [ "$M_CURBIND" != "127.0.0.1" ] && { [ -z "$M_PID3" ] || ! kill -0 "$M_PID3" 2>/dev/null; }; then _dead3=1; fi
      if [ "$M_PROTO" = "both" ]; then
        if [ "$_mux_raw" = "1" ]; then
          # proxy both 的 UDP 路归 mux：只同步 pid2，不判死不逐行拉起
          if mux_alive; then M_PID2=$MUX_PID; else M_PID2=""; fi
        elif [ -z "$M_PID2" ] || ! kill -0 "$M_PID2" 2>/dev/null; then _dead2=1; fi
      fi
    fi
    # respawn 退避：监听反复秒退时重启间隔 5/10/20/40/60 秒翻倍封顶，防空转刷日志；
    # 全部组件存活一轮即清退避计数
    _rsp_skip=0
    if [ "$_dead1" = "0" ] && [ "$_dead2" = "0" ] && [ "$_dead3" = "0" ]; then
      rm -f "$STATE/respawn_$M_NAME" 2>/dev/null
    else
      _rsp_cnt=0; _rsp_next=0
      [ -f "$STATE/respawn_$M_NAME" ] && read -r _rsp_cnt _rsp_next < "$STATE/respawn_$M_NAME"
      case "$_rsp_cnt" in ''|*[!0-9]*) _rsp_cnt=0 ;; esac
      case "$_rsp_next" in ''|*[!0-9]*) _rsp_next=0 ;; esac
      _rsp_now=$(date +%s)
      if [ "$_rsp_now" -lt "$_rsp_next" ]; then
        _rsp_skip=1
      else
        _rsp_cnt=$((_rsp_cnt+1)); _rsp_delay=5; _rsp_i=1
        while [ "$_rsp_i" -lt "$_rsp_cnt" ] && [ "$_rsp_delay" -lt 60 ]; do _rsp_delay=$((_rsp_delay*2)); _rsp_i=$((_rsp_i+1)); done
        [ "$_rsp_delay" -gt 60 ] && _rsp_delay=60
        printf '%s %s\n' "$_rsp_cnt" $((_rsp_now + _rsp_delay)) > "$STATE/respawn_$M_NAME" 2>/dev/null
      fi
    fi
    if [ "$_rsp_skip" = "1" ]; then
      : # 退避未到点，本轮不拉起
    elif [ "$M_PROTO" = "udp" ]; then
      if [ "$_dead1" = "1" ] && [ "$_is_mux" != "1" ]; then
        sleep 1; start_udp; M_PID=$M_PID2; M_PID2=""
      fi
    else
      if [ "$_dead1" = "1" ] || [ "$_dead3" = "1" ]; then
        sleep 1
        if prep_mapping; then
          if [ "$_dead1" = "1" ]; then start_tcp_one "$M_CURBIND"; M_PID=$_ST_PID; fi
          if [ "$_dead3" = "1" ]; then start_tcp_one "127.0.0.1"; M_PID3=$_ST_PID; fi
        else
          # 上游解析失败:死路pid清空下轮重试,健康路保持不动
          [ "$_dead1" = "1" ] && M_PID=""
          [ "$_dead3" = "1" ] && M_PID3=""
        fi
      fi
      if [ "$_dead2" = "1" ]; then start_udp; fi
    fi
    printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' "$M_NAME" "$M_LPORT" "$M_NODE" "$M_TPORT" "$M_FALLBACK" "$M_BIND" "$M_PROXY" "$M_SCHEME" "$M_HOSTRW" "$M_UPSTREAM" "$M_CURBIND" "$M_PID" "$M_PROTO" "$M_PID2" "$M_PID3" >> "$RUNTIME.tmp.$$"
    [ -n "$M_PID" ] && echo "$M_PID" >> "$DATA/pids.tmp.$$"
    [ -n "$M_PID2" ] && echo "$M_PID2" >> "$DATA/pids.tmp.$$"
    [ -n "$M_PID3" ] && echo "$M_PID3" >> "$DATA/pids.tmp.$$"
  done < "$RUNTIME"
  mv "$RUNTIME.tmp.$$" "$RUNTIME"
  sort -u "$DATA/pids.tmp.$$" > "$DATA/pids.tmp2.$$" 2>/dev/null && mv "$DATA/pids.tmp2.$$" "$DATA/pids" || mv "$DATA/pids.tmp.$$" "$DATA/pids"
  rm -f "$DATA/pids.tmp.$$" 2>/dev/null
  if [ "$_mux_spec_dirty" = "1" ] && mux_enabled; then
    # 冲突降级/删行后重建 spec 重启 mux：旧 mux 验死+端口释放再拉新，runtime/pids 同步新 pid
    _dirty_old=$MUX_PID
    [ -n "$_dirty_old" ] || _dirty_old=$(cat "$STATE/net-mux.pid" 2>/dev/null)
    case "$_dirty_old" in ''|*[!0-9]*) _dirty_old="" ;; esac
    _mux_ports=$(awk -F'|' '{print $2}' "$MUX_SPEC" 2>/dev/null)
    [ -n "$_dirty_old" ] && kill_wait "$_dirty_old"
    # shellcheck disable=SC2086
    wait_tcp_ports_free $_mux_ports
    MUX_PID=""
    build_mux_spec "$RUNTIME" "$_sm_newip"
    if start_mux; then _dirty_new=$MUX_PID; else _dirty_new=""; fi
    if [ -n "$_dirty_old" ]; then
      awk -F'|' -v OFS='|' -v o="$_dirty_old" -v n="$_dirty_new" '{ if($12==o)$12=n; if($14==o)$14=n; if($15==o)$15=n; print }' "$RUNTIME" > "$RUNTIME.tmp.$$" && mv "$RUNTIME.tmp.$$" "$RUNTIME"
      grep -vx "$_dirty_old" "$DATA/pids" > "$DATA/pids.tmp.$$" 2>/dev/null; mv "$DATA/pids.tmp.$$" "$DATA/pids" 2>/dev/null
      [ -n "$_dirty_new" ] && { grep -qx "$_dirty_new" "$DATA/pids" 2>/dev/null || echo "$_dirty_new" >> "$DATA/pids"; }
    fi
  fi
}
# KSU 模块列表介绍动态状态：四功能名前绿灯/灰灯(开启在前)+守护内存,只在变化时写 module.prop
conf_val() { sed -n "s/^$1=//p" "$DATA/sms.conf" 2>/dev/null | tail -n 1 | tr -d '\r'; }
rss_kb() { awk '/^VmRSS:/{print $2}' "/proc/$1/status" 2>/dev/null; }
daemon_rss_kb() { # 守护本体+关机监听+映射监听 VmRSS 合计(kB)
  _dr_total=0
  for _dr_p in $$ "$SHUT_PID" $(cat "$DATA/pids" 2>/dev/null); do
    case "$_dr_p" in ''|*[!0-9]*) continue;; esac
    _dr_r=$(rss_kb "$_dr_p"); case "$_dr_r" in ''|*[!0-9]*) _dr_r=0;; esac
    _dr_total=$((_dr_total + _dr_r))
  done
  echo "$_dr_total"
}
update_desc() {
  fw=⚪; sms=⚪; mail=⚪; loc=⚪
  awk '$5==1{f=1} END{exit !f}' "$MAPCONF" 2>/dev/null && fw=🟢
  for i in "" 2 3 4 5; do
    if [ -z "$i" ]; then en=$(conf_val chan_enabled); url=$(conf_val url)
    else en=$(conf_val "chan${i}_enabled"); url=$(conf_val "url$i"); fi
    if [ "$en" != "0" ] && [ -n "$url" ]; then sms=🟢; break; fi
  done
  for i in "" 2 3 4 5; do
    if [ -z "$i" ]; then en=$(conf_val acct_enabled); from=$(conf_val mail_from); host=$(conf_val smtp_host)
    else en=$(conf_val "acct${i}_acct_enabled"); from=$(conf_val "acct${i}_mail_from"); host=$(conf_val "acct${i}_smtp_host"); fi
    if [ "$en" != "0" ] && { [ -n "$from" ] || [ -n "$host" ]; }; then mail=🟢; break; fi
  done
  [ "$(conf_val loc_enabled)" = "1" ] && loc=🟢
  DESC=""; OFF=""
  for item in "${mail}邮件转发" "${sms}短信转发" "${loc}定位转发" "${fw}映射转发"; do
    case "$item" in
      🟢*) DESC="${DESC:+$DESC、}$item" ;;
      *) OFF="${OFF:+$OFF、}$item" ;;
    esac
  done
  DESC="${DESC}${DESC:+${OFF:+、}}${OFF}"
  _ud_kb=$(daemon_rss_kb)
  if [ "$_ud_kb" -gt 0 ]; then
    _ud_mb=$(( (_ud_kb + 512) / 1024 ))
    DESC="$DESC·守护内存约${_ud_mb}MB"
  fi
  for PROP in "$MODDIR/module.prop" "/data/adb/modules_update/universal_forward/module.prop"; do
    [ -f "$PROP" ] || continue
    CUR=$(grep -a '^description=' "$PROP" 2>/dev/null | head -1 | cut -d= -f2-)
    [ "$CUR" = "$DESC" ] && continue
    TMP="$PROP.tmp.$$"
    grep -av '^description=' "$PROP" 2>/dev/null > "$TMP" 2>/dev/null
    printf 'description=%s\n' "$DESC" >> "$TMP"
    chmod 644 "$TMP" 2>/dev/null
    mv "$TMP" "$PROP" 2>/dev/null
  done
}
reflect_guard() { timeout 60 sh "$MODDIR/reflect.sh" >>"$DATA/forward.log" 2>&1; } # Loon反射保活(通用件,配置reflect.conf)；后台任务跑，锁等待+apply 最坏数十秒不堵主循环，失败原因进 forward.log
bootlog_guard() { timeout 15 sh "$MODDIR/bootlog.sh" >/dev/null 2>&1; } # 记录开机时间只读快照(开关state/bootlog_enabled)
uf_ip8999_ensure() { # <family:空|-6> <to> <lookup表>:确保本模块 8999 规则唯一且表号正确
  _uf_rules=$(timeout 3 ip $1 rule show 2>/dev/null | grep '^8999:')
  _uf_ours=$(printf '%s\n' "$_uf_rules" | grep -F "to $2 lookup ")
  _uf_foreign=$(printf '%s\n' "$_uf_rules" | grep -vF "to $2 lookup " | grep -v '^$')
  if [ -n "$_uf_foreign" ]; then
    # 他人占用 8999:不删不叠加同优先级规则,同一占用只记一次日志防刷屏
    _uf_mark="$DATA/state/.ip8999-foreign${1}"
    if [ "$(cat "$_uf_mark" 2>/dev/null)" != "$_uf_foreign" ]; then
      printf '%s' "$_uf_foreign" > "$_uf_mark" 2>/dev/null
      echo "$(date '+%F %T') ip rule 8999 已被他人规则占用,不删除不抢占: $_uf_foreign" >>"$DATA/forward.log"
    fi
    return 0
  fi
  rm -f "$DATA/state/.ip8999-foreign${1}" 2>/dev/null
  _uf_good=0
  for _uf_tbl in $(printf '%s\n' "$_uf_ours" | sed -n 's/.* lookup \([0-9][0-9]*\).*/\1/p'); do
    if [ "$_uf_tbl" = "$3" ] && [ "$_uf_good" = "0" ]; then _uf_good=1
    else timeout 3 ip $1 rule del priority 8999 to "$2" lookup "$_uf_tbl" 2>/dev/null; fi
  done
  [ "$_uf_good" = "1" ] || timeout 3 ip $1 rule add priority 8999 to "$2" lookup "$3" 2>/dev/null
}
route_guard() { # 尾网路由守护+删 BOX root REJECT(原 service 30 秒循环)
  if timeout 3 ip link show tailscale0 >/dev/null 2>&1; then
    TBL=$(timeout 3 ip route show table all 2>/dev/null | awk '/dev tailscale0/ {for(i=1;i<=NF;i++) if($i=="table") {print $(i+1); exit}}')
    case "$TBL" in ''|*[!0-9]*) TBL="";; esac
    if [ -n "$TBL" ]; then
      # 校验lookup表号:tailscale重启表号变了,旧规则指向不存在的表要删掉重加。
      # 归属校验:8999 被他人规则占用时不删不抢(只记一次日志),删除只带完整
      # selector(priority+to+lookup),绝不裸 del priority 误删他人同优先级规则
      uf_ip8999_ensure "" 100.64.0.0/10 "$TBL"
      uf_ip8999_ensure -6 fd7a:115c:a1e0::/48 "$TBL"
    fi
  fi
  while timeout 3 iptables -C OUTPUT -d 127.0.0.1/32 -p tcp -m owner --uid-owner 0 --gid-owner 0 -m tcp --dport 9797 -j REJECT --reject-with icmp-port-unreachable 2>/dev/null; do
    timeout 3 iptables -D OUTPUT -d 127.0.0.1/32 -p tcp -m owner --uid-owner 0 --gid-owner 0 -m tcp --dport 9797 -j REJECT --reject-with icmp-port-unreachable 2>/dev/null || break
  done
}
cleanup() {
  # 递归杀子孙（logcat/curl/mail-tool 等），不只杀子壳留孙进程；
  # 多棵树并行 TERM 等宽限，cleanup 尽快跑完，restart 不必 -9 腰斩
  kill_trees "$SMS_TASK" "$MAIL_TASK" "$LOC_TASK" "$BACK_TASK" "$GUARD_TASK" "$REFLECT_TASK" "$RELOC_TASK" "$SHUT_PID" $(cat "$DATA/state/reloc2.pid" 2>/dev/null) $(cat "$DATA/pids" 2>/dev/null)
  # 只删自己的 pid 文件/锁（内容/inode 比对，不误删接替守护的）
  for _cl_f in service.pid sms.pid mail.pid autobackup.pid; do
    [ "$(cat "$DATA/$_cl_f" 2>/dev/null)" = "$$" ] && rm -f "$DATA/$_cl_f"
  done
  [ "$(cat "$STATE/locguard.pid" 2>/dev/null)" = "$SHUT_PID" ] && rm -f "$STATE/locguard.pid"
  [ "$(stat -c %i "$SLOCK" 2>/dev/null)" = "$SLOCK_INO" ] && rm -rf "$SLOCK" 2>/dev/null
  [ "$(awk '{print $1}' "$HB_FILE" 2>/dev/null)" = "$$" ] && rm -f "$HB_FILE" 2>/dev/null
  exit 0
}
trap cleanup INT TERM
rotate_forward_log
# route/reflect/bootlog/desc 后台跑（忙则跳过本轮）：同步跑最坏 route 数十秒+
# reflect 60 秒+bootlog 15 秒，主循环短信/定位调度全停；后台后互不阻塞
TASK_SEQ=$((TASK_SEQ+1))
( TASK_ID="guard$TASK_SEQ"; route_guard; bootlog_guard; update_desc ) >>"$DATA/forward.log" 2>&1 < /dev/null &
GUARD_TASK=$!; GUARD_START=$(date +%s)
( TASK_ID="reflect$TASK_SEQ"; reflect_guard ) >>"$DATA/forward.log" 2>&1 < /dev/null &
REFLECT_TASK=$!; REFLECT_START=$(date +%s)
# 邮件扫描调度状态(等同原 wait_scan:先等满间隔,关闭后改回立刻扫,改短立刻按新间隔)
mail_wait_start=$(date +%s); mail_was_off=0
# 自动备份启动先查一次(原 autobackup 循环立即检查)
TASK_SEQ=$((TASK_SEQ+1))
( TASK_ID="back$TASK_SEQ"; autobackup_tick ) >>"$DATA/forward.log" 2>&1 < /dev/null &
BACK_TASK=$!; BACK_START=$(date +%s)
# 错密基线先记一次
UNLOCK_BG=1; unlock_fail_tick; UNLOCK_BG=""
now=$(date +%s)
next_sms=$((now+5)); next_loc=$((now+5)); next_unlock=$((now+3)); next_mailchk=$((now+5))
next_route=$((now+30)); next_backup=$((now+3600)); next_map=$((now+5)); next_probe=$((now+60)); next_reloc2=$((now+3))
hb_write
while true; do
  sleep 1
  now=$(date +%s)
  hb_touch
  if [ "$now" -ge "$next_sms" ]; then
    next_sms=$((now+5)); loopn=$((loopn+1))
    if ! task_alive "$SMS_TASK"; then
      TASK_SEQ=$((TASK_SEQ+1))
      ( TASK_ID="sms$TASK_SEQ"; loopn=$loopn; sms_tick ) >>"$DATA/sms.log" 2>&1 < /dev/null &
      SMS_TASK=$!; SMS_START=$now
    fi
  fi
  if [ "$now" -ge "$next_loc" ]; then
    next_loc=$((now+5)); _gl_tick=$((_gl_tick+1))
    if ! task_alive "$LOC_TASK"; then
      TASK_SEQ=$((TASK_SEQ+1))
      ( TASK_ID="loc$TASK_SEQ"; _gl_tick=$_gl_tick; loc_guard_tick ) >>"$DATA/sms.log" 2>&1 < /dev/null &
      LOC_TASK=$!; LOC_START=$now
    fi
  fi
  if [ "$now" -ge "$next_unlock" ]; then
    UNLOCK_BG=1
    if unlock_fail_tick; then next_unlock=$((now+3)); else next_unlock=$((now+10)); fi
    UNLOCK_BG=""
  fi
  if [ "$now" -ge "$next_mailchk" ]; then
    next_mailchk=$((now+5))
    _iv=$(scan_interval)
    if [ "$_iv" = "0" ]; then
      mail_was_off=1
    elif [ "$mail_was_off" = "1" ] || [ $((now - mail_wait_start)) -ge "$_iv" ]; then
      if ! task_alive "$MAIL_TASK"; then
        mail_was_off=0; mail_wait_start=$now
        TASK_SEQ=$((TASK_SEQ+1))
        ( TASK_ID="mail$TASK_SEQ"; scan_all ) >>"$DATA/mail.log" 2>&1 < /dev/null &
        MAIL_TASK=$!; MAIL_START=$now
        # scan_all 锁 pid 由持锁任务自己写真 pid+心跳（uf_lock_claim）；
        # 守护不再事后改写 pid 文件：等锁中的任务改写会覆盖真正持锁者的 pid
      fi
    fi
  fi
  if [ "$now" -ge "$next_map" ]; then
    if [ "$now" -ge "$next_route" ]; then
      next_route=$((now+30)); next_map=$((now+5))
      supervise_mappings 1
      rotate_forward_log
      if ! task_alive "$GUARD_TASK"; then
        TASK_SEQ=$((TASK_SEQ+1))
        ( TASK_ID="guard$TASK_SEQ"; route_guard; bootlog_guard; update_desc ) >>"$DATA/forward.log" 2>&1 < /dev/null &
        GUARD_TASK=$!; GUARD_START=$now
      fi
      if ! task_alive "$REFLECT_TASK"; then
        TASK_SEQ=$((TASK_SEQ+1))
        ( TASK_ID="reflect$TASK_SEQ"; reflect_guard ) >>"$DATA/forward.log" 2>&1 < /dev/null &
        REFLECT_TASK=$!; REFLECT_START=$now
      fi
    else
      next_map=$((now+5))
      supervise_mappings 0
    fi
  fi
  if [ "$now" -ge "$next_reloc2" ]; then
    next_reloc2=$((now+10))
    # Reloc2 开关巡检后台跑（忙则跳过）：同步 timeout 15 会堵主循环最坏 15 秒
    if ! task_alive "$RELOC_TASK"; then
      ( timeout 15 sh "$MODDIR/reloc2.sh" apply >/dev/null 2>&1 ) >>"$DATA/forward.log" 2>&1 < /dev/null &
      RELOC_TASK=$!; RELOC_START=$now
    fi
  fi
  if [ "$now" -ge "$next_probe" ]; then
    next_probe=$((now+300))
    ( timeout 240 sh "$MODDIR/probe-bg.sh" ) >>"$DATA/forward.log" 2>&1 < /dev/null &
  fi
  if [ "$now" -ge "$next_backup" ]; then
    next_backup=$((now+3600))
    if ! task_alive "$BACK_TASK"; then
      TASK_SEQ=$((TASK_SEQ+1))
      ( TASK_ID="back$TASK_SEQ"; autobackup_tick ) >>"$DATA/forward.log" 2>&1 < /dev/null &
      BACK_TASK=$!; BACK_START=$now
    fi
  fi
  # 子任务卡死看门狗：超上限整棵树杀掉，下轮调度重新拉起（基线/队列靠各自重试机制恢复）
  if task_alive "$SMS_TASK" && [ "$SMS_START" -gt 0 ] && [ $((now - SMS_START)) -gt 900 ]; then
    echo "$(date '+%F %T') sms 任务超900秒疑似卡死，杀掉重调度" >>"$DATA/forward.log"; kill_tree "$SMS_TASK"; SMS_TASK=""
  fi
  if task_alive "$MAIL_TASK" && [ "$MAIL_START" -gt 0 ] && [ $((now - MAIL_START)) -gt 1200 ]; then
    echo "$(date '+%F %T') mail 任务超1200秒疑似卡死，杀掉重调度" >>"$DATA/forward.log"; kill_tree "$MAIL_TASK"; MAIL_TASK=""
  fi
  if task_alive "$LOC_TASK" && [ "$LOC_START" -gt 0 ] && [ $((now - LOC_START)) -gt 1800 ]; then
    echo "$(date '+%F %T') loc 任务超1800秒疑似卡死，杀掉重调度" >>"$DATA/forward.log"; kill_tree "$LOC_TASK"; LOC_TASK=""
  fi
  if task_alive "$BACK_TASK" && [ "$BACK_START" -gt 0 ] && [ $((now - BACK_START)) -gt 1200 ]; then
    echo "$(date '+%F %T') autobackup 任务超1200秒疑似卡死，杀掉重调度" >>"$DATA/forward.log"; kill_tree "$BACK_TASK"; BACK_TASK=""
  fi
  if task_alive "$GUARD_TASK" && [ "$GUARD_START" -gt 0 ] && [ $((now - GUARD_START)) -gt 180 ]; then
    echo "$(date '+%F %T') guard(route/bootlog/desc) 任务超180秒疑似卡死，杀掉重调度" >>"$DATA/forward.log"; kill_tree "$GUARD_TASK"; GUARD_TASK=""
  fi
  if task_alive "$REFLECT_TASK" && [ "$REFLECT_START" -gt 0 ] && [ $((now - REFLECT_START)) -gt 180 ]; then
    echo "$(date '+%F %T') reflect 任务超180秒疑似卡死，杀掉重调度" >>"$DATA/forward.log"; kill_tree "$REFLECT_TASK"; REFLECT_TASK=""
  fi
  if task_alive "$RELOC_TASK" && [ "$RELOC_START" -gt 0 ] && [ $((now - RELOC_START)) -gt 60 ]; then
    echo "$(date '+%F %T') reloc2 apply 任务超60秒疑似卡死，杀掉重调度" >>"$DATA/forward.log"; kill_tree "$RELOC_TASK"; RELOC_TASK=""
  fi
  # 关机监听子壳死了拉起（respawn 退避：秒退反复时 0/5/10/20/40/60 秒间隔，活满60秒清计数）
  if ! task_alive "$SHUT_PID"; then
    if [ "$SHUT_START" -gt 0 ]; then
      if [ $((now - SHUT_START)) -ge 60 ]; then SHUT_FAIL=0; else SHUT_FAIL=$((SHUT_FAIL+1)); fi
      case "$SHUT_FAIL" in
        0|1) _shut_delay=0 ;; 2) _shut_delay=5 ;; 3) _shut_delay=10 ;;
        4) _shut_delay=20 ;; 5) _shut_delay=40 ;; *) _shut_delay=60 ;;
      esac
      SHUT_NEXT=$((now + _shut_delay)); SHUT_START=0
      [ "$_shut_delay" -gt 0 ] && echo "$(date '+%F %T') 关机监听反复退出，退避${_shut_delay}秒再拉起" >>"$DATA/forward.log"
    fi
    if [ "$now" -ge "$SHUT_NEXT" ]; then
      ( TASK_ID=shutdown; shutdown_guard $$ ) >>"$DATA/sms.log" 2>&1 < /dev/null &
      SHUT_PID=$!; SHUT_START=$now
      echo "$SHUT_PID" > "$STATE/locguard.pid"
    fi
  fi
done

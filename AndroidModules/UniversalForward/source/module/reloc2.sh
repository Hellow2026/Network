#!/system/bin/sh
# Reloc2 控制：开关状态文件 $DATA/state/reloc2.enabled（1=开），默认关、不开不常驻。
# 代理端口绑 0.0.0.0（局域网+尾网都可达，供在家局域网优先测速/定位、外面切尾网）；
# 选点页端口只听尾网地址。代理仍只放行五定位域名+测速本地响应，不做通用代理。
# service.sh 守护巡检调用 apply：开才拉起（尾网 IP 未就绪则下轮重试）、关就停、IP 变了换绑。
case "$0" in */*) MODDIR=${0%/*};; *) MODDIR=/data/adb/modules/universal_forward;; esac
MODDIR=$(cd "$MODDIR" 2>/dev/null && pwd) || MODDIR=/data/adb/modules/universal_forward
DATA=/data/adb/universal_forward
BIN="$MODDIR/bin/reloc2"
FLAG="$DATA/state/reloc2.enabled"
PIDF="$DATA/state/reloc2.pid"
IPF="$DATA/state/reloc2.ip"
BINIDF="$DATA/state/reloc2.binid"
LOG="$DATA/reloc2.log"
STATEFILE="$DATA/state/reloc-state.json"
CONF="$DATA/state/reloc2.conf"
mkdir -p "$DATA/state" 2>/dev/null
# 端口可指定：reloc2.conf 里 proxy_port/ui_port，默认 8463/8464；校验 1024-65535 且两端口不同
PROXY_PORT=8463; UI_PORT=8464
if [ -f "$CONF" ]; then
  _pp=$(sed -n 's/^proxy_port=//p' "$CONF" 2>/dev/null | head -n 1)
  _up=$(sed -n 's/^ui_port=//p' "$CONF" 2>/dev/null | head -n 1)
  case "$_pp" in ''|*[!0-9]*) ;; *) while case "$_pp" in 0?*) true;; *) false;; esac; do _pp=${_pp#0}; done; [ "$_pp" -ge 1024 ] && [ "$_pp" -le 65535 ] && PROXY_PORT=$_pp;; esac
  case "$_up" in ''|*[!0-9]*) ;; *) while case "$_up" in 0?*) true;; *) false;; esac; do _up=${_up#0}; done; [ "$_up" -ge 1024 ] && [ "$_up" -le 65535 ] && UI_PORT=$_up;; esac
  [ "$PROXY_PORT" = "$UI_PORT" ] && UI_PORT=8464
  [ "$PROXY_PORT" = "$UI_PORT" ] && PROXY_PORT=8463
fi

reloc2_pid() {
  _p=$(cat "$PIDF" 2>/dev/null)
  case "$_p" in ''|*[!0-9]*) _p="";; esac
  if [ -n "$_p" ] && timeout 1 grep -qaF "$MODDIR/bin/reloc2" "/proc/$_p/cmdline" 2>/dev/null; then
    echo "$_p"
  fi
}
reloc2_bin_id() { # 当前 bin/reloc2 身份:sha256(无 sha256sum 时 inode+size+mtime)
  _h=$(sha256sum "$BIN" 2>/dev/null | awk '{print $1}')
  case "$_h" in ????????????????????????????????????????????????????????????????) echo "$_h"; return;; esac
  stat -c '%i-%s-%Y' "$BIN" 2>/dev/null
}
reloc2_bin_changed() { # <pid>:运行中进程的二进制已被换掉返回0
  _exe=$(readlink "/proc/$1/exe" 2>/dev/null)
  case "$_exe" in *' (deleted)') return 0;; "$BIN") ;; '') ;; *) return 0;; esac
  _recorded=$(cat "$BINIDF" 2>/dev/null)
  [ -n "$_recorded" ] || return 0 # 无记录(旧版拉起的进程):换一次进程并记录,之后只在真换二进制时换
  [ "$(reloc2_bin_id)" != "$_recorded" ]
}
. "$MODDIR/ts-find.sh"
tail_ip() {
  _ip=$(uf_ts_ip)
  case "$_ip" in 100.*) echo "$_ip"; return;; esac
  _ip=$(ip -4 addr show tailscale0 2>/dev/null | sed -n 's/.*inet \(100\.[0-9.]*\)\/.*/\1/p' | head -n 1)
  case "$_ip" in 100.*) echo "$_ip";; esac
}
migrate_cgroup() { # 面板经 KSU 拉起会继承 KSU cgroup 被 freezer 冻结，迁回根 cgroup
  [ -n "$1" ] && [ -d "/proc/$1" ] && echo "$1" > /sys/fs/cgroup/cgroup.procs 2>/dev/null
  return 0
}
wait_reloc2_gone() { # 等 bin/reloc2 进程全死（最多约3秒），超时 KILL 再等约2秒
  _n=0
  while [ $_n -lt 30 ] && pgrep -f "$MODDIR/bin/reloc2" >/dev/null 2>&1; do sleep 0.1 2>/dev/null || sleep 1; _n=$((_n+1)); done
  if pgrep -f "$MODDIR/bin/reloc2" >/dev/null 2>&1; then
    pkill -9 -f "$MODDIR/bin/reloc2" 2>/dev/null
    _n=0
    while [ $_n -lt 20 ] && pgrep -f "$MODDIR/bin/reloc2" >/dev/null 2>&1; do sleep 0.1 2>/dev/null || sleep 1; _n=$((_n+1)); done
  fi
}
wait_reloc2_ports_free() { # 等代理/选点页 TCP LISTEN 释放（最多约2秒）
  _n=0
  while [ $_n -lt 20 ]; do
    _busy=0
    for _port in "$PROXY_PORT" "$UI_PORT"; do
      _hex=$(printf '%04X' "$_port")
      if awk -v h=":$_hex" '$2 ~ h"$" && $4=="0A"{f=1} END{exit !f}' /proc/net/tcp /proc/net/tcp6 2>/dev/null; then _busy=1; fi
    done
    [ "$_busy" = "0" ] && return 0
    sleep 0.1 2>/dev/null || sleep 1; _n=$((_n+1))
  done
  return 1
}
reloc2_stop() {
  pkill -f "$MODDIR/bin/reloc-gate" 2>/dev/null; rm -f "$DATA/state/reloc-gate.pid" "$DATA/state/reloc-gate.enabled"
  _p=$(reloc2_pid)
  # pid 文件空/失效也按路径杀孤儿（面板/旧版拉起、pid 文件被删时不残留监听）
  pkill -f "$MODDIR/bin/reloc2" 2>/dev/null
  wait_reloc2_gone
  if [ -n "$_p" ]; then
    echo "$(date '+%F %T') reloc2 已停 pid=$_p" >>"$LOG"
  fi
  rm -f "$PIDF" "$IPF" "$BINIDF"
}
rotate_reloc_log() { # reloc2.log 超 1MB copytruncate 轮转（留 .1）：运行中也轮，不换 inode 进程继续写同一文件
  [ -f "$LOG" ] && [ ! -L "$LOG" ] || return 0
  [ "$(stat -c %s "$LOG" 2>/dev/null || echo 0)" -gt 1048576 ] || return 0
  cp "$LOG" "$LOG.1" 2>/dev/null && : > "$LOG" 2>/dev/null
}
reloc2_start() {
  # 先停旧进程并等真死+端口释放再拉新，防新进程 bind 失败秒退
  pkill -f "$MODDIR/bin/reloc2" 2>/dev/null
  wait_reloc2_gone; wait_reloc2_ports_free
  rotate_reloc_log
  touch "$LOG" 2>/dev/null; chmod 600 "$LOG" 2>/dev/null
  [ -x "$BIN" ] || { echo "$(date '+%F %T') reloc2 本体缺失 $BIN" >>"$LOG"; return 1; }
  _ip=$(tail_ip)
  if [ -z "$_ip" ]; then
    echo "$(date '+%F %T') reloc2 等尾网 IP，未启动" >>"$LOG"
    return 1
  fi
  chmod 755 "$BIN" 2>/dev/null
  # Go 内存调优：现 RSS 约 13.7M，GOMEMLIMIT=24MiB 留足余量防 GC 抖动/崩，
  # GOGC=50 提前回收估省 2-5M（待真机看 RSS）。回退：touch $DATA/state/reloc2.nomemlimit
  # 后重启即不带调优启动。env 前缀不影响 reloc2_pid/pkill 的 cmdline 匹配
  if [ -f "$DATA/state/reloc2.nomemlimit" ]; then _memenv=""; else _memenv="GOMEMLIMIT=24MiB GOGC=50"; fi
  if command -v setsid >/dev/null 2>&1; then
    setsid env $_memenv "$BIN" -addr "0.0.0.0:$PROXY_PORT" -ui "$_ip:$UI_PORT" -state "$STATEFILE" >>"$LOG" 2>&1 < /dev/null &
  else
    env $_memenv "$BIN" -addr "0.0.0.0:$PROXY_PORT" -ui "$_ip:$UI_PORT" -state "$STATEFILE" >>"$LOG" 2>&1 < /dev/null &
  fi
  _p=$!
  echo "$_p" > "$PIDF"; echo "0.0.0.0:$PROXY_PORT:$_ip:$UI_PORT" > "$IPF"
  migrate_cgroup "$_p"
  sleep 1
  if kill -0 "$_p" 2>/dev/null; then
    reloc2_bin_id > "$BINIDF" 2>/dev/null
    echo "$(date '+%F %T') reloc2 已启动 pid=$_p 监听 0.0.0.0:$PROXY_PORT + $_ip:$UI_PORT" >>"$LOG"
    return 0
  fi
  echo "$(date '+%F %T') reloc2 启动后退出，看上方日志" >>"$LOG"
  rm -f "$PIDF" "$IPF" "$BINIDF"
  return 1
}
reloc2_apply() { # 按开关状态对齐进程；守护巡检与面板开关都走这里
  rotate_reloc_log # 巡检每10秒顺带查日志上限，运行中不无限涨
  if [ "$(cat "$FLAG" 2>/dev/null)" = "1" ]; then
    _p=$(reloc2_pid)
    if [ -n "$_p" ] && reloc2_bin_changed "$_p"; then
      echo "$(date '+%F %T') reloc2 二进制已更换,自动换进程 pid=$_p" >>"$LOG"
      reloc2_stop; reloc2_start
    elif [ -n "$_p" ]; then
      _ip=$(tail_ip); _cur=$(cat "$IPF" 2>/dev/null)
      if [ -n "$_ip" ] && [ "0.0.0.0:$PROXY_PORT:$_ip:$UI_PORT" != "$_cur" ]; then
        echo "$(date '+%F %T') reloc2 监听变化 $_cur -> 0.0.0.0:$PROXY_PORT+$_ip:$UI_PORT，换绑" >>"$LOG"
        reloc2_stop; reloc2_start
      else
        migrate_cgroup "$_p"
      fi
    else
      reloc2_start
    fi
  else
    # 关：pid 空但有孤儿进程也停（只在确有进程时走 stop，巡检每10秒不空转 pkill）
    if [ -n "$(reloc2_pid)" ] || pgrep -f "$MODDIR/bin/reloc2" >/dev/null 2>&1; then reloc2_stop; fi
    rm -f "$PIDF" "$IPF" "$BINIDF"
  fi
}
# 并发锁：守护巡检与面板开关同时 apply 会双启动抢端口、误删 pid 文件
LOCK="$DATA/state/reloc2.lock"
# 锁内写 pid：等待超时前先验持锁 pid 存活+cmdline 身份，死锁（被杀/断电残留）回收不等满超时
_n=0
while ! mkdir "$LOCK" 2>/dev/null; do
  _lp=$(cat "$LOCK/pid" 2>/dev/null)
  case "$_lp" in ''|*[!0-9]*) _lp="" ;; esac
  _lmt=$(stat -c %Y "$LOCK" 2>/dev/null || echo 0); _lnow=$(date +%s)
  _dead=0
  if [ -n "$_lp" ]; then
    if ! kill -0 "$_lp" 2>/dev/null; then _dead=1
    elif ! timeout 1 grep -qa 'reloc2[.]sh' "/proc/$_lp/cmdline" 2>/dev/null; then _dead=1; fi # pid 复用
  elif [ "$_lmt" -gt 0 ] && [ $((_lnow - _lmt)) -gt 10 ]; then _dead=1; fi # 空 pid 且锁龄>10秒：写 pid 前被杀
  if [ "$_dead" = "1" ]; then
    # mv 原子摘走 stale 锁，多个回收者只有一个成功，防 rm 掉别人刚建的新锁
    if mv "$LOCK" "$LOCK.stale.$$" 2>/dev/null; then rm -rf "$LOCK.stale.$$" 2>/dev/null; fi
    continue
  fi
  _n=$((_n+1)); [ $_n -gt 50 ] && exit 0; sleep 0.2
done
echo $$ > "$LOCK/pid" 2>/dev/null
LOCK_INO=$(stat -c %i "$LOCK" 2>/dev/null)
# cleanup 只删自己的锁（inode 比对，锁被回收接替后不误删新持有者的）
trap '[ "$(stat -c %i "$LOCK" 2>/dev/null)" = "$LOCK_INO" ] && rm -rf "$LOCK"' EXIT
trap '[ "$(stat -c %i "$LOCK" 2>/dev/null)" = "$LOCK_INO" ] && rm -rf "$LOCK"; trap - EXIT INT TERM; exit 130' INT
trap '[ "$(stat -c %i "$LOCK" 2>/dev/null)" = "$LOCK_INO" ] && rm -rf "$LOCK"; trap - EXIT INT TERM; exit 143' TERM
case "$1" in
  on)  echo 1 > "$FLAG"; reloc2_apply ;;
  off) echo 0 > "$FLAG"; reloc2_apply ;;
  apply) reloc2_apply ;;
  ports) # reloc2.sh ports <proxy_port> <ui_port>：校验后写配置，开着则立即换绑
    case "$2" in ''|*[!0-9]*) echo "proxy_port 无效" >&2; exit 2;; esac
    case "$3" in ''|*[!0-9]*) echo "ui_port 无效" >&2; exit 2;; esac
    while case "$2" in 0?*) true;; *) false;; esac; do set -- "$1" "${2#0}" "$3"; done
    while case "$3" in 0?*) true;; *) false;; esac; do set -- "$1" "$2" "${3#0}"; done
    if [ "$2" -lt 1024 ] || [ "$2" -gt 65535 ] || [ "$3" -lt 1024 ] || [ "$3" -gt 65535 ]; then
      echo "端口须在 1024-65535" >&2; exit 2
    fi
    if [ "$2" = "$3" ]; then echo "两端口不能相同" >&2; exit 2; fi
    printf 'proxy_port=%s\nui_port=%s\n' "$2" "$3" > "$CONF.tmp" && chmod 600 "$CONF.tmp" && mv "$CONF.tmp" "$CONF"
    PROXY_PORT=$2; UI_PORT=$3
    reloc2_apply
    ;;
  status)
    _p=$(reloc2_pid)
    echo "enabled=$(cat "$FLAG" 2>/dev/null || echo 0)"
    echo "pid=${_p:-}"
    echo "bind=$(cat "$IPF" 2>/dev/null)"
    echo "proxy_port=$PROXY_PORT"
    echo "ui_port=$UI_PORT"
    ;;
  *) echo "usage: reloc2.sh on|off|apply|status|ports <proxy> <ui>" >&2; exit 2 ;;
esac

#!/system/bin/sh
case "$0" in */*) MODDIR=${0%/*};; *) MODDIR=.;; esac
MODDIR=$(cd "$MODDIR" && pwd)
DATA=/data/adb/universal_forward
mkdir -p "$DATA/state"
# restart 串行锁：并发 restart（面板连点/脚本同调）排队执行，不互相杀新守护；等满 60 秒报 busy 非零退出
RLOCK="$DATA/state/.restart.lock"; _rn=0
while ! mkdir "$RLOCK" 2>/dev/null; do
  _rp=$(cat "$RLOCK/pid" 2>/dev/null); case "$_rp" in ''|*[!0-9]*) _rp="" ;; esac
  _rmt=$(stat -c %Y "$RLOCK" 2>/dev/null || echo 0); _rnow=$(date +%s)
  _rdead=0
  if [ -n "$_rp" ]; then
    timeout 1 grep -qa 'restart[.]sh' "/proc/$_rp/cmdline" 2>/dev/null || _rdead=1
  elif [ "$_rmt" -gt 0 ] && [ $((_rnow - _rmt)) -gt 10 ]; then _rdead=1; fi
  if [ "$_rdead" = "1" ]; then
    if mv "$RLOCK" "$RLOCK.stale.$$" 2>/dev/null; then rm -rf "$RLOCK.stale.$$" 2>/dev/null; fi
    continue
  fi
  _rn=$((_rn+1)); [ "$_rn" -gt 120 ] && { echo restart_busy; exit 1; }
  sleep 0.5 2>/dev/null || sleep 1
done
echo $$ > "$RLOCK/pid" 2>/dev/null
RLOCK_INO=$(stat -c %i "$RLOCK" 2>/dev/null)
trap '[ "$(stat -c %i "$RLOCK" 2>/dev/null)" = "$RLOCK_INO" ] && rm -rf "$RLOCK" 2>/dev/null' EXIT
trap '[ "$(stat -c %i "$RLOCK" 2>/dev/null)" = "$RLOCK_INO" ] && rm -rf "$RLOCK" 2>/dev/null; exit 1' INT TERM
# forward.log 超 1MB 轮转（mv .1 只留一份），守护停下间隙做
if [ "$(stat -c %s "$DATA/forward.log" 2>/dev/null || echo 0)" -gt 1048576 ]; then mv "$DATA/forward.log" "$DATA/forward.log.1" 2>/dev/null; fi
# 先停看门狗，防它在 restart 间隙把守护拉起与本脚本竞态（结尾会重新拉起）
pkill -9 -f '(universal_forward|surge_forward)/watchdog[.]sh' 2>/dev/null # surge_forward 为旧路径兼容
rm -rf "$DATA/state/.watchdog.lock" 2>/dev/null
# 只杀确属本模块的 pid，防 pid 复用误杀
if [ -f "$DATA/pids" ]; then
  for p in $(cat "$DATA/pids" 2>/dev/null); do
    if timeout 1 grep -qaE 'universal_forward|-lk' "/proc/$p/cmdline" 2>/dev/null; then # 不用 tr|grep -q 管道:grep提前退出后 tr 写断管会空转吃满一核;cmdline参数以\0分隔,grep -a 直接匹配
      kill -9 "$p" 2>/dev/null
    fi
  done
fi
# [.] 写法避免 pkill 匹配到调用方 shell 自身的命令行
# 先 TERM 让守护走 cleanup,2秒未退再 KILL,防 kill-9 残留 pid/锁致下次起不来
# locguard.pid验身份再杀(防pid复用误杀);其logcat子进程按父pid找,不按名字误杀其它模块
guard=$(cat "$DATA/state/locguard.pid" 2>/dev/null)
case "$guard" in ''|*[!0-9]*) guard="" ;; esac
if [ -n "$guard" ] && timeout 1 grep -qaE '(universal_forward|surge_forward)/(service|sms)[.]sh' "/proc/$guard/cmdline" 2>/dev/null; then
  for p in $(ps -A -o pid,ppid,args 2>/dev/null | awk -v g="$guard" '$2==g{print $1}'); do
    if timeout 1 grep -qaE 'logcat|timeout' "/proc/$p/cmdline" 2>/dev/null; then
      for q in $(ps -A -o pid,ppid,args 2>/dev/null | awk -v g="$p" '$2==g{print $1}'); do
        timeout 1 grep -qa 'logcat' "/proc/$q/cmdline" 2>/dev/null && kill -9 "$q" 2>/dev/null
      done
      kill -9 "$p" 2>/dev/null
    fi
  done
  kill -9 "$guard" 2>/dev/null
fi
OLD_SP=$(cat "$DATA/service.pid" 2>/dev/null); case "$OLD_SP" in ''|*[!0-9]*) OLD_SP="" ;; esac
pkill -TERM -f '(universal_forward|surge_forward)/service[.]sh' 2>/dev/null
n=0; while [ $n -lt 20 ] && pgrep -f '(universal_forward|surge_forward)/service[.]sh' >/dev/null 2>&1; do sleep 0.1; n=$((n+1)); done # 细轮询：守护一退立刻继续，不空等半秒
pkill -9 -f '(universal_forward|surge_forward)/service[.]sh' 2>/dev/null
pkill -9 -f 'nc -lk -s .*universal_forward/wrappers' 2>/dev/null # 只杀本模块映射监听,不误杀其它模块的 nc
pkill -9 -f 'universal_forward/bin/rev-proxy' 2>/dev/null
pkill -9 -f 'universal_forward/bin/net-mux' 2>/dev/null # 原始TCP合并监听随守护重启
pkill -9 -f 'universal_forward/bin/tcp-mux' 2>/dev/null # 旧名 tcp-mux 过渡清理：升级前残留进程一并停，防与 net-mux 双跑抢端口
pkill -9 -f 'universal_forward/bin/reloc2' 2>/dev/null # Reloc2 随守护重启，开关开着会由巡检重新拉起
# pipe-proxy 不写死模块路径：只杀 cmdline 带本模块路径的，不误杀其它模块的 pipe-proxy
for _pp in $(pgrep -f 'pipe-proxy -listen' 2>/dev/null); do
  if timeout 1 grep -qa 'universal_forward' "/proc/$_pp/cmdline" 2>/dev/null; then kill -9 "$_pp" 2>/dev/null; fi
done
pkill -9 -f '(universal_forward|surge_forward)/sms[.]sh' 2>/dev/null
pkill -9 -f '(universal_forward|surge_forward)/mail[.]sh' 2>/dev/null
pkill -9 -f '(universal_forward|surge_forward)/autobackup[.]sh' 2>/dev/null
pkill -9 -f '(universal_forward|surge_forward)/probe-bg[.]sh' 2>/dev/null # 旧探活不与新守护的探活并发写状态
# 锁只清持锁 pid 已死/身份不符的，不误删可能已被新守护接替的锁
for _lk in "$DATA/state/.service.lock" "$DATA/state/.probe_bg.lock"; do
  _lkp=$(cat "$_lk/pid" 2>/dev/null); case "$_lkp" in ''|*[!0-9]*) _lkp="" ;; esac
  if [ -z "$_lkp" ] || ! timeout 1 grep -qaE 'universal_forward/(service|probe-bg)' "/proc/$_lkp/cmdline" 2>/dev/null; then
    rm -rf "$_lk" 2>/dev/null
  fi
done
rm -f "$DATA/service.pid" "$DATA/sms.pid" "$DATA/mail.pid" "$DATA/autobackup.pid" "$DATA/state/locguard.pid"
# 等监听真正释放（最多 5 秒）再拉起，避免新 nc 抢端口失败空转
n=0
while [ $n -lt 50 ] && ps -A -o args 2>/dev/null | grep -qE '[u]niversal_forward/wrappers|[r]ev-proxy -listen|[p]ipe-proxy -listen|[n]et-mux -spec|[t]cp-mux -spec'; do sleep 0.1; n=$((n+1)); done
setsid /system/bin/sh "$MODDIR/service.sh" >>"$DATA/forward.log" 2>&1 < /dev/null &
[ -n "$!" ] || { echo restart_failed; exit 1; }
# 校验不假报成功：等新守护写 service.pid 且单实例锁 pid 一致、进程身份确属本模块（最多 10 秒）
_ok=0; _n=0
while [ $_n -lt 50 ]; do
  _sp=$(cat "$DATA/service.pid" 2>/dev/null); case "$_sp" in ''|*[!0-9]*) _sp="" ;; esac
  _lp2=$(cat "$DATA/state/.service.lock/pid" 2>/dev/null)
  if [ -n "$_sp" ] && [ "$_sp" != "$OLD_SP" ] && [ "$_sp" = "$_lp2" ] && timeout 1 grep -qa 'universal_forward/service' "/proc/$_sp/cmdline" 2>/dev/null; then
    _ok=1; break
  fi
  sleep 0.2 2>/dev/null || sleep 1; _n=$((_n+1))
done
if [ "$_ok" != "1" ]; then
  echo "$(date '+%F %T') restart 校验失败 新守护未就绪" >>"$DATA/forward.log"
  echo restart_failed; exit 1
fi
# 看门狗:守护意外退出30秒内拉起(单实例,已有看门狗不重复)
if ! ps -A -o args 2>/dev/null | grep -q '[u]niversal_forward/watchdog.sh'; then
  setsid /system/bin/sh "$MODDIR/watchdog.sh" >>"$DATA/forward.log" 2>&1 < /dev/null &
fi
echo restarted

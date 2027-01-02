#!/system/bin/sh
# 通用转发看门狗:守护进程意外退出时拉起,防守护不稳定/被杀后功能全停
case "$0" in */*) MODDIR=${0%/*};; *) MODDIR=.;; esac
MODDIR=$(cd "$MODDIR" && pwd)
DATA=/data/adb/universal_forward
mkdir -p "$DATA/state" 2>/dev/null
# 单实例:mkdir原子抢占,stale(持锁进程已死)回收
WLOCK="$DATA/state/.watchdog.lock"
while ! mkdir "$WLOCK" 2>/dev/null; do
  _wp=$(cat "$WLOCK/pid" 2>/dev/null)
  if [ -z "$_wp" ]; then sleep 1; _wp=$(cat "$WLOCK/pid" 2>/dev/null); fi
  case "$_wp" in ''|*[!0-9]*) _wp="" ;; esac
  if [ -n "$_wp" ] && timeout 1 grep -qaE '(universal_forward|surge_forward)/watchdog' "/proc/$_wp/cmdline" 2>/dev/null; then # surge_forward 为改名前旧路径，仅身份兼容
    exit 0
  fi
  _wmt=$(stat -c %Y "$WLOCK" 2>/dev/null || echo 0); _wnow=$(date +%s)
  if [ -z "$_wp" ] && [ "$_wmt" -gt 0 ] && [ $((_wnow - _wmt)) -le 10 ]; then
    sleep 1; continue # 对方刚抢到还没写pid,等它写完再判
  fi
  # mv 原子摘走 stale 锁，多个回收者只有一个成功，防 rm 掉别人刚建的新锁
  if mv "$WLOCK" "$WLOCK.stale.$$" 2>/dev/null; then rm -rf "$WLOCK.stale.$$" 2>/dev/null; fi
done
echo $$ > "$WLOCK/pid" 2>/dev/null
WLOCK_INO=$(stat -c %i "$WLOCK" 2>/dev/null)
trap '[ "$(stat -c %i "$WLOCK" 2>/dev/null)" = "$WLOCK_INO" ] && rm -rf "$WLOCK" 2>/dev/null; exit 0' INT TERM
_wd_fail=0
while true; do
  # 模块被禁用（KSU/Magisk disable 标记）或手动停看门狗标记：不拉守护并退出
  if [ -f "$MODDIR/disable" ] || [ -f "$DATA/state/watchdog_disabled" ]; then
    echo "$(date '+%F %T') watchdog: disable 标记存在，退出不拉守护" >>"$DATA/forward.log"
    [ "$(stat -c %i "$WLOCK" 2>/dev/null)" = "$WLOCK_INO" ] && rm -rf "$WLOCK" 2>/dev/null
    exit 0
  fi
  sleep 30
  pid=$(cat "$DATA/service.pid" 2>/dev/null)
  alive=0
  case "$pid" in ''|*[!0-9]*) ;; *) timeout 1 grep -qaE '(universal_forward|surge_forward)/service' "/proc/$pid/cmdline" 2>/dev/null && alive=1;; esac
  if [ "$alive" = "1" ]; then
    _wd_fail=0
  else
    # forward.log 超 1MB 轮转（mv .1 只留一份），拉起前做不与守护并发写
    if [ "$(stat -c %s "$DATA/forward.log" 2>/dev/null || echo 0)" -gt 1048576 ]; then mv "$DATA/forward.log" "$DATA/forward.log.1" 2>/dev/null; fi
    echo "$(date '+%F %T') watchdog: 守护不在,拉起" >>"$DATA/forward.log"
    if [ -f "$MODDIR/disable" ] || [ -f "$DATA/state/watchdog_disabled" ]; then continue; fi
    setsid /system/bin/sh "$MODDIR/service.sh" >>"$DATA/forward.log" 2>&1 < /dev/null &
    # respawn 退避：连续拉起仍不在则间隔翻倍（10/20/40/60 秒封顶），防守护秒退时空转刷日志
    _wd_fail=$((_wd_fail+1)); _wd_wait=10; _wd_i=1
    while [ "$_wd_i" -lt "$_wd_fail" ] && [ "$_wd_wait" -lt 60 ]; do _wd_wait=$((_wd_wait*2)); _wd_i=$((_wd_i+1)); done
    [ "$_wd_wait" -gt 60 ] && _wd_wait=60
    sleep "$_wd_wait"
  fi
done

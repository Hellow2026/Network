#!/system/bin/sh
# 通用转发看门狗:守护进程意外退出时拉起,防守护不稳定/被杀后功能全停;
# 守护主循环每轮写心跳(state/service.heartbeat),心跳超 180 秒判假死重启。
# 阈值依据:正常主循环 1 秒一轮 touch,同步阻塞项都有界(unlock 计数 timeout 10、
# supervise 逐行 touch、route/reflect/bootlog/reloc2 后台化),开机/等尾网/初始
# 拉映射期间也逐轮 touch,180 秒远超正常最坏间隔,不会误杀正常长任务。
case "$0" in */*) MODDIR=${0%/*};; *) MODDIR=.;; esac
MODDIR=$(cd "$MODDIR" && pwd)
DATA=/data/adb/universal_forward
mkdir -p "$DATA/state" 2>/dev/null
HB_FILE="$DATA/state/service.heartbeat"
wd_heartbeat_stale() { # <service pid>:心跳存在、pid 一致且 mtime 超 180 秒=假死
  # 无心跳文件(旧守护未升级/刚启动未写)不判假死,只按存活处理,防升级窗口误杀;
  # pid 不一致(新守护已接替)不判;mtime 在未来(时钟回拨)年龄为负不判
  [ -f "$HB_FILE" ] || return 1
  _hb_pid=$(awk '{print $1}' "$HB_FILE" 2>/dev/null)
  [ "$_hb_pid" = "$1" ] || return 1
  _hb_mt=$(stat -c %Y "$HB_FILE" 2>/dev/null || echo 0)
  case "$_hb_mt" in ''|*[!0-9]*) return 1 ;; esac
  [ "$_hb_mt" -gt 0 ] || return 1
  [ $(( $(date +%s) - _hb_mt )) -gt 180 ]
}
wd_tree_pids() { # <pid>:输出整棵子孙树 pid(含根,不含看门狗自己)
  _tp_pids="$1"; _tp_frontier="$1"
  while [ -n "$_tp_frontier" ]; do
    _tp_next=""
    for _tp_p in $_tp_frontier; do
      for _tp_c in $(ps -A -o pid,ppid 2>/dev/null | awk -v g="$_tp_p" '$2==g{print $1}'); do
        [ "$_tp_c" = "$$" ] && continue
        case " $_tp_pids " in *" $_tp_c "*) ;; *) _tp_pids="$_tp_pids $_tp_c"; _tp_next="$_tp_next $_tp_c" ;; esac
      done
    done
    _tp_frontier=$_tp_next
  done
  printf '%s' "$_tp_pids"
}
wd_kill_tree() { # <守护pid>:TERM 整棵树(守护 cleanup 会清任务/监听),等 10 秒未退再 KILL
  _wk_pids=$(wd_tree_pids "$1")
  for _wk_p in $_wk_pids; do [ "$_wk_p" = "$$" ] || kill "$_wk_p" 2>/dev/null; done
  _wk_n=0
  while [ $_wk_n -lt 100 ] && kill -0 "$1" 2>/dev/null; do sleep 0.1 2>/dev/null || sleep 1; _wk_n=$((_wk_n+1)); done
  for _wk_p in $_wk_pids; do
    [ "$_wk_p" = "$$" ] && continue
    kill -0 "$_wk_p" 2>/dev/null && kill -9 "$_wk_p" 2>/dev/null
  done
}
# 本地测试 source 时只加载函数,不进主循环
if [ -n "$UF_WATCHDOG_LIB" ]; then return 0 2>/dev/null || exit 0; fi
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
echo $$ > "$DATA/watchdog.pid" 2>/dev/null
WLOCK_INO=$(stat -c %i "$WLOCK" 2>/dev/null)
_wd_cleanup() {
  [ "$(stat -c %i "$WLOCK" 2>/dev/null)" = "$WLOCK_INO" ] && rm -rf "$WLOCK" 2>/dev/null
  [ "$(cat "$DATA/watchdog.pid" 2>/dev/null)" = "$$" ] && rm -f "$DATA/watchdog.pid" 2>/dev/null
}
trap '_wd_cleanup' EXIT
trap '_wd_cleanup; trap - EXIT INT TERM; exit 0' INT TERM # 清 EXIT trap 防 mksh 改退出码
_wd_fail=0; _wd_stale_pid=""
while true; do
  # 模块被禁用（KSU/Magisk disable 标记）或手动停看门狗标记：不拉守护并退出
  if [ -f "$MODDIR/disable" ] || [ -f "$DATA/state/watchdog_disabled" ]; then
    echo "$(date '+%F %T') watchdog: disable 标记存在，退出不拉守护" >>"$DATA/forward.log"
    _wd_cleanup
    exit 0
  fi
  sleep 30
  pid=$(cat "$DATA/service.pid" 2>/dev/null)
  alive=0
  case "$pid" in ''|*[!0-9]*) ;; *) timeout 1 grep -qaE '(universal_forward|surge_forward)/service' "/proc/$pid/cmdline" 2>/dev/null && alive=1;; esac
  if [ "$alive" = "1" ]; then
    if wd_heartbeat_stale "$pid"; then
      if [ "$_wd_stale_pid" = "$pid" ]; then
        # 连续两轮(约 30 秒)心跳都超时才判假死:时钟前跳时活守护下一轮 touch
        # 即刷新 mtime,复核不过不会误杀
        echo "$(date '+%F %T') watchdog: 守护假死(心跳超180秒) pid=$pid,重启守护" >>"$DATA/forward.log"
        wd_kill_tree "$pid"
        _wd_stale_pid=""
        if timeout 1 grep -qaE '(universal_forward|surge_forward)/service' "/proc/$pid/cmdline" 2>/dev/null; then
          echo "$(date '+%F %T') watchdog: 假死守护未能杀掉 pid=$pid,下轮再试不重复拉起" >>"$DATA/forward.log"
        else
          alive=0 # 已杀掉,走下面拉起(退避计数沿用)
          [ "$(awk '{print $1}' "$HB_FILE" 2>/dev/null)" = "$pid" ] && rm -f "$HB_FILE" 2>/dev/null
        fi
      else
        _wd_stale_pid=$pid
        echo "$(date '+%F %T') watchdog: 守护心跳超时 pid=$pid,下轮复核" >>"$DATA/forward.log"
      fi
    else
      _wd_stale_pid=""; _wd_fail=0
    fi
  else
    _wd_stale_pid=""
  fi
  if [ "$alive" != "1" ]; then
    # forward.log 超 1MB 轮转（copytruncate 留 .1，不换 inode，残留监听进程继续写同一文件不丢），拉起前做
    if [ "$(stat -c %s "$DATA/forward.log" 2>/dev/null || echo 0)" -gt 1048576 ]; then cp "$DATA/forward.log" "$DATA/forward.log.1" 2>/dev/null && : > "$DATA/forward.log" 2>/dev/null; fi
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

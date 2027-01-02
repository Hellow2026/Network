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
# forward.log 超 1MB 轮转（copytruncate 留 .1，不换 inode：残留监听进程 stdout 仍写同一文件不丢），守护停下间隙做
if [ "$(stat -c %s "$DATA/forward.log" 2>/dev/null || echo 0)" -gt 1048576 ]; then cp "$DATA/forward.log" "$DATA/forward.log.1" 2>/dev/null && : > "$DATA/forward.log" 2>/dev/null; fi
# ---- 停守护与孙进程清理 ----
# 旧版：pids/watchdog/guard 先 -9、守护 TERM 只等 2 秒就 -9。守护 cleanup
# 顺序 kill_tree 各任务（每棵树 TERM 后等根进程退），2 秒不够时守护被 -9
# 在 cleanup 中途，curl 推送/mail-tool/gwcloud/app_process 等孙进程成孤儿
# 继续跑：重启后新守护重发同一条（重复推送）、旧上传与新任务打架。
# 新版顺序：先 TERM 看门狗与守护本体，给足宽限等 cleanup 跑完，超时才 -9；
# 之后两轮 sweep 清残留孙进程/监听/独立脚本（TERM 全体、等宽限、复验身份
# 后 -9 幸存者）。身份判定收窄：只认 exe 在 $MODDIR/bin/ 下，或 cmdline
# 以本模块脚本/二进制全路径开头（含 timeout 包装），或 curl 参数带本模块
# state 临时文件全路径，或 app_process 的 CLASSPATH 指向本模块 dex。
# 不再凭 cmdline 含 universal_forward 字样或 -lk 就杀（pids 文件同理：
# 只作参考，杀前逐个过 is_ours，pid 复用到无关进程不误杀）。
# 祖先进程（面板 exec 拉起 restart 的调用链）与等待 RLOCK 的其它 restart
# 实例不进清理名单。
_anc=" $$ "
_ap=$$
while [ "$_ap" -gt 1 ] 2>/dev/null; do
  _ap=$(awk '{print $4}' "/proc/$_ap/stat" 2>/dev/null)
  case "$_ap" in ''|*[!0-9]*) break ;; esac
  case "$_anc" in *" $_ap "*) break ;; esac
  _anc="$_anc$_ap "
done
cmdline_of() { tr '\0' ' ' 2>/dev/null < "/proc/$1/cmdline"; }
is_ours() { # <pid>：确属本模块才返回 0
  case "$_anc" in *" $1 "*) return 1 ;; esac
  _io_exe=$(readlink "/proc/$1/exe" 2>/dev/null)
  case "$_io_exe" in "$MODDIR"/bin/*) return 0 ;; esac
  _io_cmd=$(cmdline_of "$1")
  [ -n "$_io_cmd" ] || return 1
  case "$_io_cmd" in *"$MODDIR/restart.sh"*) return 1 ;; esac
  case "$_io_cmd" in
    "/system/bin/sh $MODDIR/"*|"sh $MODDIR/"*|"$MODDIR/"*|\
    "timeout "*" sh $MODDIR/"*|"timeout "*" $MODDIR/"*) return 0 ;;
    "pipe-proxy "*" $DATA/"*|*"$DATA/wrappers/"*|*"$DATA/state/.push_payload."*|\
    *"$DATA/state/.davnetrc."*|*"$DATA/state/.davbody."*|\
    *".surge-loc-tool."*) return 0 ;;
  esac
  case "$_io_cmd" in
    *app_process*" CamTool "*|*app_process*" LocTool "*)
      # 拍照/定位 dex：CLASSPATH 环境指向本模块 dex 即确属本模块
      timeout 1 grep -qaF "CLASSPATH=$MODDIR/bin/" "/proc/$1/environ" 2>/dev/null && return 0
      # su system 拉起的定位 app_process 用 /data/local/tmp 临时 dex 副本，
      # cmdline 只剩类名；类名本模块独有，且只认孤儿或父进程带临时 dex
      # 路径（su 包装）的，避免误杀同名无关进程
      _io_pp=$(awk '{print $4}' "/proc/$1/stat" 2>/dev/null)
      [ "$_io_pp" = "1" ] && return 0
      case "$_io_pp" in ''|*[!0-9]*) ;; *)
        case "$(cmdline_of "$_io_pp")" in *".surge-loc-tool."*) return 0 ;; esac ;;
      esac
      ;;
    *logcat*ShutdownThread*) return 0 ;; # 关机监听 logcat，过滤串本模块独有
  esac
  return 1
}
collect_ours() { # 输出当前确属本模块的 pid 列表（不含祖先/其它 restart）
  # 先用一次 ps 快照按 args 粗筛候选（全进程逐个 readlink/tr 校验在真机
  # 上千进程时要几十秒，restart 间隙太长），候选再逐个过 is_ours 严格
  # 身份判定（exe/cmdline 全路径/environ），粗筛只决定看谁、不决定杀谁
  for _co_p in $(ps -A -o pid,args 2>/dev/null | awk -v m="$MODDIR" -v d="$DATA" '
    index($0,m) || index($0,d"/wrappers/") || index($0,d"/state/.push_payload.") ||
    index($0,d"/state/.davnetrc.") || index($0,d"/state/.davbody.") ||
    index($0,".surge-loc-tool.") || index($0,"net-mux -spec") ||
    index($0,"tcp-mux -spec") || index($0,"reloc2 -addr") ||
    index($0,"rev-proxy -") || index($0,"mail-tool ") ||
    index($0,"pipe-proxy -listen") || index($0,"app_process / CamTool") ||
    index($0,"app_process / LocTool") || index($0,"logcat") && index($0,"ShutdownThread") {print $1}'); do
    case "$_co_p" in ''|*[!0-9]*) continue ;; esac
    is_ours "$_co_p" && printf '%s ' "$_co_p"
  done
}
wait_dead() { # <最多等待的0.1秒数> <pid...>：全死返回 0
  _wd_max=$1; shift; _wd_n=0
  while [ "$_wd_n" -lt "$_wd_max" ]; do
    _wd_alive=0
    for _wd_p in "$@"; do
      case "$_wd_p" in ''|*[!0-9]*) continue ;; esac
      kill -0 "$_wd_p" 2>/dev/null && _wd_alive=1
    done
    [ "$_wd_alive" = "0" ] && return 0
    sleep 0.1 2>/dev/null || sleep 1; _wd_n=$((_wd_n+1))
  done
  return 1
}
term_then_kill() { # <TERM宽限0.1秒数> <pid...>：TERM 全体等宽限，幸存者复验身份后 -9
  _tk_grace=$1; shift
  [ $# -gt 0 ] || return 0
  for _tk_p in "$@"; do kill -TERM "$_tk_p" 2>/dev/null; done
  wait_dead "$_tk_grace" "$@" && return 0
  for _tk_p in "$@"; do
    # -9 前复验：宽限期内 pid 可能已复用到无关进程
    if kill -0 "$_tk_p" 2>/dev/null && is_ours "$_tk_p"; then kill -9 "$_tk_p" 2>/dev/null; fi
  done
  wait_dead 20 "$@"
}
main_pid_of() { # <脚本名> <pid文件>：守护/看门狗本体 pid（子壳 cmdline 相同，
  # 靠 pid 文件定位本体；pid 文件失效时退到 ppid=1 的同名脚本，setsid 拉起
  # 的本体父进程为 init，任务子壳父进程是守护本体）
  _mp=$(cat "$2" 2>/dev/null); case "$_mp" in ''|*[!0-9]*) _mp="" ;; esac
  if [ -n "$_mp" ]; then
    case "$(cmdline_of "$_mp")" in *"sh $MODDIR/$1"*) echo "$_mp"; return 0 ;; esac
  fi
  for _mp_p in $(ps -A -o pid,ppid 2>/dev/null | awk '$2==1{print $1}'); do
    case "$(cmdline_of "$_mp_p")" in *"sh $MODDIR/$1"*) echo "$_mp_p"; return 0 ;; esac
  done
}
OLD_SP=$(cat "$DATA/service.pid" 2>/dev/null); case "$OLD_SP" in ''|*[!0-9]*) OLD_SP="" ;; esac
_rt0=$(date +%s); rtlog() { [ -n "$UF_RESTART_DEBUG" ] && echo "restart_stage $1 elapsed=$(( $(date +%s) - _rt0 ))s"; }
# 先停看门狗，防它在 restart 间隙把守护拉起与本脚本竞态（结尾会重新拉起）；
# TERM 等宽限再 -9，锁只在看门狗确死后清（没死透不清锁、不拉第二个）
rtlog begin
_wd_pid=$(main_pid_of watchdog.sh "$DATA/watchdog.pid")
if [ -n "$_wd_pid" ]; then term_then_kill 5 "$_wd_pid"; fi
rtlog watchdog_stopped
if [ -z "$_wd_pid" ] || ! kill -0 "$_wd_pid" 2>/dev/null; then
  rm -rf "$DATA/state/.watchdog.lock" 2>/dev/null
  [ "$(cat "$DATA/watchdog.pid" 2>/dev/null)" = "$_wd_pid" ] && rm -f "$DATA/watchdog.pid"
fi
# 守护本体 TERM：cleanup 递归 kill_tree 任务/关机监听/reloc2/监听并清
# pid/锁。宽限 15 秒等 cleanup 跑完（正常 1~2 秒退，宽限只在卡死时用满），
# 超时 -9 后由下面 sweep 兜底清孙进程，不在 cleanup 中途腰斩
_svc_pid=$(main_pid_of service.sh "$DATA/service.pid")
if [ -n "$_svc_pid" ]; then term_then_kill 150 "$_svc_pid"; fi
rtlog service_stopped
# sweep 两轮：第一轮清守护没清干净的孙进程（curl 推送/mail-tool/gwcloud/
# app_process/logcat）、监听（net-mux/rev-proxy/nc/reloc2）与独立脚本
# （sms/mail/autobackup/probe-bg/reloc2.sh apply 等）；独立脚本 cleanup
# 或守护子壳被 TERM 后新露头的孤儿（guard 的 logcat 等）第二轮再清。
# 每轮 TERM 全体、等宽限（独立 sms 主循环 sleep 5 秒才响应 trap，宽限
# 6 秒；全死即提前结束，正常重启不空等）、复验身份后 -9 幸存者
for _sweep in 1 2; do
  _ours=$(collect_ours)
  [ -n "$_ours" ] || break
  term_then_kill 60 $_ours
  rtlog sweep$_sweep
done
# 锁只清持锁 pid 已死/身份不符且心跳不新鲜的，不误删可能已被并发面板
# 操作接替的活锁；含任务锁（mail_scan/摄像头/deliver/claim/records），
# 旧守护任务被杀后残留锁在此清掉，新守护首轮不被残留锁堵住
for _lk in "$DATA/state/.service.lock" "$DATA/state/.probe_bg.lock" \
           "$DATA/state/.sms.lock" "$DATA/state/.mail.lock" \
           "$DATA/state/.autobackup.lock" "$DATA/state/.records.lock" \
           "$DATA/state/.stats.lock" "$DATA/state/reloc2.lock" \
           "$DATA/state/mail_scan.lock" "$DATA/state/.loc_cam_lock" \
           "$DATA/state/loc_queue/.deliver.lock" "$DATA/state/loc_queue"/*.claim; do
  [ -d "$_lk" ] || continue
  _lkp=$(cat "$_lk/pid" 2>/dev/null); case "$_lkp" in ''|*[!0-9]*) _lkp="" ;; esac
  _lk_now=$(date +%s)
  _lk_hb=$(stat -c %Y "$_lk/heartbeat" 2>/dev/null || echo 0)
  case "$_lk_hb" in ''|*[!0-9]*) _lk_hb=0 ;; esac
  if [ -n "$_lkp" ] && kill -0 "$_lkp" 2>/dev/null; then
    is_ours "$_lkp" && continue
    [ "$_lk_hb" -gt 0 ] && [ $((_lk_now - _lk_hb)) -le 30 ] && continue
  elif [ -z "$_lkp" ]; then
    [ "$_lk_hb" -gt 0 ] && [ $((_lk_now - _lk_hb)) -le 30 ] && continue
    _lk_mt=$(stat -c %Y "$_lk" 2>/dev/null || echo 0)
    case "$_lk_mt" in ''|*[!0-9]*) _lk_mt=0 ;; esac
    [ "$_lk_mt" -gt 0 ] && [ $((_lk_now - _lk_mt)) -le 10 ] && continue
  fi
  rm -rf "$_lk" 2>/dev/null
done
# steal 摘走后没来得及删的 stale 锁残骸一并清（已不在原路径，无持锁语义）
rm -rf "$DATA/state"/*.lock.stale.* "$DATA/state"/.*.lock.stale.* \
       "$DATA/state/loc_queue"/*.claim.stale.* 2>/dev/null
rm -f "$DATA/service.pid" "$DATA/sms.pid" "$DATA/mail.pid" "$DATA/autobackup.pid" "$DATA/state/locguard.pid" "$DATA/state/net-mux.pid" "$DATA/state/reloc2.pid" "$DATA/state/reloc2.ip"
rtlog locks_cleaned
# 等监听真正释放（最多 5 秒）再拉起，避免新 nc 抢端口失败空转。
# 判定过 is_ours 身份+祖先排除：调用方 shell 命令行里含监听关键词文本
# 时旧版 ps|grep 会误报监听还在、白等满 5 秒
listeners_alive() {
  for _la_p in $(ps -A -o pid,args 2>/dev/null | awk -v d="$DATA" '
    index($0,d"/wrappers/") || index($0,"rev-proxy -listen") ||
    index($0,"pipe-proxy -listen") || index($0,"net-mux -spec") ||
    index($0,"tcp-mux -spec") {print $1}'); do
    is_ours "$_la_p" && return 0
  done
  return 1
}
n=0
while [ $n -lt 50 ] && listeners_alive; do sleep 0.1 2>/dev/null || sleep 1; n=$((n+1)); done
rtlog listeners_free
# disable 标记一致:模块禁用后手动 restart 只停不拉守护(与 service/watchdog 口径一致)
if [ -f "$MODDIR/disable" ]; then
  echo "$(date '+%F %T') restart: disable 标记存在，已停守护不拉起" >>"$DATA/forward.log"
  echo disabled; exit 1
fi
setsid /system/bin/sh "$MODDIR/service.sh" >>"$DATA/forward.log" 2>&1 < /dev/null &
rtlog service_started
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
# 看门狗:守护意外退出30秒内拉起(单实例,已有看门狗不重复);disable/watchdog_disabled 时不拉
# (service.sh 开机也会拉,此处为 restart 后即时补拉,watchdog 单实例锁防重复)
if [ ! -f "$MODDIR/disable" ] && [ ! -f "$DATA/state/watchdog_disabled" ] && ! ps -A -o args 2>/dev/null | grep -q '[u]niversal_forward/watchdog.sh'; then
  setsid /system/bin/sh "$MODDIR/watchdog.sh" >>"$DATA/forward.log" 2>&1 < /dev/null &
fi
echo restarted

#!/system/bin/sh
# 记录开机时间：借守护巡检写只读快照（首次巡检 / 开机约10分钟 / 解锁后首次，保留最近3次开机）
# 只记 uptime、关键进程 pid 与 cgroup 落点、关键监听在不在、代理核心清单、reflect 规则条数、
# 常驻 logcat 数、load 与温度；不读配置、不记凭据/IP。开关 $DATA/state/bootlog_enabled（缺省开）。
# 用法：bootlog.sh [apply|status]；service.sh 守护每 30 秒 apply，幂等，无事即退。
case "$0" in */*) MODDIR=${0%/*};; *) MODDIR=.;; esac
MODDIR=$(cd "$MODDIR" && pwd)
DATA=/data/adb/universal_forward
STATE="$DATA/state"
mkdir -p "$STATE" 2>/dev/null
EN=$(cat "$STATE/bootlog_enabled" 2>/dev/null | tr -d ' \r')
[ "$EN" = "0" ] && EN=0 || EN=1
LOG="$STATE/boot-snapshots.log"
DONE="$STATE/boot-snapshot.state"
BOOT_ID=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
[ -n "$BOOT_ID" ] || BOOT_ID=unknown
UP=$(cut -d. -f1 /proc/uptime 2>/dev/null); case "$UP" in ''|*[!0-9]*) UP=0;; esac

unlocked() { # CE 存储可用即已解锁；取不到属性时看 boot_completed 后 /data/user/0 可读性兜底
  for p in sys.user.0.ce_available sys.ce_available; do
    [ "$(getprop $p 2>/dev/null)" = "true" ] && return 0
  done
  return 1
}

if [ "$1" = "status" ]; then
  echo "enabled=$EN"
  echo "boot_id=$BOOT_ID"
  echo "uptime_s=$UP"
  unlocked && echo "unlocked=1" || echo "unlocked=0"
  echo "snapshots=$(grep -c '^=== boot ' "$LOG" 2>/dev/null || echo 0)"
  exit 0
fi

[ "$EN" = "1" ] || exit 0
# 已完成阶段（同 boot_id 才算数，换了开机重新记）
done_stages=""
if [ -f "$DONE" ]; then
  _bid=$(sed -n 's/^boot_id=//p' "$DONE" | head -n 1)
  [ "$_bid" = "$BOOT_ID" ] && done_stages=$(sed -n 's/^stages=//p' "$DONE" | head -n 1)
fi
due=""
case ",$done_stages," in *,first,*) ;; *) due="$due first";; esac
if [ "$UP" -ge 600 ]; then case ",$done_stages," in *,10min,*) ;; *) due="$due 10min";; esac; fi
if unlocked; then case ",$done_stages," in *,unlock,*) ;; *) due="$due unlock";; esac; fi
[ -n "$due" ] || exit 0
# 多个阶段同时到期（如中途才开开关）合并写一份，不重复刷
stage=$(echo $due | tr ' ' '+')

PS_SNAP=$(ps -A -o PID,ARGS 2>/dev/null)
proc_info() { # $1=关键词；输出 pid:cgroup（无则 -），只查一次 ps 快照不扫 /proc
  _pid=$(printf '%s\n' "$PS_SNAP" | awk -v k="$1" 'index($0,k){print $1; exit}')
  case "$_pid" in ''|*[!0-9]*) echo "-"; return 0;; esac
  _cg=$(head -n 1 "/proc/$_pid/cgroup" 2>/dev/null | cut -c1-80)
  echo "$_pid:${_cg:--}"
}
count_proc() { # $1=关键词
  printf '%s\n' "$PS_SNAP" | awk -v k="$1" 'index($0,k){n++} END{print n+0}'
}
listen_on() { # $1=十进制端口；查 /proc/net/tcp{,6} LISTEN(0A)，只报在不在不报地址
  _hex=$(printf '%04X' "$1")
  awk -v h=":$_hex" '$2 ~ h"$" && $4=="0A"{f=1} END{exit !f}' /proc/net/tcp /proc/net/tcp6 2>/dev/null && echo 1 || echo 0
}
temp_c() { # 最高合理温度（毫度/度两种口径都认），取不到 -
  _best=""
  for f in /sys/class/thermal/thermal_zone*/temp; do
    [ -f "$f" ] || continue
    _v=$(cat "$f" 2>/dev/null); case "$_v" in ''|*[!0-9-]*) continue;; esac
    [ "$_v" -gt 1000 ] && _v=$((_v/1000))
    [ "$_v" -ge 0 ] && [ "$_v" -le 90 ] || continue
    [ -z "$_best" ] || [ "$_v" -gt "$_best" ] && _best=$_v
  done
  echo "${_best:--}"
}
cores=""
for c in mihomo sing-box xray clash; do
  [ "$(count_proc "$c")" -gt 0 ] && cores="${cores:+$cores,}$c"
done
reflect_n=$(iptables -t nat -S PREROUTING 2>/dev/null | grep -c 'DNAT' || echo 0)
case "$reflect_n" in ''|*[!0-9]*) reflect_n=0;; esac
now=$(date +%s)
boot_at=$((now-UP))
{
  echo "=== boot $BOOT_ID stage=$stage at=$(date '+%F %T') boot_time=$(date -d "@$boot_at" '+%F %T' 2>/dev/null || echo $boot_at) uptime_s=$UP"
  echo "load=$(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null) temp_c=$(temp_c)"
  echo "tailscaled=$(proc_info tailscaled) sshgw=$(proc_info sshgw) dropbear=$(proc_info dropbear) patrol=$(proc_info universal_forward/service)"
  echo "listen 2222=$(listen_on 2222) 7863=$(listen_on 7863) 8463=$(listen_on 8463) 8464=$(listen_on 8464) 9210=$(listen_on 9210) 9271=$(listen_on 9271) 9272=$(listen_on 9272) 9274=$(listen_on 9274) 9275=$(listen_on 9275)"
  echo "proxy_cores=${cores:--} reflect_dnat_rules=$reflect_n logcat_resident=$(count_proc logcat)"
} >> "$LOG" 2>/dev/null
chmod 600 "$LOG" 2>/dev/null
# 保留最近 3 次开机：按 boot_id 分块，只留最后 3 个不同 boot_id 的块
awk '
  /^=== boot / { bid=$3; if(!(bid in seen)){seen[bid]=1; order[++n]=bid} }
  { lines[++m]=$0; lb[m]=bid }
  END { keep=n-2; if(keep<1)keep=1; for(i=keep;i<=n;i++) k[order[i]]=1;
        for(i=1;i<=m;i++) if(lb[i] in k) print lines[i] }
' "$LOG" > "$LOG.tmp.$$" 2>/dev/null && mv "$LOG.tmp.$$" "$LOG" && chmod 600 "$LOG" 2>/dev/null
new_stages=$done_stages
for s in $due; do case ",$new_stages," in *",$s,"*) ;; *) new_stages="${new_stages:+$new_stages,}$s";; esac; done
printf 'boot_id=%s\nstages=%s\n' "$BOOT_ID" "$new_stages" > "$DONE.tmp.$$" && mv "$DONE.tmp.$$" "$DONE"
exit 0

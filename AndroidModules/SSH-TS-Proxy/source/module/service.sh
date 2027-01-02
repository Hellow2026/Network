#!/system/bin/sh
# 开机自启守护：崩溃自动重启。两种入口共用同一守护（单实例锁防重复）：
#   service.sh bfu  <- post-fs-data.sh 解锁前拉起，不等 sys.boot_completed
#   service.sh      <- late_start 阶段拉起，等开机完成（BFU 关时走这条；BFU 开时锁已被占直接退出）
MODDIR=/data/adb/modules/ts_ssh_gateway
DATA=/data/adb/ts_ssh_gateway/ssh
ROOT=/data/adb/ts_ssh_gateway
MODE=${1:-late}
mkdir -p "$DATA/logs" "$ROOT/logs" "$ROOT/ts/run" "$ROOT/ts/state"
exec >> "$DATA/logs/daemon.log" 2>&1

# 单实例锁：mkdir 原子占锁；锁里记 pid+boot_id，重启后 boot_id 变了自动判旧锁失效
LOCK="$ROOT/daemon.lock"
BOOT_ID=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
acquire_lock() {
  N=0
  while [ $N -lt 5 ]; do
    if mkdir "$LOCK" 2>/dev/null; then
      echo $$ > "$LOCK/pid"
      echo "$BOOT_ID" > "$LOCK/boot_id"
      return 0
    fi
    OP=$(cat "$LOCK/pid" 2>/dev/null)
    OB=$(cat "$LOCK/boot_id" 2>/dev/null)
    if [ -z "$OP" ]; then sleep 1; N=$((N+1)); continue; fi
    if [ "$OB" = "$BOOT_ID" ] && [ -d "/proc/$OP" ] && \
       tr '\0' ' ' < "/proc/$OP/cmdline" 2>/dev/null | grep -q "ts_ssh_gateway/service.sh"; then
      return 1
    fi
    rm -rf "$LOCK"
    N=$((N+1))
  done
  return 1
}
if ! acquire_lock; then
  echo "$(date '+%F %T') daemon already running (mode=$MODE), exit"
  exit 0
fi
trap 'rm -rf "$LOCK"' EXIT INT TERM

mkdir -p "$ROOT/logs"; echo "$(date '+%F %T') [事件] 守护 启动：模式=$MODE" >> "$ROOT/logs/events.log"
echo "$(date '+%F %T') daemon start mode=$MODE boot_completed=$(getprop sys.boot_completed) ce_available=$(getprop sys.user.0.ce_available)"
if [ "$MODE" != "bfu" ]; then
  while [ "$(getprop sys.boot_completed)" != "1" ]; do sleep 5; done
  sleep 5
fi
sh "$MODDIR/ctl.sh" init
BOOTED=0
while true; do
  EN=$(cat "$DATA/enabled" 2>/dev/null)
  AS=$(cat "$DATA/autostart" 2>/dev/null)
  if [ "$EN" = "1" ]; then
    if [ "$BOOTED" = "0" ] && [ "$AS" != "1" ]; then
      echo "$(date '+%F %T') autostart off, skip boot start"
      # 等手动开启（ctl start 直接拉起）或改开自启/关开关
      while [ ! -f "$DATA/ssh.pid" ]; do
        sleep 10
        [ "$(cat "$DATA/autostart" 2>/dev/null)" = "1" ] && break
        [ "$(cat "$DATA/enabled" 2>/dev/null)" != "1" ] && break
      done
      EN=$(cat "$DATA/enabled" 2>/dev/null)
    fi
    P=$(cat "$DATA/ssh.pid" 2>/dev/null)
    if [ "$EN" = "1" ] && { [ -z "$P" ] || ! tr '\0' ' ' < "/proc/$P/cmdline" 2>/dev/null | grep -q sshgw; }; then
      echo "$(date '+%F %T') starting sshgw ce_available=$(getprop sys.user.0.ce_available)"
      GW_START_REASON="守护检测到 sshgw 不在，自动拉起" sh "$MODDIR/ctl.sh" start >/dev/null 2>&1
    fi
  fi
  # Tailscale 守护：开关开且（已过开机或自启开）时保活 tailscaled
  TEN=$(cat "$ROOT/ts_enabled" 2>/dev/null); TAS=$(cat "$ROOT/ts_autostart" 2>/dev/null)
  if [ "$TEN" = "1" ] && { [ "$BOOTED" = "1" ] || [ "$TAS" = "1" ]; }; then
    TP=$(cat "$ROOT/ts/run/tailscaled.pid" 2>/dev/null)
    if [ -z "$TP" ] || ! tr '\0' ' ' < "/proc/$TP/cmdline" 2>/dev/null | grep -q tailscaled; then
      echo "$(date '+%F %T') starting tailscaled"
      TS_START_REASON="守护检测到 tailscaled 不在，自动拉起" sh "$MODDIR/ctl.sh" ts-start >/dev/null 2>&1
    fi
  fi
  # Taildrop 自动接收：解锁后且开关开时，每轮把收件箱文件落到 Download
  TP2=$(cat "$ROOT/ts/run/tailscaled.pid" 2>/dev/null)
  if [ "$(cat "$ROOT/taildrop_auto" 2>/dev/null)" = "1" ] && [ -n "$TP2" ] && [ -d "/proc/$TP2" ] && [ "$(getprop sys.user.0.ce_available)" = "true" ] && [ -d /sdcard/Download ]; then
    timeout 10 "$MODDIR/bin/tailscale" file get --conflict=rename /sdcard/Download >/dev/null 2>&1
  fi
  BOOTED=1
  # KSU 列表介绍红绿灯状态（SSH 端口/尾网/BFU），内容不变不写文件
  sh "$MODDIR/ctl.sh" update-desc >/dev/null 2>&1
  sleep 15
done

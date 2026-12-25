#!/system/bin/sh
# 开机自启守护：等开机完成 + 尾网就绪后，按 autostart/enabled 拉起，崩溃自动重启
MODDIR=/data/adb/modules/workbuddy_gateway
DATA=/data/adb/workbuddy_gateway
# TS CLI:优先新合并模块,旧 Shellscaled 只在新模块不存在时兜底
ts_ip() { if [ -x /data/adb/modules/ts_ssh_gateway/bin/tailscale ]; then /data/adb/modules/ts_ssh_gateway/bin/tailscale ip -4 2>/dev/null | head -1; elif [ -x /data/adb/modules/shellscaled/bin/tailscale ]; then /data/adb/modules/shellscaled/bin/tailscale ip -4 2>/dev/null | head -1; fi; }
mkdir -p "$DATA/logs"
exec >> "$DATA/logs/daemon.log" 2>&1
echo "$(date '+%F %T') daemon start"
while [ "$(getprop sys.boot_completed)" != "1" ]; do sleep 5; done
sleep 10
sh "$MODDIR/ctl.sh" init
# 模块列表介绍动态刷新（运行时间/内存等），desc-loop 自带防重复
nohup sh "$MODDIR/ctl.sh" desc-loop >/dev/null 2>&1 &
N=0
while true; do
  EN=$(cat "$DATA/enabled" 2>/dev/null)
  AS=$(cat "$DATA/autostart" 2>/dev/null)
  # 开机后首次：autostart 关则不自动拉起（手动开过后 enabled 变化由 ctl 直接启停）
  if [ "$EN" = "1" ]; then
    if [ "$N" -eq 0 ] && [ "$AS" != "1" ]; then
      echo "$(date '+%F %T') autostart off, skip boot start"
      # 等手动开启：ctl start 会直接拉起，这里只做崩溃守护需等进程出现过
      # 等真进程出现，不看 pid 文件（重启后残留旧 pid 文件会误判已手动开启）
      while ! { P0=$(cat "$DATA/wb.pid" 2>/dev/null); [ -n "$P0" ] && tr '\0' ' ' < "/proc/$P0/cmdline" 2>/dev/null | grep -q wb2api; }; do
        sleep 10
        # 等待期间用户改开自启/关网关都要能退出等待,不能卡死到手动启动
        [ "$(cat "$DATA/autostart" 2>/dev/null)" = "1" ] && break
        [ "$(cat "$DATA/enabled" 2>/dev/null)" != "1" ] && break
      done
      EN=$(cat "$DATA/enabled" 2>/dev/null)
    fi
    P=$(cat "$DATA/wb.pid" 2>/dev/null)
    if [ "$EN" = "1" ] && { [ -z "$P" ] || ! tr '\0' ' ' < "/proc/$P/cmdline" 2>/dev/null | grep -q wb2api; }; then
      echo "$(date '+%F %T') starting wb2api"
      sh "$MODDIR/ctl.sh" start >/dev/null 2>&1
      # ctl start 会把 enabled 写 1；若用户刚关，上面 EN 已挡住
    fi
    # 尾网 IP 变了则重启转发
    IP=$(cat "$DATA/host" 2>/dev/null | head -1)
    # 自定义域名绑不了，绑定仍看尾网地址；自定义本机IP才按它比对
    case "$IP" in ''|*[!0-9.]*) IP=$(ts_ip);;
      *) ip -4 -o addr show 2>/dev/null | awk '{split($4,a,"/");print a[1]}' | grep -qx "$IP" || IP=$(ts_ip);;
    esac
    [ -n "$IP" ] || IP=$(ip -4 -o addr show scope global 2>/dev/null | awk '$2 ~ /^(wlan|eth|ap)/ {split($4,a,"/"); print a[1]; exit}')
    OLD=$(cat "$DATA/fwd.ip" 2>/dev/null)
    FP=$(cat "$DATA/fwd.pid" 2>/dev/null)
    CPORT=$(sed -n 's/.*"listen"[[:space:]]*:[[:space:]]*"[^"]*:\([0-9][0-9]*\)".*/\1/p' "$DATA/config.json" 2>/dev/null | head -1)
    FPORT=$(cat "$DATA/fwd.port" 2>/dev/null)
    if [ "$EN" = "1" ] && [ -n "$IP" ] && { [ "$IP" != "$OLD" ] || [ "$CPORT" != "$FPORT" ] || [ -z "$FP" ] || ! tr '\0' ' ' < "/proc/$FP/cmdline" 2>/dev/null | grep -q fwd.sh; }; then
      if [ -n "$FP" ] && tr '\0' ' ' < "/proc/$FP/cmdline" 2>/dev/null | grep -q fwd.sh; then kill "$FP" 2>/dev/null; fi
      rm -f "$DATA/fwd.pid"
      sh "$MODDIR/ctl.sh" start >/dev/null 2>&1
    fi
  fi
  N=$((N+1))
  if [ $((N % 120)) -eq 0 ]; then sh "$MODDIR/ctl.sh" cleanup >/dev/null 2>&1; fi
  sleep 15
done

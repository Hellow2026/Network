#!/system/bin/sh
# 转发到当前配置端口（改端口后自动跟随）
P=$(sed -n 's/.*"listen"[[:space:]]*:[[:space:]]*"[^"]*:\([0-9][0-9]*\)".*/\1/p' /data/adb/workbuddy_gateway/config.json 2>/dev/null | head -1)
case "$P" in ''|*[!0-9]*) P=7863;; esac
exec /data/adb/ksu/bin/busybox nc 127.0.0.1 "$P"

#!/system/bin/sh
# BFU 解锁前启动：post-fs-data 阶段（阻塞阶段，只后台拉起守护就返回，不等开机完成/解锁）
# 数据与二进制都在 /data/adb（设备加密区），解锁前可读；尾网 IP 出现后服务端 10 秒轮询自动补监听
MODDIR=${0%/*}
[ -d "$MODDIR" ] || MODDIR=/data/adb/modules/ts_ssh_gateway
DATA=/data/adb/ts_ssh_gateway/ssh
[ -e "$MODDIR/disable" ] && exit 0
[ -e "$MODDIR/remove" ] && exit 0
# bfu_enabled 缺省视为开（ctl init 会落盘为 1）；明确为 0 才不走解锁前启动
[ "$(cat "$DATA/bfu_enabled" 2>/dev/null)" = "0" ] && exit 0
mkdir -p "$DATA/logs" 2>/dev/null
nohup sh "$MODDIR/service.sh" bfu >> "$DATA/logs/daemon.log" 2>&1 &
exit 0

#!/system/bin/sh
# 尾网 SSH 网关（Tailscale + SSH 合并模块）
# 数据 /data/adb/ts_ssh_gateway，模块更新不覆盖。
# 首次安装自动迁移：Shellscaled 的尾网状态（节点身份/Serve 配置不变）、
# SSH 网关的公钥/密码/主机密钥（指纹不变）。迁移只复制，不删旧数据。
ROOT=/data/adb/ts_ssh_gateway
mkdir -p "$ROOT/ssh/logs" "$ROOT/ssh/home" "$ROOT/ts/state" "$ROOT/ts/run" "$ROOT/logs"
if [ ! -f "$ROOT/ts/state/tailscaled.state" ] && [ -f /data/adb/shellscaled/state/tailscaled.state ]; then
  cp -a /data/adb/shellscaled/state/. "$ROOT/ts/state/" 2>/dev/null
  ui_print "- 已迁移 Shellscaled 尾网状态（节点身份与 Serve 保持不变）"
fi
if [ ! -s "$ROOT/ssh/authorized_keys" ] && [ -d /data/adb/ssh_gateway ]; then
  for f in authorized_keys password_hash host_key enabled autostart port password_enabled bind_all bfu_enabled; do
    [ -f "/data/adb/ssh_gateway/$f" ] && cp -a "/data/adb/ssh_gateway/$f" "$ROOT/ssh/$f" 2>/dev/null
  done
  ui_print "- 已迁移 SSH 网关配置（公钥/密码/主机指纹保持不变）"
fi
# 旧模块下次开机停用，避免两个 tailscaled 抢同一节点身份/两个 SSH 抢端口
for m in shellscaled ssh_gateway; do
  if [ -d "/data/adb/modules/$m" ]; then
    touch "/data/adb/modules/$m/disable" 2>/dev/null
    ui_print "- 已停用旧模块 $m（下次重启生效，可在 KSU 里重新启用回退）"
  fi
done
chmod 700 "$ROOT" "$ROOT/ssh" "$ROOT/ts" "$ROOT/ts/state" "$ROOT/ts/run" "$ROOT/logs" 2>/dev/null
chmod 600 "$ROOT/ts/state/tailscaled.state" "$ROOT/ssh/authorized_keys" "$ROOT/ssh/password_hash" "$ROOT/ssh/host_key" 2>/dev/null
chmod 600 "$ROOT/ssh/host_key.db" 2>/dev/null
set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm "$MODPATH/bin/sshgw" 0 0 0755
set_perm "$MODPATH/bin/dropbear" 0 0 0755
set_perm "$MODPATH/bin/dropbearkey" 0 0 0755
set_perm "$MODPATH/bin/sftp-server" 0 0 0755
set_perm "$MODPATH/bin/tailscaled" 0 0 0755
set_perm "$MODPATH/bin/tailscale" 0 0 0755
set_perm "$MODPATH/ctl.sh" 0 0 0755
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/post-fs-data.sh" 0 0 0755
ui_print "- 尾网 SSH 网关已安装，重启后生效"
ui_print "- 一个面板管尾网+SSH，不用再两个模块来回切"

#!/system/bin/sh
# 数据在 /data/adb/workbuddy_gateway，模块更新不覆盖；只补权限与默认配置
mkdir -p /data/adb/workbuddy_gateway/auths /data/adb/workbuddy_gateway/data /data/adb/workbuddy_gateway/logs
chmod 700 /data/adb/workbuddy_gateway /data/adb/workbuddy_gateway/auths /data/adb/workbuddy_gateway/data /data/adb/workbuddy_gateway/logs
set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm "$MODPATH/bin/wb2api" 0 0 0755
set_perm "$MODPATH/ctl.sh" 0 0 0755
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/fwd.sh" 0 0 0755
ui_print "- WorkBuddy 网关已安装，数据目录 /data/adb/workbuddy_gateway"
ui_print "- 重启后自动启动，api_key 在模块面板查看"

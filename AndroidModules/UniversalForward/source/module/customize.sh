#!/system/bin/sh
# 通用转发 universal_forward 安装脚本：权限 + 旧 surge_forward 数据迁移（旧目录保留作回退）
# surge_forward 为改名前旧路径，仅迁移兼容引用。

ui_print "- 通用转发 universal_forward"

# 旧数据迁移：新数据目录无四功能配置、旧目录有时自动迁，旧目录不删
NEW_DATA=/data/adb/universal_forward
OLD_DATA=/data/adb/surge_forward
mkdir -p "$NEW_DATA/state" 2>/dev/null
# 逐文件迁移：新目录缺哪个迁哪个，已有文件不覆盖（任一配置存在不再整段跳过）
_mig=0
for f in mappings.conf sms.conf webdav.conf reflect.conf; do
  if [ ! -f "$NEW_DATA/$f" ] && [ -f "$OLD_DATA/$f" ]; then cp "$OLD_DATA/$f" "$NEW_DATA/$f" && chmod 600 "$NEW_DATA/$f" && _mig=1; fi
done
for f in stats.conf route-memory.conf loc_history.txt loc_last.txt reloc-state.json; do
  if [ ! -f "$NEW_DATA/state/$f" ] && [ -f "$OLD_DATA/state/$f" ]; then
    cp "$OLD_DATA/state/$f" "$NEW_DATA/state/$f" && chmod 600 "$NEW_DATA/state/$f" && _mig=1
  fi
done
[ "$_mig" = 1 ] && ui_print "- 已从旧 surge_forward 迁移配置（旧目录保留作回退）"

set_perm_recursive "$MODPATH" 0 0 0755 0644
for f in service.sh restart.sh watchdog.sh reloc2.sh action.sh forward.sh mail.sh sms.sh autobackup.sh probe-bg.sh stats.sh common.sh gwcloud.sh reflect.sh bootlog.sh; do
  [ -f "$MODPATH/$f" ] && set_perm "$MODPATH/$f" 0 0 0755
done
for f in bin/reloc2 bin/rev-proxy bin/mail-tool bin/net-mux; do
  [ -f "$MODPATH/$f" ] && set_perm "$MODPATH/$f" 0 0 0755
done

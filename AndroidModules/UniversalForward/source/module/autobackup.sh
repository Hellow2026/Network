#!/system/bin/sh
# 每周自动备份：只备通用转发用户配置（mappings/sms/reflect/webdav.conf + 统计），保留最近 3 份
case "$0" in */*) MODDIR=${0%/*};; *) MODDIR=.;; esac
MODDIR=$(cd "$MODDIR" && pwd)
. "$MODDIR/common.sh"
GW_DIR=$(gw_local_dir)
EN_FILE="$STATE/autobackup_enabled"
LAST_FILE="$STATE/autobackup_last"
PENDING_FILE="$STATE/autobackup_cloud_pending" # 云上传失败待补传的本地包路径
FAIL_FILE="$STATE/autobackup_fail_last" # 生成/落盘失败时刻:24小时内不重试,防每小时生成新包堆积
WEEK=604800
autobackup_init() { # 首次运行：开关默认开；上次时间以最新已有备份为准（没有则以现在为准），满 7 天再自动备份
  GW_DIR=$(gw_local_dir)
  [ -f "$EN_FILE" ] || echo 1 > "$EN_FILE"
  if [ ! -f "$LAST_FILE" ]; then
    # 只认自动备份命名（时间戳名）定上次时间，手动备份（backup- 前缀）不抑制自动周期
    latest=$(ls -t "$GW_DIR"/[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9].tar.gz "$GW_DIR"/[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9].tar.gz.enc 2>/dev/null | head -n 1)
    if [ -n "$latest" ]; then
      stat -c %Y "$latest" > "$LAST_FILE" 2>/dev/null || date +%s > "$LAST_FILE"
    else
      date +%s > "$LAST_FILE"
    fi
  fi
}
move_out() { # <src> <dst> 跨文件系统 mv 拷完可能因 setfilecon 失败返回非零但 dst 已完整:按大小判真假,残缺才删 dst
  _mo_src=$1; _mo_dst=$2; _mo_sz=$(stat -c %s "$_mo_src" 2>/dev/null || echo 0)
  if mv "$_mo_src" "$_mo_dst" 2>/dev/null; then return 0; fi
  if [ -f "$_mo_dst" ] && [ "$(stat -c %s "$_mo_dst" 2>/dev/null || echo -1)" = "$_mo_sz" ] && [ "$_mo_sz" != "0" ]; then
    rm -f "$_mo_src"; return 0
  fi
  rm -f "$_mo_dst"; return 1
}
do_backup() {
  GW_DIR=$(gw_local_dir)
  mkdir -p "$GW_DIR" || return 1
  [ -e "$DATA/sms.conf" ] || [ -e "$DATA/mappings.conf" ] || { ops "自动备份失败 无四功能配置"; return 1; }
  ts=$(date +%Y%m%d-%H%M%S)
  while [ -e "$GW_DIR/$ts.tar.gz" ] || [ -L "$GW_DIR/$ts.tar.gz" ] || [ -e "$GW_DIR/$ts.tar.gz.enc" ] || [ -L "$GW_DIR/$ts.tar.gz.enc" ] || [ -e "$GW_DIR/backup-$ts.tar.gz" ] || [ -L "$GW_DIR/backup-$ts.tar.gz" ] || [ -e "$GW_DIR/backup-$ts.tar.gz.enc" ] || [ -L "$GW_DIR/backup-$ts.tar.gz.enc" ]; do
    sleep 1; ts=$(date +%Y%m%d-%H%M%S)
  done
  mkdir -p "$STATE" 2>/dev/null
  rm -f "$STATE"/.backup-*.tar.gz.tmp "$STATE"/.backup-*.tar.gz.enc.tmp 2>/dev/null
  tmp="$STATE/.backup-$ts.tar.gz.tmp"
  out="$GW_DIR/$ts.tar.gz"
  rm -f "$tmp"
  # 先复制到临时快照再打包：打包期间配置被面板改写不会打出半新半旧/读到截断文件；
  # 快照内路径保持 data/adb/universal_forward/... 与恢复口径一致。不存在则跳过
  snap="$STATE/.backup-snap.$$"
  rm -rf "$snap"; mkdir -p "$snap/data/adb/universal_forward/state" || { rm -rf "$snap"; ops "自动备份失败 快照目录创建失败"; return 1; }
  extra=""
  for p in mappings.conf sms.conf reflect.conf webdav.conf; do
    if [ -L "$DATA/$p" ]; then rm -rf "$snap"; ops "自动备份失败 配置 $p 是符号链接，已拒绝"; return 1; fi
    if [ -e "$DATA/$p" ]; then
      cp "$DATA/$p" "$snap/data/adb/universal_forward/$p" || { rm -rf "$snap"; ops "自动备份失败 快照复制 $p 失败"; return 1; }
      extra="$extra data/adb/universal_forward/$p"
    fi
  done
  if [ -L "$DATA/state/stats.conf" ]; then rm -rf "$snap"; ops "自动备份失败 stats.conf 是符号链接，已拒绝"; return 1; fi
  if [ -e "$DATA/state/stats.conf" ]; then
    cp "$DATA/state/stats.conf" "$snap/data/adb/universal_forward/state/stats.conf" || { rm -rf "$snap"; ops "自动备份失败 快照复制 stats.conf 失败"; return 1; }
    extra="$extra data/adb/universal_forward/state/stats.conf"
  fi
  if [ -z "$extra" ]; then rm -rf "$snap"; ops "自动备份失败 无四功能配置"; return 1; fi
  (cd "$snap" && timeout 120 tar -czf "$tmp" $extra 2>/dev/null)
  tar_rc=$?
  rm -rf "$snap"
  # tar 退出码非零=残缺包：不当成功、不落盘、不更新时间、不删旧备份
  if [ "$tar_rc" -ne 0 ]; then
    rm -f "$tmp"; ops "自动备份失败 tar 退出码 $tar_rc"; return 1
  fi
  # 新备份完整性校验通过才落盘、才删旧的
  if [ ! -s "$tmp" ] || ! tar -tzf "$tmp" >/dev/null 2>&1; then
    rm -f "$tmp"; ops "自动备份失败 校验未通过"; return 1
  fi
  # 加密判定（fail-closed）：enc_enabled 显式非 0（含 =1）=必须加密，无密码直接失败；
  # 缺失为旧配置兼容：有密码=加密、无密码=明文；显式 =0=明文。
  enc_en=$(sed -n 's/^enc_enabled=//p' "$DATA/webdav.conf" 2>/dev/null | head -n 1 | tr -d '\r')
  enc_pass=$(sed -n 's/^enc_pass=//p' "$DATA/webdav.conf" 2>/dev/null | head -n 1 | tr -d '\r')
  want_enc=0
  case "$enc_en" in
    '') [ -n "$enc_pass" ] && want_enc=1 ;;
    0) want_enc=0 ;;
    *) want_enc=1 ;;
  esac
  if [ "$want_enc" = "1" ]; then
    # 加密在落盘前完成：明文只存在于隐藏 tmp，失败即删明文、不上传、不删旧备份
    if [ -z "$enc_pass" ]; then
      rm -f "$tmp"; ops "自动备份失败 加密已启用但无密码，未生成明文备份"; return 1
    fi
    enc_tmp="$STATE/.backup-$ts.tar.gz.enc.tmp"
    rm -f "$enc_tmp"
    if ! GW_CRYPTO_PASS="$enc_pass" timeout 120 "$MODDIR/bin/mail-tool" crypto enc "$tmp" "$enc_tmp" >/dev/null 2>&1 || [ ! -s "$enc_tmp" ]; then
      rm -f "$tmp" "$enc_tmp"; ops "自动备份失败 加密失败，已删除明文，未上传"; return 1
    fi
    rm -f "$tmp"
    out="$out.enc"
    if ! move_out "$enc_tmp" "$out"; then
      rm -f "$enc_tmp"; ops "自动备份失败 加密包落盘失败"; return 1
    fi
  else
    if ! move_out "$tmp" "$out"; then
      rm -f "$tmp"; ops "自动备份失败 落盘失败"; return 1
    fi
  fi
  chmod 600 "$out"
  ops "自动备份 ${out##*/}"
  # 本地备份已落盘即更新 LAST_FILE：云上传失败不冻结本地备份周期（本地照常轮转/下周照常生成）
  date +%s > "$LAST_FILE"
  # 云端上传（未启用/未配置时脚本直接返回0，不影响本地备份）；失败记 pending 下小时补传
  if timeout 300 sh "$MODDIR/gwcloud.sh" upload "$out" >/dev/null 2>&1; then
    rm -f "$PENDING_FILE"
  else
    printf '%s\n' "$out" > "$PENDING_FILE"; chmod 600 "$PENDING_FILE" 2>/dev/null
    ops "云端备份失败 ${out##*/} 下小时补传（本地备份不受影响）"
  fi
  # 自动备份保留最近 3 份（明文+加密合计）；手动备份（backup- 前缀）不参与、不自动删。
  # 只在新备份成功落盘后轮转，现有备份不会被单独清理
  ls "$GW_DIR"/[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9].tar.gz "$GW_DIR"/[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9].tar.gz.enc 2>/dev/null | sort -r | tail -n +4 | while read -r f; do
    case "$f" in "$GW_DIR"/[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9].tar.gz|"$GW_DIR"/[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9].tar.gz.enc) rm -f "$f" && ops "自动删除过时备份 ${f##*/}";; esac
  done
  return 0
}
autobackup_tick() { # 单次检查(守护每小时调);到期才备份,失败由调用方下小时重试(与原循环一致)
  if [ "$(cat "$EN_FILE" 2>/dev/null)" = "1" ]; then
    # 先补传上次云上传失败的包；补传仍失败也不冻结本地周期，下面到期照常生成新本地备份
    if [ -f "$PENDING_FILE" ]; then
      _pend=$(cat "$PENDING_FILE" 2>/dev/null | head -n 1 | tr -d '\r')
      # pending 路径校验：只认本地备份目录内的正规备份名、普通文件且非符号链接，
      # 防 pending 被改写成任意路径把别的文件上传/当备份处理
      _pend_ok=0
      case "$_pend" in
        "$GW_DIR"/[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9].tar.gz|"$GW_DIR"/[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9].tar.gz.enc|"$GW_DIR"/backup-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9].tar.gz|"$GW_DIR"/backup-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9].tar.gz.enc)
          [ -f "$_pend" ] && [ ! -L "$_pend" ] && _pend_ok=1 ;;
      esac
      if [ "$_pend_ok" = "1" ]; then
        if timeout 300 sh "$MODDIR/gwcloud.sh" upload "$_pend" >/dev/null 2>&1; then
          rm -f "$PENDING_FILE"; ops "云端备份补传成功 ${_pend##*/}"
        else
          ops "云端备份补传失败 ${_pend##*/} 下小时再试（本地周期不受影响）"
        fi
      else
        [ -n "$_pend" ] && ops "云端备份补传跳过 pending路径无效或包不存在"
        rm -f "$PENDING_FILE" # 待补传包已不存在/路径无效,清标记按正常周期走
      fi
    fi
    last=$(cat "$LAST_FILE" 2>/dev/null)
    case "$last" in ''|*[!0-9]*) last=$(date +%s); echo "$last" > "$LAST_FILE";; esac
    now=$(date +%s)
    if [ $((now - last)) -ge $WEEK ]; then
      _fail=$(cat "$FAIL_FILE" 2>/dev/null)
      case "$_fail" in ''|*[!0-9]*) _fail=0 ;; esac
      if [ $((now - _fail)) -lt 86400 ]; then
        : # 上次生成/落盘失败未满24小时不重试,不每小时生成新包
      elif do_backup; then
        rm -f "$FAIL_FILE"
      else
        date +%s > "$FAIL_FILE"; ops "自动备份失败 24小时后再试"
      fi
    fi
  fi
}
if [ -n "$UNIVERSAL_FORWARD_LIB" ]; then return 0 2>/dev/null || exit 0; fi
# 单实例守卫(合并守护在跑时也不重复拉起)
if [ -f "$DATA/autobackup.pid" ]; then
  old=$(cat "$DATA/autobackup.pid" 2>/dev/null)
  if [ -n "$old" ] && [ "$old" != "$$" ] && timeout 1 grep -qaE '(universal_forward|surge_forward)/(autobackup|service)' "/proc/$old/cmdline" 2>/dev/null; then # surge_forward 为改名前旧路径，仅身份兼容
    exit 0
  fi
fi
# mkdir 单实例锁（pid 文件检查与写 pid 之间有竞态，两独立进程可同时通过）：抢不到直接退
ABLOCK="$STATE/.autobackup.lock"
if ! mkdir "$ABLOCK" 2>/dev/null; then
  _abp=$(cat "$ABLOCK/pid" 2>/dev/null); case "$_abp" in ''|*[!0-9]*) _abp="" ;; esac
  if [ -n "$_abp" ] && timeout 1 grep -qaE '(universal_forward|surge_forward)/(autobackup|service)' "/proc/$_abp/cmdline" 2>/dev/null; then exit 0; fi
  _abmt=$(stat -c %Y "$ABLOCK" 2>/dev/null || echo 0)
  if [ -z "$_abp" ] && [ "$_abmt" -gt 0 ] && [ $(( $(date +%s) - _abmt )) -le 10 ]; then exit 0; fi
  if mv "$ABLOCK" "$ABLOCK.stale.$$" 2>/dev/null; then rm -rf "$ABLOCK.stale.$$" 2>/dev/null; fi
  mkdir "$ABLOCK" 2>/dev/null || exit 0
fi
echo $$ > "$ABLOCK/pid" 2>/dev/null
ABLOCK_INO=$(stat -c %i "$ABLOCK" 2>/dev/null)
echo $$ > "$DATA/autobackup.pid"
# cleanup 只删自己的 pid/锁（pid 比对+inode 比对，不误删接替者）
_ab_cleanup() {
  [ "$(cat "$DATA/autobackup.pid" 2>/dev/null)" = "$$" ] && rm -f "$DATA/autobackup.pid"
  [ "$(stat -c %i "$ABLOCK" 2>/dev/null)" = "$ABLOCK_INO" ] && rm -rf "$ABLOCK"
}
trap '_ab_cleanup' EXIT; trap '_ab_cleanup; exit 0' INT TERM
autobackup_init
while true; do
  autobackup_tick
  sleep 3600
done

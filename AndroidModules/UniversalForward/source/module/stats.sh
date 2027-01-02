#!/system/bin/sh
# stats.sh <fw|sms|mail|loc> <ok_delta> <fail_delta> | stats.sh clear：累计成功/失败计数，存 state/stats.conf
# 按每个地址/邮箱/连接逐个计；并发用 mkdir 锁串行化，写临时文件再 mv 原子替换。无输出。
DATA=/data/adb/universal_forward
STATE=$DATA/state
FILE=$STATE/stats.conf
key=$1; dok=${2:-0}; dfail=${3:-0}
case "$key" in fw|sms|mail|loc|clear) ;; *) exit 1;; esac
case "$dok" in ''|*[!0-9]*) dok=0;; esac
case "$dfail" in ''|*[!0-9]*) dfail=0;; esac
[ "$key" = clear ] || [ "$dok" -gt 0 ] || [ "$dfail" -gt 0 ] || exit 0
mkdir -p "$STATE" 2>/dev/null
lock=$STATE/.stats.lock
n=0
while ! mkdir "$lock" 2>/dev/null; do
  # stale 锁回收：持锁 pid 已死/身份不符（pid 复用）立即回收；空 pid 或锁龄>30秒（计数毫秒级）也回收
  _lp=$(cat "$lock/pid" 2>/dev/null)
  case "$_lp" in ''|*[!0-9]*) _lp="" ;; esac
  _mt=$(stat -c %Y "$lock" 2>/dev/null || echo 0); _now=$(date +%s)
  _dead=0
  if [ -n "$_lp" ]; then
    timeout 1 grep -qa 'stats[.]sh' "/proc/$_lp/cmdline" 2>/dev/null || _dead=1
  elif [ "$_mt" -gt 0 ] && [ $((_now - _mt)) -gt 10 ]; then _dead=1; fi
  if [ "$_mt" -gt 0 ] && [ $((_now - _mt)) -gt 30 ]; then _dead=1; fi
  if [ "$_dead" = "1" ]; then
    if mv "$lock" "$lock.stale.$$" 2>/dev/null; then rm -rf "$lock.stale.$$" 2>/dev/null; fi
    continue
  fi
  n=$((n+1)); [ "$n" -gt 50 ] && exit 0
  sleep 0.1 2>/dev/null || sleep 1
done
echo $$ > "$lock/pid" 2>/dev/null
lock_ino=$(stat -c %i "$lock" 2>/dev/null)
trap '[ "$(stat -c %i "$lock" 2>/dev/null)" = "$lock_ino" ] && rm -rf "$lock" 2>/dev/null' EXIT
trap '[ "$(stat -c %i "$lock" 2>/dev/null)" = "$lock_ino" ] && rm -rf "$lock" 2>/dev/null; trap - EXIT INT TERM; exit 130' INT
trap '[ "$(stat -c %i "$lock" 2>/dev/null)" = "$lock_ino" ] && rm -rf "$lock" 2>/dev/null; trap - EXIT INT TERM; exit 143' TERM
get() { v=$(sed -n "s/^$1=//p" "$FILE" 2>/dev/null | head -n 1); case "$v" in ''|*[!0-9]*) v=0;; esac; printf '%s' "$v"; }
fw_ok=$(get fw_ok); fw_fail=$(get fw_fail)
sms_ok=$(get sms_ok); sms_fail=$(get sms_fail)
mail_ok=$(get mail_ok); mail_fail=$(get mail_fail)
loc_ok=$(get loc_ok); loc_fail=$(get loc_fail)
case "$key" in
  clear) fw_ok=0; fw_fail=0; sms_ok=0; sms_fail=0; mail_ok=0; mail_fail=0; loc_ok=0; loc_fail=0;;
  fw)   fw_ok=$((fw_ok+dok));     fw_fail=$((fw_fail+dfail));;
  sms)  sms_ok=$((sms_ok+dok));   sms_fail=$((sms_fail+dfail));;
  mail) mail_ok=$((mail_ok+dok)); mail_fail=$((mail_fail+dfail));;
  loc)  loc_ok=$((loc_ok+dok));   loc_fail=$((loc_fail+dfail));;
esac
tmp=$FILE.tmp.$$
printf 'fw_ok=%s\nfw_fail=%s\nsms_ok=%s\nsms_fail=%s\nmail_ok=%s\nmail_fail=%s\nloc_ok=%s\nloc_fail=%s\n' \
  "$fw_ok" "$fw_fail" "$sms_ok" "$sms_fail" "$mail_ok" "$mail_fail" "$loc_ok" "$loc_fail" > "$tmp" \
  && mv "$tmp" "$FILE"
rm -f "$tmp" 2>/dev/null
exit 0

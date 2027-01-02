#!/system/bin/sh
# 收信提醒：按 imap_interval（秒，默认 60）IMAP 扫描新邮件。账号1=旧字段，账号N>=2 用 acctN_ 前缀字段，
# 各自启停/提醒方式/扫描天数/关键词/UID 基线（imap_last_uid、imap_last_uid2…）。
# 基线文件第 1 行 UID、第 2 行账号标识 host|user（小写）：槽位重编号/换账号时标识变化则重置基线不推旧。
# 账号停用/未勾扫描/未选提醒期间打 inactive 标记，重新启用时先把基线推进到当前最大 UID，不回放积压。
# mail-tool imap 支持 -state <file>（存 uidvalidity:lastuid）时传入；UIDVALIDITY 变化时它只输出
# __UIDVALIDITY_CHANGED__ 并更新 state，本脚本随即重同步基线、不推旧。旧版 mail-tool 无 -state 自动不传。
case "$0" in */*) MODDIR=${0%/*};; *) MODDIR=/data/adb/modules/universal_forward;; esac
. "$MODDIR/common.sh"
b64d() { printf '%s' "$1" | base64 -d 2>/dev/null; }
mark_sent_mail() { # SENT：任一通道提醒成功记 "账号序号 uid"（幂等）
  mkdir -p "$STATE" 2>/dev/null; _mmf="$STATE/sent_mail_uids.txt"
  uf_rec_lock; touch "$_mmf" 2>/dev/null
  grep -qx "$1 $2" "$_mmf" 2>/dev/null || echo "$1 $2" >> "$_mmf"; if [ "$(stat -c %s "$_mmf" 2>/dev/null || echo 0)" -gt 65536 ]; then tail -n 2000 "$_mmf" > "$_mmf.tmp.${TASK_ID:-$$}" && mv "$_mmf.tmp.${TASK_ID:-$$}" "$_mmf"; fi; chmod 600 "$_mmf" 2>/dev/null
  uf_rec_unlock; }
record_sent_mail() { # SENT 发送记录：<账号序号> <uid> <1成功/0失败> <Bark/邮箱>
  mkdir -p "$STATE" 2>/dev/null; _rmf="$STATE/sent_records.txt"
  uf_rec_lock
  _dmf="$STATE/sent_deleted.txt"; [ -f "$_dmf" ] && awk -F'\t' -v v="$1 $2" '!($1=="mail"&&$2==v)' "$_dmf" > "$_dmf.tmp.${TASK_ID:-$$}" && mv "$_dmf.tmp.${TASK_ID:-$$}" "$_dmf"
  printf 'mail\t%s %s\t%s\t%s\t%s\tauto\n' "$1" "$2" "$3" "$4" "$(date '+%F %T')" >> "$_rmf"
  chmod 600 "$_rmf" 2>/dev/null
  if [ "$(stat -c %s "$_rmf" 2>/dev/null || echo 0)" -gt 204800 ]; then
    tail -n 800 "$_rmf" > "$_rmf.tmp.${TASK_ID:-$$}" && mv "$_rmf.tmp.${TASK_ID:-$$}" "$_rmf"; chmod 600 "$_rmf" 2>/dev/null; fi
  uf_rec_unlock; }
# aget <idx> <key>：账号字段读取（1=无前缀旧字段）
aget() { if [ "$1" = "1" ]; then conf_get "$2"; else conf_get "acct$1_$2"; fi; }
# send_acct_mail <idx> <subject> <body> <statekey>：用该账号 SMTP 投送到其 mail_to（任一收件人成功算成功）
# 主题统一带 [通用转发提醒] 标记防环（含投到其他被扫描账号/多收件人），扫描见标记跳过
send_acct_mail() {
  _i=$1; _subj=$2; _body=$3
  case "$_subj" in *"[通用转发提醒]"*) ;; *) _subj="[通用转发提醒] $_subj" ;; esac
  _h=$(aget $_i smtp_host); _p=$(aget $_i smtp_port); _u=$(aget $_i mail_from)
  [ -n "$_u" ] || _u=$(aget $_i smtp_user)
  _pw=$(aget $_i smtp_pass); _to=$(aget $_i mail_to)
  [ -n "$_p" ] || _p=465
  [ -n "$_h" ] && [ -n "$_u" ] && [ -n "$_pw" ] && [ -n "$_to" ] || return 1
  _ok=1; _n=0
  _tos=$(split_recipients "$_to")
  while IFS= read -r _t; do
    [ -n "$_t" ] || continue
    _n=$((_n+1))
    if [ -n "$4" ] && done_check "$4_r$_n"; then _ok=0; continue; fi
    if printf '%s\n' "$_body" | MAIL_TOOL_PASS="$_pw" SSL_CERT_DIR=/system/etc/security/cacerts timeout 120 "$MOD/bin/mail-tool" smtp \
        -host "$_h" -port "$_p" -user "$_u" -from "$_u" -to "$_t" -subject "$_subj" >>"$DATA/mail.log" 2>&1; then
      _ok=0
      [ -n "$4" ] && done_mark "$4_r$_n"
    fi
  done <<EOF
$_tos
EOF
  return $_ok
}
# ---- 基线/state 辅助（LASTUID/STATEFILE/IDENTITY 由 process_acct 设置）----
acct_identity() { # <host> <user>
  printf '%s|%s' "$1" "$2" | tr 'A-Z' 'a-z'
}
write_baseline() { # <uid>
  printf '%s\n%s\n' "$1" "$IDENTITY" > "$LASTUID.tmp.${TASK_ID:-$$}" && mv "$LASTUID.tmp.${TASK_ID:-$$}" "$LASTUID"
}
read_baseline_uid() { sed -n '1p' "$LASTUID" 2>/dev/null; }
read_baseline_identity() { sed -n '2p' "$LASTUID" 2>/dev/null; }
mark_inactive() { : > "$STATE/mail_inactive_$1" 2>/dev/null; }
# mail-tool 是否支持 -state（探一次并缓存；不支持的旧版不传，兼容分开部署）
_state_sup=""
state_supported() {
  # 只缓存肯定结果：mail-tool 升级后不用重启本进程也能开始传 -state
  if [ "$_state_sup" != "1" ]; then
    if timeout 10 "$MOD/bin/mail-tool" imap -h 2>&1 | grep -q -e '-state'; then _state_sup=1; else _state_sup=0; fi
  fi
  [ "$_state_sup" = "1" ]
}
imap_call() { # imap_call <参数...>；密码经 MAIL_TOOL_PASS 环境变量传入，不进 argv
  export MAIL_TOOL_PASS
  if state_supported; then
    SSL_CERT_DIR=/system/etc/security/cacerts timeout 120 "$MOD/bin/mail-tool" imap "$@" -state "$STATEFILE"
  else
    SSL_CERT_DIR=/system/etc/security/cacerts timeout 120 "$MOD/bin/mail-tool" imap "$@"
  fi
}
# init_uid <host> <port> <user> <pass>：取当前最大 UID（旧邮件不推送的基线）；失败返回非零
# UIDVALIDITY 刚变化时 mail-tool 只输出特殊行并更新 state，再取一次即可拿到最大 UID
init_uid() {
  _iu_out=$(MAIL_TOOL_PASS="$4" imap_call -host "$1" -port "$2" -user "$3" -init 2>>"$DATA/mail.log") || return 1
  if [ "$_iu_out" = "__UIDVALIDITY_CHANGED__" ]; then
    _iu_out=$(MAIL_TOOL_PASS="$4" imap_call -host "$1" -port "$2" -user "$3" -init 2>>"$DATA/mail.log") || return 1
  fi
  case "$_iu_out" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$_iu_out"
}
process_acct() { # <idx>
  idx=$1
  if [ "$idx" = "1" ]; then LASTUID=$DATA/imap_last_uid; STATEFILE=$DATA/imap_state_uid;
  else LASTUID=$DATA/imap_last_uid$idx; STATEFILE=$DATA/imap_state_uid$idx; fi
  en=$(aget $idx acct_enabled); [ -n "$en" ] || en=1
  if [ "$en" != "1" ]; then mark_inactive "$idx"; return 0; fi
  # 扫描对号框：未勾选（acct_scan=0）的账号不搜索/不扫描；旧配置无此字段默认勾选
  if [ "$(aget $idx acct_scan)" = "0" ]; then mark_inactive "$idx"; return 0; fi
  nbark=$(aget $idx imap_notify_bark); [ -n "$nbark" ] || nbark=1
  nmail=$(aget $idx imap_notify_email); [ -n "$nmail" ] || nmail=0
  # 全局开关开=覆盖所有账号；全局没开=按各账号自己的 Bark/邮箱开关
  # mail_global_email=邮件全局邮箱，只管邮件提醒，与短信 email_enabled 无关
  [ "$(conf_get mail_global_bark)" = "1" ] && nbark=1
  [ "$(conf_get mail_global_email)" = "1" ] && nmail=1
  if [ "$nbark" != "1" ] && [ "$nmail" != "1" ]; then mark_inactive "$idx"; return 0; fi
  # 账号1旧总闸 imap_enabled：全局都没开时尊重它（兼容旧配置），全局开了可覆盖
  if [ "$idx" = "1" ] && [ "$(conf_get imap_enabled)" != "1" ] \
     && [ "$(conf_get mail_global_bark)" != "1" ] && [ "$(conf_get mail_global_email)" != "1" ]; then
    mark_inactive "$idx"; return 0
  fi
  host=$(aget $idx imap_host); port=$(aget $idx imap_port)
  user=$(aget $idx imap_user); pass=$(aget $idx imap_pass)
  [ -n "$user" ] || user=$(aget $idx mail_from)
  [ -n "$user" ] || user=$(aget $idx smtp_user)
  [ -n "$pass" ] || pass=$(aget $idx smtp_pass)
  [ -n "$port" ] || port=993
  days=$(aget $idx imap_days); case "$days" in ''|*[!0-9]*) days=0;; esac
  if [ -z "$host" ] || [ -z "$user" ] || [ -z "$pass" ]; then
    mark_inactive "$idx"
    echo "$(date '+%F %T') 未配置完整" > "$STATE/mail_in_last.txt"
    echo "$(date '+%F %T') 检测" > "$STATE/mail_scan_last.txt"
    return 0
  fi
  IDENTITY=$(acct_identity "$host" "$user")
  # 首次启用 / 账号标识变化（槽位重编号）/ 停用后重新启用：先推进基线到当前最大 UID，不回放积压
  _need_init=0; _init_reason=""
  if [ ! -f "$LASTUID" ]; then
    _need_init=1; _init_reason="首次启用"
  else
    _saved_id=$(read_baseline_identity)
    if [ -n "$_saved_id" ] && [ "$_saved_id" != "$IDENTITY" ]; then
      _need_init=1; _init_reason="账号标识变化"
      rm -f "$STATEFILE"
    elif [ -f "$STATE/mail_inactive_$idx" ]; then
      _need_init=1; _init_reason="重新启用"
    fi
  fi
  if [ "$_need_init" = "1" ]; then
    uid=$(init_uid "$host" "$port" "$user" "$pass")
    if [ -z "$uid" ]; then
      echo "$(date '+%F %T') 连接失败" > "$STATE/mail_in_last.txt"
      echo "$(date '+%F %T') 检测" > "$STATE/mail_scan_last.txt"
      mail_ops "收信提醒初始化失败 账号$idx 服务器=$host 原因=$_init_reason"
      return 0
    fi
    # 同账号重新启用不让基线倒退；换账号/首次以当前最大 UID 为准
    if [ "$_init_reason" = "重新启用" ]; then
      _old=$(read_baseline_uid); case "$_old" in ''|*[!0-9]*) _old=0 ;; esac
      [ "$_old" -gt "$uid" ] && uid=$_old
    fi
    write_baseline "$uid"
    rm -f "$STATE/mail_inactive_$idx"
    echo "$(date '+%F %T') 已就绪" > "$STATE/mail_in_last.txt"
    echo "$(date '+%F %T') 检测" > "$STATE/mail_scan_last.txt"
    mail_ops "收信提醒已启用 账号$idx 旧邮件不推送 原因=$_init_reason"
    return 0
  fi
  rm -f "$STATE/mail_inactive_$idx"
  last=$(read_baseline_uid); case "$last" in ''|*[!0-9]*) last=0;; esac
  # 旧格式基线无账号标识：认领当前账号补写标识，UID 不动
  [ -n "$(read_baseline_identity)" ] || write_baseline "$last"
  out=$(MAIL_TOOL_PASS="$pass" imap_call -host "$host" -port "$port" -user "$user" \
    -last "$last" -days "$days" 2>>"$DATA/mail.log")
  _rc=$?
  if [ "$_rc" -ne 0 ]; then
    # 毒丸 UID：同一 UID 连续 FETCH 失败 3 轮后跳过推进，避免永久堵住后续邮件
    _bad=$(printf '%s\n' "$out" | sed -n 's/^__FETCH_ERROR__[[:space:]][[:space:]]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
    if [ -n "$_bad" ]; then
      _ff="$STATE/mail_fetch_fail_$idx"
      _prev=$(cat "$_ff" 2>/dev/null); _cnt=1
      case "$_prev" in "$_bad":*) _cnt=$(( ${_prev#*:} + 1 )) ;; esac
      if [ "$_cnt" -ge 3 ]; then
        write_baseline "$_bad"; rm -f "$_ff"
        mail_ops "邮件提醒跳过无法读取的邮件 账号$idx uid=$_bad 原因=连续3轮FETCH失败"
      else
        printf '%s:%s\n' "$_bad" "$_cnt" > "$_ff"
      fi
    fi
    echo "$(date '+%F %T') 检查失败" > "$STATE/mail_in_last.txt"
    echo "$(date '+%F %T') 检测" > "$STATE/mail_scan_last.txt"
    return 0
  fi
  rm -f "$STATE/mail_fetch_fail_$idx"
  echo "$(date '+%F %T') 检查正常" > "$STATE/mail_in_last.txt"
  echo "$(date '+%F %T') 检测" > "$STATE/mail_scan_last.txt"
  [ -n "$out" ] || return 0
  case "$out" in
    *"__UIDVALIDITY_CHANGED__"*)
      uid=$(init_uid "$host" "$port" "$user" "$pass")
      if [ -n "$uid" ]; then
        write_baseline "$uid"
        mail_ops "邮件提醒 UIDVALIDITY 变化已重同步基线 账号$idx 旧邮件不推送"
      else
        mail_ops "邮件提醒 UIDVALIDITY 变化重同步失败 账号$idx"
      fi
      return 0 ;;
  esac
  # 落临时文件再读，避免管道子 shell 里 break/变量/基线推进失效
  _tmp="$STATE/.mail_out_${idx}_${TASK_ID:-$$}"
  printf '%s\n' "$out" > "$_tmp"
  while IFS="$(printf '\t')" read -r uid f64 s64 d64 b64; do
    case "$uid" in ''|*[!0-9]*) continue;; esac
    [ "$uid" -gt "$last" ] || continue
    from=$(b64d "$f64"); subject=$(b64d "$s64"); snippet=$(b64d "$b64")
    [ -n "$subject" ] || subject="新邮件"
    case "$subject" in *"[通用转发提醒]"*)
      write_baseline "$uid"; last=$uid
      mail_ops "邮件提醒跳过自身投送 账号$idx uid=$uid"; continue ;;
    esac
    kws=$(aget $idx imap_keywords)
    if [ -n "$kws" ]; then
      hay=$(printf '%s %s %s' "$from" "$subject" "$snippet" | tr 'A-Z' 'a-z')
      hit=0
      for kw in $(printf '%s' "$kws" | sed 's/[,;]/ /g; s/，/ /g; s/；/ /g'); do
        kwl=$(printf '%s' "$kw" | tr 'A-Z' 'a-z')
        case "$hay" in *"$kwl"*) hit=1; break;; esac
      done
      if [ "$hit" != "1" ]; then
        write_baseline "$uid"; last=$uid
        mail_ops "邮件提醒关键词未命中跳过 账号$idx uid=$uid 主题=$subject"; continue
      fi
    fi
    if ! acct_scope_match "$idx" "$from" "$subject $snippet"; then
      write_baseline "$uid"; last=$uid
      mail_ops "邮件提醒范围未命中跳过 账号$idx uid=$uid 范围=$(acct_scope_val "$idx") 发件人=$from"; continue
    fi
    _key="mail${idx}_$uid"
    _bark_done=1; [ "$nbark" = "1" ] && _bark_done=0; _bark_na=0
    _mail_done=1; [ "$nmail" = "1" ] && _mail_done=0
    _try=1
    while true; do
      # 两通道独立重试：只重试还没成功的那条，已成功的不重发
      if [ "$_bark_done" = "0" ]; then
        send_push "$subject" "发件人：$from
$snippet" mail mail "" "$_key"; _bark_rc=$?
        if [ "$_bark_rc" -eq 0 ]; then _bark_done=1
        elif [ "$_bark_rc" -eq 2 ]; then _bark_done=1; _bark_na=1; fi # 未配置:不重试不记失败
      fi
      if [ "$_mail_done" = "0" ]; then
        to=$(aget $idx mail_to)
        if send_acct_mail $idx "新邮件提醒：$subject" "发件人：$from
主题：$subject
时间：$(date '+%F %T')

$snippet" "$_key"; then
          _mail_done=1
          echo "$(date '+%F %T') 成功 $to" > "$STATE/email_last.txt"
        else
          echo "$(date '+%F %T') 失败 $to" > "$STATE/email_last.txt"
        fi
      fi
      [ "$_bark_done" = "1" ] && [ "$_mail_done" = "1" ] && break
      [ "$_try" -ge 3 ] && break
      retry_sleep "$_try"; _try=$((_try+1))
    done
    via=""
    [ "$nbark" = "1" ] && [ "$_bark_done" = "1" ] && [ "$_bark_na" != "1" ] && via="Bark"
    if [ "$nmail" = "1" ] && [ "$_mail_done" = "1" ]; then via="${via:+$via+}邮箱"; fi
    if [ "$_bark_done" = "1" ] && [ "$_mail_done" = "1" ] && [ -z "$via" ]; then
      mail_ops "邮件提醒跳过 Bark未配置可用通道 账号$idx 发件人=$from"
    elif [ "$_bark_done" = "1" ] && [ "$_mail_done" = "1" ]; then
      echo "$(date '+%F %T') 新邮件 $from" > "$STATE/mail_in_last.txt"
      echo "$(date '+%F %T') 检测" > "$STATE/mail_scan_last.txt"
      mail_ops "邮件提醒成功 账号$idx 通道=$via 发件人=$from"
    else
      _failed=""
      [ "$nbark" = "1" ] && [ "$_bark_done" != "1" ] && [ "$_bark_na" != "1" ] && _failed="Bark"
      if [ "$nmail" = "1" ] && [ "$_mail_done" != "1" ]; then _failed="${_failed:+$_failed+}邮箱"; fi
      mail_ops "邮件提醒失败 账号$idx 失败通道=$_failed 发件人=$from 原因=重试3次仍失败"
    fi
    [ "$nbark" = "1" ] && [ "$_bark_na" != "1" ] && record_sent_mail "$idx" "$uid" "$_bark_done" Bark
    [ "$nmail" = "1" ] && record_sent_mail "$idx" "$uid" "$_mail_done" 邮箱
    if { [ "$nbark" = "1" ] && [ "$_bark_done" = "1" ] && [ "$_bark_na" != "1" ]; } \
       || { [ "$nmail" = "1" ] && [ "$_mail_done" = "1" ]; }; then mark_sent_mail "$idx" "$uid"; fi
    if [ "$_bark_done" = "1" ] && [ "$_mail_done" = "1" ]; then
      # 发送成功（或未配置跳过）才推进基线
      rm -f "$STATE/mail_send_fail_$idx"
      done_clear "$_key"
      write_baseline "$uid"; last=$uid
    else
      # 发送失败不推进基线：保留 done 标记下轮扫描只重试失败通道，不重发已成功通道；
      # 同一 uid 连续失败满 10 轮才跳过推进，防毒丸永久堵住后续邮件
      _sff="$STATE/mail_send_fail_$idx"; _prev=$(cat "$_sff" 2>/dev/null); _cnt=1
      case "$_prev" in "$uid":*) _cnt=$(( ${_prev#*:} + 1 )) ;; esac
      case "$_cnt" in ''|*[!0-9]*) _cnt=1 ;; esac
      if [ "$_cnt" -ge 10 ]; then
        mail_ops "邮件提醒跳过 账号$idx uid=$uid 原因=连续10轮发送失败"
        rm -f "$_sff"; done_clear "$_key"
        write_baseline "$uid"; last=$uid
      else
        printf '%s:%s\n' "$uid" "$_cnt" > "$_sff"
        mail_ops "邮件提醒待重试 账号$idx uid=$uid 第${_cnt}轮失败 基线不推进"
        break # 保序：本轮不处理后续 uid，下轮从这条重试
      fi
    fi
  done < "$_tmp"
  rm -f "$_tmp"
}
scan_interval() { # 手动扫描间隔：只认白名单，旧配置无字段默认 60 秒
  _v=$(conf_get imap_interval)
  case "$_v" in 0|60|120|300|600|1200|1800) echo "$_v" ;; *) echo 60 ;; esac
}
wait_scan() { # 分段等：改短间隔立刻按新间隔走，不用等满旧间隔；间隔=0 关闭自动扫描，改回非0立刻扫一次
  _elapsed=0; _was_off=0
  while true; do
    _iv=$(scan_interval)
    if [ "$_iv" = "0" ]; then _was_off=1; _elapsed=0; sleep 5; continue; fi
    [ "$_was_off" = "1" ] && break
    [ "$_elapsed" -ge "$_iv" ] && break
    _step=5; _remain=$((_iv - _elapsed))
    [ "$_remain" -lt 5 ] && _step=$_remain
    sleep "$_step"
    _elapsed=$((_elapsed + _step))
  done
}
scan_all() { # 守护与手动扫描共用同一路径；mkdir 锁串行化，防两边同时扫重复推送/基线打架
  _lock="$STATE/mail_scan.lock"; _waited=0
  while ! mkdir "$_lock" 2>/dev/null; do
    _lp=$(cat "$_lock/pid" 2>/dev/null)
    # 空pid多半是持锁方mkdir后还没写pid(或守护改写pid的瞬间):等1秒复读,不直接抢
    if [ -z "$_lp" ]; then sleep 1; _lp=$(cat "$_lock/pid" 2>/dev/null); fi
    case "$_lp" in ''|*[!0-9]*) _lp="" ;; esac
    _dead=0
    if [ -n "$_lp" ]; then
      # pid 已死或身份不符（pid 复用/任务被杀后守护改写残留）判 stale；守护任务子壳 cmdline 为 service.sh
      timeout 1 grep -qaE '(universal_forward|surge_forward)/(mail|service)' "/proc/$_lp/cmdline" 2>/dev/null || _dead=1 # surge_forward 为改名前旧路径，仅身份兼容
    else
      # 复读仍空且锁龄>10秒才判stale(持锁方写pid前被杀)
      _lmt=$(stat -c %Y "$_lock" 2>/dev/null || echo 0); _lnow=$(date +%s)
      if [ "$_lmt" -gt 0 ] && [ $((_lnow - _lmt)) -gt 10 ]; then _dead=1; fi
    fi
    if [ "$_dead" = "1" ]; then
      if mv "$_lock" "$_lock.stale.$$" 2>/dev/null; then rm -rf "$_lock.stale.$$" 2>/dev/null; fi
      continue
    fi
    [ "$_waited" -ge 120 ] && return 1
    sleep 2; _waited=$((_waited+2))
  done
  echo $$ > "$_lock/pid"
  _lock_ino=$(stat -c %i "$_lock" 2>/dev/null)
  process_acct 1
  for n in $(sed -n 's/^acct\([0-9][0-9]*\)_mail_from=.*/\1/p; s/^acct\([0-9][0-9]*\)_imap_user=.*/\1/p; s/^acct\([0-9][0-9]*\)_smtp_user=.*/\1/p; s/^acct\([0-9][0-9]*\)_imap_host=.*/\1/p' "$CONF" 2>/dev/null | sort -n -u); do
    [ "$n" = "1" ] || process_acct "$n"
  done
  # 只删自己的锁（inode 比对；锁被回收接替后不误删新持有者的）
  [ "$(stat -c %i "$_lock" 2>/dev/null)" = "$_lock_ino" ] && rm -rf "$_lock"
}
# 本地测试 source 时只加载函数，不进主循环
if [ -n "$UNIVERSAL_FORWARD_LIB" ]; then return 0 2>/dev/null || exit 0; fi
# 手动扫描：面板点搜索/刷新时立即扫一次，不管自动间隔；与守护同一 scan_all，基线/防重复不变
if [ "$1" = "scan-once" ]; then scan_all; exit $?; fi
if [ -f "$DATA/mail.pid" ]; then
  old=$(cat "$DATA/mail.pid" 2>/dev/null)
  if [ -n "$old" ] && [ "$old" != "$$" ] && timeout 1 grep -qaE '(universal_forward|surge_forward)/(mail|service)' "/proc/$old/cmdline" 2>/dev/null; then exit 0; fi
fi
# mkdir 单实例锁（pid 检查与写 pid 之间有竞态）
MLOCK="$STATE/.mail.lock"
if ! mkdir "$MLOCK" 2>/dev/null; then
  _mp=$(cat "$MLOCK/pid" 2>/dev/null); case "$_mp" in ''|*[!0-9]*) _mp="" ;; esac
  if [ -n "$_mp" ] && timeout 1 grep -qaE '(universal_forward|surge_forward)/(mail|service)' "/proc/$_mp/cmdline" 2>/dev/null; then exit 0; fi
  _mmt=$(stat -c %Y "$MLOCK" 2>/dev/null || echo 0)
  if [ -z "$_mp" ] && [ "$_mmt" -gt 0 ] && [ $(( $(date +%s) - _mmt )) -le 10 ]; then exit 0; fi
  if mv "$MLOCK" "$MLOCK.stale.$$" 2>/dev/null; then rm -rf "$MLOCK.stale.$$" 2>/dev/null; fi
  mkdir "$MLOCK" 2>/dev/null || exit 0
fi
echo $$ > "$MLOCK/pid" 2>/dev/null
MLOCK_INO=$(stat -c %i "$MLOCK" 2>/dev/null)
echo $$ > "$DATA/mail.pid"
_mail_cleanup() {
  [ "$(cat "$DATA/mail.pid" 2>/dev/null)" = "$$" ] && rm -f "$DATA/mail.pid"
  [ "$(stat -c %i "$MLOCK" 2>/dev/null)" = "$MLOCK_INO" ] && rm -rf "$MLOCK"
}
trap '_mail_cleanup' EXIT; trap '_mail_cleanup; exit 0' INT TERM
while true; do
  wait_scan
  scan_all
done

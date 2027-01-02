#!/system/bin/sh
# 短信转发：Bark/webhook + 邮箱两通道独立开关、独立有限重试，推送逻辑共用 common.sh；按各策略组范围过滤（缺失回退全局 sms_scope），不按天数过滤。
# 邮箱语义：email_enabled=短信全局邮箱（邮箱转发）；mail_global_email 只管邮件提醒（mail.sh），两者互不替代。
case "$0" in */*) MODDIR=${0%/*};; *) MODDIR=/data/adb/modules/universal_forward;; esac
. "$MODDIR/common.sh"
LAST=$DATA/sms_last_id
mark_sent_sms() { # SENT：任一通道转发成功记 id（幂等）
  mkdir -p "$STATE" 2>/dev/null; _msf="$STATE/sent_sms_ids.txt"
  uf_rec_lock; touch "$_msf" 2>/dev/null
  grep -qx "$1" "$_msf" 2>/dev/null || echo "$1" >> "$_msf"; if [ "$(stat -c %s "$_msf" 2>/dev/null || echo 0)" -gt 65536 ]; then tail -n 2000 "$_msf" > "$_msf.tmp.${TASK_ID:-$$}" && mv "$_msf.tmp.${TASK_ID:-$$}" "$_msf"; fi; chmod 600 "$_msf" 2>/dev/null
  uf_rec_unlock; }
record_sent_sms() { # SENT 发送记录：<id> <1成功/0失败> <Bark/邮箱>
  mkdir -p "$STATE" 2>/dev/null; _rsf="$STATE/sent_records.txt"
  uf_rec_lock
  _dsf="$STATE/sent_deleted.txt"; [ -f "$_dsf" ] && awk -F'\t' -v v="$1" '!($1=="sms"&&$2==v)' "$_dsf" > "$_dsf.tmp.${TASK_ID:-$$}" && mv "$_dsf.tmp.${TASK_ID:-$$}" "$_dsf"
  printf 'sms\t%s\t%s\t%s\t%s\tauto\n' "$1" "$2" "$3" "$(date '+%F %T')" >> "$_rsf"
  chmod 600 "$_rsf" 2>/dev/null
  if [ "$(stat -c %s "$_rsf" 2>/dev/null || echo 0)" -gt 204800 ]; then
    tail -n 800 "$_rsf" > "$_rsf.tmp.${TASK_ID:-$$}" && mv "$_rsf.tmp.${TASK_ID:-$$}" "$_rsf"; chmod 600 "$_rsf" 2>/dev/null; fi
  uf_rec_unlock; }
write_last() { printf '%s\n' "$1" > "$LAST.tmp.${TASK_ID:-$$}" && mv "$LAST.tmp.${TASK_ID:-$$}" "$LAST"; }
latest_id() { # 输出最新 id（空收件箱输出 0）；查询失败无输出返回非零，调用方不得当 0
  # 先试 _id DESC 只取首行（收件箱大时不全表扫+sort，降空转）；ROM 不支持 --sort
  # 失败则记标记并回退全量查，之后不再试排序查。暗号/转发语义不变、间隔不改
  if [ ! -f "$STATE/.sms_sort_unsupported" ]; then
    _li_out=$(timeout 10 content query --uri content://sms/inbox --projection _id --sort "_id DESC" 2>/dev/null | head -n 1)
    case "$_li_out" in
      "No result found"*) echo 0; return 0 ;;
      *_id=*)
        _li_id=$(printf '%s' "$_li_out" | sed -n 's/.*_id=\([0-9]*\).*/\1/p')
        case "$_li_id" in ''|*[!0-9]*) ;; *) echo "$_li_id"; return 0 ;; esac
        ;;
    esac
    # 排序查无有效结果：可能是 ROM 不支持，也可能是瞬时失败；本轮回退全量查定性，
    # 全量查成功才记不支持标记，瞬时失败不误记
    _li_full=$(timeout 10 content query --uri content://sms/inbox --projection _id 2>/dev/null)
    _li_rc=$?
    [ "$_li_rc" -eq 0 ] && [ -n "$_li_full" ] || return 1
    : > "$STATE/.sms_sort_unsupported" 2>/dev/null
    case "$_li_full" in "No result found"*) echo 0; return 0 ;; esac
    _li_id=$(printf '%s\n' "$_li_full" | sed -n 's/.*_id=\([0-9]*\).*/\1/p' | sort -n | tail -n 1)
    case "$_li_id" in ''|*[!0-9]*) return 1 ;; esac
    echo "$_li_id"; return 0
  fi
  _li_out=$(timeout 10 content query --uri content://sms/inbox --projection _id 2>/dev/null)
  _li_rc=$?
  [ "$_li_rc" -eq 0 ] && [ -n "$_li_out" ] || return 1
  case "$_li_out" in "No result found"*) echo 0; return 0 ;; esac
  _li_id=$(printf '%s\n' "$_li_out" | sed -n 's/.*_id=\([0-9]*\).*/\1/p' | sort -n | tail -n 1)
  case "$_li_id" in ''|*[!0-9]*) return 1 ;; esac
  echo "$_li_id"
}
send_webhook() { # <addr> <body> <statekey> 全局 Bark 开=所有启用地址都发；没开=只发各组 Bark 开关开着的
  if [ "$(conf_get enabled)" = "1" ]; then send_push "【短信】$1" "$2" sms sms "" "$3";
  else send_push "【短信】$1" "$2" sms sms perchan "$3"; fi
}
# chan_ids：策略组编号（1=无前缀，N>=2 带后缀）；从 url/开关任一字段发现，组没填 url 也算组
chan_ids() {
  {
    echo 1
    sed -n 's/^url\([0-9][0-9]*\)=.*/\1/p; s/^chan\([0-9][0-9]*\)_enabled=.*/\1/p; s/^chan\([0-9][0-9]*\)_bark=.*/\1/p; s/^chan\([0-9][0-9]*\)_email=.*/\1/p' "$CONF" 2>/dev/null
  } | sort -n -u
}
# chan_any <bark|email>：任一启用策略组的该方式开关开着
# bark/email 字段缺失按对应全局值兼容旧配置。bark 还要求填了 url，邮箱不要求。
chan_any() {
  for _ca_i in $(chan_ids); do
    if [ "$_ca_i" = "1" ]; then _ca_en=$(conf_get chan_enabled); _ca_v=$(conf_get "chan_$1"); _ca_url=$(conf_get url);
    else _ca_en=$(conf_get "chan${_ca_i}_enabled"); _ca_v=$(conf_get "chan${_ca_i}_$1"); _ca_url=$(conf_get "url$_ca_i"); fi
    [ "$_ca_en" = "0" ] && continue
    if [ -z "$_ca_v" ]; then
      if [ "$1" = "bark" ]; then _ca_v=$(conf_get enabled);
      else _ca_v=$(conf_get email_enabled); fi
    fi
    [ "$_ca_v" = "1" ] || continue
    if [ "$1" = "bark" ] && [ -z "$_ca_url" ]; then continue; fi
    return 0
  done
  return 1
}
# chan_scope_any <bark|email> <发件人> <正文>：任一生效策略组范围命中
chan_scope_any() {
  if [ "$1" = "email" ] && [ "$(conf_get email_enabled)" = "1" ]; then
    scope_match sms "$2" "$3" && return 0
  fi
  for _csa_i in $(chan_ids); do
    if [ "$_csa_i" = "1" ]; then _csa_en=$(conf_get chan_enabled); _csa_v=$(conf_get "chan_$1"); _csa_url=$(conf_get url);
    else _csa_en=$(conf_get "chan${_csa_i}_enabled"); _csa_v=$(conf_get "chan${_csa_i}_$1"); _csa_url=$(conf_get "url$_csa_i"); fi
    [ "$_csa_en" = "0" ] && continue
    if [ "$1" = "bark" ] && [ "$(conf_get enabled)" = "1" ]; then _csa_v=1;
    elif [ -z "$_csa_v" ]; then
      if [ "$1" = "bark" ]; then _csa_v=$(conf_get enabled); else _csa_v=$(conf_get email_enabled); fi
    fi
    [ "$_csa_v" = "1" ] || continue
    if [ "$1" = "bark" ] && [ -z "$_csa_url" ]; then continue; fi
    chan_scope_match "$_csa_i" "$2" "$3" && return 0
  done
  return 1
}

# aget <idx> <key>：邮箱账号字段（1=无前缀旧字段，N>=2 用 acctN_ 前缀，同 mail.sh）
aget() { if [ "$1" = "1" ]; then conf_get "$2"; else conf_get "acct$1_$2"; fi; }
acct_ids() {
  {
    echo 1
    sed -n 's/^acct\([0-9][0-9]*\)_mail_from=.*/\1/p; s/^acct\([0-9][0-9]*\)_smtp_host=.*/\1/p; s/^acct\([0-9][0-9]*\)_acct_enabled=.*/\1/p' "$CONF" 2>/dev/null
  } | sort -n -u
}
acct_enabled_on() { [ "$(aget "$1" acct_enabled)" != "0" ]; }
# acct_complete <idx>：启用且 SMTP 配置完整（host/账号/授权码/收件邮箱齐全）才可发送，绝不回退已停用账号
acct_complete() {
  acct_enabled_on "$1" || return 1
  [ -n "$(aget "$1" smtp_host)" ] || return 1
  _ac_user=$(aget "$1" mail_from); [ -n "$_ac_user" ] || _ac_user=$(aget "$1" smtp_user)
  [ -n "$_ac_user" ] || return 1
  [ -n "$(aget "$1" smtp_pass)" ] || return 1
  [ -n "$(split_recipients "$(aget "$1" mail_to)")" ]
}
acct_sender_complete() { # 只要求发件参数齐全（自定义收件时用）
  acct_enabled_on "$1" || return 1
  [ -n "$(aget "$1" smtp_host)" ] || return 1
  _as_user=$(aget "$1" mail_from); [ -n "$_as_user" ] || _as_user=$(aget "$1" smtp_user)
  [ -n "$_as_user" ] && [ -n "$(aget "$1" smtp_pass)" ]
}
# forward_on：邮箱转发通道生效 = 短信全局邮箱开，或任一启用策略组 chan_email 开
forward_on() {
  [ "$(conf_get email_enabled)" = "1" ] && return 0
  chan_any email
}
email_channel_on() { forward_on; }
send_one_email() { # <idx> <发件人> <正文> <statekey> [sms|loc]：用该账号 SMTP 发到其收件邮箱（任一收件人成功算成功）；计数按来源独立，定位不记邮件/短信
  host=$(aget "$1" smtp_host); port=$(aget "$1" smtp_port)
  user=$(aget "$1" mail_from); [ -n "$user" ] || user=$(aget "$1" smtp_user)
  pass=$(aget "$1" smtp_pass); from=$user; to=${MAIL_TO_OVERRIDE:-$(aget "$1" mail_to)}
  _se_stat=${5:-sms}; case "$_se_stat" in loc|sms) ;; *) _se_stat=sms;; esac
  if [ "$_se_stat" = "loc" ]; then subject="[通用转发提醒] $2"; _se_log=$LOCLOG; else subject="[通用转发提醒] 【短信转发】短信 $2"; _se_log=$DATA/sms.log; fi
  if [ -z "$host" ] || [ -z "$user" ] || [ -z "$pass" ] || [ -z "$to" ]; then stat_inc "$_se_stat" 0 1; return 1; fi
  [ -n "$port" ] || port=465
  _se_idx=$1; _se_label=$2; _se_body=$3; _se_key=$4
  _se_ok=0; _se_total=0; _se_n=0
  _se_tos=$(split_recipients "$to")
  while IFS= read -r _se_to; do
    [ -n "$_se_to" ] || continue
    _se_total=$((_se_total+1)); _se_n=$((_se_n+1))
    # done 按收件人标识（小写哈希）不按序号/账号槽位：改顺序、换账号不错位不重发
    _se_rid="r_h$(uf_hash_id "$(printf '%s' "$_se_to" | tr 'A-Z' 'a-z')")"
    if [ -n "$_se_key" ] && { done_check "${_se_key}_$_se_rid" || done_check "${_se_key}_acct${_se_idx}_r${_se_n}"; }; then _se_ok=$((_se_ok+1)); continue; fi
    if [ -n "$_se_key" ] && try_check "${_se_key}_$_se_rid"; then
      echo " $(date '+%F %T') email RETRY acct=$_se_idx 上次尝试结果未确认，重发可能重复" >>"$_se_log"
    fi
    _se_attach_args=""
    if [ -n "${LOC_ATTACH:-}" ]; then
      _se_oldifs=$IFS; IFS='
'; set -f; set -- $LOC_ATTACH; set +f; IFS=$_se_oldifs
      for _se_af in "$@"; do
        # 附件缺失/空文件不静默丢弃照发：整封判失败留队重试，绝不标已发
        if [ ! -s "$_se_af" ]; then
          stat_inc "$_se_stat" 0 1
          echo " $(date '+%F %T') email FAILED attach-missing $_se_af" >>"$_se_log"
          return 1
        fi
        _se_attach_args="$_se_attach_args -attach $_se_af"
      done
    fi
    # 发送前标记：mail-tool 无 Message-ID/幂等参数，SMTP 超时（rc=124）时服务端
    # 可能已收下，重发 at-least-once 可能重复，无法完全消除；try 标记留痕识别
    [ -n "$_se_key" ] && try_mark "${_se_key}_$_se_rid"
    printf '发件人: %s\n时间: %s\n\n%s\n' "$_se_label" "$(date '+%F %T')" "$_se_body" | \
      MAIL_TOOL_PASS="$pass" SSL_CERT_DIR=/system/etc/security/cacerts timeout 120 "$MOD/bin/mail-tool" smtp -host "$host" -port "$port" -user "$user" \
        -from "$from" -to "$_se_to" -subject "$subject" $_se_attach_args >>"$_se_log" 2>&1
    _se_rc=$?
    if [ "$_se_rc" -eq 0 ]; then
      _se_ok=$((_se_ok+1)); stat_inc "$_se_stat" 1 0
      if [ -n "$_se_key" ]; then done_mark "${_se_key}_$_se_rid"; try_clear "${_se_key}_$_se_rid"; fi
    else
      stat_inc "$_se_stat" 0 1
      echo " $(date '+%F %T') email FAILED acct=$_se_idx to=$_se_to rc=$_se_rc" >>"$_se_log"
      [ "$_se_rc" -eq 124 ] && echo " $(date '+%F %T') email UNCERTAIN acct=$_se_idx SMTP超时，服务端可能已收到" >>"$_se_log"
    fi
  done <<EOF
$_se_tos
EOF
  [ "$_se_total" -gt 0 ] && [ "$_se_ok" -gt 0 ]
}
# send_email <发件人> <正文> <statekey> [loc]：邮箱转发落到第一个启用且配置完整的账号，
# 无可用账号不发、返回失败，绝不回退已停用账号。
send_email() {
  _sm_target=""
  if [ -n "${MAIL_ONLY_ACCT:-}" ]; then
    if acct_complete "$MAIL_ONLY_ACCT"; then _sm_target=$MAIL_ONLY_ACCT;
    elif [ -n "${MAIL_TO_OVERRIDE:-}" ] && acct_sender_complete "$MAIL_ONLY_ACCT"; then _sm_target=$MAIL_ONLY_ACCT; fi
  else
    for _sm_i in $(acct_ids); do
      if acct_complete "$_sm_i"; then _sm_target=$_sm_i; break; fi
      if [ -n "${MAIL_TO_OVERRIDE:-}" ] && acct_sender_complete "$_sm_i"; then _sm_target=$_sm_i; break; fi
    done
  fi
  _sm_stat=${4:-sms}; case "$_sm_stat" in loc|sms) ;; *) _sm_stat=sms;; esac
  if [ -z "$_sm_target" ]; then
    stat_inc "$_sm_stat" 0 1
    if [ "$_sm_stat" = "loc" ]; then echo " $(date '+%F %T') email FAILED no available account" >>"$LOCLOG"; else echo " $(date '+%F %T') sms email FAILED no available account" >>"$DATA/sms.log"; fi
    return 1
  fi
  send_one_email "$_sm_target" "$1" "$2" "$3" "$_sm_stat"
}
# fetch_sms <id>：取一条短信到 SMS_ADDR/SMS_DATE/SMS_BODY（多行正文完整取，下一行 Row: 为边界）
# 返回 0=取到 1=不存在（No result，可推进） 2=查询失败（非零/无输出/格式不对，不可当不存在）
fetch_sms() {
  SMS_ADDR=""; SMS_DATE=""; SMS_BODY=""
  _fs_out=$(timeout 10 content query --uri content://sms/inbox --projection address:date:body --where "_id=$1" 2>/dev/null)
  _fs_rc=$?
  [ "$_fs_rc" -eq 0 ] || return 2
  [ -n "$_fs_out" ] || return 2
  case "$_fs_out" in "No result found"*) return 1 ;; esac
  _fs_nl=$(printf '\nX'); _fs_nl=${_fs_nl%X}
  case "$_fs_out" in
    *"$_fs_nl"*) _fs_first=${_fs_out%%"$_fs_nl"*}; _fs_rest=${_fs_out#*"$_fs_nl"} ;;
    *) _fs_first=$_fs_out; _fs_rest="" ;;
  esac
  case "$_fs_first" in "Row: "*) ;; *) return 2 ;; esac
  _fs_head=${_fs_first%%, body=*}
  if [ "$_fs_head" = "$_fs_first" ]; then
    SMS_BODY=""
  else
    SMS_BODY=${_fs_first#*, body=}
    while [ -n "$_fs_rest" ]; do
      case "$_fs_rest" in
        *"$_fs_nl"*) _fs_line=${_fs_rest%%"$_fs_nl"*}; _fs_rest=${_fs_rest#*"$_fs_nl"} ;;
        *) _fs_line=$_fs_rest; _fs_rest="" ;;
      esac
      case "$_fs_line" in "Row: "*) break ;; esac
      SMS_BODY="$SMS_BODY$_fs_nl$_fs_line"
    done
  fi
  SMS_ADDR=$(printf '%s' "$_fs_head" | sed -n 's/.*address=\([^,]*\).*/\1/p')
  SMS_DATE=$(printf '%s' "$_fs_head" | sed -n 's/.*date=\([0-9]*\).*/\1/p')
  return 0
}

# 定位转发：主页卡 loc_enabled 是总闸。远程指令三条（定位/拍照/响铃）各有暗号+开关，
# 可共用暗号一起生效；锁定无单独开关/暗号，任意指令触发后自动锁通知栏+守网络，正确解锁解除。
# 自动提醒错密/关机拍照、低电量、重复发送。旧配置迁移：指令共用旧暗号，开关取旧子功能。
loc_cmd_on() { # <loc|photo|ring>
  _co=$(conf_get "loc_cmd_$1_on")
  if [ -z "$_co" ]; then
    case "$1" in
      loc) _co=$(conf_get loc_forward); [ -n "$_co" ] || _co=$(conf_get loc_enabled) ;;
      photo) _co=$(conf_get loc_photo) ;;
      ring) _co=$(conf_get loc_alarm) ;;
    esac
  fi
  [ "$_co" = "1" ]; }
loc_cmd_kw() { _ck=$(conf_get "loc_cmd_$1_kw"); [ -n "$_ck" ] || _ck=$(conf_get loc_keyword); printf '%s' "$_ck"; }
loc_flash_on() { _lf=$(conf_get loc_flash); if [ -z "$_lf" ]; then [ "$(conf_get loc_alarm)" = "1" ]; else [ "$_lf" = "1" ]; fi; }
loc_opt_on() { # <key> <default1or0>：未设置按默认
  _lo=$(conf_get "$1"); if [ -z "$_lo" ]; then [ "$2" = "1" ]; else [ "$_lo" = "1" ]; fi; }
loc_strategies() { # 只输出实际存在的策略前缀：loc_ 须有策略键（loc_enabled 总闸不算），删掉默认不复活
  _ls_out=""
  if grep -qE '^loc_(name|on|keyword|senders|reply_number|cmd_|bark|email|sms_|photo_|coord|battery|map|flash|vibrate|ring_|repeat_|lowbat_|shutdown_|unlock_|forward|alarm|custom)' "$CONF" 2>/dev/null; then _ls_out="loc_"; fi
  for _ls_p in $(sed -n 's/^\(loc[0-9][0-9]*\)_\(keyword\|name\|on\|senders\)=.*/\1_/p' "$CONF" 2>/dev/null | sort -u); do
    _ls_out="${_ls_out:+$_ls_out }$_ls_p"
  done
  [ -n "$_ls_out" ] || _ls_out="loc_"
  printf '%s\n' $_ls_out
}
# 回传选择：bark_chan/email_acct/photo_email_acct 存选的通道/账号编号，空=旧配置默认（Bark 全部/邮箱第一个完整）
loc_photo_email_on() { loc_opt_on loc_photo_email 1; } # 开关本身;未设置=旧配置默认开,=0关
loc_sms_zh() { [ "$(conf_get loc_sms_en)" != "1" ]; } # 默认中文，打勾英文（sms_en=1）
loc_match_any() { # <发件人> <正文>：逐策略匹配，命中保留 LOC_P/LOC_CMDS 供 loc_handle 用
  for _ma_p in $(loc_strategies); do
    LOC_P=$_ma_p
    if loc_match "$1" "$2"; then return 0; fi
  done
  LOC_P=""; LOC_CMDS=""; return 1
}
loc_match() { # <发件人> <正文>：指定联系人+任一开启指令的暗号，命中指令记 LOC_CMDS
  [ "$(conf_get loc_enabled)" = "1" ] || return 1
  [ "$(conf_get loc_on)" = "0" ] && return 1
  _lm_sender=$1; _lm_body=$2; LOC_CMDS=""
  for _lm_cmd in loc photo ring; do
    loc_cmd_on "$_lm_cmd" || continue
    _lm_kws=$(loc_cmd_kw "$_lm_cmd"); [ -n "$_lm_kws" ] || continue
    _lm_oldifs=$IFS; set -f; IFS='|'; set -- $_lm_kws; IFS=$_lm_oldifs; set +f
    for _lm_kw in "$@"; do
      [ "${#_lm_kw}" -ge 4 ] || continue
      case "$_lm_body" in *"$_lm_kw"*) LOC_CMDS="$LOC_CMDS $_lm_cmd"; break ;; esac
    done
  done
  [ -n "$LOC_CMDS" ] || return 1
  _lm_list=$(conf_get loc_senders); [ -n "$_lm_list" ] || return 1
  _lm_digits=$(printf '%s' "$_lm_sender" | tr -cd '0-9')
  case "$_lm_digits" in 86???????????) _lm_digits=${_lm_digits#86} ;; esac
  _lm_oldifs=$IFS; set -f; IFS=',;，；'; set -- $_lm_list; IFS=$_lm_oldifs; set +f
  for _lm_tok in "$@"; do
    _lm_td=$(printf '%s' "$_lm_tok" | tr -cd '0-9')
    case "$_lm_td" in 86???????????) _lm_td=${_lm_td#86} ;; esac
    [ "${#_lm_td}" -ge 5 ] || continue
    case "$_lm_digits" in *"$_lm_td") return 0 ;; esac
  done
  LOC_CMDS=""; return 1
}
loc_cmd_hit() { case " $LOC_CMDS " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }
loc_battery() {
  _lb=$(timeout 5 dumpsys battery 2>/dev/null)
  _lb_lv=$(printf '%s' "$_lb" | sed -n 's/.*level: \([0-9]*\).*/\1/p' | head -n 1)
  [ -n "$_lb_lv" ] || return 0
  case "$_lb" in *"AC powered: true"*|*"USB powered: true"*|*"Wireless powered: true"*) if loc_sms_zh; then printf '%s%%充电' "$_lb_lv"; else printf '%s%% charging' "$_lb_lv"; fi ;;
    *) printf '%s%%' "$_lb_lv" ;; esac
}
loc_battery_pct() { loc_battery | sed -n 's/^\([0-9]*\)%.*/\1/p'; }
loc_photo_finish() { # <raw> <dest> <lat或空> <lng或空>：缩小后把 EXIF（定位/时间）写回
  _pf_tmp="$2.tmp"
  if CLASSPATH="$MOD/bin/loc-tool.dex" timeout 30 app_process / LocTool shrink "$1" "$_pf_tmp" 720 >>"$DATA/sms.log" 2>&1; then
    if EXIF_LAT="$3" EXIF_LNG="$4" CLASSPATH="$MOD/bin/loc-tool.dex" timeout 30 app_process / LocTool exif "$_pf_tmp" "$2" "$(date +%s)" >>"$DATA/sms.log" 2>&1; then
      rm -f "$_pf_tmp"; return 0; fi
    mv "$_pf_tmp" "$2"; return 0
  fi
  cp "$1" "$2"
}
LOC_QUEUE=$STATE/loc_queue
loc_capture_queue() { # <前缀> <lat或空> <lng或空> <标签>：本地前摄拍照入队，成功输出文件名
  mkdir -p "$LOC_QUEUE" 2>/dev/null; chmod 700 "$LOC_QUEUE" 2>/dev/null
  _cq_lock=$STATE/.loc_cam_lock; _cq_wait=0
  # 锁 pid 写任务真 pid+心跳续期（uf_lock_*，见 common.sh）：拍照+缩小/EXIF
  # 再久也不按锁龄被抢（旧版 120 秒抢锁会双开摄像头），持锁任务被杀立刻回收。
  # 身份认 service/sms（守护子壳 cmdline 为 service.sh，独立/测试为 sms.sh）
  while ! mkdir "$_cq_lock" 2>/dev/null; do
    if uf_lock_stale "$_cq_lock" '(universal_forward|surge_forward)/(service|sms)[.]sh'; then
      uf_lock_steal "$_cq_lock"
      continue
    fi
    _cq_wait=$((_cq_wait+1)); [ "$_cq_wait" -gt "${LOC_CAM_WAIT:-40}" ] && { loc_ops "定位拍照跳过 原因=摄像头忙"; return 1; }
    sleep 1
  done
  uf_lock_claim "$_cq_lock"; _cq_lock_ino=$UF_LOCK_INO; _cq_lock_hb=$UF_LOCK_HB_PID
  _cq_name="$1-$(date +%s)-${TASK_ID:-$$}.jpg"; _cq_raw="$STATE/trigger-front.jpg"
  if ! CLASSPATH="$MOD/bin/cam-tool.dex" timeout 60 app_process / CamTool front "$_cq_raw" >>"$DATA/sms.log" 2>&1; then
    uf_lock_release "$_cq_lock" "$_cq_lock_ino" "$_cq_lock_hb"; return 1; fi
  chmod 600 "$_cq_raw" 2>/dev/null
  loc_photo_finish "$_cq_raw" "$LOC_QUEUE/$_cq_name" "$2" "$3"
  chmod 600 "$LOC_QUEUE/$_cq_name" 2>/dev/null
  printf '%s|%s|%s\n' "$(date '+%F %T')" "${2:+$2,$3}" "$4" > "$LOC_QUEUE/$_cq_name.meta"
  chmod 600 "$LOC_QUEUE/$_cq_name.meta" 2>/dev/null
  loc_queue_prune # 入队后 enforce 上限（超限最旧移 failed/）
  uf_lock_release "$_cq_lock" "$_cq_lock_ino" "$_cq_lock_hb"
  printf '%s' "$_cq_name"
}
loc_acct_target() {
  _at_sel=$(conf_get loc_photo_email_acct)
  if [ -n "$_at_sel" ]; then printf '%s' "$_at_sel"; return 0; fi
  for _at_i in $(acct_ids); do
    if acct_complete "$_at_i"; then printf '%s' "$_at_i"; return 0; fi
  done
  return 1
}
loc_mail_full() { # 照片去向完整邮箱（Bark 用）：自定义收件优先，否则第一个完整账号的第一个收件人
  _mf_to=$(conf_get loc_photo_email_to); if [ -n "$_mf_to" ]; then printf '%s' "$_mf_to"; return 0; fi
  _mf_i=$(loc_acct_target) || return 0
  split_recipients "$(aget "$_mf_i" mail_to)" | head -n 1
}
loc_mail_remark() { # 照片去向备注名（短信只写备注名省长度）
  _mr_i=$(loc_acct_target) || { printf '邮箱'; return 0; }
  _mr_name=$(aget "$_mr_i" acct_name)
  if [ -n "$_mr_name" ]; then printf '%s' "$_mr_name"; else printf '邮箱'; fi
}
loc_photo_dest() { # 输出 照片去向短语（bark|sms|email 三种写法由 $1 决定），没开拍照回传输出空
  _pd_parts=""
  if loc_photo_email_on; then
    case "$1" in
      bark) if loc_sms_zh; then _pd_parts="照片发邮箱 $(loc_mail_full)"; else _pd_parts="PIC EMAIL $(loc_mail_full)"; fi ;;
      sms) if loc_sms_zh; then _pd_parts="照片发邮箱$(loc_mail_remark)"; else _pd_parts="PIC EMAIL $(loc_mail_remark)"; fi ;;
      *) if loc_sms_zh; then _pd_parts="照片随本邮件附件发送"; else _pd_parts="Photo attached"; fi ;;
    esac
  fi
  if [ "$(conf_get loc_photo_dav)" = "1" ]; then
    case "$1" in
      bark) if loc_sms_zh; then _pd_parts="${_pd_parts:+$_pd_parts，}另存网盘"; else _pd_parts="${_pd_parts:+$_pd_parts }PIC WEBDAV"; fi ;;
      sms) if loc_sms_zh; then _pd_parts="${_pd_parts:+$_pd_parts，}另存网盘"; else _pd_parts="${_pd_parts:+$_pd_parts }PIC WEBDAV"; fi ;;
      *) if loc_sms_zh; then _pd_parts="${_pd_parts:+$_pd_parts，}另存一份到网盘"; else _pd_parts="${_pd_parts:+$_pd_parts, }Saved to WebDAV"; fi ;;
    esac
  fi
  printf '%s' "$_pd_parts"
}
# 照片队列上限/重试：最多留 50 张（超限最旧移 failed/ 不删）、单轮最多发 10 张、
# 失败退避 60 秒起翻倍封顶 1 小时、累计失败 20 次移 failed/ 不再重试
LOC_QUEUE_MAX=50; LOC_QUEUE_BATCH=10; LOC_QUEUE_MAXTRY=20; LOC_FAILED_MAX=50
loc_queue_to_failed() { # <jpg路径> <原因>：连同 meta/标记/retry 一起移入 failed/，记日志不静默丢
  mkdir -p "$LOC_QUEUE/failed" 2>/dev/null; chmod 700 "$LOC_QUEUE/failed" 2>/dev/null
  _qf_base=${1##*/}
  for _qf_s in "" .meta .emailed .dav .retry; do
    [ -e "$1$_qf_s" ] && mv "$1$_qf_s" "$LOC_QUEUE/failed/$_qf_base$_qf_s" 2>/dev/null
  done
  rm -rf "$1.claim" 2>/dev/null
  loc_ops "定位照片移入failed 文件=$_qf_base 原因=$2"
  loc_failed_prune
}
loc_failed_prune() { # failed/ 上限 LOC_FAILED_MAX 张：超限删最旧（连同 meta/标记/retry），记日志不静默
  _fp_n=0; for _fp_f in "$LOC_QUEUE/failed"/*.jpg; do [ -f "$_fp_f" ] && _fp_n=$((_fp_n+1)); done
  while [ "$_fp_n" -gt "$LOC_FAILED_MAX" ]; do
    _fp_old=$(ls -tr "$LOC_QUEUE/failed"/*.jpg 2>/dev/null | head -n 1)
    [ -n "$_fp_old" ] || break
    rm -f "$_fp_old" "$_fp_old.meta" "$_fp_old.emailed" "$_fp_old.dav" "$_fp_old.retry"
    loc_ops "定位照片failed超上限删除 文件=${_fp_old##*/} 上限${LOC_FAILED_MAX}张"
    _fp_n=$((_fp_n-1))
  done
}
loc_queue_prune() { # 队列超上限：最旧的移 failed/ 腾位，新照片不因积压被拒
  mkdir -p "$LOC_QUEUE" 2>/dev/null
  _qp_n=0; for _qp_f in "$LOC_QUEUE"/*.jpg; do [ -f "$_qp_f" ] && _qp_n=$((_qp_n+1)); done
  while [ "$_qp_n" -gt "$LOC_QUEUE_MAX" ]; do
    _qp_old=$(ls -tr "$LOC_QUEUE"/*.jpg 2>/dev/null | head -n 1)
    [ -n "$_qp_old" ] || break
    loc_queue_to_failed "$_qp_old" "队列超上限${LOC_QUEUE_MAX}张"
    _qp_n=$((_qp_n-1))
  done
}
loc_queue_claim() { # <jpg路径>：mkdir 原子 claim，防并发 deliver 双发同一张
  # claim pid 写任务真 pid+心跳续期（uf_lock_*，见 common.sh）：慢速网盘逐张
  # 上传再久也不按锁龄被抢双发，持 claim 任务被杀立刻回收不卡队。
  # 心跳 pid 累进 UF_CLAIM_HB_PIDS，deliver 结束统一停（claim 目录在送达/
  # 移 failed 时直接删，心跳校验到锁消失也会自退，统一停只是不留尾巴）
  if mkdir "$1.claim" 2>/dev/null; then
    uf_lock_claim "$1.claim"; UF_CLAIM_HB_PIDS="${UF_CLAIM_HB_PIDS:-} $UF_LOCK_HB_PID"; return 0
  fi
  uf_lock_stale "$1.claim" '(universal_forward|surge_forward)/(service|sms)[.]sh' || return 1 # 别人正在发这张
  uf_lock_steal "$1.claim"
  mkdir "$1.claim" 2>/dev/null || return 1
  uf_lock_claim "$1.claim"; UF_CLAIM_HB_PIDS="${UF_CLAIM_HB_PIDS:-} $UF_LOCK_HB_PID"; return 0
}
loc_queue_retry_bump() { # <jpg路径>：失败计数+1 并写下次重试时间；满上限移 failed/
  _qr_cnt=0; _qr_next=0
  [ -f "$1.retry" ] && read -r _qr_cnt _qr_next < "$1.retry"
  case "$_qr_cnt" in ''|*[!0-9]*) _qr_cnt=0 ;; esac
  _qr_cnt=$((_qr_cnt+1))
  if [ "$_qr_cnt" -ge "$LOC_QUEUE_MAXTRY" ]; then
    loc_queue_to_failed "$1" "累计失败${_qr_cnt}次达上限"
    return 0
  fi
  _qr_delay=60; _qr_i=1
  while [ "$_qr_i" -lt "$_qr_cnt" ] && [ "$_qr_delay" -lt 3600 ]; do _qr_delay=$((_qr_delay*2)); _qr_i=$((_qr_i+1)); done
  [ "$_qr_delay" -gt 3600 ] && _qr_delay=3600
  printf '%s %s\n' "$_qr_cnt" $(( $(date +%s) + _qr_delay )) > "$1.retry" 2>/dev/null
  chmod 600 "$1.retry" 2>/dev/null
}
_loc_queue_deliver_inner() { # <标签> <邮件正文>；调用方已持 deliver 锁
  _qd_label=$1; _qd_body=$2; _qd_sent=0; _qd_dav=0
  _qd_email_on=0; loc_photo_email_on && _qd_email_on=1
  _qd_dav_on=0; [ "$(conf_get loc_photo_dav)" = "1" ] && _qd_dav_on=1
  # 两通道都没开：照片留队等通道开启后补发，不删队不标已发
  if [ "$_qd_email_on" = "0" ] && [ "$_qd_dav_on" = "0" ]; then return 1; fi
  loc_queue_prune
  _qd_now=$(date +%s); _qd_claimed=""; _qd_nclaim=0
  for _qd_f in $(ls -tr "$LOC_QUEUE"/*.jpg 2>/dev/null); do
    [ "$_qd_nclaim" -ge "$LOC_QUEUE_BATCH" ] && break
    [ -f "$_qd_f" ] || continue
    if [ ! -s "$_qd_f" ]; then loc_queue_to_failed "$_qd_f" "附件缺失或空文件"; continue; fi
    _qd_cnt=0; _qd_next=0
    [ -f "$_qd_f.retry" ] && read -r _qd_cnt _qd_next < "$_qd_f.retry"
    case "$_qd_cnt" in ''|*[!0-9]*) _qd_cnt=0 ;; esac
    case "$_qd_next" in ''|*[!0-9]*) _qd_next=0 ;; esac
    if [ "$_qd_cnt" -ge "$LOC_QUEUE_MAXTRY" ]; then loc_queue_to_failed "$_qd_f" "累计失败${_qd_cnt}次达上限"; continue; fi
    [ "$_qd_next" -gt "$_qd_now" ] && continue # 退避未到点，本轮跳过不空转重试
    loc_queue_claim "$_qd_f" || continue
    _qd_claimed="$_qd_claimed $_qd_f"; _qd_nclaim=$((_qd_nclaim+1))
  done
  [ -n "$_qd_claimed" ] || return 1
  _qd_failed=""
  # 邮件附件：未发过的合并一封
  if [ "$_qd_email_on" = "1" ]; then
    _qd_attach=""; _qd_attach_files=""; _qd_n=0
    for _qd_f in $_qd_claimed; do
      [ -f "$_qd_f.emailed" ] && continue
      if [ ! -s "$_qd_f" ]; then loc_queue_to_failed "$_qd_f" "发送前附件缺失"; continue; fi
      _qd_attach="${_qd_attach:+$_qd_attach
}$_qd_f"; _qd_attach_files="$_qd_attach_files $_qd_f"; _qd_n=$((_qd_n+1))
    done
    if [ "$_qd_n" -gt 0 ]; then
      if LOC_ATTACH="$_qd_attach" MAIL_ONLY_ACCT="$(conf_get loc_photo_email_acct)" MAIL_TO_OVERRIDE="$(conf_get loc_photo_email_to)" send_email "$_qd_label" "$_qd_body" "locq$(date +%s)" loc; then
        for _qd_f in $_qd_attach_files; do : > "$_qd_f.emailed"; done
        _qd_sent=$_qd_n
      else
        loc_ops "定位照片邮件发送失败 留队退避重试 张数=$_qd_n"
        _qd_failed="$_qd_failed $_qd_attach_files"
      fi
    fi
  fi
  # 网盘兜底：逐张传
  if [ "$_qd_dav_on" = "1" ]; then
    for _qd_f in $_qd_claimed; do
      [ -f "$_qd_f" ] || continue # 已移 failed 的跳过
      [ -f "$_qd_f.dav" ] && continue
      if [ ! -s "$_qd_f" ]; then loc_queue_to_failed "$_qd_f" "上传前附件缺失"; continue; fi
      if timeout 180 sh "$MOD/gwcloud.sh" photo-upload "$_qd_f" >>"$LOCLOG" 2>&1; then
        : > "$_qd_f.dav"; _qd_dav=$((_qd_dav+1))
      else
        loc_ops "定位照片网盘上传失败 留队退避重试"
        case " $_qd_failed " in *" $_qd_f "*) ;; *) _qd_failed="$_qd_failed $_qd_f" ;; esac
      fi
    done
  fi
  # 全部启用通道都完成才删队；失败的记退避；最后释放 claim
  for _qd_f in $_qd_claimed; do
    [ -f "$_qd_f" ] || continue
    _qd_done=1
    if [ "$_qd_email_on" = "1" ] && [ ! -f "$_qd_f.emailed" ]; then _qd_done=0; fi
    if [ "$_qd_dav_on" = "1" ] && [ ! -f "$_qd_f.dav" ]; then _qd_done=0; fi
    if [ "$_qd_done" = "1" ]; then
      rm -f "$_qd_f" "$_qd_f.meta" "$_qd_f.emailed" "$_qd_f.dav" "$_qd_f.retry"
      rm -rf "$_qd_f.claim" 2>/dev/null
    else
      case " $_qd_failed " in *" $_qd_f "*) loc_queue_retry_bump "$_qd_f" ;; esac
      [ -f "$_qd_f" ] && rm -rf "$_qd_f.claim" 2>/dev/null
    fi
  done
  if [ "$_qd_sent" -gt 0 ] || [ "$_qd_dav" -gt 0 ]; then
    loc_ops "定位照片送达 邮件=$_qd_sent 网盘=$_qd_dav"
  fi
  [ "$_qd_sent" -gt 0 ] || [ "$_qd_dav" -gt 0 ]
}
loc_queue_deliver() { # <标签> <邮件正文>：队列照片邮件附件合并发+网盘逐张传，失败留队退避重试；成功合并提醒
  mkdir -p "$LOC_QUEUE" 2>/dev/null
  # deliver 单实例锁：并发调用（指令/守卫补发/错密）只有一个真发，其余直接返回留队
  _qd_lock="$LOC_QUEUE/.deliver.lock"
  # 锁 pid 写任务真 pid+心跳续期（uf_lock_*，见 common.sh）：邮件合并发+
  # 网盘逐张传（单张超时 180 秒、整批可超旧版 30 分钟锁龄）不被抢锁双发，
  # 持锁任务被杀立刻回收，不再因守护 pid 还活着永不 stale 全队停摆
  if ! mkdir "$_qd_lock" 2>/dev/null; then
    uf_lock_stale "$_qd_lock" '(universal_forward|surge_forward)/(service|sms)[.]sh' || return 1
    uf_lock_steal "$_qd_lock"
    mkdir "$_qd_lock" 2>/dev/null || return 1
  fi
  uf_lock_claim "$_qd_lock"; _qd_lock_ino=$UF_LOCK_INO; _qd_lock_hb=$UF_LOCK_HB_PID
  UF_CLAIM_HB_PIDS=""
  _loc_queue_deliver_inner "$1" "$2"; _qd_rc=$?
  for _qd_hb in $UF_CLAIM_HB_PIDS; do kill "$_qd_hb" 2>/dev/null; done
  UF_CLAIM_HB_PIDS=""
  uf_lock_release "$_qd_lock" "$_qd_lock_ino" "$_qd_lock_hb"
  return $_qd_rc
}
loc_gcj() { # <lat> <lng> WGS84 转 GCJ02，输出 glng,glat（境外不转换）
  awk -v lat="$1" -v lng="$2" 'BEGIN{
    pi=3.141592653589793; a=6378245.0; ee=0.00669342162296594323;
    if(lng<72.004||lng>137.8347||lat<0.8293||lat>55.8271){glat=lat;glng=lng}
    else{
      x=lng-105.0; y=lat-35.0;
      dlat=-100.0+2.0*x+3.0*y+0.2*y*y+0.1*x*y+0.2*sqrt(x<0?-x:x);
      dlat+=(20.0*sin(6.0*x*pi)+20.0*sin(2.0*x*pi))*2.0/3.0;
      dlat+=(20.0*sin(y*pi)+40.0*sin(y/3.0*pi))*2.0/3.0;
      dlat+=(160.0*sin(y/12.0*pi)+320.0*sin(y*pi/30.0))*2.0/3.0;
      dlng=300.0+x+2.0*y+0.1*x*x+0.1*x*y+0.1*sqrt(x<0?-x:x);
      dlng+=(20.0*sin(6.0*x*pi)+20.0*sin(2.0*x*pi))*2.0/3.0;
      dlng+=(20.0*sin(x*pi)+40.0*sin(x/3.0*pi))*2.0/3.0;
      dlng+=(150.0*sin(x/12.0*pi)+300.0*sin(x/30.0*pi))*2.0/3.0;
      rad=lat/180.0*pi; magic=1.0-ee*sin(rad)*sin(rad); sm=sqrt(magic);
      dlat=(dlat*180.0)/((a*(1.0-ee))/(magic*sm)*pi);
      dlng=(dlng*180.0)/((a/sm)*cos(rad)*pi);
      glat=lat+dlat; glng=lng+dlng;
    }
    printf "%.6f,%.6f", glng, glat }'
}
loc_map_url() { # <lat> <lng> WGS84：只用高德精简链接（只留 position，点开即看不依赖账号）
  printf 'https://uri.amap.com/marker?position=%s' "$(loc_gcj "$1" "$2")"
}
loc_dex_tmp() {
  _ldt=$(mktemp /data/local/tmp/.surge-loc-tool.XXXXXX.dex 2>/dev/null) || _ldt="/data/local/tmp/.surge-loc-tool.${TASK_ID:-$$}.dex"
  cp "$MOD/bin/loc-tool.dex" "$_ldt" 2>/dev/null && chmod 644 "$_ldt" 2>/dev/null && echo "$_ldt"
}
loc_env_init() { # app_process 需要 ART 环境，缺了静默空退出 rc=0；su 会剥环境、SSH 也没有，启动时补齐
  export ANDROID_DATA=${ANDROID_DATA:-/data} ANDROID_ROOT=${ANDROID_ROOT:-/system}
  export ANDROID_ART_ROOT=${ANDROID_ART_ROOT:-/apex/com.android.art}
  export ANDROID_I18N_ROOT=${ANDROID_I18N_ROOT:-/apex/com.android.i18n}
  export ANDROID_TZDATA_ROOT=${ANDROID_TZDATA_ROOT:-/apex/com.android.tzdata}
  if [ -z "$BOOTCLASSPATH" ] || [ -z "$DEX2OATBOOTCLASSPATH" ]; then
    for _le_z in $(pidof zygote64 zygote 2>/dev/null); do
      [ -r "/proc/$_le_z/environ" ] || continue
      _le_env=$(tr '\0' '\n' < "/proc/$_le_z/environ" 2>/dev/null)
      [ -n "$BOOTCLASSPATH" ] || BOOTCLASSPATH=$(printf '%s\n' "$_le_env" | sed -n 's/^BOOTCLASSPATH=//p' | head -n 1)
      [ -n "$DEX2OATBOOTCLASSPATH" ] || DEX2OATBOOTCLASSPATH=$(printf '%s\n' "$_le_env" | sed -n 's/^DEX2OATBOOTCLASSPATH=//p' | head -n 1)
      [ -n "$BOOTCLASSPATH" ] && [ -n "$DEX2OATBOOTCLASSPATH" ] && break
    done
  fi
  export BOOTCLASSPATH DEX2OATBOOTCLASSPATH
  LOC_APP_ENV="ANDROID_DATA=$ANDROID_DATA ANDROID_ROOT=$ANDROID_ROOT ANDROID_ART_ROOT=$ANDROID_ART_ROOT ANDROID_I18N_ROOT=$ANDROID_I18N_ROOT ANDROID_TZDATA_ROOT=$ANDROID_TZDATA_ROOT BOOTCLASSPATH=$BOOTCLASSPATH DEX2OATBOOTCLASSPATH=$DEX2OATBOOTCLASSPATH"
}
loc_env_init
loc_sq() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }
loc_get_dumpsys() { # app_process 空退出时的兜底：解析 dumpsys location 的 last location（锁屏也能取）
  _lgd_up=$(cut -d' ' -f1 /proc/uptime 2>/dev/null)
  timeout 10 dumpsys location 2>/dev/null | awk -v up="$_lgd_up" '
    /last location=Location\[/ {
      line=$0; sub(/.*last location=Location\[/, "", line)
      n=split(line, f, /[ ,]+/); prov=f[1]; lat=f[2]; lng=f[3]
      acc=9999; et=-1
      if (match(line, /hAcc=[0-9.]+/)) acc=substr(line, RSTART+5, RLENGTH-5)+0
      if (match(line, /et=\+[^ ]+/)) {
        e=substr(line, RSTART+4, RLENGTH-4); et=0
        if (match(e, /[0-9]+d/)) et+=substr(e, RSTART, RLENGTH-1)*86400
        if (match(e, /[0-9]+h/)) et+=substr(e, RSTART, RLENGTH-1)*3600
        if (match(e, /[0-9]+m[0-9]/)) et+=substr(e, RSTART, RLENGTH-2)*60
        if (match(e, /[0-9]+s/)) et+=substr(e, RSTART, RLENGTH-1)
      }
      if (lat==0 && lng==0) next
      if (lat<-90 || lat>90 || lng<-180 || lng>180) next
      age=(et>=0 && up>0) ? up-et : 999999; if (age<0) age=0
      key=prov","et; if (key in seen) next; seen[key]=1
      score=(age<180) ? acc : 100000+age
      if (best=="" || score<bscore) { best=prov" "lat" "lng" "acc" "int(age); bscore=score }
    }
    END { if (best!="") { print "LOC " best; exit 0 } print "LOC none"; exit 1 }'
}
loc_get() { # <timeoutSec>：以 system 身份取定位（root AppOp ignore 取不到）；失败原因记定位日志不吞
  _lg_dex=$(loc_dex_tmp)
  if [ -n "$_lg_dex" ]; then
    _lg_err="$DATA/.loc_err.$$"; : > "$_lg_err" 2>/dev/null
    _lg_out=$(timeout $(( ${1:-45} + 15 )) su system -c "$LOC_APP_ENV CLASSPATH=$_lg_dex app_process / LocTool loc $1" 2>>"$_lg_err"); _lg_rc=$?
    rm -f "$_lg_dex"
    case "$_lg_out" in
      "LOC "*) rm -f "$_lg_err"; printf '%s\n' "$_lg_out"; return $_lg_rc ;;
      *) loc_ops "定位取坐标 dex 无结果 rc=$_lg_rc out=$(printf '%s' "$_lg_out" | tr '\n\r' '  ' | cut -c1-160) err=$(tr '\n\r' '  ' < "$_lg_err" 2>/dev/null | cut -c1-160) 转 dumpsys 兜底" ;;
    esac
    rm -f "$_lg_err"
  else
    loc_ops "定位取坐标 dex 临时文件失败 转 dumpsys 兜底"
  fi
  loc_get_dumpsys
}
loc_sms_send() { # <号码> <正文>：system 身份发；su 剥环境，号码/正文单引号转义后进命令
  _ls_dex=$(loc_dex_tmp); [ -n "$_ls_dex" ] || return 1
  timeout 30 su system -c "$LOC_APP_ENV CLASSPATH=$_ls_dex app_process / LocTool sms $(loc_sq "$1") $(loc_sq "$2")"; _ls_rc=$?
  rm -f "$_ls_dex"; return $_ls_rc
}
loc_failed_count() {
  _lfc_dex=$(loc_dex_tmp); [ -n "$_lfc_dex" ] || return 1
  _lfc_out=$(timeout 10 su system -c "$LOC_APP_ENV CLASSPATH=$_lfc_dex app_process / LocTool failed" 2>/dev/null); _lfc_rc=$?
  rm -f "$_lfc_dex"
  [ "$_lfc_rc" = "0" ] || return 1
  case "$_lfc_out" in "FAILED "*) _lfc_n=${_lfc_out#FAILED } ;; *) return 1 ;; esac
  case "$_lfc_n" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$_lfc_n"
}
loc_locked() {
  timeout 5 dumpsys trust 2>/dev/null | grep -qi 'deviceLocked=true' && return 0
  timeout 5 dumpsys window policy 2>/dev/null | grep -qiE 'isStatusBarKeyguard=true|showing=true.*keyguard|keyguardShowing=true' && return 0
  return 1
}
# 正文拼装：按发送内容开关（坐标/电量/地图链接，默认全开）逐项拼
# 输入全局 _lh_coord _lh_acc _lh_map _lh_bat _lh_addr _lh_photo(1=本次有照片)
loc_build_bodies() {
  _lh_zh=1; loc_sms_zh || _lh_zh=0
  _lh_hm=$(date '+%H:%M'); if [ "$_lh_zh" = "1" ]; then _lh_time=$(date '+%d日%H:%M'); else _lh_time=$(date '+%d %H:%M'); fi
  _lh_bat_pct=$(printf '%s' "$_lh_bat" | sed -n 's/^\([0-9]*%\).*/\1/p')
  _lh_acc_i=$(printf '%s' "$_lh_acc" | sed -n 's/^\([0-9]*\).*/\1/p')
  _lh_c_coord=1; loc_opt_on loc_coord 1 || _lh_c_coord=0
  _lh_c_bat=1; loc_opt_on loc_battery 1 || _lh_c_bat=0
  _lh_c_map=1; loc_opt_on loc_maplink 1 || _lh_c_map=0
  _lh_dest_bark=""; _lh_dest_sms=""; _lh_dest_mail=""
  if [ "${_lh_photo:-0}" = "1" ]; then
    _lh_dest_bark=$(loc_photo_dest bark); _lh_dest_sms=$(loc_photo_dest sms); _lh_dest_mail=$(loc_photo_dest email)
  fi
  if [ -n "$_lh_coord" ]; then
    _lh_bark="$_lh_hm"
    [ "$_lh_c_coord" = "1" ] && _lh_bark="$_lh_bark $_lh_coord${_lh_acc_i:+ ±${_lh_acc_i}m}"
    [ "$_lh_c_bat" = "1" ] && [ -n "$_lh_bat_pct" ] && { if [ "$_lh_zh" = "1" ]; then _lh_bark="$_lh_bark 电量$_lh_bat_pct"; else _lh_bark="$_lh_bark BAT$_lh_bat_pct"; fi; }
    [ -n "${_lh_addr:-}" ] && _lh_bark="$_lh_bark\n$_lh_addr"
    [ "$_lh_c_map" = "1" ] && _lh_bark="$_lh_bark\n$_lh_map"
    _lh_sms="$_lh_hm"
    [ "$_lh_c_coord" = "1" ] && { if [ "$_lh_zh" = "1" ]; then _lh_sms="$_lh_sms $_lh_coord${_lh_acc_i:+ 精${_lh_acc_i}m}"; else _lh_sms="$_lh_sms $_lh_coord${_lh_acc_i:+ +-${_lh_acc_i}m}"; fi; }
    [ "$_lh_c_bat" = "1" ] && [ -n "$_lh_bat_pct" ] && { if [ "$_lh_zh" = "1" ]; then _lh_sms="$_lh_sms 电$_lh_bat_pct"; else _lh_sms="$_lh_sms BAT$_lh_bat_pct"; fi; }
    [ "$_lh_c_map" = "1" ] && _lh_sms="$_lh_sms $_lh_map"
    if [ "$_lh_zh" = "1" ]; then
      _lh_email="时间: $_lh_time"
      [ "$_lh_c_coord" = "1" ] && _lh_email="$_lh_email\n坐标: $_lh_coord\n误差: 约${_lh_acc_i:-未知}米"
      [ -n "${_lh_addr:-}" ] && _lh_email="$_lh_email\n地址: $_lh_addr"
      [ "$_lh_c_bat" = "1" ] && _lh_email="$_lh_email\n电量: ${_lh_bat:-未知}"
      [ "$_lh_c_map" = "1" ] && _lh_email="$_lh_email\n地图: $_lh_map"
    else
      _lh_email="Time: $_lh_time"
      [ "$_lh_c_coord" = "1" ] && _lh_email="$_lh_email\nCoord: $_lh_coord\nAcc: +-${_lh_acc_i:-?}m"
      [ -n "${_lh_addr:-}" ] && _lh_email="$_lh_email\nAddr: $_lh_addr"
      [ "$_lh_c_bat" = "1" ] && _lh_email="$_lh_email\nBattery: ${_lh_bat:-?}"
      [ "$_lh_c_map" = "1" ] && _lh_email="$_lh_email\nMap: $_lh_map"
    fi
  else
    if [ "$_lh_zh" = "1" ]; then _lh_bark="$_lh_hm 定位失败"; else _lh_bark="$_lh_hm LOC FAIL"; fi
    [ "$_lh_c_bat" = "1" ] && [ -n "$_lh_bat_pct" ] && { if [ "$_lh_zh" = "1" ]; then _lh_bark="$_lh_bark 电量$_lh_bat_pct"; else _lh_bark="$_lh_bark BAT$_lh_bat_pct"; fi; }
    if [ "$_lh_zh" = "1" ]; then _lh_sms="$_lh_hm 定位失败"; else _lh_sms="$_lh_hm LOC FAIL"; fi
    [ "$_lh_c_bat" = "1" ] && [ -n "$_lh_bat_pct" ] && { if [ "$_lh_zh" = "1" ]; then _lh_sms="$_lh_sms 电$_lh_bat_pct"; else _lh_sms="$_lh_sms BAT$_lh_bat_pct"; fi; }
    if [ "$_lh_zh" = "1" ]; then _lh_email="时间: $_lh_time\n定位失败"; [ "$_lh_c_bat" = "1" ] && _lh_email="$_lh_email\n电量: ${_lh_bat:-未知}";
    else _lh_email="Time: $_lh_time\nLOC FAIL"; [ "$_lh_c_bat" = "1" ] && _lh_email="$_lh_email\nBattery: ${_lh_bat:-?}"; fi
  fi
  _lh_custom=""; [ "$(conf_get loc_custom_on)" = "1" ] && _lh_custom=$(conf_get loc_custom)
  if [ -n "$_lh_custom" ]; then
    _lh_bark="$_lh_bark\n$_lh_custom"; _lh_sms="$_lh_sms $_lh_custom"; if [ "$_lh_zh" = "1" ]; then _lh_email="$_lh_email\n自定义: $_lh_custom"; else _lh_email="$_lh_email\n$_lh_custom"; fi
  fi
  [ -n "$_lh_dest_bark" ] && _lh_bark="$_lh_bark\n$_lh_dest_bark"
  [ -n "$_lh_dest_sms" ] && _lh_sms="$_lh_sms $_lh_dest_sms"
  [ -n "$_lh_dest_mail" ] && _lh_email="$_lh_email\n$_lh_dest_mail"
  _lh_body=$_lh_email
}
loc_fetch() { # 取定位+电量填 _lh_*（坐标/误差/地图/电量）
  _lh_coord=""; _lh_acc=""; _lh_map=""; _lh_addr=""; _lh_bat=$(loc_battery)
  _lh_out=$(loc_get "${LOC_GET_TIMEOUT:-45}" 2>>"$DATA/sms.log"); _lh_rc=$?
  case "$_lh_out" in
    "LOC none") loc_ops "定位转发取坐标失败 原因=无可用位置(dex 与 dumpsys 均无) rc=$_lh_rc" ;;
    "LOC "*) set -- $_lh_out
      case "${6:-}" in ''|*[!0-9]*) _lh_age=999999 ;; *) _lh_age=$6 ;; esac
      if [ "$_lh_age" -gt 180 ]; then loc_ops "定位转发取坐标失败 原因=坐标过旧 age=${_lh_age}s 超过180s 不当当前坐标发送"
      else case "$3,$4" in "0.000000,0.000000"|","|*[!0-9.,-]*) loc_ops "定位转发取坐标失败 原因=无效坐标" ;;
        *) if awk -v a="$3" -v b="$4" 'BEGIN{exit !(a>=-90&&a<=90&&b>=-180&&b<=180&&(a!=0||b!=0))}'; then
             _lh_coord="$3,$4"; _lh_acc=$5; _lh_map=$(loc_map_url "$3" "$4"); _lh_addr=""
           else loc_ops "定位转发取坐标失败 原因=坐标超范围"; fi ;;
      esac; fi ;;
    *) loc_ops "定位转发取坐标失败 原因=非LOC输出 rc=$_lh_rc out=$(printf '%s' "$_lh_out" | tr '\n\r' '  ' | cut -c1-160)" ;;
  esac
}
loc_send_quick() { # <statekey>：Bark+短信抢速度先发精简坐标（邮箱随后发完整版）
  _sq_key=$1
  if [ "$(conf_get loc_bark)" = "1" ]; then
    if PUSH_ONLY_CHAN="$(conf_get loc_bark_chan)" send_push "" "$_lh_bark" loc loc "" "$_sq_key"; then _lh_ok=1; _lh_way="${_lh_way:+$_lh_way+}Bark"; fi
  fi
  if [ "$(conf_get loc_sms_reply)" = "1" ]; then
    _sq_nums=$(conf_get loc_reply_number)
    _sq_oldifs=$IFS; IFS=',;，；'; set -f; set -- $_sq_nums; set +f; IFS=$_sq_oldifs
    _sq_tried=0; _sq_ok=0; _sq_fail=0
    for _sq_num in "$@"; do
      _sq_num=$(printf '%s' "$_sq_num" | tr -d ' -')
      case "$_sq_num" in +[0-9]*) _sq_digits=${_sq_num#+} ;; [0-9]*) _sq_digits=$_sq_num ;; *) continue ;; esac
      case "$_sq_digits" in ''|*[!0-9]*) continue ;; esac
      [ "${#_sq_digits}" -ge 5 ] && [ "${#_sq_digits}" -le 20 ] || continue
      _sq_tried=1
      # 短信回传按号码标识记 done/try：loc_handle 中途被杀重跑时已发号码不重发
      _sq_rid="sms_h$(uf_hash_id "$_sq_num")"
      if [ -n "$_sq_key" ] && done_check "${_sq_key}_$_sq_rid"; then _sq_ok=1; _lh_ok=1; continue; fi
      [ -n "$_sq_key" ] && try_mark "${_sq_key}_$_sq_rid"
      if loc_sms_send "$_sq_num" "$_lh_sms" >>"$LOCLOG" 2>&1; then
        _sq_ok=1; _lh_ok=1; stat_inc loc 1 0
        if [ -n "$_sq_key" ]; then done_mark "${_sq_key}_$_sq_rid"; try_clear "${_sq_key}_$_sq_rid"; fi
      else _sq_fail=1; stat_inc loc 0 1; fi
    done
    [ "$_sq_ok" = "1" ] && _lh_way="${_lh_way:+$_lh_way+}短信"
    [ "$_sq_fail" = "1" ] && _lh_way="${_lh_way:+$_lh_way+}短信失败"
    [ "$_sq_tried" = "1" ] || { _lh_way="${_lh_way:+$_lh_way+}短信失败"; loc_ops "定位转发短信回传失败 原因=回传号码为空或格式不对"; }
  fi
}
loc_history() { # <成功1/失败0> <通道>
  uf_rec_lock
  _hh_time=$(date '+%F %T')
  if [ "$1" = "1" ]; then echo "$_hh_time 成功 $2" > "$STATE/loc_last.txt"; echo "$_hh_time 成功 $2" >> "$STATE/loc_history.txt"
  else echo "$_hh_time 失败" > "$STATE/loc_last.txt"; echo "$_hh_time 失败" >> "$STATE/loc_history.txt"; fi
  tail -n 100 "$STATE/loc_history.txt" > "$STATE/.loc_hist.tmp.${TASK_ID:-$$}" && mv "$STATE/.loc_hist.tmp.${TASK_ID:-$$}" "$STATE/loc_history.txt"
  chmod 600 "$STATE/loc_history.txt" 2>/dev/null
  uf_rec_unlock
}
loc_armed() { [ -f "$STATE/loc_armed" ]; }
loc_arm() {
  _la_locked=0; loc_locked && _la_locked=1
  printf '%s %s %s\n' "$(date +%s)" "$_la_locked" "${LOC_P:-loc_}" > "$STATE/loc_armed"; chmod 600 "$STATE/loc_armed" 2>/dev/null
  if loc_cmd_on loc; then loc_repeat_schedule 0; else rm -f "$STATE/loc_repeat_next" 2>/dev/null; fi
}
loc_disarm() { rm -f "$STATE/loc_armed" "$STATE/loc_repeat_next" 2>/dev/null; loc_ops "定位转发已解除 原因=正确解锁"; }
loc_repeat_mins() { # 输出合法间隔列表（分钟，逗号分隔），非法回默认 10,20,30
  _rm=$(conf_get loc_repeat_mins | tr -d ' ')
  case "$_rm" in ''|*[!0-9,]*) _rm="10,20,30" ;; esac
  printf '%s' "$_rm" | awk -F, '{o="";for(i=1;i<=NF;i++){if($i>=1&&$i<=1440){o=o (o?",":"") $i}}print (o==""?"10,20,30":o)}'
}
loc_repeat_schedule() { # <idx>：按第 idx 个间隔排下次重发（走完按最后一个循环）
  loc_opt_on loc_repeat_on 1 || { rm -f "$STATE/loc_repeat_next" 2>/dev/null; return 0; }
  _rs_mins=$(loc_repeat_mins)
  _rs_min=$(printf '%s' "$_rs_mins" | awk -F, -v i=$(($1+1)) '{print (i<=NF?$i:$NF)}')
  case "$_rs_min" in ''|*[!0-9]*) _rs_min=10 ;; esac
  printf '%s %s\n' $(( $(date +%s) + _rs_min * 60 )) "$1" > "$STATE/loc_repeat_next"
  chmod 600 "$STATE/loc_repeat_next" 2>/dev/null
}
loc_ring() { # 响铃+闪光（勾选才闪，昼夜都闪）+振动（勾选才振）；响铃盖过静音在 LocTool 写死
  _lr_vib=novib; [ "$(conf_get loc_vibrate)" = "1" ] && _lr_vib=vib
  _lr_flash=noflash; loc_flash_on && _lr_flash=flash
  ( CLASSPATH="$MOD/bin/loc-tool.dex" timeout 45 app_process / LocTool alarm 30 "$_lr_vib" "$_lr_flash" >>"$DATA/sms.log" 2>&1 & )
  _lh_ok=1; _lh_way="${_lh_way:+$_lh_way+}响铃"
}
loc_handle() { # <id>：命中指令逐条执行（共用暗号一起生效）；响铃不勾收到即发时等下一条暗号
  _lh_id=$1; _lh_ok=0; _lh_way=""; _lh_photo=0
  _lh_was_armed=0; loc_armed && _lh_was_armed=1
  loc_arm
  loc_ops "定位指令触发 指令=$LOC_CMDS"
  _lh_do_loc=0; loc_cmd_hit loc && _lh_do_loc=1
  _lh_do_photo=0; loc_cmd_hit photo && { _lh_do_photo=1; _lh_photo=1; }
  if [ "$_lh_do_loc" = "1" ] || [ "$_lh_do_photo" = "1" ]; then
    loc_fetch; loc_build_bodies
  else
    _lh_coord=""; _lh_acc=""; _lh_map=""; _lh_addr=""; _lh_bat=$(loc_battery); loc_build_bodies
  fi
  [ "$_lh_do_loc" = "1" ] && loc_send_quick "loc$_lh_id"
  _lh_shot=""
  if [ "$_lh_do_photo" = "1" ]; then
    _lh_lat=""; _lh_lng=""
    [ -n "$_lh_coord" ] && { _lh_lat=${_lh_coord%,*}; _lh_lng=${_lh_coord#*,}; }
    _lh_shot=$(loc_capture_queue trigger "$_lh_lat" "$_lh_lng" 拍照指令)
    [ -n "$_lh_shot" ] || loc_ops "定位拍照失败"
  fi
  _lh_mailed=0
  if [ -n "$_lh_shot" ]; then
    if loc_queue_deliver "位置" "$_lh_email"; then _lh_ok=1; _lh_way="${_lh_way:+$_lh_way+}照片"; _lh_mailed=1; fi
  fi
  if [ "$_lh_do_loc" = "1" ] && [ "$(conf_get loc_email)" = "1" ] && [ "$_lh_mailed" = "0" ]; then
    if MAIL_ONLY_ACCT="$(conf_get loc_email_acct)" MAIL_TO_OVERRIDE="$(conf_get loc_email_to)" send_email "位置" "$_lh_email" "loc$_lh_id" loc; then _lh_ok=1; _lh_way="${_lh_way:+$_lh_way+}邮箱"; fi
  fi
  if loc_cmd_hit ring; then
    if [ "$(conf_get loc_ring_immediate)" = "1" ] || [ "$_lh_was_armed" = "1" ]; then loc_ring
    else _lh_way="${_lh_way:+$_lh_way+}响铃待下一条"; _lh_ok=1; fi
  fi
  _lh_way="${_lh_way:+$_lh_way+}锁定" # 任意指令触发自动锁定（loc_arm+守卫），无单独锁定指令
  # 先原子推进基线再清 done/记历史：中途被杀也不会重跑整条暗号全通道重发；
  # 崩在清标记前只留孤儿标记（done_gc 清），崩在记历史前只少一条历史记录
  write_last "$_lh_id"
  done_clear "loc$_lh_id"
  loc_history "$_lh_ok" "$_lh_way"
  loc_ops "定位指令完成 通道=$_lh_way"
}
loc_resend() { # <标签>：重复发送/低电量，只发文字坐标不拍照
  _lh_ok=0; _lh_way=""; _lh_photo=0
  loc_fetch; loc_build_bodies
  _lr_key="locr$(date +%s)"
  loc_send_quick "$_lr_key"
  if [ "$(conf_get loc_email)" = "1" ] && MAIL_ONLY_ACCT="$(conf_get loc_email_acct)" MAIL_TO_OVERRIDE="$(conf_get loc_email_to)" send_email "位置" "$_lh_email" "$_lr_key" loc; then _lh_ok=1; _lh_way="${_lh_way:+$_lh_way+}邮箱"; fi
  done_clear "$_lr_key"
  loc_history "$_lh_ok" "$1:$_lh_way"
  loc_ops "定位转发$1 通道=$_lh_way"
}
loc_test_prog() { mkdir -p "$STATE" 2>/dev/null; printf '%s\n' "$1" >> "$STATE/loc_test_prog.txt"; chmod 600 "$STATE/loc_test_prog.txt" 2>/dev/null; }
loc_test() { # 面板测试 [real]：模拟只测 Bark/邮箱；real 取真定位按勾选通道发。测试不响铃不振动不进已触发状态
  _lt_real=0; [ "$1" = "real" ] && _lt_real=1
  mkdir -p "$STATE" 2>/dev/null; : > "$STATE/loc_test_prog.txt"; chmod 600 "$STATE/loc_test_prog.txt" 2>/dev/null
  trap 'loc_test_prog "CANCEL 测试已取消"; loc_ops "定位转发测试已取消"; exit 130' TERM INT
  # 总超时看门狗：取定位/拍照/发送串行任一卡住，75 秒整组终止并写明，不让弹窗无限等
  ( sleep 75; if timeout 1 grep -qa 'loc-test-run' "/proc/$$/cmdline" 2>/dev/null; then
      loc_test_prog "DONE 测试失败：超时已终止（某一步卡住，看定位日志）"; loc_ops "定位转发测试超时终止"
      kill -TERM -$$ 2>/dev/null; kill -TERM $$ 2>/dev/null; fi ) >>"$DATA/sms.log" 2>&1 < /dev/null &
  _lh_ok=0; _lh_way=""; _lh_photo=0; _lt_shot=""
  if [ "$_lt_real" = "1" ]; then
    loc_test_prog "正在取真实定位…"
    LOC_GET_TIMEOUT=20 loc_fetch
    if [ -n "$_lh_coord" ]; then loc_test_prog "OK 已取到真实定位"; else loc_test_prog "FAIL 未取到真实定位（室内信号弱或定位未开启）"; fi
    if loc_cmd_on photo; then
      _lh_photo=1; loc_test_prog "正在拍照…"
      _lt_lat=""; _lt_lng=""; [ -n "$_lh_coord" ] && { _lt_lat=${_lh_coord%,*}; _lt_lng=${_lh_coord#*,}; }
      _lt_shot=$(LOC_CAM_WAIT=8 loc_capture_queue test "$_lt_lat" "$_lt_lng" 测试拍照)
      if [ -n "$_lt_shot" ]; then loc_test_prog "OK 拍照完成"; else loc_test_prog "FAIL 拍照失败"; fi
    fi
  else
    loc_test_prog "正在取定位（内容同真发，不响铃/不拍照/不发短信）…"
    LOC_GET_TIMEOUT=20 loc_fetch
    if [ -n "$_lh_coord" ]; then loc_test_prog "OK 已取到定位"; else loc_test_prog "FAIL 未取到定位（室内信号弱或定位未开启）"; fi
  fi
  loc_build_bodies
  _lt_tried=0; _lt_key="loctest$(date +%s)"
  if [ "$(conf_get loc_bark)" = "1" ]; then
    _lt_tried=1; loc_test_prog "正在发送 Bark…"
    PUSH_ONLY_CHAN="$(conf_get loc_bark_chan)" send_push "" "$_lh_bark" loc loc "" "$_lt_key"; _lt_rc=$?
    if [ "$_lt_rc" -eq 0 ]; then _lh_ok=1; _lh_way="Bark"; loc_test_prog "OK Bark 已发出"
    elif [ "$_lt_rc" -eq 2 ]; then _lt_tried=0; loc_test_prog "SKIP Bark 未配置可用通道"
    else loc_test_prog "FAIL Bark 发送失败"; fi
  else loc_test_prog "Bark 未开启，跳过"; fi
  if [ "$(conf_get loc_email)" = "1" ]; then
    _lt_tried=1; loc_test_prog "正在发送邮箱…"
    if [ -n "$_lt_shot" ] && loc_photo_email_on; then
      if LOC_ATTACH="$LOC_QUEUE/$_lt_shot" MAIL_ONLY_ACCT="$(conf_get loc_photo_email_acct)" MAIL_TO_OVERRIDE="$(conf_get loc_photo_email_to)" send_email "位置" "$_lh_email" "$_lt_key" loc; then
        : > "$LOC_QUEUE/$_lt_shot.emailed"; _lh_ok=1; _lh_way="${_lh_way:+$_lh_way+}邮箱"; loc_test_prog "OK 邮箱已发出（带照片附件）"
      else loc_test_prog "FAIL 邮箱发送失败"; fi
    elif MAIL_ONLY_ACCT="$(conf_get loc_email_acct)" MAIL_TO_OVERRIDE="$(conf_get loc_email_to)" send_email "位置" "$_lh_email" "$_lt_key" loc; then
      _lh_ok=1; _lh_way="${_lh_way:+$_lh_way+}邮箱"; loc_test_prog "OK 邮箱已发出"
    else loc_test_prog "FAIL 邮箱发送失败"; fi
  else loc_test_prog "邮箱未开启，跳过"; fi
  if [ "$_lt_real" = "1" ] && [ "$(conf_get loc_sms_reply)" = "1" ]; then
    _lt_tried=1; loc_test_prog "正在发送短信回传…"
    _lt_nums=$(conf_get loc_reply_number)
    _lt_oldifs=$IFS; IFS=',;，；'; set -f; set -- $_lt_nums; set +f; IFS=$_lt_oldifs
    _lt_sms_ok=0
    for _lt_num in "$@"; do
      _lt_num=$(printf '%s' "$_lt_num" | tr -d ' -')
      case "$_lt_num" in +[0-9]*) _lt_digits=${_lt_num#+} ;; [0-9]*) _lt_digits=$_lt_num ;; *) continue ;; esac
      case "$_lt_digits" in ''|*[!0-9]*) continue ;; esac
      [ "${#_lt_digits}" -ge 5 ] && [ "${#_lt_digits}" -le 20 ] || continue
      if loc_sms_send "$_lt_num" "$_lh_sms" >>"$LOCLOG" 2>&1; then _lt_sms_ok=1; stat_inc loc 1 0; else stat_inc loc 0 1; fi
    done
    if [ "$_lt_sms_ok" = "1" ]; then _lh_ok=1; _lh_way="${_lh_way:+$_lh_way+}短信"; loc_test_prog "OK 短信回传已发出"
    else loc_test_prog "FAIL 短信回传发送失败"; fi
  elif [ "$_lt_real" = "1" ]; then loc_test_prog "短信回传未开启，跳过"; fi
  # 测试照片不留队，避免守护误补发
  [ -n "$_lt_shot" ] && rm -f "$LOC_QUEUE/$_lt_shot" "$LOC_QUEUE/$_lt_shot.meta" "$LOC_QUEUE/$_lt_shot.emailed" "$LOC_QUEUE/$_lt_shot.dav" "$LOC_QUEUE/$_lt_shot.retry" && rm -rf "$LOC_QUEUE/$_lt_shot.claim"
  done_clear "$_lt_key"
  trap - TERM INT
  if [ "$_lh_ok" = "1" ]; then
    loc_test_prog "DONE 测试成功：$_lh_way 已收到测试消息"; echo "LOC_TEST_OK $_lh_way"; loc_ops "定位转发测试成功 通道=$_lh_way"; return 0; fi
  if [ "$_lt_tried" = "0" ]; then loc_test_prog "DONE 测试失败：未开启回传通道，先勾选并保存再测试"
  else loc_test_prog "DONE 测试失败：已开启通道均发送失败"; fi
  echo "LOC_TEST_FAIL 未开启回传通道或发送失败"; loc_ops "定位转发测试失败"; return 1
}
loc_test_start() {
  mkdir -p "$STATE" 2>/dev/null
  _lts_pid=$(cat "$STATE/loc_test.pid" 2>/dev/null)
  if [ -n "$_lts_pid" ] && timeout 1 grep -qa 'loc-test-run' "/proc/$_lts_pid/cmdline" 2>/dev/null; then echo "LOC_TEST_STARTED"; return 0; fi
  : > "$STATE/loc_test_prog.txt"; chmod 600 "$STATE/loc_test_prog.txt" 2>/dev/null
  # setsid 会 fork，$! 不是真 pid，取消失效看着卡死；内层写 $$ 再 exec，pid 准确且自成进程组可整组取消
  LOC_P=${LOC_P:-} setsid sh -c 'echo $$ > "$1"; exec sh "$2/sms.sh" loc-test-run "$3"' _ "$STATE/loc_test.pid" "$MOD" "$1" >>"$DATA/sms.log" 2>&1 < /dev/null &
  chmod 600 "$STATE/loc_test.pid" 2>/dev/null
  echo "LOC_TEST_STARTED"
}
loc_test_cancel() {
  _ltc_pid=$(cat "$STATE/loc_test.pid" 2>/dev/null)
  if [ -n "$_ltc_pid" ] && timeout 1 grep -qa 'loc-test-run' "/proc/$_ltc_pid/cmdline" 2>/dev/null; then
    kill -TERM -"$_ltc_pid" 2>/dev/null || kill -TERM "$_ltc_pid" 2>/dev/null
    echo "LOC_TEST_CANCELLING"
  else echo "LOC_TEST_NOT_RUNNING"; fi
}

# 锁屏拍照（关机/错密）：总闸+各自开关即生效。错密每错一次拍一组、无冷却；关机保留 30 秒防电源菜单重复。
cam_alert_handle() { # <配置键> <冷却秒> <前缀> <标签>
  _ca_key=$1; _ca_cd_sec=$2; _ca_pre=$3; _ca_label=$4
  [ "$(conf_get loc_enabled)" = "1" ] && [ "$(conf_get "$_ca_key")" = "1" ] || return 0
  loc_locked || return 0
  if [ "$_ca_cd_sec" -gt 0 ]; then
    _ca_now=$(date +%s); _ca_last=$(cat "$STATE/loc_${_ca_pre}_last" 2>/dev/null)
    case "$_ca_last" in ''|*[!0-9]*) _ca_last=0 ;; esac
    [ $((_ca_now - _ca_last)) -lt "$_ca_cd_sec" ] && return 0
    echo "$_ca_now" > "$STATE/loc_${_ca_pre}_last"; chmod 600 "$STATE/loc_${_ca_pre}_last" 2>/dev/null
  fi
  _ca_lat=""; _ca_lng=""; _ca_coord=""; _ca_map=""; _ca_addr=""
  _ca_out=$(loc_get 5 2>>"$DATA/sms.log")
  case "$_ca_out" in
    "LOC "*) set -- $_ca_out
      if awk -v a="$3" -v b="$4" 'BEGIN{exit !(a>=-90&&a<=90&&b>=-180&&b<=180&&(a!=0||b!=0))}' 2>/dev/null; then
        _ca_lat=$3; _ca_lng=$4; _ca_coord="$3,$4"; _ca_map=$(loc_map_url "$3" "$4"); _ca_addr=""; fi ;;
  esac
  _ca_shot=$(loc_capture_queue "$_ca_pre" "$_ca_lat" "$_ca_lng" "$_ca_label")
  if [ -z "$_ca_shot" ]; then loc_ops "${_ca_label}失败 原因=拍照失败"; return 0; fi
  _lh_coord=$_ca_coord; _lh_acc=""; _lh_map=$_ca_map; _lh_addr=$_ca_addr; _lh_bat=$(loc_battery); _lh_photo=1
  loc_build_bodies
  _ca_body="$_ca_label
$_lh_email"
  if loc_queue_deliver "$_ca_label" "$_ca_body"; then
    loc_history 1 "$_ca_label"; loc_ops "$_ca_label 成功"
  else
    # 没网/通道未开：照片留队，联网后守护补发（照片只走邮箱/WebDAV）
    loc_history 0 "$_ca_label"; loc_ops "$_ca_label 照片已入队待补发"
  fi
}
loc_cam_pick() { # <loc_shutdown_cam|loc_unlock_fail_cam>：任一策略开了就用该策略参数回传
  for _cp_p in $(loc_strategies); do LOC_P=$_cp_p
    if [ "$(conf_get loc_on)" != "0" ] && [ "$(conf_get "$1")" = "1" ]; then return 0; fi
  done
  LOC_P=""; return 1
}
shutdown_cam_handle() { loc_cam_pick loc_shutdown_cam && cam_alert_handle loc_shutdown_cam 30 shutdown 关机拍照; LOC_P=""; }
unlock_fail_handle() { loc_cam_pick loc_unlock_fail_cam && cam_alert_handle loc_unlock_fail_cam 0 unlockfail 错密拍照; LOC_P=""; }
unlock_fail_tick() { # 单次检查(_uf_base由调用方保持);返回1=未启用(调用方可放慢);暗号逻辑不变
    if [ "$(conf_get loc_enabled)" = "1" ] && loc_cam_pick loc_unlock_fail_cam; then LOC_P=""
      _uf_n=$(loc_failed_count)
      case "$_uf_n" in ''|*[!0-9]*) ;; *)
        if [ -z "$_uf_base" ]; then _uf_base=$_uf_n
        elif [ "$_uf_n" -gt "$_uf_base" ]; then
          _uf_k=$((_uf_n - _uf_base)); _uf_base=$_uf_n
          [ "$_uf_k" -gt 5 ] && _uf_k=5
          while [ "$_uf_k" -gt 0 ]; do if [ -n "$UNLOCK_BG" ]; then ( TASK_ID="uf$(date +%s)-$_uf_k"; unlock_fail_handle ) >>"$DATA/sms.log" 2>&1 < /dev/null & else unlock_fail_handle; fi; _uf_k=$((_uf_k-1)); done
        elif [ "$_uf_n" -lt "$_uf_base" ]; then _uf_base=$_uf_n; fi ;;
      esac
      return 0
    else _uf_base=""; return 1; fi
}
unlock_fail_guard() { # <sms主进程pid>：失败次数增多几次就拍几组（无冷却）
  _uf_base=""
  while kill -0 "$1" 2>/dev/null; do
    if unlock_fail_tick; then sleep 3; else sleep 10; fi
  done
}
shutdown_guard() { # <守护pid>;locguard.pid由启动方用$!写(子壳$$是父pid,写这里会写错)
  # logcat 与读循环分开拉起并记 pid：收到 TERM/守护已死时 cleanup 杀 guard 的
  # logcat+读循环，不留孤儿 logcat 常驻（原管道写法杀子壳留 logcat）
  _sg_parent=$1; _sg_logcat=""; _sg_reader=""; _sg_fifo=""
  _sg_cleanup() {
    [ -n "$_sg_reader" ] && kill "$_sg_reader" 2>/dev/null
    [ -n "$_sg_logcat" ] && kill "$_sg_logcat" 2>/dev/null
    _sg_n=0
    while [ $_sg_n -lt 20 ]; do
      _sg_alive=0
      [ -n "$_sg_reader" ] && kill -0 "$_sg_reader" 2>/dev/null && _sg_alive=1
      [ -n "$_sg_logcat" ] && kill -0 "$_sg_logcat" 2>/dev/null && _sg_alive=1
      [ "$_sg_alive" = "0" ] && break
      sleep 0.1 2>/dev/null || sleep 1; _sg_n=$((_sg_n+1))
    done
    [ -n "$_sg_reader" ] && kill -9 "$_sg_reader" 2>/dev/null
    [ -n "$_sg_logcat" ] && kill -9 "$_sg_logcat" 2>/dev/null
    [ -n "$_sg_fifo" ] && rm -f "$_sg_fifo" 2>/dev/null
    _sg_reader=""; _sg_logcat=""; _sg_fifo=""
  }
  trap '_sg_cleanup; exit 0' TERM INT
  trap '_sg_cleanup' EXIT
  while kill -0 "$_sg_parent" 2>/dev/null; do
    _sg_fifo="$STATE/.shutdown_fifo.$$-$(date +%s)"
    rm -f "$_sg_fifo" 2>/dev/null
    if ! mkfifo "$_sg_fifo" 2>/dev/null; then sleep 5; continue; fi
    # -T 取当前时刻:只跟新日志。旧 -T 1 会重放最后一行匹配日志,guard 重启后
    # 重复触发关机/错密拍照(30秒冷却挡不住重启间隔)
    logcat -b main,system -T "$(date '+%m-%d %H:%M:%S.000')" -v brief -e 'ShutdownThread|ACTION_SHUTDOWN|showGlobalActions|GlobalActionsDialog|[Pp]ower.?[Mm]enu|long.?press.*[Pp]ower|[Pp]ower key.*long|reportFailedPatternAttempt|reportFailedUnlockAttempt' > "$_sg_fifo" 2>/dev/null &
    _sg_logcat=$!
    ( trap - TERM INT EXIT
      while IFS= read -r _sg_line; do
        case "$_sg_line" in *reportFailed*) unlock_fail_handle ;; *) shutdown_cam_handle ;; esac
      done < "$_sg_fifo"
    ) &
    _sg_reader=$!
    # 轮询守护与 logcat 存活：守护死（哪怕 -9）也回收 logcat，不等 logcat 自己退出
    while kill -0 "$_sg_parent" 2>/dev/null && kill -0 "$_sg_logcat" 2>/dev/null && kill -0 "$_sg_reader" 2>/dev/null; do
      sleep 2
    done
    _sg_cleanup
    kill -0 "$_sg_parent" 2>/dev/null || break
    sleep 5
  done
  trap - TERM INT EXIT
  _sg_cleanup
}
loc_guard_tick() { # 单次守卫(_gl_tick由调用方每5秒递增)：已触发守卫+照片队列补发+低电量
    [ "$(conf_get loc_enabled)" = "1" ] || return 0
    LOC_P=$(awk '{print $3}' "$STATE/loc_armed" 2>/dev/null)
    case "$LOC_P" in loc_|loc[0-9]*_) ;; *) LOC_P="" ;; esac
    if loc_armed; then
      _gl_saw=$(awk '{print $2}' "$STATE/loc_armed" 2>/dev/null)
      if loc_locked; then
        if [ "$_gl_saw" != "1" ]; then
          printf '%s 1 %s\n' "$(awk '{print $1}' "$STATE/loc_armed" 2>/dev/null)" "${LOC_P:-loc_}" > "$STATE/loc_armed"; chmod 600 "$STATE/loc_armed" 2>/dev/null
        fi
        if true; then # 已触发即自动锁通知栏+守网络，正确解锁解除
          cmd statusbar collapse >/dev/null 2>&1
          if [ $((_gl_tick % 6)) -eq 0 ]; then
            [ "$(settings get global airplane_mode_on 2>/dev/null)" = "1" ] && {
              settings put global airplane_mode_on 0 >/dev/null 2>&1
              am broadcast -a android.intent.action.AIRPLANE_MODE --ez state false >/dev/null 2>&1
              loc_ops "定位守卫 已关闭飞行模式"
            }
            [ "$(settings get global wifi_on 2>/dev/null)" = "0" ] && { svc wifi enable >/dev/null 2>&1; loc_ops "定位守卫 已打开 Wi-Fi"; }
            svc data enable >/dev/null 2>&1
          fi
        fi
      elif [ "$_gl_saw" = "1" ]; then
        loc_disarm
      fi
      # 重复发送到点
      if loc_armed && [ -f "$STATE/loc_repeat_next" ]; then
        _gl_next=$(awk '{print $1}' "$STATE/loc_repeat_next" 2>/dev/null)
        _gl_idx=$(awk '{print $2}' "$STATE/loc_repeat_next" 2>/dev/null)
        case "$_gl_next" in ''|*[!0-9]*) _gl_next=0 ;; esac
        case "$_gl_idx" in ''|*[!0-9]*) _gl_idx=0 ;; esac
        if [ "$(date +%s)" -ge "$_gl_next" ] && [ "$_gl_next" -gt 0 ]; then
          if loc_cmd_on loc && loc_opt_on loc_repeat_on 1; then
            loc_resend 重复发送
            loc_repeat_schedule $((_gl_idx+1))
          else
            rm -f "$STATE/loc_repeat_next" 2>/dev/null
          fi
        fi
      fi
    fi
    # 照片队列补发（每 60 秒，有积压才动）
    if [ $((_gl_tick % 12)) -eq 0 ]; then
      _gl_q=0; for _gl_f in "$LOC_QUEUE"/*.jpg; do [ -f "$_gl_f" ] && _gl_q=1; done
      if [ "$_gl_q" = "1" ]; then
        _gl_save_p=$LOC_P; LOC_P=""
        for _gl_p in $(loc_strategies); do LOC_P=$_gl_p
          if [ "$(conf_get loc_on)" != "0" ] && { loc_photo_email_on || [ "$(conf_get loc_photo_dav)" = "1" ]; }; then break; fi
          LOC_P=""
        done
        [ -n "$LOC_P" ] || LOC_P=$(loc_strategies | awk '{print $1}')
        _lh_coord=""; _lh_acc=""; _lh_map=""; _lh_addr=""; _lh_bat=$(loc_battery); _lh_photo=1; loc_build_bodies
        loc_queue_deliver "位置" "$_lh_email"
        LOC_P=$_gl_save_p
      fi
      # 低电量发最后位置（每轮放电只发一次，充电或回升后重置；用第一个开定位指令+低电量的策略）
      _gl_save_p=$LOC_P; LOC_P=""
      for _gl_p in $(loc_strategies); do LOC_P=$_gl_p
        if [ "$(conf_get loc_on)" != "0" ] && loc_cmd_on loc && loc_opt_on loc_lowbat_on 1; then break; fi
        LOC_P=""
      done
      if [ -n "$LOC_P" ]; then
        _gl_pct=$(loc_battery_pct); _gl_thr=$(conf_get loc_lowbat_pct)
        case "$_gl_thr" in ''|*[!0-9]*) _gl_thr=5 ;; esac
        case "$_gl_pct" in ''|*[!0-9]*) ;; *)
          if [ "$_gl_pct" -le "$_gl_thr" ]; then
            if [ ! -f "$STATE/loc_lowbat_sent" ]; then
              : > "$STATE/loc_lowbat_sent"; chmod 600 "$STATE/loc_lowbat_sent" 2>/dev/null
              loc_resend 低电量
            fi
          elif [ "$_gl_pct" -gt $((_gl_thr+5)) ]; then
            rm -f "$STATE/loc_lowbat_sent" 2>/dev/null
          fi ;;
        esac
      fi
      LOC_P=$_gl_save_p
    fi
}
loc_guard_loop() { # <sms主进程pid>
  _gl_tick=0
  while kill -0 "$1" 2>/dev/null; do
    sleep 5; _gl_tick=$((_gl_tick+1)); loc_guard_tick
  done
}

# process_sms_id <id> <webhook_on> <email_on>：成功/跳过才推进基线；发送失败不推进返回 1（下轮重试，满 10 轮跳过防毒丸）
process_sms_id() {
  _ps_id=$1; _ps_webhook=$2; _ps_email=$3
  _ps_try=1
  while true; do
    fetch_sms "$_ps_id"; _ps_rc=$?
    [ "$_ps_rc" -ne 2 ] && break
    if [ "$_ps_try" -ge 3 ]; then
      # 查询失败绝不推进基线（推进=永久漏转发）：保序停本轮，下轮重试同一条；
      # 连续轮数计数，ops 只在第1轮和每30轮记，防日志刷屏
      _qff="$STATE/sms_query_fail"; _qprev=$(cat "$_qff" 2>/dev/null); _qcnt=1
      case "$_qprev" in "$_ps_id":*) _qcnt=$(( ${_qprev#*:} + 1 )) ;; esac
      case "$_qcnt" in ''|*[!0-9]*) _qcnt=1 ;; esac
      printf '%s:%s\n' "$_ps_id" "$_qcnt" > "$_qff"
      echo " $(date '+%F %T') query FAILED id=$_ps_id after 3 tries, baseline NOT advanced round=$_qcnt" >>"$DATA/sms.log"
      if [ "$_qcnt" = "1" ] || [ $((_qcnt % 30)) -eq 0 ]; then
        ops "短信查询失败待重试 id=$_ps_id 第${_qcnt}轮 基线不推进"
      fi
      return 1
    fi
    retry_sleep "$_ps_try"; _ps_try=$((_ps_try+1))
  done
  rm -f "$STATE/sms_query_fail"
  if [ "$_ps_rc" = "1" ]; then write_last "$_ps_id"; return 0; fi
  # 积压时效：超过 24 小时的旧短信不回放（含旧暗号不触发定位），直接推进基线
  # 注意：安卓 mksh 算术是 32 位，毫秒时间戳直接 /1000 会溢出成大正数，
  # 每条新短信都被误判超 24 小时跳过（定位暗号因此永不触发）。先截掉末尾 3 位转秒。
  case "$SMS_DATE" in ''|*[!0-9]*) ;; *)
    _ps_date_s=${SMS_DATE%???}
    case "$_ps_date_s" in ''|*[!0-9]*) _ps_date_s=0 ;; esac
    if [ "$_ps_date_s" -gt 0 ] && [ $(( $(date +%s) - _ps_date_s )) -gt 86400 ]; then
      echo " $(date '+%F %T') stale skipped id=$_ps_id age>24h" >>"$DATA/sms.log"
      ops "短信积压跳过 id=$_ps_id 原因=超过24小时不回放"
      write_last "$_ps_id"; return 0
    fi ;;
  esac
  if loc_match_any "$SMS_ADDR" "$SMS_BODY"; then loc_handle "$_ps_id"; LOC_P=""; return 0; fi # 暗号短信只触发定位，不再普通转发
  # 按策略范围：哪条通道有命中策略才发哪条，都没命中整条跳过
  if [ "$_ps_webhook" = "1" ] && ! chan_scope_any bark "$SMS_ADDR" "$SMS_BODY"; then _ps_webhook=0; fi
  if [ "$_ps_email" = "1" ] && ! chan_scope_any email "$SMS_ADDR" "$SMS_BODY"; then _ps_email=0; fi
  if [ "$_ps_webhook" != "1" ] && [ "$_ps_email" != "1" ]; then
    echo " $(date '+%F %T') scope skipped id=$_ps_id from=$SMS_ADDR" >>"$DATA/sms.log"
    ops "短信转发范围未命中跳过 发件人=$SMS_ADDR"
    write_last "$_ps_id"; return 0
  fi
  _ps_key="sms$_ps_id"
  _ps_wh_done=1; [ "$_ps_webhook" = "1" ] && _ps_wh_done=0; _ps_wh_na=0
  _ps_em_done=1; [ "$_ps_email" = "1" ] && _ps_em_done=0
  _ps_try=1
  while true; do
    # 两通道独立重试：只重试还没成功的那条，已成功的不重发
    if [ "$_ps_wh_done" = "0" ]; then
      send_webhook "$SMS_ADDR" "$SMS_BODY" "$_ps_key"; _ps_rc=$?
      if [ "$_ps_rc" -eq 0 ]; then _ps_wh_done=1
      elif [ "$_ps_rc" -eq 2 ]; then _ps_wh_done=1; _ps_wh_na=1; fi # 未配置:不重试不记失败
    fi
    if [ "$_ps_em_done" = "0" ] && send_email "$SMS_ADDR" "$SMS_BODY" "$_ps_key"; then _ps_em_done=1; fi
    [ "$_ps_wh_done" = "1" ] && [ "$_ps_em_done" = "1" ] && break
    [ "$_ps_try" -ge 3 ] && break
    retry_sleep "$_ps_try"; _ps_try=$((_ps_try+1))
  done
  if [ "$_ps_webhook" = "1" ] && [ "$_ps_wh_na" = "1" ]; then
    ops "短信转发跳过 Bark未配置可用通道 发件人=$SMS_ADDR"
  elif [ "$_ps_webhook" = "1" ]; then
    if [ "$_ps_wh_done" = "1" ]; then
      record_sent_sms "$_ps_id" 1 Bark
      echo " $(date '+%F %T') webhook forwarded id=$_ps_id from=$SMS_ADDR" >>"$DATA/sms.log"
      ops "短信转发成功 通道=$(conf_get type) 发件人=$SMS_ADDR"
    else
      record_sent_sms "$_ps_id" 0 Bark
      echo " $(date '+%F %T') webhook FAILED id=$_ps_id after 3 tries" >>"$DATA/sms.log"
      ops "短信转发失败 通道=$(conf_get type) 发件人=$SMS_ADDR 原因=重试3次仍失败已跳过"
    fi
  fi
  if [ "$_ps_email" = "1" ]; then
    if [ "$_ps_em_done" = "1" ]; then
      record_sent_sms "$_ps_id" 1 邮箱
      echo " $(date '+%F %T') email forwarded id=$_ps_id from=$SMS_ADDR" >>"$DATA/sms.log"
      echo "$(date '+%F %T') 成功 $SMS_ADDR" > "$STATE/email_last.txt"
      ops "邮件转发成功 发件人=$SMS_ADDR"
    else
      record_sent_sms "$_ps_id" 0 邮箱
      echo " $(date '+%F %T') email FAILED id=$_ps_id after 3 tries" >>"$DATA/sms.log"
      echo "$(date '+%F %T') 失败 $SMS_ADDR" > "$STATE/email_last.txt"
      ops "邮件转发失败 发件人=$SMS_ADDR 原因=重试3次仍失败已跳过"
    fi
  fi
  if { [ "$_ps_webhook" != "1" ] || [ "$_ps_wh_done" = "1" ]; } \
     && { [ "$_ps_email" != "1" ] || [ "$_ps_em_done" = "1" ]; }; then
    echo "$(date '+%F %T') 成功 $SMS_ADDR" > "$STATE/sms_last.txt"
  else
    echo "$(date '+%F %T') 失败 $SMS_ADDR" > "$STATE/sms_last.txt"
  fi
  if { [ "$_ps_webhook" = "1" ] && [ "$_ps_wh_done" = "1" ] && [ "$_ps_wh_na" != "1" ]; } \
     || { [ "$_ps_email" = "1" ] && [ "$_ps_em_done" = "1" ]; }; then mark_sent_sms "$_ps_id"; fi
  if { [ "$_ps_webhook" != "1" ] || [ "$_ps_wh_done" = "1" ]; } \
     && { [ "$_ps_email" != "1" ] || [ "$_ps_em_done" = "1" ]; }; then
    # 先推进基线再清标记：中途被杀不重跑重发（孤儿标记 done_gc 清）
    write_last "$_ps_id"
    rm -f "$STATE/sms_send_fail"
    done_clear "$_ps_key"
    return 0
  fi
  # 发送失败不推进基线：保留 done 标记下轮只重试失败通道；同一 id 连续失败满 10 轮才跳过
  _sff="$STATE/sms_send_fail"; _prev=$(cat "$_sff" 2>/dev/null); _cnt=1
  case "$_prev" in "$_ps_id":*) _cnt=$(( ${_prev#*:} + 1 )) ;; esac
  case "$_cnt" in ''|*[!0-9]*) _cnt=1 ;; esac
  if [ "$_cnt" -ge 10 ]; then
    ops "短信转发跳过 id=$_ps_id 原因=连续10轮发送失败"
    write_last "$_ps_id"
    rm -f "$_sff"; done_clear "$_ps_key"
    return 0
  fi
  printf '%s:%s\n' "$_ps_id" "$_cnt" > "$_sff"
  ops "短信转发待重试 id=$_ps_id 第${_cnt}轮失败 基线不推进"
  return 1
}
if [ "$1" = "loc-test" ] || [ "$1" = "loc-test-run" ]; then loc_test "$2"; exit $?; fi
if [ "$1" = "loc-test-start" ]; then loc_test_start "$2"; exit $?; fi
if [ "$1" = "loc-test-status" ]; then cat "$STATE/loc_test_prog.txt" 2>/dev/null; exit 0; fi
if [ "$1" = "loc-test-cancel" ]; then loc_test_cancel; exit $?; fi
# 本地测试 source 时只加载函数，不进主循环
sms_init() { # 配置缺失补默认+短信基线(守护与独立运行共用)
  [ -f "$CONF" ] || printf 'enabled=0\ntype=wecom\nurl=\nemail_enabled=0\nsmtp_host=\nsmtp_port=465\nsmtp_user=\nsmtp_pass=\nimap_enabled=0\nimap_host=\nimap_port=993\nimap_user=\nimap_pass=\nimap_days=0\n' > "$CONF"
  chmod 600 "$CONF" 2>/dev/null
  [ -f "$LAST" ] && return 0
  # 基线初始化查询失败绝不写 0（写 0 会把历史短信当新短信回放/误触发暗号）：
  # 重试 3 次仍失败保持未初始化，sms_tick 每轮再试，成功才写基线
  _init_try=1
  while [ $_init_try -le 3 ]; do
    if _init_last=$(latest_id); then
      case "$_init_last" in ''|*[!0-9]*) ;; *) write_last "$_init_last"; return 0 ;; esac
    fi
    [ $_init_try -lt 3 ] && sleep 2
    _init_try=$((_init_try+1))
  done
  echo " $(date '+%F %T') sms baseline init query FAILED, keep uninitialized" >>"$DATA/sms.log"
  return 1
}
sms_tick() { # 单次短信检查(守护每5秒调,loopn由调用方递增);处理逻辑与原主循环一致
  [ $((loopn % 720)) -eq 0 ] && { trim_log "$DATA/sms.log"; trim_log "$DATA/mail.log"; trim_log "$DATA/forward.log"; done_gc; }
  webhook_on=0
  if [ "$(conf_get enabled)" = "1" ] || chan_any bark; then webhook_on=1; fi
  email_on=0
  if email_channel_on; then email_on=1; fi
  [ "$webhook_on" = "1" ] || [ "$email_on" = "1" ] || [ "$(conf_get loc_enabled)" = "1" ] || return 0
  if [ ! -f "$LAST" ]; then
    # 基线未初始化（初始化查询曾失败）：本轮重试初始化，成功后基线=当前最新，
    # 下轮起只处理新短信；绝不按 last=0 回放历史
    sms_init
    return 0
  fi
  cur=$(latest_id)
  [ -n "$cur" ] || return 0
  last=$(cat "$LAST" 2>/dev/null)
  case "$last" in
    ''|*[!0-9]*)
      # 基线文件损坏（空/非数字）：绝不按 0 回放最近20条（旧暗号会误触发）；
      # 损坏文件改名保留待人工核对，基线推进到当前最新只处理新短信，ops 告警
      cp "$LAST" "$LAST.corrupt.$(date +%Y%m%d-%H%M%S)" 2>/dev/null
      ops "短信基线损坏已重置 cur=$cur 损坏文件已保留待人工核对 不回放历史"
      echo " $(date '+%F %T') sms baseline CORRUPT, reset to cur=$cur, no replay" >>"$DATA/sms.log"
      write_last "$cur"; return 0 ;;
  esac
  if [ "$cur" -lt "$last" ]; then
    ops "短信基线重置 id回退 cur=$cur last=$last"
    write_last "$cur"; return 0
  fi
  [ "$cur" -gt "$last" ] || return 0
  if [ $((cur - last)) -gt 20 ]; then
    ops "短信积压跳过 $((cur - last - 20)) 条 原因=一次最多回放最近20条"
    last=$((cur - 20)); write_last "$last"
  fi
  id=$((last + 1))
  while [ "$id" -le "$cur" ]; do
    # 发送失败保序停本轮：基线未推进，下轮从这条重试，后续不先发不重复
    process_sms_id "$id" "$webhook_on" "$email_on" || break
    id=$((id+1))
  done
}
if [ -n "$UNIVERSAL_FORWARD_LIB" ]; then return 0 2>/dev/null || exit 0; fi
# 单实例守卫(合并守护在跑时也不重复拉起)
if [ -f "$DATA/sms.pid" ]; then
  old=$(cat "$DATA/sms.pid" 2>/dev/null)
  if [ -n "$old" ] && [ "$old" != "$$" ] && timeout 1 grep -qaE '(universal_forward|surge_forward)/(sms|service)' "/proc/$old/cmdline" 2>/dev/null; then exit 0; fi # surge_forward 为改名前旧路径，仅身份兼容
fi
# mkdir 单实例锁（pid 检查与写 pid 之间有竞态）
SLOCK2="$STATE/.sms.lock"
if ! mkdir "$SLOCK2" 2>/dev/null; then
  _sp2=$(cat "$SLOCK2/pid" 2>/dev/null); case "$_sp2" in ''|*[!0-9]*) _sp2="" ;; esac
  if [ -n "$_sp2" ] && timeout 1 grep -qaE 'universal_forward/(sms|service)' "/proc/$_sp2/cmdline" 2>/dev/null; then exit 0; fi
  _smt2=$(stat -c %Y "$SLOCK2" 2>/dev/null || echo 0)
  if [ -z "$_sp2" ] && [ "$_smt2" -gt 0 ] && [ $(( $(date +%s) - _smt2 )) -le 10 ]; then exit 0; fi
  if mv "$SLOCK2" "$SLOCK2.stale.$$" 2>/dev/null; then rm -rf "$SLOCK2.stale.$$" 2>/dev/null; fi
  mkdir "$SLOCK2" 2>/dev/null || exit 0
fi
echo $$ > "$SLOCK2/pid" 2>/dev/null
SLOCK2_INO=$(stat -c %i "$SLOCK2" 2>/dev/null)
echo $$ > "$DATA/sms.pid"
_sms_cleanup() {
  # 杀本进程拉起的 guard 子壳（shutdown_guard 的 trap 会连带杀其 logcat）
  for _sc_p in "$SMS_SHUT_GUARD" "$SMS_UNLOCK_GUARD" "$SMS_LOC_GUARD"; do
    case "$_sc_p" in ''|*[!0-9]*) continue;; esac
    kill "$_sc_p" 2>/dev/null
  done
  _sc_n=0
  while [ $_sc_n -lt 20 ]; do
    _sc_alive=0
    for _sc_p in "$SMS_SHUT_GUARD" "$SMS_UNLOCK_GUARD" "$SMS_LOC_GUARD"; do
      case "$_sc_p" in ''|*[!0-9]*) continue;; esac
      kill -0 "$_sc_p" 2>/dev/null && _sc_alive=1
    done
    [ "$_sc_alive" = "0" ] && break
    sleep 0.1 2>/dev/null || sleep 1; _sc_n=$((_sc_n+1))
  done
  for _sc_p in "$SMS_SHUT_GUARD" "$SMS_UNLOCK_GUARD" "$SMS_LOC_GUARD"; do
    case "$_sc_p" in ''|*[!0-9]*) continue;; esac
    kill -9 "$_sc_p" 2>/dev/null
  done
  [ "$(cat "$DATA/sms.pid" 2>/dev/null)" = "$$" ] && rm -f "$DATA/sms.pid"
  [ "$(stat -c %i "$SLOCK2" 2>/dev/null)" = "$SLOCK2_INO" ] && rm -rf "$SLOCK2"
}
trap '_sms_cleanup' EXIT; trap '_sms_cleanup; exit 0' INT TERM
sms_init
shutdown_guard $$ >>"$DATA/sms.log" 2>&1 &
SMS_SHUT_GUARD=$!
echo "$SMS_SHUT_GUARD" > "$STATE/locguard.pid"
( unlock_fail_guard $$ >>"$DATA/sms.log" 2>&1 & )
SMS_UNLOCK_GUARD=$!
( loc_guard_loop $$ >>"$DATA/sms.log" 2>&1 & )
SMS_LOC_GUARD=$!
loopn=0
while true; do
  sleep 5
  loopn=$((loopn+1)); sms_tick
done

# common.sh: sms.sh 与 mail.sh 共用（配置读取/操作日志/webhook 推送），只写一套。
# UNIVERSAL_FORWARD_DATA/MOD 仅供本地测试覆盖路径，真机 service 不设置，走默认目录。
# SURGE_FORWARD_* 为改名前旧名，仅兜底读取兼容旧测试环境。
DATA=${UNIVERSAL_FORWARD_DATA:-${SURGE_FORWARD_DATA:-/data/adb/universal_forward}}
MOD=${UNIVERSAL_FORWARD_MOD:-${SURGE_FORWARD_MOD:-/data/adb/modules/universal_forward}}
CONF=$DATA/sms.conf
STATE=$DATA/state
OPS=$DATA/ops.log
MAILLOG=$DATA/mail.log
LOCLOG=$DATA/loc.log
mkdir -p "$DATA" "$STATE"
# 共享记录文件锁：sent_records/route-memory/ops 等多任务并发读改写串行化。
# mkdir 原子抢占+pid 存活/锁龄回收；释放只删自己那把（inode 比对，防误删接替者的锁）。
# 同进程可重入（mail_ops 调 ops）；等锁超 10 秒放弃加锁直接写，宁可偶发竞态不丢记录。
UF_REC_LOCK="$STATE/.records.lock"; UF_REC_DEPTH=0; UF_REC_INO=""
uf_rec_lock() {
  if [ "${UF_REC_DEPTH:-0}" -gt 0 ]; then UF_REC_DEPTH=$((UF_REC_DEPTH+1)); return 0; fi
  _url_n=0
  while ! mkdir "$UF_REC_LOCK" 2>/dev/null; do
    _url_p=$(cat "$UF_REC_LOCK/pid" 2>/dev/null)
    case "$_url_p" in ''|*[!0-9]*) _url_p="" ;; esac
    _url_mt=$(stat -c %Y "$UF_REC_LOCK" 2>/dev/null || echo 0); _url_now=$(date +%s)
    _url_dead=0
    if [ -n "$_url_p" ]; then
      # 只认存活不认 cmdline：相对路径启动时 cmdline 无模块路径，认身份会误抢活锁；pid 复用靠下面锁龄>30秒回收
      kill -0 "$_url_p" 2>/dev/null || _url_dead=1
    elif [ "$_url_mt" -gt 0 ] && [ $((_url_now - _url_mt)) -gt 10 ]; then _url_dead=1; fi
    # 记录操作都是毫秒级：锁龄>30秒必是残留（持锁子壳被杀但父守护 pid 还活着时靠这条回收）
    if [ "$_url_mt" -gt 0 ] && [ $((_url_now - _url_mt)) -gt 30 ]; then _url_dead=1; fi
    if [ "$_url_dead" = "1" ]; then
      # mv 原子摘走 stale 锁：多个回收者只有一个成功，防 rm 掉别人刚建的新锁
      if mv "$UF_REC_LOCK" "$UF_REC_LOCK.stale.$$" 2>/dev/null; then rm -rf "$UF_REC_LOCK.stale.$$" 2>/dev/null; fi
      continue
    fi
    _url_n=$((_url_n+1)); [ "$_url_n" -gt 100 ] && { UF_REC_DEPTH=1; UF_REC_INO=""; return 0; }
    sleep 0.1 2>/dev/null || sleep 1
  done
  echo $$ > "$UF_REC_LOCK/pid" 2>/dev/null
  UF_REC_INO=$(stat -c %i "$UF_REC_LOCK" 2>/dev/null); UF_REC_DEPTH=1
}
uf_rec_unlock() {
  [ "${UF_REC_DEPTH:-0}" -gt 0 ] || return 0
  UF_REC_DEPTH=$((UF_REC_DEPTH-1)); [ "$UF_REC_DEPTH" -gt 0 ] && return 0
  if [ -n "$UF_REC_INO" ] && [ "$(stat -c %i "$UF_REC_LOCK" 2>/dev/null)" = "$UF_REC_INO" ]; then
    rm -rf "$UF_REC_LOCK" 2>/dev/null
  fi
  UF_REC_INO=""
}
conf_get() { # LOC_P=loc2_ 等定位策略前缀时，loc_* 键自动改读该策略（loc_enabled 总闸除外）
  _cg_k=$1
  case "$_cg_k" in loc_enabled) ;; loc_*) [ -n "$LOC_P" ] && _cg_k="${LOC_P}${_cg_k#loc_}" ;; esac
  sed -n "s/^$_cg_k=//p" "$CONF" 2>/dev/null | tail -n 1 | tr -d '\r'; }
# 路线记忆：按域名记住上次成功走直连还是本地代理，下次直接走成功路线；
# 首次/失败短超时快速切换。mail-tool 共用同一文件。
ROUTE_FILE=$STATE/route-memory.conf
route_get() { sed -n "s/^$1=//p" "$ROUTE_FILE" 2>/dev/null | head -n 1; }
route_set() {
  uf_rec_lock
  _rs_tmp="$ROUTE_FILE.tmp.${TASK_ID:-$$}"
  grep -v "^$1=" "$ROUTE_FILE" 2>/dev/null > "$_rs_tmp"
  echo "$1=$2" >> "$_rs_tmp"
  chmod 600 "$_rs_tmp" 2>/dev/null
  mv "$_rs_tmp" "$ROUTE_FILE" 2>/dev/null
  uf_rec_unlock
}
url_host() { printf '%s' "$1" | sed 's|^[A-Za-z][A-Za-z0-9+.-]*://||; s|/.*||; s|:.*||; s|.*@||'; }
# route_first <host>：有记忆走记忆；无记忆按已知域名预判（国外代理优先、其余直连优先）
route_first() {
  _rf=$(route_get "$1")
  case "$_rf" in direct|proxy) echo "$_rf"; return ;; esac
  case "$1" in
    *gmail.*|*google.*|*outlook.*|*hotmail.*|*live.*|*yahoo.*|*icloud.*|*proton.*|*protonmail.*|*aol.*|*zoho.*|*gmx.*|*yandex.*|*fastmail.*|*api.day.app*|*telegram.*) echo proxy ;;
    *) echo direct ;;
  esac
}
stat_inc() { sh "$MOD/stats.sh" "$1" "$2" "$3" >/dev/null 2>&1; }
ops() { # ops <text>  不记录正文/url/授权码；剥离 CR/LF 防日志伪造
  uf_rec_lock
  _ops_text=$(printf '%s' "$1" | tr '\r\n' '  ')
  echo "$(date '+%F %T') $_ops_text" >> "$OPS"
  if [ "$(stat -c %s "$OPS" 2>/dev/null || echo 0)" -gt 204800 ]; then
    tail -n 300 "$OPS" > "$OPS.tmp.${TASK_ID:-$$}" && mv "$OPS.tmp.${TASK_ID:-$$}" "$OPS"
  fi
  uf_rec_unlock
}
mail_ops() { # 邮件事件：操作日志与邮件日志各记一份，邮件标签可单独看/单独清空
  uf_rec_lock
  ops "$1"
  _mail_text=$(printf '%s' "$1" | tr '\r\n' '  ')
  echo "$(date '+%F %T') $_mail_text" >> "$MAILLOG"
  if [ "$(stat -c %s "$MAILLOG" 2>/dev/null || echo 0)" -gt 204800 ]; then
    tail -n 300 "$MAILLOG" > "$MAILLOG.tmp.${TASK_ID:-$$}" && mv "$MAILLOG.tmp.${TASK_ID:-$$}" "$MAILLOG"
  fi
  uf_rec_unlock
}
loc_ops() { # 定位事件：操作日志与定位日志各记一份，定位标签可单独看/单独清空
  uf_rec_lock
  ops "$1"
  _loc_text=$(printf '%s' "$1" | tr '\r\n' '  ')
  echo "$(date '+%F %T') $_loc_text" >> "$LOCLOG"
  if [ "$(stat -c %s "$LOCLOG" 2>/dev/null || echo 0)" -gt 204800 ]; then
    tail -n 300 "$LOCLOG" > "$LOCLOG.tmp.${TASK_ID:-$$}" && mv "$LOCLOG.tmp.${TASK_ID:-$$}" "$LOCLOG"
  fi
  uf_rec_unlock
}
# json_escape：\ " 与 \r \n \t 按 JSON 转义，其余控制字符（含 DEL）换空格。
# 控制字符在 awk 里换，不用 tr：安卓 toybox tr 的八进制范围会把连字符 '-' 也转成空格，
# 曾把 Bark 图片链接 xiaomi-2512…/test-…jpg 变成带空格的死链接，照片一直显示不出来。
json_escape() {
  printf '%s' "$1" | \
  awk -v cr="$(printf '\r')" -v tab="$(printf '\t')" '
    BEGIN { ORS = "" }
    {
      gsub(/[\001-\010\013\014\016-\037\177]/, " ")
      gsub(/\\/, "\\\\"); gsub(/"/, "\\\"")
      gsub(cr, "\\r"); gsub(tab, "\\t")
      if (NR > 1) printf "\\n"
      printf "%s", $0
    }'
}

# scope_match_val <scope> <指定列表> <发件人> <正文>；scope 可多选逗号分隔 sender,code,link，命中任一即转发(OR)
# all 与其它互斥；三项全选等同 all；scope_match <sms|mail> 用全局默认
# 按策略：短信 chan_scope/chanN_scope，邮箱 acct_scope/acctN_acct_scope，缺失回退全局 sms_scope/mail_scope
_scope_one() { # <sender|code|link> <指定列表> <发件人> <正文>
  case "$1" in
    code) printf '%s' "$4" | grep -qiE '验证码|校验码|动态码|verification|one-time|otp' ;;
    link) printf '%s' "$4" | grep -qiE 'https?://|www\.[^[:space:]]+\.' ;;
    sender)
      [ -n "$2" ] || return 1
      _so_from=$(printf '%s' "$3" | tr 'A-Z' 'a-z')
      _so_digits=$(printf '%s' "$3" | tr -cd '0-9')
      _so_oldifs=$IFS; IFS=',;，；'
      set -- $2
      IFS=$_so_oldifs
      for _so_tok in "$@"; do
        _so_tok=$(printf '%s' "$_so_tok" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | tr 'A-Z' 'a-z')
        [ -n "$_so_tok" ] || continue
        case "$_so_from" in *"$_so_tok"*) return 0 ;; esac
        _so_td=$(printf '%s' "$_so_tok" | tr -cd '0-9')
        if [ "${#_so_td}" -ge 5 ]; then
          case "$_so_digits" in *"$_so_td"*) return 0 ;; esac
        fi
      done
      return 1 ;;
    *) return 1 ;;
  esac
}
scope_match_val() {
  _sm_scope=$(printf '%s' "$1" | tr -d ' ')
  # fail-closed：空/无效 scope 不全发（缺失配置由调用方默认 all，见 scope_match/chan_scope_val）
  case ",$_sm_scope," in *',all,'*) return 0 ;; esac
  case ",$_sm_scope," in *',sender,'*) case ",$_sm_scope," in *',code,'*) case ",$_sm_scope," in *',link,'*) return 0 ;; esac ;; esac ;; esac
  _sm_list_cfg=$2; _sm_from_raw=$3; _sm_body=$4
  _sm_valid=0
  _sm_oldifs=$IFS; IFS=','
  set -- $_sm_scope
  IFS=$_sm_oldifs
  for _sm_tok in "$@"; do
    case "$_sm_tok" in sender|code|link) _sm_valid=1
      _scope_one "$_sm_tok" "$_sm_list_cfg" "$_sm_from_raw" "$_sm_body" && return 0 ;; esac
  done
  [ "$_sm_valid" = "1" ] || return 1 # 无效 scope 不全发
  return 1
}
scope_match() { _smv=$(conf_get "$1_scope"); scope_match_val "${_smv:-all}" "$(conf_get "$1_scope_senders")" "$2" "$3"; }
chan_scope_val() { if [ "$1" = "1" ]; then _csv=$(conf_get chan_scope); else _csv=$(conf_get "chan$1_scope"); fi
  [ -n "$_csv" ] || _csv=$(conf_get sms_scope); printf '%s' "${_csv:-all}"; }
chan_scope_match() { # <chan idx> <发件人> <正文>
  if [ "$1" = "1" ]; then _csm_list=$(conf_get chan_scope_senders); else _csm_list=$(conf_get "chan$1_scope_senders"); fi
  # 指定列表缺失才回退全局；显式空列表不回退（conf_get 无法区分，空即回退，与面板迁移一致）
  [ -n "$_csm_list" ] || _csm_list=$(conf_get sms_scope_senders)
  scope_match_val "$(chan_scope_val "$1")" "$_csm_list" "$2" "$3"; }
acct_scope_val() { if [ "$1" = "1" ]; then _asv=$(conf_get acct_scope); else _asv=$(conf_get "acct$1_acct_scope"); fi
  [ -n "$_asv" ] || _asv=$(conf_get mail_scope); printf '%s' "${_asv:-all}"; }
acct_scope_match() { # <acct idx> <发件人> <主题+摘要>
  if [ "$1" = "1" ]; then _asm_list=$(conf_get acct_scope_senders); else _asm_list=$(conf_get "acct$1_acct_scope_senders"); fi
  [ -n "$_asm_list" ] || _asm_list=$(conf_get mail_scope_senders)
  scope_match_val "$(acct_scope_val "$1")" "$_asm_list" "$2" "$3"; }

# split_recipients <list>：逗号/分号/全角/空白分隔，逐行输出；去空格、按小写去重（保留首次写法）
split_recipients() {
  printf '%s' "$1" | sed 's/[,;]/ /g; s/，/ /g; s/；/ /g' | \
  awk '{ for (i = 1; i <= NF; i++) { k = tolower($i); if (!(k in seen)) { seen[k] = 1; print $i } } }'
}
# retry_sleep <attempt>：通道有限重试的递增间隔（第 1 次失败后 5 秒，第 2 次后 10 秒）
retry_sleep() { sleep $(($1 * 5)); }
# done 标记：重试时跳过已成功的单个地址/收件人，避免重复推送；key 只许字母数字_-
done_mark() {
  case "$1" in ''|*[!A-Za-z0-9_-]*) return 0 ;; esac
  : > "$STATE/.done_$1" 2>/dev/null
}
done_check() {
  case "$1" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac
  [ -f "$STATE/.done_$1" ]
}
done_clear() { # done_clear <prefix>：清掉某条消息的全部 done 标记
  case "$1" in ''|*[!A-Za-z0-9_-]*) return 0 ;; esac
  rm -f "$STATE/.done_$1"_* 2>/dev/null
}
# trim_log <file>：超 200KB 保留最近 300 行（原地截断，不换 inode）
trim_log() {
  [ -f "$1" ] || return 0
  uf_rec_lock
  if [ "$(stat -c %s "$1" 2>/dev/null || echo 0)" -gt 204800 ]; then
    tail -n 300 "$1" > "$1.tmp.${TASK_ID:-$$}" && cat "$1.tmp.${TASK_ID:-$$}" > "$1"; rm -f "$1.tmp.${TASK_ID:-$$}"
  fi
  uf_rec_unlock
}
# webhook_resp_ok <type> <body>：业务错误码判失败；无对应字段按 HTTP 成功处理（调用方已查 HTTP 状态）
webhook_resp_ok() {
  _wr_body=$(printf '%s' "$2" | tr -d ' \t\r\n')
  case "$1" in
    wecom)
      _wr_code=$(printf '%s' "$_wr_body" | sed -n 's/.*"errcode":\(-*[0-9][0-9]*\).*/\1/p')
      [ -z "$_wr_code" ] || [ "$_wr_code" = "0" ] ;;
    feishu)
      _wr_code=$(printf '%s' "$_wr_body" | sed -n 's/.*"code":\(-*[0-9][0-9]*\).*/\1/p')
      [ -z "$_wr_code" ] || [ "$_wr_code" = "0" ] ;;
    bark)
      _wr_code=$(printf '%s' "$_wr_body" | sed -n 's/.*"code":\(-*[0-9][0-9]*\).*/\1/p')
      [ -z "$_wr_code" ] || [ "$_wr_code" = "200" ] ;;
    telegram)
      case "$_wr_body" in *'"ok":false'*) return 1 ;; *) return 0 ;; esac ;;
    *) return 0 ;;
  esac
}
# send_push <title> <body> <group> [sms|mail|loc] [perchan] [statekey]：走短信页配置的 webhook/Bark 通道
# （不限个数，逐个发，任一成功算成功；按地址计成功/失败）
# perchan=短信全局 Bark 没开时，只发各策略组自己 Bark 开关开着的地址（chan_bark/chanN_bark）
# statekey 给定时，单个地址成功即打标记，重试跳过已成功地址（只重试失败的）
send_push() {
  _sp_stat=${4:-sms}; case "$_sp_stat" in sms|mail|loc) ;; *) _sp_stat=sms;; esac
  if [ "$_sp_stat" = "mail" ]; then _sp_log=$MAILLOG; elif [ "$_sp_stat" = "loc" ]; then _sp_log=$LOCLOG; else _sp_log=$DATA/sms.log; fi
  _sp_ok=0; _sp_total=0; _sp_skipped=0
  # 图片链接去全部空白（空格会让 Bark 拉不到图）；不带 url 跳转参数、正文不带照片链接，只靠 icon+image 显示
  if [ -n "${PUSH_ICON:-}" ]; then PUSH_ICON=$(printf '%s' "$PUSH_ICON" | tr -d ' \t\r\n'); export PUSH_ICON; fi
  _sp_ids=""
  grep -q '^url=' "$CONF" 2>/dev/null && _sp_ids="1"
  for _sp_n in $(sed -n 's/^url\([0-9][0-9]*\)=.*/\1/p' "$CONF" 2>/dev/null | sort -n -u); do
    [ "$_sp_n" = "1" ] && continue
    _sp_ids="$_sp_ids $_sp_n"
  done
  for _sp_i in $_sp_ids; do
    if [ "$_sp_i" = "1" ]; then _sp_type=$(conf_get type); _sp_url=$(conf_get url); _sp_en=$(conf_get chan_enabled); _sp_bark=$(conf_get chan_bark); _sp_enc=$(conf_get chan_enc); _sp_enc_key=$(conf_get chan_enc_key); _sp_enc_mode=$(conf_get chan_enc_mode);
    else _sp_type=$(conf_get "type$_sp_i"); _sp_url=$(conf_get "url$_sp_i"); _sp_en=$(conf_get "chan${_sp_i}_enabled"); _sp_bark=$(conf_get "chan${_sp_i}_bark"); _sp_enc=$(conf_get "chan${_sp_i}_enc"); _sp_enc_key=$(conf_get "chan${_sp_i}_enc_key"); _sp_enc_mode=$(conf_get "chan${_sp_i}_enc_mode"); fi
    [ "$_sp_en" = "0" ] && continue
    if [ -n "${PUSH_ONLY_CHAN:-}" ] && [ "$PUSH_ONLY_CHAN" != "$_sp_i" ]; then continue; fi # 定位回传选的 Bark 策略组
    if [ "$5" = "perchan" ] && [ "$_sp_bark" != "1" ]; then continue; fi
    [ -n "$_sp_url" ] || continue
    if [ "$_sp_stat" = "sms" ]; then
      _sp_from=${1#【短信】}
      if ! chan_scope_match "$_sp_i" "$_sp_from" "$2"; then _sp_skipped=$((_sp_skipped+1)); continue; fi
    fi
    _sp_ui=0
    for _sp_url in $(printf '%s' "$_sp_url" | tr ',;' '  '); do
      _sp_ui=$((_sp_ui+1))
      _sp_total=$((_sp_total+1))
      if [ -n "$6" ] && done_check "$6_push${_sp_i}_$_sp_ui"; then
        _sp_ok=$((_sp_ok+1)); continue
      fi
      _sp_text="$1
  $2"
      _sp_esc=$(json_escape "$_sp_text")
      case "$_sp_type" in
        wecom)    _sp_payload="{\"msgtype\":\"text\",\"text\":{\"content\":\"$_sp_esc\"}}" ;;
        feishu)   _sp_payload="{\"msg_type\":\"text\",\"content\":{\"text\":\"$_sp_esc\"}}" ;;
        bark)     _sp_payload="{\"title\":\"$(json_escape "$1")\",\"body\":\"$(json_escape "$2")\",\"group\":\"$(json_escape "$3")\"${PUSH_ICON:+,\"icon\":\"$(json_escape "$PUSH_ICON")\",\"image\":\"$(json_escape "$PUSH_ICON")\"}}" ;;
        telegram) _sp_payload="{\"text\":\"$_sp_esc\"}" ;;
        *)        _sp_payload="{\"address\":\"$(json_escape "$1")\",\"body\":\"$(json_escape "$2")\"}" ;;
      esac
      # Bark 推送加密（本组开关开时）：整包 JSON 经 mail-tool AES-GCM 加密，只发 ciphertext+iv；
      # 加密失败 fail-closed 绝不回退明文（密钥走环境变量不进 argv）
      if [ "$_sp_type" = "bark" ] && [ "$_sp_enc" = "1" ]; then
        _sp_enc_out=$(printf '%s' "$_sp_payload" | BARK_ENC_KEY="$_sp_enc_key" BARK_ENC_MODE="${_sp_enc_mode:-gcm}" timeout 10 "$MOD/bin/mail-tool" bark-enc 2>/dev/null)
        _sp_iv=$(printf '%s' "$_sp_enc_out" | cut -f1)
        _sp_ct=$(printf '%s' "$_sp_enc_out" | cut -f2)
        if [ -z "$_sp_iv" ] || [ -z "$_sp_ct" ] || [ "$_sp_iv" = "$_sp_ct" ]; then
          stat_inc "$_sp_stat" 0 1
          echo " $(date '+%F %T') push FAILED ch=$_sp_i type=bark enc=1 reason=encrypt" >>"$_sp_log"
          continue
        fi
        if [ "$_sp_iv" = "-" ]; then _sp_payload="{\"ciphertext\":\"$_sp_ct\"}"; else _sp_payload="{\"ciphertext\":\"$_sp_ct\",\"iv\":\"$_sp_iv\"}"; fi
      fi
      # 智能路线：按域名记住上次成功路线直接走；连接失败短超时切换另一条。
      # 只在未送达时重试（解析/连接失败），避免重复推送。
      _sp_host=$(url_host "$_sp_url")
      _sp_first=$(route_first "$_sp_host")
      _sp_try=0
      while [ "$_sp_try" -lt 2 ]; do
        if [ "$_sp_try" = "0" ]; then _sp_route=$_sp_first;
        elif [ "$_sp_first" = "direct" ]; then _sp_route=proxy; else _sp_route=direct; fi
        if [ "$_sp_route" = "proxy" ]; then _sp_px='proxy = "http://127.0.0.1:7890"'; else _sp_px=""; fi
        # url 经 stdin 配置、正文经 600 临时文件传 curl，凭据/正文不进进程 argv
        _sp_pf="$STATE/.push_payload.${TASK_ID:-$$}"; ( umask 077; printf '%s' "$_sp_payload" > "$_sp_pf" )
        case "$_sp_url" in *'"'*|*'\'*) _sp_resp=""; _sp_rc=3 ;;
        *) _sp_resp=$(printf 'url = "%s"
%s
' "$_sp_url" "$_sp_px" | curl -sS -K - --connect-timeout 3 -m 15 -X POST -H 'Content-Type: application/json' --data-binary "@$_sp_pf" -w '
  %{http_code}' 2>>"$_sp_log"); _sp_rc=$? ;;
        esac
        rm -f "$_sp_pf"
        case "$_sp_rc" in
          0) break ;;
          6|7) _sp_try=$((_sp_try+1)) ;;
          28) case "$_sp_resp" in *000) _sp_try=$((_sp_try+1)) ;; *) break ;; esac ;;
          *) break ;;
        esac
      done
      _sp_http=${_sp_resp##*
  }
      _sp_body=${_sp_resp%
  *}
      [ "$_sp_body" = "$_sp_resp" ] && _sp_body=""
      case "$_sp_http" in ''|*[!0-9]*) _sp_http=0 ;; esac
      if [ "$_sp_rc" -eq 0 ] && [ "$_sp_http" -ge 200 ] && [ "$_sp_http" -lt 300 ] \
         && webhook_resp_ok "$_sp_type" "$_sp_body"; then
        route_set "$_sp_host" "$_sp_route"  # 只有 HTTP 2xx 且业务成功才记路线，HTTP 错误不记成功
        [ -n "${PUSH_ICON:-}" ] && echo " $(date '+%F %T') push OK ch=$_sp_i type=$_sp_type icon=1 image=1 file=${PUSH_ICON##*/}" >>"$_sp_log"
        _sp_ok=$((_sp_ok+1)); stat_inc "$_sp_stat" 1 0
        [ -n "$6" ] && done_mark "$6_push${_sp_i}_$_sp_ui"
      else
        stat_inc "$_sp_stat" 0 1
        echo " $(date '+%F %T') push FAILED ch=$_sp_i type=$_sp_type http=$_sp_http rc=$_sp_rc" >>"$_sp_log"
      fi
    done
  done
  if [ "$_sp_total" -eq 0 ] && [ "$_sp_skipped" -gt 0 ]; then return 0; fi
  # 无可用通道=未配置(返回2):不计失败,调用方不重试
  if [ "$_sp_total" -eq 0 ]; then
    echo " $(date '+%F %T') push SKIPPED reason=no-channel-configured" >>"$_sp_log"
    return 2
  fi
  [ "$_sp_ok" -gt 0 ]
}
# gw_local_dir：本地备份目录（面板可改，存 webdav.conf local_dir；非法回默认）
gw_local_dir() {
  d=$(sed -n 's/^local_dir=//p' "$DATA/webdav.conf" 2>/dev/null | head -n 1 | tr -d '\r')
  case "$d" in /sdcard|/sdcard/*) ;; /storage/emulated/0) d=/sdcard;; /storage/emulated/0/*) d=/sdcard${d#/storage/emulated/0};; *) d=/sdcard/Download/llo-gateway-backups;; esac
  case "$d" in *..*) d=/sdcard/Download/llo-gateway-backups;; esac
  # 目录本身或任一已存在层级是符号链接指向 /sdcard 外时回默认，防备份写到别处
  if [ -e "$d" ] && command -v readlink >/dev/null 2>&1; then
    _gld_real=$(readlink -f "$d" 2>/dev/null)
    case "$_gld_real" in /sdcard|/sdcard/*|/storage/emulated/0|/storage/emulated/0/*) ;; *) d=/sdcard/Download/llo-gateway-backups ;; esac
  fi
  printf '%s' "$d"
}

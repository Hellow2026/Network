#!/system/bin/sh
# gwcloud.sh: WebDAV 备份上传/恢复；是否加密由面板加密选项决定（.enc=AES-256-GCM）
# 配置 $DATA/webdav.conf (600): dav_url dav_user dav_pass enc_pass dav_enabled enc_enabled
# 子命令: upload <本地备份(.tar.gz或.enc)> | list | fetch <name> | delete <name> | decrypt-local <name.enc> | test
# fetch 的解密密码经环境变量 GW_CRYPTO_PASS 传入（面板输入，不落盘）
case "$0" in */*) MODDIR=${0%/*};; *) MODDIR=.;; esac
MODDIR=$(cd "$MODDIR" && pwd)
. "$MODDIR/common.sh"
WCONF="$DATA/webdav.conf"
GW_DIR=$(gw_local_dir)
wget_conf() { sed -n "s/^$1=//p" "$WCONF" 2>/dev/null | head -n 1 | tr -d '\r'; }
chmod 600 "$WCONF" 2>/dev/null
valid_backup_name() { case "$1" in [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9].tar.gz|[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9].tar.gz.enc|backup-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9].tar.gz|backup-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9].tar.gz.enc) return 0;; *) return 1;; esac; }
# 新名无 backup- 前缀，旧名仍认；按日期排序时先剥旧前缀，避免旧名被当最新
sort_backup_names() { awk '{k=$0; sub(/^backup-/,"",k); print k" "$0}' | sort -r | cut -d' ' -f2-; }
DAV_URL=$(wget_conf dav_url); DAV_USER=$(wget_conf dav_user)
DAV_PASS=$(wget_conf dav_pass); ENC_PASS=$(wget_conf enc_pass)
DAV_EN=$(wget_conf dav_enabled)
ENC_EN=$(wget_conf enc_enabled)
# dav_url 为空不默认任何服务（NO_CONF）；只接受 https，密码绝不发明文 http
case "$DAV_URL" in */|'') ;; *) DAV_URL="$DAV_URL/";; esac
REMOTE="${DAV_URL}llo-gateway-backups/"
NETRC="$DATA/state/.davnetrc.$$"
cleanup() { rm -f "$NETRC" "$DATA/state/.davbody.$$" "$DATA/state/.davlist.$$" "$DATA/state"/.*.$$.dl "$DATA/state"/.*.$$.dec; }
trap cleanup EXIT
trap 'cleanup; trap - EXIT INT TERM; exit 130' INT
trap 'cleanup; trap - EXIT INT TERM; exit 143' TERM
# 清理中途被杀(-9)/断电残留的凭据/下载/解密临时文件(含 netrc 密码与明文.dec):
# 文件名带属主 pid,属主已死或 pid 已复用到非 gwcloud 进程即清;属主还活着
# (并发 gwcloud)不碰。pid 解析不出的只清 1 小时以上的
for _stale in "$DATA/state"/.davnetrc.* "$DATA/state"/.davbody.* "$DATA/state"/.davlist.* "$DATA/state"/.*.dl "$DATA/state"/.*.dec; do
  [ -f "$_stale" ] || continue
  _sbase=${_stale##*/}; _sbase=${_sbase%.dl}; _sbase=${_sbase%.dec}
  _spid=${_sbase##*.}
  case "$_spid" in ''|*[!0-9]*)
    _smt=$(stat -c %Y "$_stale" 2>/dev/null || echo 0); _snow=$(date +%s)
    if [ "$_smt" -gt 0 ] && [ $((_snow - _smt)) -gt 3600 ]; then rm -f "$_stale"; fi ;;
  *)
    [ "$_spid" = "$$" ] && continue
    timeout 1 grep -qa 'gwcloud[.]sh' "/proc/$_spid/cmdline" 2>/dev/null || rm -f "$_stale" ;;
  esac
done
make_netrc() {
  [ -n "$DAV_URL" ] && [ -n "$DAV_USER" ] && [ -n "$DAV_PASS" ] || { echo "NO_CONF"; return 1; }
  # scheme 大小写不敏感地校验 https://<host>，且不许带空格（防 netrc/请求注入）
  _scheme=$(printf '%s' "$DAV_URL" | sed 's|://.*||' | tr 'A-Z' 'a-z')
  host=$(printf '%s' "$DAV_URL" | sed 's|^[A-Za-z]*://||; s|/.*||; s|:.*||; s|.*@||')
  if [ "$_scheme" != "https" ] || [ -z "$host" ]; then
    echo "BAD_URL_NOT_HTTPS"; ops "云端备份失败 WebDAV 地址非 https，已拒绝发送密码"; return 1
  fi
  case "$DAV_URL" in *' '*|*"	"*) echo "BAD_URL_NOT_HTTPS"; return 1;; esac
  umask 077
  printf 'machine %s login %s password %s\n' "$host" "$DAV_USER" "$DAV_PASS" > "$NETRC"
  chmod 600 "$NETRC"
}
# dav：不跟随重定向（3xx 一律判失败，密码不被带去 http）；--proto 双锁 https。
# 响应体经临时文件回放 stdout（调用方不要再传 -o），HTTP 状态码存 DAV_CODE。
DAV_CODE=0; DAV_RC=0
dav() {
  _body="$DATA/state/.davbody.$$"
  rm -f "$_body"
  # 智能路线：按域名记住上次成功路线直接走；连接失败短超时切换另一条。
  _dav_host=$(url_host "$DAV_URL")
  _dav_first=$(route_first "$_dav_host")
  _dav_try=0
  while [ "$_dav_try" -lt 2 ]; do
    if [ "$_dav_try" = "0" ]; then _dav_route=$_dav_first;
    elif [ "$_dav_first" = "direct" ]; then _dav_route=proxy; else _dav_route=direct; fi
    if [ "$_dav_route" = "proxy" ]; then _dav_px='proxy = "http://127.0.0.1:7890"'; else _dav_px=""; fi
    rm -f "$_body"
    # 最后一个参数是 URL：经 stdin 配置传 curl 不进 argv，其余参数原样
    _dav_url=""; for _dav_a in "$@"; do _dav_url=$_dav_a; done
    _dav_n=$#; _dav_i=1
    while [ "$_dav_i" -lt "$_dav_n" ]; do set -- "$@" "$1"; shift; _dav_i=$((_dav_i+1)); done
    [ "$_dav_n" -ge 1 ] && shift
    case "$_dav_url" in *'"'*|*'\'*) DAV_CODE=000; _rc=3 ;;
    *) DAV_CODE=$(printf 'url = "%s"\n%s\n' "$_dav_url" "$_dav_px" | curl -sS -K - --connect-timeout 3 -m 60 --proto '=https' --proto-redir '=https' \
      --netrc-file "$NETRC" -o "$_body" -w '%{http_code}' "$@"); _rc=$? ;;
    esac
    set -- "$@" "$_dav_url" # 还原参数顺序，否则重试时 URL 被轮转丢掉、第二条路线发错地址
    case "$_rc" in
      0) break ;;
      6|7) _dav_try=$((_dav_try+1)) ;;
      28) [ "$DAV_CODE" = "000" ] && _dav_try=$((_dav_try+1)) || break ;;
      *) break ;;
    esac
  done
  [ -f "$_body" ] && cat "$_body"
  rm -f "$_body"
  DAV_RC=$_rc
  [ "$_rc" -ne 0 ] && return "$_rc"
  # 只有 HTTP 2xx 才记路线成功，401/404/500 等不记
  case "$DAV_CODE" in 2*) route_set "$_dav_host" "$_dav_route"; return 0;; *) return 22;; esac
}
cloud_list() {
  _cl_tmp="$DATA/state/.davlist.$$"
  if dav -X PROPFIND -H 'Depth: 1' "$REMOTE" > "$_cl_tmp" 2>/dev/null; then
    grep -oE '(backup-)?[0-9]{8}-[0-9]{6}\.tar\.gz(\.enc)?' "$_cl_tmp" | sort -u
    rm -f "$_cl_tmp"; return 0
  fi
  _cl_code=$DAV_CODE; rm -f "$_cl_tmp"
  # 云端目录还没建（从没备份到 Web）按暂无备份，不报读取失败
  [ "$_cl_code" = "404" ] && return 0
  return 1
}
cmd_upload() {
  f=$1
  [ "$DAV_EN" = "1" ] || { echo "DISABLED"; return 0; }
  # 只上传本地备份目录内的普通文件：符号链接/目录外路径一律拒绝，防 pending 或调用方
  # 把任意文件当备份上传
  [ -f "$f" ] && [ ! -L "$f" ] || { echo "NO_FILE"; return 1; }
  case "$f" in "$GW_DIR"/*) ;; *) echo "BAD_PATH"; return 1 ;; esac
  [ -s "$f" ] || { echo "NO_FILE"; return 1; }
  name=$(basename "$f")
  valid_backup_name "$name" || { echo "BAD_NAME"; return 1; }
  # fail-closed：已配置加密（enc_enabled 显式非 0，或缺失但有 enc_pass 的旧配置）
  # 时拒绝上传明文包，不让含私钥的明文上云
  want_enc=0
  case "$ENC_EN" in
    '') [ -n "$ENC_PASS" ] && want_enc=1 ;;
    0) want_enc=0 ;;
    *) want_enc=1 ;;
  esac
  case "$name" in
    *.enc) ;;
    *) if [ "$want_enc" = "1" ]; then
         ops "云端备份上传拒绝 加密已启用但文件为明文 $name"; echo "ENC_REQUIRED"; return 1
       fi ;;
  esac
  make_netrc || return 1
  dav -X MKCOL "$REMOTE" >/dev/null 2>&1
  # 原子上传：先传临时名再 MOVE 到正式名，中断/失败不留残缺正式包、不触发保留删除
  tmp_name=".upload-$$"
  if ! dav -T "$f" "$REMOTE$tmp_name" >/dev/null; then
    dav -X DELETE "$REMOTE$tmp_name" >/dev/null 2>&1
    ops "云端备份上传失败 $name"; echo "UPLOAD_FAIL"; return 1
  fi
  if ! dav -X MOVE -H "Destination: $REMOTE$name" -H 'Overwrite: T' "$REMOTE$tmp_name" >/dev/null; then
    move_code=$DAV_CODE; move_rc=$DAV_RC
    # MOVE 超时误报：请求可能已在服务端完成只是响应没回来。HEAD 正式名确认存在即算成功，
    # 不删临时名不报失败（临时名若还在，下次上传同名覆盖/服务端清理，不影响正式包）
    if [ "$move_rc" = "28" ] || [ "$move_code" = "000" ] || [ "$move_code" = "404" ] || [ "$move_code" = "409" ]; then
      if dav -I "$REMOTE$name" >/dev/null 2>&1; then
        ops "云端备份 $name（MOVE 响应异常 $move_code/超时，HEAD 确认已落盘）"
        move_code="confirmed"
      fi
    fi
    case "$move_code" in
      confirmed) ;; # 已 HEAD 确认，跳过失败处理走保留策略
      405|501)
        # 服务端不支持 MOVE：退回直传正式名（仍先删临时名），并记 ops 说明非原子
        dav -X DELETE "$REMOTE$tmp_name" >/dev/null 2>&1
        if ! dav -T "$f" "$REMOTE$name" >/dev/null; then
          ops "云端备份上传失败 $name"; echo "UPLOAD_FAIL"; return 1
        fi
        ops "云端备份 $name（服务端不支持 MOVE，直传）" ;;
      *)
        dav -X DELETE "$REMOTE$tmp_name" >/dev/null 2>&1
        ops "云端备份上传失败 MOVE $move_code $name"; echo "UPLOAD_FAIL"; return 1 ;;
    esac
  else
    ops "云端备份 $name"
  fi
  # 云端自动备份保留最近 3 份；手动备份（backup- 前缀）不参与轮转、不自动删
  cloud_list | grep -v '^backup-' | sort_backup_names | tail -n +4 | while read -r old; do
    case "$old" in [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9].tar.gz|[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9].tar.gz.enc)
      dav -X DELETE "$REMOTE$old" >/dev/null 2>&1 && ops "云端删除过时备份 $old";;
    esac
  done
  echo "CLOUD_OK $name"
}
cmd_list() {
  make_netrc || return 1
  _list_out=$(cloud_list) || { echo "LIST_FAIL"; return 1; }
  [ -n "$_list_out" ] && printf '%s\n' "$_list_out" | sort_backup_names
  return 0
}
cmd_delete() {
  name=$1
  valid_backup_name "$name" || { echo "BAD_NAME"; return 1; }
  make_netrc || return 1
  before=$(cloud_list) || { echo "DELETE_FAIL"; return 1; }
  printf '%s\n' "$before" | grep -Fxq "$name" || { echo "DELETE_MISSING"; return 2; }
  dav -X DELETE "$REMOTE$name" >/dev/null 2>&1
  del_code=$DAV_CODE
  case "$del_code" in
    2*|404) ;;
    *) ops "云端备份删除失败 $del_code $name"; echo "DELETE_FAIL"; return 1 ;;
  esac
  after=$(cloud_list) || { echo "DELETE_UNVERIFIED"; return 1; }
  if printf '%s\n' "$after" | grep -Fxq "$name"; then
    ops "云端备份删除后仍存在 $name"; echo "DELETE_STILL"; return 1
  fi
  ops "云端删除备份 $name"
  echo "DELETE_OK $name"
}
validate_backup_tar() { # <file>：tar 可读 + 条目路径白名单（与面板恢复口径一致），防坏包/越界路径落盘
  _vt_list="$DATA/state/.fetch-list.$$"
  tar -tzf "$1" > "$_vt_list" 2>/dev/null || { rm -f "$_vt_list"; return 1; }
  [ -s "$_vt_list" ] || { rm -f "$_vt_list"; return 1; }
  while IFS= read -r _vt_p; do
    case "/$_vt_p/" in */../*|*/./*) rm -f "$_vt_list"; return 1 ;; esac
    case "$_vt_p" in
      data/adb/shellscaled/state|data/adb/shellscaled/state/*|data/adb/vddropbear/config|data/adb/vddropbear/secret|data/adb/vddropbear/secret/*|data/misc_ce/0/vddropbear/secret|data/misc_ce/0/vddropbear/secret/*|data/adb/modules/vddropbear/common/vddropbear.sh|data/adb/universal_forward/mappings.conf|data/adb/universal_forward/sms.conf|data/adb/universal_forward/reflect.conf|data/adb/universal_forward/webdav.conf|data/adb/universal_forward/state/stats.conf|data/adb/surge_forward/mappings.conf|data/adb/surge_forward/sms.conf|data/adb/surge_forward/state/stats.conf) ;;
      *) rm -f "$_vt_list"; return 1 ;;
    esac
  done < "$_vt_list"
  grep -Eq '^data/adb/(universal_forward|surge_forward)/(mappings|sms)\.conf$' "$_vt_list" || { rm -f "$_vt_list"; return 1; }
  rm -f "$_vt_list"; return 0
}
place_fetched() { # <tmp_plain> <plain_name>：校验已过才落盘；同名本地包不直接覆盖——
  # 内容相同跳过，内容不同先把本地包改名保留（新时间戳名）再放入下载包
  _pf_tmp=$1; _pf_name=$2; _pf_dest="$GW_DIR/$_pf_name"
  [ -L "$_pf_dest" ] && rm -f "$_pf_dest"
  if [ -f "$_pf_dest" ]; then
    _pf_a=$(sha256sum "$_pf_tmp" 2>/dev/null | cut -d' ' -f1)
    _pf_b=$(sha256sum "$_pf_dest" 2>/dev/null | cut -d' ' -f1)
    if [ -n "$_pf_a" ] && [ "$_pf_a" = "$_pf_b" ]; then rm -f "$_pf_tmp"; return 0; fi
    _pf_keep=$(date +%Y%m%d-%H%M%S)
    while [ -e "$GW_DIR/$_pf_keep.tar.gz" ] || [ -e "$GW_DIR/$_pf_keep.tar.gz.enc" ] || [ -e "$GW_DIR/backup-$_pf_keep.tar.gz" ] || [ -e "$GW_DIR/backup-$_pf_keep.tar.gz.enc" ]; do
      sleep 1; _pf_keep=$(date +%Y%m%d-%H%M%S)
    done
    mv "$_pf_dest" "$GW_DIR/$_pf_keep.tar.gz" 2>/dev/null || return 1
    ops "云端备份下载同名冲突 本地包 $_pf_name 改名保留为 $_pf_keep.tar.gz"
  fi
  _pf_sz=$(stat -c %s "$_pf_tmp" 2>/dev/null || echo 0)
  if ! mv "$_pf_tmp" "$_pf_dest" 2>/dev/null; then
    # 跨文件系统 mv 可能因 setfilecon 报错但文件已完整：按大小判真假
    if [ -f "$_pf_dest" ] && [ "$(stat -c %s "$_pf_dest" 2>/dev/null || echo -1)" = "$_pf_sz" ] && [ "$_pf_sz" != "0" ]; then
      rm -f "$_pf_tmp"
    else
      rm -f "$_pf_tmp" "$_pf_dest"; return 1
    fi
  fi
  chmod 600 "$_pf_dest" 2>/dev/null
  return 0
}
cmd_fetch() {
  name=$1
  valid_backup_name "$name" || { echo "BAD_NAME"; return 1; }
  make_netrc || return 1
  mkdir -p "$GW_DIR"
  dl="$DATA/state/.$name.$$.dl"
  if ! dav "$REMOTE$name" > "$dl"; then rm -f "$dl"; echo "DOWNLOAD_FAIL"; return 1; fi
  [ -s "$dl" ] || { rm -f "$dl"; echo "DOWNLOAD_FAIL"; return 1; }
  case "$name" in
    *.enc)
      [ -n "$GW_CRYPTO_PASS" ] || { rm -f "$dl"; echo "NO_PASS"; return 1; }
      plain_name=${name%.enc}
      plain_tmp="$DATA/state/.$plain_name.$$.dec"
      if ! GW_CRYPTO_PASS="$GW_CRYPTO_PASS" timeout 120 "$MODDIR/bin/mail-tool" crypto dec "$dl" "$plain_tmp" >/dev/null 2>&1; then
        rm -f "$dl" "$plain_tmp"; echo "WRONG_PASS"; return 3
      fi
      rm -f "$dl" ;;
    *)
      plain_name=$name; plain_tmp=$dl ;;
  esac
  if ! validate_backup_tar "$plain_tmp"; then
    rm -f "$plain_tmp"; echo "BAD_TAR"; return 1
  fi
  if ! place_fetched "$plain_tmp" "$plain_name"; then echo "MOVE_FAIL"; return 1; fi
  ops "云端备份下载 $name"
  echo "FETCH_OK $plain_name"
}
cmd_decrypt_local() {
  name=$1
  case "$name" in *.enc) ;; *) echo "BAD_NAME"; return 1;; esac
  valid_backup_name "$name" || { echo "BAD_NAME"; return 1; }
  [ -n "$GW_CRYPTO_PASS" ] || { echo "NO_PASS"; return 1; }
  [ -f "$GW_DIR/$name" ] && [ ! -L "$GW_DIR/$name" ] || { echo "NO_FILE"; return 1; }
  plain_name=${name%.enc}
  plain_tmp="$DATA/state/.$plain_name.$$.dec"
  if ! GW_CRYPTO_PASS="$GW_CRYPTO_PASS" timeout 120 "$MODDIR/bin/mail-tool" crypto dec "$GW_DIR/$name" "$plain_tmp" >/dev/null 2>&1; then
    rm -f "$plain_tmp"; echo "WRONG_PASS"; return 3
  fi
  if ! validate_backup_tar "$plain_tmp"; then
    rm -f "$plain_tmp"; echo "BAD_TAR"; return 1
  fi
  if ! place_fetched "$plain_tmp" "$plain_name"; then echo "MOVE_FAIL"; return 1; fi
  ops "本地备份解密 $name"
  echo "FETCH_OK $plain_name"
}
cmd_photo_upload() { # <本地照片>：传到 WebDAV loc-photos/（定位照片兜底，不动备份保留策略）
  f=$1
  [ -s "$f" ] || { echo "NO_FILE"; return 1; }
  name=$(basename "$f")
  case "$name" in *[!A-Za-z0-9._-]*|'') echo "BAD_NAME"; return 1;; esac
  make_netrc || return 1
  _pu_remote="${DAV_URL}loc-photos/"
  dav -X MKCOL "$_pu_remote" >/dev/null 2>&1
  if dav -T "$f" "$_pu_remote$name" >/dev/null; then
    # loc-photos 上限 50 张：按文件名内嵌 epoch 排序删最旧（只认严格命名，列表失败不删、不影响上传结果）
    _pu_list="$DATA/state/.davphotos.$$"
    if dav -X PROPFIND -H 'Depth: 1' "$_pu_remote" > "$_pu_list" 2>/dev/null; then
      grep -oE '[A-Za-z0-9._-]+-[0-9]{10}-[A-Za-z0-9._-]+\.jpg' "$_pu_list" | sort -u | \
        awk '{n=$0; if (match(n, /-[0-9]{10}-/)) print substr(n, RSTART+1, 10) " " n}' | sort -rn | \
        tail -n +51 | cut -d' ' -f2- | while read -r _pu_old; do
          case "$_pu_old" in *[!A-Za-z0-9._-]*|'') continue ;; esac
          dav -X DELETE "$_pu_remote$_pu_old" >/dev/null 2>&1 && ops "云端定位照片超上限删除 $_pu_old"
        done
    fi
    rm -f "$_pu_list"
    echo "PHOTO_OK $name"; return 0
  fi
  echo "PHOTO_FAIL"; return 1
}
cmd_test() {
  make_netrc || return 1
  dav -X MKCOL "$REMOTE" >/dev/null 2>&1
  if dav -X PROPFIND -H 'Depth: 0' "$REMOTE" >/dev/null 2>&1; then echo "TEST_OK"; else echo "TEST_FAIL"; return 1; fi
}
case "$1" in
  upload) cmd_upload "$2";;
  list) cmd_list;;
  fetch) cmd_fetch "$2";;
  delete) cmd_delete "$2";;
  decrypt-local) cmd_decrypt_local "$2";;
  test) cmd_test;;
  photo-upload) cmd_photo_upload "$2";;
  *) echo "usage: gwcloud.sh upload|list|fetch|delete|decrypt-local|test"; exit 2;;
esac

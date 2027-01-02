#!/system/bin/sh
# ts-find.sh：tailscale CLI 自动发现（合集/Shellscaled/独立 TS 模块通用，不写死合集目录）。
# 可 source（定义 uf_ts_* 函数）也可直接执行：ts-find.sh status|ip|bin|socket|ping <节点>|serve-status
# 发现顺序：环境变量 UF_TAILSCALE/NET_MUX_TAILSCALE > 合集 ts_ssh_gateway > Shellscaled >
#   magisk-tailscaled > WayneShao KernelSU-Tailscaled 常见 id > tailmask > tailscale 模块 >
#   PATH > /data/adb/modules/*/bin/tailscale 等通配。候选必须 status 验证能连上正在运行的
#   daemon（输出含尾网 IP 行）才采用，多个都装时按顺序取第一个验证通过的，不选错实例；
#   plain 调用连不上时再试常见 socket 路径（--socket=）。验证结果缓存 state/ts-bin
#   （path|socket），全失败记 state/ts-bin.miss 30 秒内不重扫，防拖慢面板/映射启动；
#   找不到一律空输出降级（字面 IP/fallback/local 照常），不报错不阻塞。
UF_TS_DATA=${UNIVERSAL_FORWARD_DATA:-/data/adb/universal_forward}
UF_TS_CACHE="$UF_TS_DATA/state/ts-bin"
UF_TS_MISS="$UF_TS_DATA/state/ts-bin.miss"
UF_TS_BIN=""; UF_TS_SOCK=""; UF_TS_STATUS=""

uf_ts_candidates() {
  printf '%s\n' \
    "$UF_TAILSCALE" "$NET_MUX_TAILSCALE" \
    /data/adb/modules/ts_ssh_gateway/bin/tailscale \
    /data/adb/modules/shellscaled/bin/tailscale \
    /data/adb/shellscaled/bin/tailscale \
    /data/adb/modules/magisk-tailscaled/bin/tailscale \
    /data/adb/modules/magisk_tailscaled/bin/tailscale \
    /data/adb/modules/tailscaled/bin/tailscale \
    /data/adb/modules/ksu-tailscaled/bin/tailscale \
    /data/adb/modules/kernelsu-tailscaled/bin/tailscale \
    /data/adb/modules/KernelSU-Tailscaled/bin/tailscale \
    /data/adb/modules/wayneshao-tailscaled/bin/tailscale \
    /data/adb/modules/tailmask/bin/tailscale \
    /data/adb/modules/tailmask/tailscale \
    /data/adb/modules/tailscale/bin/tailscale \
    "$(command -v tailscale 2>/dev/null)"
  for _uf_c in /data/adb/modules/*/bin/tailscale /data/adb/modules/*/tailscale \
               /data/adb/*/bin/tailscale; do
    printf '%s\n' "$_uf_c"
  done
}
uf_ts_sockets() {
  printf '%s\n' \
    /data/adb/shellscaled/run/tailscaled.sock \
    /data/adb/modules/shellscaled/run/tailscaled.sock \
    /var/run/tailscale/tailscaled.sock
  for _uf_s in /data/adb/modules/*/run/tailscaled.sock /data/adb/*/run/tailscaled.sock \
               /data/adb/modules/*/tailscaled.sock /data/adb/*/tailscaled.sock; do
    printf '%s\n' "$_uf_s"
  done
}
# _uf_ts_try <bin> <socket或空>：status 验证，成功输出存 UF_TS_STATUS 返回 0
_uf_ts_try() {
  [ -n "$1" ] && [ -x "$1" ] || return 1
  case "$1" in *[!A-Za-z0-9/._+-]*) return 1;; esac
  if [ -n "$2" ]; then
    case "$2" in *[!A-Za-z0-9/._+-]*) return 1;; esac
    [ -S "$2" ] || return 1
    UF_TS_STATUS=$(timeout "${UF_TS_SCAN_TIMEOUT:-1}" "$1" --socket="$2" status 2>/dev/null)
  else
    UF_TS_STATUS=$(timeout "${UF_TS_SCAN_TIMEOUT:-1}" "$1" status 2>/dev/null)
  fi
  # 连上运行中 daemon 的 status 必有尾网 IP 行（本机行）；空/报错/未登录无 IP 行不算
  printf '%s\n' "$UF_TS_STATUS" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+[[:space:]]'
}
_uf_ts_save() { # 缓存验证通过的 bin|socket
  mkdir -p "$UF_TS_DATA/state" 2>/dev/null
  printf '%s|%s\n' "$UF_TS_BIN" "$UF_TS_SOCK" > "$UF_TS_CACHE.tmp.$$" 2>/dev/null \
    && mv "$UF_TS_CACHE.tmp.$$" "$UF_TS_CACHE" 2>/dev/null
  rm -f "$UF_TS_MISS" 2>/dev/null
}
# uf_ts_discover：找并验证 tailscale CLI，结果 UF_TS_BIN/UF_TS_SOCK/UF_TS_STATUS；找不到返回 1
uf_ts_discover() {
  UF_TS_BIN=""; UF_TS_SOCK=""; UF_TS_STATUS=""
  # 先验缓存（上次验证通过的实例优先，避免多实例时漂移）
  if [ -f "$UF_TS_CACHE" ]; then
    _uf_line=$(head -n 1 "$UF_TS_CACHE" 2>/dev/null)
    _uf_cb=${_uf_line%%|*}; _uf_cs=${_uf_line#*|}; [ "$_uf_cs" = "$_uf_line" ] && _uf_cs=""
    if _uf_ts_try "$_uf_cb" "$_uf_cs"; then UF_TS_BIN=$_uf_cb; UF_TS_SOCK=$_uf_cs; return 0; fi
  fi
  # 近期全失败过则不重扫（30 秒），降级返回，防每次调用逐个候选等超时
  if [ -z "$UF_TS_FORCE" ] && [ -f "$UF_TS_MISS" ]; then
    _uf_mt=$(stat -c %Y "$UF_TS_MISS" 2>/dev/null || echo 0); _uf_now=$(date +%s)
    case "$_uf_mt" in ''|*[!0-9]*) _uf_mt=0;; esac
    if [ "$_uf_mt" -gt 0 ] && [ $((_uf_now - _uf_mt)) -lt 30 ]; then UF_TS_STATUS=""; return 1; fi
  fi
  _uf_seen=" "
  for _uf_c in $(uf_ts_candidates); do
    case "$_uf_seen" in *" $_uf_c "*) continue;; esac
    _uf_seen="$_uf_seen$_uf_c "
    [ -x "$_uf_c" ] || continue
    if _uf_ts_try "$_uf_c" ""; then UF_TS_BIN=$_uf_c; UF_TS_SOCK=""; _uf_ts_save; return 0; fi
    # plain 连不上（socket 不在默认处）：逐个试常见 socket，连上才算
    _uf_sseen=" "
    for _uf_s in $(uf_ts_sockets); do
      case "$_uf_sseen" in *" $_uf_s "*) continue;; esac
      _uf_sseen="$_uf_sseen$_uf_s "
      if _uf_ts_try "$_uf_c" "$_uf_s"; then UF_TS_BIN=$_uf_c; UF_TS_SOCK=$_uf_s; _uf_ts_save; return 0; fi
    done
  done
  UF_TS_STATUS=""
  mkdir -p "$UF_TS_DATA/state" 2>/dev/null; : > "$UF_TS_MISS" 2>/dev/null
  return 1
}
# uf_ts_status：输出验证通过的 status 全文；无可用实例空输出
uf_ts_status() { uf_ts_discover && printf '%s\n' "$UF_TS_STATUS"; }
# uf_ts_ip：本机尾网 IPv4；取不到空输出（调用方再 tailscale0 网卡兜底）
uf_ts_ip() {
  uf_ts_discover || return 1
  if [ -n "$UF_TS_SOCK" ]; then
    timeout 2 "$UF_TS_BIN" --socket="$UF_TS_SOCK" ip -4 2>/dev/null | head -n 1
  else
    timeout 2 "$UF_TS_BIN" ip -4 2>/dev/null | head -n 1
  fi
}
# uf_ts_run <args...>：对验证通过的同一实例执行只读命令（status/serve status/ping 等）；
# 写操作调用方须先确认同一实例，不要拿未验证候选直接写
uf_ts_run() {
  uf_ts_discover || return 1
  if [ -n "$UF_TS_SOCK" ]; then timeout "${UF_TS_TIMEOUT:-4}" "$UF_TS_BIN" --socket="$UF_TS_SOCK" "$@" 2>/dev/null
  else timeout "${UF_TS_TIMEOUT:-4}" "$UF_TS_BIN" "$@" 2>/dev/null; fi
}
uf_ts_bin() { uf_ts_discover && printf '%s\n' "$UF_TS_BIN"; }
uf_ts_socket() { uf_ts_discover && printf '%s\n' "$UF_TS_SOCK"; }

case "$0" in
  *ts-find.sh)
    case "$1" in
      status) uf_ts_status ;;
      ip) uf_ts_ip ;;
      bin) uf_ts_bin ;;
      socket) uf_ts_socket ;;
      ping) case "$2" in ''|*[!A-Za-z0-9._-]*) exit 1;; esac
            UF_TS_TIMEOUT=4 uf_ts_run ping --c 1 --timeout 2s "$2" ;;
      serve-status) UF_TS_TIMEOUT=2 uf_ts_run serve status ;;
      *) echo "usage: ts-find.sh status|ip|bin|socket|ping <node>|serve-status" >&2; exit 2 ;;
    esac
    ;;
esac

#!/system/bin/sh
case "$0" in */*) MODDIR=${0%/*};; *) MODDIR=.;; esac
MODDIR=$(cd "$MODDIR" && pwd)
echo "Universal Forward mappings:"
# 只报计数,不 cat mappings.conf(内含目标节点/上游等个人配置)
awk '$1 !~ /^#/ && NF>=5 {n++; if($5==1) e++} END{printf "mappings: %d total, %d enabled\n", n, e}' /data/adb/universal_forward/mappings.conf 2>/dev/null || echo "mappings: (no config)"
echo "--- listeners ---"
_listeners=$(ps -A -o pid,args 2>/dev/null | grep -E '[n]c -lk -s|[n]et-mux -spec|[t]cp-mux -spec|[r]ev-proxy -listen|[r]ev-proxy -proto udp')
if [ -n "$_listeners" ]; then
  printf '%s\n' "$_listeners"
  case "$_listeners" in *net-mux*) echo "net-mux: running" ;; esac
else
  echo "not running"
fi

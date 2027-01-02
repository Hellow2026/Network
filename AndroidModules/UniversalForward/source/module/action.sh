#!/system/bin/sh
case "$0" in */*) MODDIR=${0%/*};; *) MODDIR=.;; esac
MODDIR=$(cd "$MODDIR" && pwd)
echo "Universal Forward mappings:"
cat /data/adb/universal_forward/mappings.conf 2>/dev/null
echo "--- listeners ---"
_listeners=$(ps -A -o pid,args 2>/dev/null | grep -E '[n]c -lk -s|[n]et-mux -spec|[t]cp-mux -spec|[r]ev-proxy -listen|[r]ev-proxy -proto udp')
if [ -n "$_listeners" ]; then
  printf '%s\n' "$_listeners"
  case "$_listeners" in *net-mux*) echo "net-mux: running" ;; esac
else
  echo "not running"
fi

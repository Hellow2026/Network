#!/system/bin/sh
# KSU 模块列表「执行」按钮：用系统浏览器打开 WorkBuddy 自带面板登录页（端口跟随配置）
IP=$(cat /data/adb/workbuddy_gateway/host 2>/dev/null | head -1)
if [ -z "$IP" ]; then
  if [ -x /data/adb/modules/ts_ssh_gateway/bin/tailscale ]; then IP=$(/data/adb/modules/ts_ssh_gateway/bin/tailscale ip -4 2>/dev/null | head -1);
  elif [ -x /data/adb/modules/shellscaled/bin/tailscale ]; then IP=$(/data/adb/modules/shellscaled/bin/tailscale ip -4 2>/dev/null | head -1); fi
fi
if [ -z "$IP" ]; then
  IP=$(ip -4 -o addr show scope global 2>/dev/null | awk '$2 ~ /^(wlan|eth|ap)/ {split($4,a,"/"); print a[1]; exit}')
  [ -n "$IP" ] && echo "尾网未就绪，先用局域网地址打开（同 Wi-Fi 下可用）。"
fi
if [ -z "$IP" ]; then
  echo "尾网和局域网都未就绪，请先连上网络后再点执行。"
  exit 0
fi
PORT=$(sed -n 's/.*"listen"[[:space:]]*:[[:space:]]*"[^"]*:\([0-9][0-9]*\)".*/\1/p' /data/adb/workbuddy_gateway/config.json 2>/dev/null | head -1)
case "$PORT" in ''|*[!0-9]*) PORT=7863;; esac
URL="http://$IP:$PORT/panel/"
echo "正在用浏览器打开自带面板：$URL"
echo "登录用的 api_key 在模块面板里点「显示/复制」获取。"
am start --user 0 -a android.intent.action.VIEW -d "$URL" >/dev/null 2>&1
if [ $? -ne 0 ]; then
  echo "跳转失败，请手动在浏览器打开上面的地址。"
fi

// Reloc gs-loc 脚本探针：只计数、记日志、通知，原样放行，不改写不中断
(function () {
  var key = "reloc_gsloc_probe_count";
  var count = parseInt($persistentStore.read(key) || "0", 10);
  if (isNaN(count)) count = 0;
  count += 1;
  $persistentStore.write(String(count), key);
  var host = "";
  try { host = $request.url.split("/")[2] || ""; } catch (e) {}
  var msg = "gs-loc 探针第 " + count + " 次 host=" + host + " method=" + $request.method + " time=" + new Date().toISOString();
  console.log(msg);
  $notification.post("Reloc探针：检测到 gs-loc", "第 " + count + " 次", host + "（只放行，未拦截）");
  $done({});
})();

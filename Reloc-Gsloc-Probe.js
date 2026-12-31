// Reloc gs-loc 脚本探针（集成在 Reloc定位改写 插件内）
// 只计数、查安卓 Reloc 状态、记日志、通知，原样放行，不改写不中断。
// 最终设计：恢复只在选点网页清坐标；脚本查到无坐标就放行并重置计时，
// 坐标 updatedAt 变化也重置重新计时，静默约30秒后才拦截 gs-loc。
(function () {
  var key = "reloc_gsloc_probe_count";
  var count = parseInt($persistentStore.read(key) || "0", 10);
  if (isNaN(count)) count = 0;
  count += 1;
  $persistentStore.write(String(count), key);
  var host = "";
  try { host = $request.url.split("/")[2] || ""; } catch (e) {}
  console.log("Reloc探针第 " + count + " 次 host=" + host + " method=" + $request.method + " time=" + new Date().toISOString());

  var relocHost = "";
  try {
    if ($argument && typeof $argument === "object") relocHost = $argument.reloc_host || "";
    else if (typeof $argument === "string") relocHost = $argument;
  } catch (e) {}
  relocHost = String(relocHost || "").trim();

  function finish(stateText) {
    console.log("Reloc探针安卓状态: " + stateText);
    $notification.post("Reloc探针：检测到 gs-loc", "第 " + count + " 次 " + host, stateText + "（只放行，未拦截）");
    $done({});
  }

  if (!relocHost) { finish("未填安卓地址，未查状态"); return; }
  var url = "http://" + relocHost + "/reloc-settings/save?action=query";
  $httpClient.get({ url: url, timeout: 3000 }, function (error, response, data) {
    if (error) { finish("查安卓失败: " + error); return; }
    try {
      var obj = JSON.parse(data || "{}");
      if (obj.success) finish("安卓有坐标 updatedAt=" + (obj.updatedAt || "无"));
      else finish("安卓无坐标（已清除/透传）");
    } catch (e) {
      finish("安卓返回无法解析 status=" + (response && response.status));
    }
  });
})();

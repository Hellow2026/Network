// Reloc防回弹：存坐标明文请求触发，不轮询安卓。
// http-request 看见存坐标 -> Reloc定位切 Reloc-TS链 放行，记时间。
// http-response 等满30秒 -> 切 REJECT，再放行存坐标响应。
// 注意：存坐标响应会被扣到30秒；坐标在请求到达安卓时已存，不影响苹果改写。
var GROUP = "Reloc定位";
var ALLOW = "Reloc-TS链";
var KEY = "reloc_save_at";
var DELAY_MS = 30000;

function isSave(url) {
  return /\/(wloc-settings|reloc-settings)\/save(\?|$)/.test(url || "");
}

if (typeof $response === "undefined") {
  // http-request
  if (isSave($request.url)) {
    var ok = false;
    try { ok = $config.setSelectPolicy(GROUP, ALLOW); } catch (e) {}
    $persistentStore.write(String(Date.now()), KEY);
    $notification.post("Reloc定位", ok ? "已放行，30秒后防回弹" : "切放行失败", "");
  }
  $done({});
} else {
  // http-response
  if (!isSave($request.url)) { $done({}); }
  else {
    var at = parseInt($persistentStore.read(KEY) || "0", 10);
    var wait = at ? Math.max(0, DELAY_MS - (Date.now() - at)) : DELAY_MS;
    setTimeout(function () {
      // 期间又存了新坐标则不切，等新一次的响应脚本切
      var cur = parseInt($persistentStore.read(KEY) || "0", 10);
      if (cur === at) {
        var ok = false;
        try { ok = $config.setSelectPolicy(GROUP, "REJECT"); } catch (e) {}
        $notification.post("Reloc定位", ok ? "防回弹已开启" : "切REJECT失败", "");
      }
      $done({});
    }, wait);
  }
}

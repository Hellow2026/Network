// Reloc防回弹：存坐标明文请求触发，不扣响应。
// http-request 看见存坐标 -> Reloc定位切 Reloc-TS链 放行，记时间戳，立刻$done，存坐标正常返回。
// cron 每5秒查时间戳，满30秒 -> 切 REJECT，通知防回弹已开启。
// 存新坐标重置时间戳；清坐标清时间戳并切回放行。切REJECT失败保留时间戳，下轮cron重试。
var GROUP = "Reloc定位";
var ALLOW = "Reloc-TS链";
var KEY = "reloc_save_at";
var DELAY_MS = 30000;

function isSave(url) {
  return /\/(wloc-settings|reloc-settings)\/save(\?|$)/.test(url || "") &&
    !/[?&]action=(clear|delete|remove)/.test(url || "");
}
function isClear(url) {
  return /\/(wloc-settings|reloc-settings)\/(clear|delete|remove)(\?|$)/.test(url || "") ||
    /\/(wloc-settings|reloc-settings)\/save\?[^#]*[?&]?action=(clear|delete|remove)/.test(url || "");
}

if (typeof $request !== "undefined" && $request && $request.url) {
  // http-request 钩子
  if (isClear($request.url)) {
    $persistentStore.write("", KEY);
    try { $config.setSelectPolicy(GROUP, ALLOW); } catch (e) {}
  } else if (isSave($request.url)) {
    var ok = false;
    try { ok = $config.setSelectPolicy(GROUP, ALLOW); } catch (e) {}
    if (ok) $persistentStore.write(String(Date.now()), KEY);
    $notification.post("Reloc定位", ok ? "已放行，30秒后防回弹" : "切放行失败", "");
  }
  $done({});
} else {
  // cron
  var at = parseInt($persistentStore.read(KEY) || "0", 10);
  if (at && Date.now() - at >= DELAY_MS) {
    var ok2 = false;
    try { ok2 = $config.setSelectPolicy(GROUP, "REJECT"); } catch (e) {}
    if (ok2) {
      $persistentStore.write("", KEY);
      $notification.post("Reloc定位", "防回弹已开启", "");
    }
  }
  $done();
}

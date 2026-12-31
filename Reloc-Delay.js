// Reloc 延时防回弹（Loon 侧）：cron 每 5 秒查安卓剩余秒数，切 Reloc定位 组。
// 剩余>0 选 Reloc-TS链（放行改写）；剩余=0 且有坐标选 REJECT（冻住）；
// 无坐标/查不到选 Reloc-TS链（清坐标重置放行）。不用 MITM，不抢证书。
// 通知只在状态变化时弹一次：开始计时弹「X秒后开启防回弹」，生效弹「防回弹已开启」。
var GROUP = "Reloc防回弹";
var CHAIN = "Reloc-TS链";
var HOST = "100.113.55.12:8464";
try {
  if (typeof $argument === "string" && $argument) HOST = $argument;
  else if ($argument && $argument.reloc_host) HOST = $argument.reloc_host;
} catch (e) {}
var URL = "http://" + HOST + "/reloc-settings/save?action=query";
var KEY = "relocDelayState";

function setPolicy(name) {
  try {
    if ($config.getSelectedPolicy(GROUP) !== name) {
      $config.setSelectPolicy(GROUP, name);
    }
  } catch (e) { console.log("setSelectPolicy fail: " + e); }
}

$httpClient.get({ url: URL, node: "Loon-TS", timeout: 4000 }, function (error, response, data) {
  var prev = $persistentStore.read(KEY) || "";
  var state = "off";
  if (!error && data) {
    try {
      var j = JSON.parse(data);
      if (j.success && typeof j.delayRemaining === "number") {
        state = j.delayRemaining > 0 ? "counting" : "on";
        if (state === "counting" && prev !== "counting") {
          $notification.post("Reloc定位", "", j.delayMessage || (j.delayRemaining + "秒后开启防回弹"));
        }
        if (state === "on" && prev !== "on") {
          $notification.post("Reloc定位", "", "防回弹已开启");
        }
      }
    } catch (e) { console.log("parse fail: " + e); }
  }
  setPolicy(state === "on" ? "REJECT" : CHAIN);
  if (state !== prev) $persistentStore.write(state, KEY);
  $done();
});

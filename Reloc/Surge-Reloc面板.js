// Reloc 面板：绿=定位已改+防回弹开，黄=定位已改+防回弹未开，红=定位未改/引擎连不上
const args = {};
($argument || "").split("&").forEach((p) => {
  const i = p.indexOf("=");
  if (i > 0) args[p.slice(0, i)] = decodeURIComponent(p.slice(i + 1));
});
const HOST = args.HOST || "100.113.55.12";

function done(color, content) {
  $done({
    title: "Reloc 定位",
    content: content,
    icon: "location.fill",
    "icon-color": color,
  });
}

function checkAntiSnapback(locText) {
  // 间接测防回弹：gs-loc 被 REJECT 拦下 = 防回弹开着
  $httpClient.get({ url: "http://gs-loc.apple.com/", timeout: 4 }, (err) => {
    if (err) {
      done("#34C759", locText + "\n防回弹：已开启");
    } else {
      done("#FFCC00", locText + "\n防回弹：未开启");
    }
  });
}

$httpClient.get(
  { url: "http://" + HOST + ":8464/reloc-settings/save?action=query", timeout: 5 },
  (err, resp, data) => {
    if (err || !data) {
      done("#FF3B30", "定位未修改：连不上安卓引擎");
      return;
    }
    let j = null;
    try { j = JSON.parse(data); } catch (e) {}
    if (!j || !j.success || typeof j.latitude !== "number") {
      done("#FF3B30", "定位未修改：引擎无坐标");
      return;
    }
    const locText =
      "定位已修改：" + j.latitude.toFixed(5) + ", " + j.longitude.toFixed(5);
    checkAntiSnapback(locText);
  }
);

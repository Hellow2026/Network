// Reloc 面板：只显示当前地理坐标，绿=引擎有坐标，红=连不上/无坐标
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

$httpClient.get(
  { url: "http://" + HOST + ":8464/reloc-settings/save?action=query", timeout: 5 },
  (err, resp, data) => {
    if (err || !data) {
      done("#FF3B30", "连不上安卓引擎");
      return;
    }
    let j = null;
    try { j = JSON.parse(data); } catch (e) {}
    if (!j || !j.success || typeof j.latitude !== "number") {
      done("#FF3B30", "引擎无坐标");
      return;
    }
    done("#34C759", j.latitude.toFixed(5) + ", " + j.longitude.toFixed(5));
  }
);

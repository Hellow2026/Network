// Compact Surge memory/traffic panel via local MCP (read-only).
(function () {
  var stats = {}, pending = 2, done = false;
  function fmt(v) {
    if (v == null || !isFinite(v)) return "—";
    var u = ["B", "KiB", "MiB", "GiB", "TiB"], i = 0;
    while (v >= 1024 && i < u.length - 1) { v /= 1024; i++; }
    return (i ? v.toFixed(1) : Math.round(v)) + u[i];
  }
  function emit() {
    if (done || --pending > 0) return;
    done = true;
    var up = stats.uptime == null ? "—" : Math.floor(stats.uptime / 3600) + "h" + Math.floor(stats.uptime % 3600 / 60) + "m";
    var lines = [
      "内存 " + fmt(stats.memory) + " · 运行 " + up,
      "速率 ↓" + fmt(stats.ds) + "/s ↑" + fmt(stats.us) + "/s",
      "流量 ↓" + fmt(stats.down) + " ↑" + fmt(stats.up)
    ];
    $done({ title: "内存流量", content: lines.join("\n"), icon: "speedometer", "icon-color": "#4A90E2" });
  }
  function call(type, cb) {
    try {
      $httpAPI("POST", "/v1/mcp", { jsonrpc: "2.0", id: type, method: "tools/call",
        params: { name: "dump_runtime_data", arguments: { type: type } } }, function (reply) {
        var val = null;
        try {
          var rpc = typeof reply === "string" ? JSON.parse(reply) : reply;
          var res = rpc && rpc.result;
          val = res && res.structuredContent;
          if (val == null && res && res.content) {
            var t = res.content.filter(function (c) { return c && c.type === "text"; })
              .map(function (c) { return c.text; }).join("\n");
            if (t) val = JSON.parse(t);
          }
        } catch (_) {}
        cb(val);
      });
    } catch (_) { cb(null); }
  }
  call("performance", function (d) {
    if (d) { stats.memory = Number(d["memory-bytes"]); stats.uptime = Number(d.uptime); }
    emit();
  });
  call("traffic", function (d) {
    if (d && d.interface) {
      var down = 0, up = 0, ds = 0, us = 0;
      for (var name in d.interface) {
        if (/^lo\d*$/i.test(name)) continue;
        var r = d.interface[name] || {};
        down += Number(r["in"]) || 0; up += Number(r.out) || 0;
        ds += Number(r.inCurrentSpeed) || 0; us += Number(r.outCurrentSpeed) || 0;
      }
      stats.down = down; stats.up = up; stats.ds = ds; stats.us = us;
    }
    emit();
  });
  setTimeout(function () { pending = 1; emit(); }, 6000);
})();

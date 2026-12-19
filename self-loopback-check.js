// ============================================================
// Surge 同机双 WireGuard 回环 —— 信息面板「检查」脚本（精简版）
// 由 Surge-Self-Loopback.sgmodule 的 [Panel] 调用
// 作用：读取当前配置，紧凑显示检查结果（不修改任何配置）
// 规则：全部通过 → 只列一组短标签；有失败 → 只列出失败项
// ============================================================

function has(text, re) { return new RegExp(re).test(text); }

// 取某个 [Section] 的整段文本（到下一个 '[' 开头的行或文件结尾）
function section(text, name) {
  var m = text.match(new RegExp("\\[" + name + "\\][\\s\\S]*?(?=\\n\\[|$)"));
  return m ? m[0] : "";
}

// 取某个 key 在同一行上的值
function valueOf(block, key) {
  var m = block.match(new RegExp("^\\s*" + key + "\\s*=\\s*(.+?)\\s*$", "m"));
  return m ? m[1] : "";
}

function buildReport(profile) {
  var fails = [];   // 失败项的简短说明
  var short = [];   // 成功项的分组短标签

  // 1. profile 必须手加的 3 行
  var okProxy = has(profile, "LocalLoop-A\\s*=\\s*wireguard") && has(profile, "LocalLoop-B\\s*=\\s*wireguard");
  var ruleSec = section(profile, "Rule");
  var okRule = has(ruleSec, "IP-CIDR,10\\.7\\.0\\.1/32,LocalLoop-A,no-resolve");
  if (!okProxy) fails.push("缺 [Proxy] LocalLoop-A/B 两行");
  if (!okRule) fails.push("缺 [Rule] IP-CIDR,10.7.0.1/32,LocalLoop-A,no-resolve");
  if (okProxy && okRule) short.push("Proxy/Rule");

  // 2. WireGuard 段与参数
  var a = section(profile, "WireGuard local-loop-a");
  var b = section(profile, "WireGuard local-loop-b");
  var okWg = true;
  function chk(cond, msg) { if (!cond) { okWg = false; fails.push(msg); } }
  chk(!!a, "缺段 [WireGuard local-loop-a]");
  chk(!!b, "缺段 [WireGuard local-loop-b]");
  chk(a && valueOf(a, "private-key") !== "", "A 段 private-key 为空");
  chk(b && valueOf(b, "private-key") !== "", "B 段 private-key 为空");
  chk(valueOf(a, "listen-port") === "35481", "A 段 listen-port ≠ 35481");
  chk(valueOf(b, "listen-port") === "35482", "B 段 listen-port ≠ 35482");
  chk(has(a, "endpoint\\s*=\\s*127\\.0\\.0\\.1:35482"), "A 段 endpoint ≠ 127.0.0.1:35482");
  chk(has(b, "endpoint\\s*=\\s*127\\.0\\.0\\.1:35481"), "B 段 endpoint ≠ 127.0.0.1:35481");
  chk(has(profile, "allow-peer-access\\s*=\\s*true"), "缺 allow-peer-access = true");
  chk(has(b, "peer-passthrough-ports\\s*=\\s*1-65535"), "B 段缺 peer-passthrough-ports = 1-65535");
  if (okWg) short.push("WireGuard");

  // 3. 路由与配对关键字
  var general = section(profile, "General");
  var okRoute = has(general, "tun-included-routes[^\\n]*10\\.7\\.0\\.1/32");
  var okRaw = has(profile, "application/pairing\\+tlv8");
  if (!okRoute) fails.push("tun-included-routes 缺 10.7.0.1/32");
  if (!okRaw) fails.push("缺 always-raw-tcp-keywords: application/pairing+tlv8");
  if (okRoute && okRaw) short.push("路由/关键字");

  // 4. IP Rewrite 冲突
  var rewrite = section(profile, "IP Rewrite");
  var okRewrite = !has(rewrite, "10\\.7\\.0\\.1");
  if (!okRewrite) fails.push("[IP Rewrite] 占用了 10.7.0.1");

  var content;
  if (fails.length === 0) {
    content = "全部正常：" + short.join(" · ") + "\n握手/流量请到「策略」看 LocalLoop-A/B";
  } else {
    var lines = ["❌ 共 " + fails.length + " 项："];
    for (var i = 0; i < fails.length; i++) lines.push("· " + fails[i]);
    content = lines.join("\n");
  }
  return { fail: fails.length, content: content };
}

function finish(profile) {
  var r = buildReport(profile || "");
  $done({
    title: r.fail > 0 ? ("同机回环 · " + r.fail + " 项异常") : "同机回环 · 正常",
    content: r.content,
    style: r.fail > 0 ? "alert" : "info",
    icon: "wifi.router",
    "icon-color": "#007AFF"
  });
}

// ------------------------------------------------------------------
// 主流程：用 $httpAPI 读当前生效配置（profile 字段为当前完整文本）
// ------------------------------------------------------------------
try {
  $httpAPI("GET", "/v1/profiles/current", null, function (resp) {
    var profile = "";
    try {
      profile = (resp && (resp.profile || (resp.result && resp.result.profile))) || "";
    } catch (e) {}
    finish(profile);
  });
} catch (e) {
  finish("");
}

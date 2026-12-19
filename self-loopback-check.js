// ============================================================
// Surge 同机双 WireGuard 回环 —— 信息面板「检查」脚本
// 由 Surge-Self-Loopback.sgmodule 的 [Panel] 调用
// 作用：读取当前配置/策略/规则，按组显示检查结果（不修改任何配置）
// ============================================================

// 判断字符串是否包含某正则
function has(text, re) {
  return new RegExp(re).test(text);
}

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
  var groups = [];
  var fail = 0;

  function add(title, lines) {
    var bad = 0;
    for (var i = 0; i < lines.length; i++) if (lines[i][0] === "X") bad++;
    fail += bad;
    var body = [];
    for (var j = 0; j < lines.length; j++) {
      body.push((lines[j][0] === "O" ? "  ✅ " : "  ❌ ") + lines[j][1]);
    }
    groups.push("【" + title + "】\n" + body.join("\n"));
  }

  // ---------- 1. Profile 里必须手工添加的 3 行 ----------
  var proxySec = section(profile, "Proxy");
  var ruleSec = section(profile, "Rule");
  add("配置需手工添加（模块无法定义 [Proxy]）", [
    [has(profile, "LocalLoop-A\\s*=\\s*wireguard") ? "O" : "X",
      "[Proxy] LocalLoop-A = wireguard, section-name=local-loop-a"],
    [has(profile, "LocalLoop-B\\s*=\\s*wireguard") ? "O" : "X",
      "[Proxy] LocalLoop-B = wireguard, section-name=local-loop-b"],
    [has(ruleSec, "IP-CIDR,10\\.7\\.0\\.1/32,LocalLoop-A,no-resolve") ? "O" : "X",
      "[Rule] IP-CIDR,10.7.0.1/32,LocalLoop-A,no-resolve（放第一条）"]
  ]);

  // ---------- 2. 模块提供的 WireGuard 段 ----------
  var a = section(profile, "WireGuard local-loop-a");
  var b = section(profile, "WireGuard local-loop-b");
  add("WireGuard 段与参数", [
    [a ? "O" : "X", "段 [WireGuard local-loop-a] " + (a ? "存在" : "缺失")],
    [b ? "O" : "X", "段 [WireGuard local-loop-b] " + (b ? "存在" : "缺失")],
    [a && valueOf(a, "private-key") !== "" ? "O" : "X",
      "A 段 private-key 已填（配置接口会把值显示为 fff…，只看是否非空）"],
    [b && valueOf(b, "private-key") !== "" ? "O" : "X",
      "B 段 private-key 已填（配置接口会把值显示为 fff…，只看是否非空）"],
    [valueOf(a, "listen-port") === "35481" ? "O" : "X", "A 段 listen-port = 35481（实际 " + (valueOf(a, "listen-port") || "空") + "）"],
    [valueOf(b, "listen-port") === "35482" ? "O" : "X", "B 段 listen-port = 35482（实际 " + (valueOf(b, "listen-port") || "空") + "）"],
    [has(a, "endpoint\\s*=\\s*127\\.0\\.0\\.1:35482") ? "O" : "X", "A 段 endpoint = 127.0.0.1:35482"],
    [has(b, "endpoint\\s*=\\s*127\\.0\\.0\\.1:35481") ? "O" : "X", "B 段 endpoint = 127.0.0.1:35481"],
    [has(profile, "allow-peer-access\\s*=\\s*true") ? "O" : "X", "allow-peer-access = true"],
    [has(b, "peer-passthrough-ports\\s*=\\s*1-65535") ? "O" : "X", "B 段 peer-passthrough-ports = 1-65535（原包透传）"]
  ]);

  // ---------- 3. 路由 ----------
  var general = section(profile, "General");
  add("路由与配对关键字", [
    [has(general, "tun-included-routes[^\\n]*10\\.7\\.0\\.1/32") ? "O" : "X", "tun-included-routes 含 10.7.0.1/32"],
    [has(profile, "application/pairing\\+tlv8") ? "O" : "X", "always-raw-tcp-keywords 含 application/pairing+tlv8"]
  ]);

  // ---------- 4. 提醒 ----------
  var rewrite = section(profile, "IP Rewrite");
  add("提醒（这些看界面更准）", [
    [!has(rewrite, "10\\.7\\.0\\.1") ? "O" : "X", "[IP Rewrite] 没有占用 10.7.0.1（有则和新回环冲突）"],
    ["O", "握手状态 / 流量：去「策略」点开 LocalLoop-A/B 看"],
    ["O", "在 App 里连一次 10.7.0.1 才算业务通过"]
  ]);

  return { fail: fail, content: groups.join("\n\n") };
}

function finish(profile) {
  var r = buildReport(profile || "");
  $done({
    title: r.fail > 0 ? ("同机回环状态（" + r.fail + " 项未通过）") : "同机回环状态",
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

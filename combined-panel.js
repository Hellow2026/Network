// Combined panel script: Tailscale online status + memory/traffic (original two panels, one script).
// argument contains panel=memory -> memory panel; otherwise Tailscale panel.
if (typeof $argument !== "undefined" && String($argument).indexOf("panel=memory") !== -1) {
// 功能参考：mickeu 的 Memory Traffic 面板。v2.2.0；Surge 内置 MCP 只读。
// 进入面板时检查刷新（间隔10秒）；7 秒截止；不保存流量历史或配置原文。
(function () {
    'use strict';

    var panelVersion = 'v2.2.0';
    var policyCacheKey = 'zhiaon.memory-traffic.policy.v1';
    var policyGenerationKey = policyCacheKey + '.generation';
    var policyCacheTtl = 5 * 60 * 1000;
    if ((typeof $event !== 'undefined' && $event
            && ($event.name === 'profile-reloaded' || $event.name === 'engine-started'))
            || (typeof $argument !== 'undefined' && String($argument).indexOf('invalidate-policy-cache') !== -1)) {
        // Use a new marker so an in-flight discovery cannot restore the old entry.
        writeCache(policyGenerationKey, Date.now() + ':' + Math.random());
        $done();
        return;
    }

    var title = '内存流量Tailscale实时监控';
    var iosReference = 50 * 1024 * 1024;
    var panels = {}, errors = {}, tunnelPhase = '策略识别';
    var pending = 4, closed = false, requestId = 0;
    var deadline = setTimeout(render, 7000);

    function isObject(value) {
        return value !== null && typeof value === 'object' && !Array.isArray(value);
    }

    function decodeReply(reply, parse) {
        if (reply == null || reply === '') return { error: '无响应' };
        try {
            var rpc = typeof reply === 'string' ? JSON.parse(reply) : reply;
            if (isObject(rpc)) {
                if (rpc.error) return { error: Number(rpc.error.code) === -32601 ? '接口不支持' : '读取失败' };
                var result = rpc.result;
                if (isObject(result)) {
                    if (result.isError) return { error: '读取失败' };
                    var value = result.structuredContent;
                    if (value == null && Array.isArray(result.content)) {
                        var text = result.content.filter(function (item) {
                            return item && item.type === 'text' && typeof item.text === 'string';
                        }).map(function (item) { return item.text; }).join('\n');
                        if (text.trim()) value = parse ? JSON.parse(text) : text;
                    }
                    if (isObject(value) || (!parse && typeof value === 'string' && value.trim())) {
                        return { value: value };
                    }
                }
            }
        } catch (_) {}
        return { error: '响应格式异常' };
    }

    function call(tool, args, parse, cb) {
        var answered = false;
        function complete(value, error) {
            if (answered || closed) return;
            answered = true;
            cb(value, error);
        }
        try {
            $httpAPI('POST', '/v1/mcp', {
                jsonrpc: '2.0', id: ++requestId, method: 'tools/call',
                params: { name: tool, arguments: args }
            }, function (reply) {
                if (closed || answered) return;
                var decoded = decodeReply(reply, parse);
                complete(decoded.value, decoded.error);
            });
        } catch (_) { complete(null, '读取失败'); }
    }

    function setPanel(section, value, error) {
        if (closed || Object.prototype.hasOwnProperty.call(panels, section)) return;
        panels[section] = value;
        if (error) errors[section] = error;
        if (--pending === 0) render();
    }

    function readCache(key) {
        try { return $persistentStore.read(key) || ''; } catch (_) { return ''; }
    }

    function writeCache(key, value) {
        try { $persistentStore.write(value, key); } catch (_) {}
    }

    function profilePolicy(value) {
        var text = typeof value === 'string' ? value : value && value.profile;
        if (typeof text !== 'string') return null;
        var lines = text.split(/\r?\n/), inProxy = false, recognized = false;
        for (var i = 0; i < lines.length; i++) {
            var line = lines[i].replace(/^\uFEFF/, '').trim();
            var section = line.match(/^\[([^\]]+)\]/);
            if (section) {
                if (inProxy) break;
                var name = section[1].trim().toLowerCase();
                inProxy = name === 'proxy';
                if (inProxy || name === 'general' || name === 'rule') recognized = true;
                continue;
            }
            if (!inProxy || /^(?:#|;|\/\/)/.test(line)) continue;
            var match = line.match(/^([^=]+?)\s*=\s*tailscale\s*(?:[,;#]|\/\/|$)/i);
            if (match) {
                var policy = match[1].trim().replace(/^(["'])(.*)\1$/, '$2');
                if (policy) return policy;
            }
        }
        return recognized ? '' : null;
    }

    function loadTunnel() {
        var generation = readCache(policyGenerationKey);
        var cached, now = Date.now();
        try { cached = JSON.parse(readCache(policyCacheKey)); } catch (_) {}
        if (isObject(cached) && cached.generation === generation && typeof cached.policy === 'string'
                && Number.isFinite(cached.at) && cached.at <= now && now - cached.at < policyCacheTtl) {
            return loadTunnelStatus(cached.policy, generation);
        }
        call('get_profile', { variant: 'effective' }, false, function (profile, error) {
            if (error) return setPanel('tunnel', null, '策略识别' + error);
            var policy = profilePolicy(profile);
            if (policy === null) return setPanel('tunnel', null, '策略识别响应格式异常');
            if (readCache(policyGenerationKey) !== generation) {
                return setPanel('tunnel', null, '配置已更新，等待下次刷新');
            }
            // Persist only the policy name (or a confirmed absence), never the profile text.
            writeCache(policyCacheKey, JSON.stringify({ generation: generation, at: Date.now(), policy: policy }));
            loadTunnelStatus(policy, generation);
        });
    }

    function loadTunnelStatus(policy, generation) {
        if (!policy) return setPanel('tunnel', { note: '当前配置未设置 Tailscale 策略' });
        tunnelPhase = '运行状态';
        call('get_proxy_runtime_status', { policy: policy }, true, function (runtime, error) {
            if (readCache(policyGenerationKey) !== generation) {
                return setPanel('tunnel', null, '配置已更新，等待下次刷新');
            }
            if (error) return setPanel('tunnel', null, '运行状态' + error);
            if (!isObject(runtime.tailscale)) return setPanel('tunnel', null, '策略运行状态暂不可用');
            setPanel('tunnel', { data: runtime.tailscale, policy: policy });
        });
    }

    function number(value) {
        if (typeof value !== 'number' && (typeof value !== 'string' || !value.trim())) return null;
        var n = Number(value);
        return isFinite(n) && n >= 0 ? n : null;
    }

    function size(value) {
        if (value === null) return '—';
        var units = ['B', 'KiB', 'MiB', 'GiB', 'TiB'], i = 0;
        while (value >= 1024 && i < units.length - 1) { value /= 1024; i++; }
        return (i ? value.toFixed(2) : Math.round(value)) + ' ' + units[i];
    }

    function duration(value) {
        if (value === null) return '—';
        var seconds = Math.floor(value), days = Math.floor(seconds / 86400);
        var hours = Math.floor(seconds / 3600) % 24, minutes = Math.floor(seconds / 60) % 60;
        return (days ? days + ' 天 ' : '') + (hours || days ? hours + ' 小时 ' : '')
            + (hours || days || minutes ? minutes + ' 分 ' : '') + seconds % 60 + ' 秒';
    }

    function interfaceNames(traffic) {
        var counters = traffic && traffic.interface;
        return isObject(counters) ? Object.keys(counters).filter(function (name) {
            return !/^lo\d*$/i.test(name);
        }) : [];
    }

    function interfaceTotal(traffic, field) {
        var names = interfaceNames(traffic);
        if (!names.length) return null;
        var total = 0;
        for (var i = 0; i < names.length; i++) {
            var row = traffic.interface[names[i]];
            var value = isObject(row) ? number(row[field]) : null;
            if (value === null) return null;
            total += value;
        }
        return number(total);
    }

    function speed(value) {
        return value === null ? '—' : size(value) + '/s';
    }

    function label(value, limit) {
        if (typeof value !== 'string' && typeof value !== 'number') return '';
        return String(value).replace(/[\u0000-\u001f\u007f]/g, ' ').trim().slice(0, limit || 40);
    }

    function pathKind(peer) {
        var route = label(peer.status).toLowerCase();
        // DERP metadata alone does not establish the current path.
        if (route === 'direct') return '直连';
        if (/^(?:relay|relayed|derp)$/.test(route)) return '中继';
        if (/^peer[-_ ]relay$/.test(route)) return 'Peer Relay';
        return '未知';
    }

    var cities = {
        ams: '阿姆斯特丹', blr: '班加罗尔', bom: '孟买', cdg: '巴黎', dfw: '达拉斯',
        fra: '法兰克福', hel: '赫尔辛基', hkg: '香港', jnb: '约翰内斯堡', kix: '大阪',
        lax: '洛杉矶', lhr: '伦敦', mad: '马德里', mia: '迈阿密', nue: '纽伦堡',
        nyc: '纽约', ord: '芝加哥', par: '巴黎', sao: '圣保罗', sea: '西雅图',
        sel: '首尔', sfo: '旧金山', sin: '新加坡', sjc: '圣何塞', sto: '斯德哥尔摩',
        syd: '悉尼', tok: '东京', tor: '多伦多', tpe: '台北', waw: '华沙', yyz: '多伦多'
    };

    function region(code, id) {
        var key = label(code, 12).toLowerCase();
        var name = key && (Object.prototype.hasOwnProperty.call(cities, key) ? cities[key] : key.toUpperCase());
        var suffix = label(id, 10);
        return [name, suffix && '#' + suffix].filter(Boolean).join(' ') || '—';
    }

    function activity(value) {
        // Numeric lastActivityAgo has no verified unit; do not invent seconds.
        if (typeof value !== 'string') return '—';
        var text = label(value, 32);
        return /\d\s*(?:ms\b|s\b|secs?\b|seconds?\b|m\b|mins?\b|minutes?\b|h\b|hrs?\b|hours?\b|d\b|days?\b|毫秒|秒|分钟|分|小时|时|天)/i.test(text) ? text : '—';
    }

    function shortPeer(peer, ts, kind) {
        var name = label(label(peer.name, 128).split('.')[0], 24) || '未命名设备';
        var info = [(kind === '直连' ? '● ' : '○ ') + kind, name];
        if (kind === '中继' && (peer.derpRegionCode || peer.derpRegionID)) {
            info.push(region(peer.derpRegionCode, peer.derpRegionCode ? null : peer.derpRegionID));
        }
        var latency = number(peer.latencyMs);
        if (latency !== null) {
            info.push(latency + ' ms');
        } else {
            var map = ts.netcheck && ts.netcheck.regionLatencyMs;
            var probe = kind === '中继' && number(peer.derpRegionID) > 0 && isObject(map)
                ? number(map[String(peer.derpRegionID)]) : null;
            info.push(probe !== null ? 'DERP探测 ' + probe + ' ms' : '延迟 —');
        }
        var recent = activity(peer.lastActivityAgo);
        if (recent !== '—') info.push('最近活动 ' + recent);
        return info.join(' · ');
    }

    function count(value) {
        var n = number(value);
        return n === null ? '—' : String(Math.floor(n));
    }

    function tunnelLines(tunnel) {
        var ts = tunnel && tunnel.data;
        if (!ts) return ['Tailscale · ' + (tunnel ? tunnel.note : '状态暂不可用')];

        var stage = label(ts.controlStage);
        var lines = ['状态：' + (label(ts.state) || '状态未知') + (stage ? ' · ' + stage : '')];
        lines.push('策略：' + (label(tunnel.policy) || '—'));
        lines.push('IPv4：' + (label(ts.selfIPv4) || '—'));
        if (label(ts.selfIPv6, 64)) lines.push('IPv6：' + label(ts.selfIPv6, 64));
        var derp = Array.isArray(ts.derpConnections) ? ts.derpConnections : null;
        var connected = 0, disconnected = 0;
        if (derp) derp.forEach(function (item) {
            if (item && item.connected === true) connected++;
            if (item && item.connected === false) disconnected++;
        });
        lines.push('DERP：' + region(ts.homeDERPRegionCode, ts.homeDERPRegionID)
            + (derp ? ' · 已连 ' + connected + '/' + derp.length + ' · 未连 ' + disconnected
                + ' · 未知 ' + (derp.length - connected - disconnected) : ' · 连接 —'));
        // No verified per-region keys in derpConnections: do not guess their names.
        var exit = ts.exitNode || {};
        var exitStatus = label(exit.status);
        var who = label(exit.selector);
        var exitLabel = exit.enabled && exitStatus !== 'disabled' ? (who && who !== 'auto' ? who : '自动')
            : (exit.enabled === false || exitStatus === 'disabled' ? '未使用' : '—');
        lines.push('出口：' + exitLabel + (exitStatus && exitStatus !== 'disabled' ? ' · ' + exitStatus : ''));
        lines.push('连接：TCP ' + count(ts.activeTCPConnections) + ' / UDP ' + count(ts.activeUDPConnections));

        if (!Array.isArray(ts.peers)) return lines.concat('设备：在线 — / 离线 — / 未知 —');
        var peers = ts.peers.filter(isObject);
        var online = peers.filter(function (peer) { return peer.online === true || peer.online === 1; });
        var offline = peers.filter(function (peer) { return peer.online === false || peer.online === 0; });
        var direct = 0, relay = 0, peerRelay = 0;
        online.forEach(function (peer) {
            var kind = pathKind(peer);
            if (kind === '直连') direct++;
            if (kind === '中继') relay++;
            if (kind === 'Peer Relay') peerRelay++;
        });
        var unknown = online.length - direct - relay - peerRelay;
        lines.push('设备：在线 ' + online.length + ' / 离线 ' + offline.length + ' / 未知 '
            + (peers.length - online.length - offline.length) + ' · 共 ' + peers.length);
        lines.push('在线路由：直连 ' + direct + ' / 中继 ' + relay
            + (peerRelay ? ' / Peer Relay ' + peerRelay : '') + ' / 未知 ' + unknown);
        online.sort(function (a, b) {
            var aAge = number(a.lastActivityAgo), bAge = number(b.lastActivityAgo);
            return (aAge === null ? Infinity : aAge) - (bAge === null ? Infinity : bAge) || 0;
        });
        online.slice(0, 6).forEach(function (peer) { lines.push(shortPeer(peer, ts, pathKind(peer))); });
        if (online.length > 6) lines.push('另有 ' + (online.length - 6) + ' 台在线');
        if (offline.length) lines.push('离线：' + offline.slice(0, 3).map(function (peer) {
            return label(label(peer.name, 128).split('.')[0], 24) || '未命名设备';
        }).join('、') + (offline.length > 3 ? '；另有 ' + (offline.length - 3) + ' 台离线' : ''));
        return lines;
    }

    function issue(section, incomplete) {
        if (!Object.prototype.hasOwnProperty.call(panels, section)) return '读取超时';
        return errors[section] || (incomplete ? '数据缺失' : '');
    }

    function timestamp(value) {
        var date = new Date(value);
        if (!isFinite(date.getTime())) return '—';
        function pad(n) { return n < 10 ? '0' + n : String(n); }
        return date.getFullYear() + '-' + pad(date.getMonth() + 1) + '-' + pad(date.getDate())
            + ' ' + pad(date.getHours()) + ':' + pad(date.getMinutes()) + ':' + pad(date.getSeconds());
    }

    function interfaceLines(traffic) {
        var names = interfaceNames(traffic);
        if (!names.length) return ['接口明细：—'];
        var lines = [];
        names.slice(0, 3).forEach(function (name) {
            var row = isObject(traffic.interface[name]) ? traffic.interface[name] : {};
            lines.push(label(name, 24) + ' · ↓ ' + speed(number(row.inCurrentSpeed))
                + '  ↑ ' + speed(number(row.outCurrentSpeed)));
            lines.push('  计数：↓ ' + size(number(row.in)) + '  ↑ ' + size(number(row.out)));
        });
        if (names.length > 3) lines.push('另有 ' + (names.length - 3) + ' 个接口未展开（已计入合计）');
        return lines;
    }

    function render() {
        if (closed) return;
        closed = true;
        clearTimeout(deadline);
        var perf = panels.performance || {}, status = panels.status || {};
        var memory = number(perf['memory-bytes']), uptime = number(perf.uptime);
        var down = interfaceTotal(panels.traffic, 'in'), up = interfaceTotal(panels.traffic, 'out');
        var downSpeed = interfaceTotal(panels.traffic, 'inCurrentSpeed');
        var upSpeed = interfaceTotal(panels.traffic, 'outCurrentSpeed');
        var hasStats = [memory, uptime, down, up, downSpeed, upSpeed].some(function (n) { return n !== null; });
        var used = memory === null ? null : Math.min(10, Math.round(10 * memory / iosReference));
        var bar = used === null ? '—' : '▮'.repeat(used) + '▯'.repeat(10 - used);
        var now = Date.now();
        var lines = [
            '【运行状态】',
            '内存：' + size(memory),
            '参考条：' + bar + '（50 MiB 仅参考刻度，非上限）',
            '运行：' + duration(uptime),
            '启动（估算）：' + (uptime === null ? '—' : timestamp(now - uptime * 1000))
        ];
        var performanceIssue = issue('performance', memory === null || uptime === null);
        var trafficIssue = issue('traffic', [down, up, downSpeed, upSpeed].some(function (n) { return n === null; }));
        if (performanceIssue) lines.push('性能：' + performanceIssue);
        lines.push('', '【接口流量】',
            '速率合计：↓ ' + speed(downSpeed) + '  ↑ ' + speed(upSpeed),
            '接口计数合计：↓ ' + size(down) + '  ↑ ' + size(up));
        if (trafficIssue) lines.push('流量：' + trafficIssue);
        lines.push('统计：非回环接口合计，含虚拟接口');
        lines = lines.concat(interfaceLines(panels.traffic));
        if (!hasStats && errors.performance === '无响应' && errors.traffic === '无响应') {
            lines.push('请检查 Surge MCP 是否已开启');
        }
        var tunnelIssue = Object.prototype.hasOwnProperty.call(panels, 'tunnel')
            ? errors.tunnel : tunnelPhase + '超时';
        lines = lines.concat('', '【Tailscale】', tunnelLines(tunnelIssue ? { note: tunnelIssue } : panels.tunnel));
        var version = label(status.version), build = label(status.build), system = label(status.system);
        var statusIssue = issue('status', !version);
        lines.push('', '【版本/更新时间】');
        lines.push('Surge ' + (version || '—') + (build ? ' · Build ' + build : '') + (system ? ' · ' + system : ''));
        if (statusIssue) lines.push('版本：' + statusIssue);
        lines.push('面板 ' + panelVersion + ' · 更新 ' + timestamp(now) + '（本机时间）');
        lines.push('进入面板时检查刷新（间隔10秒） · 读取截止 7 秒');
        var partial = performanceIssue || trafficIssue || statusIssue || tunnelIssue;
        $done({ title: title, content: lines.join('\n'),
            icon: partial || !hasStats ? 'exclamationmark.triangle.fill' : 'speedometer',
            'icon-color': !hasStats ? '#FF3B30' : partial ? '#FF9500' : '#4A90E2' });
    }

    call('dump_runtime_data', { type: 'performance' }, true, function (data, error) {
        setPanel('performance', data, error);
    });
    call('dump_runtime_data', { type: 'traffic' }, true, function (data, error) {
        setPanel('traffic', data, error);
    });
    call('get_status', {}, true, function (data, error) { setPanel('status', data, error); });
    loadTunnel();
})();

} else {
// ============================================================
// Surge Panel Script: Tailscale Mesh Topology Monitor & Ghost Node Cleaner
// Version: 1.3.0 (Community Edition)
// Runtime Compatibility: Surge iOS & Surge macOS (Native ES5 / JavaScriptCore)
// License: MIT
// ============================================================

var MAX_DELETE_PER_RUN = 10;
var DEFAULT_MIN_OFFLINE_HOURS = 24;

function safeRun(fn) {
  try {
    fn();
  } catch (e) {
    $done({
      title: "Tailscale Script Error",
      content: "Runtime exception: " + String(e && e.message ? e.message : e),
      icon: "exclamationmark.triangle.fill",
      "icon-color": "#FF9500"
    });
  }
}

function safeDecode(str) {
  try {
    return decodeURIComponent(str);
  } catch (_) {
    return str;
  }
}

function safeEncode(str) {
  try {
    return encodeURIComponent(String(str));
  } catch (_) {
    return String(str).replace(/[^a-zA-Z0-9._~-]/g, "");
  }
}

function logAudit(msg) {
  if (typeof console !== "undefined" && typeof console.log === "function") {
    console.log("[Tailscale-Mesh] " + msg);
  }
}

function parseArgs(raw) {
  var result = Object.create(null);
  if (!raw || typeof raw !== "string") return result;
  var pairs = raw.split("&");
  for (var i = 0; i < pairs.length; i++) {
    var part = pairs[i];
    if (!part) continue;
    var idx = part.indexOf("=");
    if (idx === -1) {
      result[safeDecode(part).trim()] = "";
    } else {
      var k = safeDecode(part.slice(0, idx)).trim();
      var v = safeDecode(part.slice(idx + 1)).trim();
      result[k] = v;
    }
  }
  return result;
}

function parseBoolStrict(val, defaultVal) {
  if (val === undefined || val === null || val === "") return defaultVal;
  var s = String(val).trim().toLowerCase();
  if (s === "true" || s === "1") return true;
  if (s === "false" || s === "0") return false;
  return defaultVal;
}

function clampVisibleCount(val) {
  var n = parseInt(val, 10);
  if (isNaN(n)) return 5;
  if (n < 1) return 1;
  if (n > 5) return 5;
  return n;
}

function clampMinOfflineHours(val) {
  var n = parseInt(val, 10);
  if (isNaN(n)) return DEFAULT_MIN_OFFLINE_HOURS;
  if (n < 1) return 1;
  if (n > 720) return 720;
  return n;
}

function formatRelativeTime(isoStr, nowMs) {
  if (!isoStr) return "unknown";
  var seenMs = Date.parse(isoStr);
  if (isNaN(seenMs)) return String(isoStr);
  if (seenMs <= 0) return "never";
  var diffSec = Math.max(0, Math.floor((nowMs - seenMs) / 1000));
  if (diffSec < 60) return diffSec + "s ago";
  var diffMin = Math.floor(diffSec / 60);
  if (diffMin < 60) return diffMin + "m ago";
  var diffHour = Math.floor(diffMin / 60);
  if (diffHour < 24) return diffHour + "h ago";
  var diffDay = Math.floor(diffHour / 24);
  return diffDay + "d ago";
}

function hasExplicitOnlineState(d) {
  return Boolean(
    d &&
      (typeof d.connectedToControl === "boolean" ||
        typeof d.online === "boolean")
  );
}

// Evaluate online state strictly from explicit control-plane boolean fields
// (connectedToControl / online); never infer online status from lastSeen timestamps.
function isDeviceOnline(d) {
  if (!d) return false;
  if (typeof d.connectedToControl === "boolean") return d.connectedToControl;
  if (typeof d.online === "boolean") return d.online;
  return false;
}

function getShortName(d) {
  if (d && d.name) {
    return String(d.name).split(".")[0];
  }
  return (d && (d.hostname || d.id)) || "unknown-node";
}

function stripNumericSuffix(name) {
  return String(name || "").toLowerCase().replace(/-\d+$/, "");
}

function hasNumericSuffix(name) {
  return /-\d+$/.test(String(name || "").toLowerCase());
}

// Protected nodes (ACL-tagged servers, external shared devices, or nodes with
// key expiry explicitly disabled) are never eligible for automated cloud deletion.
function isProtectedDevice(d) {
  if (!d) return true;
  if (d.isExternal === true) return true;
  if (d.keyExpiryDisabled === true) return true;
  if (Array.isArray(d.tags) && d.tags.length > 0) return true;
  return false;
}

// 4-tuple composite grouping key (base | hostname | os | user) guarded by 5 mandatory
// identity attributes (id, name, hostname, os, user) and an explicit boolean online state.
// Matches Tailscale's auto-incrementing suffix pattern (base === hostname, identical os & user,
// and at least one -N suffixed sibling in the same group).
function computeGhostGroupKey(d, baseStats, fallbackIndex) {
  if (
    !d ||
    !d.id ||
    !d.name ||
    !d.hostname ||
    !d.os ||
    !d.user ||
    !hasExplicitOnlineState(d)
  ) {
    return "unique:" + (d && d.id ? String(d.id) : "idx-" + String(fallbackIndex));
  }
  var shortLower = getShortName(d).toLowerCase();
  var base = stripNumericSuffix(shortLower);
  var hostLower = String(d.hostname).toLowerCase();
  var osLower = String(d.os).toLowerCase();
  var userLower = String(d.user).toLowerCase();
  var compositeKey = base + "|" + hostLower + "|" + osLower + "|" + userLower;
  var stat = baseStats[compositeKey];

  if (!stat || stat.count <= 1 || !stat.hasSuffixedMember || hostLower !== base) {
    return "unique:" + String(d.id);
  }

  return "ghost:" + compositeKey;
}

function finishPanel(onlineList, offlineList, unknownList, maxVisible, statusSuffix, extraFooter) {
  var allLines = onlineList.concat(offlineList).concat(unknownList);
  var onlineCount = onlineList.length;
  var totalCount = allLines.length;

  var visibleLines = allLines.slice(0, maxVisible);
  var hiddenCount = totalCount - visibleLines.length;
  if (hiddenCount > 0) {
    visibleLines.push("… " + hiddenCount + " more nodes folded");
  }
  if (extraFooter) {
    visibleLines.push(extraFooter);
  }

  var iconColor = "#34C759";
  if (onlineCount === 0) {
    iconColor = "#FF3B30";
  } else if (onlineCount < totalCount) {
    iconColor = "#007AFF";
  }

  var unknownTag = unknownList.length > 0 ? " · " + unknownList.length + " unknown" : "";

  $done({
    title:
      "Tailscale Mesh (" +
      onlineCount +
      "/" +
      totalCount +
      " Online" +
      unknownTag +
      (statusSuffix || "") +
      ")",
    content: visibleLines.join("\n"),
    icon: "network",
    "icon-color": iconColor
  });
}

safeRun(function main() {
  var rawArg = typeof $argument !== "undefined" ? String($argument) : "";
  var params = parseArgs(rawArg);
  var tailnet = params.tailnet || "-";
  var apiKey = params.apikey || "";
  var hideDup = parseBoolStrict(params.hide_dup, true);
  // Cloud device garbage collection is disabled by default; requires explicit "true" or "1".
  var cleanDup = parseBoolStrict(params.clean_dup, false);
  var dryRun = parseBoolStrict(params.dry_run, false);
  var maxVisible = clampVisibleCount(params.max_visible);
  var minOfflineHours = clampMinOfflineHours(params.min_offline_hours);
  var minOfflineMs = minOfflineHours * 3600 * 1000;

  if (
    !apiKey ||
    apiKey === "tskey-api-xxx" ||
    apiKey === "YOUR_TSKEY_API_TOKEN" ||
    apiKey.indexOf("{{{") !== -1 ||
    tailnet.indexOf("{{{") !== -1
  ) {
    $done({
      title: "Tailscale Mesh Monitor",
      content: "Please configure a valid API_KEY in module arguments",
      icon: "network.badge.shield.half.filled",
      "icon-color": "#FF3B30"
    });
    return;
  }

  var url =
    "https://api.tailscale.com/api/v2/tailnet/" +
    safeEncode(tailnet) +
    "/devices?fields=all";

  $httpClient.get(
    {
      url: url,
      headers: {
        Authorization: "Bearer " + apiKey,
        Accept: "application/json"
      },
      timeout: 6
    },
    function (error, response, data) {
      safeRun(function () {
        var status = response ? response.status || response.statusCode : 0;
        if (error || status !== 200) {
          var errMsg = error ? String(error) : "HTTP Status: " + status;
          if (status === 401 || status === 403) {
            errMsg = "Invalid API Key or insufficient permissions (HTTP " + status + ")";
          }
          $done({
            title: "Tailscale API Error",
            content: errMsg,
            icon: "exclamationmark.triangle.fill",
            "icon-color": "#FF9500"
          });
          return;
        }

        var parsed;
        try {
          parsed = JSON.parse(data);
        } catch (e) {
          $done({
            title: "Tailscale Parse Error",
            content: "JSON parse failed: " + String(e),
            icon: "exclamationmark.triangle.fill",
            "icon-color": "#FF9500"
          });
          return;
        }

        var devices = parsed && Array.isArray(parsed.devices) ? parsed.devices : [];
        if (devices.length === 0) {
          $done({
            title: "Tailscale Mesh (0)",
            content: "No devices found in the current Tailnet",
            icon: "network",
            "icon-color": "#8E8E93"
          });
          return;
        }

        var nowMs = Date.now();
        var baseStats = Object.create(null);

        for (var i = 0; i < devices.length; i++) {
          var d0 = devices[i] || {};
          if (
            !d0.id ||
            !d0.name ||
            !d0.hostname ||
            !d0.os ||
            !d0.user ||
            !hasExplicitOnlineState(d0)
          ) {
            continue;
          }
          var sLower = getShortName(d0).toLowerCase();
          var base = stripNumericSuffix(sLower);
          var hostLower = String(d0.hostname).toLowerCase();
          var osLower = String(d0.os).toLowerCase();
          var userLower = String(d0.user).toLowerCase();
          if (!base || hostLower !== base) continue;

          var cKey = base + "|" + hostLower + "|" + osLower + "|" + userLower;
          if (!baseStats[cKey]) {
            baseStats[cKey] = {
              count: 0,
              hasExactBaseMember: false,
              hasSuffixedMember: false
            };
          }
          baseStats[cKey].count += 1;
          if (sLower === base) {
            baseStats[cKey].hasExactBaseMember = true;
          }
          if (hasNumericSuffix(sLower)) {
            baseStats[cKey].hasSuffixedMember = true;
          }
        }

        var groupCounts = Object.create(null);
        var groupHasOnline = Object.create(null);
        var groupLatestOffline = Object.create(null);

        for (var j = 0; j < devices.length; j++) {
          var dev = devices[j] || {};
          var key = computeGhostGroupKey(dev, baseStats, j);
          groupCounts[key] = (groupCounts[key] || 0) + 1;
          if (!hasExplicitOnlineState(dev)) continue;
          var online = isDeviceOnline(dev);
          if (online) {
            groupHasOnline[key] = true;
          } else if (dev.lastSeen) {
            var seenMs = Date.parse(dev.lastSeen);
            if (!isNaN(seenMs) && seenMs > 0 && dev.id) {
              if (!groupLatestOffline[key] || seenMs > groupLatestOffline[key].seenMs) {
                groupLatestOffline[key] = { id: String(dev.id), seenMs: seenMs };
              }
            }
          }
        }

        var onlineList = [];
        var offlineList = [];
        var unknownList = [];
        var duplicateCandidates = [];
        var hiddenDupNames = [];
        var hiddenDupCount = 0;

        for (var k = 0; k < devices.length; k++) {
          var d = devices[k] || {};
          var gKey = computeGhostGroupKey(d, baseStats, k);
          var displayName = getShortName(d);
          var ipv4 = Array.isArray(d.addresses) && d.addresses.length > 0 ? d.addresses[0] : "-";

          if (!hasExplicitOnlineState(d)) {
            unknownList.push("⚪ " + displayName + " (" + ipv4 + " · state unknown)");
            continue;
          }

          var isOnline = isDeviceOnline(d);
          if (isOnline) {
            onlineList.push("🟢 " + displayName + " (" + ipv4 + ")");
          } else {
            var dSeenMs = d.lastSeen ? Date.parse(d.lastSeen) : NaN;
            var hasValidSeen = !isNaN(dSeenMs) && dSeenMs > 0;
            var offlineAgeMs = hasValidSeen ? Math.max(0, nowMs - dSeenMs) : 0;
            var isGhostGroup = gKey.indexOf("ghost:") === 0 && groupCounts[gKey] > 1;

            // Classify an offline node as a duplicate ghost when it has an explicit
            // offline boolean state, a valid lastSeen timestamp, and its group contains
            // either an active online node or a strictly newer offline sibling.
            var isDupOffline =
              isGhostGroup &&
              hasExplicitOnlineState(d) &&
              hasValidSeen &&
              (groupHasOnline[gKey] === true ||
                (groupLatestOffline[gKey] &&
                  groupLatestOffline[gKey].id !== String(d.id) &&
                  dSeenMs < groupLatestOffline[gKey].seenMs));

            // Cloud deletion eligibility requires:
            // 1. Offline duration >= minOfflineMs (default 24h) to avoid deleting rebooting siblings;
            // 2. Device is not ACL-tagged, external, or marked keyExpiryDisabled.
            var eligibleForClean =
              isDupOffline &&
              Boolean(d.id) &&
              offlineAgeMs >= minOfflineMs &&
              !isProtectedDevice(d);

            if (isDupOffline && (hideDup || cleanDup || dryRun)) {
              hiddenDupCount += 1;
              hiddenDupNames.push(displayName + "[" + String(d.id) + "]");
              if (eligibleForClean && duplicateCandidates.length < MAX_DELETE_PER_RUN) {
                duplicateCandidates.push({
                  id: String(d.id),
                  name: displayName,
                  ageHours: Math.floor(offlineAgeMs / 3600000)
                });
              }
              continue;
            }

            var seenText = formatRelativeTime(d.lastSeen, nowMs);
            offlineList.push("🔴 " + displayName + " (" + ipv4 + " · " + seenText + ")");
          }
        }

        if (hiddenDupNames.length > 0) {
          logAudit(
            "Detected " +
              hiddenDupNames.length +
              " duplicate offline ghost node(s): " +
              hiddenDupNames.join(", ")
          );
        }

        if (dryRun) {
          var dryLabels = [];
          var previewLimit = Math.min(duplicateCandidates.length, 3);
          for (var dIdx = 0; dIdx < previewLimit; dIdx++) {
            var cand = duplicateCandidates[dIdx];
            dryLabels.push(cand.name + " (" + cand.ageHours + "h)");
          }
          if (duplicateCandidates.length > 3) {
            dryLabels.push("+" + (duplicateCandidates.length - 3) + " more");
          }
          var dryFooter =
            dryLabels.length > 0
              ? "🔍 Dry-run cleanable (>=" + minOfflineHours + "h): " + dryLabels.join(", ")
              : "🔍 Dry-run: 0 nodes meet >=" + minOfflineHours + "h clean threshold";
          var drySuffix =
            " · " + duplicateCandidates.length + " cleanable (dry-run)";
          finishPanel(onlineList, offlineList, unknownList, maxVisible, drySuffix, dryFooter);
          return;
        }

        if (!cleanDup || duplicateCandidates.length === 0) {
          var suffix = hiddenDupCount > 0 ? " · " + hiddenDupCount + " dup hidden" : "";
          finishPanel(onlineList, offlineList, unknownList, maxVisible, suffix, "");
          return;
        }

        if (typeof $httpClient.delete !== "function") {
          logAudit("$httpClient.delete is unavailable in this runtime; falling back to hide-only.");
          finishPanel(
            onlineList,
            offlineList,
            unknownList,
            maxVisible,
            " · delete unsupported (hidden)"
          );
          return;
        }

        var pending = duplicateCandidates.length;
        var okCount = 0;
        var failCount = 0;
        var forbiddenCount = 0;

        for (var m = 0; m < duplicateCandidates.length; m++) {
          (function (candidate) {
            $httpClient.delete(
              {
                url: "https://api.tailscale.com/api/v2/device/" + safeEncode(candidate.id),
                headers: {
                  Authorization: "Bearer " + apiKey
                },
                timeout: 6
              },
              function (delErr, delResp) {
                safeRun(function () {
                  var delStatus = delResp ? delResp.status || delResp.statusCode : 0;
                  // HTTP 2xx or 404 (already deleted) counts as successful cleanup
                  if (!delErr && ((delStatus >= 200 && delStatus < 300) || delStatus === 404)) {
                    okCount += 1;
                    logAudit("Deleted ghost node: " + candidate.name + " (" + candidate.id + ")");
                  } else {
                    failCount += 1;
                    if (delStatus === 403 || delStatus === 401) {
                      forbiddenCount += 1;
                    }
                    logAudit(
                      "Failed to delete ghost node: " +
                        candidate.name +
                        " (" +
                        candidate.id +
                        ") HTTP " +
                        delStatus
                    );
                  }
                  pending -= 1;
                  if (pending <= 0) {
                    var delSuffix = "";
                    if (okCount > 0 && failCount === 0) {
                      delSuffix = " · " + okCount + " dup cleaned";
                    } else if (okCount > 0 && failCount > 0) {
                      delSuffix = " · " + okCount + " cleaned/" + failCount + " failed";
                    } else if (forbiddenCount > 0) {
                      delSuffix = " · clean 403 forbidden (hidden)";
                    } else {
                      delSuffix = " · " + failCount + " clean failed (hidden)";
                    }
                    finishPanel(onlineList, offlineList, unknownList, maxVisible, delSuffix);
                  }
                });
              }
            );
          })(duplicateCandidates[m]);
        }
      });
    }
  );
});

}

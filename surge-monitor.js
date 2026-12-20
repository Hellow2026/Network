// Combined
var __arg=typeof $argument!=="undefined"?String($argument):"";
if(__arg.indexOf("panel=memory")!==-1){
// 功能参考：mickeu 的 Memory Traffic 面板。v2.2.0；Surge 内置 MCP 只读。
// 进入面板时检查刷新（间隔60秒）；7 秒截止；不保存流量历史或配置原文。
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

    var title = '内存流量实时监控';
    var iosReference = 50 * 1024 * 1024;
    var panels = {}, errors = {}, tunnelPhase = '策略识别';
    var pending = 3, closed = false, requestId = 0;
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
        // 合并 Surge 运行监控：峰值/采样/重载/活动连接/双击重启（去重后保留更直观的）
        var rtState = {};
        try { rtState = JSON.parse(readCache('surge_memory_monitor_v1') || '{}'); } catch (_) {}
        var nowSec = now / 1000;
        var startSec = uptime === null ? null : nowSec - uptime;
        if (memory !== null && startSec !== null) {
            var changed = typeof rtState.start !== 'number' || Math.abs(startSec - rtState.start) > 5;
            if (changed) { var pend = rtState.pending; rtState = { start: startSec, peak: memory, low: memory, samples: [], pending: pend }; }
            if (rtState.pending && changed && startSec >= rtState.pending - 2) { rtState.lastRestart = nowSec; delete rtState.pending; }
            rtState.peak = Math.max(Number(rtState.peak) || memory, memory);
            rtState.low = Math.min(Number(rtState.low) || memory, memory);
            rtState.deltaPrev = typeof rtState.previous === 'number' ? rtState.previous : null;
            rtState.previous = memory;
            rtState.samples = Array.isArray(rtState.samples) ? rtState.samples : [];
            rtState.samples.push(memory); rtState.samples = rtState.samples.slice(-20);
        }
        var reloads = parseInt(readCache('surge_uptime_reload_count') || '0', 10);
        var lastReload = Number(readCache('surge_uptime_reload_last'));
        var recordedStart = Number(readCache('surge_uptime_start'));
        var lines = [
            '【运行状态】',
            '已运行时长：' + duration(uptime),
            '启动于：' + (uptime === null ? '—' : timestamp(now - uptime * 1000))
        ];
        if (recordedStart > 0 && startSec !== null && Math.abs(recordedStart - startSec) < 10 && reloads > 0) {
            lines.push('配置重载：' + reloads + ' 次' + (lastReload > 0 ? ' · ' + timestamp(lastReload * 1000) : ''));
        }
        lines.push('', '【内存】',
            '当前内存占比：' + size(memory),
            '参考条：' + bar + '（50 MiB 仅参考刻度，非上限）');
        if (rtState.peak) lines.push('观测峰值：' + size(rtState.peak) + ' · 最低 ' + size(rtState.low));
        if (typeof rtState.deltaPrev === 'number' && memory !== null) {
            var dMiB = Number(((memory - rtState.deltaPrev) / 1048576).toFixed(1));
            lines.push('较上次：' + (dMiB >= 0 ? '+' : '') + dMiB.toFixed(1) + ' MiB');
        }
        if (perf['active-requests'] != null) lines.push('活动连接：' + perf['active-requests'] + ' · DNS 缓存 ' + (perf['dns-cache-entries'] != null ? perf['dns-cache-entries'] : '—'));
        if (rtState.samples && rtState.samples.length >= 2) {
            var mn = Math.min.apply(null, rtState.samples), mx = Math.max.apply(null, rtState.samples);
            var bars = '▁▂▃▄▅▆▇█';
            lines.push('近期采样：' + rtState.samples.map(function (v) { return bars.charAt(mx === mn ? 0 : Math.round((v - mn) / (mx - mn) * 7)); }).join(''));
        }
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
        var version = label(status.version), build = label(status.build), system = label(status.system);
        var statusIssue = issue('status', !version);
        lines.push('', '【版本/更新时间】');
        lines.push('Surge ' + (version || '—') + (build ? ' · Build ' + build : '') + (system ? ' · ' + system : ''));
        if (statusIssue) lines.push('版本：' + statusIssue);
        lines.push('面板 ' + panelVersion + ' · 更新 ' + timestamp(now) + '（本机时间）');
        lines.push('进入面板时检查刷新（间隔60秒） · 读取截止 7 秒');
        var partial = performanceIssue || trafficIssue || statusIssue;
        var button = typeof $trigger !== 'undefined' && $trigger === 'button';
        var doRestart = false;
        if (button && rtState.armed && nowSec - rtState.armed >= 0 && nowSec - rtState.armed <= 20) {
            delete rtState.armed; rtState.pending = nowSec; doRestart = true;
            lines.push('', '已发送重启请求；连接会断开后重连。');
        } else if (button) {
            rtState.armed = nowSec;
            lines.push('', '确认重启：20 秒内再点一次右上角刷新。所有连接将断开，运行时间与临时规则会重置。不再点击即取消。');
        } else {
            if (rtState.armed && nowSec - rtState.armed > 20) delete rtState.armed;
            lines.push('', '手动重启：连续点两次右上角刷新（20 秒内），会断开全部连接并清空临时规则。');
        }
        if (rtState.lastRestart) lines.push('已确认引擎重启：' + timestamp(rtState.lastRestart * 1000));
        writeCache('surge_memory_monitor_v1', JSON.stringify(rtState));
        if (doRestart) {
            try { $httpAPI('POST', '/v1/mcp', { jsonrpc: '2.0', id: 99, method: 'tools/call', params: { name: 'restart_engine', arguments: {} } }, function () {}); } catch (_) {}
        }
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
})();

}else if(__arg.indexOf("record")!==-1){
// Surge 运行监控 V1.2 — 单卡运行时长、内存与手动重启
if ((typeof $argument !== 'undefined' && String($argument).indexOf('record') !== -1) || (typeof $event !== 'undefined' && $event && ($event.name === 'engine-started' || $event.name === 'profile-reloaded'))) {
// Surge 运行时长 v1.0
// 记录：type=event(engine-started / profile-reloaded) → 写启动/重载时间戳
// 展示：type=generic（面板） → 用启动时间戳计算已运行时长

var K_START   = "surge_uptime_start";
var K_APPROX  = "surge_uptime_approx";
var K_VERSION = "surge_uptime_version";
var K_RCOUNT  = "surge_uptime_reload_count";
var K_RLAST   = "surge_uptime_reload_last";

function str(v) { return (v === null || typeof v === "undefined") ? "" : String(v); }
function read(k) { try { return $persistentStore.read(k); } catch (e) { return null; } }
function write(v, k) { try { $persistentStore.write(v, k); } catch (e) {} }

function fmt(sec) {
  sec = Math.max(0, Math.floor(sec));
  var d = Math.floor(sec / 86400);
  var h = Math.floor((sec % 86400) / 3600);
  var m = Math.floor((sec % 3600) / 60);
  var s = sec % 60;
  if (d > 0) return d + " 天 " + h + " 小时 " + m + " 分";
  if (h > 0) return h + " 小时 " + m + " 分";
  if (m > 0) return m + " 分 " + s + " 秒";
  return s + " 秒";
}

function pad(n) { return (n < 10 ? "0" : "") + n; }

function ts(t) {
  var d = new Date(t * 1000);
  return pad(d.getMonth() + 1) + "-" + pad(d.getDate()) + " " +
         pad(d.getHours()) + ":" + pad(d.getMinutes());
}

function short(sec) {
  sec = Math.max(0, Math.floor(sec));
  if (sec < 60) return "刚刚";
  if (sec < 3600) return Math.floor(sec / 60) + " 分钟前";
  if (sec < 86400) return Math.floor(sec / 3600) + " 小时前";
  return Math.floor(sec / 86400) + " 天前";
}

function engineVersion() {
  try {
    return str($environment["surge-version"]) + " (" + str($environment["surge-build"]) + ")";
  } catch (e) { return ""; }
}

// 当前运行模式
function pickMode() {
  var a = str(typeof $argument !== "undefined" ? $argument : "").trim();
  if (a.indexOf("record") !== -1) return "record"; return "panel";
  if (typeof $event !== "undefined" && $event && $event.name) return "record";
  if (typeof $input !== "undefined" && $input) return "panel";
  return "panel";
}

// ---- 记录分支：引擎启动 / 配置重载 ----
function doRecord() {
  var now = Math.floor(Date.now() / 1000);
  var name = (typeof $event !== "undefined" && $event && $event.name) ? String($event.name) : "";

  if (name === "profile-reloaded") {
    var c = parseInt(str(read(K_RCOUNT)) || "0", 10);
    if (isNaN(c)) c = 0;
    write(String(c + 1), K_RCOUNT);
    write(String(now), K_RLAST);
  } else {
    // engine-started（或手动触发，同样按"新起点"处理）
    write(String(now), K_START);
    write("0", K_APPROX);
    write(engineVersion(), K_VERSION);
    write("0", K_RCOUNT);
    write(null, K_RLAST);
  }
  return now;
}

// ---- 面板分支 ----
function doPanel() {
  var now = Math.floor(Date.now() / 1000);
  var start = parseInt(str(read(K_START)) || "0", 10);
  if (isNaN(start)) start = 0;
  var approx = str(read(K_APPROX)) === "1";
  var ver = str(read(K_VERSION));
  var rc = parseInt(str(read(K_RCOUNT)) || "0", 10);
  if (isNaN(rc)) rc = 0;
  var rlast = parseInt(str(read(K_RLAST)) || "0", 10);
  if (isNaN(rlast)) rlast = 0;

  var lines = [];

  if (!start || start <= 0) {
    // 首次安装：先把当前时刻记为起点，并标注为近似
    start = now;
    approx = true;
    write(String(now), K_START);
    write("1", K_APPROX);
  }

  if (start > now) start = now; // 系统时间回拨
  var up = now - start;

  lines.push("已运行 " + fmt(up));
  lines.push("启动于 " + ts(start) + (approx ? "（首次运行，起点为近似值）" : ""));

  if (rc > 0 || rlast > 0) {
    lines.push("");
    lines.push("配置重载 " + rc + " 次");
    if (rlast > 0) lines.push("最近重载 " + ts(rlast) + "（" + short(now - rlast) + "）");
  }

  var v = ver || engineVersion();
  if (v) {
    lines.push("");
    lines.push("Surge " + v);
  }

  lines.push("");
  lines.push("上次刷新 " + ts(now) + " · 每分钟自动更新");

  return {
    title: "Surge 运行时长",
    content: lines.join("\n"),
    style: "info"
  };
}

var mode = pickMode();
if (mode === "record") {
  doRecord();
  $done();
} else {
  $done(doPanel());
}

} else {
// Surge 内存监控与重启 V1.0
// Requires HTTP API MCP enabled (Surge iOS 6+).
// Auto/cron/editor/API runs only monitor. Two genuine panel button presses
// within 20 seconds restart the engine and drop existing connections.
(function () {
  'use strict';
  var KEY = 'surge_memory_monitor_v1';
  var now = Date.now() / 1000;
  var button = typeof $trigger !== 'undefined' && $trigger === 'button';
  var state = {};
  try { state = JSON.parse($persistentStore.read(KEY) || '{}'); } catch (_) {}
  function save() { return $persistentStore.write(JSON.stringify(state), KEY); }
  function mib(n) { return (n / 1048576).toFixed(1) + ' MiB'; }
  function clock(t) {
    var d = new Date(t * 1000);
    return [d.getHours(),d.getMinutes(),d.getSeconds()].map(function(n){return ('0'+n).slice(-2);}).join(':');
  }
  function duration(sec) {
    sec = Math.max(0, Math.floor(sec));
    var d = Math.floor(sec / 86400);
    var h = Math.floor((sec % 86400) / 3600);
    var m = Math.floor((sec % 3600) / 60);
    var s = sec % 60;
    if (d > 0) return d + ' 天 ' + h + ' 小时 ' + m + ' 分';
    if (h > 0) return h + ' 小时 ' + m + ' 分';
    if (m > 0) return m + ' 分 ' + s + ' 秒';
    return s + ' 秒';
  }
  function stamp(t) {
    var d = new Date(t * 1000);
    function p(n) { return ('0' + n).slice(-2); }
    return p(d.getMonth() + 1) + '-' + p(d.getDate()) + ' ' + p(d.getHours()) + ':' + p(d.getMinutes());
  }
  function store(k) {
    try { return $persistentStore.read(k); } catch (_) { return null; }
  }
  function finish(text, bad) {
    $done({title:'Surge 运行监控',content:text,style:bad?'error':'info'});
  }
  function rpc(name, args, callback) {
    try {
      $httpAPI('POST','/v1/mcp',{
        jsonrpc:'2.0',id:1,method:'tools/call',params:{name:name,arguments:args}
      },function(r){
        if (!r || r.error || !r.result || r.result.isError) {
          callback(new Error('MCP 接口不可用或调用失败')); return;
        }
        var items = r.result.content || [];
        var text = items.filter(function(x){return x.type==='text';}).map(function(x){return x.text;}).join('\n');
        callback(null,text);
      });
    } catch(e) { callback(e); }
  }
  rpc('dump_runtime_data',{type:'performance'},function(err,text){
    if (err) {
      finish('内存读取失败：'+err.message+'\n需 Surge iOS 6+ 并启用 http-api-mcp。\n本次未执行重启。',true); return;
    }
    var p;
    try { p=JSON.parse(text); } catch (_) { finish('性能数据解析失败，本次未执行重启。',true); return; }
    var bytes=Number(p['memory-bytes']), up=Number(p.uptime);
    if (!isFinite(bytes)||bytes<=0||!isFinite(up)||up<0) {finish('性能数据缺少有效内存或运行时间，本次未执行重启。',true);return;}
    var start=now-up;
    var changed=typeof state.start!=='number'||Math.abs(start-state.start)>5;
    if (changed) {
      var pending=state.pending;
      state={start:start,peak:bytes,low:bytes,samples:[],pending:pending};
    }
    if (state.pending && start>=state.pending-2 && changed) {
      state.lastRestart=now; delete state.pending;
    }
    var previous=state.previous;
    state.peak=Math.max(Number(state.peak)||bytes,bytes);
    state.low=Math.min(Number(state.low)||bytes,bytes);
    state.previous=bytes;
    state.samples=Array.isArray(state.samples)?state.samples:[];
    state.samples.push(bytes); state.samples=state.samples.slice(-20);
    var lines=['已运行时长  '+duration(up),'启动于  '+stamp(start)];
    var reloads=parseInt(store('surge_uptime_reload_count')||'0',10);
    var lastReload=Number(store('surge_uptime_reload_last'));
    var recordedStart=Number(store('surge_uptime_start'));
    if (recordedStart>0 && Math.abs(recordedStart-start)<10 && reloads>0) {
      lines.push('配置重载  '+reloads+' 次'+(lastReload>0?' · '+stamp(lastReload):''));
    }
    lines.push('','当前内存占比  '+mib(bytes),'观测峰值  '+mib(state.peak)+' · 最低 '+mib(state.low));
    if (typeof previous==='number') {
      var delta=(bytes-previous)/1048576;
      var rounded=Number(delta.toFixed(1));
      lines.push('较上次  '+(rounded>=0?'+':'')+rounded.toFixed(1)+' MiB');
    }
    lines.push('活动连接  '+p['active-requests']+' · DNS 缓存 '+p['dns-cache-entries']);
    if (state.samples.length>=2) {
      var min=Math.min.apply(null,state.samples),max=Math.max.apply(null,state.samples);
      var bars='▁▂▃▄▅▆▇█';
      lines.push('近期采样  '+state.samples.map(function(v){return bars.charAt(max===min?0:Math.round((v-min)/(max-min)*7));}).join(''));
    }
    lines.push('更新 '+clock(now)+' · 自动刷新 60 秒');
    if (state.lastRestart) lines.push('已确认引擎重启 '+clock(state.lastRestart));
    if (state.pending) {
      var age=now-state.pending;
      if (age<30) {save();finish(lines.join('\n')+'\n\n已发送重启请求，等待下次采样确认。');return;}
      lines.push('上次重启请求未获确认，请查看 Surge 状态。');
      delete state.pending;
    }
    if (button && state.armed && now-state.armed>=0 && now-state.armed<=20) {
      delete state.armed;
      state.pending=now;
      if (!save()) {finish('无法保存重启状态，本次未执行重启。',true);return;}
      rpc('restart_engine',{},function(e){
        if (e) {
          delete state.pending; save();
          finish(lines.join('\n')+'\n\n重启接口未确认成功，请检查 Surge 状态。',true);
        } else {
          finish(lines.join('\n')+'\n\n已发送重启请求；连接会断开后重连。\n下次刷新确认结果。');
        }
      });
      return;
    }
    if (button) state.armed=now;
    else if (state.armed && now-state.armed>20) delete state.armed;
    if (!save()) {finish('无法保存监控记录，本次未执行重启。',true);return;}
    if (state.armed && now-state.armed<=20) {
      lines.push('\n确认重启：20 秒内再点一次右上角刷新。\n所有连接将断开，运行时间与临时规则会重置。\n不再点击即取消；自动刷新不会执行重启。');
    } else {
      lines.push('\n手动重启：连续点两次右上角刷新（20 秒内）。\n重启会断开全部连接并清空临时规则。\n峰值仅统计本模块采样；重启后重新记录。');
    }
    finish(lines.join('\n'));
  });
})();

}

}else{

function __fmtBytes(n){ if(n==null||!isFinite(n)) return "—"; var u=["B","KiB","MiB","GiB","TiB"],i=0; while(n>=1024&&i<4){n/=1024;i++;} return n.toFixed(i?2:0)+" "+u[i]; }
function __findTraffic(o,depth){
  if(!o||depth>6) return null;
  if(typeof o==="string"){ var m=o.match(/(\d+(?:\.\d+)?)\s*(KiB|MiB|GiB|KB|MB|GB|B)\b/); return m?parseFloat(m[1])*({B:1,KiB:1024,MiB:1048576,GiB:1073741824,KB:1000,MB:1e6,GB:1e9}[m[2]]):null; }
  if(typeof o!=="object") return null;
  var keys=Object.keys(o);
  for(var i=0;i<keys.length;i++){ var k=keys[i].toLowerCase();
    if(/(traffic|bytes|transfer|usage|total)/.test(k) && typeof o[keys[i]]==="number") return o[keys[i]];
  }
  for(var j=0;j<keys.length;j++){ var v=__findTraffic(o[keys[j]],depth+1); if(v!=null) return v; }
  return null;
}
function __fetchTraffic(cb){
  try{
   $httpAPI("POST","/v1/mcp",{jsonrpc:"2.0",id:"wg",method:"tools/call",params:{name:"get_proxy_runtime_status",arguments:{policy:"LocalLoop-A"}}},function(reply){
     var val=null;
     try{ var rpc=typeof reply==="string"?JSON.parse(reply):reply; var res=rpc&&rpc.result; val=res&&res.structuredContent;
       if(val==null&&res&&res.content){ var tx=res.content.filter(function(c){return c&&c.type==="text";}).map(function(c){return c.text;}).join("\n"); if(tx){try{val=JSON.parse(tx);}catch(_){val=tx;}} }
     }catch(_){}
     var tr=val&&val.traffic; var n=tr?((tr.in||0)+(tr.out||0)):__findTraffic(val,0); var extra=tr?" ↓"+__fmtBytes(tr.in||0)+" ↑"+__fmtBytes(tr.out||0):"";
     cb(n==null?"回环流量：暂无数据":"回环流量："+__fmtBytes(n)+extra);
   });
  }catch(_){ cb("回环流量：暂无数据"); }
}

var __wgLine=""; var __wgIps=null; var __origDone=$done;
function __wgCb(out){
 if(__arg.indexOf("panel=wg")===-1){ $done=function(panel){ __origDone(panel); }; __runTS(); return; }
 __fetchTraffic(function(tline){
  var __now=new Date(); var __pad=function(n){return (n<10?"0":"")+n;};
  var __time="更新时间："+__pad(__now.getHours())+":"+__pad(__now.getMinutes())+":"+__pad(__now.getSeconds());
  if(__arg.indexOf("panel=wg")!==-1){
    __origDone({title:(out&&out.title)||"𝓦𝓰𝓛𝓸𝓸𝓹𝓫𝓪𝓬𝓴",content:((out&&out.content)||"")+"\n"+tline+"\n"+__time,style:(out&&out.style)||"good",icon:(out&&out.icon)||"checkmark.circle.fill","icon-color":(out&&out["icon-color"])||"#34C759"});
    return;
  }
  __wgLine="";
 });
}
function __runTS(){
// Tailscale 面板（自研）：设备在线走 API，参数走 Surge MCP
(function () {
  var raw = typeof $argument !== "undefined" ? String($argument) : "";
  var args = {};
  raw.split("&").forEach(function (p) { var i = p.indexOf("="); if (i > 0) args[p.slice(0, i).trim()] = p.slice(i + 1).trim(); });
  var tailnet = args.tailnet || "-";
  var apiKey = (args.apikey || "").replace(/[\s"']/g, "");
  var maxVisible = Math.max(1, Math.min(20, parseInt(args.max_visible, 10) || 5));
  var hideDup = args.hide_dup !== "false";
  function fancy(n) { return String(n).replace(/\d/g, function (d) { return "𝟎𝟏𝟐𝟑𝟒𝟓𝟔𝟕𝟖𝟗"[d]; }); }
  var __finished = false;
  function done(title, lines, color) { if (__finished) return; __finished = true; $done({ title: title, content: lines.join("\n"), icon: "network", "icon-color": color || "#007AFF" }); }
  setTimeout(function () { done("𝔗𝔞𝔦𝔩𝔰𝔠𝔞𝔩𝔢 · 异常", ["😅 请求超时", "api.tailscale.com 没响应，检查节点或规则"], "#FF3B30"); }, 20000);
  if (!apiKey || apiKey === "tskey-api-xxx" || apiKey.indexOf("{{{") !== -1) {
    done("𝒯𝒶𝒾𝓁𝓈𝒸𝒶𝓁𝑒 · 异常", ["😅 未填 API_KEY", "模块编辑参数里填 tskey-api- 开头的令牌"], "#FF3B30"); return;
  }
  function rel(iso) {
    var t = Date.parse(iso || ""); if (!isFinite(t)) return "";
    var s = Math.max(0, (Date.now() - t) / 1000);
    if (s < 90) return "刚刚"; if (s < 5400) return Math.round(s / 60) + "m 前";
    if (s < 172800) return Math.round(s / 3600) + "h 前"; return Math.round(s / 86400) + "d 前";
  }
  function mcp(tool, a, cb) {
    try {
      $httpAPI("POST", "/v1/mcp", { jsonrpc: "2.0", id: tool, method: "tools/call", params: { name: tool, arguments: a } }, function (reply) {
        var val = null;
        try {
          var rpc = typeof reply === "string" ? JSON.parse(reply) : reply, res = rpc && rpc.result;
          val = res && res.structuredContent;
          if (val == null && res && res.content) {
            var tx = res.content.filter(function (c) { return c && c.type === "text"; }).map(function (c) { return c.text; }).join("\n");
            if (tx) { try { val = JSON.parse(tx); } catch (_) { val = tx; } }
          }
        } catch (_) {}
        cb(val);
      });
    } catch (_) { cb(null); }
  }
  function paramsLines(cb) {
    var fired = false;
    function once(lines) { if (!fired) { fired = true; cb(lines); } }
    setTimeout(function () { once(["", "【Tailscale 参数】读取超时"]); }, 12000);
    mcp("get_profile", { variant: "effective" }, function (profile) {
      var text = typeof profile === "string" ? profile : (profile && profile.profile) || "";
      var m = text.match(/^([^=\n]+?)\s*=\s*tailscale\s*(?:[,;#]|$)/im);
      if (!m) return once(["", "【Tailscale 参数】未找到 Tailscale 策略"]);
      var policy = m[1].trim();
      mcp("get_proxy_runtime_status", { policy: policy }, function (runtime) {
        var ts = runtime && runtime.tailscale;
        if (!ts) return once(["", "【Tailscale 参数】状态暂不可用"]);
        function lab(v) { return v == null || v === "" ? "—" : String(v); }
        var lines = ["", "【Tailscale 参数】"];
        lines.push("状态：" + lab(ts.state) + (ts.controlStage ? " · " + ts.controlStage : ""));
        lines.push("策略：" + policy);
        lines.push("IPv4：" + lab(ts.selfIPv4));
        if (ts.selfIPv6) lines.push("IPv6：" + ts.selfIPv6);
        var derp = Array.isArray(ts.derpConnections) ? ts.derpConnections : null, conn = 0, dis = 0;
        if (derp) derp.forEach(function (d) { if (d && d.connected === true) conn++; if (d && d.connected === false) dis++; });
        var cities = { hkg: "香港", tok: "东京", sin: "新加坡", tpe: "台北", syd: "悉尼", lax: "洛杉矶", sjc: "圣何塞", fra: "法兰克福", lhr: "伦敦", cdg: "巴黎", ams: "阿姆斯特丹" };
        var code = String(ts.homeDERPRegionCode || "").toLowerCase();
        lines.push("DERP：" + (cities[code] || String(ts.homeDERPRegionCode || "—").toUpperCase()) + (ts.homeDERPRegionID ? " #" + ts.homeDERPRegionID : "") + (derp ? " · 已连 " + conn + "/" + derp.length + " · 未连 " + dis + " · 未知 " + (derp.length - conn - dis) : " · 连接 —"));
        var exit = ts.exitNode || {};
        lines.push("出口：" + (exit.enabled ? lab(exit.selector || "自动") : "未使用") + (exit.status && exit.status !== "disabled" ? " · " + exit.status : ""));
        lines.push("连接：TCP " + lab(ts.activeTCPConnections) + " / UDP " + lab(ts.activeUDPConnections));
        if (Array.isArray(ts.peers)) {
          var peers = ts.peers.filter(function (p) { return p && typeof p === "object"; });
          var on = peers.filter(function (p) { return p.online === true || p.online === 1; });
          var off = peers.filter(function (p) { return p.online === false || p.online === 0; });
          var direct = 0, relay = 0, pr = 0;
          on.forEach(function (p) { var st = String(p.status || "").toLowerCase(); if (st === "direct") direct++; else if (st === "relay" || st === "relayed" || st === "derp") relay++; else if (st.indexOf("peer") !== -1) pr++; });
          lines.push("设备：在线 " + on.length + " / 离线 " + off.length + " / 未知 " + (peers.length - on.length - off.length) + " · 共 " + peers.length);
          lines.push("在线路由：直连 " + direct + " / 中继 " + relay + (pr ? " / Peer Relay " + pr : "") + " / 未知 " + (on.length - direct - relay - pr));
          on.slice(0, 6).forEach(function (p) {
            var st = String(p.status || "").toLowerCase();
            var kind = st === "direct" ? "● 直连" : (st === "relay" || st === "relayed" || st === "derp") ? "○ 中继" : "○ 未知";
            var lat = Number(p.latencyMs), latText = isFinite(lat) && p.latencyMs != null ? lat + " ms" : "延迟 —";
            if (latText === "延迟 —" && kind === "○ 中继") {
              var map = ts.netcheck && ts.netcheck.regionLatencyMs;
              var probe = map && p.derpRegionID ? Number(map[String(p.derpRegionID)]) : NaN;
              if (isFinite(probe)) latText = "DERP探测 " + probe + " ms";
            }
            lines.push(kind + " · " + String(p.name || "未命名设备").split(".")[0] + (kind === "○ 中继" && p.derpRegionCode ? " · " + String(p.derpRegionCode).toUpperCase() : "") + " · " + latText + (typeof p.lastActivityAgo === "string" && /\d/.test(p.lastActivityAgo) ? " · 最近活动 " + p.lastActivityAgo : ""));
          });
          if (off.length) lines.push("离线：" + off.slice(0, 3).map(function (p) { return String(p.name || "未命名设备").split(".")[0]; }).join("、") + (off.length > 3 ? "；另有 " + (off.length - 3) + " 台" : ""));
        }
        once(lines);
      });
    });
  }
  var url = "https://api.tailscale.com/api/v2/tailnet/" + encodeURIComponent(tailnet) + "/devices?fields=all";
  function request(auth, cb) {
    $httpClient.get({ url: url, headers: { Authorization: auth, Accept: "application/json" }, timeout: 15 }, cb);
  }
  function handle(error, response, data, retried) {
    var status = response ? Number(response.status || response.statusCode || 0) : 0;
    if (!error && (status === 401 || status === 403) && !retried) {
      var basic = ""; try { basic = btoa(apiKey + ":"); } catch (e) {}
      if (basic) return request("Basic " + basic, function (e2, r2, d2) { handle(e2, r2, d2, true); });
    }
    if (error || status !== 200) {
      var msg = ""; try { var j = JSON.parse(data || "{}"); msg = j.message || j.error || ""; } catch (e) {}
      done("𝒯𝒶𝒾𝓁𝓈𝒸𝒶𝓁𝑒 · 异常", ["😅 获取设备失败" + (status ? "（HTTP " + status + "）" : ""), error ? String(error) : (msg || "服务器未返回设备列表"), "key 长度：" + apiKey.length + " · 前缀：" + (apiKey.indexOf("tskey-api-") === 0 ? "tskey-api- ✓" : "不对 ✗"), "tailnet：" + tailnet], "#FF3B30");
      return;
    }
    var devices = []; try { devices = JSON.parse(data || "{}").devices || []; } catch (e) {}
    var seen = {}, dup = 0, on = [], off = [];
    devices.forEach(function (d) {
      var name = String(d.hostname || d.name || "未命名设备").split(".")[0];
      var key = name.replace(/-\d+$/, "").toLowerCase();
      if (hideDup && seen[key]) { dup++; return; }
      seen[key] = true;
      var t = Date.parse(d.lastSeen || "");
      var online = d.online === true || (isFinite(t) && Date.now() - t < 5 * 60 * 1000);
      (online ? on : off).push((online ? "🟢 " : "⚪ ") + name + (online ? "" : (rel(d.lastSeen) ? " · " + rel(d.lastSeen) : "")));
    });
    var all = on.concat(off), lines = all.slice(0, maxVisible);
    if (all.length > lines.length) lines.push("… " + (all.length - lines.length) + " more nodes folded");
    var title = "𝒯𝒶𝒾𝓁𝓈𝒸𝒶𝓁𝑒 (" + fancy(on.length) + "/" + fancy(all.length) + " 在线" + (dup ? " · " + fancy(dup) + " 𝓭𝓾𝓹 𝓱𝓲𝓭𝓭𝓮𝓷" : "") + ")";
    paramsLines(function (extra) { done(title, lines.concat(extra), on.length === 0 ? "#FF3B30" : on.length < all.length ? "#007AFF" : "#34C759"); });
  }
  request("Bearer " + apiKey, function (e, r, d) { handle(e, r, d, false); });
})();
}
// ============================================================
// 𝓦𝓰𝓛𝓸𝓸𝓹𝓫𝓪𝓬𝓴 · 检查 + 生成密钥（合并版）
// 面板「𝓦𝓰𝓛𝓸𝓸𝓹𝓫𝓪𝓬𝓴」点右上角刷新 → 执行本脚本：
//   1. 读取当前配置，逐项检查（Proxy / Rule / WireGuard 段 / 路由）
//   2. 全部通过 → 😋 𝐿𝑜𝑜𝓅𝒷𝒶𝒸𝓀 𝒪𝒦
//   3. 缺 [WireGuard local-loop-a/b] 段（且由用户点按触发）→ 随机生成一对
//      新 X25519 密钥 + 随机端口 / A 端地址 / MTU（10.7.0.1 固定），
//      并通过 $httpAPI 直接写入 profile 对应的两个段，
//      随后自动重载配置，提示去「策略」看 LocalLoop-A/B
//   4. 缺 tun-included-routes 的 10.7.0.1/32 → 顺手补上
//   5. 其它问题逐条列出 😅
// $httpAPI 走 Surge 脚本引擎内部通道：不需要开启 HTTP API、也不联网。
// ============================================================

var P = (1n << 255n) - 19n;
var A24 = 121665n;

function modPow(b, e, m) {
  var r = 1n; b %= m;
  while (e > 0n) { if (e & 1n) r = (r * b) % m; b = (b * b) % m; e >>= 1n; }
  return r;
}
function cswap(swap, a, b) { return swap ? [b, a] : [a, b]; }
function x25519(k, u) {
  var x1 = u, x2 = 1n, z2 = 0n, x3 = u, z3 = 1n, swap = 0;
  for (var t = 254; t >= 0; t--) {
    var kt = Number((k >> BigInt(t)) & 1n);
    swap ^= kt;
    var s = cswap(swap, x2, x3); x2 = s[0]; x3 = s[1];
    s = cswap(swap, z2, z3); z2 = s[0]; z3 = s[1];
    swap = kt;
    var A = (x2 + z2) % P, AA = (A * A) % P;
    var B = (x2 - z2 + P) % P, BB = (B * B) % P;
    var E = (AA - BB + P) % P;
    var C = (x3 + z3) % P, D = (x3 - z3 + P) % P;
    var DA = (D * A) % P, CB = (C * B) % P;
    var t1 = (DA + CB) % P; x3 = (t1 * t1) % P;
    var t2 = (DA - CB + P) % P; z3 = (x1 * ((t2 * t2) % P)) % P;
    x2 = (AA * BB) % P;
    z2 = (E * ((AA + A24 * E) % P)) % P;
  }
  var s2 = cswap(swap, x2, x3); x2 = s2[0]; x3 = s2[1];
  s2 = cswap(swap, z2, z3); z2 = s2[0]; z3 = s2[1];
  return (x2 * modPow(z2, P - 2n, P)) % P;
}
function bytesToBig(b) { var n = 0n; for (var i = b.length - 1; i >= 0; i--) n = (n << 8n) | BigInt(b[i]); return n; }
function bigToBytes(n) { var b = new Uint8Array(32); for (var i = 0; i < 32; i++) { b[i] = Number(n & 255n); n >>= 8n; } return b; }
function clamp(b) { b = b.slice(0); b[0] &= 248; b[31] &= 127; b[31] |= 64; return b; }
function b64(u) { var s = ""; for (var i = 0; i < u.length; i++) s += String.fromCharCode(u[i]); return btoa(s); }
function unb64(s) { var bin = atob(s), u = new Uint8Array(bin.length); for (var i = 0; i < bin.length; i++) u[i] = bin.charCodeAt(i); return u; }
function pubOf(priv) { var k = bytesToBig(clamp(unb64(priv))); var u = new Uint8Array(32); u[0] = 9; return b64(bigToBytes(x25519(k, bytesToBig(u)))); }
function dh(priv, pub) { return b64(bigToBytes(x25519(bytesToBig(clamp(unb64(priv))), bytesToBig(unb64(pub))))); }
function gen() { var b = new Uint8Array(32); crypto.getRandomValues(b); return b64(clamp(b)); }

function has(text, re) { return new RegExp(re).test(text); }

function section(text, name) {
  var m = text.match(new RegExp("\\[" + name + "\\][\\s\\S]*?(?=\\n\\[|$)"));
  return m ? m[0] : "";
}
function valueOf(block, key) {
  var m = block.match(new RegExp("^\\s*" + key + "\\s*=\\s*(.+?)\\s*$", "m"));
  return m ? m[1] : "";
}

function ok(content) {
  if (!content && typeof __wgIps !== "undefined" && __wgIps) content = "😋 𝐿𝑜𝑜𝓅𝒷𝒶𝒸𝓀 𝒪𝒦\nA " + __wgIps.ipa + " · B " + __wgIps.ipb;
  return { title: "𝓦𝓰𝓛𝓸𝓸𝓹𝓫𝓪𝓬𝓴", content: content || "😋 𝐿𝑜𝑜𝓅𝒷𝒶𝒸𝓀 𝒪𝒦", style: "good", icon: "checkmark.circle.fill", "icon-color": "#34C759" };
}

function bad(fails) {
  return {
    title: "𝓦𝓰𝓛𝓸𝓸𝓹𝓫𝓪𝓬𝓴 · " + fails.length + " 项异常",
    content: fails.map(function (f) { return "😅 " + f; }).join("\n"),
    style: "error", icon: "exclamationmark.triangle.fill", "icon-color": "#FF3B30"
  };
}
function done4(out) {
  __wgCb({ title: out.title, content: out.content, style: out.style, icon: out.icon, "icon-color": out["icon-color"] });
}

var SELF_IP_B = "10.7.0.1";   // 固定：回环目标（[Rule] / tun-included-routes 里写死的）

// 每次生成都随机：A 端隧道内地址、两边监听端口、MTU
function randInt(lo, hi) {
  var span = hi - lo + 1;
  var lim = Math.floor(4294967296 / span) * span;
  var b = new Uint32Array(1);
  do { crypto.getRandomValues(b); } while (b[0] >= lim);
  return lo + (b[0] % span);
}
function randSelfIpA() { return "10." + randInt(200, 250) + "." + randInt(1, 254) + "." + randInt(2, 254); }
function randPort() { return String(randInt(40000, 60000)); }
function randMtu() { return String(1280 + randInt(0, 6) * 10); }   // 1280..1340

function buildSectionA(ka, pubB, ipA, portA, portB, mtu) {
  return [
    "private-key = " + ka,
    "self-ip = " + ipA,
    "mtu = " + mtu,
    "listen-port = " + portA,
    "allow-peer-access = true",
    "peer = (public-key = " + pubB + ", allowed-ips = " + SELF_IP_B + "/32, endpoint = 127.0.0.1:" + portB + ", keepalive = 25)"
  ].join("\n");
}
function buildSectionB(kb, pubA, ipA, portA, portB, mtu) {
  return [
    "private-key = " + kb,
    "self-ip = " + SELF_IP_B,
    "mtu = " + mtu,
    "listen-port = " + portB,
    "allow-peer-access = true",
    "peer-passthrough-ports = 1-65535",
    "peer = (public-key = " + pubA + ", allowed-ips = " + ipA + "/32, endpoint = 127.0.0.1:" + portA + ")"
  ].join("\n");
}

function checkProfile(profile) {
  var fails = [];
  var a = section(profile, "WireGuard local-loop-a");
  var b = section(profile, "WireGuard local-loop-b");
  var missingWg = (!a || !b);

  var ruleSec = section(profile, "Rule");
  if (!(has(profile, "LocalLoop-A\\s*=\\s*wireguard") && has(profile, "LocalLoop-A\\s*=\\s*wireguard")))
    fails.push("[Proxy] 缺 LocalLoop-A/B");
  if (!has(ruleSec, "IP-CIDR,10\\.7\\.0\\.1/32,LocalLoop-A,no-resolve"))
    fails.push("[Rule] 缺 10.7.0.1 → LocalLoop-A");

  if (missingWg) fails.push("缺 WireGuard 段");
  else {
    if (valueOf(a, "private-key") === "" || valueOf(b, "private-key") === "") fails.push("私钥为空");
    var pa = valueOf(a, "listen-port"), pb = valueOf(b, "listen-port");
    var ipa = valueOf(a, "self-ip"), ipb = valueOf(b, "self-ip");
    var epA = (a.match(/endpoint\s*=\s*127\.0\.0\.1:(\d+)/) || [])[1] || "";
    var epB = (b.match(/endpoint\s*=\s*127\.0\.0\.1:(\d+)/) || [])[1] || "";
    if (!pa || !pb) fails.push("缺 listen-port");
    else if (epA !== pb || epB !== pa) fails.push("endpoint 没互指 127.0.0.1");
    if (!ipa || !ipb) fails.push("缺 self-ip");
    else {
      var ipRe = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/;
      if (!ipRe.test(ipa) || !ipRe.test(ipb)) fails.push("self-ip 格式不对");
      else {
        if (ipb === ipa) fails.push("a/b self-ip 相同");
        if (!has(b, "allowed-ips\\s*=\\s*" + ipa.replace(/\./g, "\\.") + "/32")) fails.push("b 的 allowed-ips 不是 a 的 self-ip");
      }
    }
    if (!has(b, "peer-passthrough-ports\\s*=\\s*1-65535")) fails.push("缺 peer-passthrough-ports = 1-65535");
    if (!has(profile, "allow-peer-access\\s*=\\s*true")) fails.push("缺 allow-peer-access = true");
  }

  var general = section(profile, "General");
  var rewrite = section(profile, "IP Rewrite");
  var missingTun = !has(general, "tun-included-routes[^\\n]*10\\.7\\.0\\.1/32");
  if (missingTun) fails.push("tun-included-routes 缺 10.7.0.1/32");
  if (!has(profile, "application/pairing\\+tlv8")) fails.push("缺 pairing 关键字");
  if (has(rewrite, "10\\.7\\.0\\.1")) fails.push("IP Rewrite 占用了 10.7.0.1");
  return { fails: fails, missingWg: missingWg, missingTun: missingTun, ipa: (typeof ipa!=="undefined"?ipa:""), ipb: (typeof ipb!=="undefined"?ipb:"") };
}

function postSection(name, content, cb) {
  $httpAPI("POST", "/v1/profiles/section", { name: name, content: content }, function (r) {
    if (r && r.error) cb(r.error); else cb("");
  });
}

// 把当前 General 段里补上 tun-included-routes（保留原有内容，不丢别的行）
function patchTun(profile, cb) {
  var gen = section(profile, "General");
  var body = gen.replace(/^\[General\]\s*\n?/, "").replace(/\s+$/, "");
  var lines = body.split("\n");
  var found = -1;
  for (var i = 0; i < lines.length; i++) {
    if (/^\s*tun-included-routes\s*=/.test(lines[i])) { found = i; break; }
  }
  if (found >= 0) {
    var cur = lines[found].split("=")[1] || "";
    if (/(^|,)\s*10\.7\.0\.1\/32\s*(,|$)/.test(cur)) { cb(""); return; }
    lines[found] = lines[found].replace(/\s*$/, "") + ", 10.7.0.1/32";
  } else {
    lines.push("tun-included-routes = 10.7.0.1/32");
  }
  postSection("General", lines.join("\n"), cb);
}

function run() {
  var trigger = "";
  try { trigger = String($trigger || ""); } catch (e) {}
  var manual = (trigger === "button" || trigger === "intent");

  $httpAPI("GET", "/v1/profiles/current?sensitive=1", null, function (resp) {
    var profile = (resp && resp.profile) || "";
    if (!profile) { done4(bad(["读取配置失败"])); return; }
    var st = checkProfile(profile); __wgIps = st;

    // ---- 自动修复：缺 WireGuard 段 → 生成并写入 ----
    if (st.missingWg && manual) {
      var ka = gen(), kb = gen();
      var pubA = pubOf(ka), pubB = pubOf(kb);
      if (dh(ka, pubB) !== dh(kb, pubA)) { done4(bad(["密钥自检失败"])); return; }
      var ipA = "10.7.0.2", portA = "51821", portB = "51822";
      var mtu = "1280";
      postSection("WireGuard local-loop-a", buildSectionA(ka, pubB, ipA, portA, portB, mtu), function (e1) {
        if (e1) { done4(bad(["写入 a 段失败：" + e1])); return; }
        postSection("WireGuard local-loop-b", buildSectionB(kb, pubA, ipA, portA, portB, mtu), function (e2) {
          if (e2) { done4(bad(["写入 b 段失败：" + e2])); return; }
          done4({
            title: "𝓦𝓰𝓛𝓸𝓸𝓹𝓫𝓪𝓬𝓴 · 已生成",
            content: "😋 已写入新配置\nA 10.7.0.2 · B 10.7.0.1",
            style: "good", icon: "key.fill", "icon-color": "#0A84FF"
          });
        });
      });
      return;
    }

    // ---- 自动修复：缺 tun 路由 → 补上 ----
    if (st.missingTun && manual && !st.missingWg) {
      patchTun(profile, function (e) {
        if (e) { done4(bad(["补 tun 路由失败：" + e])); return; }
        var rest = st.fails.filter(function (f) { return f.indexOf("tun-included-routes") < 0; });
        if (rest.length === 0) done4(ok());
        else done4(bad(rest));
      });
      return;
    }

    if (st.fails.length === 0) { done4(ok()); return; }
    if (st.missingWg && !manual) {
      done4(bad(st.fails.concat(["点「刷新」自动生成并写入"])));
      return;
    }
    done4(bad(st.fails));
  });
}

if(__arg.indexOf("panel=wg")!==-1){ try { run(); } catch (e) { __wgCb({ title: "𝓦𝓰𝓛𝓸𝓸𝓹𝓫𝓪𝓬𝓴 · 异常", content: "😅 读取配置失败", style: "error" }); } } else { __wgCb(null); }

}

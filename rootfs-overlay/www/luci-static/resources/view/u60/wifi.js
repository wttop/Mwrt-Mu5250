'use strict';
'require view';
'require dom';
'require fs';
'require poll';
'require ui';
'require uqr';

var COUNTRIES = [
	[ 'US', 'US · 美国（支持 6 GHz 5925–7125 MHz @ 320 MHz）' ],
	[ 'HK', 'HK · 中国香港（支持 6 GHz U-NII-5 + 5 GHz 全信道）' ],
	[ 'JP', 'JP · 日本（支持 6 GHz 320 MHz + 2.4 GHz 1–13 信道）' ],
	[ 'TW', 'TW · 中国台湾（支持 6 GHz + 5 GHz 高功率）' ],
	[ 'SG', 'SG · 新加坡（支持 6 GHz + 标准功率）' ],
	[ 'DE', 'DE · 德国 / 欧盟（ETSI 6 GHz LPI）' ],
	[ 'GB', 'GB · 英国（支持 6 GHz 320 MHz）' ],
	[ 'AU', 'AU · 澳大利亚（支持 6 GHz 320 MHz）' ],
	[ 'CN', 'CN · 中国大陆（支持 2.4 GHz + 5 GHz，不开放 6 GHz）' ]
];

var CHANNELS_2G = [ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13 ];
var CHANNELS_5G = [
	[ 36,  '信道 36 (5180 MHz · 非 DFS · 支持 80/160 MHz)' ],
	[ 40,  '信道 40 (5200 MHz · 非 DFS)' ],
	[ 44,  '信道 44 (5220 MHz · 非 DFS)' ],
	[ 48,  '信道 48 (5240 MHz · 非 DFS)' ],
	[ 52,  '信道 52 (5260 MHz · DFS 雷达检测 60s)' ],
	[ 56,  '信道 56 (5280 MHz · DFS 雷达检测 60s)' ],
	[ 60,  '信道 60 (5300 MHz · DFS 雷达检测 60s)' ],
	[ 64,  '信道 64 (5320 MHz · DFS 雷达检测 60s)' ],
	[ 100, '信道 100 (5500 MHz · DFS 雷达检测 60s)' ],
	[ 104, '信道 104 (5520 MHz · DFS 雷达检测 60s)' ],
	[ 108, '信道 108 (5540 MHz · DFS 雷达检测 60s)' ],
	[ 112, '信道 112 (5560 MHz · DFS 雷达检测 60s)' ],
	[ 149, '信道 149 (5745 MHz · 高频非 DFS · 最高 80 MHz)' ],
	[ 153, '信道 153 (5765 MHz · 高频非 DFS · 最高 80 MHz)' ],
	[ 157, '信道 157 (5785 MHz · 高频非 DFS · 最高 80 MHz)' ],
	[ 161, '信道 161 (5805 MHz · 高频非 DFS · 最高 80 MHz)' ],
	[ 165, '信道 165 (5825 MHz · 高频非 DFS)' ]
];
var CHANNELS_6G = [
	[ 37,  '信道 37 (6135 MHz · PSC · 320 MHz 中心信道 31)' ],
	[ 5,   '信道 5 (5975 MHz · PSC)' ],
	[ 21,  '信道 21 (6055 MHz · PSC)' ],
	[ 53,  '信道 53 (6215 MHz · PSC)' ],
	[ 69,  '信道 69 (6295 MHz · PSC · 320 MHz 中心信道 63)' ],
	[ 85,  '信道 85 (6375 MHz · PSC)' ],
	[ 101, '信道 101 (6455 MHz · PSC · 320 MHz 中心信道 95)' ],
	[ 133, '信道 133 (6615 MHz · PSC · 320 MHz 中心信道 127)' ],
	[ 165, '信道 165 (6775 MHz · PSC · 320 MHz 中心信道 159)' ],
	[ 197, '信道 197 (6935 MHz · PSC · 320 MHz 中心信道 191)' ]
];

function toastInfo(msg) {
	try {
		var note = ui.addNotification(null, E('p', msg), 'info');
		window.setTimeout(function() {
			if (note && note.parentNode) note.parentNode.removeChild(note);
		}, 2400);
		return note;
	} catch (e) {
		return null;
	}
}

function makeQrPayload(r) {
	var enc = (r.encryption === 'none') ? 'nopass' : (r.encryption === 'sae' ? 'SAE' : 'WPA');
	var esc = function(s) { return String(s || '').replace(/([\\;,:"])/g, '\\$1'); };
	if (enc === 'nopass') return 'WIFI:T:nopass;S:' + esc(r.ssid) + ';;';
	return 'WIFI:T:' + enc + ';S:' + esc(r.ssid) + ';P:' + esc(r.key) + ';' + (r.hidden ? 'H:true;' : '') + ';';
}

function bandShortName(bandKey) {
	if (bandKey === '2g') return '2.4G';
	if (bandKey === '6g') return '6G';
	return '5G';
}

function fmtClientLiveBps(bps) {
	bps = Math.max(0, Number(bps || 0));
	if (bps >= 1e9) return (bps / 1e9).toFixed(2) + ' Gbps';
	if (bps >= 1e6) return (bps / 1e6).toFixed(bps >= 1e8 ? 0 : (bps >= 1e7 ? 1 : 2)) + ' Mbps';
	if (bps >= 1e3) return (bps / 1e3).toFixed(1) + ' Kbps';
	return Math.round(bps) + ' bps';
}

var gWifiClientRates = {
	monoMs: 0,
	byMac: {}
};

function updateWifiClientRatesRaw(raw) {
	if (typeof raw !== 'string' || !raw) return;
	var monoMs = 0;
	var curMap = {};
	raw.split('\n').forEach(function(ln) {
		var s = ln.trim();
		if (!s) return;
		var m = s.match(/^mono_ms\s+(\d+)/);
		if (m) {
			monoMs = Number(m[1]);
			return;
		}
		m = s.match(/^([0-9a-fA-F:]{17})\s+(\d+)\s+(\d+)/);
		if (m) {
			curMap[m[1].toLowerCase()] = {
				downBytes: Number(m[2]),
				upBytes: Number(m[3])
			};
		}
	});
	if (!(monoMs > 0)) return;
	var dtMs = gWifiClientRates.monoMs > 0 ? (monoMs - gWifiClientRates.monoMs) : 0;
	if (gWifiClientRates.monoMs > 0 && dtMs > 0 && dtMs < 500) return;
	var nextByMac = {};
	Object.keys(curMap).forEach(function(mac) {
		var cur = curMap[mac];
		var old = gWifiClientRates.byMac[mac];
		var downBps = 0, upBps = 0;
		if (old && dtMs >= 500 && dtMs <= 30000 &&
		    cur.downBytes >= old.downBytes && cur.upBytes >= old.upBytes) {
			downBps = ((cur.downBytes - old.downBytes) * 8000) / dtMs;
			upBps = ((cur.upBytes - old.upBytes) * 8000) / dtMs;
		}
		nextByMac[mac] = {
			downBytes: cur.downBytes,
			upBytes: cur.upBytes,
			downBps: downBps,
			upBps: upBps
		};
	});
	gWifiClientRates.monoMs = monoMs;
	gWifiClientRates.byMac = nextByMac;
}

function isWifiMloMode(wf) {
	var rep = (wf && wf.repeater) || {};
	var repOn = !!(rep.enabled && rep.ssid);
	return !!(wf && wf.mlo_supported && wf.mlo_enabled && !repOn);
}

function resolveWifiMloPair(wf, r2, r5, r6) {
	var e2 = !!(r2 && r2.enabled);
	var e5 = !!(r5 && r5.enabled);
	var e6 = !!(r6 && r6.enabled);
	var pp = (wf && wf.prefer_pair) || '2g_5g';
	if ((e5 && e6) || (!e2 && pp === '5g_6g')) return [ '5g', '6g' ];
	if ((e2 && e6) || (!e5 && pp === '2g_6g')) return [ '2g', '6g' ];
	return [ '2g', '5g' ];
}

function buildTxPowerSelect(selectId, rawTxpower) {
	var curTxp = Number(rawTxpower || 30);
	if (!Number.isFinite(curTxp) || curTxp < 8 || curTxp > 30)
		curTxp = 30;
	var txpOptions = [
		[ 14, '节能 (14 dBm)' ],
		[ 18, '标准 (18 dBm)' ],
		[ 21, '均衡 (21 dBm)' ],
		[ 24, '增强 (24 dBm)' ],
		[ 27, '强劲 (27 dBm)' ],
		[ 30, '高功率 (30 dBm)' ]
	];
	if (!txpOptions.some(function(o) { return o[0] === curTxp; })) {
		txpOptions.push([ curTxp, '自定义 (' + curTxp + ' dBm)' ]);
		txpOptions.sort(function(a, b) { return a[0] - b[0]; });
	}
	return E('select', {
		'id': selectId,
		'class': 'cbi-input-select',
		'style': 'width:100%;'
	}, txpOptions.map(function(tp) {
		return E('option', { 'value': String(tp[0]), 'selected': curTxp === tp[0] ? '' : null }, [ tp[1] ]);
	}));
}

function formatMloBadge(wf) {
	if (wf && wf.mlo_active) return { text: 'MLO 已生效', bg: '#10b981', fg: '#fff' };
	if (!wf || !wf.mlo_enabled) return { text: '独立双频模式', bg: 'rgba(148,163,184,0.25)', fg: 'inherit' };
	if (wf.applying) return { text: '正在同步双频射频…', bg: '#3b82f6', fg: '#fff' };
	return { text: '启动中…', bg: '#3b82f6', fg: '#fff' };
}

function formatBandBadge(bandKey, r, applying, idleSleeping) {
	if (idleSleeping && r.enabled) return { text: '省电休眠中', bg: '#f59e0b', fg: '#fff' };
	if (applying && r.enabled && !r.active) return { text: '正在启动…', bg: '#3b82f6', fg: '#fff' };
	if (applying && !r.enabled && r.active) return { text: '正在关闭…', bg: '#64748b', fg: '#fff' };
	if (r.active && r.live && r.live.hapd_state === 'DFS') {
		var left = r.live.dfs_cac_left_sec != null ? (' ' + r.live.dfs_cac_left_sec + 's') : '';
		return { text: 'DFS 雷达检测' + left, bg: '#f59e0b', fg: '#fff' };
	}
	if (r.active) {
		if (bandKey === '6g' && r.live && r.live.width_mhz)
			return { text: r.live.width_mhz + ' MHz 运行中', bg: '#10b981', fg: '#fff' };
		return { text: '已激活', bg: '#10b981', fg: '#fff' };
	}
	if (r.enabled) return { text: '启动中…', bg: '#3b82f6', fg: '#fff' };
	return { text: bandKey === '6g' ? '按需开启' : '已关闭', bg: 'rgba(148,163,184,0.25)', fg: 'inherit' };
}

function formatBandLiveText(r, applying, idleSleeping) {
	if (idleSleeping && r.enabled) return '无无线连接自动休眠中（点亮机身小屏幕或点击上方唤醒立即恢复）';
	if (r.active && r.live) {
		var linkTag = (r.live.mlo_link_id != null) ? (' (MLO Link ' + r.live.mlo_link_id + ')') : '';
		if (r.live.hapd_state === 'DFS') {
			return '接口 ' + r.live.iface + linkTag + ' · 信道 ' + r.live.channel + ' (' + r.live.width_mhz + ' MHz) · 法规雷达静默检测完成后自动广播';
		}
		return '运行中 · 接口 ' + r.live.iface + linkTag + ' · 信道 ' + r.live.channel + ' (' + r.live.freq_mhz + ' MHz / ' + r.live.width_mhz + ' MHz)' + (r.live.txpower_dbm ? ' · ' + r.live.txpower_dbm + ' dBm' : '');
	}
	if (applying) return r.enabled ? '正在后台重配 WCN7851 射频并拉起热点…' : '正在后台关闭该频段射频…';
	return r.enabled ? '等待射频接口就绪…' : '当前已关闭';
}

return view.extend({
	dirtyToggleUntil: 0,
	lastSavedCfgTs: 0,
	lastShownRollbackTs: 0,
	rootEl: null,
	latestWifi: null,
	renderedMloOn: null,
	renderedMloPair: '',

	syncFormInputsFromWifi: function(wf) {
		if (!wf || !wf.radios) return;
		var self = this;
		var liveMloOn = isWifiMloMode(wf);
		var r2 = wf.radios['2g'] || {}, r5 = wf.radios['5g'] || {}, r6 = wf.radios['6g'] || {};
		var livePair = liveMloOn ? resolveWifiMloPair(wf, r2, r5, r6).join('_') : '';
		if (this.rootEl && (this.renderedMloOn !== liveMloOn || (liveMloOn && this.renderedMloPair !== livePair))) {
			this.rebuildForm(wf);
			return;
		}
		var ccSel = document.getElementById('u60-wf-country');
		if (ccSel && wf.country_code) ccSel.value = wf.country_code;
		var idleSel = document.getElementById('u60-wf-idle-min');
		if (idleSel && wf.idle_off_min != null) idleSel.value = String(Number(wf.idle_off_min));

		if (liveMloOn) {
			var pair = resolveWifiMloPair(wf, r2, r5, r6);
			var primKey = pair.indexOf('5g') >= 0 ? '5g' : (pair.indexOf('6g') >= 0 ? '6g' : '2g');
			var primR = wf.radios[primKey] || r5;
			var msEl = document.getElementById('u60-wf-mlo-ssid');
			if (msEl && primR.ssid != null) msEl.value = primR.ssid;
			var mkEl = document.getElementById('u60-wf-mlo-key');
			if (mkEl && primR.key != null) mkEl.value = primR.key;
			var meEl = document.getElementById('u60-wf-mlo-enc');
			if (meEl && primR.encryption) meEl.value = (pair.indexOf('6g') >= 0 || primR.encryption === 'sae') ? 'sae' : 'sae-mixed';
			var mtEl = document.getElementById('u60-wf-mlo-txp');
			if (mtEl && primR.txpower != null) mtEl.value = String(primR.txpower);
		}

		[ '2g', '5g', '6g' ].forEach(function(b) {
			var r = wf.radios[b] || {};
			var cb = document.getElementById('u60-wf-en-' + b);
			if (cb) {
				cb.checked = !!r.enabled;
				self.syncPillStyle(b, !!r.enabled);
			}
			var sEl = document.getElementById('u60-wf-ssid-' + b);
			if (sEl && r.ssid != null) sEl.value = r.ssid;
			var kEl = document.getElementById('u60-wf-key-' + b);
			if (kEl && r.key != null) kEl.value = r.key;
			var eEl = document.getElementById('u60-wf-enc-' + b);
			if (eEl && r.encryption) eEl.value = r.encryption;
			var cEl = document.getElementById('u60-wf-ch-' + b);
			if (cEl && r.channel != null) cEl.value = String(r.channel);
			var bEl = document.getElementById('u60-wf-bw-' + b);
			if (bEl && r.htmode) bEl.value = r.htmode;
			var tEl = document.getElementById('u60-wf-txp-' + b);
			if (tEl && r.txpower != null) tEl.value = String(r.txpower);
		});
	},

	load: function() {
		return fs.exec('/usr/sbin/u60-wifi-mgr', [ 'status' ]).then(function(res) {
			try { return JSON.parse((res && res.stdout) || '{}'); }
			catch (e) { return {}; }
		});
	},

	buildClientsTable: function(clients) {
		clients = clients || [];
		var wrap = E('div', {}, [
			E('h3', { 'style': 'margin-top:0;padding:0;background:transparent;border:none;border-radius:0;box-shadow:none;' }, [ '当前已连接有线与无线终端 (' + clients.length + ' 台)' ])
		]);
		var cliTbl = E('table', { 'class': 'table' }, [
			E('tr', { 'class': 'tr table-titles' }, [
				E('th', { 'class': 'th' }, [ '主机名' ]),
				E('th', { 'class': 'th' }, [ 'IP 地址' ]),
				E('th', { 'class': 'th' }, [ 'MAC 地址' ]),
				E('th', { 'class': 'th' }, [ '连接方式' ]),
				E('th', { 'class': 'th' }, [ '信号强度' ]),
				E('th', { 'class': 'th' }, [ '协商速率' ]),
				E('th', { 'class': 'th' }, [ '实时速率 (下行 / 上行)' ])
			])
		]);
		if (clients.length === 0) {
			cliTbl.appendChild(E('tr', { 'class': 'tr' }, [
				E('td', { 'class': 'td', 'colspan': '7' }, [ '当前暂无已连接终端' ])
			]));
		} else {
			clients.forEach(function(c) {
				var sigStr = c.wired ? '有线直连' : (c.signal_dbm + ' dBm');
				var txR = Number(c.tx_mbps || 0);
				var rxR = Number(c.rx_mbps || 0);
				var bestR = txR > 0 ? txR : (rxR > 0 ? rxR : Number(c.rate_mbps || 0));
				var rateStr = c.wired
					? (c.rate_mbps >= 1000 ? ('USB ' + (c.rate_mbps / 1000) + ' Gbps') : ('USB ' + c.rate_mbps + ' Mbps'))
					: ((txR > 0 && rxR > 0) ? (txR + ' / ' + rxR + ' Mbps') : (bestR > 0 ? (bestR + ' Mbps') : '速率同步中'));
				var usbLbl = (c.band && c.band !== '有线') ? c.band : (c.usb_proto || 'USB-CDC-NCM');
				var macLc = String(c.mac || '').toLowerCase();
				var tracked = gWifiClientRates.byMac[macLc];
				var dBps = tracked ? tracked.downBps : Number(c.down_bps || 0);
				var uBps = tracked ? tracked.upBps : Number(c.up_bps || 0);
				cliTbl.appendChild(E('tr', { 'class': 'tr' }, [
					E('td', { 'class': 'td', 'style': 'font-weight:600;' }, [ c.hostname || (c.wired ? (usbLbl + ' 终端') : '无线终端') ]),
					E('td', { 'class': 'td' }, [ c.ip || '--' ]),
					E('td', { 'class': 'td', 'style': 'font-family:monospace;' }, [ c.mac || '--' ]),
					E('td', { 'class': 'td' }, [ (c.wired ? usbLbl : c.band) + ' (' + c.iface + ')' ]),
					E('td', { 'class': 'td' }, [ sigStr ]),
					E('td', { 'class': 'td' }, [ rateStr ]),
					E('td', { 'class': 'td', 'style': 'font-variant-numeric:tabular-nums;white-space:nowrap;' }, [
						E('span', { 'style': 'color:' + (dBps >= 1000 ? '#10b981' : 'inherit') + ';font-weight:600;' }, [ '↓ ' + fmtClientLiveBps(dBps) ]),
						E('span', { 'style': 'opacity:0.45;margin:0 6px;' }, [ '·' ]),
						E('span', { 'style': 'color:' + (uBps >= 1000 ? '#3b82f6' : 'inherit') + ';font-weight:600;' }, [ '↑ ' + fmtClientLiveBps(uBps) ])
					])
				]));
			});
		}
		wrap.appendChild(cliTbl);
		return wrap;
	},

	syncPillStyle: function(bandKey, en) {
		var pill = document.getElementById('u60-wf-pill-' + bandKey);
		var txt  = document.getElementById('u60-wf-en-txt-' + bandKey);
		var sName = bandShortName(bandKey);
		if (pill) {
			pill.style.border = '1px solid ' + (en ? 'rgba(16,185,129,0.55)' : 'rgba(148,163,184,0.35)');
			pill.style.background = en ? 'rgba(16,185,129,0.12)' : 'rgba(148,163,184,0.10)';
		}
		if (txt) {
			txt.textContent = en ? ('已启用 ' + sName + ' (点击关闭)') : ('启用 ' + sName + ' 频段');
		}
	},

	refreshLiveUi: function(wf) {
		if (!wf || !wf.radios) return;
		this.latestWifi = wf;
		var self = this;
		var rbTs = Number(wf.rolled_back_ts || 0);
		if (rbTs > 0 && rbTs > this.lastShownRollbackTs) {
			if (this.lastShownRollbackTs > 0 || this.lastSavedCfgTs > 0) {
				ui.addNotification(null, E('p', wf.warning || '无线参数未能启动热点，已自动回退到上一份可用配置'), 'warning');
				this.syncFormInputsFromWifi(wf);
			}
			this.lastShownRollbackTs = rbTs;
			this.dirtyToggleUntil = 0;
			this.lastSavedCfgTs = Number(wf._cfg_ts || 0);
		}
		var wfCfgTs = Number(wf._cfg_ts || 0);
		var isStaleSnap = (this.lastSavedCfgTs > 0 && wfCfgTs > 0 && wfCfgTs < this.lastSavedCfgTs) ||
			(Date.now() <= this.dirtyToggleUntil);
		var ae = document.activeElement;
		var isEditingWf = !!(ae && ae.id && ae.id.indexOf('u60-wf-') === 0);

		var liveMloOn = isWifiMloMode(wf);
		var r2 = wf.radios['2g'] || {}, r5 = wf.radios['5g'] || {}, r6 = wf.radios['6g'] || {};
		var livePair = liveMloOn ? resolveWifiMloPair(wf, r2, r5, r6).join('_') : '';
		if (!isStaleSnap && !isEditingWf && this.rootEl &&
			(this.renderedMloOn !== liveMloOn || (liveMloOn && this.renderedMloPair !== livePair))) {
			this.rebuildForm(wf);
			return;
		}

		var applying = !!wf.applying;
		var idleSleeping = !!wf.idle_sleeping;
		this.idleSleeping = idleSleeping;
		var canSyncChecks = !isStaleSnap;

		var mloBadge = document.getElementById('u60-wf-mlo-badge');
		if (mloBadge) {
			var mb = formatMloBadge(wf);
			mloBadge.textContent = mb.text;
			mloBadge.style.background = mb.bg;
			mloBadge.style.color = mb.fg;
		}
		var mloCb = document.getElementById('u60-wf-mlo');
		if (mloCb && canSyncChecks && !mloCb.disabled) {
			mloCb.checked = !!wf.mlo_enabled;
		}

		var idleMin = (wf.idle_off_min != null) ? Number(wf.idle_off_min) : 10;
		var idleCard = document.getElementById('u60-wf-idle-card');
		var idleTitle = document.getElementById('u60-wf-idle-title');
		var wakeBtn = document.getElementById('u60-wf-wake-btn');
		var idleSel = document.getElementById('u60-wf-idle-min');
		if (idleCard) {
			idleCard.style.border = '1px solid ' + (idleSleeping ? 'rgba(245,158,11,0.55)' : 'rgba(148,163,184,0.22)');
		}
		if (idleTitle) {
			idleTitle.textContent = idleSleeping
				? '空闲休眠中：无线热点已暂停广播（点亮机身屏幕或点击右侧按钮即可唤醒）'
				: ('空闲自动休眠：' + (idleMin > 0 ? ('已启用（' + idleMin + ' 分钟无无线终端接入自动休眠）') : '已关闭（保持常开）'));
		}
		if (wakeBtn) {
			wakeBtn.style.display = idleSleeping ? '' : 'none';
			if (!idleSleeping) wakeBtn.disabled = false;
		}
		if (idleSel && canSyncChecks && document.activeElement !== idleSel && wf.idle_off_min != null) {
			idleSel.value = String(idleMin);
		}

		var activeSet = liveMloOn ? resolveWifiMloPair(wf, r2, r5, r6) : [ '2g', '5g', '6g' ];
		[ '2g', '5g', '6g' ].forEach(function(b) {
			if (liveMloOn && activeSet.indexOf(b) < 0) return;
			var r = wf.radios[b] || {};
			var card  = document.getElementById('u60-wf-card-' + b);
			var badge = document.getElementById('u60-wf-badge-' + b);
			var live  = document.getElementById('u60-wf-live-' + b);
			var cb    = document.getElementById('u60-wf-en-' + b);
			var bInfo = formatBandBadge(b, r, applying, idleSleeping);

			if (card) card.style.border = '1px solid ' + (r.active ? 'rgba(16,185,129,0.35)' : 'rgba(148,163,184,0.22)');
			if (badge) {
				badge.textContent = bInfo.text;
				badge.style.background = bInfo.bg;
				badge.style.color = bInfo.fg;
			}
			if (live) live.textContent = formatBandLiveText(r, applying, idleSleeping);
			if (cb && canSyncChecks && !cb.disabled) {
				cb.checked = !!r.enabled;
				self.syncPillStyle(b, !!r.enabled);
			}
		});

		var ccLbl = document.getElementById('u60-wf-cc-lbl');
		if (ccLbl) {
			ccLbl.textContent = '国家/地区代码 (当前生效: ' + (wf.live_reg_country || wf.country_code || 'US') + ')';
		}

		var primaryRadio = r5.enabled ? r5 : (r6.enabled ? r6 : r2);
		var qrBox = document.getElementById('u60-wf-qr-box');
		var qrSsid = document.getElementById('u60-wf-qr-ssid');
		if (canSyncChecks && !isEditingWf && qrBox && primaryRadio && primaryRadio.ssid) {
			try {
				qrBox.innerHTML = uqr.renderSVG(makeQrPayload(primaryRadio), { pixelSize: 4, whiteColor: '#ffffff', blackColor: '#0f172a' });
			} catch (e) {}
		}
		if (canSyncChecks && !isEditingWf && qrSsid) qrSsid.textContent = 'SSID: ' + ((primaryRadio && primaryRadio.ssid) || '');

		var cliSec = document.getElementById('u60-wf-clients-sec');
		if (cliSec) dom.content(cliSec, this.buildClientsTable(wf.clients || []));
	},

	buildChSelect: function(bandKey, r, chOptions, mloOn, mloPair) {
		return E('select', {
			'id': 'u60-wf-ch-' + bandKey,
			'class': 'cbi-input-select',
			'style': 'width:100%;',
			'change': function(ev) {
				if (bandKey === '5g') {
					var chNum = Number(ev.target.value);
					var ccSel = document.getElementById('u60-wf-country');
					if (ccSel && ccSel.value === 'CN' && chNum >= 100 && chNum <= 144) {
						ev.target.value = '36';
						toastInfo('中国大陆 (CN) 法规未开放 5 GHz 100–144 信道，已自动切至 36 信道。');
						chNum = 36;
					}
					var bwSel = document.getElementById('u60-wf-bw-5g');
					if (bwSel && chNum >= 149 && (bwSel.value === 'EHT160' || bwSel.value === 'HE160')) {
						bwSel.value = 'EHT80';
						toastInfo('149 及以上高频信道不支持 160 MHz 连续频宽，已自动切为 80 MHz (EHT80)。');
					}
					if (mloOn && mloPair && mloPair.indexOf('6g') >= 0 && chNum > 48) {
						ev.target.value = '36';
						toastInfo('5 GHz + 6 GHz 并发模式下 5 GHz 需固定在低频段信道 (36–48)，已自动切至 36 信道。');
					}
				}
			}
		}, chOptions.map(function(ch) {
			var val = Array.isArray(ch) ? ch[0] : ch;
			var lbl = Array.isArray(ch) ? ch[1] : ('信道 ' + ch);
			return E('option', { 'value': String(val), 'selected': Number(r.channel) === Number(val) ? '' : null }, [ lbl ]);
		}));
	},

	buildBwSelect: function(bandKey, r, bwOptions) {
		return E('select', {
			'id': 'u60-wf-bw-' + bandKey,
			'class': 'cbi-input-select',
			'style': 'width:100%;',
			'change': function(ev) {
				if (bandKey === '5g' && (ev.target.value === 'EHT160' || ev.target.value === 'HE160')) {
					var chSel = document.getElementById('u60-wf-ch-5g');
					if (chSel && Number(chSel.value) >= 132) {
						chSel.value = '36';
						toastInfo('5 GHz 160 MHz 连续频宽需使用 36–64 或 100–128 信道段，已自动切至 36 信道。');
					}
				}
			}
		}, bwOptions.map(function(bw) {
			return E('option', { 'value': bw[0], 'selected': r.htmode === bw[0] ? '' : null }, [ bw[1] ]);
		}));
	},

	buildBandCard: function(bandKey, title, r, chOptions, bwOptions, encOptions, repOn, applying, idleSleeping, mloCtx) {
		var self = this;
		var is6g = (bandKey === '6g');
		var sName = bandShortName(bandKey);

		if (mloCtx && mloCtx.mloOn) {
			var inPair = mloCtx.pair.indexOf(bandKey) >= 0;
			var pairLabel = mloCtx.pairLabel;
			if (!inPair) {
				return E('div', {
					'id': 'u60-wf-card-' + bandKey,
					'class': 'cbi-section',
					'style': 'padding:16px 18px;border-radius:12px;opacity:0.86;border:1px solid rgba(148,163,184,0.22);'
				}, [
					E('div', { 'style': 'display:flex;justify-content:space-between;align-items:center;flex-wrap:wrap;gap:10px;' }, [
						E('div', { 'style': 'display:flex;flex-direction:column;gap:4px;' }, [
							E('div', { 'style': 'display:flex;align-items:center;gap:10px;flex-wrap:wrap;' }, [
								E('h3', { 'style': 'margin:0;padding:0;background:transparent;border:none;border-radius:0;box-shadow:none;' }, [ title ]),
								E('span', {
									'id': 'u60-wf-badge-' + bandKey,
									'style': 'padding:2px 9px;border-radius:999px;font-size:12px;font-weight:700;background:rgba(148,163,184,0.25);color:inherit;'
								}, [ '未参与聚合' ])
							]),
							E('div', { 'id': 'u60-wf-live-' + bandKey, 'style': 'font-size:12px;opacity:0.78;' }, [
								'当前双路射频已分配至 ' + pairLabel + ' MLO 双频聚合；如需单独启用或配置 ' + sName + ' 频段，请先在上方关闭 MLO。'
							])
						]),
						E('span', {
							'style': 'display:inline-flex;align-items:center;gap:6px;font-size:12px;font-weight:700;cursor:pointer;user-select:none;padding:6px 14px;border-radius:999px;border:1px solid rgba(148,163,184,0.35);background:rgba(148,163,184,0.10);',
							'click': function() {
								toastInfo('当前双路射频已用于 ' + pairLabel + ' MLO 聚合；如需切换至 ' + sName + ' 请先关闭上方 MLO 双频聚合。');
							}
						}, [ '需先关闭 MLO' ])
					])
				]);
			}

			var mbInfo = formatBandBadge(bandKey, r, applying, idleSleeping);
			var mliveTxt = formatBandLiveText(r, applying, idleSleeping);
			var isPrim = (bandKey === mloCtx.primKey);
			return E('div', {
				'id': 'u60-wf-card-' + bandKey,
				'class': 'cbi-section',
				'style': 'padding:18px;border-radius:12px;border:1px solid ' + (r.active ? 'rgba(16,185,129,0.35)' : 'rgba(148,163,184,0.22)') + ';'
			}, [
				E('div', { 'style': 'display:flex;justify-content:space-between;align-items:center;flex-wrap:wrap;gap:10px;margin-bottom:14px;' }, [
					E('div', { 'style': 'display:flex;align-items:center;gap:10px;flex-wrap:wrap;' }, [
						E('h3', { 'style': 'margin:0;padding:0;background:transparent;border:none;border-radius:0;box-shadow:none;' }, [ title ]),
						E('span', {
							'style': 'padding:2px 9px;border-radius:999px;font-size:12px;font-weight:700;background:rgba(79,70,229,0.14);color:#4f46e5;border:1px solid rgba(79,70,229,0.32);'
						}, [ isPrim ? 'MLO 主链' : 'MLO 辅链' ]),
						E('span', {
							'id': 'u60-wf-badge-' + bandKey,
							'style': 'padding:2px 9px;border-radius:999px;font-size:12px;font-weight:700;background:' + mbInfo.bg + ';color:' + mbInfo.fg + ';'
						}, [ mbInfo.text ]),
						E('span', { 'id': 'u60-wf-live-' + bandKey, 'style': 'font-size:12px;opacity:0.78;' }, [ mliveTxt ])
					]),
					E('span', {
						'style': 'display:inline-flex;align-items:center;gap:6px;font-size:12px;font-weight:700;cursor:pointer;user-select:none;padding:6px 14px;border-radius:999px;border:1px solid rgba(16,185,129,0.55);background:rgba(16,185,129,0.12);',
						'click': function() {
							toastInfo('MLO 双频聚合开启期间，' + pairLabel + ' 频段联动常开且不可单独关闭；如需单独控制某个频段，请先关闭上方 MLO。');
						}
					}, [ '聚合常开 · 锁定' ])
				]),
				E('div', { 'style': 'display:grid;grid-template-columns:repeat(auto-fit, minmax(220px, 1fr));gap:12px;' }, [
					E('div', {}, [
						E('label', { 'style': 'display:block;font-size:12px;margin-bottom:4px;font-weight:600;' }, [ '工作信道' ]),
						this.buildChSelect(bandKey, r, chOptions, true, mloCtx.pair)
					]),
					E('div', {}, [
						E('label', { 'style': 'display:block;font-size:12px;margin-bottom:4px;font-weight:600;' }, [ '频宽模式 (Wi-Fi 7 EHT)' ]),
						this.buildBwSelect(bandKey, r, bwOptions)
					])
				])
			]);
		}

		var bInfo = formatBandBadge(bandKey, r, applying, idleSleeping);
		var liveTxt = formatBandLiveText(r, applying, idleSleeping);

		return E('div', {
			'id': 'u60-wf-card-' + bandKey,
			'class': 'cbi-section',
			'style': 'padding:18px;border-radius:12px;border:1px solid ' + (r.active ? 'rgba(16,185,129,0.35)' : 'rgba(148,163,184,0.22)') + ';'
		}, [
			E('div', { 'style': 'display:flex;justify-content:space-between;align-items:center;flex-wrap:wrap;gap:10px;margin-bottom:14px;' }, [
				E('div', { 'style': 'display:flex;align-items:center;gap:10px;flex-wrap:wrap;' }, [
					E('h3', { 'style': 'margin:0;padding:0;background:transparent;border:none;border-radius:0;box-shadow:none;' }, [ title ]),
					E('span', {
						'id': 'u60-wf-badge-' + bandKey,
						'style': 'padding:2px 9px;border-radius:999px;font-size:12px;font-weight:700;background:' + bInfo.bg + ';color:' + bInfo.fg + ';'
					}, [ bInfo.text ]),
					E('span', { 'id': 'u60-wf-live-' + bandKey, 'style': 'font-size:12px;opacity:0.78;' }, [ liveTxt ])
				]),
				E('label', {
					'id': 'u60-wf-pill-' + bandKey,
					'style': 'display:inline-flex;align-items:center;gap:8px;font-weight:700;cursor:pointer;user-select:none;padding:6px 14px;border-radius:999px;border:1px solid ' + (r.enabled ? 'rgba(16,185,129,0.55)' : 'rgba(148,163,184,0.35)') + ';background:' + (r.enabled ? 'rgba(16,185,129,0.12)' : 'rgba(148,163,184,0.10)') + ';'
				}, [
					E('input', {
						'type': 'checkbox',
						'id': 'u60-wf-en-' + bandKey,
						'style': 'width:16px;height:16px;min-height:0;margin:0;padding:0;position:static;top:auto;right:auto;',
						'checked': r.enabled ? '' : null,
						'change': function(ev) {
							var cb = ev.target;
							var en = cb.checked;
							self.dirtyToggleUntil = Date.now() + 3500;
							if (repOn && en) {
								[ '2g', '5g', '6g' ].forEach(function(ob) {
									if (ob !== bandKey) {
										var ocb = document.getElementById('u60-wf-en-' + ob);
										if (ocb) ocb.checked = false;
										self.syncPillStyle(ob, false);
									}
								});
							} else if (en) {
								var e2 = document.getElementById('u60-wf-en-2g').checked;
								var e5 = document.getElementById('u60-wf-en-5g').checked;
								var e6 = document.getElementById('u60-wf-en-6g').checked;
								if (e2 && e5 && e6) {
									var drop = (bandKey === '6g') ? '5g' : '6g';
									var dcb = document.getElementById('u60-wf-en-' + drop);
									if (dcb) dcb.checked = false;
									self.syncPillStyle(drop, false);
								}
							}
							if (bandKey === '6g' && en) {
								var ccSel = document.getElementById('u60-wf-country');
								if (ccSel && ccSel.value === 'CN') ccSel.value = 'US';
							}
							self.syncPillStyle(bandKey, en);
							cb.disabled = true;
							var bLabel = title.split(' ')[0] + ' GHz';
							return fs.exec('/usr/sbin/u60-wifi-mgr', [ 'toggle', bandKey, en ? '1' : '0', '--bg' ]).then(function(res) {
								var j = {};
								try { j = JSON.parse((res && res.stdout) || '{}'); } catch (e) {}
								if (j && j.ok) {
									self.lastSavedCfgTs = Number(j._cfg_ts || self.lastSavedCfgTs || 0);
									self.dirtyToggleUntil = Date.now() + 6000;
									self.refreshLiveUi(j);
									toastInfo(bLabel + ' 频段已设为' + (en ? '开启' : '关闭') + '，正在后台同步射频…');
								} else {
									cb.checked = !en;
									self.syncPillStyle(bandKey, !en);
									ui.addNotification(null, E('p', '切换失败：' + ((j && j.error) || (res && res.stdout) || '')), 'warning');
								}
							}).catch(function(err) {
								cb.checked = !en;
								self.syncPillStyle(bandKey, !en);
								ui.addNotification(null, E('p', '切换请求异常：' + (err && err.message ? err.message : err)), 'warning');
							}).finally(function() {
								cb.disabled = false;
							});
						}
					}),
					E('span', { 'id': 'u60-wf-en-txt-' + bandKey }, [ r.enabled ? ('已启用 ' + sName + ' (点击关闭)') : ('启用 ' + sName + ' 频段') ])
				])
			]),
			E('div', { 'style': 'display:grid;grid-template-columns:repeat(auto-fit, minmax(185px, 1fr));gap:12px;' }, [
				E('div', {}, [
					E('label', { 'style': 'display:block;font-size:12px;margin-bottom:4px;font-weight:600;' }, [ 'Wi-Fi 名称 (SSID)' ]),
					E('input', { 'id': 'u60-wf-ssid-' + bandKey, 'type': 'text', 'class': 'cbi-input-text', 'style': 'width:100%;', 'value': r.ssid || '' })
				]),
				E('div', {}, [
					E('label', { 'style': 'display:block;font-size:12px;margin-bottom:4px;font-weight:600;' }, [ '无线密码 (8–63 UTF-8 字节)' ]),
					E('input', { 'id': 'u60-wf-key-' + bandKey, 'type': 'text', 'class': 'cbi-input-text', 'style': 'width:100%;font-family:monospace;', 'value': r.key || '' })
				]),
				E('div', {}, [
					E('label', { 'style': 'display:block;font-size:12px;margin-bottom:4px;font-weight:600;' }, [ '加密方式' ]),
					E('select', { 'id': 'u60-wf-enc-' + bandKey, 'class': 'cbi-input-select', 'style': 'width:100%;', 'disabled': is6g ? '' : null },
						encOptions.map(function(o) {
							return E('option', { 'value': o[0], 'selected': r.encryption === o[0] ? '' : null }, [ o[1] ]);
						})
					)
				]),
				E('div', {}, [
					E('label', { 'style': 'display:block;font-size:12px;margin-bottom:4px;font-weight:600;' }, [ '工作信道' ]),
					this.buildChSelect(bandKey, r, chOptions, false, null)
				]),
				E('div', {}, [
					E('label', { 'style': 'display:block;font-size:12px;margin-bottom:4px;font-weight:600;' }, [ '频宽模式 (Wi-Fi 7 EHT)' ]),
					this.buildBwSelect(bandKey, r, bwOptions)
				]),
				E('div', {}, [
					E('label', { 'style': 'display:block;font-size:12px;margin-bottom:4px;font-weight:600;' }, [ '发射功率档位' ]),
					buildTxPowerSelect('u60-wf-txp-' + bandKey, r.txpower)
				])
			])
		]);
	},

	rebuildForm: function(wf) {
		if (!this.rootEl) return;
		var self = this;
		this.latestWifi = wf || {};
		var r2 = (wf.radios && wf.radios['2g']) || {};
		var r5 = (wf.radios && wf.radios['5g']) || {};
		var r6 = (wf.radios && wf.radios['6g']) || {};
		var origRadios = { '2g': r2, '5g': r5, '6g': r6 };
		var clients = wf.clients || [];
		var applying = !!wf.applying;
		var rep = (wf && wf.repeater) || {};
		var repOn = !!(rep.enabled && rep.ssid);
		var mloOn = isWifiMloMode(wf);
		var mloPair = mloOn ? resolveWifiMloPair(wf, r2, r5, r6) : [];
		var primKey = mloOn
			? (mloPair.indexOf('5g') >= 0 ? '5g' : (mloPair.indexOf('6g') >= 0 ? '6g' : '2g'))
			: (r5.enabled ? '5g' : (r6.enabled ? '6g' : '2g'));
		var primaryRadio = origRadios[primKey] || r5;
		var pairLabel = mloOn ? mloPair.map(bandShortName).join(' + ') : '';

		this.renderedMloOn = mloOn;
		this.renderedMloPair = mloPair.join('_');

		var qrSvgHtml = '';
		try {
			qrSvgHtml = uqr.renderSVG(makeQrPayload(primaryRadio), { pixelSize: 4, whiteColor: '#ffffff', blackColor: '#0f172a' });
		} catch (e) {}

		var qrBox = E('div', { 'id': 'u60-wf-qr-box', 'style': 'padding:8px;background:#fff;border-radius:10px;line-height:0;box-shadow:0 2px 8px rgba(0,0,0,0.08);' });
		if (qrSvgHtml) qrBox.innerHTML = qrSvgHtml;

		var updateLiveQrFromMloInputs = function() {
			var sIn = document.getElementById('u60-wf-mlo-ssid');
			var kIn = document.getElementById('u60-wf-mlo-key');
			var eIn = document.getElementById('u60-wf-mlo-enc');
			if (!sIn || !qrBox) return;
			var snap = {
				ssid: sIn.value.trim() || primaryRadio.ssid || '',
				key: kIn ? kIn.value : (primaryRadio.key || ''),
				encryption: eIn ? eIn.value : (primaryRadio.encryption || 'sae-mixed')
			};
			try {
				qrBox.innerHTML = uqr.renderSVG(makeQrPayload(snap), { pixelSize: 4, whiteColor: '#ffffff', blackColor: '#0f172a' });
			} catch (e) {}
			var qLbl = document.getElementById('u60-wf-qr-ssid');
			if (qLbl) qLbl.textContent = 'SSID: ' + snap.ssid;
		};

		var ccCode = wf.country_code || 'US';
		var countryList = COUNTRIES.slice();
		if (!countryList.some(function(c) { return c[0] === ccCode; })) {
			countryList.push([ ccCode, ccCode ]);
		}
		var buildCountrySelect = function() {
			return E('select', {
				'id': 'u60-wf-country',
				'class': 'cbi-input-select',
				'style': 'width:100%;',
				'change': function(ev) {
					if (mloOn && mloPair.indexOf('6g') >= 0 && ev.target.value === 'CN') {
						ev.target.value = 'US';
						toastInfo('当前 MLO 聚合包含 6 GHz 频段，中国大陆 (CN) 法规未开放 6 GHz，已保持 US。');
						return;
					}
					if (ev.target.value === 'CN') {
						var ch5Sel = document.getElementById('u60-wf-ch-5g');
						if (ch5Sel && Number(ch5Sel.value) >= 100 && Number(ch5Sel.value) <= 144) {
							ch5Sel.value = '36';
							toastInfo('中国大陆 (CN) 法规未开放 5 GHz 100–144 信道，已自动切至 36 信道。');
						}
					}
				}
			}, countryList.map(function(c) {
				return E('option', { 'value': c[0], 'selected': ccCode === c[0] ? '' : null }, [ c[1] ]);
			}));
		};

		var mloB = formatMloBadge(wf);
		var topLeftItems = [
			E('div', { 'style': 'display:flex;align-items:center;gap:8px;flex-wrap:wrap;' }, [
				E('span', { 'style': 'padding:3px 10px;border-radius:999px;background:#4f46e5;color:#fff;font-size:12px;font-weight:700;' }, [
					'Qualcomm FastConnect 7800 (WCN7851)'
				]),
				E('span', {
					'style': 'padding:3px 10px;border-radius:999px;font-size:12px;font-weight:700;background:' + (wf.hw_6g_320mhz_supported ? '#10b981' : '#f59e0b') + ';color:#fff;'
				}, [ wf.hw_6g_320mhz_supported ? '支持 6 GHz · 320 MHz EHT' : '6 GHz 未就绪' ])
			])
		];

		if (wf.mlo_supported) {
			topLeftItems.push(E('div', {
				'style': 'padding:12px 14px;border-radius:10px;display:flex;justify-content:space-between;align-items:center;flex-wrap:wrap;gap:12px;border:1px solid ' + (mloOn ? 'rgba(79,70,229,0.42)' : 'rgba(148,163,184,0.28)') + ';background:' + (mloOn ? 'rgba(79,70,229,0.06)' : 'rgba(148,163,184,0.06)') + ';'
			}, [
				E('div', { 'style': 'flex:1;min-width:220px;' }, [
					E('div', { 'style': 'display:flex;align-items:center;gap:8px;flex-wrap:wrap;' }, [
						E('b', { 'style': 'font-size:14px;' }, [ 'Wi-Fi 7 MLO 双频聚合' ]),
						E('span', {
							'id': 'u60-wf-mlo-badge',
							'style': 'padding:2px 9px;border-radius:999px;font-size:12px;font-weight:700;background:' + mloB.bg + ';color:' + mloB.fg + ';'
						}, [ mloB.text ])
					]),
					E('div', { 'style': 'font-size:12px;opacity:0.8;margin-top:4px;' }, [
						mloOn
							? ('已合并管理公共无线参数（名称、密码、加密方式、国家码、发射功率），' + pairLabel + ' 频段联动常开')
							: '开启后自动合并双频名称、密码与发射功率，聚合双频射频链路（兼容旧设备 WPA2/WPA3 接入）'
					])
				]),
				E('label', {
					'style': 'display:inline-flex;align-items:center;gap:8px;font-weight:700;cursor:pointer;user-select:none;padding:6px 14px;border-radius:999px;border:1px solid ' + (wf.mlo_enabled ? 'rgba(16,185,129,0.55)' : 'rgba(148,163,184,0.38)') + ';background:' + (wf.mlo_enabled ? 'rgba(16,185,129,0.12)' : 'rgba(148,163,184,0.10)') + ';'
				}, [
					E('input', {
						'type': 'checkbox',
						'id': 'u60-wf-mlo',
						'style': 'width:16px;height:16px;min-height:0;margin:0;padding:0;position:static;',
						'checked': wf.mlo_enabled ? '' : null,
						'change': function(ev) {
							var cb = ev.target;
							var en = cb.checked;
							var curWf = self.latestWifi || wf || {};
							var curRep = (curWf && curWf.repeater) || {};
							if (en && curRep.enabled && curRep.ssid) {
								cb.checked = false;
								ui.addNotification(null, E('p', '无线中继开启期间仅支持单频热点，请先关闭无线中继后再开启 MLO。'), 'warning');
								return;
							}
							self.dirtyToggleUntil = Date.now() + 5000;
							cb.disabled = true;
							return fs.exec('/usr/sbin/u60-wifi-mgr', [ 'mlo-toggle', en ? '1' : '0', '--bg' ]).then(function(res) {
								var j = {};
								try { j = JSON.parse((res && res.stdout) || '{}'); } catch (e) {}
								if (j && j.ok) {
									self.lastSavedCfgTs = Number(j._cfg_ts || self.lastSavedCfgTs || 0);
									self.dirtyToggleUntil = Date.now() + 6000;
									self.rebuildForm(j);
									toastInfo(en ? 'Wi-Fi 7 MLO 双频聚合已开启，已切换为统一聚合设置' : '已关闭 MLO 双频聚合，恢复独立双频设置');
								} else {
									cb.checked = !en;
									ui.addNotification(null, E('p', '切换 MLO 失败：' + ((j && j.error) || (res && res.stdout) || '')), 'warning');
								}
							}).catch(function(err) {
								cb.checked = !en;
								ui.addNotification(null, E('p', '切换 MLO 请求异常：' + (err && err.message ? err.message : err)), 'warning');
							}).finally(function() {
								cb.disabled = false;
							});
						}
					}),
					E('span', {}, [ wf.mlo_enabled ? '已开启 MLO (点击关闭)' : '开启 MLO 双频聚合' ])
				])
			]));
		}

		if (mloOn) {
			var has6g = mloPair.indexOf('6g') >= 0;
			var curMloEnc = (has6g || primaryRadio.encryption === 'sae') ? 'sae' : 'sae-mixed';
			var mloEncOpts = has6g
				? [ [ 'sae', 'WPA3-SAE + PMF（含 6 GHz 强制加密）' ] ]
				: [ [ 'sae-mixed', 'WPA2-PSK / WPA3-SAE 混合（推荐，兼容旧终端）' ], [ 'sae', '仅 WPA3-SAE (Wi-Fi 7 纯净模式)' ] ];
			topLeftItems.push(E('div', {
				'style': 'display:grid;grid-template-columns:repeat(auto-fit, minmax(195px, 1fr));gap:12px;margin-top:4px;'
			}, [
				E('div', {}, [
					E('label', { 'style': 'display:block;font-size:12px;margin-bottom:4px;font-weight:700;' }, [ 'Wi-Fi 名称 (MLO 统一 SSID)' ]),
					E('input', {
						'id': 'u60-wf-mlo-ssid',
						'type': 'text',
						'class': 'cbi-input-text',
						'style': 'width:100%;',
						'value': primaryRadio.ssid || '',
						'input': updateLiveQrFromMloInputs
					})
				]),
				E('div', {}, [
					E('label', { 'style': 'display:block;font-size:12px;margin-bottom:4px;font-weight:700;' }, [ '无线密码 (8–63 UTF-8 字节)' ]),
					E('input', {
						'id': 'u60-wf-mlo-key',
						'type': 'text',
						'class': 'cbi-input-text',
						'style': 'width:100%;font-family:monospace;',
						'value': primaryRadio.key || '',
						'input': updateLiveQrFromMloInputs
					})
				]),
				E('div', {}, [
					E('label', { 'style': 'display:block;font-size:12px;margin-bottom:4px;font-weight:700;' }, [ '加密方式' ]),
					E('select', {
						'id': 'u60-wf-mlo-enc',
						'class': 'cbi-input-select',
						'style': 'width:100%;',
						'disabled': has6g ? '' : null,
						'change': updateLiveQrFromMloInputs
					}, mloEncOpts.map(function(o) {
						return E('option', { 'value': o[0], 'selected': curMloEnc === o[0] ? '' : null }, [ o[1] ]);
					}))
				]),
				E('div', {}, [
					E('label', { 'id': 'u60-wf-cc-lbl', 'style': 'display:block;font-size:12px;margin-bottom:4px;font-weight:700;' }, [
						'国家/地区代码 (当前生效: ' + (wf.live_reg_country || wf.country_code || 'US') + ')'
					]),
					buildCountrySelect()
				]),
				E('div', {}, [
					E('label', { 'style': 'display:block;font-size:12px;margin-bottom:4px;font-weight:700;' }, [ '统一无线发射功率' ]),
					buildTxPowerSelect('u60-wf-mlo-txp', primaryRadio.txpower)
				])
			]));
		} else {
			topLeftItems.push(E('div', { 'style': 'font-size:13px;opacity:0.8;' }, [
				'支持双路 2×2 DBS/SBS 并发运行：可选 ',
				E('b', {}, [ '2.4 GHz + 5 GHz' ]), '、',
				E('b', {}, [ '2.4 GHz + 6 GHz (160 MHz + RNR)' ]), '、',
				E('b', {}, [ '5 GHz + 6 GHz (160 MHz + RNR)' ]),
				'，或单独启用 6 GHz 运行 ', E('b', {}, [ '320 MHz' ]), ' 频宽；无线中继开启期间本机热点以单频段运行。'
			]));
			topLeftItems.push(E('div', { 'style': 'max-width:460px;margin-top:4px;' }, [
				E('label', { 'id': 'u60-wf-cc-lbl', 'style': 'display:block;font-size:12px;margin-bottom:4px;font-weight:700;' }, [
					'国家/地区代码 (当前生效: ' + (wf.live_reg_country || wf.country_code || 'US') + ')'
				]),
				buildCountrySelect()
			]));
		}

		var nodes = [
			E('h2', {}, [ 'Wi-Fi 7 无线网络设置' ]),
			E('div', {
				'class': 'cbi-section',
				'style': 'padding:18px;display:flex;flex-wrap:wrap;justify-content:space-between;align-items:flex-start;gap:18px;'
			}, [
				E('div', { 'style': 'flex:1;min-width:280px;display:flex;flex-direction:column;gap:12px;' }, topLeftItems),
				E('div', { 'style': 'display:flex;align-items:center;gap:12px;align-self:center;' }, [
					qrBox,
					E('div', { 'style': 'font-size:12px;max-width:146px;opacity:0.85;' }, [
						E('b', {}, [ mloOn ? 'MLO 双频聚合扫码' : '扫码连接无线网络' ]),
						E('div', { 'id': 'u60-wf-qr-ssid', 'style': 'margin-top:4px;word-break:break-all;' }, [ 'SSID: ' + (primaryRadio.ssid || '') ]),
						mloOn ? E('div', { 'style': 'margin-top:4px;font-size:11px;opacity:0.75;' }, [ pairLabel + ' 自动协商' ]) : E('span')
					])
				])
			])
		];

		// Onboard NFC Tap-to-Connect Banner
		var nfcOn = !!wf.nfc_enabled;
		nodes.push(E('div', {
			'id': 'u60-wf-nfc-card',
			'class': 'cbi-section',
			'style': 'padding:14px 18px;border-radius:12px;display:flex;justify-content:space-between;align-items:center;flex-wrap:wrap;gap:10px;border:1px solid ' + (nfcOn ? 'rgba(16,185,129,0.45)' : 'rgba(148,163,184,0.22)') + ';'
		}, [
			E('div', {}, [
				E('b', { 'id': 'u60-wf-nfc-title', 'style': 'font-size:14px;' }, [
					'NFC 触碰连接：' + (nfcOn ? '已启用（支持 Android 终端贴近机身 NFC 感应区快速接入）' : '已关闭')
				]),
				E('div', { 'style': 'font-size:12px;opacity:0.75;margin-top:3px;' }, [
					'修改无线名称或密码后将自动更新板载 NFC 标签 NDEF 记录；关闭后自动清除凭证并停止响应。'
				])
			]),
			E('label', { 'style': 'display:inline-flex;align-items:center;gap:8px;font-weight:700;cursor:pointer;' }, [
				E('input', {
					'type': 'checkbox',
					'checked': nfcOn ? '' : null,
					'change': function(ev) {
						var en = ev.target.checked;
						return fs.exec('/usr/sbin/u60-wifi-mgr', [ 'nfc-toggle', en ? '1' : '0' ]).then(function() {
							var tEl = document.getElementById('u60-wf-nfc-title');
							var cEl = document.getElementById('u60-wf-nfc-card');
							if (tEl) tEl.textContent = 'NFC 触碰连接：' + (en ? '已启用（支持 Android 终端贴近机身 NFC 感应区快速接入）' : '已关闭');
							if (cEl) cEl.style.border = '1px solid ' + (en ? 'rgba(16,185,129,0.45)' : 'rgba(148,163,184,0.22)');
							toastInfo(en ? '已启用 NFC 触碰连接' : '已关闭 NFC 触碰连接');
						});
					}
				}),
				'启用 NFC 触碰连接'
			])
		]));

		// Idle Auto-Off Hotspot & Deep Sleep Banner
		var idleMin = (wf.idle_off_min != null) ? Number(wf.idle_off_min) : 10;
		var idleSleeping = !!wf.idle_sleeping;
		this.idleSleeping = idleSleeping;
		var idleOpts = [
			[ '0',  '关闭（保持无线热点常开）' ],
			[ '5',  '5 分钟无连接进入深度休眠' ],
			[ '10', '10 分钟无连接进入深度休眠（默认）' ],
			[ '15', '15 分钟无连接进入深度休眠' ],
			[ '30', '30 分钟无连接进入深度休眠' ],
			[ '60', '60 分钟无连接进入深度休眠' ]
		];
		nodes.push(E('div', {
			'id': 'u60-wf-idle-card',
			'class': 'cbi-section',
			'style': 'padding:14px 18px;border-radius:12px;display:flex;justify-content:space-between;align-items:center;flex-wrap:wrap;gap:12px;border:1px solid ' + (idleSleeping ? 'rgba(245,158,11,0.55)' : 'rgba(148,163,184,0.22)') + ';'
		}, [
			E('div', { 'style': 'flex:1;min-width:240px;' }, [
				E('b', { 'id': 'u60-wf-idle-title', 'style': 'font-size:14px;' }, [
					idleSleeping
						? '空闲休眠中：无线热点已暂停广播（点亮机身屏幕或点击右侧按钮即可唤醒）'
						: ('空闲自动休眠：' + (idleMin > 0 ? ('已启用（' + idleMin + ' 分钟无无线终端接入自动休眠）') : '已关闭（保持常开）'))
				]),
				E('div', { 'style': 'font-size:12px;opacity:0.75;margin-top:3px;' }, [
					'无线热点进入空闲休眠后，点亮机身屏幕即可自动恢复无线广播。'
				])
			]),
			E('div', { 'style': 'display:flex;align-items:center;gap:10px;flex-wrap:wrap;' }, [
				E('button', {
					'id': 'u60-wf-wake-btn',
					'class': 'btn cbi-button cbi-button-apply',
					'style': idleSleeping ? '' : 'display:none;',
					'click': function(ev) {
						var btn = ev.currentTarget;
						btn.disabled = true;
						return fs.exec('/usr/sbin/u60-wifi-mgr', [ 'idle-wake', '--bg' ]).then(function(res) {
							var j = {};
							try { j = JSON.parse((res && res.stdout) || '{}'); } catch (e) {}
							toastInfo('正在唤醒并恢复无线热点…');
							if (btn && btn.parentNode) btn.style.display = 'none';
							self.refreshLiveUi(j);
						});
					}
				}, [ '唤醒无线热点' ]),
				E('select', {
					'id': 'u60-wf-idle-min',
					'class': 'cbi-input-select',
					'style': 'min-width:230px;',
					'change': function(ev) {
						var v = ev.target.value;
						return fs.exec('/usr/sbin/u60-wifi-mgr', [ 'set-idle', v, '--bg' ]).then(function(res) {
							var j = {};
							try { j = JSON.parse((res && res.stdout) || '{}'); } catch (e) {}
							var n = Number(v);
							var tEl = document.getElementById('u60-wf-idle-title');
							if (tEl && (!self.idleSleeping || n === 0)) {
								tEl.textContent = '空闲自动休眠：' + (n > 0 ? ('已启用（' + n + ' 分钟无无线终端接入自动休眠）') : '已关闭（保持常开）');
							}
							toastInfo(n > 0 ? ('已设置 ' + n + ' 分钟空闲自动休眠') : '已关闭无线热点空闲自动休眠');
							if (j && j.radios) self.refreshLiveUi(j);
						});
					}
				}, idleOpts.map(function(o) {
					return E('option', { 'value': o[0], 'selected': String(idleMin) === o[0] ? '' : null }, [ o[1] ]);
				}))
			])
		]));

		// Wi-Fi Repeater (WISP) Quick-Jump Banner
		nodes.push(E('div', {
			'class': 'cbi-section',
			'style': 'padding:14px 18px;border-radius:12px;display:flex;justify-content:space-between;align-items:center;flex-wrap:wrap;gap:10px;border:1px solid ' + (rep.enabled ? 'rgba(59,130,246,0.45)' : 'rgba(148,163,184,0.22)') + ';'
		}, [
			E('div', {}, [
				E('b', { 'style': 'font-size:14px;' }, [
					rep.enabled
						? ('无线中继运行中：wlan0 已关联上游网络「' + (rep.ssid || '') + '」' + (rep.ipv4 ? (' (' + rep.ipv4 + ')') : ''))
						: '无线中继 (WISP)：支持连接上游无线网络作为广域网出口并优先转发流量'
				]),
				E('div', { 'style': 'font-size:12px;opacity:0.75;margin-top:3px;' }, [
					rep.enabled ? '无线中继启用期间，wlan0 作为客户端连接上游网络，wlan2 提供本机无线热点。' : '当前未启用无线中继，wlan0 与 wlan2 均用于本机双频热点并发。'
				])
			]),
			E('a', {
				'class': 'btn cbi-button cbi-button-action',
				'href': L.url('admin/network/u60repeater')
			}, [ rep.enabled ? '管理无线中继' : '配置无线中继 ›' ])
		]));

		var mloCtx = { mloOn: mloOn, pair: mloPair, primKey: primKey, pairLabel: pairLabel };

		nodes.push(this.buildBandCard(
			'2g', mloOn ? '2.4 GHz 信道与频宽（广域覆盖链路）' : '2.4 GHz 频段（广域覆盖）', r2,
			CHANNELS_2G,
			[ [ 'EHT40', '40 MHz (EHT40)' ], [ 'EHT20', '20 MHz (EHT20)' ] ],
			[ [ 'sae-mixed', 'WPA2-PSK / WPA3-SAE 混合' ], [ 'psk2', '仅 WPA2-PSK' ], [ 'sae', '仅 WPA3-SAE' ], [ 'none', '不加密 (开放网络)' ] ],
			repOn, applying, idleSleeping, mloCtx
		));

		nodes.push(this.buildBandCard(
			'5g', mloOn ? '5 GHz 信道与频宽（高速主承载链路）' : '5 GHz 频段（高速传输）', r5,
			CHANNELS_5G,
			[ [ 'EHT160', '160 MHz (EHT160)' ], [ 'EHT80', '80 MHz (EHT80)' ], [ 'EHT40', '40 MHz (EHT40)' ], [ 'EHT20', '20 MHz (EHT20)' ] ],
			[ [ 'sae-mixed', 'WPA2-PSK / WPA3-SAE 混合' ], [ 'sae', '仅 WPA3-SAE' ], [ 'psk2', '仅 WPA2-PSK' ], [ 'none', '不加密 (开放网络)' ] ],
			repOn, applying, idleSleeping, mloCtx
		));

		nodes.push(this.buildBandCard(
			'6g', mloOn ? '6 GHz 信道与频宽（Wi-Fi 7 高频宽链路）' : '6 GHz 频段（Wi-Fi 7 高频宽）', r6,
			CHANNELS_6G,
			[ [ 'EHT320', '320 MHz（单频 320 MHz / 双频并发 160 MHz）' ], [ 'EHT160', '160 MHz (EHT160)' ], [ 'EHT80', '80 MHz (EHT80)' ] ],
			[ [ 'sae', 'WPA3-SAE + PMF（6 GHz 标准强制加密）' ] ],
			repOn, applying, idleSleeping, mloCtx
		));

		// Save & Apply Action Bar
		nodes.push(E('div', { 'style': 'display:flex;justify-content:flex-end;gap:10px;' }, [
			E('button', {
				'class': 'cbi-button cbi-button-save',
				'style': 'padding:8px 22px;font-size:14px;font-weight:700;',
				'click': function(ev) {
					var btn = ev.currentTarget;
					var ccEl = document.getElementById('u60-wf-country');
					var idleVal = Number(document.getElementById('u60-wf-idle-min').value);
					var payload;

					if (mloOn) {
						var mSsid = document.getElementById('u60-wf-mlo-ssid').value.trim();
						var mKey  = document.getElementById('u60-wf-mlo-key').value;
						var mEnc  = document.getElementById('u60-wf-mlo-enc').value;
						var mTxp  = Number(document.getElementById('u60-wf-mlo-txp').value);
						var mBytes = (typeof TextEncoder === 'function')
							? new TextEncoder().encode(mSsid).length
							: unescape(encodeURIComponent(mSsid)).length;
						if (!mSsid || mBytes > 32) {
							ui.addNotification(null, E('p', 'MLO 无线名称 (SSID) 长度需为 1–32 UTF-8 字节'), 'warning');
							return;
						}
						var mKeyBytes = new Blob([mKey]).size;
						if (mKeyBytes < 8 || mKeyBytes > 63) {
							ui.addNotification(null, E('p', 'MLO 无线密码长度需为 8–63 UTF-8 字节'), 'warning');
							return;
						}
						if (!Number.isFinite(mTxp) || mTxp < 8 || mTxp > 30) {
							ui.addNotification(null, E('p', 'MLO 统一发射功率需在 8–30 dBm 之间'), 'warning');
							return;
						}
						if (mloPair.indexOf('6g') >= 0 && ccEl && ccEl.value === 'CN')
							ccEl.value = 'US';
						var mPrefer = (mloPair.indexOf('5g') >= 0 && mloPair.indexOf('6g') >= 0) ? '5g_6g'
							: ((mloPair.indexOf('2g') >= 0 && mloPair.indexOf('6g') >= 0) ? '2g_6g' : '2g_5g');
						payload = {
							country_code: ccEl ? ccEl.value : 'US',
							prefer_pair: mPrefer,
							mlo: true,
							mlo_ssid: mSsid,
							mlo_key: mKey,
							mlo_encryption: mEnc,
							mlo_txpower: mTxp,
							idle_off_min: idleVal,
							radios: {}
						};
						[ '2g', '5g', '6g' ].forEach(function(b) {
							var orig = origRadios[b] || {};
							var defCh = b === '2g' ? 11 : (b === '5g' ? 36 : 37);
							var defBw = b === '2g' ? 'EHT40' : (b === '5g' ? 'EHT80' : 'EHT320');
							if (mloPair.indexOf(b) >= 0) {
								payload.radios[b] = {
									enabled: true,
									ssid: mSsid,
									key: mKey,
									encryption: b === '6g' ? 'sae' : mEnc,
									channel: Number(document.getElementById('u60-wf-ch-' + b).value),
									htmode: document.getElementById('u60-wf-bw-' + b).value,
									txpower: mTxp
								};
							} else {
								payload.radios[b] = {
									enabled: false,
									channel: Number(orig.channel) || defCh,
									htmode: String(orig.htmode || defBw),
									txpower: mTxp
								};
							}
						});
					} else {
						var e2 = document.getElementById('u60-wf-en-2g').checked;
						var e5 = document.getElementById('u60-wf-en-5g').checked;
						var e6 = document.getElementById('u60-wf-en-6g').checked;
						var prefer = (e5 && e6) ? '5g_6g' : ((e2 && e6) ? '2g_6g' : '2g_5g');
						var mloToggleEl = document.getElementById('u60-wf-mlo');

						if (e6 && ccEl && ccEl.value === 'CN') ccEl.value = 'US';
						payload = {
							country_code: ccEl ? ccEl.value : 'US',
							prefer_pair: prefer,
							mlo: mloToggleEl ? !!mloToggleEl.checked : false,
							idle_off_min: idleVal,
							radios: {}
						};
						for (var bi = 0; bi < 3; bi++) {
							var b = [ '2g', '5g', '6g' ][bi];
							var ssid = document.getElementById('u60-wf-ssid-' + b).value.trim();
							var key  = document.getElementById('u60-wf-key-' + b).value;
							var enc  = document.getElementById('u60-wf-enc-' + b).value;
							var ssidBytes = (typeof TextEncoder === 'function')
								? new TextEncoder().encode(ssid).length
								: unescape(encodeURIComponent(ssid)).length;
							if (!ssid || ssidBytes > 32) {
								ui.addNotification(null, E('p', bandShortName(b) + ' 频段 SSID 长度需为 1–32 UTF-8 字节'), 'warning');
								return;
							}
							var keyBytes = new Blob([key]).size;
							if (enc !== 'none' && (keyBytes < 8 || keyBytes > 63)) {
								ui.addNotification(null, E('p', bandShortName(b) + ' 频段无线密码长度需为 8–63 UTF-8 字节'), 'warning');
								return;
							}
							var txpVal = Number(document.getElementById('u60-wf-txp-' + b).value);
							if (!Number.isFinite(txpVal) || txpVal < 8 || txpVal > 30) {
								ui.addNotification(null, E('p', bandShortName(b) + ' 频段发射功率需在 8–30 dBm 之间'), 'warning');
								return;
							}
							payload.radios[b] = {
								enabled: document.getElementById('u60-wf-en-' + b).checked,
								ssid: ssid,
								key: key,
								encryption: enc,
								channel: Number(document.getElementById('u60-wf-ch-' + b).value),
								htmode: document.getElementById('u60-wf-bw-' + b).value,
								txpower: txpVal
							};
						}
					}

					btn.disabled = true;
					return fs.exec('/usr/sbin/u60-wifi-mgr', [ 'set', JSON.stringify(payload), '--bg' ])
						.then(function(res) {
							var j = {};
							try { j = JSON.parse((res && res.stdout) || '{}'); } catch (e) {}
							if (j.rolled_back) {
								ui.addNotification(null, E('p', j.warning || '参数不兼容，已自动回退恢复热点'), 'warning');
								self.syncFormInputsFromWifi(j);
							} else if (j.ok) {
								self.lastSavedCfgTs = Number(j._cfg_ts || self.lastSavedCfgTs || 0);
								self.dirtyToggleUntil = Date.now() + 6000;
								self.syncFormInputsFromWifi(j);
								self.refreshLiveUi(j);
								toastInfo('Wi-Fi 7 设置已保存，正在后台应用射频配置…');
							} else {
								ui.addNotification(null, E('p', '保存失败：' + (j.error || (res && res.stdout) || '')), 'warning');
							}
						})
						.catch(function(err) {
							ui.addNotification(null, E('p', '保存请求异常：' + (err && err.message ? err.message : err)), 'warning');
						})
						.finally(function() { btn.disabled = false; });
				}
			}, [ '保存并应用设置' ])
		]));

		// Connected Clients Table (Wired + Wireless)
		nodes.push(E('div', { 'id': 'u60-wf-clients-sec', 'class': 'cbi-section', 'style': 'padding:18px;' }, [
			this.buildClientsTable(clients)
		]));

		dom.content(this.rootEl, nodes);
	},

	render: function(wf) {
		var self = this;
		this.rootEl = E('div', { 'class': 'cbi-map', 'style': 'display:flex;flex-direction:column;gap:16px;' });
		this.rebuildForm(wf || {});

		var pollTick = 0;
		poll.add(function() {
			pollTick++;
			var statsP = L.resolveDefault(fs.read('/proc/net/u60_client_stats'), '');
			if (pollTick % 15 === 0) {
				return Promise.all([
					fs.exec('/usr/sbin/u60-wifi-mgr', [ 'status' ]),
					statsP
				]).then(function(arr) {
					updateWifiClientRatesRaw(arr[1]);
					try {
						var d = JSON.parse((arr[0] && arr[0].stdout) || '{}');
						if (d && d.ok) self.refreshLiveUi(d);
					} catch (e) {}
				});
			}
			return Promise.all([
				L.resolveDefault(fs.read('/tmp/u60-state.json'), '{}'),
				statsP
			]).then(function(arr) {
				updateWifiClientRatesRaw(arr[1]);
				try {
					var st = JSON.parse(arr[0] || '{}');
					var d = st && st.wifi;
					if (d && d.ok) self.refreshLiveUi(d);
				} catch (e) {}
			});
		}, 2);

		return this.rootEl;
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});

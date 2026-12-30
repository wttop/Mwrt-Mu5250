'use strict';
'require baseclass';
'require fs';
'require ui';
'require uci';
'require rpc';
'require network';
'require firewall';

const callGetBuiltinEthernetPorts = rpc.declare({
	object: 'luci',
	method: 'getBuiltinEthernetPorts',
	expect: { result: [] }
});

const callNetworkDeviceStatus = rpc.declare({
	object: 'network.device',
	method: 'status',
	params: ['name'],
	expect: { '': {} }
});

function isString(v) {
	return typeof(v) === 'string' && v !== '';
}

function safeJsonParse(raw, fallback) {
	try {
		const parsed = JSON.parse(raw || '{}');
		return (parsed && typeof parsed === 'object') ? parsed : fallback;
	} catch (e) {
		return fallback;
	}
}

function resolveVLANChain(ifname, bridges, mapping) {
	while (!mapping[ifname]) {
		const m = ifname.match(/^(.+)\.([^.]+)$/);
		if (!m)
			break;
		if (bridges[m[1]]) {
			if (bridges[m[1]].vlan_filtering)
				mapping[ifname] = bridges[m[1]].vlans[m[2]];
			else
				mapping[ifname] = bridges[m[1]].ports;
		}
		else if (/^[0-9]{1,4}$/.test(m[2]) && m[2] <= 4095) {
			mapping[ifname] = [m[1]];
		}
		else {
			break;
		}
		ifname = m[1];
	}
}

function buildVLANMappings(mapping) {
	const bridge_vlans = uci.sections('network', 'bridge-vlan');
	const vlan_devices = uci.sections('network', 'device');
	const interfaces = uci.sections('network', 'interface');
	const bridges = {};

	for (let i = 0, s; (s = bridge_vlans[i]) != null; i++) {
		if (!isString(s.device) || !/^[0-9]{1,4}$/.test(s.vlan) || +s.vlan > 4095)
			continue;
		const aliases = L.toArray(s.alias);
		const ports = L.toArray(s.ports);
		const br = bridges[s.device] = (bridges[s.device] || { ports: [], vlans: {}, vlan_filtering: true });
		br.vlans[s.vlan] = [];
		for (let p of ports) {
			const port = p.replace(/:[ut*]+$/, '');
			if (br.ports.indexOf(port) === -1)
				br.ports.push(port);
			br.vlans[s.vlan].push(port);
		}
		for (let a of aliases)
			if (a != s.vlan)
				br.vlans[a] = br.vlans[s.vlan];
	}

	for (let i = 0, s; (s = vlan_devices[i]) != null; i++) {
		if (s.type == 'bridge') {
			if (!isString(s.name))
				continue;
			const ports = L.toArray(s.ports);
			const br = bridges[s.name] || (bridges[s.name] = { ports: [], vlans: {}, vlan_filtering: false });
			if (s.vlan_filtering == '0')
				br.vlan_filtering = false;
			else if (s.vlan_filtering == '1')
				br.vlan_filtering = true;
			for (let p of ports)
				if (br.ports.indexOf(p) === -1)
					br.ports.push(p);
			mapping[s.name] = br.ports;
		}
		else if (s.type == '8021q' || s.type == '8021ad') {
			if (!isString(s.name) || !isString(s.vid) || !isString(s.ifname))
				continue;
			if (bridges[s.ifname]) {
				if (bridges[s.ifname].vlan_filtering)
					mapping[s.name] = bridges[s.ifname].vlans[s.vid];
				else
					mapping[s.name] = bridges[s.ifname].ports;
			}
			else {
				mapping[s.name] = [s.ifname];
			}
			resolveVLANChain(s.ifname, bridges, mapping);
		}
	}

	for (let brname in bridges) {
		for (let bp of bridges[brname].ports)
			resolveVLANChain(bp, bridges, mapping);
		for (let vid in bridges[brname].vlans)
			for (let v of bridges[brname].vlans[vid])
				resolveVLANChain(v, bridges, mapping);
	}

	for (let i = 0, s; (s = interfaces[i]) != null; i++) {
		if (!isString(s.device))
			continue;
		resolveVLANChain(s.device, bridges, mapping);
	}
}

function resolveVLANPorts(ifname, mapping, seen) {
	const ports = [];
	if (!seen)
		seen = {};
	if (mapping[ifname]) {
		for (let m of mapping[ifname]) {
			if (!seen[m]) {
				seen[m] = true;
				ports.push.apply(ports, resolveVLANPorts(m, mapping, seen));
			}
		}
	}
	else {
		ports.push(ifname);
	}
	return ports.sort(L.naturalCompare);
}

function buildInterfaceMapping(zones, networks, knownPorts, liveBrLanMembers) {
	const vlanmap = {};
	const portmap = {};
	const netmap = {};

	buildVLANMappings(vlanmap);

	/* Merge live kernel br-lan bridge members (e.g. usb0 / ecm0 / wlan2 enslaved via hotplug) */
	if (Array.isArray(liveBrLanMembers) && liveBrLanMembers.length) {
		const cur = Array.isArray(vlanmap['br-lan']) ? vlanmap['br-lan'].slice() : [];
		liveBrLanMembers.forEach((dev) => {
			if (dev && cur.indexOf(dev) === -1)
				cur.push(dev);
		});
		vlanmap['br-lan'] = cur;
	}

	for (let net of networks) {
		const l3dev = net.getDevice();
		if (!l3dev)
			continue;
		const ports = resolveVLANPorts(l3dev.getName(), vlanmap);
		for (let p of ports) {
			portmap[p] = portmap[p] || { networks: [], zones: [] };
			if (portmap[p].networks.indexOf(net) === -1)
				portmap[p].networks.push(net);
		}
		netmap[net.getName()] = net;
	}

	for (let z of zones) {
		const networknames = z.getNetworks();
		for (let nn of networknames) {
			if (!netmap[nn])
				continue;
			const l3dev = netmap[nn].getDevice();
			if (!l3dev)
				continue;
			const ports = resolveVLANPorts(l3dev.getName(), vlanmap);
			for (let p of ports) {
				portmap[p] = portmap[p] || { networks: [], zones: [] };
				if (portmap[p].zones.indexOf(z) === -1)
					portmap[p].zones.push(z);
			}
		}
	}

	/* Bind synthetic / hotplug ports (USB LAN, 5G RMNET, Wireless APs, Repeater) to their role network & firewall zone */
	(knownPorts || []).forEach((port) => {
		const key = port && (port.mapKey || port.device);
		const role = port && port.role;
		if (!key || (portmap[key] && portmap[key].networks.length))
			return;
		const targetRole = role || (/^(usb|ecm|rndis|ncm|eth|wlan|ath|phy)\S*$/.test(key) ? 'lan' : (/^rmnet/.test(key) ? 'wan' : ''));
		const net = (targetRole && netmap[targetRole]) || (targetRole === 'wan' && (netmap['wwan'] || netmap['wan6'])) || null;
		if (!net)
			return;
		const netName = net.getName();
		portmap[key] = { networks: [net], zones: [] };
		for (let z of zones) {
			const zNets = z.getNetworks();
			if ((zNets.indexOf(netName) !== -1 || zNets.indexOf(targetRole) !== -1) && portmap[key].zones.indexOf(z) === -1)
				portmap[key].zones.push(z);
		}
	});

	return portmap;
}

function fmtHtmodeWidth(htmode) {
	const m = String(htmode || '').match(/(\d+)$/);
	return m ? (m[1] + ' MHz') : '';
}

function renderPortGlyph(kind, state) {
	const cls = 'mwrt-port-glyph' + (state === 'up' ? ' is-up' : (state === 'warn' ? ' is-warn' : ' is-down'));
	let svg = '';
	if (kind === 'cellular') {
		svg = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round"><path d="M4.5 18.5v-3M9.5 18.5v-6M14.5 18.5V9M19.5 18.5V5.5"/></svg>';
	} else if (kind === 'usb') {
		svg = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><rect x="6.5" y="7" width="11" height="10" rx="4"/><path d="M9.5 12h5M12 4v3M12 17v3"/></svg>';
	} else if (kind === 'wifi') {
		svg = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M2.8 9.4a14.8 14.8 0 0 1 18.4 0"/><path d="M6.1 13a10 10 0 0 1 11.8 0"/><path d="M9.5 16.5a5 5 0 0 1 5 0"/><circle cx="12" cy="19.3" r="1.15" fill="currentColor" stroke="none"/></svg>';
	} else {
		svg = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><rect x="3.5" y="6" width="17" height="12" rx="2.5"/><path d="M7.5 10v3.5M10.5 10v3.5M13.5 10v3.5M16.5 10v3.5"/></svg>';
	}
	const wrap = E('span', { 'class': cls, 'aria-hidden': 'true' });
	wrap.innerHTML = svg;
	return wrap;
}

function formatPSEPower(pse) {
	if (!pse)
		return null;
	const status = pse['c33-power-status'] || pse['podl-power-status'],
	      power = pse['c33-actual-power'];
	if (status === 'delivering' && power) {
		const watts = (power / 1000).toFixed(1);
		return E('span', {}, ['\u26a1\ufe0e\u202f%s\u202fW'.format(watts)]);
	}
	else if (status === 'searching')
		return E('span', {}, ['\u26a1\ufe0e\u202f' + _('searching')]);
	else if (status === 'fault' || status === 'otherfault' || status === 'error')
		return E('span', { 'style': 'color:#dc2626' }, ['\u26a1\ufe0e\u202f' + _('fault')]);
	else if (status === 'disabled')
		return E('span', { 'style': 'opacity:0.6' }, ['\u26a1\ufe0e\u202f' + _('off')]);
	return null;
}

function appendNetdevStatsItems(items, portdev, pse, ovr) {
	const stats = (portdev && portdev._devstate('stats')) || {};
	const rxB = (ovr && ovr.rx_bytes != null) ? Math.max(Number(stats.rx_bytes || 0), Number(ovr.rx_bytes || 0)) : (stats.rx_bytes || 0);
	const txB = (ovr && ovr.tx_bytes != null) ? Math.max(Number(stats.tx_bytes || 0), Number(ovr.tx_bytes || 0)) : (stats.tx_bytes || 0);
	const rxP = Number(stats.rx_packets || 0) + Number((ovr && ovr.hw_rx_pkts) || 0);
	const txP = Number(stats.tx_packets || 0) + Number((ovr && ovr.hw_tx_pkts) || 0);
	items.push(
		_('Received bytes'), '%1024mB'.format(rxB),
		_('Received packets'), '%1000mPkts.'.format(rxP),
		_('Received multicast'), '%1000mPkts.'.format(stats.multicast || 0),
		_('Receive errors'), '%1000mPkts.'.format(stats.rx_errors || 0),
		_('Receive dropped'), '%1000mPkts.'.format(stats.rx_dropped || 0),
		_('Transmitted bytes'), '%1024mB'.format(txB),
		_('Transmitted packets'), '%1000mPkts.'.format(txP),
		_('Transmit errors'), '%1000mPkts.'.format(stats.tx_errors || 0),
		_('Transmit dropped'), '%1000mPkts.'.format(stats.tx_dropped || 0),
		_('Collisions seen'), stats.collisions || 0
	);
	if (pse) {
		const status = pse['c33-power-status'] || pse['podl-power-status'],
		      power = pse['c33-actual-power'],
		      powerClass = pse['c33-power-class'],
		      powerLimit = pse['c33-available-power-limit'];
		items.push(_('PoE status'), status || _('unknown'));
		if (power) items.push(_('PoE power'), '%.1f W'.format(power / 1000));
		if (powerClass) items.push(_('PoE class'), powerClass);
		if (powerLimit) items.push(_('PoE limit'), '%.1f W'.format(powerLimit / 1000));
	}
}

function formatPortTooltip(port, pse) {
	const items = Array.isArray(port.extraTooltipItems) ? port.extraTooltipItems.slice() : [];
	if (port.netdev && !port.hidePacketStats)
		appendNetdevStatsItems(items, port.netdev, pse, port.overrideStats);
	return ui.itemlist(E('span'), items);
}

function renderNetworkBadge(network, zonename) {
	const l3dev = network.getDevice();
	const span = E('span', { 'class': 'ifacebadge', 'style': 'margin:.125em 0' }, [
		E('span', {
			'class': 'zonebadge',
			'title': zonename ? _('Part of zone %q').format(zonename) : _('No zone assigned'),
			'style': firewall.getZoneColorStyle(zonename)
		}, '\u202f'),
		'\u202f', network.getName(), ': '
	]);
	if (l3dev)
		span.appendChild(E('img', {
			'title': l3dev.getI18n(),
			'src': L.resource('icons/%s%s.svg'.format(l3dev.getType(), l3dev.isUp() ? '' : '_disabled'))
		}));
	else
		span.appendChild(E('em', _('(no interfaces attached)')));
	return span;
}

function renderNetworksTooltip(pmap) {
	const res = [null];
	const zmap = {};
	const zones = (pmap && Array.isArray(pmap.zones)) ? pmap.zones : [];
	const networks = (pmap && Array.isArray(pmap.networks)) ? pmap.networks : [];

	for (let pmz of zones) {
		const networknames = pmz.getNetworks();
		for (let nn of networknames)
			zmap[nn] = pmz.getName();
	}
	for (let pmn of networks)
		res.push(E('br'), renderNetworkBadge(pmn, zmap[pmn.getName()]));

	if (res.length > 1)
		res[0] = N_((res.length - 1) / 2, 'Part of network:', 'Part of networks:');
	else
		res[0] = _('Port is not part of any network');

	return E([], res);
}

function fmtBytesCompact(b) {
	return '%1024.1mB'.format(Number(b || 0));
}

function formatEthernetSpeed(carrier, speed, duplex) {
	if ((speed > 0) && duplex) {
		const d = (duplex == 'half') ? '\u202f(H)' : '';
		if (speed < 1000) return '%d\u202fM%s'.format(speed, d);
		if (speed == 1000) return '1\u202fGbE' + d;
		return '%.1f\u202fGbE'.format(speed / 1000);
	}
	return carrier ? _('Connected') : _('no link');
}

function countWirelessClients(wifi, bandTag, ifaceName) {
	const list = (wifi && Array.isArray(wifi.clients)) ? wifi.clients : [];
	let cnt = 0;
	list.forEach((c) => {
		if (!c || c.wired)
			return;
		const cBand = String(c.band || '').toUpperCase();
		if (bandTag && cBand.indexOf(bandTag) !== -1)
			cnt++;
		else if (!cBand && ifaceName && c.iface === ifaceName)
			cnt++;
	});
	return cnt;
}

function buildPortDescriptor(rawPort, u60State) {
	const dev = rawPort.device;
	const netdev = rawPort.netdev || (dev ? network.instantiateDevice(dev) : null);
	const carrier = netdev ? !!netdev.getCarrier() : false;
	const speed = netdev ? netdev.getSpeed() : 0;
	const duplex = netdev ? netdev.getDuplex() : null;
	const modem = (u60State && u60State.modem) || {};
	const wifi = (u60State && u60State.wifi) || {};
	const power = (u60State && u60State.power) || {};

	if (/^rmnet/.test(dev || '')) {
		const wanSt = (u60State && u60State.wan) || {};
		const ipaSt = (u60State && u60State.system && u60State.system.ipa_accel) || {};
		const op = modem.operator_zh || modem.operator_short || modem.plmn_name || '5G 蜂窝';
		const rat = modem.rat || '5G';
		const bandParts = [];
		if (modem.band) bandParts.push(String(modem.band));
		if (modem.bandwidth_mhz) bandParts.push(modem.bandwidth_mhz + ' MHz');
		const extra = [
			'接口类型', '5G 蜂窝数据上行 (IPAv6.0)',
			'运营商 / 制式', carrier ? (op + ' · ' + rat) : '未驻网'
		];
		if (modem.band)
			extra.push('当前频段', bandParts.join(' · '));
		if (modem.rsrp != null)
			extra.push('信号强度 (RSRP)', modem.rsrp + ' dBm');
		return {
			device: dev,
			mapKey: dev,
			role: rawPort.role || 'wan',
			title: dev,
			badge: '5G WAN',
			badgeTone: carrier ? 'wan' : 'off',
			glyphKind: 'cellular',
			glyphState: carrier ? 'up' : 'down',
			carrier: carrier,
			stateText: carrier ? (op + ' · ' + rat) : _('no link'),
			subText: carrier ? (bandParts.join(' · ') || '蜂窝数据已连通') : '等待蜂窝拨号',
			netdev: netdev,
			overrideStats: (wanSt.rx_bytes != null) ? {
				rx_bytes: wanSt.rx_bytes,
				tx_bytes: wanSt.tx_bytes,
				hw_rx_pkts: ipaSt.hw_rx_pkts || 0,
				hw_tx_pkts: ipaSt.hw_tx_pkts || 0
			} : null,
			extraTooltipItems: extra
		};
	}

	if (/^(usb|ecm|ncm|rndis)/.test(dev || '')) {
		const usbProto = wifi.usb_protocol || 'USB-CDC-NCM';
		const wiredClient = ((wifi && Array.isArray(wifi.clients)) ? wifi.clients : []).find((c) => c && c.wired && (!c.iface || c.iface === dev));
		const rateText = (wiredClient && wiredClient.rate_mbps)
			? (wiredClient.rate_mbps >= 1000 ? (wiredClient.rate_mbps / 1000) + ' Gbps' : wiredClient.rate_mbps + ' Mbps')
			: '';
		const otgActive = !!power.otg_out;
		const extra = [
			'接口类型', 'Type-C USB 局域网',
			'协议模式', usbProto
		];
		if (wiredClient && (wiredClient.hostname || wiredClient.ip))
			extra.push('连接主机', [wiredClient.hostname, wiredClient.ip].filter(Boolean).join(' · '));
		return {
			device: dev,
			mapKey: dev,
			role: rawPort.role || 'lan',
			title: dev,
			badge: 'USB LAN',
			badgeTone: carrier ? 'lan' : (otgActive ? 'warn' : 'off'),
			glyphKind: 'usb',
			glyphState: carrier ? 'up' : (otgActive ? 'warn' : 'down'),
			carrier: carrier,
			stateText: carrier ? 'USB 网络已连接' : (otgActive ? '18W 反向供电中' : _('no link')),
			subText: carrier ? [usbProto.replace(/^USB-CDC-/, 'USB-'), rateText].filter(Boolean).join(' · ') : 'Type-C 有线接口',
			netdev: netdev,
			extraTooltipItems: extra
		};
	}

	return {
		device: dev,
		mapKey: dev,
		role: rawPort.role || 'lan',
		title: dev,
		badge: (rawPort.role === 'wan') ? 'WAN' : 'LAN',
		badgeTone: carrier ? ((rawPort.role === 'wan') ? 'wan' : 'lan') : 'off',
		glyphKind: 'eth',
		glyphState: carrier ? 'up' : 'down',
		carrier: carrier,
		stateText: formatEthernetSpeed(carrier, speed, duplex),
		subText: /^eth/.test(dev || '') ? '外接有线网卡' : '以太网端口',
		netdev: netdev,
		extraTooltipItems: []
	};
}

function buildWirelessPorts(u60State, allDevices) {
	const wifi = u60State && u60State.wifi;
	const radios = wifi && wifi.radios;
	const out = [];

	if (radios && typeof radios === 'object') {
		const bandDefs = [
			{ key: '2g', shortLabel: '2.4G', fullLabel: '2.4 GHz', clientTag: '2.4G' },
			{ key: '5g', shortLabel: '5G',   fullLabel: '5 GHz',   clientTag: '5G' },
			{ key: '6g', shortLabel: '6G',   fullLabel: '6 GHz',   clientTag: '6G' }
		];

		bandDefs.forEach((b) => {
			const r = radios[b.key];
			if (!r || typeof r !== 'object')
				return;
			const live = (r.live && typeof r.live === 'object') ? r.live : null;
			const isDfs = !!(live && live.hapd_state === 'DFS');
			const isActive = !!(r.active && live && live.up && !isDfs);
			const isSleeping = !!(!isActive && r.enabled && wifi.idle_sleeping);
			const ifaceName = (live && live.iface) ? String(live.iface) : '';
			const isMlo = !!(live && live.mlo);
			const staCount = isActive ? countWirelessClients(wifi, b.clientTag, ifaceName) : 0;
			const ssid = (live && live.ssid) || r.ssid || ('mwrt-' + b.shortLabel);
			const ch = (live && live.channel) || r.channel || '';
			const widthStr = (live && live.width_mhz) ? (live.width_mhz + ' MHz') : fmtHtmodeWidth(r.htmode);

			let stateText = '已关闭';
			let subText = [ssid, widthStr || (ch ? 'CH ' + ch : '')].filter(Boolean).join(' · ');
			let glyphState = 'down';
			let badgeTone = 'off';

			if (isActive) {
				stateText = ssid;
				const subParts = [];
				if (ch) subParts.push('CH ' + ch);
				if (widthStr) subParts.push(widthStr);
				if (staCount > 0) subParts.push(staCount + ' 台');
				subText = subParts.join(' · ') || (b.fullLabel + ' 无线热点');
				glyphState = 'up';
				badgeTone = 'lan';
			} else if (isDfs) {
				stateText = '雷达避让检测 (CAC)';
				subText = ['CH ' + ch, live.dfs_cac_left_sec ? ('剩余 ' + live.dfs_cac_left_sec + 's') : widthStr].filter(Boolean).join(' · ');
				glyphState = 'warn';
				badgeTone = 'warn';
			} else if (isSleeping) {
				stateText = '空闲休眠';
				subText = [ssid, ch ? ('CH ' + ch) : widthStr].filter(Boolean).join(' · ');
			} else if (r.enabled && wifi.applying) {
				stateText = '正在应用配置…';
			}

			const extra = [
				'无线频段', b.fullLabel + (isMlo ? ' (Wi-Fi 7 MLO)' : ' 无线 AP'),
				'无线名称 (SSID)', ssid,
				'信道 / 频宽', [ch ? ('CH ' + ch) : '自动', widthStr].filter(Boolean).join(' · ')
			];
			if (isActive || isDfs) {
				if (ifaceName)
					extra.push('网络设备', ifaceName + (isMlo ? ' (MLD 多链路共享计数)' : ''));
				if (live && live.txpower_dbm != null)
					extra.push('发射功率', live.txpower_dbm + ' dBm');
				extra.push('连接终端', staCount + ' 台');
			} else {
				extra.push('射频状态', isSleeping ? '无终端连接自动休眠中' : '当前未启用');
			}

			out.push({
				device: ifaceName || ('wifi-' + b.key),
				mapKey: ifaceName || ('wifi-' + b.key),
				role: 'lan',
				title: (isActive && ifaceName) ? ifaceName : b.fullLabel,
				badge: (isActive && isMlo) ? (b.shortLabel + ' MLO') : (isActive ? (b.shortLabel + ' AP') : 'AP'),
				badgeTone: badgeTone,
				glyphKind: 'wifi',
				glyphState: glyphState,
				carrier: isActive,
				stateText: stateText,
				subText: subText,
				netdev: (isActive && ifaceName) ? network.instantiateDevice(ifaceName) : null,
				hidePacketStats: !(isActive && ifaceName),
				extraTooltipItems: extra
			});
		});

		const rep = wifi.repeater;
		if (rep && rep.enabled) {
			const repUp = !!rep.connected;
			const repSsid = rep.ssid || rep.cfg_ssid || '无线中继';
			const repSub = [];
			if (rep.band) repSub.push(rep.band);
			if (rep.channel) repSub.push('CH ' + rep.channel);
			if (rep.signal_dbm != null) repSub.push(rep.signal_dbm + ' dBm');
			out.push({
				device: 'wlan0',
				mapKey: 'wlan0-sta',
				role: 'wan',
				title: 'wlan0',
				badge: '无线中继',
				badgeTone: repUp ? 'wan' : 'off',
				glyphKind: 'wifi',
				glyphState: repUp ? 'up' : 'down',
				carrier: repUp,
				stateText: repUp ? repSsid : '中继未连接',
				subText: repUp ? (repSub.join(' · ') || 'STA 无线回程') : repSsid,
				netdev: network.instantiateDevice('wlan0'),
				extraTooltipItems: [
					'接口类型', 'Wi-Fi 无线中继上行 (STA)',
					'上级热点', repSsid,
					'连接状态', repUp ? (rep.ipv4 || '已连接') : (rep.wpa_state || '未连接')
				]
			});
		}

		return out;
	}

	/* Fallback if /tmp/u60-state.json is unavailable: discover live wlan* devices */
	(allDevices || []).forEach((nd) => {
		const name = nd && nd.getName && nd.getName();
		if (!name || !/^(wlan|ath|phy\d+-ap)\d*$/.test(name))
			return;
		const up = !!nd.getCarrier();
		out.push({
			device: name,
			mapKey: name,
			role: 'lan',
			title: name,
			badge: 'Wi-Fi AP',
			badgeTone: up ? 'lan' : 'off',
			glyphKind: 'wifi',
			glyphState: up ? 'up' : 'down',
			carrier: up,
			stateText: up ? '无线热点已开启' : _('no link'),
			subText: 'WLAN 无线接口',
			netdev: nd,
			extraTooltipItems: ['接口类型', '无线局域网接入点 (AP)']
		});
	});
	return out;
}

return baseclass.extend({
	title: _('Port status'),

	load() {
		return Promise.all([
			L.resolveDefault(callGetBuiltinEthernetPorts(), []),
			L.resolveDefault(fs.read('/etc/board.json'), '{}'),
			firewall.getZones(),
			network.getNetworks(),
			uci.load('network'),
			L.resolveDefault(fs.list('/sys/class/net/br-lan/brif'), []),
			L.resolveDefault(fs.read('/tmp/u60-state.json'), '{}'),
			L.resolveDefault(network.getDevices(), [])
		]).then((data) => {
			const builtinPorts = data[0] || [];
			const board = safeJsonParse(data[1], {});
			const allPorts = new Set();
			builtinPorts.forEach((port) => { if (port.device) allPorts.add(port.device); });
			if (allPorts.size === 0 && board.network) {
				['lan', 'wan'].forEach((role) => {
					if (board.network[role]) {
						if (Array.isArray(board.network[role].ports))
							board.network[role].ports.forEach((p) => allPorts.add(p));
						else if (board.network[role].device)
							allPorts.add(board.network[role].device);
					}
				});
			}
			const psePromises = Array.from(allPorts).map((devname) =>
				L.resolveDefault(callNetworkDeviceStatus(devname), {}).then((status) => ({
					name: devname,
					pse: status.pse || null
				}))
			);
			return Promise.all(psePromises).then((pseResults) => {
				const pseMap = {};
				pseResults.forEach((r) => { if (r.pse) pseMap[r.name] = r.pse; });
				data.push(pseMap);
				return data;
			});
		});
	},

	render(data) {
		if (L.hasSystemFeature('swconfig'))
			return null;

		const board = safeJsonParse(data[1], {});
		const brIfEntries = Array.isArray(data[5]) ? data[5].map((e) => e && e.name).filter(Boolean) : [];
		const u60State = safeJsonParse(data[6], {});
		const allDevices = Array.isArray(data[7]) ? data[7] : [];
		const pseMap = data[8] || {};
		let rawBuiltin = [];

		if (Array.isArray(data[0]) && data[0].length > 0) {
			rawBuiltin = data[0].map((port) => ({
				...port,
				netdev: network.instantiateDevice(port.device)
			}));
		}
		else if (L.isObject(board) && L.isObject(board.network)) {
			for (let k = 'lan'; k != null; k = (k == 'lan') ? 'wan' : null) {
				if (!L.isObject(board.network[k]))
					continue;
				if (Array.isArray(board.network[k].ports))
					for (let i = 0; i < board.network[k].ports.length; i++)
						rawBuiltin.push({
							role: k,
							device: board.network[k].ports[i],
							netdev: network.instantiateDevice(board.network[k].ports[i])
						});
				else if (typeof(board.network[k].device) == 'string')
					rawBuiltin.push({
						role: k,
						device: board.network[k].device,
						netdev: network.instantiateDevice(board.network[k].device)
					});
			}
		}

		/* Include any extra hotplugged wired USB/Ethernet bridge ports (e.g. eth0 USB-2.5GbE or ecm0/rndis0) */
		const seenWired = new Set(rawBuiltin.map((p) => p.device));
		brIfEntries.forEach((ifn) => {
			if (!seenWired.has(ifn) && /^(eth|ecm|rndis|ncm|usb)\d+$/.test(ifn)) {
				seenWired.add(ifn);
				rawBuiltin.push({
					role: 'lan',
					device: ifn,
					netdev: network.instantiateDevice(ifn)
				});
			}
		});

		/* Order: WAN uplink first (rmnet_data0), then wired LAN (usb0/eth0), then Wireless APs (2.4G / 5G / 6G) */
		rawBuiltin.sort((a, b) => {
			const aw = (a.role === 'wan' || /^rmnet/.test(a.device || '')) ? 0 : 1;
			const bw = (b.role === 'wan' || /^rmnet/.test(b.device || '')) ? 0 : 1;
			if (aw !== bw) return aw - bw;
			return L.naturalCompare(a.device, b.device);
		});

		const known_ports = rawBuiltin
			.map((p) => buildPortDescriptor(p, u60State))
			.concat(buildWirelessPorts(u60State, allDevices));

		const port_map = buildInterfaceMapping(data[2], data[3], known_ports, brIfEntries);

		return E('div', { 'class': 'argon-port-grid' }, known_ports.map((port) => {
			const carrier = !!port.carrier;
			const pmap = port_map[port.mapKey] || port_map[port.device];
			const pzones = (pmap && pmap.zones.length)
				? pmap.zones.slice().sort((a, b) => L.naturalCompare(a.getName(), b.getName()))
				: [null];
			const pse = pseMap[port.device];
			const psePower = formatPSEPower(pse);
			const rawTxBytes = (port.netdev && !port.hidePacketStats) ? port.netdev.getTXBytes() : 0;
			const rawRxBytes = (port.netdev && !port.hidePacketStats) ? port.netdev.getRXBytes() : 0;
			const txBytes = (port.overrideStats && port.overrideStats.tx_bytes != null)
				? Math.max(rawTxBytes, Number(port.overrideStats.tx_bytes || 0)) : rawTxBytes;
			const rxBytes = (port.overrideStats && port.overrideStats.rx_bytes != null)
				? Math.max(rawRxBytes, Number(port.overrideStats.rx_bytes || 0)) : rawRxBytes;

			const trafficDl = E('dl', { 'class': 'argon-port-traffic' + (carrier ? '' : ' is-muted') }, [
				E('div', { 'data-direction': 'tx' }, [
					E('dt', { 'title': _('Transmitted bytes') }, ['TX']),
					E('dd', {}, [fmtBytesCompact(txBytes)])
				]),
				E('div', { 'data-direction': 'rx' }, [
					E('dt', { 'title': _('Received bytes') }, ['RX']),
					E('dd', {}, [fmtBytesCompact(rxBytes)])
				])
			]);

			const statsNodes = [trafficDl];
			if (psePower)
				statsNodes.push(psePower);
			statsNodes.push(E('span', { 'class': 'cbi-tooltip' }, formatPortTooltip(port, pse)));

			const pillCls = 'mwrt-port-role-pill' +
				(port.badgeTone === 'wan' ? ' is-wan' : (port.badgeTone === 'lan' ? ' is-lan' : (port.badgeTone === 'warn' ? ' is-warn' : ' is-off')));

			return E('div', { 'class': 'ifacebox' + (carrier ? ' is-carrier-up' : ' is-carrier-down') }, [
				E('div', { 'class': 'ifacebox-head mwrt-port-head' }, [
					E('span', { 'class': 'mwrt-port-name', 'title': port.title }, [port.title]),
					port.badge ? E('span', { 'class': pillCls }, [port.badge]) : ''
				]),
				E('div', { 'class': 'ifacebox-body mwrt-port-status-body' }, [
					renderPortGlyph(port.glyphKind, port.glyphState),
					E('span', { 'class': 'mwrt-port-state', 'title': String(port.stateText || '') }, [port.stateText]),
					E('span', { 'class': 'mwrt-port-sub', 'title': String(port.subText || '') }, [port.subText || '\u00a0'])
				]),
				E('div', { 'class': 'ifacebox-head cbi-tooltip-container', 'style': 'display:flex' }, [
					E([], pzones.map((zone) => E('div', {
						'class': 'zonebadge',
						'style': 'cursor:help;flex:1;height:5px;border-radius:999px;padding:0;opacity:' + (carrier ? 1 : 0.32) + ';' + firewall.getZoneColorStyle(zone)
					}))),
					E('span', { 'class': 'cbi-tooltip left' }, [renderNetworksTooltip(pmap)])
				]),
				E('div', { 'class': 'ifacebox-body' }, [
					E('div', { 'class': 'cbi-tooltip-container' }, statsNodes)
				])
			]);
		}));
	}
});

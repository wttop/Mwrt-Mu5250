'use strict';
'require baseclass';

// Configured reverse_charge_mode is a standby preference, never proof that VBUS is sourcing power.
function isOtgActive(p) {
	return !!(p && (p.mode === 'otg' || p.otg_out || p.otg_reverse_charging));
}

function flow(p) {
	p = p || {};
	if (isOtgActive(p)) {
		var rcm = Number((p.rev_chg_mode != null ? p.rev_chg_mode : p.reverse_charge_mode) || 0);
		return { label: rcm === 2 ? '18W 快充供电' : '反向供电 (OTG)', active: true, otg: true };
	}
	if (p.mode === 'direct' || p.bypass_active) {
		var cpol = Number((p.chg_policy != null ? p.chg_policy : p.charge_policy) || 0);
		var lim = Number(p.chg_limit || 80);
		var lbl = cpol === 2
			? '旁路直供'
			: ((cpol === 1 || Number(p.zte_customer_mode || 1) === 2)
				? ('旁路直供 (' + lim + '% 保护)')
				: ((p.battery_pct != null && p.battery_pct >= 100) ? '已充满直供' : '旁路直供'));
		return { label: lbl, active: true, otg: false };
	}
	if (p.charging || p.mode === 'charging') {
		var fast = !!(p.fast_charge || (Number.isFinite(p.usb_power_w) && p.usb_power_w >= 12));
		return { label: fast ? '快充中' : '正在充电', active: true, otg: false };
	}
	if (p.usb_online)
		return { label: 'USB 已接入', active: false, otg: false };
	return { label: '电池供电', active: false, otg: false };
}

function watts(value) {
	var n = Number(value);
	return (value !== null && value !== undefined && value !== '' && Number.isFinite(n))
		? (n.toFixed(2) + ' W')
		: '-- W';
}

function detail(p) {
	p = p || {};
	var state = flow(p);
	var parts = [ state.label ];
	if (state.otg)
		parts.push('OTG 估计输出 ' + watts(p.otg_power_w));
	else if (p.usb_online)
		parts.push('USB 输入 ' + watts(p.usb_power_w));

	var batW = Number.isFinite(p.battery_power_w) ? p.battery_power_w : p.bat_power_w;
	var ma = Number(p.current_ma);
	var mv = Number(p.voltage_mv);
	var hasMa = (p.current_ma !== null && p.current_ma !== undefined && Number.isFinite(ma));
	var hasMv = (p.voltage_mv !== null && p.voltage_mv !== undefined && Number.isFinite(mv) && mv > 0);
	var sign = !Number.isFinite(batW) ? '' : (hasMa && ma < 0 ? '-' : (hasMa && ma > 0 ? '+' : ''));
	var current = hasMa ? ((ma > 0 ? '+' : '') + Math.round(ma) + ' mA') : '-- mA';
	var volts = hasMv ? ((mv / 1000).toFixed(2) + ' V') : '-- V';
	parts.push('电池 ' + sign + watts(batW) + ' (' + current + ' / ' + volts + ')');
	return parts.join(' · ');
}

return baseclass.extend({ flow: flow, detail: detail, watts: watts });

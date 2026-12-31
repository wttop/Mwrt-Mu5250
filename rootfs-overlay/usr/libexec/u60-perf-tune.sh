#!/bin/sh
# Multi-Gigabit Wi-Fi 7 (WCN7851) + SDX75 4-Core SMP / TSO / PCIe Gen3 / DDR DCVS Tuner
set -u

MODE="${1:-all}"

resolve_gipaconfig() {
	if [ -n "${U60_FORCE_GIPACONFIG:-}" ]; then
		printf '%s\n' "$U60_FORCE_GIPACONFIG"
		return 0
	fi
	if [ ! -f /data/openwrt-custom/state/ipa-accel.disabled ] && \
	   [ -c /dev/ipa ] && [ -c /dev/ipaNatTable ] && [ -c /dev/wwan_ioctl ] && \
	   { [ -x /usr/bin/ipacm ] || [ -x /proc/1/root/usr/bin/ipacm ]; } && \
	   { [ -x /data/openwrt-custom/current/etc/init.d/u60-ipacm ] || [ -x /etc/init.d/u60-ipacm ]; }; then
		printf '0x6d\n'
	else
		printf '0\n'
	fi
}

tune_ini_file() {
	f="$1"
	[ -f "$f" ] && [ ! -L "$f" ] || return 0
	_ipa_cfg="$(resolve_gipaconfig)"
	# Single-pass POSIX awk update (preserves inode/mode via cat redirect, works with any BusyBox awk):
	# - Unlock 6 GHz 320 MHz EHT (oem_6g_support_disable=0, BandCapability=7)
	# - Enable Qualcomm WCN7851 WDI3 <-> IPAv6.0 HW offload (gIPAConfig=0x6d, matching Stock qcacld32.sh
	#   check_ipa_dynamic_ini AP-mode setting without 0x400 two_tx_pipes alt-ring rx_desc starvation)
	#   when u60-ipacm is active, preserving Stock B31 hardware RX FST + FISA aggregation + SU-Beamformer,
	#   or automatically fall back to gIPAConfig=0 + dp_rx_fisa_enable=0 when running pure software forwarding
	# - Unlock full 30 dBm (1000 mW) INI TX power ceiling on 2.4 GHz & 5/6 GHz (TxPower2g=30, TxPower5g=30)
	awk -v ipa_cfg="$_ipa_cfg" '
	BEGIN {
		fisa = (ipa_cfg != "0" && ipa_cfg != "0x0" && ipa_cfg != "") ? "1" : "0"
		kv["oem_6g_support_disable"] = "0"
		kv["BandCapability"] = "7"
		kv["gIPAConfig"] = ipa_cfg
		kv["gEnableTxSUBeamformer"] = "1"
		kv["TxPower2g"] = "30"
		kv["TxPower5g"] = "30"
		kv["hostArpOffload"] = "0"
		kv["hostNSOffload"] = "0"
		kv["TSOEnable"] = "0"
		kv["GROEnable"] = "1"
		kv["dp_rx_fisa_enable"] = fisa
		kv["dp_rx_fst_in_cmem"] = fisa
		kv["dp_rx_flow_search_table_size"] = "256"
		kv["dp_rx_fisa_lru_del_enable"] = fisa
		kv["dp_rx_refill_buff_pool"] = "1"
		kv["dp_reo_dst_ring"] = "3584"
		kv["dp_max_clients"] = (fisa == "1") ? "16" : "64"
		kv["cfr_disable"] = "1"
		kv["spectral_disable"] = "1"
		kv["gRuntimePM"] = "2"
		kv["gRuntimePMDelay"] = "500"
		kv["dp_tx_desc"] = (fisa == "1") ? "512" : "2048"
		kv["dp_tx_ext_desc"] = (fisa == "1") ? "512" : "2048"
		kv["dp_tx_compl_ring_size"] = (fisa == "1") ? "512" : "2048"
		kv["gBusBandwidthVeryHighThreshold"] = (fisa == "1") ? "10000" : "1500"
		order[1]  = "oem_6g_support_disable"
		order[2]  = "BandCapability"
		order[3]  = "gIPAConfig"
		order[4]  = "gEnableTxSUBeamformer"
		order[5]  = "TxPower2g"
		order[6]  = "TxPower5g"
		order[7]  = "hostArpOffload"
		order[8]  = "hostNSOffload"
		order[9]  = "TSOEnable"
		order[10] = "GROEnable"
		order[11] = "dp_rx_fisa_enable"
		order[12] = "dp_rx_fst_in_cmem"
		order[13] = "dp_rx_flow_search_table_size"
		order[14] = "dp_rx_fisa_lru_del_enable"
		order[15] = "dp_rx_refill_buff_pool"
		order[16] = "dp_reo_dst_ring"
		order[17] = "dp_max_clients"
		order[18] = "cfr_disable"
		order[19] = "spectral_disable"
		order[20] = "gRuntimePM"
		order[21] = "gRuntimePMDelay"
		order[22] = "dp_tx_desc"
		order[23] = "dp_tx_ext_desc"
		order[24] = "dp_tx_compl_ring_size"
		order[25] = "gBusBandwidthVeryHighThreshold"
		n_keys = 25
		if (fisa == "0") {
			kv["gBusBandwidthHighThreshold"] = "600"
			kv["RX_THREAD_CPU_AFFINITY_MASK"] = "14"
			kv["RX_THREAD_UL_CPU_AFFINITY_MASK"] = "14"
			order[26] = "gBusBandwidthHighThreshold"
			order[27] = "RX_THREAD_CPU_AFFINITY_MASK"
			order[28] = "RX_THREAD_UL_CPU_AFFINITY_MASK"
			n_keys = 28
		} else {
			drop["gBusBandwidthHighThreshold"] = 1
			drop["RX_THREAD_CPU_AFFINITY_MASK"] = 1
			drop["RX_THREAD_UL_CPU_AFFINITY_MASK"] = 1
		}
		printed_end = 0
	}
	{
		line = $0
		sub(/\r$/, "", line)
		if (line == "END" && !printed_end) {
			for (i = 1; i <= n_keys; i++) {
				k = order[i]
				if (!seen[k]) {
					print k "=" kv[k]
					seen[k] = 1
				}
			}
			print "END"
			printed_end = 1
			next
		}
		eq = index(line, "=")
		if (eq > 1 && substr(line, 1, 1) != "#") {
			k = substr(line, 1, eq - 1)
			gsub(/[ \t]+$/, "", k)
			if (k in drop) {
				next
			}
			if (k in kv) {
				if (!seen[k]) {
					print k "=" kv[k]
					seen[k] = 1
				}
				next
			}
		}
		print line
	}
	END {
		if (!printed_end) {
			for (i = 1; i <= n_keys; i++) {
				k = order[i]
				if (!seen[k]) print k "=" kv[k]
			}
		}
	}
	' "$f" > "${f}.tmp" 2>/dev/null && [ -s "${f}.tmp" ] && cat "${f}.tmp" > "$f" 2>/dev/null
	rm -f "${f}.tmp" 2>/dev/null || :
}

tune_ini_all() {
	if [ -d /sys/module/wlan ] && [ ! -f /dev/.u60-wlan-gipaconfig ]; then
		for _cur_ini in \
			/proc/1/root/etc/misc/wifi/WCNSS_qcom_cfg.ini \
			/data/openwrt-custom/state/WCNSS_qcom_cfg.ini \
			/etc/misc/wifi/WCNSS_qcom_cfg.ini
		do
			if [ -f "$_cur_ini" ]; then
				_cur_g="$(awk -F= '/^gIPAConfig=/{gsub(/[ \t\r]/,"",$2); print $2; exit}' "$_cur_ini" 2>/dev/null || :)"
				if [ -n "$_cur_g" ]; then
					printf '%s\n' "$_cur_g" > /dev/.u60-wlan-gipaconfig 2>/dev/null || :
					break
				fi
			fi
		done
	fi
	if [ ! -f /data/openwrt-custom/state/WCNSS_qcom_cfg.ini ]; then
		for _src in \
			/data/openwrt-custom/state/WCNSS_qcom_cfg.ini.stock \
			/proc/1/root/etc/misc/wifi/WCNSS_qcom_cfg.ini \
			/etc/misc/wifi/WCNSS_qcom_cfg.ini
		do
			if [ -f "$_src" ]; then
				mkdir -p /data/openwrt-custom/state 2>/dev/null || :
				cp -f "$_src" /data/openwrt-custom/state/WCNSS_qcom_cfg.ini 2>/dev/null && break
			fi
		done
	fi
	# IMPORTANT: Never mutate Stock's /etc/misc/wifi/WCNSS_qcom_cfg.ini directly on /zteoverlay!
	# Stock ZTE OS requires gIPAConfig=0x46d + TSOEnable=0 for ipacm HW offload; launch-custom.sh
	# bind-mounts /data/openwrt-custom/state/WCNSS_qcom_cfg.ini in RAM only when booting OpenWrt.
	for ini in \
		/data/openwrt-custom/firmware/wlan/qca_cld/WCNSS_qcom_cfg.ini \
		/data/openwrt-custom/state/WCNSS_qcom_cfg.ini
	do
		tune_ini_file "$ini"
	done
}

tune_homebox_pool() {
	# Never use nftables dstnat redirect on br-lan: TC eBPF proxies on br-lan
	# track pre-DNAT vs post-DNAT ports separately and drop SYN-ACKs into SYN_RECV.
	if command -v nft >/dev/null 2>&1 && nft list chain inet fw4 dstnat 2>/dev/null | grep -q "3301-3306"; then
		for _dh in $(nft -a list chain inet fw4 dstnat 2>/dev/null | awk '/3301-3306/ {for(i=1;i<=NF;i++) if($i=="handle") print $(i+1)}'); do
			nft delete rule inet fw4 dstnat handle "$_dh" 2>/dev/null || :
		done
	fi
	[ -x /usr/bin/homebox ] && command -v ucode >/dev/null 2>&1 || return 0
	_hb_restart=0
	if [ -f /etc/init.d/homebox ] && ! grep -q 'u60_hb_cpu_v4' /etc/init.d/homebox 2>/dev/null; then
		cat > /etc/init.d/homebox << 'EOF_HB_INIT'
#!/bin/sh /etc/rc.common
# u60_hb_cpu_v4: isolate HomeBox onto CPU0,1 (0x3) with 2 workers/port on Mainline 7.3.9

START=99
STOP=10
USE_PROCD=1

PROG=/usr/bin/homebox

start_port_instance() {
	local host="$1"
	local port="$2"
	local workers="$3"
	local hb_mask="0xe"

	[ ! -d /sys/module/wlan ] && hb_mask="0x3"

	procd_open_instance "hb_${port}"
	if [ -x /usr/bin/taskset ]; then
		procd_set_param command /usr/bin/taskset "$hb_mask" "$PROG" serve --host "$host" --port "$port" --workers "$workers" --keep-alive-secs 30
	else
		procd_set_param command "$PROG" serve --host "$host" --port "$port" --workers "$workers" --keep-alive-secs 30
	fi
	procd_set_param term_timeout 1
	procd_set_param respawn 3600 1 0
	procd_set_param stdout 1
	procd_set_param stderr 1
	procd_close_instance
}

start_service() {
	config_load homebox
	local enabled host port
	config_get_bool enabled main enabled 1
	[ "$enabled" -eq 1 ] || return 0

	config_get host main host "::"
	config_get port main port "3300"

	if [ "$port" = "3300" ]; then
		for _p in 3300 3301 3302 3303 3304 3305; do
			start_port_instance "$host" "$_p" "2"
		done
	else
		start_port_instance "$host" "$port" "2"
	fi
}

service_triggers() {
	procd_add_reload_trigger "homebox"
}
EOF_HB_INIT
		chmod 755 /etc/init.d/homebox
		_hb_restart=1
	fi
	if ! grep -qaF "/static/main.js?v4" /usr/bin/homebox 2>/dev/null || \
	   ! grep -qaF "speedtest-worker.speedtest-worker.js?v4" /usr/bin/homebox 2>/dev/null || \
	   ! grep -qaF ":3302/api" /usr/bin/homebox 2>/dev/null; then
		rm -f /tmp/.homebox.u60 2>/dev/null || :
		ucode -e '
import * as fs from "fs";
function breplace(b, old_s, new_s) {
	let pos = index(b, old_s);
	if (pos < 0) return b;
	return substr(b, 0, pos) + new_s + substr(b, pos + length(old_s));
}
let bin = fs.readfile("/usr/bin/homebox");
if (!bin) exit(0);
let orig_len = length(bin);
let changed = false;

let s = index(bin, "!function(){var e,t,n,r,o,a={89002:");
let wlen = 11885;
if (s < 0) exit(0);
let wjs = substr(bin, s, wlen);
if (substr(wjs, wlen - 9, 9) != "s.x()}();") exit(0);
if (index(wjs, ":3302/api") < 0 || index(wjs, "t<0?s=!1:") < 0) {
	let nw = wjs;
	let new_dl = "let L=self.location,i=(0,r.createFiber)((e=16)=>new a.Observable(t=>{let n=new AbortController;fetch(`${L.port==3300?L.protocol+\"//\"+L.hostname+\":3302/api\":o.API_BASE_URL}/download?count=${e}`";
	for (let cand_dl in [
		"let i=(0,r.createFiber)((e=16)=>new a.Observable(t=>{let n=new AbortController;fetch(`${o.API_BASE_URL}/download?count=${e}`",
		"let P=0,L=self.location,i=(0,r.createFiber)((e=16)=>new a.Observable(t=>{let n=new AbortController;fetch(`${L.port==3300?L.protocol+\"//\"+L.hostname+\":\"+(3300+2*(P++%3))+\"/api\":o.API_BASE_URL}/download?count=${e}`",
		"let P=0,L=self.location,i=(0,r.createFiber)((e=16)=>new a.Observable(t=>{let n=new AbortController;fetch(`${L.port==3300?L.protocol+\"//\"+L.hostname+\":\"+(3300+2*(P++%2))+\"/api\":o.API_BASE_URL}/download?count=${e}`"
	]) {
		if (index(nw, cand_dl) >= 0) { nw = breplace(nw, cand_dl, new_dl); break; }
	}
	let new_ul = "let a=r,s=0,u=!1,L=self.location;n.open(\"POST\",`${L.port==3300?L.protocol+\"//\"+L.hostname+\":3301/api\":i.API_BASE_URL}/upload`)";
	for (let cand_ul in [
		"let a=r,s=0,u=!1;n.open(\"POST\",`${i.API_BASE_URL}/upload`)",
		"let a=r,s=0,u=!1,L=self.location;n.open(\"POST\",`${L.port==3300?L.protocol+\"//\"+L.hostname+\":\"+(3301+2*(Math.random()*3|0))+\"/api\":i.API_BASE_URL}/upload`)",
		"let a=r,s=0,u=!1,L=self.location;n.open(\"POST\",`${L.port==3300?L.protocol+\"//\"+L.hostname+\":\"+(3301+2*(Math.random()*2|0))+\"/api\":i.API_BASE_URL}/upload`)"
	]) {
		if (index(nw, cand_ul) >= 0) { nw = breplace(nw, cand_ul, new_ul); break; }
	}
	let old_cf = "next(t){let n=performance.now();s?s=!1:e.next({size:t,duration:n-i}),i=n}";
	let new_cf = "next(t){let n=performance.now();t<0?s=!1:s?s=!1:e.next({size:t,duration:n-i}),i=n}";
	if (index(nw, old_cf) >= 0)
		nw = breplace(nw, old_cf, new_cf);
	if (index(nw, "setupDelay:i=50") >= 0)
		nw = breplace(nw, "setupDelay:i=50", "setupDelay:i=4");
	if (index(nw, ":3302/api") < 0 || index(nw, ":3301/api") < 0 || index(nw, "t<0?s=!1:") < 0)
		exit(0);
	let delta = length(nw) - wlen;
	if (delta != 0) {
		let fk = "\"footer.notice\":\"";
		let fp = index(nw, fk);
		if (fp < 0) exit(0);
		let vs = fp + length(fk);
		let ve = index(substr(nw, vs), "\"");
		if (ve < 0) exit(0);
		let cur_v = substr(nw, vs, ve);
		let new_v;
		if (delta > 0) {
			if (delta >= length(cur_v)) exit(0);
			new_v = substr(cur_v, 0, length(cur_v) - delta);
		} else {
			let sp = "";
			for (let k = 0; k < -delta; k++) sp += " ";
			new_v = cur_v + sp;
		}
		nw = substr(nw, 0, vs) + new_v + substr(nw, vs + ve);
	}
	if (length(nw) != wlen) exit(0);
	bin = substr(bin, 0, s) + nw + substr(bin, s + wlen);
	changed = true;
}

let main_delta = 0;
let old_tc = "let{threadCount:x}=n,A=(0,c.useCallback)";
let new_tc = "let x=n.threadCount>2?2:n.threadCount,A=(0,c.useCallback)";
if (index(bin, old_tc) >= 0) {
	bin = breplace(bin, old_tc, new_tc);
	main_delta += length(new_tc) - length(old_tc);
	changed = true;
}
let new_wref = "\"speedtest-worker\":\"speedtest-worker.speedtest-worker.js?v4\"";
for (let cand_wref in [
	"\"speedtest-worker\":\"speedtest-worker.speedtest-worker.js\"",
	"\"speedtest-worker\":\"speedtest-worker.speedtest-worker.js?v2\"",
	"\"speedtest-worker\":\"speedtest-worker.speedtest-worker.js?v3\""
]) {
	if (index(bin, cand_wref) >= 0) {
		bin = breplace(bin, cand_wref, new_wref);
		main_delta += length(new_wref) - length(cand_wref);
		changed = true;
		break;
	}
}
if (main_delta != 0) {
	let mfk = "They have no theoretical reference value";
	let mp = index(bin, mfk);
	if (mp < 0 || mp >= s) exit(0);
	let me = index(substr(bin, mp), "\"");
	if (me < 0 || main_delta >= me) exit(0);
	let mv = substr(bin, mp, me);
	let nmv = (main_delta > 0) ? substr(mv, 0, length(mv) - main_delta) : (mv + substr("                                ", 0, -main_delta));
	bin = substr(bin, 0, mp) + nmv + substr(bin, mp + me);
}

let new_scr = "<script src=\"/static/main.js?v4\" defer>";
if (index(bin, "<script src=\"/static/main.js?v3\" defer>") >= 0) {
	bin = breplace(bin, "<script src=\"/static/main.js?v3\" defer>", new_scr);
	changed = true;
} else if (index(bin, "<script src=\"/static/main.js?v2\" defer>") >= 0) {
	bin = breplace(bin, "<script src=\"/static/main.js?v2\" defer>", new_scr);
	changed = true;
} else if (index(bin, "<script src=\"/static/main.js\" defer>") >= 0 && index(bin, "    <meta charset=\"UTF-8\" />") >= 0) {
	bin = breplace(breplace(bin, "    <meta charset=\"UTF-8\" />", " <meta charset=\"UTF-8\" />"), "<script src=\"/static/main.js\" defer>", new_scr);
	changed = true;
}
if (!changed || length(bin) != orig_len) exit(0);
fs.writefile("/tmp/.homebox.u60", bin);
' 2>/dev/null || :
		if [ -s /tmp/.homebox.u60 ]; then
			chmod 755 /tmp/.homebox.u60 && mv -f /tmp/.homebox.u60 /usr/bin/homebox
			_hb_restart=1
		fi
	fi
	if [ "$_hb_restart" = "1" ] || { pidof homebox >/dev/null 2>&1 && ! netstat -tlpn 2>/dev/null | grep -q ':3305 '; }; then
		[ -x /etc/init.d/homebox ] && /etc/init.d/homebox restart >/dev/null 2>&1 || :
	fi
}

tune_zram() {
	if [ -b /dev/zram0 ] && ! grep -q '^/dev/zram0 ' /proc/swaps 2>/dev/null; then
		if [ "$(cat /sys/block/zram0/disksize 2>/dev/null || echo 0)" = "0" ]; then
			{ echo zstd > /sys/block/zram0/comp_algorithm; } 2>/dev/null || \
				{ echo lz4 > /sys/block/zram0/comp_algorithm; } 2>/dev/null || :
			{ echo 268435456 > /sys/block/zram0/disksize; } 2>/dev/null || :
		fi
		mkswap /dev/zram0 >/dev/null 2>&1 || :
		swapon -p 32758 /dev/zram0 >/dev/null 2>&1 || swapon /dev/zram0 >/dev/null 2>&1 || :
	fi
	sysctl -qw vm.page-cluster=0 vm.swappiness=30 2>/dev/null || :
}

load_stock_ko() {
	_ko_rel="$1"
	if [ -f "/lib/modules/$_ko_rel" ] && [ -x /sbin/insmod ]; then
		/sbin/insmod "/lib/modules/$_ko_rel" >/dev/null 2>&1 || :
	elif [ -f "/proc/1/root/lib/modules/$_ko_rel" ] && [ -x /proc/1/root/sbin/insmod ]; then
		chroot /proc/1/root /sbin/insmod "/lib/modules/$_ko_rel" >/dev/null 2>&1 || :
	fi
}

unload_stock_ko() {
	_mod="$1"
	[ -d "/sys/module/$_mod" ] || return 0
	if [ -x /sbin/rmmod ] && /sbin/rmmod "$_mod" >/dev/null 2>&1; then
		return 0
	fi
	if [ -x /proc/1/root/sbin/rmmod ]; then
		chroot /proc/1/root /sbin/rmmod "$_mod" >/dev/null 2>&1 || :
	fi
}

disable_buggy_sfe() {
	# Stock ZTE B31 never loads out-of-tree shortcut-fe:
	# - sfe_ipv4_recv_tcp() (sfe_ipv4.c:2916) runs AFTER ptype_all in dev.c:5420 and mutates shared
	#   CHECKSUM_PARTIAL SKBs from rmnet_data0 rx-gro-hw in-place without skb_try_make_writable(),
	#   corrupting downlink TCP ACK checksums and freezing client upload at 64 KB (0 Mbps)!
	# - sfe_ipv4_recv_tcp() pushes ETH_HLEN onto Raw-IP rmnet_data0 GRO packets without calling
	#   skb_reset_mac_header(skb), corrupting WCN7851 L2/TCP header offsets on coalesced frames.
	unload_stock_ko "shortcut_fe_cm"
	unload_stock_ko "shortcut_fe_ipv6"
	unload_stock_ko "shortcut_fe"
}

tune_runtime() {
	# 0. Ensure btpower.ko is bound on soc:bt_wcn7850 so all 5 WCN7851 RPMh regulators
	#    reach state_synced=1 (required for SDX75 AOSS/CXSD/DDR deep system sleep!)
	IS_MAINLINE=0
	[ ! -d /sys/module/wlan ] && [ ! -c /dev/ipa ] && IS_MAINLINE=1
	if [ "$IS_MAINLINE" = "0" ]; then
		[ -e /sys/bus/platform/drivers/bt_power ] || load_stock_ko "bt/btpower.ko"
		[ -w /sys/power/wake_unlock ] && { echo "dummy_vote_for_reboot" > /sys/power/wake_unlock; } 2>/dev/null || :
	fi

	# 0b. Enable 256MB zstd ZRAM & ensure buggy out-of-tree shortcut-fe stays unloaded (matches Stock B31)
	tune_zram
	tune_homebox_pool
	[ "$IS_MAINLINE" = "0" ] && disable_buggy_sfe

	# 1. Request PCIe Gen3 (8.0 GT/s) max speed on WCN7851 ONLY in pure software forwarding mode (gIPAConfig=0)
	#    when all wlan* vdevs are DOWN; in WDI3 HW offload mode (0x6d), Stock never writes pcie_gen_speed
	#    (avoiding back-to-back hdd_trigger_psoc_idle_restart cycles across wlan_ipa_uc_ol_init) and lets
	#    gIPAForceVotingEnable=1 vote bus bandwidth natively.
	if [ "$(resolve_gipaconfig)" = "0" ] && [ -w /sys/module/wlan/parameters/pcie_gen_speed ] && [ ! -f /dev/.u60-wlan-gen3-done ]; then
		_any_wlan_up=0
		for _wf in /sys/class/net/wlan*/flags; do
			[ -r "$_wf" ] || continue
			_fl="$(cat "$_wf" 2>/dev/null || echo 0)"
			if [ $(( _fl & 1 )) -ne 0 ] 2>/dev/null; then
				_any_wlan_up=1
				break
			fi
		done
		if [ "$_any_wlan_up" = "0" ]; then
			echo 3 > /sys/module/wlan/parameters/pcie_gen_speed 2>/dev/null && \
				echo 1 > /dev/.u60-wlan-gen3-done 2>/dev/null || :
		fi
	fi

	# 2. Qualcomm SDX75 CPU scheduler, LPM s2idle & LPDDR4X/LPDDR5 Bus DCVS
	#    On external USB power: boost RT clamp to 1024 + disable deep C-states/ASPM for max multi-Gbps throughput.
	#    On battery/OTG power: reset RT clamp to 0 + enable deep C-states, PCIe L1.2 ASPM & low DDR floor.
	[ -w /sys/power/mem_sleep ] && { echo s2idle > /sys/power/mem_sleep; } 2>/dev/null || :
	[ -w /sys/devices/system/cpu/qcom_lpm/parameters/sleep_disabled ] && \
		{ echo N > /sys/devices/system/cpu/qcom_lpm/parameters/sleep_disabled; } 2>/dev/null || :
	{ echo 0 > /proc/sys/vm/compaction_proactiveness; } 2>/dev/null || :

	usb_ext="$(cat /sys/class/power_supply/usb/online 2>/dev/null || echo 0)"
	case "$(cat /sys/class/typec/port0/power_role 2>/dev/null || :)" in
		*"[source]"*) usb_ext="0" ;;
	esac
	ddr_idle_mbps=762
	if [ "$usb_ext" = "1" ]; then
		ddr_idle_mbps=1600
		{ echo 1024 > /proc/sys/kernel/sched_util_clamp_min_rt_default; } 2>/dev/null || :
	else
		{ echo 0 > /proc/sys/kernel/sched_util_clamp_min_rt_default; } 2>/dev/null || :
	fi
	if [ -d /sys/devices/system/cpu/cpufreq/policy0 ]; then
		{ echo schedutil > /sys/devices/system/cpu/cpufreq/policy0/scaling_governor; } 2>/dev/null || :
		if [ "$usb_ext" = "1" ]; then
			{ echo 1324800 > /sys/devices/system/cpu/cpufreq/policy0/scaling_min_freq; } 2>/dev/null || :
			for c in /sys/devices/system/cpu/cpu[0-3]/cpuidle; do
				[ -w "$c/state1/disable" ] && { echo 1 > "$c/state1/disable"; } 2>/dev/null || :
				[ -w "$c/state2/disable" ] && { echo 1 > "$c/state2/disable"; } 2>/dev/null || :
			done
		else
			{ echo 691200 > /sys/devices/system/cpu/cpufreq/policy0/scaling_min_freq; } 2>/dev/null || :
			for c in /sys/devices/system/cpu/cpu[0-3]/cpuidle; do
				[ -w "$c/state1/disable" ] && { echo 0 > "$c/state1/disable"; } 2>/dev/null || :
				[ -w "$c/state2/disable" ] && { echo 0 > "$c/state2/disable"; } 2>/dev/null || :
			done
		fi
		[ -w /sys/devices/system/cpu/cpufreq/policy0/schedutil/up_rate_limit_us ] && \
			{ echo 500 > /sys/devices/system/cpu/cpufreq/policy0/schedutil/up_rate_limit_us; } 2>/dev/null || :
		[ -w /sys/devices/system/cpu/cpufreq/policy0/schedutil/down_rate_limit_us ] && \
			{ echo 10000 > /sys/devices/system/cpu/cpufreq/policy0/schedutil/down_rate_limit_us; } 2>/dev/null || :
		[ -w /sys/devices/system/cpu/cpufreq/policy0/schedutil/rate_limit_us ] && \
			{ echo 500 > /sys/devices/system/cpu/cpufreq/policy0/schedutil/rate_limit_us; } 2>/dev/null || :
	fi
	for ddrbw in /sys/devices/system/cpu/bus_dcvs/DDR/*bwmon-ddr; do
		[ -d "$ddrbw" ] || continue
		echo 4 > "$ddrbw/sample_ms" 2>/dev/null || :
		echo 68 > "$ddrbw/io_percent" 2>/dev/null || :
		echo 20 > "$ddrbw/hist_memory" 2>/dev/null || :
		echo 80 > "$ddrbw/down_thres" 2>/dev/null || :
		echo 0 > "$ddrbw/guard_band_mbps" 2>/dev/null || :
		echo 250 > "$ddrbw/up_scale" 2>/dev/null || :
		echo "$ddr_idle_mbps" > "$ddrbw/idle_mbps" 2>/dev/null || :
		echo 48 > "$ddrbw/window_ms" 2>/dev/null || :
	done

	# 3. Pin WCN7851 PCIe MSI interrupts:
	#    - Mainline 7.3.9: pcie0 msi0 chained parent SPI is pinned in kernel to dedicated CPU3 (mask 8)
	#    - Stock 5.15: shared gic_msm_pci_msi parent SPI is pinned to CPU0 (mask 1)
	wifi_msi_mask="1"
	[ "$IS_MAINLINE" = "1" ] && wifi_msi_mask="8"
	for irq in $(awk -F: '/gic_msm_pci_msi|ath12k_pci|ath12k_wifi7_pci|DW-PCI-MSI/{gsub(/ /,"",$1); print $1}' /proc/interrupts 2>/dev/null); do
		echo "$wifi_msi_mask" > "/proc/irq/$irq/smp_affinity" 2>/dev/null || :
	done
	# Pin IPAv6.0 GSI 5G WAN DMA (IRQ gsi) + IPA control IRQ onto CPU2 (mask 4),
	# completely isolating 5G WAN DMA from CPU0 (WCN7851 Wi-Fi 7 MSIs) and CPU1 (USB3 DWC3)
	for irq in $(awk -F: '/[[:space:]](gsi|ipa)$/{gsub(/ /,"",$1); print $1}' /proc/interrupts 2>/dev/null); do
		echo 4 > "/proc/irq/$irq/smp_affinity" 2>/dev/null || :
	done
	# Pin DWC3 SuperSpeedPlus USB Gadget / xHCI Host IRQ to CPU1 (away from CPU0 Wi-Fi MSI & CPU2 GSI)
	for irq in $(awk -F: '/[[:space:]](dwc3|xhci-hcd:usb[0-9]+)$/{gsub(/ /,"",$1); print $1}' /proc/interrupts 2>/dev/null); do
		echo 2 > "/proc/irq/$irq/smp_affinity" 2>/dev/null || :
	done

	# 4. Enable Multi-Core RPS / RFS / XPS + FQ (when BBR loaded) or FQ-CoDel AQM across Wi-Fi, USB NCM & 5G RMNET queues
	# Use CUBIC + fq_codel on half-duplex Wi-Fi 7 AP: BBRv1 + fq pacing on single-queue wlan2
	# enters a pacing death spiral (~2 Mbps DL, cwnd ~30 @ 100ms RTT) when an Android STR/4K-QAM
	# client blasts 1.1+ Gbps unpaced CUBIC uplink over the shared 5 GHz 160 MHz channel.
	if { [ "$IS_MAINLINE" = "1" ] && [ ! -f /data/openwrt-custom/state/bbr.enabled ]; } || [ -f /data/openwrt-custom/state/bbr.disabled ]; then
		sysctl -qw net.core.default_qdisc=fq_codel net.ipv4.tcp_congestion_control=cubic 2>/dev/null || :
	elif grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
		sysctl -qw net.core.default_qdisc=fq net.ipv4.tcp_congestion_control=bbr 2>/dev/null || :
	else
		sysctl -qw net.core.default_qdisc=fq_codel 2>/dev/null || :
	fi
	echo 32768 > /proc/sys/net/core/rps_sock_flow_entries 2>/dev/null || :
	[ -w /proc/sys/net/netfilter/nf_conntrack_tcp_be_liberal ] && echo 1 > /proc/sys/net/netfilter/nf_conntrack_tcp_be_liberal 2>/dev/null || :
	[ -w /proc/sys/net/netfilter/nf_conntrack_acct ] && echo 1 > /proc/sys/net/netfilter/nf_conntrack_acct 2>/dev/null || :
	[ -w /proc/sys/net/netfilter/nf_conntrack_pkt_threshold ] && echo 5 > /proc/sys/net/netfilter/nf_conntrack_pkt_threshold 2>/dev/null || :
	for wdev in wlan0 wlan2; do
		[ -d "/sys/class/net/$wdev" ] && ip link set dev "$wdev" txqueuelen 1000 2>/dev/null || :
	done
	for udev in usb0 usb1 usb2 usb3 ncm0 ecm0 rndis0 eth0; do
		[ -d "/sys/class/net/$udev" ] && ip link set dev "$udev" txqueuelen 2000 2>/dev/null || :
	done
	# Match Stock B31 5G WAN txqueuelen=1000 so 100-200ms 5G NR CA / UL-CA RRC reconfigurations
	# do not tail-drop parallel TCP speedtest streams into synchronized RTOs (local socket bloat
	# is already bounded by net.ipv4.tcp_limit_output_bytes=262144).
	if [ -d /sys/class/net/rmnet_ipa0 ]; then
		ip link set dev rmnet_ipa0 txqueuelen 1000 2>/dev/null || :
	fi
	if [ -d /sys/class/net/rmnet_data0 ]; then
		ip link set dev rmnet_data0 txqueuelen 1000 2>/dev/null || :
		echo 2 > /sys/class/net/rmnet_data0/napi_defer_hard_irqs 2>/dev/null || :
		echo 20000 > /sys/class/net/rmnet_data0/gro_flush_timeout 2>/dev/null || :
	fi
	# Activate IPAv6.0 hardware checksum, GSO, RSC/RSB rx-gro-hw, and Linux 5.15 QUIC UDP GRO forwarding
	[ -x /usr/sbin/u60-ipa-ctl ] && /usr/sbin/u60-ipa-ctl offload >/dev/null 2>&1 || :
	# On Linux 7.3.9 mainline, dynamically bind all active bridge/WAN ports (wlan0, wlan2, usb0, rmnet_data0)
	# into nftables flowtable inet fw4 ft with Honk-safe ct packets >= 16 direct raw-IP offload
	if [ "$IS_MAINLINE" = "1" ] && [ -x /usr/sbin/u60-ipa-accel ]; then
		/usr/sbin/u60-ipa-accel sync >/dev/null 2>&1 || :
	fi
	TC_CMD=""
	if command -v tc >/dev/null 2>&1; then
		TC_CMD="tc"
	elif [ -x /proc/1/root/usr/sbin/tc ]; then
		TC_CMD="/proc/1/root/lib/ld-musl-aarch64.so.1 --library-path /proc/1/root/usr/lib:/proc/1/root/lib /proc/1/root/usr/sbin/tc"
	fi
	if [ -n "$TC_CMD" ]; then
		for qdev in usb0 usb1 usb2 usb3 ncm0 ecm0 rndis0 eth0; do
			[ -d "/sys/class/net/$qdev" ] && $TC_CMD qdisc replace dev "$qdev" root fq_codel target 5ms interval 50ms 2>/dev/null || :
		done
		if [ -d /sys/class/net/rmnet_data0 ]; then
			if [ -d /sys/class/net/rmnet_data0/queues/tx-1 ]; then
				if $TC_CMD qdisc show dev rmnet_data0 2>/dev/null | grep -q "pfifo_fast"; then
					$TC_CMD qdisc del dev rmnet_data0 root 2>/dev/null || :
					$TC_CMD qdisc add dev rmnet_data0 root mq 2>/dev/null || :
				fi
			else
				$TC_CMD qdisc replace dev rmnet_data0 root fq_codel target 5ms interval 50ms quantum 1514 flows 1024 memory_limit 4Mb ecn 2>/dev/null || \
					$TC_CMD qdisc replace dev rmnet_data0 root fq_codel target 5ms interval 50ms 2>/dev/null || :
			fi
		fi
		for wdev in wlan0 wlan2; do
			if [ -d "/sys/class/net/$wdev" ]; then
				if [ -d "/sys/class/net/$wdev/queues/tx-1" ]; then
					if $TC_CMD qdisc show dev "$wdev" 2>/dev/null | grep -qE "pfifo_fast|fq "; then
						$TC_CMD qdisc del dev "$wdev" root 2>/dev/null || :
						$TC_CMD qdisc add dev "$wdev" root mq 2>/dev/null || :
					fi
				else
					$TC_CMD qdisc replace dev "$wdev" root fq_codel target 5ms interval 50ms quantum 3028 flows 1024 memory_limit 8Mb ecn 2>/dev/null || \
						$TC_CMD qdisc replace dev "$wdev" root fq_codel target 5ms interval 50ms 2>/dev/null || :
				fi
			fi
		done
	fi
	# Never enable RPS on virtual br-lan (slave ports already run RPS; double-RPS cuts USB NCM speed in half!)
	for rxq in /sys/class/net/br-lan/queues/rx-*; do
		[ -d "$rxq" ] || continue
		echo 0 > "$rxq/rps_cpus" 2>/dev/null || :
	done
	for dev in wlan0 wlan2 rmnet_data0 rmnet_ipa0 usb0 usb1 usb2 usb3 ecm0 rndis0 ncm0 eth0 eth1; do
		[ -d "/sys/class/net/$dev/queues" ] || continue
		if [ "$IS_MAINLINE" = "1" ]; then
			# Mainline 7.3.9 4-core isolated pipeline:
			# - CPU3: 100% dedicated to pcie0 msi0 (ath12k Wi-Fi 7 TX completion & DP NAPI)
			# - CPU2: IPAv6.0 GSI NAPI (WDI3 EP 46 Wi-Fi UL + USB-GSI + 5G QMAPv5 GRO)
			# - CPU0 + CPU1: HomeBox / local sockets + wlan0/wlan2 & rmnet_data0 RPS
			rps_mask="3"
			case "$dev" in
				rmnet_ipa0) rps_mask="0" ;;
				rmnet_data0) rps_mask="3" ;;
				wlan*) rps_mask="3" ;;
				usb*|ecm0|rndis0|ncm0|eth*) rps_mask="5" ;;
			esac
		else
			rps_mask="e"
			case "$dev" in
				rmnet_ipa0) rps_mask="8" ;; # CPU3 dedicated stage-1 QMAPv5 deaggregation (GSI hardirq+NAPI runs on CPU2)
				rmnet_data0) rps_mask="a" ;; # CPU1+CPU3 stage-2 L3/SFE/NAT/TPROXY (keeps CPU0 free for Wi-Fi MSI & CPU2 for GSI)
				usb*|ecm0|rndis0|ncm0|eth*) rps_mask="d" ;; # CPU0+CPU2+CPU3 while CPU1 is dedicated to irq/149-dwc3
			esac
		fi
		for rxq in /sys/class/net/$dev/queues/rx-*; do
			[ -d "$rxq" ] || continue
			echo "$rps_mask" > "$rxq/rps_cpus" 2>/dev/null || :
			echo 4096 > "$rxq/rps_flow_cnt" 2>/dev/null || :
		done
		tqi=0
		for txq in /sys/class/net/$dev/queues/tx-*; do
			[ -f "$txq/xps_cpus" ] || continue
			case "$dev" in
				rmnet_ipa0|rmnet_data0|wlan*)
					# CRITICAL: ipa3_wwan_select_queue() uses skb->queue_mapping directly (tx-0 only),
					# and mac80211 maps tx-0..tx-3 to 802.11 WMM ACs (VO/VI/BE/BK) rather than CPU queues.
					echo 0 > "$txq/xps_cpus" 2>/dev/null || :
					;;
				*)
					case $((tqi % 4)) in
						0) xmask=1 ;;
						1) xmask=2 ;;
						2) xmask=4 ;;
						*) xmask=8 ;;
					esac
					echo "$xmask" > "$txq/xps_cpus" 2>/dev/null || :
					;;
			esac
			tqi=$((tqi + 1))
		done
	done

	# 5. Multi-Gigabit 5G-A + Wi-Fi 7 TCP Socket Buffer & NAPI Backlog Tunables
	#    WAN / routed local TCP sockets (e.g. EasyTier tcp6, outbound tunnels/proxies) use BBR + FQ
	#    with a 6 MiB tcp_rmem ceiling (3 MiB RWIN -> 700+ Mbps single-stream BDP at 35ms cellular RTT),
	#    while direct on-link bridge LAN sockets (br-lan, <1ms RTT) are automatically clamped in kernel
	#    (U60_TCP_LAN_ONLINK_SPLIT) to CUBIC + 512 KiB sk_rcvbuf (256 KiB RWIN) for MLO DL/UL fairness.
	sysctl -qw net.core.rmem_max=16777216 2>/dev/null || :
	sysctl -qw net.core.wmem_max=16777216 2>/dev/null || :
	sysctl -qw net.core.rmem_default=262144 2>/dev/null || :
	sysctl -qw net.core.wmem_default=131072 2>/dev/null || :
	sysctl -qw net.core.optmem_max=65536 2>/dev/null || :
	sysctl -qw net.core.netdev_max_backlog=16384 2>/dev/null || :
	sysctl -qw net.core.netdev_budget=600 2>/dev/null || :
	sysctl -qw net.core.netdev_budget_usecs=8000 2>/dev/null || :
	sysctl -qw "net.ipv4.tcp_rmem=4096 131072 6291456" 2>/dev/null || :
	sysctl -qw "net.ipv4.tcp_wmem=4096 65536 4194304" 2>/dev/null || :
	sysctl -qw net.ipv4.tcp_limit_output_bytes=1048576 2>/dev/null || :
	sysctl -qw net.ipv4.tcp_notsent_lowat=262144 2>/dev/null || :
	sysctl -qw net.ipv4.tcp_mtu_probing=1 2>/dev/null || :
	sysctl -qw net.ipv4.tcp_slow_start_after_idle=0 2>/dev/null || :
	sysctl -qw net.ipv4.tcp_thin_linear_timeouts=1 2>/dev/null || :
	sysctl -qw net.ipv4.tcp_ecn=2 2>/dev/null || :
	sysctl -qw net.ipv4.tcp_keepalive_time=60 2>/dev/null || :
	sysctl -qw net.ipv4.tcp_keepalive_intvl=15 2>/dev/null || :
	sysctl -qw net.ipv4.tcp_keepalive_probes=4 2>/dev/null || :
	sysctl -qw net.netfilter.nf_conntrack_tcp_be_liberal=1 2>/dev/null || :
	sync_tcp_cc_qdisc
}

sync_tcp_cc_qdisc() {
	if [ -f /data/openwrt-custom/state/bbr.disabled ]; then
		sysctl -qw net.core.default_qdisc=fq_codel net.ipv4.tcp_congestion_control=cubic 2>/dev/null || :
	elif grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
		sysctl -qw net.core.default_qdisc=fq net.ipv4.tcp_congestion_control=bbr 2>/dev/null || :
	else
		sysctl -qw net.core.default_qdisc=fq_codel 2>/dev/null || :
	fi
}

case "$MODE" in
	ini)
		sync_tcp_cc_qdisc
		tune_ini_all
		;;
	runtime) tune_runtime ;;
	*)       tune_ini_all; tune_runtime ;;
esac
exit 0

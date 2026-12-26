"""Run with python3 and OpenWrt ucode; no modem or network access."""
from pathlib import Path
import sys
import subprocess

source = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parents[1] / 'rootfs-overlay/usr/bin/u60-ctl'
text = source.read_text(encoding='utf-8')
code = text[text.index('function apnProfilePlan('):text.index('function readNasMode()')]
prelude = r'''
let slot='external', role='default', token='test', apn='ctnet', attach='1', pdp='IPV4V6', imsi_ef='';
function simToken(s) { return token; }
function plmnAT(cmd) { return `+CGDCONT: 1,"${pdp}","${apn}"`; }
function sq(s) { return s; }
function sh(cmd) {
    if (cmd == '/usr/sbin/u60-sim current') return slot;
    if (index(cmd, 'uim-read-ef') >= 0 && index(cmd, 'imsi') >= 0) return imsi_ef;
    if (index(cmd, '--wds-get-lte-attach') >= 0) return `Current list: '${attach}'`;
    if (index(cmd, '--wds-modify') >= 0) return 'APN_WRITE_OK';
    return `[1] 3gpp -\nAPN: '${apn}'\nAPN type: '${role}'\nPDP context number: '1'\nAPN disabled: 'no'\n[2] 3gpp -\nAPN type: 'default'`;
}
'''
tests = r'''
let cfg = { mode:'manual', apn:'cmnet', pdp_type:'IPV4V6' };
let plan = apnProfilePlan(cfg, {});
if (!plan.changed || cfg.profile_restore.apn != 'ctnet') die('missing original');
if (writeApnProfile(cfg, token)) die('stale AT readback');
apn='cmnet';
if (apnProfilePlan({...cfg}, cfg).changed) die('redundant write');
if (apnProfilePlan({mode:'auto',pdp_type:'IPV4V6'}, cfg).target.apn != 'ctnet') die('reset');
token='changed'; apn='3gnet';
let swapped_cfg={mode:'auto',pdp_type:'IPV4V6'};
let swapped=apnProfilePlan(swapped_cfg,cfg);
if (swapped.error || swapped.target.apn!='3gnet' || swapped.changed || !swapped.config_changed || swapped_cfg.profile_restore)
    die('SIM swap must drop stale restore without overwriting new SIM or locking out APN changes');
/* Same-carrier SIM swap: Qualcomm MCFG does not reload .mbn, so CID 1 still holds Card A's override */
token='ct_card_a'; apn='ctnet'; pdp='IPV4V6'; imsi_ef='084906301234567890';
let ct_a_cfg={mode:'manual',apn:'ctvpdn',pdp_type:'IPV4V6'};
let ct_a_plan=apnProfilePlan(ct_a_cfg,{});
if (!ct_a_plan.changed || ct_a_cfg.profile_restore?.apn!='ctnet' || ct_a_cfg.profile_restore?.carrier!='CT')
    die('same-carrier setup failed');
apn='ctvpdn'; token='ct_card_b'; imsi_ef='084906119876543210';
let ct_b_cfg={mode:'auto',pdp_type:'IPV4V6'};
let ct_b_plan=apnProfilePlan(ct_b_cfg,ct_a_cfg);
if (ct_b_plan.error || !ct_b_plan.changed || ct_b_plan.target.apn!='ctnet' || ct_b_cfg.profile_restore)
    die('Same-carrier SIM swap must restore CID 1 back to carrier baseline');
/* Cross-carrier collision: CT Card A manually set to cmnet, then swapped to CMCC Card B whose native default is cmnet */
token='ct_card_a'; apn='ctnet'; imsi_ef='084906301234567890';
let coll_a={mode:'manual',apn:'cmnet',pdp_type:'IPV4V6'};
apnProfilePlan(coll_a,{});
apn='cmnet'; token='cmcc_card_b'; imsi_ef='084906001234567890';
let coll_b={mode:'auto',pdp_type:'IPV4V6'};
let coll_plan=apnProfilePlan(coll_b,coll_a);
if (coll_plan.changed || coll_plan.target.apn!='cmnet' || coll_b.profile_restore)
    die('Cross-carrier collision must keep CMCC native cmnet instead of restoring CT ctnet');
imsi_ef='';
slot='internal';
let esim_cfg={mode:'manual',apn:'esim.apn',pdp_type:'IPV4V6'};
let esim_plan=apnProfilePlan(esim_cfg,cfg);
if (esim_plan.status!='session_only' || esim_cfg.profile_restore?.apn!='ctnet')
    die('eSIM switch must use session_only while preserving external SIM restore state');
slot='external'; token='test'; apn='cmnet';
for (let kind in ['ims','emergency','none','default, ims']) {
    role=kind;
    if (apnProfilePlan(cfg,{}).status != 'session_only') die('reserved role');
}
role='default'; slot='internal';
if (apnProfilePlan(cfg,{}).status!='session_only') die('secondary SIM');
slot='external'; attach='2';
if (apnProfilePlan(cfg,{}).status!='session_only') die('unknown attach profile');
attach='1'; token='test'; apn='ctnet';
let prior = {};
for (let kind in ['IP','IPV6','IPV4V6']) {
    let next = { mode:'auto',pdp_type:kind };
    let p = apnProfilePlan(next,prior);
    if (!p.changed || p.target.apn != 'ctnet' || p.target.pdp_type != kind) die('automatic APN PDP transition');
    pdp=kind;
    if (!writeApnProfile(p.target,token)) die('PDP readback');
    prior=next;
}
if (prior.profile_restore) die('baseline should not require restoration');
let modified={mode:'manual',apn:'cmnet',pdp_type:'IPV6'};
if (!apnProfilePlan(modified,{}).changed) die('manual IPv6');
apn='cmnet'; pdp='IPV6';
let eth=apnProfilePlan({mode:'manual',apn:'tsntest5g',pdp_type:'Ethernet'},modified);
if (eth.status!='session_only' || !eth.changed || eth.target.apn!='ctnet' || eth.target.pdp_type!='IPV4V6') die('Leaving IP mode must restore CID 1');
'''
subprocess.run(['ucode', '-'], input=prelude + code + tests, text=True, check=True)
print('APN profile guard tests passed')

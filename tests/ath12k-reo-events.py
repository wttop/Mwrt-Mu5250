"""Run the actual patched REO drain with a deterministic list and workqueue shim.
Only the timer is switched off for the control. Firmware and DMA are not run.
"""
from pathlib import Path
import subprocess,sys,tempfile
d=Path(sys.argv[1])/"drivers/net/wireless/ath/ath12k"
rx=(d/"dp_rx.c").read_text()
h=(d/"dp_rx.h").read_text()
p=(d/"peer.c").read_text()
def func(s,k):
    a=s.index(k)
    return s[a:s.index('\n}',a)+2]+'\n'
def defn(s,k):
    a=s.index('#define '+k)
    return s[a:s.index('\n',a)+1]
c=r"""
#include <assert.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdint.h>
#define HZ 250UL
#define READ_ONCE(x) (x)
#define msecs_to_jiffies(x) ((x)*HZ/1000)
#define time_after(a,b) ((long)((b)-(a))<0)
#define time_before(a,b) time_after(b,a)
#define atomic_inc(x) (++*(x))
#define atomic_dec(x) (--*(x))
#define atomic_read(x) (*(x))
#define spin_lock_bh(x) assert(++*(x)==1)
#define spin_unlock_bh(x) assert(--*(x)==0)
#define atomic64_inc(x) (++nfreed)
#define kfree(x) ((void)0)
static unsigned long jiffies, due;
static int nfreed,timer,too_young,late;
typedef struct ath12k_u60_reo_quar_elem item;
struct list_head { item *next,*tail; };
struct ath12k_u60_reo_quar_elem {
    item *prev,*next;
    struct list_head *owner;
    int qbuf;
    unsigned long free_after;
};
#define LIST_HEAD(x) struct list_head x={0}
#define list_empty(l) (!(l)->next)
#define list_first_entry(l,t,m) ((l)->next)
#define list_for_each_entry_safe(i,j,h,m) for(i=(h)->next; i && ((j=i->next),1); i=j)
static void del(item *q) {
    if(q->prev)q->prev->next=q->next;else q->owner->next=q->next;
    if(q->next)q->next->prev=q->prev;else q->owner->tail=q->prev;
}
static void add(item *q,struct list_head *l) {
    q->prev=l->tail;q->next=NULL;q->owner=l;
    if(l->tail)l->tail->next=q;else l->next=q;l->tail=q;
}
#define list_move_tail(qspec,l) do {del(q);add(q,l);}while(0)
#define list_del(qspec) del(q)
#define queue_delayed_work(w,p,t) do {assert(t>0);if(timer && !due)due=jiffies+t;} while(0)
#define ath12k_dp_rx_tid_cleanup(a,b) do {assert(!dp->u60_reo_quar_lock);if (time_before(jiffies,q->free_after))too_young++;}while(0)
struct ath12k_dp {
    struct list_head u60_reo_quar_list;
    unsigned long u60_reo_hold_until;
    unsigned int u60_reo_quar_cnt,u60_reo_early,u60_reo_early_held;
    int u60_peer_del_inflight,u60_rx_works_ready,u60_reo_quar_lock,reo_cmd_cache_flush_count;
};
struct ath12k_base {struct ath12k_dp dp;};
#define ath12k_ab_to_dp(ab) (&(ab)->dp)
"""
for k in ['ATH12K_DP_RX_REO_DESC_FREE_TIMEOUT_MS','ATH12K_DP_RX_REO_DESC_FREE_THRES']:
    c+=defn(h,k)
for k in ['U60_REO_QUAR_MAX_ENTRIES','U60_REO_QUAR_HOLD_MS','U60_REO_CACHE_FLUSH_SETTLE_MS']:
    c+=defn(rx,k)
c+=defn((Path(sys.argv[1])/'include/linux/ieee80211.h').read_text(),'IEEE80211_NUM_TIDS')
for k in ['static void ath12k_u60_reo_delete_begin','static void ath12k_u60_reo_delete_end']:
    c+=func(p,k)
c+=func(rx,'static unsigned long ath12k_u60_reo_reap_delay')
c+=func(rx,'static void ath12k_u60_reo_quarantine_drain')
flush_fn=func(rx,'static void ath12k_u60_reo_flush_pending_cache(struct ath12k_dp *dp)\n{')
assert 'atomic_read(&dp->u60_peer_del_inflight) > 0' in flush_fn
assert 'time_before(jiffies, due)' in flush_fn
c+=r"""
struct cache_item {unsigned long ts;};
static void advance(struct ath12k_base *ab,unsigned long next) {
    assert(next>=jiffies);
    while(due && due<=next){
       jiffies=due;due=0;
       ath12k_u60_reo_quarantine_drain(ab,false);
       assert(++late<5000);
    }
    jiffies=next;
}
static void flush_settled_cache(struct ath12k_base *ab, item *entries,
                                struct cache_item *queue,
                                int in, int *out_p, int bypass) {
    struct ath12k_dp *dp=&ab->dp;
    unsigned long settle=msecs_to_jiffies(U60_REO_CACHE_FLUSH_SETTLE_MS);
    while(*out_p<in){
        if(!bypass && (atomic_read(&dp->u60_peer_del_inflight)>0 ||
                       time_before(jiffies, queue[*out_p].ts+settle)))
            break;
        dp->reo_cmd_cache_flush_count--;
        ath12k_u60_reo_quarantine_drain(ab,false);
        item *q=&entries[(*out_p)++];
        q->free_after=jiffies+msecs_to_jiffies(U60_REO_QUAR_HOLD_MS);
        add(q,&dp->u60_reo_quar_list);
        dp->u60_reo_quar_cnt++;
        ath12k_u60_reo_quarantine_drain(ab,false);
    }
}
static void scenario(int gap,int n,int bypass,int worker){
    struct ath12k_base ab={0};
    struct ath12k_dp *dp=&ab.dp;
    static item entries[8192];
    static struct cache_item queue[8192];
    int in=0,out=0;
    __builtin_memset(entries,0,sizeof(entries));
    __builtin_memset(queue,0,sizeof(queue));
    nfreed=too_young=late=0;timer=worker;due=0;jiffies=HZ;
    dp->u60_rx_works_ready=1;
    for (int i=0;i<n;i++){
        advance(&ab,HZ+i*msecs_to_jiffies(gap));
        if(!bypass)flush_settled_cache(&ab,entries,queue,in,&out,0);
        ath12k_u60_reo_delete_begin(dp);
        for(int tid=0;tid<=IEEE80211_NUM_TIDS;tid++){
            queue[in++].ts=jiffies;
            dp->reo_cmd_cache_flush_count++;
            if(bypass)flush_settled_cache(&ab,entries,queue,in,&out,1);
        }
        ath12k_u60_reo_delete_end(dp,0);
    }
    int pending=dp->u60_reo_quar_cnt;
    unsigned int early_before_idle=dp->u60_reo_early_held;
    advance(&ab,jiffies+31*HZ);
    printf("timer=%d gap=%dms n=%d bypass=%d staged=%d depth=%d after_idle=%u early_held=%u under30s=%d wakes=%d\n",
            worker,gap,n,bypass,dp->reo_cmd_cache_flush_count,pending,
            dp->u60_reo_quar_cnt,dp->u60_reo_early_held,too_young,late);
    assert(too_young==0);
    if(worker)assert(!dp->u60_reo_quar_cnt && !due);
    if(n<=20)assert(dp->u60_reo_early_held==0);
    if(gap==100 && n==260 && bypass)assert(pending==4420 && early_before_idle==0);
    if(gap==1000 && n==260 && bypass && worker)assert(pending<=U60_REO_QUAR_MAX_ENTRIES+34 && dp->u60_reo_early_held==324);
    assert(dp->u60_reo_quar_cnt+nfreed==(unsigned)out);
    ath12k_u60_reo_quarantine_drain(&ab,true);
    assert(nfreed==out);
}
int main(void){
    assert(U60_REO_QUAR_HOLD_MS==30000 && U60_REO_QUAR_MAX_ENTRIES==4096);
    for(int w=0;w<2;w++){
        scenario(100,18,0,w);scenario(100,19,0,w);scenario(100,16,1,w);
        scenario(1000,20,0,w);scenario(6000,20,0,w);
        scenario(100,260,1,w);scenario(1000,260,1,w);
    }
}
"""
with tempfile.TemporaryDirectory() as tmp:
    exe=Path(tmp)/'drain'
    subprocess.run(['cc','-std=gnu11','-Wall','-Werror','-O2','-x','c','-','-o',str(exe)],input=c,text=True,check=True)
    subprocess.run([str(exe)],check=True)

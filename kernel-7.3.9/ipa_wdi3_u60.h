/* SPDX-License-Identifier: GPL-2.0-only */
/*
 * U60 Pro (MU5250 / SDX75 + WCN7850) Native IPAv6.0 + ath12k WDI3_V2 Bridge
 */
#ifndef _LINUX_IPA_WDI3_U60_H_
#define _LINUX_IPA_WDI3_U60_H_

#include <linux/types.h>
#include <linux/if_ether.h>
#include <linux/in6.h>
#include <linux/io.h>
#include <linux/netdevice.h>
#include <linux/skbuff.h>

struct device;
struct dwc3;
struct ipa;
struct ipa_endpoint;
struct seq_file;
struct usb_ep;
struct usb_gadget;

enum ipa_u60_usb_gsi_proto {
	IPA_U60_USB_GSI_NONE	= 0,
	IPA_U60_USB_GSI_ECM	= 1,
	IPA_U60_USB_GSI_RNDIS	= 2,
};

struct dwc3_u60_gsi_ep_info {
	struct device *sysdev;
	u8 in_epnum;
	u8 out_epnum;
	u8 in_rsc_idx;
	u8 out_rsc_idx;
	u16 max_pkt_size;
	u32 speed;
};

struct ipa_u60_wdi3_wlan_params {
	struct device *wlan_dev;	/* WCN7850 PCIe struct device (SID 0x801) */
	void *priv;			/* struct ath12k_base * */

	/* TX (IPA -> WCN7850): Transfer ring = WBM2SW6, Event ring = TCL5 */
	dma_addr_t tx_xfer_ring_iova;	/* WBM2SW6 base IOVA (mapped in 0x421) */
	u32 tx_xfer_ring_size;		/* bytes (1024 * 32 = 32768) */
	phys_addr_t tx_xfer_db_pa;	/* PCIe BAR0 PA of WBM2SW6 TP shadow/reg */

	dma_addr_t tx_evt_ring_iova;	/* TCL5 base IOVA (mapped in 0x421) */
	u32 tx_evt_ring_size;		/* bytes (1024 * 32 = 32768) */
	phys_addr_t tx_evt_db_pa;	/* PCIe BAR0 PA of TCL5 HP shadow/reg */
	u8 tx_bank_id;			/* Dedicated IPA TCL bank_id (6) */
	u8 tx_pmac_id;			/* 0 */

	/* RX (WCN7850 -> IPA): Transfer ring = REO2SW4, Event ring = RXDMA_BUF2 */
	dma_addr_t rx_xfer_ring_iova;	/* REO2SW4 base IOVA (mapped in 0x421) */
	u32 rx_xfer_ring_size;		/* bytes (DP_REO_DST_RING_SIZE * 32) */
	phys_addr_t rx_xfer_db_pa;	/* PCIe BAR0 PA of REO2SW4 TP shadow/reg */

	dma_addr_t rx_evt_ring_iova;	/* SW2RXDMA_BUF2 base IOVA (mapped in 0x421) */
	u32 rx_evt_ring_size;		/* bytes (4096 * 8 = 32768, matches Stock 5.15 & SW2RXDMA_BUF0) */
	dma_addr_t rx_evt_db_iova;	/* DDR IOVA of SW2RXDMA_BUF2 HP in hal.wrp (mapped in 0x421) */
	u16 rx_pkt_offset;		/* hal_desc_sz + 2 (L3_HDR_PAD) */
	bool rx_metadata_v1a;		/* true for ATH12K_PEER_METADATA_V1A */

	/* Callback invoked once GSI ch 0 & ch 3 are allocated & started */
	int (*on_pipes_activated)(void *priv,
				  phys_addr_t rx_gsi_db_pa,
				  phys_addr_t tx_gsi_db_pa,
				  void __iomem *tx_gsi_db_iomem);
	void (*on_pipes_paused)(void *priv);
	void (*on_pipes_resumed)(void *priv);
	void (*on_pipes_deactivated)(void *priv);
	void (*dump_wlan_rings)(void *priv, struct seq_file *m);
	void (*on_rx_peer_pkt)(void *priv, u8 vdev_id, u16 peer_id);
};

struct ipa_u60_ul_flow_spec {
	unsigned long cookie;
	bool is_ipv6;
	u8 ip_proto;			/* IPPROTO_TCP (6) or IPPROTO_UDP (17) */
	u8 sta_mac[ETH_ALEN];		/* Optional STA MAC (all-zero = any/manual) */
	__be16 sport;
	__be16 dport;
	union {
		struct {
			__be32 saddr;
			__be32 daddr;
		} v4;
		struct {
			struct in6_addr saddr;
			struct in6_addr daddr;
		} v6;
	};
};

struct ipa_u60_dl_qmi_rule {
	bool is_ipv6;
	u8 ip_proto;			/* IPPROTO_TCP (6) or IPPROTO_UDP (17) */
	u8 mux_id;			/* QMAP mux_id (1 for rmnet_data0) */
	u8 rt_tbl_idx;			/* AP V4_ROUTE / V6_ROUTE index (17..30) */
	bool dst_nat;			/* true: DST_NAT (2), false: ROUTING (3) */
	u16 rule_id;			/* AP-owned rule_id (< 0x300) */
	__be16 sport;			/* Remote WAN server source port */
	__be16 dport;			/* Public WAN destination port (or STA v6 port) */
	union {
		struct {
			__be32 saddr;	/* Remote WAN server IPv4 */
			__be32 daddr;	/* Public WAN IPv4 (rmnet_data0) */
		} v4;
		struct {
			struct in6_addr saddr;
			struct in6_addr daddr;
		} v6;
	};
};

#if IS_ENABLED(CONFIG_USB_CONFIGFS_ECM) || IS_ENABLED(CONFIG_USB_ETH)
struct net_device *u60_ecm_get_shared_netdev(void);
#endif

#if IS_ENABLED(CONFIG_QCOM_IPA)
int ipa_u60_wdi3_smmu_map(struct device *wlan_dev, dma_addr_t iova, size_t size);
void ipa_u60_wdi3_smmu_unmap(struct device *wlan_dev, dma_addr_t iova, size_t size);
bool ipa_u60_wdi3_smmu_ready(void);

int ipa_u60_wdi3_register_wlan(const struct ipa_u60_wdi3_wlan_params *params);
void ipa_u60_wdi3_unregister_wlan(void *priv);

void ipa_u60_wdi3_register_vdev(struct net_device *ndev, u8 vdev_id, const u8 *mac);
void ipa_u60_wdi3_register_sta_vdev(struct net_device *ndev, u8 vdev_id, const u8 *mac);
void ipa_u60_wdi3_unregister_vdev(u8 vdev_id);
void ipa_u60_wdi3_sync_peer(u8 vdev_id, u16 peer_id, u16 ast_hash,
			    const u8 *sta_mac, bool add);
void ipa_u60_wdi3_sync_sta_peer(u8 vdev_id, u16 peer_id, u16 ast_hash,
				const u8 *bssid, const u8 *mld_mac,
				s8 link_id, bool add);
unsigned long ipa_u60_wdi3_get_peer_last_active(const u8 *sta_mac);
bool ipa_u60_wdi3_pipes_active(void);
bool ipa_u60_wdi3_ep1_owned(void);

void ipa_u60_wdi3_reset_modem_ul_routes(void);
void ipa_u60_wdi3_record_modem_ul_route(u8 mux_id, bool is_ipv6, u8 qmi_action,
					u8 rt_tbl_idx, u32 rule_id,
					u32 meta_mask, u32 meta_val,
					bool is_pure_ack);
void ipa_u60_wdi3_commit_modem_ul_routes(void);
void ipa_u60_wdi3_on_modem_crashed(struct ipa *ipa);

int ipa_u60_wdi3_ul_flow_replace(const struct ipa_u60_ul_flow_spec *spec,
				 bool require_sta_peer);
int ipa_u60_wdi3_ul_flow_destroy(unsigned long cookie);
int ipa_u60_wdi3_ul_flow_stats(unsigned long cookie, u64 *delta_pkts,
			       u64 *delta_bytes, u64 *last_used_jiffies);

int ipa_u60_qmi_install_wan_dl_rules(struct ipa *ipa,
				     const struct ipa_u60_dl_qmi_rule *rules,
				     u32 num_rules);
int ipa_u60_qmi_notify_wan_ul_fltr_installed(struct ipa *ipa,
					     u32 source_pipe_idx,
					     u32 embedded_pipe_idx,
					     u32 mux_id,
					     const u32 *rule_ids,
					     u32 num_rule_ids);
int ipa_u60_wdi3_net_setup_tc(struct net_device *dev, enum tc_setup_type type,
			      void *type_data);

/* Native SDX75 DWC3 XDCI + IPAv6.0 USB GSI Hardware Offload (ECM & RNDIS) */
bool ipa_u60_usb_gsi_enabled(void);
bool ipa_u60_usb_gsi_ep0_owned(void);
bool ipa_u60_usb_gsi_active_on_dev(const struct net_device *dev);
bool ipa_u60_usb_gsi_rndis_active(const struct net_device *dev);
int ipa_u60_usb_gsi_connect_atomic(struct usb_gadget *gadget,
				   struct usb_ep *in_ep,
				   struct usb_ep *out_ep,
				   struct net_device *net,
				   enum ipa_u60_usb_gsi_proto proto,
				   u16 cdc_filter);
void ipa_u60_usb_gsi_disconnect_atomic(struct usb_gadget *gadget);
void ipa_u60_usb_gsi_notify_bus_reset_atomic(struct dwc3 *dwc);
void ipa_u60_usb_gsi_quiesce_sync(void);
void ipa_u60_usb_gsi_set_cdc_filter(struct net_device *net, u16 cdc_filter);
netdev_tx_t ipa_u60_usb_gsi_start_xmit(struct sk_buff *skb,
				       struct net_device *net);
bool ipa_u60_usb_gsi_rx_exception(struct ipa_endpoint *endpoint,
				  const void *data2, u32 length);
void ipa_u60_usb_gsi_notify_lan_tx_completed(void);

/* DWC3 <-> QSCRATCH XDCI GSI glue helpers (implemented in dwc3/gadget.c & dwc3-qcom.c) */
void dwc3_u60_gsi_mark_ep(struct usb_ep *ep, bool enable, u8 intr_num);
struct device *dwc3_u60_gsi_get_sysdev(struct usb_gadget *gadget);
int dwc3_u60_gsi_start_transfers(struct usb_gadget *gadget,
				 struct usb_ep *in_ep,
				 struct usb_ep *out_ep,
				 dma_addr_t in_trb_iova,
				 dma_addr_t out_trb_iova,
				 void *gevnt1_cpu, dma_addr_t gevnt1_iova,
				 void *gevnt2_cpu, dma_addr_t gevnt2_iova,
				 bool (*check_valid)(void *ctx),
				 void *check_ctx,
				 struct dwc3_u60_gsi_ep_info *out_info);
int dwc3_u60_gsi_enable_and_kick(struct usb_gadget *gadget,
				 struct usb_ep *in_ep,
				 struct usb_ep *out_ep,
				 dma_addr_t in_trb_iova,
				 dma_addr_t out_trb_iova,
				 dma_addr_t in_db_iova,
				 dma_addr_t out_db_iova,
				 bool (*check_valid)(void *ctx),
				 void *check_ctx);
void dwc3_u60_gsi_stop_transfers_atomic(struct usb_gadget *gadget,
					struct usb_ep *in_ep,
					struct usb_ep *out_ep,
					bool skip_endxfer);
void dwc3_qcom_u60_gsi_block_doorbell_atomic(struct dwc3 *dwc);
void dwc3_qcom_u60_gsi_set_dummy_dbl_atomic(struct dwc3 *dwc,
					    dma_addr_t dummy_in_iova,
					    dma_addr_t dummy_out_iova);
void dwc3_qcom_u60_gsi_program_qscratch(struct dwc3 *dwc,
					dma_addr_t in_trb_iova,
					dma_addr_t out_trb_iova,
					dma_addr_t in_db_iova,
					dma_addr_t out_db_iova);
void dwc3_qcom_u60_gsi_clear_qscratch_atomic(struct dwc3 *dwc);
#else
static inline int ipa_u60_wdi3_smmu_map(struct device *wlan_dev,
					dma_addr_t iova, size_t size)
{
	return 0;
}
static inline void ipa_u60_wdi3_smmu_unmap(struct device *wlan_dev,
					   dma_addr_t iova, size_t size)
{
}
static inline bool ipa_u60_wdi3_smmu_ready(void) { return false; }
static inline int ipa_u60_wdi3_register_wlan(const struct ipa_u60_wdi3_wlan_params *p)
{
	return -ENODEV;
}
static inline void ipa_u60_wdi3_unregister_wlan(void *priv) {}
static inline void ipa_u60_wdi3_register_vdev(struct net_device *ndev,
					      u8 vdev_id, const u8 *mac) {}
static inline void ipa_u60_wdi3_register_sta_vdev(struct net_device *ndev,
						  u8 vdev_id, const u8 *mac) {}
static inline void ipa_u60_wdi3_unregister_vdev(u8 vdev_id) {}
static inline void ipa_u60_wdi3_sync_peer(u8 vdev_id, u16 peer_id, u16 ast_hash,
					  const u8 *sta_mac, bool add) {}
static inline void ipa_u60_wdi3_sync_sta_peer(u8 vdev_id, u16 peer_id, u16 ast_hash,
					      const u8 *bssid, const u8 *mld_mac,
					      s8 link_id, bool add) {}
static inline unsigned long ipa_u60_wdi3_get_peer_last_active(const u8 *sta_mac)
{
	return 0;
}
static inline bool ipa_u60_wdi3_pipes_active(void) { return false; }
static inline bool ipa_u60_wdi3_ep1_owned(void) { return false; }
static inline void ipa_u60_wdi3_reset_modem_ul_routes(void) {}
static inline void ipa_u60_wdi3_record_modem_ul_route(u8 mux_id, bool is_ipv6,
						      u8 qmi_action, u8 rt_tbl_idx,
						      u32 rule_id, u32 meta_mask,
						      u32 meta_val,
						      bool is_pure_ack) {}
static inline void ipa_u60_wdi3_commit_modem_ul_routes(void) {}
static inline void ipa_u60_wdi3_on_modem_crashed(struct ipa *ipa) {}
static inline int ipa_u60_wdi3_ul_flow_replace(const struct ipa_u60_ul_flow_spec *spec,
					       bool require_sta_peer)
{
	return -EOPNOTSUPP;
}
static inline int ipa_u60_wdi3_ul_flow_destroy(unsigned long cookie)
{
	return -EOPNOTSUPP;
}
static inline int ipa_u60_wdi3_ul_flow_stats(unsigned long cookie, u64 *delta_pkts,
					     u64 *delta_bytes, u64 *last_used_jiffies)
{
	return -ENOENT;
}
static inline int ipa_u60_qmi_install_wan_dl_rules(struct ipa *ipa,
						   const struct ipa_u60_dl_qmi_rule *rules,
						   u32 num_rules)
{
	return -EOPNOTSUPP;
}
static inline int ipa_u60_qmi_notify_wan_ul_fltr_installed(struct ipa *ipa,
							   u32 source_pipe_idx,
							   u32 embedded_pipe_idx,
							   u32 mux_id,
							   const u32 *rule_ids,
							   u32 num_rule_ids)
{
	return -EOPNOTSUPP;
}
static inline int ipa_u60_wdi3_net_setup_tc(struct net_device *dev,
					    enum tc_setup_type type,
					    void *type_data)
{
	return -EOPNOTSUPP;
}
static inline bool ipa_u60_usb_gsi_enabled(void) { return false; }
static inline bool ipa_u60_usb_gsi_ep0_owned(void) { return false; }
static inline bool ipa_u60_usb_gsi_active_on_dev(const struct net_device *dev)
{
	return false;
}
static inline bool ipa_u60_usb_gsi_rndis_active(const struct net_device *dev)
{
	return false;
}
static inline int ipa_u60_usb_gsi_connect_atomic(struct usb_gadget *gadget,
						 struct usb_ep *in_ep,
						 struct usb_ep *out_ep,
						 struct net_device *net,
						 enum ipa_u60_usb_gsi_proto proto,
						 u16 cdc_filter)
{
	return -EOPNOTSUPP;
}
static inline void ipa_u60_usb_gsi_disconnect_atomic(struct usb_gadget *gadget) {}
static inline void ipa_u60_usb_gsi_notify_bus_reset_atomic(struct dwc3 *dwc) {}
static inline void ipa_u60_usb_gsi_quiesce_sync(void) {}
static inline void ipa_u60_usb_gsi_set_cdc_filter(struct net_device *net,
						  u16 cdc_filter) {}
static inline netdev_tx_t ipa_u60_usb_gsi_start_xmit(struct sk_buff *skb,
						     struct net_device *net)
{
	dev_kfree_skb_any(skb);
	return NETDEV_TX_OK;
}
static inline bool ipa_u60_usb_gsi_rx_exception(struct ipa_endpoint *endpoint,
						const void *data2, u32 length)
{
	return false;
}
static inline void ipa_u60_usb_gsi_notify_lan_tx_completed(void) {}
static inline void dwc3_u60_gsi_mark_ep(struct usb_ep *ep, bool enable,
					u8 intr_num) {}
#endif

#endif /* _LINUX_IPA_WDI3_U60_H_ */

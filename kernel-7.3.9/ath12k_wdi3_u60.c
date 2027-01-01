// SPDX-License-Identifier: BSD-3-Clause-Clear
/*
 * U60 Pro (MU5250 / SDX75 + WCN7850) ath12k Native WDI3_V2 Offload Glue
 */

#include <linux/dma-mapping.h>
#include <linux/ipa_wdi3_u60.h>
#include <linux/netdevice.h>
#include <linux/pci.h>
#include <linux/seq_file.h>
#include <linux/slab.h>
#include <net/cfg80211.h>
#include <net/mac80211.h>

#include "core.h"
#include "debug.h"
#include "dp.h"
#include "dp_htt.h"
#include "dp_peer.h"
#include "dp_rx.h"
#include "dp_tx.h"
#include "hal.h"
#include "hif.h"
#include "mac.h"
#include "peer.h"
#include "wmi.h"
#include "wifi7/hal.h"
#include "wifi7/hal_tx.h"

#define U60_WDI3_TCL_RING_NUM		4	/* SW2TCL5 (index 4) */
#define U60_WDI3_WBM_RING_NUM		6	/* WBM2SW6 (index 6) */
#define U60_WDI3_RX_REFILL_RING_NUM	2	/* SW2RXDMA_BUF2 (index 2) */
#define U60_WDI3_REO_DST_IDX		3	/* REO2SW4 (dp->reo_dst_ring[3]) */

#define U60_WDI3_TX_RING_ENTRIES	1024
#define U60_WDI3_TX_PREALLOC_BUFS	(U60_WDI3_TX_RING_ENTRIES - 17) /* 1007 */
#define U60_WDI3_TX_BUF_SZ		2048
#define U60_WDI3_TX_PAGES		DIV_ROUND_UP(U60_WDI3_TX_PREALLOC_BUFS, 2) /* 504 */
#define U60_WDI3_RX_REFILL_ENTRIES	4096

struct u60_wdi3_tx_page {
	void *vaddr;
	dma_addr_t paddr;
};

struct ath12k_u60_wdi3 {
	struct ath12k_base *ab;
	u8 ipa_bank_id;

	struct dp_srng tcl_data_ring;
	struct dp_srng tx_comp_ring;
	struct dp_srng rx_refill_ring;

	struct u60_wdi3_tx_page tx_pages[U60_WDI3_TX_PAGES];
	u32 num_tx_pages;

	bool rdp_mapped;
	bool wrp_mapped;
	bool reo3_mapped;

	dma_addr_t gsi_db_page_iova;
	dma_addr_t rx_db_iova;
	dma_addr_t tx_db_iova;
	bool gsi_db_mapped;
	bool pipes_activated;
	bool hif_suspended;
	bool dbs_hw_mode_set;
	struct completion hw_mode_done;

	u32 active_ap_vdev_mask;
	u32 offload_sent_vdev_mask;
	struct ath12k *ap_ar[16];
};

struct wmi_u60_ipa_offload_cmd {
	__le32 tlv_header;
	__le32 offload_type;
	__le32 vdev_id;
	__le32 enable;
} __packed;

static bool ath12k_u60_is_wcn7850_pci(struct ath12k_base *ab)
{
	return ab && ab->hw_rev == ATH12K_HW_WCN7850_HW20 && dev_is_pci(ab->dev);
}

static int ath12k_u60_wmi_send_ipa_offload(struct ath12k *ar, u32 vdev_id, bool enable)
{
	struct wmi_u60_ipa_offload_cmd *cmd;
	struct sk_buff *skb;
	int ret;

	if (!ar || !ar->wmi)
		return -EINVAL;

	skb = ath12k_wmi_alloc_skb(ar->wmi->wmi_ab, sizeof(*cmd));
	if (!skb)
		return -ENOMEM;

	cmd = (struct wmi_u60_ipa_offload_cmd *)skb->data;
	cmd->tlv_header = ath12k_wmi_tlv_hdr(WMI_TAG_IPA_OFFLOAD_ENABLE_DISABLE_CMD,
					     sizeof(*cmd) - TLV_HDR_SIZE);
	cmd->offload_type = cpu_to_le32(0); /* WMI_IPA_OFFLOAD_TYPE_WDI3 */
	cmd->vdev_id = cpu_to_le32(vdev_id);
	cmd->enable = cpu_to_le32(enable ? 1 : 0);

	ret = ath12k_wmi_cmd_send(ar->wmi, skb, WMI_IPA_OFFLOAD_ENABLE_DISABLE_CMDID);
	if (ret) {
		ath12k_warn(ar->ab, "u60_wdi3: WMI_IPA_OFFLOAD vdev=%u en=%d failed: %d\n",
			    vdev_id, enable, ret);
		dev_kfree_skb(skb);
		return ret;
	}

	ath12k_info(ar->ab, "u60_wdi3: sent WMI_IPA_OFFLOAD vdev=%u enable=%d\n",
		    vdev_id, enable);
	return 0;
}

void ath12k_u60_wdi3_reserve_tcl_bank(struct ath12k_base *ab)
{
	struct ath12k_dp *dp = ath12k_ab_to_dp(ab);
	u32 bank_config = 0;
	u32 ctrl_reg_val, addr;
	u8 bank_id;
	int i;

	if (!ath12k_u60_is_wcn7850_pci(ab) || dp->num_bank_profiles < 2)
		return;

	/* Program DSCP_TID_MAP table 1 to map all 64 DSCP values to TID 0 (AC_BE).
	 * WDI3 TCL5 runs with TID_OVERWRITE=0; normalizing carrier downlink DSCP
	 * markings (e.g. AF21/EF/CS6 on 5G cellular) to TID 0 keeps hardware-offloaded
	 * flows inside the primary EHT A-MPDU BA window and prevents WCN7850 from
	 * dropping non-zero TIDs when steering to a non-assoc MLO partner link.
	 */
	ctrl_reg_val = ath12k_hif_read32(ab, HAL_SEQ_WCSS_UMAC_TCL_REG +
					 HAL_TCL1_RING_CMN_CTRL_REG);
	ctrl_reg_val |= HAL_TCL1_RING_CMN_CTRL_DSCP_TID_MAP_PROG_EN;
	ath12k_hif_write32(ab, HAL_SEQ_WCSS_UMAC_TCL_REG +
			   HAL_TCL1_RING_CMN_CTRL_REG, ctrl_reg_val);

	addr = HAL_SEQ_WCSS_UMAC_TCL_REG + HAL_TCL1_RING_DSCP_TID_MAP +
	       (4 * 1 * (HAL_DSCP_TID_TBL_SIZE / 4));
	for (i = 0; i < HAL_DSCP_TID_TBL_SIZE; i += 4) {
		ath12k_hif_write32(ab, addr, 0);
		addr += 4;
	}

	ctrl_reg_val = ath12k_hif_read32(ab, HAL_SEQ_WCSS_UMAC_TCL_REG +
					 HAL_TCL1_RING_CMN_CTRL_REG);
	ctrl_reg_val &= ~HAL_TCL1_RING_CMN_CTRL_DSCP_TID_MAP_PROG_EN;
	ath12k_hif_write32(ab, HAL_SEQ_WCSS_UMAC_TCL_REG +
			   HAL_TCL1_RING_CMN_CTRL_REG, ctrl_reg_val);

	bank_id = dp->num_bank_profiles - 1;
	dp->bank_profiles[bank_id].is_configured = true;
	dp->bank_profiles[bank_id].num_users = 1;

	bank_config = u32_encode_bits(HAL_TCL_ENCAP_TYPE_ETHERNET,
				      HAL_TX_BANK_CONFIG_ENCAP_TYPE) |
		      u32_encode_bits(1, HAL_TX_BANK_CONFIG_ADDRX_EN) |
		      u32_encode_bits(1, HAL_TX_BANK_CONFIG_ADDRY_EN) |
		      u32_encode_bits(1, HAL_TX_BANK_CONFIG_DSCP_TIP_MAP_ID);
	dp->bank_profiles[bank_id].bank_config = bank_config;

	ath12k_hal_tx_configure_bank_register(ab, bank_config, bank_id);
}

u32 ath12k_u60_wdi3_host_reo_hash_map(struct ath12k_base *ab)
{
	/* Keep SW4 (REO2SW4) excluded from host NAPI hash until WDI3 GSI ch 0 starts */
	return HAL_HASH_ROUTING_RING_SW1 |
	       (HAL_HASH_ROUTING_RING_SW2 << 4) |
	       (HAL_HASH_ROUTING_RING_SW3 << 8) |
	       (HAL_HASH_ROUTING_RING_SW1 << 12) |
	       (HAL_HASH_ROUTING_RING_SW2 << 16) |
	       (HAL_HASH_ROUTING_RING_SW3 << 20) |
	       (HAL_HASH_ROUTING_RING_SW1 << 24) |
	       (HAL_HASH_ROUTING_RING_SW2 << 28);
}

static void ath12k_u60_wdi3_set_reo_remap(struct ath12k_base *ab, bool wdi3_enable)
{
	u32 reo_base = HAL_SEQ_WCSS_UMAC_REO_REG;
	u32 ix0, ix23;

	if (wdi3_enable) {
		ix0 = HAL_HASH_ROUTING_RING_SW1 |
		      (HAL_HASH_ROUTING_RING_SW4 << 4) |
		      (HAL_HASH_ROUTING_RING_SW1 << 8) |
		      (HAL_HASH_ROUTING_RING_SW4 << 12) |
		      (HAL_HASH_ROUTING_RING_SW4 << 16) |
		      (HAL_HASH_ROUTING_RING_REL << 20) |
		      (HAL_HASH_ROUTING_RING_FW << 24) |
		      (HAL_HASH_ROUTING_RING_FW << 28);
		ix23 = HAL_HASH_ROUTING_RING_SW4 |
		       (HAL_HASH_ROUTING_RING_SW4 << 4) |
		       (HAL_HASH_ROUTING_RING_SW4 << 8) |
		       (HAL_HASH_ROUTING_RING_SW4 << 12) |
		       (HAL_HASH_ROUTING_RING_SW4 << 16) |
		       (HAL_HASH_ROUTING_RING_SW4 << 20) |
		       (HAL_HASH_ROUTING_RING_SW4 << 24) |
		       (HAL_HASH_ROUTING_RING_SW4 << 28);
		ath12k_hif_write32(ab, reo_base + HAL_REO1_DEST_RING_CTRL_IX_0, ix0);
	} else {
		ix0 = HAL_HASH_ROUTING_RING_SW1 |
		      (HAL_HASH_ROUTING_RING_SW1 << 4) |
		      (HAL_HASH_ROUTING_RING_SW2 << 8) |
		      (HAL_HASH_ROUTING_RING_SW3 << 12) |
		      (HAL_HASH_ROUTING_RING_SW2 << 16) |
		      (HAL_HASH_ROUTING_RING_REL << 20) |
		      (HAL_HASH_ROUTING_RING_FW << 24) |
		      (HAL_HASH_ROUTING_RING_FW << 28);
		ix23 = ath12k_u60_wdi3_host_reo_hash_map(ab);
		ath12k_hif_write32(ab, reo_base + HAL_REO1_DEST_RING_CTRL_IX_0, ix0);
	}

	ath12k_hif_write32(ab, reo_base + HAL_REO1_DEST_RING_CTRL_IX_2, ix23);
	ath12k_hif_write32(ab, reo_base + HAL_REO1_DEST_RING_CTRL_IX_3, ix23);
}

void ath12k_u60_wdi3_map_reo3(struct ath12k_base *ab)
{
	struct ath12k_dp *dp = ath12k_ab_to_dp(ab);
	struct ath12k_u60_wdi3 *wdi3 = dp->u60_wdi3;
	struct dp_srng *reo3 = &dp->reo_dst_ring[U60_WDI3_REO_DST_IDX];

	if (!wdi3 || wdi3->reo3_mapped || !reo3->vaddr_unaligned)
		return;

	if (!ipa_u60_wdi3_smmu_map(ab->dev, reo3->paddr_unaligned, reo3->size))
		wdi3->reo3_mapped = true;
}

void ath12k_u60_wdi3_unmap_reo3(struct ath12k_base *ab)
{
	struct ath12k_dp *dp = ath12k_ab_to_dp(ab);
	struct ath12k_u60_wdi3 *wdi3 = dp->u60_wdi3;
	struct dp_srng *reo3 = &dp->reo_dst_ring[U60_WDI3_REO_DST_IDX];

	if (!wdi3 || !wdi3->reo3_mapped || !reo3->vaddr_unaligned)
		return;

	ipa_u60_wdi3_smmu_unmap(ab->dev, reo3->paddr_unaligned, reo3->size);
	wdi3->reo3_mapped = false;
}

int ath12k_u60_wdi3_srng_setup(struct ath12k_base *ab)
{
	struct ath12k_dp *dp = ath12k_ab_to_dp(ab);
	struct ath12k_u60_wdi3 *wdi3;
	struct hal_srng *wbm_srng;
	u32 rx_refill_entries = U60_WDI3_RX_REFILL_ENTRIES;
	u32 i, buf_idx = 0;
	int ret;

	if (!ath12k_u60_is_wcn7850_pci(ab))
		return 0;

	if (ab->profile_param)
		rx_refill_entries = max_t(
			u32,
			ath12k_dp_rxdma_buf_ring_size(&ab->profile_param->dp_params),
			U60_WDI3_RX_REFILL_ENTRIES);

	wdi3 = kzalloc(sizeof(*wdi3), GFP_KERNEL);
	if (!wdi3)
		return -ENOMEM;

	wdi3->ab = ab;
	wdi3->ipa_bank_id = dp->num_bank_profiles - 1;
	init_completion(&wdi3->hw_mode_done);
	dp->u60_wdi3 = wdi3;

	/* 1. Allocate dedicated WDI3 SRNG rings: TCL5, WBM2SW6, SW2RXDMA_BUF2 */
	ret = ath12k_dp_srng_setup(ab, &wdi3->tcl_data_ring, HAL_TCL_DATA,
				   U60_WDI3_TCL_RING_NUM, 0,
				   U60_WDI3_TX_RING_ENTRIES);
	if (ret) {
		ath12k_warn(ab, "u60_wdi3: failed to setup TCL5: %d\n", ret);
		goto err_clean;
	}

	ret = ath12k_dp_srng_setup(ab, &wdi3->tx_comp_ring, HAL_WBM2SW_RELEASE,
				   U60_WDI3_WBM_RING_NUM, 0,
				   U60_WDI3_TX_RING_ENTRIES);
	if (ret) {
		ath12k_warn(ab, "u60_wdi3: failed to setup WBM2SW6: %d\n", ret);
		goto err_clean;
	}

	ret = ath12k_dp_srng_setup(ab, &wdi3->rx_refill_ring, HAL_RXDMA_BUF,
				   U60_WDI3_RX_REFILL_RING_NUM, 0,
				   rx_refill_entries);
	if (ret) {
		ath12k_warn(ab, "u60_wdi3: failed to setup RXDMA_BUF2: %d\n", ret);
		goto err_clean;
	}

	/* 2. Mirror SRNG buffers + hal.rdp + hal.wrp into IPA WLAN SMMU (0x421) */
	ret = ipa_u60_wdi3_smmu_map(ab->dev, wdi3->tcl_data_ring.paddr_unaligned,
				    wdi3->tcl_data_ring.size);
	if (ret)
		goto err_clean;

	ret = ipa_u60_wdi3_smmu_map(ab->dev, wdi3->tx_comp_ring.paddr_unaligned,
				    wdi3->tx_comp_ring.size);
	if (ret)
		goto err_unmap_tcl;

	ret = ipa_u60_wdi3_smmu_map(ab->dev, wdi3->rx_refill_ring.paddr_unaligned,
				    wdi3->rx_refill_ring.size);
	if (ret)
		goto err_unmap_wbm;

	if (ab->hal.rdp.vaddr) {
		ret = ipa_u60_wdi3_smmu_map(ab->dev, ab->hal.rdp.paddr,
					    sizeof(u32) * HAL_SRNG_RING_ID_MAX);
		if (ret)
			goto err_unmap_refill;
		wdi3->rdp_mapped = true;
	}

	if (ab->hal.wrp.vaddr) {
		ret = ipa_u60_wdi3_smmu_map(ab->dev, ab->hal.wrp.paddr,
					    sizeof(u32) * (HAL_SRNG_NUM_PMAC_RINGS + HAL_SRNG_NUM_DMAC_RINGS));
		if (ret)
			goto err_unmap_rdp;
		wdi3->wrp_mapped = true;
	}

	/* 3. Allocate 1007 2048B TX buffers (504 coherent 4KB pages) & pre-fill WBM2SW6 */
	wbm_srng = &ab->hal.srng_list[wdi3->tx_comp_ring.ring_id];

	for (i = 0; i < U60_WDI3_TX_PAGES; i++) {
		dma_addr_t paddr;
		void *vaddr = dma_alloc_coherent(ab->dev, PAGE_SIZE, &paddr, GFP_KERNEL);
		u32 sub;

		if (!vaddr) {
			ret = -ENOMEM;
			goto err_free_tx_pages;
		}
		ret = ipa_u60_wdi3_smmu_map(ab->dev, paddr, PAGE_SIZE);
		if (ret) {
			dma_free_coherent(ab->dev, PAGE_SIZE, vaddr, paddr);
			goto err_free_tx_pages;
		}

		wdi3->tx_pages[i].vaddr = vaddr;
		wdi3->tx_pages[i].paddr = paddr;
		wdi3->num_tx_pages = i + 1;

		for (sub = 0; sub < 2 && buf_idx < U60_WDI3_TX_PREALLOC_BUFS; sub++, buf_idx++) {
			u32 *desc = wbm_srng->ring_base_vaddr +
				    (buf_idx * wbm_srng->entry_size);
			dma_addr_t buf_iova = paddr + sub * U60_WDI3_TX_BUF_SZ;

			memset(desc, 0, wbm_srng->entry_size * sizeof(u32));
			ath12k_hal_rx_buf_addr_info_set(&ab->hal,
							(struct ath12k_buffer_addr *)desc,
							buf_iova, buf_idx,
							HAL_RX_BUF_RBM_SW6_BM);
		}
	}

	wbm_srng->u.dst_ring.cached_hp = U60_WDI3_TX_PREALLOC_BUFS * wbm_srng->entry_size;
	if (wbm_srng->u.dst_ring.hp_addr)
		*wbm_srng->u.dst_ring.hp_addr = wbm_srng->u.dst_ring.cached_hp;
	dma_wmb();
	ath12k_hif_write32(ab, wbm_srng->hwreg_base[HAL_SRNG_REG_GRP_R2],
			   wbm_srng->u.dst_ring.cached_hp);

	ath12k_info(ab,
		    "u60_wdi3: setup TCL5/WBM2SW6(%u bufs, cached_hp=%u)/RXDMA_BUF2(%u entries) & 0x421 SMMU ok\n",
		    buf_idx, wbm_srng->u.dst_ring.cached_hp, rx_refill_entries);
	return 0;

err_free_tx_pages:
	for (i = 0; i < wdi3->num_tx_pages; i++) {
		ipa_u60_wdi3_smmu_unmap(ab->dev, wdi3->tx_pages[i].paddr, PAGE_SIZE);
		dma_free_coherent(ab->dev, PAGE_SIZE,
				  wdi3->tx_pages[i].vaddr, wdi3->tx_pages[i].paddr);
	}
	wdi3->num_tx_pages = 0;
	if (wdi3->wrp_mapped) {
		ipa_u60_wdi3_smmu_unmap(ab->dev, ab->hal.wrp.paddr,
					sizeof(u32) * (HAL_SRNG_NUM_PMAC_RINGS + HAL_SRNG_NUM_DMAC_RINGS));
		wdi3->wrp_mapped = false;
	}
err_unmap_rdp:
	if (wdi3->rdp_mapped) {
		ipa_u60_wdi3_smmu_unmap(ab->dev, ab->hal.rdp.paddr,
					sizeof(u32) * HAL_SRNG_RING_ID_MAX);
		wdi3->rdp_mapped = false;
	}
err_unmap_refill:
	ipa_u60_wdi3_smmu_unmap(ab->dev, wdi3->rx_refill_ring.paddr_unaligned,
				wdi3->rx_refill_ring.size);
err_unmap_wbm:
	ipa_u60_wdi3_smmu_unmap(ab->dev, wdi3->tx_comp_ring.paddr_unaligned,
				wdi3->tx_comp_ring.size);
err_unmap_tcl:
	ipa_u60_wdi3_smmu_unmap(ab->dev, wdi3->tcl_data_ring.paddr_unaligned,
				wdi3->tcl_data_ring.size);
err_clean:
	ath12k_dp_srng_cleanup(ab, &wdi3->rx_refill_ring);
	ath12k_dp_srng_cleanup(ab, &wdi3->tx_comp_ring);
	ath12k_dp_srng_cleanup(ab, &wdi3->tcl_data_ring);
	dp->u60_wdi3 = NULL;
	kfree(wdi3);
	return ret;
}

void ath12k_u60_wdi3_srng_cleanup(struct ath12k_base *ab)
{
	struct ath12k_dp *dp = ath12k_ab_to_dp(ab);
	struct ath12k_u60_wdi3 *wdi3 = dp->u60_wdi3;
	u32 i;

	if (!wdi3)
		return;

	ipa_u60_wdi3_unregister_wlan(ab);

	if (wdi3->gsi_db_mapped) {
		dma_unmap_resource(ab->dev, wdi3->gsi_db_page_iova, PAGE_SIZE,
				   DMA_BIDIRECTIONAL, DMA_ATTR_SKIP_CPU_SYNC);
		wdi3->gsi_db_mapped = false;
	}

	ath12k_u60_wdi3_unmap_reo3(ab);

	for (i = 0; i < wdi3->num_tx_pages; i++) {
		ipa_u60_wdi3_smmu_unmap(ab->dev, wdi3->tx_pages[i].paddr, PAGE_SIZE);
		dma_free_coherent(ab->dev, PAGE_SIZE,
				  wdi3->tx_pages[i].vaddr, wdi3->tx_pages[i].paddr);
	}
	wdi3->num_tx_pages = 0;

	if (wdi3->wrp_mapped)
		ipa_u60_wdi3_smmu_unmap(ab->dev, ab->hal.wrp.paddr,
					sizeof(u32) * (HAL_SRNG_NUM_PMAC_RINGS + HAL_SRNG_NUM_DMAC_RINGS));
	if (wdi3->rdp_mapped)
		ipa_u60_wdi3_smmu_unmap(ab->dev, ab->hal.rdp.paddr,
					sizeof(u32) * HAL_SRNG_RING_ID_MAX);

	ipa_u60_wdi3_smmu_unmap(ab->dev, wdi3->rx_refill_ring.paddr_unaligned,
				wdi3->rx_refill_ring.size);
	ipa_u60_wdi3_smmu_unmap(ab->dev, wdi3->tx_comp_ring.paddr_unaligned,
				wdi3->tx_comp_ring.size);
	ipa_u60_wdi3_smmu_unmap(ab->dev, wdi3->tcl_data_ring.paddr_unaligned,
				wdi3->tcl_data_ring.size);

	ath12k_dp_srng_cleanup(ab, &wdi3->rx_refill_ring);
	ath12k_dp_srng_cleanup(ab, &wdi3->tx_comp_ring);
	ath12k_dp_srng_cleanup(ab, &wdi3->tcl_data_ring);

	dp->u60_wdi3 = NULL;
	kfree(wdi3);
}

static void ath12k_u60_wdi3_program_gsi_db_addrs(struct ath12k_base *ab)
{
	struct ath12k_dp *dp = ath12k_ab_to_dp(ab);
	struct ath12k_u60_wdi3 *wdi3 = dp->u60_wdi3;
	struct ath12k_hal *hal = &ab->hal;
	struct hal_srng *wbm_srng, *reo_srng;
	u32 hp_lsb_off, hp_msb_off, reg_base;

	if (!wdi3 || !wdi3->gsi_db_mapped)
		return;

	hp_lsb_off = hal->regs->reo1_ring_hp_addr_lsb - hal->regs->reo1_ring_base_lsb;
	hp_msb_off = hal->regs->reo1_ring_hp_addr_msb - hal->regs->reo1_ring_base_lsb;

	wbm_srng = &hal->srng_list[wdi3->tx_comp_ring.ring_id];
	reo_srng = &hal->srng_list[dp->reo_dst_ring[U60_WDI3_REO_DST_IDX].ring_id];

	reg_base = wbm_srng->hwreg_base[HAL_SRNG_REG_GRP_R0];
	ath12k_hif_write32(ab, reg_base + hp_lsb_off, lower_32_bits(wdi3->tx_db_iova));
	ath12k_hif_write32(ab, reg_base + hp_msb_off, upper_32_bits(wdi3->tx_db_iova));

	reg_base = reo_srng->hwreg_base[HAL_SRNG_REG_GRP_R0];
	ath12k_hif_write32(ab, reg_base + hp_lsb_off, lower_32_bits(wdi3->rx_db_iova));
	ath12k_hif_write32(ab, reg_base + hp_msb_off, upper_32_bits(wdi3->rx_db_iova));
}

static int ath12k_u60_wdi3_on_pipes_activated(void *priv,
					      phys_addr_t rx_gsi_db_pa,
					      phys_addr_t tx_gsi_db_pa,
					      void __iomem *tx_gsi_db_iomem)
{
	struct ath12k_base *ab = priv;
	struct ath12k_dp *dp = ath12k_ab_to_dp(ab);
	struct ath12k_u60_wdi3 *wdi3 = dp->u60_wdi3;
	struct ath12k_hal *hal = &ab->hal;
	struct hal_srng *wbm_srng;
	phys_addr_t db_page_pa = ALIGN_DOWN(rx_gsi_db_pa, PAGE_SIZE);
	u32 vid;

	if (!wdi3)
		return -ENODEV;

	if (ALIGN_DOWN(tx_gsi_db_pa, PAGE_SIZE) != db_page_pa)
		return -EINVAL;

	if (!wdi3->gsi_db_mapped) {
		wdi3->gsi_db_page_iova = dma_map_resource(ab->dev, db_page_pa,
							  PAGE_SIZE,
							  DMA_BIDIRECTIONAL,
							  DMA_ATTR_SKIP_CPU_SYNC);
		if (dma_mapping_error(ab->dev, wdi3->gsi_db_page_iova)) {
			ath12k_err(ab, "u60_wdi3: dma_map_resource GSI doorbell failed\n");
			return -EIO;
		}
		wdi3->gsi_db_mapped = true;
	}

	wdi3->rx_db_iova = wdi3->gsi_db_page_iova + (rx_gsi_db_pa & ~PAGE_MASK);
	wdi3->tx_db_iova = wdi3->gsi_db_page_iova + (tx_gsi_db_pa & ~PAGE_MASK);
	wbm_srng = &hal->srng_list[wdi3->tx_comp_ring.ring_id];

	/* 1. Ensure MHI stays pinned in M0 while GSI drives BAR0 shadow doorbells */
	ath12k_hif_set_mhi_pinned(ab, true);

	/* 2. Point WBM2SW6 & REO2SW4 HP writeback to GSI ch 3 / ch 0 doorbells & ring initial HP */
	ath12k_u60_wdi3_program_gsi_db_addrs(ab);
	ath12k_hif_write32(ab, wbm_srng->hwreg_base[HAL_SRNG_REG_GRP_R2],
			   wbm_srng->u.dst_ring.cached_hp);
	iowrite32(wbm_srng->u.dst_ring.cached_hp, tx_gsi_db_iomem);

	/* 2. Refresh dedicated Ethernet TCL bank & remap REO IX0/IX2/IX3 to REO2SW4 (SW4) */
	WRITE_ONCE(wdi3->hif_suspended, false);
	ath12k_u60_wdi3_reserve_tcl_bank(ab);
	ath12k_u60_wdi3_set_reo_remap(ab, true);
	WRITE_ONCE(wdi3->pipes_activated, true);

	/* 3. Notify FW for any AP vdevs that started before IPA became ready */
	for (vid = 0; vid < 16; vid++) {
		if ((wdi3->active_ap_vdev_mask & BIT(vid)) &&
		    !(wdi3->offload_sent_vdev_mask & BIT(vid)) &&
		    wdi3->ap_ar[vid]) {
			if (!ath12k_u60_wmi_send_ipa_offload(wdi3->ap_ar[vid],
							     vid, true))
				wdi3->offload_sent_vdev_mask |= BIT(vid);
		}
	}

	if (READ_ONCE(dp->u60_rx_works_ready) &&
	    !test_bit(ATH12K_FLAG_CRASH_FLUSH, &ab->dev_flags))
		mod_delayed_work(system_wq, &dp->u60_rx_refill_work,
				 msecs_to_jiffies(50));

	ath12k_info(ab,
		    "u60_wdi3: wired WBM2SW6->GSI_DB(0x%llx hp=%u) & REO2SW4->GSI_DB(0x%llx)\n",
		    (unsigned long long)wdi3->tx_db_iova, wbm_srng->u.dst_ring.cached_hp,
		    (unsigned long long)wdi3->rx_db_iova);
	return 0;
}

static void ath12k_u60_wdi3_on_pipes_paused(void *priv)
{
	struct ath12k_base *ab = priv;
	struct ath12k_dp *dp = ath12k_ab_to_dp(ab);
	struct ath12k_u60_wdi3 *wdi3 = dp->u60_wdi3;

	if (!wdi3 || !wdi3->pipes_activated)
		return;

	if (!test_bit(ATH12K_FLAG_CRASH_FLUSH, &ab->dev_flags) &&
	    !wdi3->hif_suspended && wdi3->active_ap_vdev_mask != 0)
		ath12k_u60_wdi3_set_reo_remap(ab, false);
}

static void ath12k_u60_wdi3_on_pipes_resumed(void *priv)
{
	struct ath12k_base *ab = priv;
	struct ath12k_dp *dp = ath12k_ab_to_dp(ab);
	struct ath12k_u60_wdi3 *wdi3 = dp->u60_wdi3;

	if (!wdi3)
		return;

	WRITE_ONCE(wdi3->hif_suspended, false);
	if (!wdi3->pipes_activated)
		return;

	if (!test_bit(ATH12K_FLAG_CRASH_FLUSH, &ab->dev_flags) &&
	    wdi3->active_ap_vdev_mask != 0) {
		ath12k_hif_set_mhi_pinned(ab, true);
		ath12k_u60_wdi3_program_gsi_db_addrs(ab);
		ath12k_u60_wdi3_reserve_tcl_bank(ab);
		ath12k_u60_wdi3_set_reo_remap(ab, true);
	}
	if (READ_ONCE(dp->u60_rx_works_ready) &&
	    !test_bit(ATH12K_FLAG_CRASH_FLUSH, &ab->dev_flags))
		mod_delayed_work(system_wq, &dp->u60_rx_refill_work,
				 msecs_to_jiffies(10));
}

static void ath12k_u60_wdi3_on_pipes_deactivated(void *priv)
{
	struct ath12k_base *ab = priv;
	struct ath12k_dp *dp = ath12k_ab_to_dp(ab);
	struct ath12k_u60_wdi3 *wdi3 = dp->u60_wdi3;

	if (!wdi3 || !wdi3->pipes_activated)
		return;

	WRITE_ONCE(wdi3->pipes_activated, false);
	if (!test_bit(ATH12K_FLAG_CRASH_FLUSH, &ab->dev_flags) &&
	    !wdi3->hif_suspended && wdi3->active_ap_vdev_mask != 0)
		ath12k_u60_wdi3_set_reo_remap(ab, false);
}

static u32 ath12k_u60_srng_src_sample(struct hal_srng *srng, bool *valid)
{
	u32 hp, tp, rsz, esz;

	if (!srng)
		return 0;
	esz = srng->entry_size;
	rsz = srng->ring_size;
	if (!esz || !rsz ||
	    !srng->u.src_ring.hp_addr ||
	    !srng->u.src_ring.tp_addr)
		return 0;

	hp = READ_ONCE(*srng->u.src_ring.hp_addr);
	tp = READ_ONCE(*srng->u.src_ring.tp_addr);
	if (unlikely(hp >= rsz || tp >= rsz))
		return 0;

	if (valid)
		*valid = !(hp % esz || tp % esz);
	if (hp >= tp)
		return (hp - tp) / esz;
	return (rsz - tp + hp) / esz;
}

static u32 ath12k_u60_srng_src_queued(struct hal_srng *srng)
{
	return ath12k_u60_srng_src_sample(srng, NULL);
}

u32 ath12k_u60_wdi3_rx_buf2_sample(struct ath12k_dp *dp, bool *active_valid)
{
	struct ath12k_u60_wdi3 *wdi3 = dp ? dp->u60_wdi3 : NULL;
	struct hal_srng *srng;

	if (active_valid)
		*active_valid = false;
	if (!wdi3 || !wdi3->rx_refill_ring.vaddr_unaligned)
		return 0;

	srng = &wdi3->ab->hal.srng_list[wdi3->rx_refill_ring.ring_id];
	/* Activation survives a pause. IPA clears pipes_active on pause. */
	if (active_valid && (!READ_ONCE(wdi3->pipes_activated) ||
			     READ_ONCE(wdi3->hif_suspended) ||
			     !ipa_u60_wdi3_pipes_active()))
		active_valid = NULL;
	return ath12k_u60_srng_src_sample(srng, active_valid);
}

u32 ath12k_u60_wdi3_rx_buf2_queued(struct ath12k_dp *dp)
{
	return ath12k_u60_wdi3_rx_buf2_sample(dp, NULL);
}
EXPORT_SYMBOL(ath12k_u60_wdi3_rx_buf2_queued);

#define U60_WDI3_RX_MAX_HYDRATED	11520
#define U60_WDI3_RX_MIN_DESC_CAP	1792

static bool ath12k_u60_wdi3_rx_needs_hydration(struct ath12k_dp *dp)
{
	struct ath12k_base *ab = dp ? dp->ab : NULL;
	int desc_cap, max_hyd;

	if (!ab)
		return false;
	if (atomic_read(&dp->u60_rx_refill_deficit) > 0)
		return true;

	desc_cap = max_t(int,
			 (int)ath12k_dp_rx_desc_count(&ab->profile_param->dp_params) - 512,
			 U60_WDI3_RX_MIN_DESC_CAP);
	max_hyd = min_t(int, U60_WDI3_RX_MAX_HYDRATED, desc_cap);
	return atomic_read(&dp->u60_rx_hydrated) < max_hyd;
}

bool ath12k_u60_wdi3_should_watch_rx_rings(struct ath12k_dp *dp)
{
	struct ath12k_u60_wdi3 *wdi3 = dp ? dp->u60_wdi3 : NULL;

	if (!wdi3 || !wdi3->rx_refill_ring.vaddr_unaligned)
		return false;
	return READ_ONCE(wdi3->pipes_activated) &&
	       !READ_ONCE(wdi3->hif_suspended) &&
	       READ_ONCE(wdi3->active_ap_vdev_mask) != 0 &&
	       ipa_u60_wdi3_pipes_active() &&
	       ath12k_u60_wdi3_rx_needs_hydration(dp);
}
EXPORT_SYMBOL(ath12k_u60_wdi3_should_watch_rx_rings);

static void ath12k_u60_wdi3_dump_wlan_rings(void *priv, struct seq_file *m)
{
	struct ath12k_base *ab = priv;
	struct ath12k_dp *dp;
	struct ath12k_u60_wdi3 *wdi3;
	struct ath12k_hal *hal;
	struct hal_srng *tcl_srng, *wbm_srng, *reo_srng, *err_srng;
	struct hal_srng *buf0_srng, *buf2_srng;
	u32 hp_lsb_off, hp_msb_off, r0, r2;
	const u32 *d;

	if (!ab || !m || test_bit(ATH12K_FLAG_CRASH_FLUSH, &ab->dev_flags))
		return;
	dp = ath12k_ab_to_dp(ab);
	wdi3 = dp ? dp->u60_wdi3 : NULL;
	if (!wdi3 || wdi3->hif_suspended)
		return;

	hal = &ab->hal;
	hp_lsb_off = hal->regs->reo1_ring_hp_addr_lsb - hal->regs->reo1_ring_base_lsb;
	hp_msb_off = hal->regs->reo1_ring_hp_addr_msb - hal->regs->reo1_ring_base_lsb;

	tcl_srng = &hal->srng_list[wdi3->tcl_data_ring.ring_id];
	wbm_srng = &hal->srng_list[wdi3->tx_comp_ring.ring_id];
	reo_srng = &hal->srng_list[dp->reo_dst_ring[U60_WDI3_REO_DST_IDX].ring_id];
	err_srng = &hal->srng_list[dp->rx_rel_ring.ring_id];
	buf0_srng = &hal->srng_list[dp->rx_refill_buf_ring.refill_buf_ring.ring_id];
	buf2_srng = &hal->srng_list[wdi3->rx_refill_ring.ring_id];

	if (!wdi3->active_ap_vdev_mask) {
		seq_printf(m, "wlan_rxbuf_rings: buf0_entries=%u buf0_wrp=%u buf0_rdp=%u buf0_q=%u buf2_entries=%u buf2_wrp=%u buf2_rdp=%u buf2_q=%u (umac_idle=1)\n",
			   buf0_srng->num_entries,
			   buf0_srng->u.src_ring.hp_addr ? READ_ONCE(*buf0_srng->u.src_ring.hp_addr) : 0xdeadbeefU,
			   buf0_srng->u.src_ring.tp_addr ? READ_ONCE(*buf0_srng->u.src_ring.tp_addr) : 0xdeadbeefU,
			   ath12k_u60_srng_src_queued(buf0_srng),
			   buf2_srng->num_entries,
			   buf2_srng->u.src_ring.hp_addr ? READ_ONCE(*buf2_srng->u.src_ring.hp_addr) : 0xdeadbeefU,
			   buf2_srng->u.src_ring.tp_addr ? READ_ONCE(*buf2_srng->u.src_ring.tp_addr) : 0xdeadbeefU,
			   ath12k_u60_srng_src_queued(buf2_srng));
		return;
	}

	r0 = tcl_srng->hwreg_base[HAL_SRNG_REG_GRP_R0];
	r2 = tcl_srng->hwreg_base[HAL_SRNG_REG_GRP_R2];
	seq_printf(m,
		   "wlan_tcl5_hw: paddr=0x%llx r0_lsb=0x%08x r0_msb=0x%08x id=0x%08x st=0x%08x misc=0x%08x r2_hp=%u r2_tp=%u rdp_tp=%u sh_hp=%u\n",
		   (unsigned long long)tcl_srng->ring_base_paddr,
		   ath12k_hif_read32(ab, r0 + 0x00),
		   ath12k_hif_read32(ab, r0 + 0x04),
		   ath12k_hif_read32(ab, r0 + 0x08),
		   ath12k_hif_read32(ab, r0 + 0x0c),
		   ath12k_hif_read32(ab, r0 + 0x10),
		   ath12k_hif_read32(ab, r2 + 0x00),
		   ath12k_hif_read32(ab, r2 + 0x04),
		   tcl_srng->u.src_ring.tp_addr ? READ_ONCE(*tcl_srng->u.src_ring.tp_addr) : 0xdeadbeefU,
		   tcl_srng->u.src_ring.hp_addr ? ioread32((void __iomem *)tcl_srng->u.src_ring.hp_addr) : 0xdeadbeefU);

	r0 = wbm_srng->hwreg_base[HAL_SRNG_REG_GRP_R0];
	r2 = wbm_srng->hwreg_base[HAL_SRNG_REG_GRP_R2];
	seq_printf(m,
		   "wlan_wbm6_hw: paddr=0x%llx r0_lsb=0x%08x r0_msb=0x%08x misc=0x%08x hp_addr=0x%08x_%08x r2_hp=%u r2_tp=%u sh_tp=%u\n",
		   (unsigned long long)wbm_srng->ring_base_paddr,
		   ath12k_hif_read32(ab, r0 + 0x00),
		   ath12k_hif_read32(ab, r0 + 0x04),
		   ath12k_hif_read32(ab, r0 + 0x10),
		   ath12k_hif_read32(ab, r0 + hp_msb_off),
		   ath12k_hif_read32(ab, r0 + hp_lsb_off),
		   ath12k_hif_read32(ab, r2 + 0x00),
		   ath12k_hif_read32(ab, r2 + 0x04),
		   wbm_srng->u.dst_ring.tp_addr ? ioread32((void __iomem *)wbm_srng->u.dst_ring.tp_addr) : 0xdeadbeefU);

	r0 = reo_srng->hwreg_base[HAL_SRNG_REG_GRP_R0];
	r2 = reo_srng->hwreg_base[HAL_SRNG_REG_GRP_R2];
	seq_printf(m, "wlan_reo4_hw: hp_addr=0x%08x_%08x r2_hp=%u r2_tp=%u ix2=0x%08x wbm3_err_hp=%u wbm3_err_tp=%u bank6=0x%08x cc_cfg=0x%08x\n",
		   ath12k_hif_read32(ab, r0 + hp_msb_off),
		   ath12k_hif_read32(ab, r0 + hp_lsb_off),
		   ath12k_hif_read32(ab, r2 + 0x00),
		   ath12k_hif_read32(ab, r2 + 0x04),
		   ath12k_hif_read32(ab, HAL_SEQ_WCSS_UMAC_REO_REG + HAL_REO1_DEST_RING_CTRL_IX_2),
		   ath12k_hif_read32(ab, err_srng->hwreg_base[HAL_SRNG_REG_GRP_R2] + 0x00),
		   ath12k_hif_read32(ab, err_srng->hwreg_base[HAL_SRNG_REG_GRP_R2] + 0x04),
		   ath12k_hif_read32(ab, HAL_TCL_SW_CONFIG_BANK_ADDR + 4 * wdi3->ipa_bank_id),
		   ath12k_hif_read32(ab, HAL_SEQ_WCSS_UMAC_WBM_REG + HAL_WBM_SW_COOKIE_CONVERT_CFG));
	r2 = buf2_srng->hwreg_base[HAL_SRNG_REG_GRP_R2];
	seq_printf(m, "wlan_rxbuf_rings: buf0_entries=%u buf0_wrp=%u buf0_rdp=%u buf0_q=%u buf2_entries=%u buf2_wrp=%u buf2_rdp=%u buf2_q=%u buf2_r2_hp=%u buf2_r2_tp=%u\n",
		   buf0_srng->num_entries,
		   buf0_srng->u.src_ring.hp_addr ? READ_ONCE(*buf0_srng->u.src_ring.hp_addr) : 0xdeadbeefU,
		   buf0_srng->u.src_ring.tp_addr ? READ_ONCE(*buf0_srng->u.src_ring.tp_addr) : 0xdeadbeefU,
		   ath12k_u60_srng_src_queued(buf0_srng),
		   buf2_srng->num_entries,
		   buf2_srng->u.src_ring.hp_addr ? READ_ONCE(*buf2_srng->u.src_ring.hp_addr) : 0xdeadbeefU,
		   buf2_srng->u.src_ring.tp_addr ? READ_ONCE(*buf2_srng->u.src_ring.tp_addr) : 0xdeadbeefU,
		   ath12k_u60_srng_src_queued(buf2_srng),
		   ath12k_hif_read32(ab, r2 + 0x00),
		   ath12k_hif_read32(ab, r2 + 0x04));

	if (tcl_srng->ring_base_vaddr) {
		d = (const u32 *)tcl_srng->ring_base_vaddr;
		seq_printf(m, "tcl5_desc0: %08x %08x %08x %08x %08x %08x %08x %08x\n",
			   d[0], d[1], d[2], d[3], d[4], d[5], d[6], d[7]);
		seq_printf(m, "tcl5_desc1: %08x %08x %08x %08x %08x %08x %08x %08x\n",
			   d[8], d[9], d[10], d[11], d[12], d[13], d[14], d[15]);
	}
	if (wbm_srng->ring_base_vaddr) {
		d = (const u32 *)wbm_srng->ring_base_vaddr;
		seq_printf(m, "wbm6_desc0: %08x %08x %08x %08x %08x %08x %08x %08x\n",
			   d[0], d[1], d[2], d[3], d[4], d[5], d[6], d[7]);
	}
	if (wdi3->num_tx_pages > 0 && wdi3->tx_pages[0].vaddr) {
		d = (const u32 *)wdi3->tx_pages[0].vaddr;
		seq_printf(m, "tx_buf0_paddr=0x%llx data: %08x %08x %08x %08x %08x %08x %08x %08x\n",
			   (unsigned long long)wdi3->tx_pages[0].paddr,
			   d[0], d[1], d[2], d[3], d[4], d[5], d[6], d[7]);
	}
	ath12k_mac_u60_dump_mlo_diag(ab, m);
}

static void ath12k_u60_wdi3_on_rx_peer_pkt(void *priv, u8 vdev_id, u16 peer_id)
{
	struct ath12k_base *ab = priv;
	struct ath12k_dp *dp;
	struct ath12k_u60_wdi3 *wdi3;

	if (unlikely(!ab))
		return;
	ath12k_mac_u60_notify_wdi3_rx_peer(ab, vdev_id, peer_id);

	dp = ath12k_ab_to_dp(ab);
	wdi3 = dp ? dp->u60_wdi3 : NULL;
	if (wdi3 && READ_ONCE(dp->u60_rx_works_ready) &&
	    !READ_ONCE(wdi3->hif_suspended) &&
	    !test_bit(ATH12K_FLAG_CRASH_FLUSH, &ab->dev_flags) &&
	    ath12k_u60_wdi3_rx_needs_hydration(dp)) {
		struct hal_srng *b0 =
			&ab->hal.srng_list[dp->rx_refill_buf_ring.refill_buf_ring.ring_id];
		struct hal_srng *b2 =
			&ab->hal.srng_list[wdi3->rx_refill_ring.ring_id];
		u32 q0 = ath12k_u60_srng_src_queued(b0);
		u32 q2 = ath12k_u60_srng_src_queued(b2);

		if ((q0 < 512 || (q0 + q2) < 1024) &&
		    !delayed_work_pending(&dp->u60_rx_refill_work))
			mod_delayed_work(system_wq, &dp->u60_rx_refill_work, 0);
	}
}

void ath12k_u60_wdi3_pre_suspend(struct ath12k_base *ab)
{
	struct ath12k_dp *dp;
	struct ath12k_u60_wdi3 *wdi3;

	if (!ab)
		return;
	dp = ath12k_ab_to_dp(ab);
	if (dp && READ_ONCE(dp->u60_rx_works_ready))
		cancel_delayed_work_sync(&dp->u60_rx_refill_work);
	wdi3 = dp ? dp->u60_wdi3 : NULL;
	if (!wdi3)
		return;

	/*
	 * Note: u60_wdi3_pm_notify(PM_SUSPEND_PREPARE) has ALREADY stopped and
	 * torn down GSI WDI3 channels (ch 0 & ch 3) and restored WCN7850 REO
	 * remap BEFORE dpm_suspend() began (while both IPA clocks and WCN7850
	 * BAR0 were guaranteed awake). Do NOT touch IPA/GSI MMIO here because
	 * 1e00000.ipa suspends before 0000:01:00.0 in dpm_list.
	 */
	WRITE_ONCE(wdi3->hif_suspended, true);
}

void ath12k_u60_wdi3_pre_reset(struct ath12k_base *ab)
{
	struct ath12k_dp *dp;
	struct ath12k_u60_wdi3 *wdi3;

	if (!ab)
		return;
	dp = ath12k_ab_to_dp(ab);
	if (dp && READ_ONCE(dp->u60_rx_works_ready))
		cancel_delayed_work_sync(&dp->u60_rx_refill_work);
	wdi3 = dp ? dp->u60_wdi3 : NULL;
	if (!wdi3)
		return;

	/*
	 * Stop & unmap IPA GSI ch 0 & ch 3 BEFORE ath12k_hif_power_down() cuts
	 * WCN7850 PCIe BAR0 power (preventing GSI doorbell writes to dead BAR0
	 * MMIO -> ARM64 SError), while skipping any REO BAR0 writes onto a
	 * crashed/resetting WCN7850 target.
	 */
	WRITE_ONCE(wdi3->hif_suspended, true);
	WRITE_ONCE(wdi3->pipes_activated, false);
	wdi3->active_ap_vdev_mask = 0;
	wdi3->offload_sent_vdev_mask = 0;
	memset(wdi3->ap_ar, 0, sizeof(wdi3->ap_ar));
	wdi3->dbs_hw_mode_set = false;
	ipa_u60_wdi3_unregister_wlan(ab);
}
EXPORT_SYMBOL(ath12k_u60_wdi3_pre_reset);

int ath12k_u60_wdi3_htt_setup(struct ath12k_base *ab)
{
	struct ath12k_dp *dp = ath12k_ab_to_dp(ab);
	struct ath12k_u60_wdi3 *wdi3 = dp->u60_wdi3;
	struct hal_srng *tcl_srng, *wbm_srng, *reo_srng, *refill_srng;
	struct ipa_u60_wdi3_wlan_params params = {};
	phys_addr_t bar0_pa;
	int ret;

	if (!wdi3)
		return 0;

	WRITE_ONCE(wdi3->hif_suspended, false);
	wdi3->offload_sent_vdev_mask = 0;
	ath12k_u60_wdi3_map_reo3(ab);

	/* 1. Send HTT_SRING_SETUP for HTT_HOST2_TO_FW_RXBUF_RING (SW2RXDMA_BUF2) */
	ret = ath12k_dp_tx_htt_srng_setup(ab, wdi3->rx_refill_ring.ring_id,
					  0, HAL_RXDMA_BUF);
	if (ret) {
		ath12k_warn(ab, "u60_wdi3: failed HTT setup for RXDMA_BUF2: %d\n", ret);
		return ret;
	}

	/*
	 * 2. Compute PCIe BAR0 shadow doorbell PAs (ath12k_hal_srng_shadow_config
	 *    has already assigned shadow registers in ab->mem for TCL5, WBM2SW6, REO2SW4).
	 */
	bar0_pa = pci_resource_start(to_pci_dev(ab->dev), 0);
	tcl_srng = &ab->hal.srng_list[wdi3->tcl_data_ring.ring_id];
	wbm_srng = &ab->hal.srng_list[wdi3->tx_comp_ring.ring_id];
	reo_srng = &ab->hal.srng_list[dp->reo_dst_ring[U60_WDI3_REO_DST_IDX].ring_id];
	refill_srng = &ab->hal.srng_list[wdi3->rx_refill_ring.ring_id];

	if (!tcl_srng->u.src_ring.hp_addr ||
	    !wbm_srng->u.dst_ring.tp_addr ||
	    !reo_srng->u.dst_ring.tp_addr ||
	    !ath12k_hal_srng_get_hp_addr(ab, refill_srng)) {
		ath12k_err(ab, "u60_wdi3: missing SRNG shadow/wrp doorbell pointers\n");
		return -EINVAL;
	}

	ath12k_info(ab,
		    "u60_wdi3: shadow offsets tcl5_hp=0x%lx wbm6_tp=0x%lx reo4_tp=0x%lx shadow_cnt=%u\n",
		    (unsigned long)tcl_srng->u.src_ring.hp_addr - (unsigned long)ab->mem,
		    (unsigned long)wbm_srng->u.dst_ring.tp_addr - (unsigned long)ab->mem,
		    (unsigned long)reo_srng->u.dst_ring.tp_addr - (unsigned long)ab->mem,
		    ab->hal.num_shadow_reg_configured);

	params.wlan_dev = ab->dev;
	params.priv = ab;

	params.tx_xfer_ring_iova = wbm_srng->ring_base_paddr;
	params.tx_xfer_ring_size = wbm_srng->num_entries * wbm_srng->entry_size * sizeof(u32);
	params.tx_xfer_db_pa = bar0_pa +
		((unsigned long)wbm_srng->u.dst_ring.tp_addr - (unsigned long)ab->mem);

	params.tx_evt_ring_iova = tcl_srng->ring_base_paddr;
	params.tx_evt_ring_size = tcl_srng->num_entries * tcl_srng->entry_size * sizeof(u32);
	params.tx_evt_db_pa = bar0_pa +
		((unsigned long)tcl_srng->u.src_ring.hp_addr - (unsigned long)ab->mem);
	params.tx_bank_id = wdi3->ipa_bank_id;
	params.tx_pmac_id = 0;

	params.rx_xfer_ring_iova = reo_srng->ring_base_paddr;
	params.rx_xfer_ring_size = reo_srng->num_entries * reo_srng->entry_size * sizeof(u32);
	params.rx_xfer_db_pa = bar0_pa +
		((unsigned long)reo_srng->u.dst_ring.tp_addr - (unsigned long)ab->mem);

	params.rx_evt_ring_iova = refill_srng->ring_base_paddr;
	params.rx_evt_ring_size = refill_srng->num_entries * refill_srng->entry_size * sizeof(u32);
	params.rx_evt_db_iova = ath12k_hal_srng_get_hp_addr(ab, refill_srng);
	params.rx_pkt_offset = ab->hal.hal_desc_sz + 2; /* hal_rx_desc_wcn7850 + 2B L3 pad */
	params.rx_metadata_v1a = (dp->peer_metadata_ver == ATH12K_PEER_METADATA_V1A);

	params.on_pipes_activated = ath12k_u60_wdi3_on_pipes_activated;
	params.on_pipes_paused = ath12k_u60_wdi3_on_pipes_paused;
	params.on_pipes_resumed = ath12k_u60_wdi3_on_pipes_resumed;
	params.on_pipes_deactivated = ath12k_u60_wdi3_on_pipes_deactivated;
	params.dump_wlan_rings = ath12k_u60_wdi3_dump_wlan_rings;
	params.on_rx_peer_pkt = ath12k_u60_wdi3_on_rx_peer_pkt;

	ret = ipa_u60_wdi3_register_wlan(&params);
	if (ret)
		ath12k_warn(ab, "u60_wdi3: ipa_u60_wdi3_register_wlan deferred/err: %d\n", ret);

	return 0;
}

void ath12k_u60_wdi3_on_vdev_start(struct ath12k_link_vif *arvif, bool restart)
{
	struct ath12k_vif *ahvif;
	struct ath12k_base *ab;
	struct ath12k_dp *dp;
	struct ath12k_u60_wdi3 *wdi3;
	struct ieee80211_vif *vif;
	struct wireless_dev *wdev;

	if (!arvif || !arvif->ar || !arvif->ahvif)
		return;

	ahvif = arvif->ahvif;
	ab = arvif->ar->ab;
	dp = ath12k_ab_to_dp(ab);
	if (dp && READ_ONCE(dp->u60_rx_works_ready) &&
	    !test_bit(ATH12K_FLAG_CRASH_FLUSH, &ab->dev_flags))
		mod_delayed_work(system_wq, &dp->u60_rx_refill_work,
				 msecs_to_jiffies(150));
	wdi3 = dp->u60_wdi3;
	if (!wdi3)
		return;

	if (ahvif->vdev_type == WMI_VDEV_TYPE_STA) {
		struct ieee80211_bss_conf *bss_conf = NULL;
		const u8 *sta_mac;

		vif = ath12k_ahvif_to_vif(ahvif);
		wdev = ieee80211_vif_to_wdev(vif);
		rcu_read_lock();
		if (arvif->link_id < ARRAY_SIZE(vif->link_conf))
			bss_conf = rcu_dereference(vif->link_conf[arvif->link_id]);
		sta_mac = (bss_conf && is_valid_ether_addr(bss_conf->addr)) ?
			  bss_conf->addr : vif->addr;
		if (wdev && wdev->netdev)
			ipa_u60_wdi3_register_sta_vdev(wdev->netdev, arvif->vdev_id,
						       sta_mac);
		rcu_read_unlock();
		return;
	}

	if (ahvif->vdev_type != WMI_VDEV_TYPE_AP)
		return;

	vif = ath12k_ahvif_to_vif(ahvif);
	wdev = ieee80211_vif_to_wdev(vif);
	if (arvif->vdev_id < 16) {
		bool was_activated = wdi3->pipes_activated;

		wdi3->active_ap_vdev_mask |= BIT(arvif->vdev_id);
		wdi3->ap_ar[arvif->vdev_id] = arvif->ar;
		if (wdev && wdev->netdev)
			ipa_u60_wdi3_register_vdev(wdev->netdev, arvif->vdev_id, arvif->bssid);
		if (wdi3->pipes_activated && ipa_u60_wdi3_pipes_active()) {
			ath12k_hif_set_mhi_pinned(ab, true);
			ath12k_u60_wdi3_program_gsi_db_addrs(ab);
			ath12k_u60_wdi3_reserve_tcl_bank(ab);
			ath12k_u60_wdi3_set_reo_remap(ab, true);
		}
		if (!(wdi3->offload_sent_vdev_mask & BIT(arvif->vdev_id)) &&
		    was_activated && wdi3->pipes_activated) {
			if (!ath12k_u60_wmi_send_ipa_offload(arvif->ar,
							     arvif->vdev_id, true))
				wdi3->offload_sent_vdev_mask |= BIT(arvif->vdev_id);
		}
	} else if (wdev && wdev->netdev) {
		ipa_u60_wdi3_register_vdev(wdev->netdev, arvif->vdev_id, arvif->bssid);
	}
}

void ath12k_u60_wdi3_on_vdev_delete(struct ath12k_link_vif *arvif)
{
	struct ath12k_base *ab;
	struct ath12k_u60_wdi3 *wdi3;

	if (!arvif || !arvif->ar)
		return;

	ab = arvif->ar->ab;
	wdi3 = ath12k_ab_to_dp(ab)->u60_wdi3;
	if (!wdi3)
		return;

	/* Unregister & pause GSI WDI3 pipes BEFORE clearing active_ap_vdev_mask so
	 * on_pipes_paused() restores WCN7850 REO host ring remap while UMAC is active.
	 */
	ipa_u60_wdi3_unregister_vdev(arvif->vdev_id);
	if (arvif->vdev_id < 16) {
		wdi3->active_ap_vdev_mask &= ~BIT(arvif->vdev_id);
		wdi3->offload_sent_vdev_mask &= ~BIT(arvif->vdev_id);
		wdi3->ap_ar[arvif->vdev_id] = NULL;
	}
}

static void ath12k_u60_wdi3_lookup_and_sync_peer_addr(struct ath12k_link_vif *arvif,
						      const u8 *lookup_addr,
						      const u8 *sync_addr,
						      const u8 *mld_mac,
						      s8 link_id, bool add,
						      bool is_sta)
{
	u16 peer_id = 0, ast_hash = 0;

	if (!sync_addr)
		return;
	if (!lookup_addr)
		lookup_addr = sync_addr;

	if (arvif && arvif->ar && arvif->ar->ab) {
		struct ath12k_base *ab = arvif->ar->ab;
		struct ath12k_dp *dp = ath12k_ab_to_dp(ab);
		struct ath12k_dp_link_peer *peer;

		spin_lock_bh(&dp->dp_lock);
		peer = ath12k_dp_link_peer_find_by_vdev_and_addr(dp,
								 arvif->vdev_id,
								 lookup_addr);
		if (!peer)
			peer = ath12k_dp_link_peer_find_by_addr(dp, lookup_addr);
		if (peer) {
			peer_id = (u16)peer->peer_id;
			ast_hash = peer->ast_hash;
		}
		spin_unlock_bh(&dp->dp_lock);

		if (add && !peer_id) {
			ath12k_dbg(ab, ATH12K_DBG_MAC,
				   "u60_wdi3: skip %s peer mac=%pM (lookup=%pM) vdev=%u: dp peer not mapped yet\n",
				   is_sta ? "sta" : "ap", sync_addr,
				   lookup_addr, arvif->vdev_id);
			return;
		}

		ath12k_info(ab,
			    "u60_wdi3: sync %s peer vdev=%u link=%d peer_id=%u ast_hash=0x%x mac=%pM add=%d\n",
			    is_sta ? "sta" : "ap",
			    arvif->vdev_id, link_id, peer_id, ast_hash,
			    sync_addr, add);
	} else if (add) {
		return;
	}

	if (is_sta)
		ipa_u60_wdi3_sync_sta_peer(arvif ? arvif->vdev_id : 0,
					   peer_id, ast_hash, sync_addr, mld_mac,
					   link_id, add);
	else
		ipa_u60_wdi3_sync_peer(arvif ? arvif->vdev_id : 0,
				       peer_id, ast_hash, sync_addr, add);
}

static void ath12k_u60_wdi3_lookup_and_sync_peer(struct ath12k_link_vif *arvif,
						 const u8 *addr,
						 const u8 *mld_mac,
						 s8 link_id, bool add,
						 bool is_sta)
{
	ath12k_u60_wdi3_lookup_and_sync_peer_addr(arvif, addr, addr, mld_mac,
						  link_id, add, is_sta);
}

static int ath12k_u60_wdi3_arvif_band_rank(struct ieee80211_hw *hw,
					   struct ieee80211_vif *vif,
					   struct ath12k_link_vif *arvif,
					   bool is_assoc)
{
	struct ieee80211_bss_conf *bss_conf = NULL;
	const struct ieee80211_channel *chan = NULL;
	int rank = 5;

	if (!arvif || !arvif->is_created || !arvif->is_started)
		return 0;
	if (vif->type == NL80211_IFTYPE_AP &&
	    (!arvif->is_up || arvif->u60_cac_running))
		return 0;

	if (arvif->link_id < ARRAY_SIZE(vif->link_conf))
		bss_conf = wiphy_dereference(hw->wiphy,
					     vif->link_conf[arvif->link_id]);
	if (!bss_conf)
		bss_conf = &vif->bss_conf;
	if (bss_conf)
		chan = bss_conf->chanreq.oper.chan;

	if (chan) {
		if (chan->band == NL80211_BAND_6GHZ)
			rank = 30;
		else if (chan->band == NL80211_BAND_5GHZ)
			rank = 20;
		else if (chan->band == NL80211_BAND_2GHZ)
			rank = 10;
	}
	if (is_assoc)
		rank += 1;
	return rank;
}

void ath12k_u60_wdi3_on_peer_evicted(const u8 *addr)
{
	ipa_u60_wdi3_sync_peer(0, 0, 0, addr, false);
}

void ath12k_u60_wdi3_on_sta_state(struct ieee80211_hw *hw,
				  struct ieee80211_vif *vif,
				  struct ieee80211_sta *sta,
				  enum ieee80211_sta_state old_state,
				  enum ieee80211_sta_state new_state)
{
	struct ath12k_vif *ahvif = ath12k_vif_to_ahvif(vif);
	struct ath12k_sta *ahsta = ath12k_sta_to_ahsta(sta);
	struct ath12k_link_vif *arvif;
	struct ath12k_link_sta *arsta;
	unsigned long links;
	u8 link_id;

	if (vif->type == NL80211_IFTYPE_STATION) {
		if ((old_state == IEEE80211_STA_NONE &&
		     new_state == IEEE80211_STA_AUTH) ||
		    (old_state == IEEE80211_STA_AUTH &&
		     new_state == IEEE80211_STA_ASSOC) ||
		    (old_state == IEEE80211_STA_ASSOC &&
		     new_state == IEEE80211_STA_AUTHORIZED)) {
			const u8 *mld_mac = sta->mlo ? sta->addr : NULL;
			bool is_mld = (sta->mlo || vif->valid_links);
			struct ath12k_link_vif *mld_arvif = NULL;
			const u8 *mld_laddr = NULL;
			s8 mld_plink = -1;
			int mld_best_rank = -1;

			links = ahsta->links_map ? ahsta->links_map : BIT(0);
			for_each_set_bit(link_id, &links, IEEE80211_MLD_MAX_NUM_LINKS) {
				const u8 *laddr;
				s8 plink = is_mld ? (s8)link_id : -1;
				bool is_assoc;
				int rank;

				arvif = wiphy_dereference(hw->wiphy, ahvif->link[link_id]);
				if (!arvif && !vif->valid_links)
					arvif = &ahvif->deflink;
				arsta = wiphy_dereference(hw->wiphy, ahsta->link[link_id]);
				if (!arvif)
					continue;
				laddr = (arsta && is_valid_ether_addr(arsta->addr)) ?
					arsta->addr : sta->addr;
				ath12k_u60_wdi3_lookup_and_sync_peer(arvif, laddr,
								     mld_mac, plink,
								     true, true);
				is_assoc = (arsta && arsta->is_assoc_link) ||
					   link_id == ahsta->assoc_link_id;
				rank = ath12k_u60_wdi3_arvif_band_rank(hw, vif, arvif,
								       is_assoc);
				if (rank > mld_best_rank) {
					mld_arvif = arvif;
					mld_laddr = laddr;
					mld_plink = plink;
					mld_best_rank = rank;
				}
			}
			if (is_mld && mld_arvif && mld_laddr)
				ath12k_u60_wdi3_lookup_and_sync_peer_addr(
					mld_arvif, mld_laddr, sta->addr,
					mld_mac, mld_plink, true, true);
		} else if ((old_state == IEEE80211_STA_ASSOC &&
			    new_state == IEEE80211_STA_AUTH) ||
			   (old_state == IEEE80211_STA_AUTH &&
			    new_state == IEEE80211_STA_NONE)) {
			links = ahsta->links_map ? ahsta->links_map : BIT(0);
			for_each_set_bit(link_id, &links, IEEE80211_MLD_MAX_NUM_LINKS) {
				arvif = wiphy_dereference(hw->wiphy, ahvif->link[link_id]);
				arsta = wiphy_dereference(hw->wiphy, ahsta->link[link_id]);
				if (arsta && is_valid_ether_addr(arsta->addr))
					ath12k_u60_wdi3_lookup_and_sync_peer(arvif,
									     arsta->addr,
									     NULL, -1,
									     false,
									     true);
			}
			ipa_u60_wdi3_sync_sta_peer(0, 0, 0, sta->addr, NULL, -1, false);
		}
		return;
	}

	if (vif->type != NL80211_IFTYPE_AP)
		return;

	if ((old_state == IEEE80211_STA_ASSOC &&
	     new_state == IEEE80211_STA_AUTHORIZED) ||
	    (old_state == IEEE80211_STA_AUTHORIZED &&
	     new_state == IEEE80211_STA_AUTHORIZED)) {
		struct ath12k_link_vif *mld_arvif = NULL;
		const u8 *mld_laddr = NULL;
		int mld_best_rank = 0;
		bool mld_is_link_addr = false;

		if (old_state == IEEE80211_STA_AUTHORIZED) {
			bool any_auth = false;

			links = ahsta->links_map ? ahsta->links_map : BIT(0);
			for_each_set_bit(link_id, &links, IEEE80211_MLD_MAX_NUM_LINKS) {
				struct ath12k_dp *dp;
				struct ath12k_dp_link_peer *peer;

				arvif = wiphy_dereference(hw->wiphy, ahvif->link[link_id]);
				arsta = wiphy_dereference(hw->wiphy, ahsta->link[link_id]);
				if (!arvif || !arvif->ar || !arsta ||
				    arsta->u60_mlo_dormant_fw_skip)
					continue;
				dp = ath12k_ab_to_dp(arvif->ar->ab);
				spin_lock_bh(&dp->dp_lock);
				peer = ath12k_dp_link_peer_find_by_addr(dp, arsta->addr);
				if (peer && peer->is_authorized)
					any_auth = true;
				spin_unlock_bh(&dp->dp_lock);
				if (any_auth)
					break;
			}
			if (!any_auth)
				return;
		}

		links = ahsta->links_map ? ahsta->links_map : BIT(0);
		for_each_set_bit(link_id, &links, IEEE80211_MLD_MAX_NUM_LINKS) {
			const u8 *laddr;
			bool is_assoc;
			int rank;

			arvif = wiphy_dereference(hw->wiphy, ahvif->link[link_id]);
			arsta = wiphy_dereference(hw->wiphy, ahsta->link[link_id]);
			if (!arvif || (arsta && arsta->u60_mlo_dormant_fw_skip))
				continue;
			laddr = arsta ? arsta->addr : sta->addr;
			if (arsta && ether_addr_equal(laddr, sta->addr))
				mld_is_link_addr = true;
			ath12k_u60_wdi3_lookup_and_sync_peer(arvif, laddr, NULL, -1,
							     true, false);
			is_assoc = (arsta && arsta->is_assoc_link) ||
				   link_id == ahsta->assoc_link_id;
			rank = ath12k_u60_wdi3_arvif_band_rank(hw, vif, arvif,
							       is_assoc);
			if (arsta && rank > mld_best_rank) {
				mld_arvif = arvif;
				mld_laddr = arsta->addr;
				mld_best_rank = rank;
			}
		}
		/* AP peers are keyed by MAC, not (MAC, vdev). If a station
		 * shares its MLD address with a link, the link sync above
		 * already owns that key. An alias would move it to a different
		 * vdev and queue a spurious peer purge on every resync.
		 */
		if (sta->mlo && !mld_is_link_addr && mld_arvif && mld_laddr)
			ath12k_u60_wdi3_lookup_and_sync_peer_addr(
				mld_arvif, mld_laddr, sta->addr,
				sta->addr, -1, true, false);
	} else if (old_state == IEEE80211_STA_AUTHORIZED &&
		   new_state == IEEE80211_STA_ASSOC) {
		bool evicted = false;

		links = ahsta->links_map ? ahsta->links_map : BIT(0);
		for_each_set_bit(link_id, &links, IEEE80211_MLD_MAX_NUM_LINKS) {
			arvif = wiphy_dereference(hw->wiphy, ahvif->link[link_id]);
			arsta = wiphy_dereference(hw->wiphy, ahsta->link[link_id]);
			if (arsta && arsta->u60_roam_evicted) {
				evicted = true;
				continue;
			}
			if (arsta && !arsta->u60_mlo_dormant_fw_skip)
				ath12k_u60_wdi3_lookup_and_sync_peer(arvif,
								     arsta->addr,
								     NULL, -1,
								     false,
								     false);
		}
		if (!evicted)
			ipa_u60_wdi3_sync_peer(0, 0, 0, sta->addr, false);
	}
}

#define U60_WMI_WD_WINDOW_JIFFIES	(60 * HZ)
#define U60_WMI_WD_COOLDOWN_JIFFIES	(60 * HZ)
#define U60_WMI_WD_THRESHOLD		3U

struct u60_wmi_wd_slot {
	struct ath12k_base *ab;
	unsigned long win_start;
	unsigned long cooldown_until;
	u32 count;
};

static DEFINE_SPINLOCK(u60_wmi_wd_lock);
static struct u60_wmi_wd_slot u60_wmi_wd_slots[4];

void ath12k_u60_wmi_timeout_watchdog(struct ath12k_base *ab, u32 cmd_id)
{
	struct u60_wmi_wd_slot *slot = NULL;
	bool trigger = false;
	u32 hits = 0;
	int i;

	if (!ab || !ab->workqueue_aux)
		return;
	if (!test_bit(ATH12K_FLAG_REGISTERED, &ab->dev_flags) ||
	    !test_bit(ATH12K_FLAG_QMI_FW_READY_COMPLETE, &ab->dev_flags))
		return;

	spin_lock_bh(&u60_wmi_wd_lock);
	for (i = 0; i < ARRAY_SIZE(u60_wmi_wd_slots); i++) {
		if (u60_wmi_wd_slots[i].ab == ab) {
			slot = &u60_wmi_wd_slots[i];
			break;
		}
		if (!slot && !u60_wmi_wd_slots[i].ab)
			slot = &u60_wmi_wd_slots[i];
	}
	if (!slot) {
		slot = &u60_wmi_wd_slots[0];
		memset(slot, 0, sizeof(*slot));
	}
	slot->ab = ab;

	if (test_bit(ATH12K_FLAG_RECOVERY, &ab->dev_flags) ||
	    test_bit(ATH12K_FLAG_CRASH_FLUSH, &ab->dev_flags) ||
	    test_bit(ATH12K_FLAG_UNREGISTERING, &ab->dev_flags)) {
		slot->count = 0;
		spin_unlock_bh(&u60_wmi_wd_lock);
		return;
	}

	if (slot->cooldown_until && time_before(jiffies, slot->cooldown_until)) {
		spin_unlock_bh(&u60_wmi_wd_lock);
		return;
	}

	if (!slot->count ||
	    time_after(jiffies, slot->win_start + U60_WMI_WD_WINDOW_JIFFIES)) {
		slot->win_start = jiffies;
		slot->count = 1;
	} else {
		slot->count++;
	}

	if (slot->count >= U60_WMI_WD_THRESHOLD) {
		hits = slot->count;
		slot->count = 0;
		slot->cooldown_until = (jiffies + U60_WMI_WD_COOLDOWN_JIFFIES) ?: 1UL;
		trigger = true;
	}
	spin_unlock_bh(&u60_wmi_wd_lock);

	if (trigger && !test_bit(ATH12K_FLAG_UNREGISTERING, &ab->dev_flags)) {
		ath12k_warn(ab,
			    "u60_fw_wd: %u WMI timeouts within 60s (last cmd 0x%x), firmware wedged - scheduling recovery\n",
			    hits, cmd_id);
		set_bit(ATH12K_FLAG_CRASH_FLUSH, &ab->dev_flags);
		set_bit(ATH12K_FLAG_RECOVERY, &ab->dev_flags);
		queue_work(ab->workqueue_aux, &ab->reset_work);
	}
}

void ath12k_u60_wmi_on_hw_mode_event(struct ath12k_base *ab, u32 event_id,
				     struct sk_buff *skb)
{
	struct ath12k_dp *dp = ab ? ath12k_ab_to_dp(ab) : NULL;
	struct ath12k_u60_wdi3 *wdi3 = dp ? dp->u60_wdi3 : NULL;

	if (event_id == WMI_PDEV_SET_HW_MODE_RESP_EVENTID) {
		u32 status = (skb && skb->len >= 8) ?
			     le32_to_cpup((const __le32 *)(skb->data + 4)) : 0;

		ath12k_dbg(ab, ATH12K_DBG_WMI,
			   "u60_wmi: pdev_set_hw_mode_resp status=%u\n", status);
		if (wdi3)
			complete(&wdi3->hw_mode_done);
	}
}

static int ath12k_u60_wmi_set_hw_mode(struct ath12k_base *ab, u32 hw_mode_index)
{
	struct ath12k_dp *dp = ab ? ath12k_ab_to_dp(ab) : NULL;
	struct ath12k_u60_wdi3 *wdi3 = dp ? dp->u60_wdi3 : NULL;
	struct ath12k_wmi_pdev_set_hw_mode_cmd *cmd;
	struct sk_buff *skb;
	int ret;

	if (!ath12k_u60_is_wcn7850_pci(ab) || !wdi3 ||
	    test_bit(ATH12K_FLAG_CRASH_FLUSH, &ab->dev_flags))
		return -EINVAL;

	reinit_completion(&wdi3->hw_mode_done);
	skb = ath12k_wmi_alloc_skb(&ab->wmi_ab, sizeof(*cmd));
	if (!skb)
		return -ENOMEM;

	cmd = (struct ath12k_wmi_pdev_set_hw_mode_cmd *)skb->data;
	cmd->tlv_header = ath12k_wmi_tlv_hdr(WMI_TAG_PDEV_SET_HW_MODE_CMD,
					     sizeof(*cmd) - TLV_HDR_SIZE);
	cmd->pdev_id = cpu_to_le32(0); /* WMI_PDEV_ID_SOC */
	cmd->hw_mode_index = cpu_to_le32(hw_mode_index);
	cmd->num_band_to_mac = cpu_to_le32(0);

	ret = ath12k_wmi_cmd_send(&ab->wmi_ab.wmi[0], skb,
				  WMI_PDEV_SET_HW_MODE_CMDID);
	if (ret) {
		ath12k_warn(ab, "u60_wmi: failed to send WMI_PDEV_SET_HW_MODE(%u): %d\n",
			    hw_mode_index, ret);
		dev_kfree_skb(skb);
		return ret;
	}

	if (!wait_for_completion_timeout(&wdi3->hw_mode_done,
					 msecs_to_jiffies(300)))
		ath12k_warn(ab, "u60_wmi: timed out waiting for WMI_PDEV_SET_HW_MODE(%u) resp\n",
			    hw_mode_index);

	return 0;
}

void ath12k_u60_ensure_dbs_for_cross_band_scan(struct ath12k *ar,
					       int n_channels,
					       struct ieee80211_channel **chan_list)
{
	struct ath12k_base *ab;
	struct ath12k_u60_wdi3 *wdi3;
	struct ath12k_link_vif *iter;
	bool want_high = false;
	bool has_2g_started = false;
	bool has_high_started = false;
	int i;

	if (!ar || !ar->ab || !ath12k_u60_is_wcn7850_pci(ar->ab) ||
	    n_channels <= 0 || !chan_list)
		return;

	ab = ar->ab;
	wdi3 = ath12k_ab_to_dp(ab)->u60_wdi3;
	if (!wdi3 || wdi3->dbs_hw_mode_set)
		return;

	for (i = 0; i < n_channels; i++) {
		if (chan_list[i] && chan_list[i]->center_freq >= 5150) {
			want_high = true;
			break;
		}
	}
	if (!want_high)
		return;

	rcu_read_lock();
	spin_lock_bh(&ar->data_lock);
	list_for_each_entry(iter, &ar->arvifs, list) {
		struct ieee80211_vif *vif;
		struct ieee80211_bss_conf *bss_conf = NULL;
		const struct ieee80211_channel *chan = NULL;

		if (!iter->is_created || !iter->is_started || !iter->ahvif)
			continue;
		vif = ath12k_ahvif_to_vif(iter->ahvif);
		if (iter->link_id < ARRAY_SIZE(vif->link_conf))
			bss_conf = rcu_dereference(vif->link_conf[iter->link_id]);
		if (!bss_conf)
			bss_conf = &vif->bss_conf;
		if (bss_conf)
			chan = bss_conf->chanreq.oper.chan;
		if (!chan)
			continue;
		if (chan->band == NL80211_BAND_2GHZ)
			has_2g_started = true;
		else if (chan->band == NL80211_BAND_5GHZ ||
			 chan->band == NL80211_BAND_6GHZ)
			has_high_started = true;
	}
	spin_unlock_bh(&ar->data_lock);
	rcu_read_unlock();

	if (has_2g_started && !has_high_started) {
		u32 mode = ab->wmi_ab.preferred_hw_mode;

		if (mode == WMI_HOST_HW_MODE_SINGLE ||
		    mode >= WMI_HOST_HW_MODE_MAX)
			mode = WMI_HOST_HW_MODE_DBS;

		if (!ath12k_u60_wmi_set_hw_mode(ab, mode)) {
			wdi3->dbs_hw_mode_set = true;
			ath12k_info(ab,
				    "u60_wmi: enabled DBS HW mode (%u) for 5G/6G scan while 2.4G vdev active\n",
				    mode);
		}
	}
}

void ath12k_u60_prepare_single_mac_320mhz(struct ath12k_link_vif *arvif,
					  const struct cfg80211_chan_def *chandef)
{
	struct ath12k *ar;
	struct ath12k_base *ab;
	struct ath12k_u60_wdi3 *wdi3;
	struct ath12k_link_vif *iter;
	bool other_started = false;

	if (!arvif || !arvif->ar || !chandef ||
	    chandef->width != NL80211_CHAN_WIDTH_320)
		return;

	ar = arvif->ar;
	ab = ar->ab;
	if (!ath12k_u60_is_wcn7850_pci(ab))
		return;

	wdi3 = ath12k_ab_to_dp(ab)->u60_wdi3;
	if (!wdi3 || !wdi3->dbs_hw_mode_set)
		return;

	spin_lock_bh(&ar->data_lock);
	list_for_each_entry(iter, &ar->arvifs, list) {
		if (iter != arvif && iter->is_created && iter->is_started) {
			other_started = true;
			break;
		}
	}
	spin_unlock_bh(&ar->data_lock);

	if (!other_started &&
	    !ath12k_u60_wmi_set_hw_mode(ab, WMI_HOST_HW_MODE_SINGLE)) {
		wdi3->dbs_hw_mode_set = false;
		ath12k_info(ab, "u60_wmi: restored SINGLE HW mode for 6G 320MHz\n");
	}
}

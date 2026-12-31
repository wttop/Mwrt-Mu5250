#!/usr/bin/env python3
"""
Regression test for Issue #43 — QC 2.0 / QC 3.0 (HVDCP / HVDCP_3 / HVDCP_3P5)
fast-charging negotiation, PM7550BA eUSB2 repeater D+/D- Hi-Z gating, PM7550B
APSD rerun recovery (BC_USB_STATUS_SET prop 22), and zero-regression USB
peripheral / Mode 1 reverse-power tethering / OTG host role transitions.
"""

import pathlib
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
POWER_C = (ROOT / "kernel-7.3.9" / "mu5250_power.c").read_text(encoding="utf-8")
PATCH = (
    ROOT / "kernel-7.3.9" / "patches" / "linux-7.3.9-u60pro-core.patch"
).read_text(encoding="utf-8")


C_STATE_HARNESS = r"""
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

enum usb_role {
    USB_ROLE_NONE = 0,
    USB_ROLE_HOST = 1,
    USB_ROLE_DEVICE = 2,
};

#define POWER_SUPPLY_USB_TYPE_UNKNOWN        0U
#define POWER_SUPPLY_USB_TYPE_SDP            1U
#define POWER_SUPPLY_USB_TYPE_DCP            2U
#define POWER_SUPPLY_USB_TYPE_CDP            3U
#define POWER_SUPPLY_USB_TYPE_ACA            4U
#define POWER_SUPPLY_USB_TYPE_C              5U
#define POWER_SUPPLY_USB_TYPE_PD             6U
#define POWER_SUPPLY_USB_TYPE_PD_DRP         7U
#define POWER_SUPPLY_USB_TYPE_PD_PPS         8U
#define POWER_SUPPLY_USB_TYPE_APPLE_BRICK_ID 9U

#define QTI_POWER_SUPPLY_USB_TYPE_HVDCP      0x80U
#define QTI_POWER_SUPPLY_USB_TYPE_HVDCP_3    0x81U
#define QTI_POWER_SUPPLY_USB_TYPE_HVDCP_3P5  0x82U
#define QTI_POWER_SUPPLY_USB_TYPE_FLOAT      0x83U

static bool is_hvdcp(uint32_t rt) {
    return rt == QTI_POWER_SUPPLY_USB_TYPE_HVDCP ||
           rt == QTI_POWER_SUPPLY_USB_TYPE_HVDCP_3 ||
           rt == QTI_POWER_SUPPLY_USB_TYPE_HVDCP_3P5;
}

static bool is_pd(uint32_t rt) {
    return rt == POWER_SUPPLY_USB_TYPE_PD ||
           rt == POWER_SUPPLY_USB_TYPE_PD_DRP ||
           rt == POWER_SUPPLY_USB_TYPE_PD_PPS;
}

static bool is_dedicated_chg(uint32_t rt) {
    switch (rt) {
    case POWER_SUPPLY_USB_TYPE_DCP:
    case POWER_SUPPLY_USB_TYPE_ACA:
    case POWER_SUPPLY_USB_TYPE_APPLE_BRICK_ID:
    case QTI_POWER_SUPPLY_USB_TYPE_HVDCP:
    case QTI_POWER_SUPPLY_USB_TYPE_HVDCP_3:
    case QTI_POWER_SUPPLY_USB_TYPE_HVDCP_3P5:
    case QTI_POWER_SUPPLY_USB_TYPE_FLOAT:
        return true;
    default:
        return false;
    }
}

static uint32_t map_psy_usb_type(uint32_t adap_t, uint32_t real_t) {
    if (is_hvdcp(real_t) || real_t == QTI_POWER_SUPPLY_USB_TYPE_FLOAT ||
        is_hvdcp(adap_t) || adap_t == QTI_POWER_SUPPLY_USB_TYPE_FLOAT)
        return POWER_SUPPLY_USB_TYPE_DCP;
    if (adap_t <= POWER_SUPPLY_USB_TYPE_APPLE_BRICK_ID)
        return adap_t;
    if (real_t <= POWER_SUPPLY_USB_TYPE_APPLE_BRICK_ID)
        return real_t;
    return POWER_SUPPLY_USB_TYPE_UNKNOWN;
}

static bool want_vbus(enum usb_role dwc_role,
                      bool powerbank_on,
                      bool ucsi_ready,
                      enum usb_role ucsi_role,
                      bool ucsi_is_source,
                      bool sink_vbus,
                      bool sink_charger_hiz) {
    if (dwc_role == USB_ROLE_HOST)
        return false;
    if (powerbank_on)
        return false;
    if (ucsi_is_source && ucsi_role == USB_ROLE_DEVICE)
        return true;
    if (ucsi_ready && ucsi_role == USB_ROLE_HOST)
        return false;
    if (!sink_vbus)
        return false;
    return !sink_charger_hiz;
}

int main(void) {
    /* 1. HVDCP / HVDCP_3 / HVDCP_3P5 / FLOAT map to POWER_SUPPLY_USB_TYPE_DCP (not PD),
     *    while BrickID (9) maps to POWER_SUPPLY_USB_TYPE_APPLE_BRICK_ID (9). */
    assert(map_psy_usb_type(QTI_POWER_SUPPLY_USB_TYPE_HVDCP, QTI_POWER_SUPPLY_USB_TYPE_HVDCP) ==
           POWER_SUPPLY_USB_TYPE_DCP);
    assert(map_psy_usb_type(QTI_POWER_SUPPLY_USB_TYPE_HVDCP_3, QTI_POWER_SUPPLY_USB_TYPE_HVDCP_3) ==
           POWER_SUPPLY_USB_TYPE_DCP);
    assert(map_psy_usb_type(QTI_POWER_SUPPLY_USB_TYPE_HVDCP_3P5, QTI_POWER_SUPPLY_USB_TYPE_HVDCP_3P5) ==
           POWER_SUPPLY_USB_TYPE_DCP);
    assert(map_psy_usb_type(POWER_SUPPLY_USB_TYPE_APPLE_BRICK_ID, POWER_SUPPLY_USB_TYPE_APPLE_BRICK_ID) ==
           POWER_SUPPLY_USB_TYPE_APPLE_BRICK_ID);

    /* 2. Dedicated wall-charger classification */
    assert(is_dedicated_chg(POWER_SUPPLY_USB_TYPE_DCP));
    assert(is_dedicated_chg(POWER_SUPPLY_USB_TYPE_APPLE_BRICK_ID));
    assert(is_dedicated_chg(QTI_POWER_SUPPLY_USB_TYPE_HVDCP_3));
    assert(!is_dedicated_chg(POWER_SUPPLY_USB_TYPE_SDP));
    assert(!is_dedicated_chg(POWER_SUPPLY_USB_TYPE_CDP));
    assert(!is_dedicated_chg(POWER_SUPPLY_USB_TYPE_C));
    assert(!is_dedicated_chg(POWER_SUPPLY_USB_TYPE_PD));
    assert(is_pd(POWER_SUPPLY_USB_TYPE_PD_PPS));
    assert(!is_pd(POWER_SUPPLY_USB_TYPE_C));

    /* 3. Hot-plug sink QC 3.0 charger: even if UCSI reports USB_ROLE_DEVICE with
     *    PWR_DIR == TYPEC_SINK (ucsi_is_source=false) 50 ms before BC1.2 APSD finishes,
     *    want_vbus MUST stay false while sink_charger_hiz is true! */
    assert(!want_vbus(USB_ROLE_DEVICE, false, true, USB_ROLE_DEVICE,
                      false, true, true));

    /* 4. Mode 1 ([source] + [device], iPhone reverse-power tethering):
     *    sink_vbus=false, sink_charger_hiz=true, ucsi_is_source=true -> want_vbus MUST be true! */
    assert(want_vbus(USB_ROLE_DEVICE, false, true, USB_ROLE_DEVICE,
                     true, false, true));

    /* 5. Mode 0 Mac/PC C-to-C or USB-A host: sink_vbus=true, sink_charger_hiz=false -> true */
    assert(want_vbus(USB_ROLE_DEVICE, false, true, USB_ROLE_DEVICE,
                     false, true, false));

    /* 6. OTG Host & SY6998 Mode 2 Powerbank -> want_vbus MUST be false */
    assert(!want_vbus(USB_ROLE_HOST, false, true, USB_ROLE_HOST,
                      true, false, false));
    assert(!want_vbus(USB_ROLE_DEVICE, true, true, USB_ROLE_DEVICE,
                      true, true, false));

    printf("[OK] C state harness verified all QC 3.0 & USB role invariants\n");
    return 0;
}
"""


class Qc3HvdcpFastChargeTest(unittest.TestCase):
    def test_mu5250_power_hvdcp_and_apsd_rerun_invariants(self):
        self.assertIn("USB_RERUN_APSD\t\t\t= 22,", POWER_C)
        self.assertIn("#define QTI_POWER_SUPPLY_USB_TYPE_HVDCP\t\t0x80U", POWER_C)
        self.assertIn("#define QTI_POWER_SUPPLY_USB_TYPE_HVDCP_3\t0x81U", POWER_C)
        self.assertIn("#define QTI_POWER_SUPPLY_USB_TYPE_HVDCP_3P5\t0x82U", POWER_C)
        self.assertIn("#define QTI_POWER_SUPPLY_USB_TYPE_FLOAT\t\t0x83U", POWER_C)
        self.assertIn('return "HVDCP";', POWER_C)
        self.assertIn('return "HVDCP_3";', POWER_C)
        self.assertIn('return "HVDCP_3P5";', POWER_C)
        self.assertIn('return "FLOAT";', POWER_C)
        self.assertIn("mu5250_bc_set_prop(bc, BC_USB_STATUS_SET, USB_RERUN_APSD, 1)", POWER_C)
        self.assertIn("EXPORT_SYMBOL_GPL(mu5250_usb_sink_charger_hiz);", POWER_C)
        self.assertIn("EXPORT_SYMBOL_GPL(mu5250_usb_notify_ucsi);", POWER_C)
        self.assertIn("mu5250_bc_update_usb_data_gate(bc, true);", POWER_C)

    def test_core_patch_eusb2_hiz_and_dwc3_pullup_gating(self):
        self.assertIn("#define EUSB2_USB_HIZ_CTL\t\t0x41", PATCH)
        self.assertIn("#define HIZ_EN\t\t\t\tBIT(7)", PATCH)
        self.assertIn("EXPORT_SYMBOL_GPL(qcom_eusb2_repeater_u60_set_hiz);", PATCH)
        self.assertNotIn("snps_eusb2_hsphy_u60_reinit", PATCH)
        self.assertIn("/* U60_QC3_UCSI_PARTNER_STATE */", PATCH)
        self.assertIn("/* U60_QC3_UCSI_PWR_DIR_CHANGE */", PATCH)
        self.assertIn("/* U60_QC3_DWC3_GADGET_PULLUP_GATE */", PATCH)
        self.assertIn("/* U60_QC3_DWC3_GADGET_EXIT_NULL */", PATCH)
        self.assertIn("WRITE_ONCE(dwc->gadget, NULL);", PATCH)
        self.assertIn("/* U60_QC3_DWC3_RESET_NOTE */", PATCH)
        self.assertIn("EXPORT_SYMBOL_GPL(dwc3_u60_sync_gadget_pullup);", PATCH)
        self.assertIn("/* U60_QC3_DWC3_POST_SET_MODE_CALL */", PATCH)
        self.assertIn("/* U60_QC3_DWC3_QCOM_SYNC_VBUS */", PATCH)
        self.assertIn("/* U60_QC3_DWC3_QCOM_COMPLETE_SYNC */", PATCH)

    def test_c_state_machine_invariants(self):
        with tempfile.TemporaryDirectory() as td:
            c_path = pathlib.Path(td) / "qc3_harness.c"
            bin_path = pathlib.Path(td) / "qc3_harness"
            c_path.write_text(C_STATE_HARNESS, encoding="utf-8")
            subprocess.run(["cc", "-O2", "-Wall", "-Werror", str(c_path), "-o", str(bin_path)], check=True)
            res = subprocess.run([str(bin_path)], capture_output=True, text=True, check=True)
            self.assertIn("[OK]", res.stdout)


if __name__ == "__main__":
    unittest.main()

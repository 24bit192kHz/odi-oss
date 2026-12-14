/* SPDX-FileCopyrightText: 2026 Andre Ziviani */
/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * odi_switch_mgmt.h -- the management VLAN of the host link
 * (docs/SWITCH.md, "The management VLAN"): two fixed ACL rules of their
 * own, which no OLT provisioning writes, for one VID the owner chose
 * (odi_switch.mgmt_vlan, set by network.sh from MGMT_VLAN):
 *
 *   entry 6  the C-tagged frames of the VID entering the UNI go to the CPU
 *            and nowhere else (a trap): the router reaches the stick on the
 *            VLAN, and no frame of it is forwarded toward the fibre;
 *   entry 7  the same frames entering the PON are dropped, so the fibre
 *            cannot send into the router management VLAN. Whether a rule
 *            on the PON ingress matches at all is not measured here.
 *
 * And the VLAN row of the VID with the host port out of its untag set
 * (odi_sw_vlan_mgmt_row(), odi_switch_cf.c), so the frames of the VID the
 * stick sends leave the host port tagged whether or not an OLT ever
 * provisioned it: the boot sweep leaves every row with all ports untagged,
 * and only cmd 51 rewrites rows 2..4094 with none. Every later write of
 * that row (the next cmd 51, a service leaving) keeps the host port out
 * while the VID is held, and the row gets its own word back after.
 *
 * Both on template 0, slot 0 the C-tag field, the one template no other rule
 * of this image names. The entries sit below the snooping copy (8 to 11)
 * and the extended VLAN discards (16 to 47): the lowest matching entry
 * decides. The replayed rule (entry 1) applies no forwarding decision.
 * Neither rule changes the PON isolation or the drop of PON frames in the
 * NIC (docs/SWITCH.md, "PON port isolation"): the stick stays unreachable
 * from the fibre whatever they do.
 *
 * Plain C with no kernel dependency, like odi_switch_acl_probe.c: the host
 * test (test/odi_switch_mgmt_test.c) builds it against test/odi_switch_mock.h,
 * and test/odi_switch_mgmt_row_test.c with the switch core and cmd 51.
 * odi_sw_mgmt_apply() is called with odi_switch_lock held.
 */
#ifndef ODI_SWITCH_MGMT_H
#define ODI_SWITCH_MGMT_H

#ifdef __KERNEL__
#include <linux/types.h>
#else
#include <stdint.h>
#endif

#define ODI_SW_MGMT_ENTRY_UNI	6U
#define ODI_SW_MGMT_ENTRY_PON	7U
#define ODI_SW_MGMT_TEMPLATE	0U

/* The receive reason of a frame the UNI rule hands the CPU: 128 plus the
 * entry, 134 (measured on a stick, docs/SWITCH.md). Nothing keys on it; the
 * RX hooks recognise the frame by its tag (odi_sw_mgmt_frame()).
 */
#define ODI_SW_MGMT_REASON	(128U + ODI_SW_MGMT_ENTRY_UNI)

#define ODI_SW_MGMT_VID_MIN	2U
#define ODI_SW_MGMT_VID_MAX	4094U

/* The VID the rules hold, 0 when they are out. Set before the UNI rule
 * goes valid and cleared after it is invalid, so a frame the rule takes is
 * always recognised by the RX hooks, which read it without the lock. */
extern volatile uint32_t odi_sw_mgmt_vid;

/* The VLANs the OLT provisions for a service, as omcid last said
 * (odi_switch.service_vids), one bit per VID. The management VLAN never
 * takes one of them: its rules would trap the service frames of that VID
 * from the host port and drop them from the PON (docs/SWITCH.md, "The
 * management VLAN"). */
#define ODI_SW_MGMT_SVC_BITS	4096U
#define ODI_SW_MGMT_SVC_LONGS	(ODI_SW_MGMT_SVC_BITS / (8U * sizeof(unsigned long)))

/* The VID asked for while a service of the OLT holds it, 0 when the rules
 * hold what was asked for (or nothing was). The asked-for VID is kept by
 * the caller, so the rules come back by themselves when the service goes. */
extern uint32_t odi_sw_mgmt_clash;

/* Remember the set of service VIDs (ODI_SW_MGMT_SVC_LONGS words, bit n the
 * VID n); no write, call odi_sw_mgmt_apply() with the VID asked for after. */
void odi_sw_mgmt_svc_set(const unsigned long *map);
const unsigned long *odi_sw_mgmt_svc_map(void);

/* Put the rules on `vid`, or take them out with 0: the old rules go first,
 * valid bit first, and the old VLAN row back after them; the new row goes in
 * before the new rules. 0 or a negative errno: -EINVAL for a VID outside 2 to
 * 4094, the table engine error when a read or write timed out (both rules
 * are then left invalid, the row put back, and odi_sw_mgmt_vid is 0).
 * Applying the VID already in writes nothing. A `vid` that a service holds
 * is not installed (the rules and the row stay out or go out, 0 is returned
 * and odi_sw_mgmt_clash is `vid`); it goes in when the set changes and the
 * next call finds it free. */
int odi_sw_mgmt_apply(uint32_t vid);

/* After the boot clean of the ACL tables (odi_switch_boot_init()): the
 * rules of whatever ran before are gone, so they are written again. The
 * VLAN table is not emptied there: the row of a VID held before is given
 * back, the row of `vid` taken. */
int odi_sw_mgmt_boot(uint32_t vid);

/* Whether an Ethernet frame carries the management VLAN as its outer tag
 * (TPID 0x8100, VID `vid`): the frames of the UNI rule, which keep their
 * tag in the frame on the way to the CPU. 0 for vid 0. */
static inline int odi_sw_mgmt_frame(uint32_t vid, const uint8_t *f, uint32_t len)
{
	if (!vid || len < 16U)
		return 0;
	if (f[12] != 0x81U || f[13] != 0x00U)
		return 0;
	return ((((uint32_t)f[14] << 8) | f[15]) & 0x0fffU) == vid;
}

#endif /* ODI_SWITCH_MGMT_H */

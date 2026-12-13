/* SPDX-FileCopyrightText: 2026 Andre Ziviani */
/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * odi_switch_mgmt_row_test.c -- the VLAN row of the management VLAN
 * (odi_sw_vlan_mgmt_row(), odi_switch_cf.c) against everything else that
 * writes the VLAN table: the boot sweep (every row 0xf0, all four ports
 * untagged), cmd 51 (a first pass of 0xf0 over every row, then rows 2..4094
 * from the services), a service leaving, a pass-any-VID service, and a
 * service that takes the VID itself; and a row read or write that times out.
 *
 * What it pins: while the management VLAN is on, its row never has the host
 * port in its untag set, on a stick the OLT never provisioned as on one it
 * did, whichever came first, and not even for the length of one cmd 51; when
 * it goes off or moves, the row gets back exactly the word the boot or the
 * provisioning put there; and no other row changes. A stick the OLT never
 * provisioned sent the frames of the management VLAN untagged out of the host
 * port (the sweep row) and a provisioned one tagged (the cmd 51 row), with
 * every egress tag mode 0 both times (docs/SWITCH.md, "The management
 * VLAN").
 *
 * The table engine is modelled on the register writes: a TABLE_CMD write of
 * the VLAN table (kind 1) stores TABLE_WRITE_WORD(0) in the row, or puts the
 * row in TABLE_READ_WORD(0) for a read.
 *
 * Usage: odi_switch_mgmt_row_test. Returns non-zero on any failure.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "odi_switch_unity.h"
#include "../kernel/extra/drivers/net/ethernet/odi/odi_switch_cmd.c"
#include "../kernel/extra/drivers/net/ethernet/odi/odi_switch_bdgconn.c"
#include "../kernel/extra/drivers/net/ethernet/odi/odi_switch_mgmt.c"

#include "bdgconn_rules.h"

static int failures;

static void ok(int cond, const char *label)
{
	printf("  %-70s %s\n", label, cond ? "ok" : "FAIL");
	if (!cond)
		failures++;
}

#define UNTAG_HOST	0x10U	/* bit 4: the host port (0) in the untag set */
#define SENTINEL	0xf0U	/* the boot sweep and the first pass of cmd 51 */
#define VLAN_KIND	1U	/* TABLE_KIND of the VLAN table (odi_switch_hw.h) */

/* ---- the VLAN table, as the engine holds it -------------------------------- */

static uint32_t vlan[4096];
static uint32_t watch_vid;		/* a row whose writes are counted below */
static unsigned int watch_writes;	/* writes of it */
static unsigned int watch_untagged;	/* writes of it with the host port untagged */
static unsigned int row_writes[4096];	/* writes per row since vlan_mark() */
static uint32_t fail_row;		/* a row whose next writes time out */
static unsigned int fail_writes;	/* how many of them */
static int fail_stuck;			/* the engine is stuck on one of them */

static void engine(uint32_t off, uint32_t val)
{
	uint32_t row;

	if (off != ODI_SW_TABLE_CMD_OFF || !(val & (1U << 31)))
		return;
	if (fail_stuck) {
		/* The operation after a timed-out write finishes again. */
		fail_stuck = 0;
		odi_mock.poll_stuck = 0;
		odi_mock.regs[odi_mock_slot(ODI_SW_TABLE_STATUS_OFF)] = 0;
	}
	if ((val & 7U) != VLAN_KIND)
		return;
	row = (val >> 9) & 0xfffU;
	if ((val & (1U << 3)) && row == fail_row && fail_writes) {
		/* This write never finishes; the row is taken as written, the
		 * worst case for whoever has to put it back. */
		fail_writes--;
		fail_stuck = 1;
		odi_mock.poll_stuck = 1;
		odi_mock.regs[odi_mock_slot(ODI_SW_TABLE_STATUS_OFF)] = ODI_SW_TABLE_STATUS_IN_PROGRESS;
	}
	if (val & (1U << 3)) {
		vlan[row] = odi_mock.regs[odi_mock_slot(ODI_SW_TABLE_WRITE_WORD(0))];
		row_writes[row]++;
		if (row == watch_vid) {
			watch_writes++;
			if (vlan[row] & UNTAG_HOST)
				watch_untagged++;
		}
	} else {
		odi_mock.regs[odi_mock_slot(ODI_SW_TABLE_READ_WORD(0))] = vlan[row];
	}
}

static void vlan_mark(void)
{
	memset(row_writes, 0, sizeof row_writes);
	watch_writes = 0;
	watch_untagged = 0;
}

/* Whether a frame of `vid` the CPU sends leaves the host port tagged. */
static int host_tagged(uint32_t vid)
{
	return !(vlan[vid] & UNTAG_HOST);
}

/* Every row 1..4095 equals ref, except `skip` (0: none). */
static uint32_t ref[4096];

static int rows_as_ref(uint32_t skip)
{
	uint32_t r;

	for (r = 1; r < 4096; r++)
		if (r != skip && vlan[r] != ref[r])
			return 0;
	return 1;
}

static void ref_take(void)
{
	memcpy(ref, vlan, sizeof ref);
}

/* ---- the stick ------------------------------------------------------------- */

static void svc_vids(const unsigned int *v, unsigned int n)
{
	unsigned long map[ODI_SW_MGMT_SVC_LONGS];
	const unsigned int bits = 8U * sizeof(unsigned long);
	unsigned int i;

	for (i = 0; i < ODI_SW_MGMT_SVC_LONGS; i++)
		map[i] = 0;
	for (i = 0; i < n; i++)
		map[v[i] / bits] |= 1UL << (v[i] % bits);
	odi_sw_mgmt_svc_set(map);
}

/* A boot up to omcid: the sdkinit sweep of rows 1..4095 (enum
 * odi_replay_fill), then the management VLAN as switch_init applies it. */
static void boot(uint32_t mgmt)
{
	odi_mock_reset();
	odi_switch_cmd_reset_state();
	odi_mock_write_hook = engine;
	memset(vlan, 0, sizeof vlan);
	vlan_mgmt_vid = 0;	/* a fresh kernel holds no row */
	svc_vids(NULL, 0);
	odi_sw_vlan_members_fill(1, 4095);
	ref_take();
	vlan_mark();
	ok(odi_sw_mgmt_boot(mgmt) == 0, mgmt ? "boot with the management VLAN" : "boot without it");
}

static int activate(int id, const struct omci_vlan_oper *vr)
{
	struct omci_bdgconn b;

	bdg_conn(&b, id, OMCI_DIR_BI, 5, 0, 0, vr);
	return odi_switch_cmd(51, &b, sizeof b);
}

static int deactivate(int id)
{
	int32_t sid = id;

	return odi_switch_cmd(50, &sid, sizeof sid);
}

/* What omcid does at the end of a rebuild: the service VIDs, then the
 * management VLAN asked for applied again (odi_switch.service_vids). */
static void rebuilt(const unsigned int *v, unsigned int n, uint32_t mgmt)
{
	svc_vids(v, n);
	(void)odi_sw_mgmt_apply(mgmt);
}

int main(void)
{
	struct omci_vlan_oper vr;
	static const unsigned int svc10[] = { 10 }, svc4000[] = { 4000 };

	puts("never provisioned, the management VLAN set at boot:");
	boot(4000);
	ok(vlan[4000] == (SENTINEL & ~UNTAG_HOST), "row 4000: the sweep word, the host port out of the untag set");
	ok(host_tagged(4000), "so its frames leave the host port tagged");
	ok(!host_tagged(4001), "a row of no management VLAN still untags them (the sweep)");
	ok(rows_as_ref(4000), "no other row written");
	ok(odi_sw_vlan_mgmt_vid() == 4000 && odi_sw_vlan_mgmt_word() == SENTINEL,
	   "the hold keeps the word the sweep wrote");
	ok(odi_sw_mgmt_vid == 4000, "and the rules are in");

	puts("off before any provisioning:");
	ok(odi_sw_mgmt_apply(0) == 0, "off");
	ok(vlan[4000] == SENTINEL && rows_as_ref(0), "row 4000 back to the sweep word, every row as the boot left it");
	ok(odi_sw_vlan_mgmt_vid() == 0, "nothing held");

	puts("moved before any provisioning:");
	ok(odi_sw_mgmt_apply(2222) == 0 && odi_sw_mgmt_apply(4000) == 0, "2222, then 4000");
	ok(vlan[2222] == SENTINEL, "row 2222 back to the sweep word");
	ok(vlan[4000] == (SENTINEL & ~UNTAG_HOST), "row 4000 held");
	ok(rows_as_ref(4000), "no other row changed");

	puts("provisioning after the management VLAN:");
	watch_vid = 4000;
	vlan_mark();
	bdg_gen_manual(&vr, 10, 0, 0);
	ok(activate(1, &vr) == 0, "cmd 51: a service on VID 10");
	ok(watch_writes >= 2, "cmd 51 wrote row 4000 (its first pass and its second)");
	ok(watch_untagged == 0, "never with the host port untagged, not even in the first pass");
	ok(vlan[4000] == vlan_default(), "row 4000 as cmd 51 left every other row");
	ok(odi_sw_vlan_mgmt_word() == vlan_default(), "the hold now keeps the cmd 51 word");
	ok(vlan[10] == vlan_row_of(10) && vlan[3999] == vlan_default() && vlan[4095] == SENTINEL,
	   "the service row and the others as cmd 51 computes them");
	rebuilt(svc10, 1, 4000);
	ok(odi_sw_mgmt_vid == 4000 && odi_sw_mgmt_clash == 0, "the service VIDs leave the management VLAN on");
	ref_take();
	ref[4000] = vlan_default();
	ok(odi_sw_mgmt_apply(0) == 0 && vlan[4000] == vlan_default() && rows_as_ref(0),
	   "off: row 4000 the cmd 51 word, every row as cmd 51 left it");

	puts("provisioning before the management VLAN:");
	boot(0);
	ok(activate(1, &vr) == 0, "cmd 51: a service on VID 10");
	rebuilt(svc10, 1, 0);
	ref_take();
	vlan_mark();
	ok(odi_sw_mgmt_apply(4000) == 0 && odi_sw_mgmt_vid == 4000, "the management VLAN on, live");
	ok(row_writes[4000] == 0 && host_tagged(4000), "row 4000 already sends tagged: not written");
	ok(rows_as_ref(0), "no row changed");
	ok(odi_sw_mgmt_apply(0) == 0 && rows_as_ref(0), "off: every row as cmd 51 left it");

	puts("re-provisioning and a MIB reset under the management VLAN:");
	boot(4000);
	watch_vid = 4000;
	vlan_mark();
	ok(activate(1, &vr) == 0, "cmd 51: the service on VID 10");
	rebuilt(svc10, 1, 4000);
	ok(deactivate(1) == 0, "the service released (a MIB reset)");
	rebuilt(NULL, 0, 4000);
	ok(vlan[10] == vlan_default(), "row 10 back to the default");
	ok(activate(2, &vr) == 0, "cmd 51: provisioned again");
	bdg_gen_forward_all(&vr);
	ok(activate(3, &vr) == 0, "cmd 51: a forward-all service (members on every row)");
	ok(vlan[4000] == vlan_default() && (vlan_default() & ODI_SW_VLAN_ROW_MBR_MASK),
	   "row 4000 carries the forward-all members");
	ok(deactivate(3) == 0, "forward-all released (every row rewritten)");
	ok(watch_untagged == 0 && host_tagged(4000), "row 4000 never written with the host port untagged");
	ok(odi_sw_mgmt_apply(0) == 0 && vlan[4000] == vlan_default(), "off: the word the provisioning meant");

	puts("a service takes the VID of the management VLAN:");
	boot(4000);
	bdg_gen_manual(&vr, 4000, 0, 0);
	ok(activate(5, &vr) == 0, "cmd 51: a service adding tag 4000 upstream, taking it off downstream");
	ok(vlan_row_of(4000) & UNTAG_HOST, "its row untags the host port");
	rebuilt(svc4000, 1, 4000);
	ok(odi_sw_mgmt_vid == 0 && odi_sw_mgmt_clash == 4000, "the management VLAN is suspended");
	ok(vlan[4000] == vlan_row_of(4000) && odi_sw_vlan_mgmt_vid() == 0,
	   "row 4000 is the service row, exactly as cmd 51 computed it");
	ok(deactivate(5) == 0, "the service goes");
	rebuilt(NULL, 0, 4000);
	ok(odi_sw_mgmt_vid == 4000 && odi_sw_mgmt_clash == 0, "the management VLAN is back");
	ok(host_tagged(4000) && odi_sw_vlan_mgmt_vid() == 4000, "and its row sends tagged again");

	puts("switch_init again with another VID:");
	boot(4000);
	ok(odi_sw_mgmt_boot(2222) == 0, "boot step with 2222");
	ok(vlan[4000] == SENTINEL && vlan[2222] == (SENTINEL & ~UNTAG_HOST), "row 4000 given back, row 2222 held");
	ok(odi_sw_mgmt_boot(0) == 0 && vlan[2222] == SENTINEL && rows_as_ref(0),
	   "boot step with none: every row as the sweep left it");

	puts("the table engine never finishes:");
	boot(0);
	odi_mock.regs[odi_mock_slot(ODI_SW_TABLE_STATUS_OFF)] = ODI_SW_TABLE_STATUS_IN_PROGRESS;
	odi_mock.poll_stuck = 1;
	ok(odi_sw_mgmt_apply(4000) != 0, "the management VLAN refused");
	ok(odi_sw_mgmt_vid == 0 && odi_sw_vlan_mgmt_vid() == 0, "no rule, no row held");
	odi_mock.poll_stuck = 0;
	odi_mock.regs[odi_mock_slot(ODI_SW_TABLE_STATUS_OFF)] = 0;
	ok(rows_as_ref(0), "no row changed");

	puts("the row read answers, its write times out:");
	boot(0);
	fail_row = 4000;
	fail_writes = 1;
	ok(odi_sw_mgmt_apply(4000) != 0, "the management VLAN refused");
	ok(fail_writes == 0, "the write of row 4000 was the one that timed out");
	ok(odi_sw_mgmt_vid == 0 && odi_sw_vlan_mgmt_vid() == 0, "no rule, no row held");
	ok(vlan[4000] == SENTINEL && rows_as_ref(0), "row 4000 written back to the sweep word");
	fail_row = 0;

	odi_mock_write_hook = NULL;
	if (failures) {
		fprintf(stderr, "odi_switch_mgmt_row_test: %d failure(s)\n", failures);
		return 1;
	}
	puts("odi_switch_mgmt_row_test: all checks passed");
	return 0;
}

/* SPDX-FileCopyrightText: 2026 Andre Ziviani */
/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * odi_switch_mgmt_test.c -- the two fixed ACL rules of the management VLAN
 * (odi_switch_mgmt.c): which frames each matches, what its action does with
 * them, the order of the writes (the valid bit last in, first out), the
 * registers around them, a change of VID, the refusals, a failed write, and
 * the frame test the RX hooks use.
 *
 * The VLAN row of the VID (odi_sw_vlan_mgmt_row(), odi_switch_cf.c) is
 * modelled here by the VID it holds, each change logged in the write order
 * as table TBL_ROW: taken before the first ACL write, given back after the
 * last. test/odi_switch_mgmt_row_test.c checks the row itself against the
 * boot sweep and cmd 51.
 *
 * As in odi_switch_acl_probe_test.c, a rule is checked by what it MATCHES:
 * a small matcher built from the plane semantics (ones plane: bits that must
 * be 1, zeros plane: bits that must be 0) is asked about frames, the key
 * built from the field codes the template registers hold; the action entry
 * is decoded by absolute bit number.
 */
#include <stdio.h>
#include <string.h>

#include "odi_switch_mock.h"
#include "../kernel/extra/drivers/net/ethernet/odi/odi_switch_hw.h"

#define ENTRIES 96
static uint32_t pat[ENTRIES][5], msk[ENTRIES][5], act_tbl[ENTRIES][3];
#define MAX_TW 64
static struct {
	uint32_t table, index, w0;
} tw[MAX_TW];
static unsigned int ntw;
static int tw_fail_at = -1;	/* the n-th write fails, -1 never */

int odi_switch_table_write(uint32_t table, uint32_t index, const uint32_t *data, uint32_t n)
{
	if (tw_fail_at >= 0 && (int)ntw == tw_fail_at) {
		ntw++;
		return -110;
	}
	if (index >= ENTRIES)
		abort();
	if (ntw < MAX_TW) {
		tw[ntw].table = table;
		tw[ntw].index = index;
		tw[ntw].w0 = data[0];
	}
	ntw++;
	if (table == ODI_SW_TBL_ACL_PATTERN)
		memcpy(pat[index], data, n * sizeof(uint32_t));
	else if (table == ODI_SW_TBL_ACL_PATTERN_MASK)
		memcpy(msk[index], data, n * sizeof(uint32_t));
	else if (table == ODI_SW_TBL_ACL_ACTIONS)
		memcpy(act_tbl[index], data, n * sizeof(uint32_t));
	else
		abort();
	return 0;
}

/* The VLAN row hold, as odi_switch_cf.c keeps it: the VID held (0 none);
 * a take logs TBL_ROW with the VID, a give-back TBL_ROW with 0. A take
 * fails (the row read) when it is the write tw_fail_at names, and then
 * holds nothing. */
#define TBL_ROW		0xffffU
static uint32_t row_vid;

static void row_log(uint32_t vid)
{
	if (ntw < MAX_TW) {
		tw[ntw].table = TBL_ROW;
		tw[ntw].index = vid;
		tw[ntw].w0 = 0;
	}
	ntw++;
}

int odi_sw_vlan_mgmt_row(uint32_t vid)
{
	if (vid == row_vid)
		return 0;
	if (row_vid) {
		row_vid = 0;
		row_log(0);
	}
	if (!vid)
		return 0;
	if (tw_fail_at >= 0 && (int)ntw == tw_fail_at) {
		ntw++;
		return -110;
	}
	row_vid = vid;
	row_log(vid);
	return 0;
}

uint32_t odi_sw_vlan_mgmt_vid(void)
{
	return row_vid;
}

#include "../kernel/extra/drivers/net/ethernet/odi/odi_switch_mgmt.c"

static int failures;

#define CHECK(cond, msg) do { \
	if (!(cond)) { \
		fprintf(stderr, "FAIL: %s (%s:%d)\n", msg, __FILE__, __LINE__); \
		failures++; \
	} \
} while (0)

static uint32_t reg(uint32_t off)
{
	return odi_mock.regs[odi_mock_slot(off)];
}

static void set_reg(uint32_t off, uint32_t v)
{
	odi_mock.regs[odi_mock_slot(off)] = v;
}

/* ---- the matcher ------------------------------------------------------ */

struct frame {
	unsigned int port;
	int vid;		/* the C-tag VID, -1 untagged */
	unsigned int pri;
};

static unsigned int slot_code(unsigned int t, unsigned int k)
{
	unsigned int n = 8U * t + k;

	return (reg(0x15008U + 4U * (n / 4U)) >> (7U * (n % 4U))) & 0x7fU;
}

static uint16_t field(unsigned int code, const struct frame *f)
{
	if (code == 0x09U && f->vid >= 0)
		return (uint16_t)((f->pri << 13) | (unsigned int)f->vid);
	return 0;
}

static int matches(unsigned int entry, const struct frame *f)
{
	uint32_t key[5] = { 0 };
	unsigned int tmpl = pat[entry][4] & 7U, k, i;

	if (!(pat[entry][0] & (1U << 16)))
		return 0;
	key[4] = tmpl | (1U << (10 + f->port));
	for (k = 0; k < 8; k++) {
		unsigned int lsb = 16U * k + 16U;

		key[4 - lsb / 32U] |= (uint32_t)field(slot_code(tmpl, k), f) << (lsb % 32U);
	}
	key[0] |= 1U << 16;
	for (i = 0; i < 5; i++)
		if ((pat[entry][i] & ~key[i]) || (msk[entry][i] & key[i]))
			return 0;
	return 1;
}

/* The forwarding decision, bits 42:41, and its port mask, 40:37. */
static uint32_t act_bits(unsigned int entry, unsigned int lsb, unsigned int width)
{
	uint32_t v = 0;
	unsigned int i;

	for (i = 0; i < width; i++) {
		unsigned int b = lsb + i;

		v |= ((act_tbl[entry][2 - b / 32U] >> (b % 32U)) & 1U) << i;
	}
	return v;
}

/* The decision the lowest matching entry with the forwarding class takes
 * for a frame: -1 none (the switch forwards it as without the rules). */
static int decision(const struct frame *f, unsigned int *entry)
{
	unsigned int e;

	for (e = 0; e < ENTRIES; e++) {
		if (!matches(e, f) || !(reg(0x15048U + 4U * e) & 0x10U))
			continue;
		if (entry)
			*entry = e;
		return (int)act_bits(e, 41, 2);
	}
	return -1;
}

static void boot_state(void)
{
	unsigned int w, e;

	odi_mock_reset();
	memset(pat, 0, sizeof pat);
	memset(msk, 0, sizeof msk);
	memset(act_tbl, 0, sizeof act_tbl);
	ntw = 0;
	tw_fail_at = -1;
	odi_sw_mgmt_vid = 0;
	row_vid = 0;
	/* Templates with junk and the unused top bits set (template 0 word 0
	 * as a stick read it after the boot and the replay: slot 0 code 1,
	 * slot 1 code 2, slot 2 code 3, slot 3 code 8), the lookup and
	 * the permit on for the UNI and the CPU only, so the PON bits are seen
	 * being turned on, every class word at reset. */
	for (w = 0; w < 14; w++)
		set_reg(0x15008U + 4U * w, 0xa0000000U | (0x01020304U * (w + 1U) & 0x0fffffffU));
	set_reg(0x15008U, 0x0100c101U);
	set_reg(0x15040U, 0x9);
	set_reg(0x15044U, 0x9);
	for (e = 0; e < ENTRIES; e++)
		set_reg(0x15048U + 4U * e, 0x7f);
	/* An extended VLAN discard of VID 4000 on the UNI, entry 16, template
	 * 5: the management rule must decide before it. */
	set_reg(0x15030U, 0xa0000000U | 0x09U);
	set_reg(0x15034U, 0xa0000000U);
	pat[16][0] = 1U << 16;
	pat[16][4] = (4000U << 16) | (1U << 10) | 5U;
	msk[16][4] = ((~4000U & 0xfffU) << 16) | (0x3eU << 10) | 2U;
	act_tbl[16][1] = 1U << 9;
	set_reg(0x15048U + 4U * 16U, 0x10);
}

static const struct frame uni_mgmt = { 0, 4000, 0 };
static const struct frame uni_mgmt_pri5 = { 0, 4000, 5 };
static const struct frame pon_mgmt = { 2, 4000, 0 };
static const struct frame uni_other = { 0, 10, 0 };
static const struct frame pon_other = { 2, 10, 0 };
static const struct frame uni_untagged = { 0, -1, 0 };
static const struct frame pon_untagged = { 2, -1, 0 };
static const struct frame cpu_mgmt = { 3, 4000, 0 };

/* The position in the write log of the first entry of `table` with index
 * `index` at or after `from`, ntw when there is none. */
static unsigned int tw_find(unsigned int from, uint32_t table, uint32_t index)
{
	unsigned int i;

	for (i = from; i < ntw && i < MAX_TW; i++)
		if (tw[i].table == table && tw[i].index == index)
			return i;
	return ntw;
}

static void test_install(void)
{
	unsigned int e = 99, i, w;
	uint32_t before[14];

	boot_state();
	for (w = 0; w < 14; w++)
		before[w] = reg(0x15008U + 4U * w);
	CHECK(decision(&uni_mgmt, &e) == 1 && e == 16, "before: the discard of entry 16 takes VID 4000");

	CHECK(odi_sw_mgmt_apply(4000) == 0, "apply 4000");
	CHECK(odi_sw_mgmt_vid == 4000, "the hooks see VID 4000");

	CHECK(decision(&uni_mgmt, &e) == 3 && e == 6, "UNI, VID 4000: trapped by entry 6, before the discard");
	CHECK(act_bits(6, 37, 4) == 0, "the trap names no port");
	CHECK(decision(&uni_mgmt_pri5, &e) == 3 && e == 6, "any priority");
	CHECK(decision(&pon_mgmt, &e) == 1 && e == 7, "PON, VID 4000: dropped by entry 7");
	CHECK(act_bits(7, 37, 4) == 0, "the drop names no port");
	CHECK(decision(&uni_other, NULL) == -1, "UNI, another VID: left alone");
	CHECK(decision(&pon_other, NULL) == -1, "PON, another VID: left alone");
	CHECK(decision(&uni_untagged, NULL) == -1, "UNI untagged: left alone");
	CHECK(decision(&pon_untagged, NULL) == -1, "PON untagged (OMCI): left alone");
	CHECK(decision(&cpu_mgmt, NULL) == -1, "what the CPU sends: left alone");
	CHECK(!matches(6, &pon_mgmt) && !matches(7, &uni_mgmt), "each rule on its own port");

	CHECK(reg(0x15048U + 4U * 6U) == 0x10 && reg(0x15048U + 4U * 7U) == 0x10,
	      "class words: the forwarding decision alone");
	CHECK(act_bits(6, 35, 2) == 0 && act_bits(7, 35, 2) == 0, "no log class");
	CHECK((pat[6][4] & 7U) == 0 && (pat[7][4] & 7U) == 0, "both on template 0");
	CHECK(reg(0x15008U) == 0x0100c109U, "template 0: slot 0 the C-tag, slots 1 to 3 kept");
	for (w = 1; w < 14; w++)
		CHECK(reg(0x15008U + 4U * w) == before[w], "no other template touched");
	CHECK(reg(0x15040U) == 0xd && reg(0x15044U) == 0xd, "lookup and permit on for the PON, nothing taken away");

	/* The valid bit of each rule goes in last, after its plane, action and
	 * class word; the UNI rule after the PON rule. */
	for (i = 0; i < ntw; i++)
		if (tw[i].table == ODI_SW_TBL_ACL_PATTERN && (tw[i].w0 & (1U << 16)))
			break;
	CHECK(i < ntw && tw[i].index == 7, "the PON rule goes valid first");
	CHECK(tw[ntw - 1].table == ODI_SW_TBL_ACL_PATTERN && tw[ntw - 1].index == 6 &&
	      (tw[ntw - 1].w0 & (1U << 16)), "the UNI rule goes valid last");
	/* The VLAN row before every ACL write, so the first frame the trap
	 * hands the stick is answered tagged. */
	CHECK(ntw > 0 && tw[0].table == TBL_ROW && tw[0].index == 4000 && row_vid == 4000,
	      "the VLAN row of 4000 is taken first, before any ACL write");
	CHECK(tw_find(1, TBL_ROW, 0) == ntw, "and not given back");

	ntw = 0;
	CHECK(odi_sw_mgmt_apply(4000) == 0 && ntw == 0, "the same VID again writes nothing");
}

static void test_change_and_off(void)
{
	unsigned int e = 99, i, first_zero = 99;

	boot_state();
	(void)odi_sw_mgmt_apply(4000);
	ntw = 0;
	CHECK(odi_sw_mgmt_apply(100) == 0, "apply 100");
	for (i = 0; i < ntw; i++)
		if (tw[i].table == ODI_SW_TBL_ACL_PATTERN && !(tw[i].w0 & (1U << 16))) {
			first_zero = i;
			break;
		}
	CHECK(first_zero == 0 && tw[0].index == 6, "the old UNI rule stops matching first");
	{
		unsigned int back = tw_find(0, TBL_ROW, 0), take = tw_find(0, TBL_ROW, 100);
		unsigned int last_old = 0;

		for (i = 0; i < back && i < MAX_TW; i++)
			if (tw[i].table == ODI_SW_TBL_ACL_ACTIONS && tw[i].index == 7)
				last_old = i;
		CHECK(back < ntw && last_old < back, "the row of 4000 goes back after both old rules are out");
		CHECK(take < ntw && back < take, "then the row of 100 is taken");
		for (i = back + 1; i < take && i < MAX_TW; i++)
			CHECK(tw[i].table == TBL_ROW, "nothing of the new rules before the new row");
		CHECK(row_vid == 100, "the row of 100 is held");
	}
	CHECK(decision(&uni_mgmt, &e) == 1 && e == 16, "VID 4000 back to the discard");
	CHECK(decision(&(struct frame){ 0, 100, 0 }, &e) == 3 && e == 6, "VID 100 trapped");
	CHECK(odi_sw_mgmt_vid == 100, "the hooks see VID 100");

	ntw = 0;
	CHECK(odi_sw_mgmt_apply(0) == 0, "off");
	CHECK(odi_sw_mgmt_vid == 0, "the hooks see none");
	CHECK(row_vid == 0 && ntw > 0 && tw[ntw - 1].table == TBL_ROW && tw[ntw - 1].index == 0,
	      "off: the VLAN row goes back last, after the rules");
	CHECK(!(pat[6][0] & (1U << 16)) && !(pat[7][0] & (1U << 16)), "both rules invalid");
	CHECK(!pat[6][4] && !msk[6][4] && !act_tbl[6][1] && !pat[7][4] && !msk[7][4] && !act_tbl[7][1],
	      "and empty");
	CHECK(reg(0x15048U + 4U * 6U) == 0x7f && reg(0x15048U + 4U * 7U) == 0x7f,
	      "class words back to their reset value, never 0");
	CHECK(reg(0x15040U) == 0xd && reg(0x15044U) == 0xd, "lookup and permit left on");
	CHECK(reg(0x15008U) == 0x0100c101U, "off: template 0 slot 0 back to the code it held");
	ntw = 0;
	CHECK(odi_sw_mgmt_apply(0) == 0 && ntw == 0, "off again writes nothing");
	CHECK(reg(0x15008U) == 0x0100c101U, "and leaves the template alone");
}

static void test_template(void)
{
	unsigned int w;
	uint32_t before[14];

	boot_state();
	for (w = 0; w < 14; w++)
		before[w] = reg(0x15008U + 4U * w);
	(void)odi_sw_mgmt_apply(4000);
	(void)odi_sw_mgmt_apply(100);
	CHECK(reg(0x15008U) == 0x0100c109U, "a change of VID keeps the C-tag in slot 0");
	(void)odi_sw_mgmt_apply(0);
	for (w = 0; w < 14; w++)
		CHECK(reg(0x15008U + 4U * w) == before[w], "on, moved, off: every template word as found");

	/* Slot 0 already the C-tag: nothing written, and that is what goes back. */
	boot_state();
	set_reg(0x15008U, 0x0100c109U);
	(void)odi_sw_mgmt_apply(4000);
	(void)odi_sw_mgmt_apply(0);
	CHECK(reg(0x15008U) == 0x0100c109U, "a slot 0 that held the C-tag keeps it");

	/* The boot: the platform step and the replay wrote the template
	 * since the rules were last in; the value taken is the one they left. */
	boot_state();
	(void)odi_sw_mgmt_apply(4000);
	set_reg(0x15008U, 0x00000101U);
	CHECK(odi_sw_mgmt_boot(4000) == 0, "boot with 4000");
	CHECK(reg(0x15008U) == 0x00000109U, "boot: slot 0 the C-tag over what the boot left");
	(void)odi_sw_mgmt_apply(0);
	CHECK(reg(0x15008U) == 0x00000101U, "off after the boot: the value the boot left");
}

static void test_refusals(void)
{
	boot_state();
	CHECK(odi_sw_mgmt_apply(1) == -22, "VID 1 refused");
	CHECK(odi_sw_mgmt_apply(4095) == -22, "VID 4095 refused");
	CHECK(odi_sw_mgmt_apply(5000) == -22, "VID 5000 refused");
	CHECK(ntw == 0 && odi_sw_mgmt_vid == 0, "a refusal writes nothing");
	CHECK(odi_sw_mgmt_boot(4095) == -22, "the boot refuses it too");
}

static void test_failure(void)
{
	unsigned int n;

	/* Every write in turn fails, the read of the VLAN row first: both rules
	 * end invalid, the VID reads 0, the row is given back. */
	for (n = 0; n < 9; n++) {
		boot_state();
		tw_fail_at = (int)n;
		CHECK(odi_sw_mgmt_apply(4000) != 0, "a failed write is reported");
		CHECK(odi_sw_mgmt_vid == 0, "and the hooks see no VID");
		CHECK(!(pat[6][0] & (1U << 16)) && !(pat[7][0] & (1U << 16)), "and no rule is valid");
		CHECK(decision(&uni_mgmt, NULL) == 1, "VID 4000 as before the rules");
		CHECK(reg(0x15008U) == 0x0100c101U, "and template 0 as found");
		CHECK(row_vid == 0, "and the VLAN row given back");
	}
	/* The row cannot be taken: no ACL write at all. */
	boot_state();
	tw_fail_at = 0;
	CHECK(odi_sw_mgmt_apply(4000) != 0 && ntw == 1, "a failed VLAN row read: no rule written");
}

static void test_boot(void)
{
	unsigned int e;

	boot_state();
	/* As the boot finds it: the VID said in, the tables emptied since. */
	odi_sw_mgmt_vid = 4000;
	CHECK(odi_sw_mgmt_boot(4000) == 0, "boot with 4000");
	CHECK(decision(&uni_mgmt, &e) == 3 && e == 6, "written again after the clean");
	CHECK(row_vid == 4000, "and the VLAN row of 4000 held");
	/* The boot step does not sweep the VLAN table: a row an earlier call
	 * held goes back, the one asked for is taken. */
	CHECK(odi_sw_mgmt_boot(100) == 0 && row_vid == 100, "boot with another VID moves the row");
	CHECK(odi_sw_mgmt_boot(0) == 0 && odi_sw_mgmt_vid == 0, "boot with none");
	CHECK(row_vid == 0, "and gives the row back");
}

/* ---- a service of the OLT holds the VID ---------------------------------- */

static void svc_clear(void)
{
	unsigned long none[ODI_SW_MGMT_SVC_LONGS];
	unsigned int i;

	for (i = 0; i < ODI_SW_MGMT_SVC_LONGS; i++)
		none[i] = 0;
	odi_sw_mgmt_svc_set(none);
}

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

static void test_clash(void)
{
	static const unsigned int a[] = { 2, 100 }, b[] = { 100, 4094 }, c[] = { 2, 4094 };
	unsigned int e = 99, w;
	uint32_t before[14];

	/* The service holds VID 2 before the rules are asked for it: the
	 * rules stay out, nothing is written, the VID is reported. */
	boot_state();
	svc_clear();
	for (w = 0; w < 14; w++)
		before[w] = reg(0x15008U + 4U * w);
	svc_vids(a, 2);
	CHECK(odi_sw_mgmt_apply(2) == 0, "VID 2 held by a service: not an error");
	CHECK(odi_sw_mgmt_vid == 0 && odi_sw_mgmt_clash == 2, "no rule, the clash says 2");
	CHECK(ntw == 0, "nothing written");
	CHECK(decision(&(struct frame){ 0, 2, 0 }, NULL) == -1, "service frames of VID 2 reach the switch as before");
	for (w = 0; w < 14; w++)
		CHECK(reg(0x15008U + 4U * w) == before[w], "no template touched");

	/* A free VID goes in as always, and the clash is gone. */
	CHECK(odi_sw_mgmt_apply(4000) == 0 && odi_sw_mgmt_vid == 4000 && odi_sw_mgmt_clash == 0,
	      "a VID no service holds is installed");

	/* The service appears under rules that are in: they go out. */
	svc_vids(c, 2);
	CHECK(odi_sw_mgmt_apply(100) == 0 && odi_sw_mgmt_vid == 100, "VID 100 installed while the set holds 2 and 4094");
	CHECK(decision(&(struct frame){ 0, 100, 0 }, &e) == 3 && e == 6, "VID 100 trapped");
	svc_vids(b, 2);
	CHECK(odi_sw_mgmt_apply(100) == 0 && odi_sw_mgmt_vid == 0 && odi_sw_mgmt_clash == 100,
	      "a service takes VID 100 under installed rules: they go out");
	CHECK(row_vid == 0, "and the VLAN row of 100 is the service row again");
	CHECK(!(pat[6][0] & (1U << 16)) && !(pat[7][0] & (1U << 16)), "both rules invalid");
	CHECK(decision(&(struct frame){ 0, 100, 0 }, NULL) == -1, "service frames of VID 100 pass");
	CHECK(reg(0x15008U) == 0x0100c101U, "template 0 as found");

	/* The service goes: the rules come back by themselves. */
	svc_clear();
	CHECK(odi_sw_mgmt_apply(100) == 0 && odi_sw_mgmt_vid == 100 && odi_sw_mgmt_clash == 0,
	      "the clash ends: the rules are back");
	CHECK(decision(&(struct frame){ 0, 100, 0 }, &e) == 3 && e == 6, "VID 100 trapped again");
	CHECK(decision(&(struct frame){ 2, 100, 0 }, &e) == 1 && e == 7, "and dropped from the PON");

	/* Off while held: the clash is not remembered. */
	svc_vids(b, 2);
	(void)odi_sw_mgmt_apply(100);
	CHECK(odi_sw_mgmt_apply(0) == 0 && odi_sw_mgmt_clash == 0 && odi_sw_mgmt_vid == 0, "off clears the clash");

	/* The boot with a VID a set already holds. */
	boot_state();
	svc_vids(a, 2);
	CHECK(odi_sw_mgmt_boot(2) == 0 && odi_sw_mgmt_vid == 0 && odi_sw_mgmt_clash == 2,
	      "boot: held VID stays out");
	CHECK(row_vid == 0, "boot: its VLAN row is not taken");
	svc_clear();
	CHECK(odi_sw_mgmt_boot(2) == 0 && odi_sw_mgmt_vid == 2 && odi_sw_mgmt_clash == 0,
	      "boot: free VID goes in");
	svc_clear();
	odi_sw_mgmt_clash = 0;
}

static void test_frame(void)
{
	uint8_t f[64];

	memset(f, 0, sizeof f);
	f[12] = 0x81; f[13] = 0x00; f[14] = 0x2f; f[15] = 0xa0;	/* priority 1, VID 4000 */
	f[16] = 0x08; f[17] = 0x00;
	CHECK(odi_sw_mgmt_frame(4000, f, sizeof f), "a frame of VID 4000, any priority");
	CHECK(!odi_sw_mgmt_frame(0, f, sizeof f), "no VID: no frame is one");
	CHECK(!odi_sw_mgmt_frame(100, f, sizeof f), "another VID");
	CHECK(!odi_sw_mgmt_frame(4000, f, 15), "too short for a tag");
	f[12] = 0x88; f[13] = 0xa8;
	CHECK(!odi_sw_mgmt_frame(4000, f, sizeof f), "an S-tag is not the C-tag the rule matches");
	f[12] = 0x08; f[13] = 0x00;
	CHECK(!odi_sw_mgmt_frame(4000, f, sizeof f), "untagged");
}

int main(void)
{
	test_install();
	test_change_and_off();
	test_template();
	test_refusals();
	test_failure();
	test_boot();
	test_clash();
	test_frame();
	if (failures) {
		fprintf(stderr, "odi_switch_mgmt_test: %d failure(s)\n", failures);
		return 1;
	}
	printf("odi_switch_mgmt_test: all checks passed\n");
	return 0;
}

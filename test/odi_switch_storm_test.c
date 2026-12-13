/* SPDX-FileCopyrightText: 2026 Andre Ziviani */
/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * odi_switch_storm_test.c -- cmd 59 and 60 (ME 298, the Dot1 rate limiter)
 * as storm control, against the register mock:
 *
 *   a set programs a packet-mode meter and binds the class on the UNI port,
 *     selector first, enable second
 *   the CIR in bytes a second becomes packets a second (CIR / 64)
 *   a set on the same slot reprograms the meter in place
 *   a CIR of 0 or past the meter range releases the slot
 *   a CIR below the floor, the PON or CPU port, a bad kind or slot, a second
 *     slot of the same kind on a port: refused, nothing written
 *   a delete releases the meter and the class; one that names nothing answers 15
 *   the pool (meters 0 to 14) runs out with -12 and a delete gives a meter back
 *   meter 15, the CPU port queue meter, is never handed out, written or reset
 *   a MIB reset puts every slot back
 *
 * The starting words are what the other open implementation reads out of
 * reset: every meter rate 0x7ffff, bucket 0x3fff, every class off.
 */
#include <stdio.h>
#include <string.h>

#include "odi_switch_unity.h"
#include "../kernel/extra/drivers/net/ethernet/odi/odi_switch_cmd.c"
#include "../kernel/extra/drivers/net/ethernet/odi/odi_switch_bdgconn.c"

static int failures;

#define CHECK(cond, msg) do { \
	if (!(cond)) { \
		fprintf(stderr, "FAIL: %s (%s:%d)\n", msg, __FILE__, __LINE__); \
		failures++; \
	} \
} while (0)

#define UC_EN	0x17040U
#define MC_EN	0x17044U
#define BC_EN	0x17048U
#define UC_SEL	0x17050U
#define MC_SEL	0x17054U
#define BC_SEL	0x17058U
#define HI(m)	(0x25004U + 8U * (m))
#define LO(m)	(0x25008U + 8U * (m))
#define EXCEEDED 0x25084U
#define LO_RESET (0x3fffU << 1)
#define LO_PKT	(LO_RESET | (1U << 17))

static uint32_t reg(uint32_t addr)
{
	return odi_mock.regs[odi_mock_slot(addr)];
}

static void set_reg(uint32_t addr, uint32_t v)
{
	odi_mock.regs[odi_mock_slot(addr)] = v;
}

static void setup(void)
{
	unsigned int m;

	odi_mock_reset();
	odi_switch_cmd_reset_state();
	for (m = 0; m < 16; m++) {
		set_reg(HI(m), 0x7ffffU);
		set_reg(LO(m), LO_RESET);
	}
}

static unsigned int writes(void)
{
	unsigned int i, n = 0;

	for (i = 0; i < odi_mock.log_n; i++)
		if (odi_mock.log[i].kind == 'W')
			n++;
	return n;
}

/* Position of the first write to addr in the log, or -1. */
static int first_write(uint32_t addr)
{
	unsigned int i;

	for (i = 0; i < odi_mock.log_n; i++)
		if (odi_mock.log[i].kind == 'W' && odi_mock.log[i].addr == addr)
			return (int)i;
	return -1;
}

static unsigned int odi_mock_writes_to(uint32_t addr)
{
	unsigned int i, n = 0;

	for (i = 0; i < odi_mock.log_n; i++)
		if (odi_mock.log[i].kind == 'W' && odi_mock.log[i].addr == addr)
			n++;
	return n;
}

static int rl_set(uint32_t slot, uint32_t mask, uint32_t kind, uint32_t cir)
{
	struct omci_dot1rl a = { .slot = slot, .portMask = mask, .kind = kind,
				 .cir = cir, .cbs = 4000 };

	return odi_switch_cmd(OMCI_DOT1RL_SET_CMD, &a, sizeof a);
}

static int rl_del(uint32_t slot, uint32_t mask, uint32_t kind)
{
	struct omci_dot1rl a = { .slot = slot, .portMask = mask, .kind = kind };

	return odi_switch_cmd(OMCI_DOT1RL_DEL_CMD, &a, sizeof a);
}

static void test_set_and_delete(void)
{
	setup();
	CHECK(rl_set(0, 1, OMCI_DOT1RL_BC, 125000) == 0, "a broadcast limit is taken");
	CHECK(reg(HI(0)) == 1953U, "125000 bytes/s is 1953 packets/s on meter 0");
	CHECK(reg(LO(0)) == LO_PKT, "meter 0 counts packets with the default bucket");
	CHECK(reg(BC_SEL) == 0U, "port 0 selects meter 0");
	CHECK(reg(BC_EN) == 1U, "the broadcast class is on for port 0");
	CHECK(reg(UC_EN) == 0U && reg(MC_EN) == 0U, "the other classes stay off");
	CHECK(first_write(BC_SEL) < first_write(BC_EN),
	      "the selector is written before the enable bit");
	CHECK(first_write(HI(0)) < first_write(BC_EN),
	      "the meter is programmed before the class goes live");
	CHECK(first_write(EXCEEDED) >= 0 && first_write(EXCEEDED) < first_write(BC_EN),
	      "the latch of the meter is cleared (a write of one) before the class goes live");

	CHECK(rl_set(1, 1, OMCI_DOT1RL_UC_FLOOD, 64000) == 0, "an unknown-unicast limit is taken");
	CHECK(reg(HI(1)) == 1000U, "64000 bytes/s is 1000 packets/s on meter 1");
	CHECK(reg(UC_SEL) == 1U && reg(UC_EN) == 1U, "unicast selects meter 1");
	CHECK(rl_set(2, 1, OMCI_DOT1RL_MC, 6400) == 0, "a multicast limit is taken");
	CHECK(reg(HI(2)) == 100U, "6400 bytes/s is 100 packets/s on meter 2");
	CHECK(reg(MC_SEL) == 2U && reg(MC_EN) == 1U, "multicast selects meter 2");

	CHECK(rl_del(0, 1, OMCI_DOT1RL_BC) == 0, "the broadcast limit is deleted");
	CHECK(reg(BC_EN) == 0U && reg(BC_SEL) == 0U, "the class is off and the selector back");
	CHECK(reg(HI(0)) == 0x7ffffU && reg(LO(0)) == LO_RESET,
	      "meter 0 is back at no limit");
	CHECK(reg(UC_EN) == 1U && reg(MC_EN) == 1U, "the other two are untouched");
	CHECK(rl_del(0, 1, OMCI_DOT1RL_BC) == 15, "a delete of nothing answers 15");
	CHECK(rl_del(1, 1, OMCI_DOT1RL_MC) == 15, "a delete naming the wrong kind answers 15");
	CHECK(reg(UC_EN) == 1U, "and it released nothing");
}

static void test_in_place_and_unlimited(void)
{
	setup();
	CHECK(rl_set(3, 1, OMCI_DOT1RL_BC, 64000) == 0, "first set");
	CHECK(rl_set(3, 1, OMCI_DOT1RL_BC, 128000) == 0, "same slot, new CIR");
	CHECK(reg(HI(0)) == 2000U, "meter 0 reprogrammed in place");
	CHECK(odi_sw_meter_alloc() == 1, "no second meter was taken");
	odi_sw_meter_free(1);

	CHECK(rl_set(3, 1, OMCI_DOT1RL_BC, 0) == 0, "CIR 0 is no limit");
	CHECK(reg(BC_EN) == 0U && reg(HI(0)) == 0x7ffffU, "the slot is released");
	CHECK(rl_set(3, 1, OMCI_DOT1RL_BC, 64000) == 0, "and can be taken again");
	CHECK(rl_set(3, 1, OMCI_DOT1RL_BC, 0xffffffffU) == 0, "a CIR past the meter is no limit");
	CHECK(reg(BC_EN) == 0U, "released again");
	CHECK(rl_set(4, 1, OMCI_DOT1RL_BC, 0) == 0, "CIR 0 on an empty slot is fine");
	CHECK(rl_set(4, 1, OMCI_DOT1RL_BC, 64000) == 0, "another slot, same port after a release");
}

static void test_refusals(void)
{
	unsigned int w;

	setup();
	CHECK(rl_set(0, 1, OMCI_DOT1RL_BC, 64000) == 0, "setup limit");
	odi_mock.log_n = 0;
	CHECK(rl_set(0, 1, OMCI_DOT1RL_BC, 639) == -22, "a CIR below the floor is refused");
	CHECK(reg(HI(0)) == 1000U && reg(BC_EN) == 1U, "the slot keeps its limit");
	CHECK(rl_set(1, 4, OMCI_DOT1RL_BC, 64000) != 0, "the PON port is refused");
	CHECK(rl_set(1, 8, OMCI_DOT1RL_BC, 64000) != 0, "the CPU port is refused");
	CHECK(rl_set(1, 0, OMCI_DOT1RL_BC, 64000) != 0, "an empty mask is refused");
	CHECK(rl_set(1, 1, 3, 64000) != 0, "a kind past 2 is refused");
	CHECK(rl_set(16, 1, OMCI_DOT1RL_BC, 64000) != 0, "a slot past the table is refused");
	CHECK(rl_set(1, 1, OMCI_DOT1RL_BC, 64000) == -16, "a second broadcast slot on the port is refused");
	CHECK(rl_del(16, 1, OMCI_DOT1RL_BC) != 0, "a delete past the table is refused");
	w = writes();
	CHECK(w == 0U, "no refusal wrote a register");
	CHECK(odi_switch_cmd(OMCI_DOT1RL_SET_CMD, &w, 4) == -1, "a short buffer is refused");
}

static void test_pool(void)
{
	unsigned int i;
	int rc;

	setup();
	/* One port has only three kinds, so fill the pool with meters taken
	 * elsewhere, leaving 13 and 14 to the limiters. */
	for (i = 0; i < 13; i++)
		CHECK(odi_sw_meter_alloc() == (int)i, "the pool hands out the lowest free meter");
	CHECK(rl_set(0, 1, OMCI_DOT1RL_BC, 64000) == 0, "meter 13");
	CHECK(rl_set(1, 1, OMCI_DOT1RL_UC_FLOOD, 64000) == 0, "meter 14");
	CHECK(reg(BC_SEL) == 13U && reg(UC_SEL) == 14U, "selectors hold 13 and 14");
	rc = rl_set(2, 1, OMCI_DOT1RL_MC, 64000);
	CHECK(rc == -12, "the fifteenth meter is refused, meter 15 is not the pool");
	CHECK(reg(MC_EN) == 0U, "and the class stays off");
	CHECK(rl_del(0, 1, OMCI_DOT1RL_BC) == 0, "a delete gives a meter back");
	CHECK(rl_set(2, 1, OMCI_DOT1RL_MC, 64000) == 0, "which the next set takes");
	CHECK(reg(MC_SEL) == 13U, "it is meter 13");
}

/* Meter 15 is the CPU port queue meter (rate 5000, packet mode after module
 * load): never handed out, never written, whatever path runs. */
static void test_reserved_meter(void)
{
	unsigned int i;

	setup();
	set_reg(HI(15), 0x1388U);
	set_reg(LO(15), 0x00027fffU);
	odi_mock.log_n = 0;
	for (i = 0; i < 15; i++)
		CHECK(odi_sw_meter_alloc() == (int)i, "meters 0 to 14 are handed out");
	CHECK(odi_sw_meter_alloc() == -1, "the sixteenth allocation fails, 15 is never handed out");
	odi_sw_meter_free(15);
	odi_sw_meter_pps_set(15, 100);
	for (i = 0; i < 15; i++)
		odi_sw_meter_free(i);
	CHECK(rl_set(0, 1, OMCI_DOT1RL_BC, 64000) == 0, "a limiter");
	CHECK(rl_set(1, 1, OMCI_DOT1RL_UC_FLOOD, 64000) == 0, "another");
	CHECK(rl_set(2, 1, OMCI_DOT1RL_MC, 64000) == 0, "a third");
	CHECK(odi_switch_cmd(OMCI_MIB_RESET_CMD, NULL, 0) == 0, "MIB reset");
	CHECK(odi_mock_writes_to(HI(15)) == 0U && odi_mock_writes_to(LO(15)) == 0U,
	      "no write to meter 15 on any path");
	CHECK(reg(HI(15)) == 0x1388U && reg(LO(15)) == 0x00027fffU, "meter 15 still reads as module load left it");
	{
		unsigned int k, bad = 0;

		for (k = 0; k < odi_mock.log_n; k++)
			if (odi_mock.log[k].kind == 'W' && odi_mock.log[k].addr == EXCEEDED &&
			    (odi_mock.log[k].val & (1U << 15)))
				bad++;
		CHECK(bad == 0U, "its latch is never cleared either");
	}
}

static void test_mib_reset(void)
{
	setup();
	CHECK(rl_set(0, 1, OMCI_DOT1RL_BC, 64000) == 0, "bc");
	CHECK(rl_set(1, 1, OMCI_DOT1RL_UC_FLOOD, 64000) == 0, "uc");
	CHECK(rl_set(2, 1, OMCI_DOT1RL_MC, 64000) == 0, "mc");
	CHECK(odi_switch_cmd(OMCI_MIB_RESET_CMD, NULL, 0) == 0, "MIB reset");
	CHECK(reg(BC_EN) == 0U && reg(UC_EN) == 0U && reg(MC_EN) == 0U, "every class is off");
	CHECK(reg(BC_SEL) == 0U && reg(UC_SEL) == 0U && reg(MC_SEL) == 0U, "every selector is back");
	CHECK(reg(HI(0)) == 0x7ffffU && reg(HI(1)) == 0x7ffffU && reg(HI(2)) == 0x7ffffU,
	      "every meter is back at no limit");
	CHECK(odi_sw_meter_alloc() == 0, "the pool is empty again");
	CHECK(rl_set(0, 1, OMCI_DOT1RL_BC, 64000) == 0, "slot 0 can be taken afresh");
}

static void test_neighbours(void)
{
	setup();
	/* A selector word that already carries another port, and an enable
	 * word with another port on: the read-modify-write keeps them. */
	set_reg(BC_SEL, 0x00003300U);
	set_reg(BC_EN, 0x0000000cU);
	CHECK(rl_set(0, 1, OMCI_DOT1RL_BC, 64000) == 0, "set");
	CHECK(reg(BC_SEL) == 0x00003300U, "the other ports selectors are kept");
	CHECK(reg(BC_EN) == 0x0000000dU, "the other ports enable bits are kept");
	CHECK(rl_del(0, 1, OMCI_DOT1RL_BC) == 0, "delete");
	CHECK(reg(BC_SEL) == 0x00003300U && reg(BC_EN) == 0x0000000cU, "and still after the delete");
}

int main(void)
{
	test_set_and_delete();
	test_in_place_and_unlimited();
	test_refusals();
	test_pool();
	test_reserved_meter();
	test_mib_reset();
	test_neighbours();
	if (failures) {
		fprintf(stderr, "odi_switch_storm_test: %d failure(s)\n", failures);
		return 1;
	}
	puts("odi_switch_storm_test: ok");
	return 0;
}

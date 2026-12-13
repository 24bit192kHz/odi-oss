/* SPDX-FileCopyrightText: 2026 Andre Ziviani */
/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * odi_switch_cmd61_test.c -- the age of a bridge table entry (ME 50) that
 * OMCI_BRIDGE_TBL_CMD returns: the counter step times the counter value, as
 * a 12-bit number of seconds, capped at 4095 rather than wrapped. The L2
 * walk and the ageing time are faked; the command is the real one. Part of
 * `make test-host`.
 */
#include <stdio.h>
#include <string.h>

#include "odi_switch_unity.h"

static uint32_t fake_ageing_tenths;
static uint8_t fake_age;

static int fake_l2_next(uint32_t *index, struct odi_sw_l2_row *row)
{
	if (*index > 0)
		return ODI_SW_L2_NEXT_NONE;
	memset(row, 0, sizeof(*row));
	row->type = ODI_SW_L2_UCAST;
	row->port = 1;
	row->age = fake_age;
	row->mac[5] = 1;
	return 0;
}

static uint32_t fake_ticks(void)
{
	return fake_ageing_tenths;
}

#define odi_switch_l2_next fake_l2_next
#define odi_sw_l2_aging_ticks_get fake_ticks
#include "../kernel/extra/drivers/net/ethernet/odi/odi_switch_cmd.c"
#undef odi_switch_l2_next
#undef odi_sw_l2_aging_ticks_get
#include "../kernel/extra/drivers/net/ethernet/odi/odi_switch_bdgconn.c"

static int failures;

static void ok(int cond, const char *label)
{
	printf("  %-70s %s\n", label, cond ? "ok" : "FAIL");
	if (!cond)
		failures++;
}

/* The age field of the first entry for the given ageing time (seconds) and
 * counter value. */
static unsigned int age_of(uint32_t seconds, uint8_t age)
{
	struct omci_bridge_tbl t;

	memset(&t, 0, sizeof(t));
	t.port = 1;
	fake_ageing_tenths = seconds * 10U;
	fake_age = age;
	if (odi_switch_cmd(OMCI_BRIDGE_TBL_CMD, &t, sizeof(t)) != 0 || t.count != 1)
		return 0xffffU;
	return (((unsigned int)t.entry[0] << 8) | t.entry[1]) >> 4;
}

int main(void)
{
	odi_switch_cmd_reset_state();
	ok(age_of(300, 7) == 294, "ageing 300 s, counter 7: 294 s (7 steps of 42 s)");
	ok(age_of(300, 0) == 0, "counter 0: 0 s");
	ok(age_of(7 * 4095, 1) == 4095, "a step of 4095 s: 4095");
	ok(age_of(7 * 5000, 1) == 4095, "a step of 5000 s: capped at 4095, not wrapped to 904");
	ok(age_of(36000, 7) == 4095, "a 10 hour ageing time, counter 7: capped at 4095");
	if (failures) {
		printf("odi_switch_cmd61_test: %d FAILED\n", failures);
		return 1;
	}
	printf("odi_switch_cmd61_test: ok\n");
	return 0;
}

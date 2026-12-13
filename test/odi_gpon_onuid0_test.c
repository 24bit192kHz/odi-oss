/* SPDX-FileCopyrightText: 2026 Andre Ziviani */
/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * odi_gpon_onuid0_test.c -- ONU-ID 0 is a valid ID (G.984.3 Table 5-1:
 * 0 to 253), not "none". The OLT assigns it through the real FSM and
 * hardware leaf: /proc/odi_gpon/status must show it (odi_gpon_onu_id_get()
 * reads odi_gpon_fsm_onu_id_get()), and the Dying_Gasp reboot notifier must
 * address it (odi_gpon_fsm_dying_gasp_id()), in O4 and O5. With no ID held
 * (O1, O2, O3, O6 and O7 for the notifier) both still say none, -1.
 * The upstream push and the wait for the queue to drain are two calls, so
 * the notifier holds odi_gpon_lock for the push only.
 */
#include <stdio.h>
#include <string.h>

#include "odi_switch_unity.h"
#include "../kernel/extra/drivers/net/ethernet/odi/odi_switch_cmd.c"
#include "../kernel/extra/drivers/net/ethernet/odi/odi_switch_bdgconn.c"
#include "../kernel/extra/drivers/net/ethernet/odi/odi_gpon_ploam.c"
#include "../kernel/extra/drivers/net/ethernet/odi/odi_gpon_fsm.c"
#include "../kernel/extra/drivers/net/ethernet/odi/odi_gpon_hw.c"

static int failures;

#define CHECK(cond, msg) do { \
	if (!(cond)) { \
		fprintf(stderr, "FAIL: %s (%s:%d)\n", msg, __FILE__, __LINE__); \
		failures++; \
	} \
} while (0)

static const uint8_t sn[8] = { 0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77 };

static void assign(struct odi_gpon_fsm *fsm, uint8_t id)
{
	struct odi_gpon_ploam msg;

	memset(&msg, 0, sizeof msg);
	msg.onu_id = ODI_GPON_ONU_ID_BROADCAST;
	msg.type = ODI_GPON_DS_ASSIGN_ONU_ID;
	msg.content[0] = id;
	memcpy(&msg.content[1], sn, 8U);
	odi_gpon_fsm_handle_event(fsm, odi_gpon_hw_ops(), NULL, ODI_GPON_EVENT_PLOAM_RX, &msg);
}

static void fresh(struct odi_gpon_fsm *fsm, enum odi_gpon_state state)
{
	odi_mock_reset();
	odi_gpon_hw_reset();
	odi_switch_ds_slot_reset();
	odi_gpon_fsm_init(fsm);
	odi_gpon_fsm_set_serial_number(fsm, sn);
	fsm->state = state;
}

static void test_id_zero(void)
{
	struct odi_gpon_fsm fsm;

	fresh(&fsm, ODI_GPON_STATE_O3);
	CHECK(odi_gpon_fsm_onu_id_get(&fsm) == -1, "O3, before Assign_ONU-ID: none");
	assign(&fsm, 0U);
	CHECK(fsm.state == ODI_GPON_STATE_O4, "Assign_ONU-ID 0 takes the ONU to O4");
	CHECK(odi_gpon_fsm_onu_id_get(&fsm) == 0, "ONU-ID 0 held in O4 is reported as 0, not -1");
	CHECK(odi_gpon_fsm_dying_gasp_id(&fsm) == 0, "Dying_Gasp addresses ONU-ID 0 in O4");

	fsm.state = ODI_GPON_STATE_O5;
	CHECK(odi_gpon_fsm_onu_id_get(&fsm) == 0, "ONU-ID 0 held in O5 is reported as 0");
	CHECK(odi_gpon_fsm_dying_gasp_id(&fsm) == 0, "Dying_Gasp addresses ONU-ID 0 in O5");

	fsm.state = ODI_GPON_STATE_O6;
	CHECK(odi_gpon_fsm_onu_id_get(&fsm) == 0, "ONU-ID 0 is still held in O6");
	CHECK(odi_gpon_fsm_dying_gasp_id(&fsm) == -1, "no Dying_Gasp in O6, as before");
}

static void test_none(void)
{
	struct odi_gpon_fsm fsm;
	enum odi_gpon_state st[] = { ODI_GPON_STATE_O1, ODI_GPON_STATE_O2, ODI_GPON_STATE_O3,
				     ODI_GPON_STATE_O7 };
	unsigned int i;

	for (i = 0; i < sizeof st / sizeof st[0]; i++) {
		fresh(&fsm, st[i]);
		CHECK(odi_gpon_fsm_onu_id_get(&fsm) == -1, "no ID held: none");
		CHECK(odi_gpon_fsm_dying_gasp_id(&fsm) == -1, "no ID held: no Dying_Gasp");
	}

	fresh(&fsm, ODI_GPON_STATE_O3);
	assign(&fsm, 0U);
	assign(&fsm, 0U);
	{
		struct odi_gpon_ploam d;

		memset(&d, 0, sizeof d);
		d.onu_id = 0U;
		d.type = ODI_GPON_DS_DEACTIVATE_ONU_ID;
		odi_gpon_fsm_handle_event(&fsm, odi_gpon_hw_ops(), NULL, ODI_GPON_EVENT_PLOAM_RX, &d);
	}
	CHECK(fsm.state != ODI_GPON_STATE_O4, "Deactivate_ONU-ID 0 leaves O4");
	CHECK(odi_gpon_fsm_onu_id_get(&fsm) == -1, "the ID is gone after Deactivate_ONU-ID");

	fresh(&fsm, ODI_GPON_STATE_O3);
	assign(&fsm, 26U);
	CHECK(odi_gpon_fsm_onu_id_get(&fsm) == 26, "a nonzero ID reads as before");
	fsm.state = ODI_GPON_STATE_O5;
	CHECK(odi_gpon_fsm_dying_gasp_id(&fsm) == 26, "Dying_Gasp addresses a nonzero ID as before");
}

int main(void)
{
	test_id_zero();
	test_none();
	if (failures) {
		fprintf(stderr, "%d check(s) failed\n", failures);
		return 1;
	}
	printf("odi_gpon_onuid0_test: ok\n");
	return 0;
}

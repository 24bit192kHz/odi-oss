/* SPDX-FileCopyrightText: 2026 Andre Ziviani */
/* SPDX-License-Identifier: GPL-2.0-or-later */

/* The MIB data sync counter across its wrap: 255 is followed by 1, never by
 * 0, which is reserved for a MIB just instantiated or reset. No device or
 * netlink is opened. */
#include "omcid.h"

int __wrap_omci_drv_call(uint32_t cmd, void *buf, uint32_t len)
{
	(void)cmd; (void)buf; (void)len;
	return 0;
}

int main(void)
{
	/* From a reset, the counter counts 1, 2, ... */
	mib_data_sync = 0;
	mib_data_sync_advance();
	if (mib_data_sync != 1)
		return 1;

	/* Through the wrap. */
	mib_data_sync = 254;
	mib_data_sync_advance();
	if (mib_data_sync != 255)
		return 2;
	mib_data_sync_advance();
	if (mib_data_sync != 1)
		return 3;
	mib_data_sync_advance();
	if (mib_data_sync != 2)
		return 4;

	/* Several laps after a reset never land on 0. */
	mib_data_sync = 0;
	for (int i = 0; i < 1000; i++) {
		mib_data_sync_advance();
		if (mib_data_sync == 0)
			return 5;
	}
	out("ok    MIB data sync goes from 255 to 1, never to 0\n");

	/* An OLT Set of ONT data attribute 1 is stored in the row, as every
	 * writable attribute is; the answer to a Get and to the MIB upload is
	 * still the counter, which goes on counting. */
	{
		const struct omci_class *c = find_class(OMCI_ME_ONT_DATA);
		struct mib_row *r = mib_add(OMCI_ME_ONT_DATA, 0);
		uint8_t set[1] = { 0x42 };
		uint8_t v[1];

		if (!c || !r)
			return 6;
		mib_write(r, c, 0x8000, 0, set, sizeof set);
		mib_data_sync = 7;
		attr_value(c, 0, 1, v);
		if (v[0] != 7)
			return 7;
		mib_data_sync_advance();
		attr_value(c, 0, 1, v);
		if (v[0] != 8)
			return 8;
		out("ok    MIB data sync is the counter, not the value the OLT wrote\n");
	}
	return 0;
}

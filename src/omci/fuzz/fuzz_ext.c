/* SPDX-FileCopyrightText: 2026 Andre Ziviani
 * SPDX-FileCopyrightText: 2026 e3v3se-dev
 * SPDX-License-Identifier: GPL-2.0-or-later
 *
 * Fuzz target: the extended OMCI message set (device identifier 0x0b,
 * respond/extmsg.c), the parser that reads a length field, a declared
 * contents length and a trailer at an offset the frame itself names.
 *
 * An input is a session of records, each a two-byte little-endian length and
 * that many bytes, delivered in order on the line side of one freshly started
 * omcid (stick.c). A record holds a whole frame, up to 1984 bytes. Unlike
 * fuzz_olt.c's fixed 48-byte records, the frame length is free, which is the
 * point: the extended format's bounds checks (declared length against the
 * bytes received, contents length against 1966, the CRC's offset) are what
 * this target is for.
 *
 * Byte 3 of a record says what it is:
 *
 *   0x0b  an extended frame. The CRC is computed here, at 10 + the length
 *         the header declares, when that fits the record; a fuzzer does not
 *         find a CRC-32 on its own and without it nothing gets past
 *         rx_accept().
 *   0x1b  the same frame with the CRC as it stands, so the check itself is
 *         reached.
 *   0x0a  a baseline frame of any length; a 48-byte one gets its CRC at 44
 *         computed, the rest is delivered as it is.
 *   0x00  no frame: bytes 0-1 seconds pass (at most a little over an hour).
 *   0xc0  as the first record only, the stick: bytes 0-2 as in fuzz_olt.c,
 *         bit 8 of byte 2 reporting OMCC version 0xb0 -- the target forces it
 *         on otherwise, since the extended path is what it is here for.
 *   0x51  SIGHUP, the reload apply.sh asks for.
 *   0x52  omcid is killed and started again (the first RESPAWN_MAX times).
 *
 * The record parsing is total: a truncation at any point ends the session
 * where it is, and the frames that were complete are delivered.
 */
#include <string.h>

#include "harness.h"

#define FRAME_MAX  1984
#define RECS_MAX   64
#define PAUSE_MAX  4000u

#define DEV_FRAME     0x0a
#define DEV_EXT       0x0b
#define DEV_EXT_RAW   0x1b
#define DEV_PAUSE     0x00
#define DEV_STICK     0xc0
#define DEV_SIGHUP    0x51
#define DEV_RESPAWN   0x52
#define RESPAWN_MAX   3

static void put32(uint8_t *p, uint32_t v)
{
	p[0] = (uint8_t)(v >> 24);
	p[1] = (uint8_t)(v >> 16);
	p[2] = (uint8_t)(v >> 8);
	p[3] = (uint8_t)v;
}

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)
{
	static uint8_t frames[RECS_MAX][FRAME_MAX];
	static struct fk_event ev[RECS_MAX];
	struct stick s;
	unsigned n = 0, respawns = 0;
	size_t off = 0;

	memset(&s, 0, sizeof s);
	s.ext_msg = 1;
	while (off + 2 <= size && n < RECS_MAX) {
		size_t len = (size_t)data[off] | ((size_t)data[off + 1] << 8);
		const uint8_t *d = data + off + 2;
		uint8_t *f = frames[n];
		uint8_t dev;

		if (len > size - off - 2)
			len = size - off - 2;
		if (len > FRAME_MAX)
			len = FRAME_MAX;
		off += 2 + len;
		memset(&ev[n], 0, sizeof ev[n]);
		memset(f, 0, FRAME_MAX);
		if (len)
			memcpy(f, d, len);
		if (len < 4) {
			/* A short frame goes in as it is: rx_accept() has a
			 * length check before anything else. */
			ev[n].kind = FK_LINE_FRAME;
			ev[n].data = f;
			ev[n].len = (uint32_t)len;
			n++;
			continue;
		}
		dev = f[3];
		if (dev == DEV_STICK) {
			stick_from_bytes(f, &s);
			s.ext_msg = 1;
			continue;
		}
		if (dev == DEV_PAUSE) {
			uint32_t secs = ((uint32_t)f[0] << 8) | f[1];

			ev[n].kind = FK_PAUSE;
			ev[n].arg = secs > PAUSE_MAX ? PAUSE_MAX : secs;
		} else if (dev == DEV_SIGHUP) {
			ev[n].kind = FK_SIGNAL;
			ev[n].arg = 1;
		} else if (dev == DEV_RESPAWN) {
			if (respawns++ >= RESPAWN_MAX)
				continue;
			ev[n].kind = FK_RESPAWN;
		} else {
			if (dev == DEV_EXT_RAW)
				f[3] = DEV_EXT;
			else if (dev == DEV_EXT && len >= 14) {
				size_t clen = ((size_t)f[8] << 8) | f[9];

				if (clen <= FRAME_MAX - 14 &&
				    14 + clen <= len)
					put32(f + 10 + clen,
					      fk_crc32(f, (uint32_t)(10 + clen)));
			} else if (dev == DEV_FRAME && len == 48)
				put32(f + 44, fk_crc32(f, 44));
			ev[n].kind = FK_LINE_FRAME;
			ev[n].data = f;
			ev[n].len = (uint32_t)len;
		}
		n++;
	}
	stick_run(&s, 0, 0, ev, n);
	return 0;
}

#ifdef FUZZ_LIBFUZZER
size_t LLVMFuzzerMutate(uint8_t *data, size_t size, size_t max_size);

/* A generator of its own, a function of the seed alone (fuzz_olt.c). */
static uint32_t rnd(uint32_t *s)
{
	*s = *s * 1664525u + 1013904223u;
	return *s >> 8;
}

/* The class ids worth trying: the ones this daemon names, plus a few. */
static const uint16_t classes[] = {
	2, 5, 6, 7, 11, 24, 45, 46, 47, 48, 49, 50, 51, 52, 53, 58, 84, 89,
	130, 131, 133, 134, 136, 137, 138, 139, 141, 142, 143, 148, 150, 153,
	157, 158, 160, 161, 171, 256, 257, 262, 263, 264, 266, 267, 268, 272,
	273, 277, 278, 280, 281, 287, 290, 296, 298, 307, 309, 310, 311, 312,
	321, 322, 329, 340, 341, 350, 351, 370, 373, 65529, 65530, 65531,
	65535,
};

/* The message types omcid handles, with the AR bit as each request carries
 * it where that matters. */
static const uint8_t mt[] = {
	0x44, 0x48, 0x49, 0x4b, 0x4c, 0x4d, 0x4e, 0x4f, 0x52, 0x53, 0x54,
	0x55, 0x56, 0x57, 0x58, 0x59, 0x5a, 0x5c, 0x14,
};

/* Rewrite one record's frame the way a session of this format varies: a new
 * message type or class, other contents bytes, a length field that does not
 * match. The record's length prefix is kept in step. */
size_t LLVMFuzzerCustomMutator(uint8_t *data, size_t size, size_t max_size,
			       unsigned int seed)
{
	uint32_t s = seed;
	size_t nrec = 0, i, off, rlen, pos, j;

	for (off = 0; off + 2 <= size;) {
		rlen = (size_t)data[off] | ((size_t)data[off + 1] << 8);
		if (rlen > size - off - 2)
			break;
		nrec++;
		off += 2 + rlen;
	}
	if (!nrec) {
		if (max_size < 2 + 16)
			return 0;
		data[0] = 14;
		data[1] = 0;
		memset(data + 2, 0, 14);
		data[2] = 0x03;
		data[3] = 0x5e;
		data[4] = 0x49;
		data[5] = DEV_EXT;
		data[6] = 0x01;
		data[7] = 0x01;
		data[10] = 0x00;                 /* contents length 2 */
		data[11] = 0x02;
		data[12] = 0xff;                 /* ONU2-G, attributes 1-14 */
		data[13] = 0xfc;
		return 16;
	}
	i = rnd(&s) % nrec;
	for (off = 0, j = 0; j < i; j++)
		off += 2 + ((size_t)data[off] | ((size_t)data[off + 1] << 8));
	rlen = (size_t)data[off] | ((size_t)data[off + 1] << 8);
	if (rlen < 4) {
		if (rlen + 4 <= max_size - off - 2) {
			memset(data + off + 2 + rlen, 0, 4);
			rlen += 4;
			data[off] = (uint8_t)rlen;
			data[off + 1] = (uint8_t)(rlen >> 8);
			size = off + 2 + rlen;
		}
		return size;
	}
	pos = off + 2;
	switch (rnd(&s) % 6) {
	case 0:
		data[pos + 3] = DEV_EXT;
		break;
	case 1:
		data[pos + 2] = mt[rnd(&s) % (sizeof mt / sizeof mt[0])];
		break;
	case 2:
		data[pos + 4] = (uint8_t)classes[rnd(&s) %
			(sizeof classes / sizeof classes[0])];
		data[pos + 5] = 0;
		break;
	case 3:
		if (rlen >= 10) {
			j = 8 + rnd(&s) % (rlen > 20 ? 12 : 2);
			if (j + 1 < rlen) {
				data[pos + j] = (uint8_t)rnd(&s);
				data[pos + j + 1] = (uint8_t)rnd(&s);
			}
		}
		break;
	case 4:
		/* A declared length that need not fit. */
		if (rlen >= 10) {
			data[pos + 8] = (uint8_t)rnd(&s);
			data[pos + 9] = (uint8_t)rnd(&s);
		}
		break;
	default:
		data[pos + rnd(&s) % rlen] = (uint8_t)rnd(&s);
		break;
	}
	/* The frame's CRC is fixed by the harness after the mutation; a record
	 * whose length prefix no longer matches is delivered short, which is
	 * itself a case. */
	return size;
}
#endif

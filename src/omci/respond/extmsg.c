/* SPDX-FileCopyrightText: 2026 Andre Ziviani
 * SPDX-FileCopyrightText: 2026 e3v3se-dev
 * SPDX-License-Identifier: GPL-2.0-or-later
 *
 * The extended OMCI message set (G.988 Annex A), taken while the OMCC
 * version reported offers it (omcc_ext_msg(), mibstore.c).
 *
 * A baseline frame is 48 bytes with 32 of contents; an extended one is a
 * 10-byte header (the message id, then a two-byte contents length), up to
 * 1966 bytes of contents, and a 4-byte trailer -- 1980 in all. The format
 * was not guessed. It is read off two independent open sources:
 *
 *   - OpenOMCI's omci-lib-go (Open Networking Foundation), omci.go:
 *     ExtendedIdent 0x0b, MaxExtendedLength 1980, the length field as a
 *     big-endian u16 at bytes 8-9, contents at 10, trailer at
 *     10 + length; and its *_test.go vectors, which are frames from real
 *     OLTs and ONUs (get_test.go "035e490b010100000002fffc" is an extended
 *     Get of ONU2-G), with the per-message layouts this file follows.
 *   - the OMCI Wireshark dissectors (hack-gpon/omci-wireshark-dissector
 *     and its ancestor 0liv1er's): device id 0x0b, two length bytes then
 *     the contents.
 *
 * The trailer question: on G-PON the last four bytes of an OMCI frame are
 * the CRC-32 this project recovered from the OLT's own baseline frames
 * (omci.h; poly 0x04C11DB7); on XG-PON/XGS-PON they are a 4-byte MIC
 * (AES-CMAC), which is what omci-lib-go computes (omci.go
 * calculateMicAes128) and what the standard's per-PON rule says. This stick
 * is G-PON, so extended frames carry the same CRC-32 as baseline ones, over
 * the header and the contents.
 *
 * How the rest of omcid is kept unchanged:
 *
 *   - rx_accept() validates an extended request and ext_accept()
 *     normalizes it into a baseline-shaped view: TCI, message type, class
 *     and instance in bytes 0-7, contents from byte 8 on, zero beyond the
 *     contents. Every handler keeps reading the offsets it always did.
 *   - The handlers that size a buffer from the contents (Create, Set, the
 *     multicast value check, a software download section)
 *     ask req_contents() instead of the baseline 32.
 *   - send_resp() composes the answer in the format the request arrived in:
 *     the same contents bytes, wrapped as a 48-byte baseline frame or as an
 *     extended one with the two-byte length in front.
 *   - Three answer layouts differ between the formats and have builders of
 *     their own: a Get response (extended inserts the two attribute masks
 *     between the mask and the values, and has no 25-byte budget),
 *     MIB upload next (extended packs several entities per answer) and Get
 *     all alarms next (same, 32 bytes a record), and the counts MIB upload
 *     and Get all alarms announce are of those answers. Get next, MIB reset, Set/Delete/Create, sync time, reboot,
 *     test and the software-download steps have the same contents in both
 *     formats and go through send_resp() unchanged.
 *
 * Autonomous messages (alarm notifications, attribute value changes, the
 * ANI-G Test Result, handle_test()'s direct frame) stay baseline. G.988
 * defines extended forms for them too (omci-lib-go avc.go, alarms.go), but
 * no OLT seen so far has sent an extended message, so they are the open
 * half of the feature. The Test RESPONSE to an extended Test is extended; its result is baseline.
 */

#include "omcid.h"

/* The normalized request: TCI, MT, class and instance as they came, the
 * contents moved to +8 so handle() reads what it always read. */
static uint8_t xreq[OMCI_EXT_FRAME_MAX];
static uint16_t xclen;
static int xon;

/* The Get budget (EXT_GET_VALUES_MAX, omcid.h): omci-lib-go rounds it down
 * to 1958 for its own accounting; the frame allows 1959 and this uses all
 * of it. */

/* An alarm record: class, instance and the 28-byte bitmap. */
#define EXT_ALARM_REC      32u
#define EXT_ALARMS_PER     (OMCI_EXT_CLEN_MAX / EXT_ALARM_REC)

void ext_forget(void)
{
	xon = 0;
	xclen = 0;
}

/* Validate one extended frame and leave it normalized for handle().
 * Returns -1 when it was taken, else the RX_REJ_* reason for dropping it
 * (the caller counts and logs it, and does not answer). The frame may carry
 * bytes beyond the declared length: a received frame comes with trailing
 * padding this daemon has always ignored (a capture of this line shows a
 * 48-byte frame delivered as 52 bytes), and the trailer sits where the
 * header declares it, not where the buffer ends. */
int ext_accept(const uint8_t *f, uint32_t len)
{
	uint16_t clen;
	uint32_t i;

	ext_forget();
	if (len < 14)                    /* header 10, trailer 4 */
		return RX_REJ_LENGTH;
	clen = nl_get16(f + 8);
	if (clen > OMCI_EXT_CLEN_MAX || (uint32_t)clen + 14 > len)
		return RX_REJ_LENGTH;
	if (nl_get32(f + 10 + clen) != omci_crc(f, 10 + clen))
		return RX_REJ_CRC;
	for (i = 0; i < 8; i++)
		xreq[i] = f[i];
	for (i = 0; i < clen; i++)
		xreq[8 + i] = f[10 + i];
	for (i = 8u + clen; i < sizeof xreq; i++)
		xreq[i] = 0;
	xclen = clen;
	xon = 1;
	return -1;
}

/* What handle() is to run: the normalized request for an extended frame,
 * the frame itself for a baseline one. */
const uint8_t *rx_view(const uint8_t *f)
{
	return xon ? xreq : f;
}

int req_is_ext(void)
{
	return xon;
}

/* Contents bytes an extended request holds; 32 for a baseline one. A Set
 * keeps its two-byte mask inside these, a Create carries only values. */
uint16_t req_contents(void)
{
	return xon ? xclen : 32;
}

/* A Get (or Get current data) answer. Baseline: result, the mask answered,
 * the values, and the two attribute masks at bytes 28-31 (zero unless result
 * 9, G.988 11.2.1) -- byte for byte what this daemon has always sent.
 * Extended: result, mask, the two masks, then the values; the masks are
 * always present, as omci-lib-go sends them (get.go: serialize writes zero
 * masks for a success, get_test.go's extended Get response carries
 * "00 fffc 0000 0000" before the values). */
void send_get_resp(int fd, uint32_t tid, const uint8_t *req, uint8_t result,
		   uint16_t mask, const uint8_t *vals, uint16_t vlen,
		   uint16_t unsup, uint16_t failed)
{
	static uint8_t body[OMCI_EXT_CLEN_MAX];
	uint16_t n = 0, i;

	if (req_is_ext()) {
		body[n++] = result;
		nl_put16(body + n, mask);       n = (uint16_t)(n + 2);
		nl_put16(body + n, unsup);      n = (uint16_t)(n + 2);
		nl_put16(body + n, failed);     n = (uint16_t)(n + 2);
		for (i = 0; i < vlen; i++)
			body[n++] = vals[i];
		send_resp(fd, tid, req, body, n);
		return;
	}
	body[n++] = result;
	nl_put16(body + n, mask);           n = (uint16_t)(n + 2);
	for (i = 0; i < vlen; i++)
		body[n++] = vals[i];
	if (unsup || failed) {
		while (n < GET_VALUES_END)
			body[n++] = 0;
		nl_put16(body + n, unsup);      n = (uint16_t)(n + 2);
		nl_put16(body + n, failed);     n = (uint16_t)(n + 2);
	}
	send_resp(fd, tid, req, body, n);
}

/* MIB upload next, extended: as many entities per answer as fit. Each block
 * is a two-byte length, then class, instance, mask and values; the length
 * counts the values alone, the answer's contents length covers all of it
 * (omci-lib-go, mibupload.go, and its three-entity vector in
 * mibupload_test.go, TestMibUploadNextResponseDecodeExtendedThreeMe).
 *
 * The sequence number counts commands, as in a baseline upload: the response
 * to MIB upload announces how many answers there are, and the OLT asks for
 * 0, 1, 2 ... up to that (voltha-openonu-adapter-go, omci_cc.go; bbsim keeps
 * one packed answer per number, mibpackets.go). Which records go in which
 * answer follows from their sizes alone, so it is the same for every Next of
 * an upload, and after a respawn in the middle of one.
 *
 * upl_pack(): the records from `first` on that fit in one answer, written to
 * body unless it is null. Returns how many, *len the bytes they take. */
static unsigned upl_pack(unsigned first, uint8_t *body, uint16_t *len)
{
	uint8_t rec[32];
	uint16_t reclen, total = 0;
	unsigned n = 0;

	while (mib_upload_record(first + n, rec, &reclen) == 0) {
		if (total + 2u + reclen > OMCI_EXT_CLEN_MAX)
			break;
		if (body) {
			nl_put16(body + total, (uint16_t)(reclen - 6));
			for (uint16_t i = 0; i < reclen; i++)
				body[total + 2 + i] = rec[i];
		}
		total = (uint16_t)(total + 2 + reclen);
		n++;
	}
	*len = total;
	return n;
}

/* How many Next commands an extended upload of the MIB takes. */
uint16_t ext_upload_count(void)
{
	unsigned first = 0, n;
	uint16_t len, cmds = 0;

	while ((n = upl_pack(first, 0, &len)) != 0) {
		first += n;
		cmds++;
	}
	return cmds;
}

/* Answer number `seq` of the upload. Returns -1 past the last one. */
int ext_upload_next(int fd, uint32_t tid, const uint8_t *f, uint16_t seq)
{
	static uint8_t body[OMCI_EXT_CLEN_MAX];
	unsigned first = 0, n;
	uint16_t total;

	for (uint16_t i = 0; ; i++) {
		n = upl_pack(first, i == seq ? body : 0, &total);
		if (!n)
			return -1;
		if (i == seq)
			break;
		first += n;
	}
	send_resp(fd, tid, f, body, total);
	out_fmt("-> upload-next %d: %d record(s) from %d on, %d bytes\n",
		(long)seq, (long)n, (long)first, (long)total);
	return 0;
}

/* Get all alarms next, extended: records of class, instance and the 28-byte
 * bitmap, as many as fit (alarms.go's GetAllAlarmsNextResponse; its
 * two-bitmap vector is the shape). The sequence number counts answers here
 * too. */
uint16_t ext_alarms_count(uint16_t records)
{
	return (uint16_t)((records + EXT_ALARMS_PER - 1) / EXT_ALARMS_PER);
}

int ext_alarms_next(int fd, uint32_t tid, const uint8_t *f, uint16_t seq)
{
	static uint8_t body[OMCI_EXT_CLEN_MAX];
	uint32_t s = (uint32_t)seq * EXT_ALARMS_PER;
	uint16_t n = 0;

	while (n < EXT_ALARMS_PER && s + n <= 0xffff &&
	       alarm_get_next((uint16_t)(s + n), body + n * EXT_ALARM_REC) == 0)
		n++;
	if (!n)
		return -1;
	send_resp(fd, tid, f, body, (uint16_t)(n * EXT_ALARM_REC));
	out_fmt("-> get-all-alarms-next %d: %d record(s)\n", (long)seq, (long)n);
	return 0;
}

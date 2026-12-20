/* SPDX-FileCopyrightText: 2026 Andre Ziviani */
/* SPDX-License-Identifier: GPL-2.0-or-later */

/* The last OMCI frames, as bytes, for `omcli frames`.
 *
 * omcid.log has every frame decoded, as a <- or -> line, and is trimmed to
 * its last 128 KB once a minute; the bytes themselves show only with no line
 * side. For an interop problem with an OLT someone else runs, the frames are
 * what both sides can compare, and Wireshark with an OMCI dissector is the
 * tool most people have. So the last FRAMES_RING frames are kept here, in
 * RAM, in a ring of fixed size, filled at the points where omcid already
 * receives (rx_accept(), the line and the injection queue alike) and sends
 * (emit_frame(), the test result, the autonomous notifications). Nothing
 * else reads the channel, and nothing is written anywhere until asked.
 *
 * An extended frame (device identifier 0x0b, up to 1980 bytes) does not fit
 * a 48-byte record, and cutting it would lose exactly the part an extended
 * capture is for; those are kept whole in a second, smaller ring
 * (FRAMES_EXT_RING of them) and the two are printed merged, oldest first.
 * A frame with the extended device identifier is kept whole though omcid
 * drops the format: what the OLT tried is the capture that says it speaks
 * extended, and every byte of it helps.
 *
 * `omcli frames` prints them, oldest first, one line each: the time, <- for
 * a frame from the OLT and -> for one to it, and the bytes in hex.
 * `omcli frames --pcap FILE` writes them as a pcap file instead (the client
 * writes FILE; omcid only streams), each frame as an Ethernet II frame with
 * EtherType 0x88B5, which is what the common Wireshark OMCI Lua dissector
 * reads: OLT_MAC to ONU_MAC for a frame from the OLT, the reverse for one to
 * it, the 48 bytes unchanged, CRC included.
 *
 * Both are masked unless --full: in the classes omcid keeps out of its log
 * (me_is_secret(), mibstore.c) every attribute value a frame carries is
 * overwritten with MASK_BYTE, and so are the attributes every dump masks
 * (me_attr_secret()), the identity of the stick and the MACs learned on
 * the LAN side (ident_attr). The header, the attribute masks and the
 * result codes stay, so a masked capture still decodes. A frame with
 * masked values has its CRC zeroed: the original CRC could otherwise
 * reveal the values it covered. Only --full preserves that checksum.
 * A frame that is not a baseline frame and not an extended one either
 * (any other device id, or shorter than the format's header) has
 * everything after its header masked: there is no layout to read it by.
 * An extended frame is masked by its own layout (G.988 A.3, as OpenOMCI
 * omci-lib-go writes the answers): the two-byte length, the masks and
 * result codes stay, attribute values are masked as in a baseline frame,
 * and a MIB upload next answer's entity blocks are walked one by one.
 *
 * Size: FRAMES_RING records of 64 bytes, 128 KB, plus FRAMES_EXT_RING whole
 * extended frames, 64 x 1980, another 124 KB of the 32 MB. Both are static
 * zero-initialised memory, which the kernel gives a page at a time when
 * first written, so a line that never receives an extended frame never
 * touches the second ring. A registration
 * on ISP2, MIB upload included, is about 900 frames, so the ring holds one
 * whole and what followed it, not a whole day; a capture is meant to be
 * taken right after the problem shows.
 */
#include "omcid.h"

#define FRAMES_RING 2048
#define FRAMES_EXT_RING 64
#define MASK_BYTE   0xee

/* Locally administered, and easy to filter on (eth.src == ...). */
static const uint8_t OLT_MAC[6] = { 0x02, 0, 0, 0, 0, 0x01 };
static const uint8_t ONU_MAC[6] = { 0x02, 0, 0, 0, 0, 0x02 };

struct frame_rec {
	uint32_t sec, usec;             /* CLOCK_REALTIME */
	uint32_t seq;                   /* frames_note() order, for the merge */
	uint16_t len;                   /* as received or sent, may exceed 48 */
	uint8_t dir;                    /* FRAME_RX or FRAME_TX */
	uint8_t f[OMCI_FRAME_LEN];      /* the first 48 bytes */
};

struct ext_rec {
	uint32_t sec, usec;
	uint32_t seq;
	uint16_t len;                   /* as received or sent, up to 1980 */
	uint8_t dir;
	uint8_t f[OMCI_EXT_FRAME_MAX];
};

static struct frame_rec ring[FRAMES_RING];
static struct ext_rec ext_ring[FRAMES_EXT_RING];
static unsigned long ring_total;        /* frames noted since start */
static unsigned long ext_total;         /* extended ones among them */
static unsigned long seq_next;          /* the merge's ordering */

void frames_note(int dir, const uint8_t *f, uint32_t len)
{
	long s = 0, ns = 0;

	sys_clock_gettime(CLOCK_REALTIME, &s, &ns);
	if (len >= 10 && f[3] == OMCI_DEVICE_ID_EXT) {
		struct ext_rec *r = &ext_ring[ext_total % FRAMES_EXT_RING];
		uint32_t n = len < OMCI_EXT_FRAME_MAX ? len : OMCI_EXT_FRAME_MAX;

		r->sec = (uint32_t)s;
		r->usec = (uint32_t)(ns / 1000);
		r->seq = (uint32_t)seq_next++;
		r->len = (uint16_t)n;
		r->dir = (uint8_t)dir;
		for (uint32_t i = 0; i < n; i++)
			r->f[i] = f[i];
		for (uint32_t i = n; i < OMCI_EXT_FRAME_MAX; i++)
			r->f[i] = 0;
		ext_total++;
		return;
	}
	{
		struct frame_rec *r = &ring[ring_total % FRAMES_RING];
		uint32_t n = len < OMCI_FRAME_LEN ? len : OMCI_FRAME_LEN;

		r->sec = (uint32_t)s;
		r->usec = (uint32_t)(ns / 1000);
		r->seq = (uint32_t)seq_next++;
		r->len = (uint16_t)(len > 0xffff ? 0xffff : len);
		r->dir = (uint8_t)dir;
		for (uint32_t i = 0; i < n; i++)
			r->f[i] = f[i];
		for (uint32_t i = n; i < OMCI_FRAME_LEN; i++)
			r->f[i] = 0;
		ring_total++;
	}
}

/* ------------------------------------------------------------------ masking */

/* Whether anything was masked in the frame being walked: a frame with
 * masked values has its CRC zeroed, since the checksum of the original
 * bytes could disclose them (--full keeps it). */
static int mask_dirty;

static void fill_end(uint8_t *f, unsigned from, unsigned to, unsigned end)
{
	for (unsigned i = from; i < to && i < end; i++)
		f[i] = MASK_BYTE;
	mask_dirty = 1;
}

/* The identity of the stick, masked as the diag bundle masks it: the serial
 * number, in ONU-G and in every circuit pack, and the MACs the OLT reads. */
static const struct { uint16_t cls; uint8_t k; } ident_attr[] = {
	{ OMCI_ME_ONU_G, 3 },                    /* serial number */
	{ OMCI_ME_CIRCUIT_PACK, 3 },             /* serial number */
	{ OMCI_ME_MAC_BRIDGE_CFG_DATA, 1 },      /* bridge MAC address */
	{ OMCI_ME_MAC_BRIDGE_PORT_CFG_DATA, 10 }, /* port MAC address */
	/* Not the stick's own: the bridge table of a port, the MACs the
	 * switch learned on it (the router's among them). The bundle leaves
	 * the class out of its MIB dumps; the capture masks it the same way. */
	{ 50, 1 },
};

static int attr_hidden(uint16_t cls, unsigned k)
{
	for (unsigned i = 0; i < sizeof ident_attr / sizeof ident_attr[0]; i++)
		if (ident_attr[i].cls == cls && ident_attr[i].k == k)
			return 1;
	return me_attr_secret(cls, k);
}

/* Any attribute of the class masked: then a Create of it, whose values have
 * no mask to walk, is masked whole. */
static int class_has_hidden(uint16_t cls)
{
	for (unsigned k = 1; k <= 16; k++)
		if (attr_hidden(cls, k))
			return 1;
	return 0;
}

/* The attribute values from byte off on, in the order of the mask, up to
 * `end` (the end of the frame's live bytes). */
static void mask_values(uint8_t *f, uint16_t cls, uint16_t amask, unsigned off,
			unsigned end)
{
	const struct omci_class *c;

	if (me_is_secret(cls)) {
		fill_end(f, off, end, end);
		return;
	}
	if (!class_has_hidden(cls))
		return;
	c = find_class(cls);
	for (unsigned k = 1; k <= 16 && off < end; k++) {
		unsigned w;

		if (!(amask & (0x8000u >> (k - 1))))
			continue;
		w = c ? attr_width(c, k) : 0;
		if (!w) {
			/* No width to step over: the rest is unknown. */
			fill_end(f, off, end, end);
			return;
		}
		if (attr_hidden(cls, k))
			fill_end(f, off, off + w, end);
		off += w;
	}
}

/* G.988 11.2, the baseline layouts: contents are bytes 8 to 39. */
void frames_mask(uint8_t *f, uint32_t len)
{
	uint8_t mt = OMCI_MT(f[2]);
	int ak = (f[2] & OMCI_AK) != 0;
	uint16_t cls = nl_get16(f + 4);

	mask_dirty = 0;
	if (len < OMCI_FRAME_LEN || f[3] != OMCI_DEVICE_ID) {
		for (unsigned i = 8; i < OMCI_FRAME_LEN; i++)
			f[i] = MASK_BYTE;
		return;
	}
	if (!ak) {
		if (mt == OMCI_MT_CREATE &&
		    (me_is_secret(cls) || class_has_hidden(cls)))
			fill_end(f, 8, 40, 40);
		/* A Set, and an attribute value change, which has its
		 * layout: the mask, then the values. */
		else if (mt == OMCI_MT_SET || mt == OMCI_MT_AVC)
			mask_values(f, cls, nl_get16(f + 8), 10, 40);
		if (mask_dirty)
			nl_put32(f + 44, 0);
		return;
	}
	switch (mt) {
	case OMCI_MT_GET:
	case OMCI_MT_GET_CURRENT_DATA:
		/* result, mask, values */
		mask_values(f, cls, nl_get16(f + 9), 11, 40);
		break;
	case OMCI_MT_GET_NEXT:
		/* result, mask, a piece of one table: all of it or none. */
		if (me_is_secret(cls) || class_has_hidden(cls))
			fill_end(f, 11, 40, 40);
		break;
	case OMCI_MT_MIB_UPLOAD_NEXT:
		/* the entity it describes, its mask, its values */
		mask_values(f, nl_get16(f + 8), nl_get16(f + 12), 14, 40);
		break;
	default:
		break;
	}
	if (mask_dirty)
		nl_put32(f + 44, 0);
}

/* The extended layouts (G.988 A.3, as OpenOMCI omci-lib-go writes them):
 * contents are bytes 10 to 10 + length - 1, and the trailer follows the
 * declared length. */
static void frames_mask_ext(uint8_t *f, uint32_t len)
{
	uint8_t mt = OMCI_MT(f[2]);
	int ak = (f[2] & OMCI_AK) != 0;
	uint16_t cls = nl_get16(f + 4);
	uint16_t clen;
	unsigned end;

	mask_dirty = 0;
	if (len < 14) {
		for (unsigned i = 8; i < len; i++)
			f[i] = MASK_BYTE;
		return;
	}
	clen = nl_get16(f + 8);
	if (clen > OMCI_EXT_CLEN_MAX || 14u + clen > len) {
		/* No length to walk it by: everything after the header, the
		 * way a frame with an unknown device id has always been
		 * masked. */
		for (unsigned i = 8; i < len && i < OMCI_EXT_FRAME_MAX; i++)
			f[i] = MASK_BYTE;
		return;
	}
	end = 10u + clen;
	if (!ak) {
		if (mt == OMCI_MT_CREATE &&
		    (me_is_secret(cls) || class_has_hidden(cls)))
			fill_end(f, 10, end, end);
		else if (mt == OMCI_MT_SET || mt == OMCI_MT_AVC)
			mask_values(f, cls, nl_get16(f + 10), 12, end);
	} else {
		switch (mt) {
		case OMCI_MT_GET:
		case OMCI_MT_GET_CURRENT_DATA:
			/* result, mask, the two attribute masks, values */
			if (clen >= 7)
				mask_values(f, cls, nl_get16(f + 11), 17, end);
			break;
		case OMCI_MT_GET_NEXT:
			/* result, mask, a piece of one table */
			if (me_is_secret(cls) || class_has_hidden(cls))
				fill_end(f, 13, end, end);
			break;
		case OMCI_MT_MIB_UPLOAD_NEXT: {
			/* entity blocks: a two-byte length of the values
			 * alone (not of the class, instance and mask before
			 * them), then class, instance, mask, values. */
			unsigned off = 10;

			while (off + 8 <= end) {
				unsigned alen = nl_get16(f + off);
				unsigned bend = off + 8 + alen;

				if (bend > end)
					break;
				mask_values(f, nl_get16(f + off + 2),
					    nl_get16(f + off + 6), off + 8, bend);
				off = bend;
			}
			break;
		}
		case OMCI_MT_GET_ALL_ALARMS_NEXT: {
			/* 32-byte records: class, instance, bitmap; the bitmap
			 * is the alarm state of the class, kept as it is (an
			 * alarm says what is wrong, not a credential). */
			break;
		}
		default:
			break;
		}
	}
	/* A checksum of the original values can disclose what was hidden. */
	if (mask_dirty)
		nl_put32(f + 10 + clen, 0);
	/* Whatever follows the declared trailer belongs to no layout. */
	for (unsigned i = 14u + clen; i < len && i < OMCI_EXT_FRAME_MAX; i++)
		f[i] = MASK_BYTE;
}

/* --------------------------------------------------------------------- CLI */

static void put32(uint8_t *p, uint32_t v)
{
	p[0] = (uint8_t)(v >> 24);
	p[1] = (uint8_t)(v >> 16);
	p[2] = (uint8_t)(v >> 8);
	p[3] = (uint8_t)v;
}

static void out_bytes(const uint8_t *p, unsigned n)
{
	out_n((const char *)p, (int)n);
}

/* The pcap file header (big endian, as the magic says), microseconds,
 * link type 1 (Ethernet). */
static void pcap_header(void)
{
	uint8_t h[24];

	put32(h + 0, 0xa1b2c3d4u);
	h[4] = 0; h[5] = 2;              /* version 2.4 */
	h[6] = 0; h[7] = 4;
	put32(h + 8, 0);                 /* GMT, as the stamps are */
	put32(h + 12, 0);
	put32(h + 16, 65535);            /* snaplen */
	put32(h + 20, 1);                /* LINKTYPE_ETHERNET */
	out_bytes(h, sizeof h);
}

static void pcap_record(uint32_t sec, uint32_t usec, int dir, uint32_t len,
			const uint8_t *f, uint32_t cap)
{
	uint8_t h[16 + 14];
	const uint8_t *src = dir == FRAME_RX ? OLT_MAC : ONU_MAC;
	const uint8_t *dst = dir == FRAME_RX ? ONU_MAC : OLT_MAC;

	put32(h + 0, sec);
	put32(h + 4, usec);
	put32(h + 8, 14 + cap);
	put32(h + 12, 14u + len);
	for (unsigned i = 0; i < 6; i++) {
		h[16 + i] = dst[i];
		h[22 + i] = src[i];
	}
	h[28] = 0x88;
	h[29] = 0xb5;
	out_bytes(h, sizeof h);
	out_bytes(f, cap);
}

static void out_dec_pad(unsigned long v, int width)
{
	char d[12];
	int n = 0;

	do {
		d[n++] = (char)('0' + v % 10);
		v /= 10;
	} while (v && n < (int)sizeof d);
	while (width-- > n)
		out_char('0');
	while (n--)
		out_char(d[n]);
}

static void stamp(uint32_t sec, uint32_t usec)
{
	out_udec(sec);
	out_char('.');
	out_dec_pad(usec, 6);
}

/* `omcli frames [--pcap] [--full]. The client lifts --pcap FILE out of its
 * command line, writes the stream to FILE and sends --pcap alone. */
uint32_t cli_frames(void)
{
	int pcap = 0, full = 0;
	unsigned long n, ne, ia, ib;

	for (unsigned i = 1; cli_arg(i); i++) {
		if (str_eq(cli_arg(i), "--pcap"))
			pcap = 1;
		else if (str_eq(cli_arg(i), "--full"))
			full = 1;
		else {
			out_fmt("frames: unknown argument %s\n", cli_arg(i));
			return OMCLI_EARGS;
		}
	}
	n = ring_total < FRAMES_RING ? ring_total : FRAMES_RING;
	ne = ext_total < FRAMES_EXT_RING ? ext_total : FRAMES_EXT_RING;
	ia = ring_total - n;
	ib = ext_total - ne;
	if (pcap)
		pcap_header();
	/* The two rings, merged oldest first by the sequence frames_note()
	 * gave them. */
	while (ia < ring_total || ib < ext_total) {
		int take_ext = ia >= ring_total ? 1 :
			       ib >= ext_total ? 0 :
			       ext_ring[ib % FRAMES_EXT_RING].seq <
			       ring[ia % FRAMES_RING].seq;

		if (take_ext) {
			struct ext_rec r = ext_ring[ib % FRAMES_EXT_RING];
			uint8_t f[OMCI_EXT_FRAME_MAX];

			ib++;
			for (unsigned j = 0; j < OMCI_EXT_FRAME_MAX; j++)
				f[j] = r.f[j];
			if (!full)
				frames_mask_ext(f, r.len);
			if (pcap) {
				pcap_record(r.sec, r.usec, r.dir, r.len, f,
					    r.len);
			} else {
				stamp(r.sec, r.usec);
				out(r.dir == FRAME_RX ? " <- " : " -> ");
				for (uint32_t i = 0; i < r.len; i++)
					out_hex(f[i], 2);
				out_char('\n');
			}
		} else {
			struct frame_rec r = ring[ia % FRAMES_RING];
			uint8_t f[OMCI_FRAME_LEN];
			uint32_t cap;

			ia++;
			for (unsigned j = 0; j < OMCI_FRAME_LEN; j++)
				f[j] = r.f[j];
			if (!full)
				frames_mask(f, r.len);
			cap = r.len < OMCI_FRAME_LEN ? r.len : OMCI_FRAME_LEN;
			if (pcap) {
				pcap_record(r.sec, r.usec, r.dir, r.len, f, cap);
			} else {
				stamp(r.sec, r.usec);
				out(r.dir == FRAME_RX ? " <- " : " -> ");
				for (uint32_t i = 0; i < cap; i++)
					out_hex(f[i], 2);
				if (r.len > cap)
					out_fmt(" (%u bytes, first 48 kept)",
						(unsigned long)r.len);
				out_char('\n');
			}
		}
	}
	if (!pcap)
		out_fmt("%u frames%s, %u since start\n", n + ne,
			full ? "" : ", masked", seq_next);
	return OMCLI_OK;
}

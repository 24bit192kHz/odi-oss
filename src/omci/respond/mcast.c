/* SPDX-FileCopyrightText: 2026 Andre Ziviani */
/* SPDX-License-Identifier: GPL-2.0-or-later */

/* What the OLT provisioned for multicast, as a small text file igmpd reads.
 *
 * omcid owns the managed entities (281 multicast GEM interworking TP, 309
 * multicast operations profile, 310 multicast subscriber config info, 47
 * bridge port); igmpd owns the switch's multicast group rows. They are two
 * processes, so the join between them is a file: a tmpfs file written whole
 * and renamed over the old one (a reader never sees half of it), rewritten
 * a quiet second after the last OMCI frame like the bridge connections are,
 * and removed-by-meaning (snooping=0) when the MIB is reset.
 *
 * The file is what the profile tells the snooper, not what the snooper then
 * does: igmpd decides what it can honour. Format, one key=value per line:
 *
 *   snooping=1|0         the OLT asks for IGMP snooping (function 0) and a
 *                        multicast GEM port carries groups (281 holds a row)
 *   igmp_function=N      attribute 2 of the profile as sent
 *   igmp_version=N       attribute 1 as sent (1, 2, 3, 16, 17), only when set
 *   querier=A.B.C.D      attribute 11, the proxy querier address, only when
 *                        set; nothing is sent from it
 *   immediate_leave=0|1
 *   robustness=N         the profile value, 2 when unset or zero
 *   query_interval=S     seconds, 125 when unset or zero
 *   query_max_response=S seconds (the profile counts tenths), 10 when unset
 *   last_member_query=S  seconds (tenths in the profile), 1 when unset
 *   max_groups=N         ME 310 maximum simultaneous groups, 0 = no limit
 *   unauthorized_join=0|1
 *   us_tag_control=N     attribute 5, the upstream IGMP tag control as sent
 *   us_tci=N             attribute 4, the upstream IGMP TCI (16 bits)
 *   us_rate=N            attribute 6, messages a second, 0 = no limit
 *   allow=A-B [v=VLAN] [s=SRC] [g=GEM] [b=BYTES/S] [p=LEN,REPEAT,COUNT,RESET]
 *                        a row of the dynamic access control list: the range,
 *                        then what the row says about the join, each only
 *                        when it says something. VLAN (ANI) 1 to 4095; source
 *                        address (SSM); GEM port; imputed bandwidth; the
 *                        preview fields of row part 1 (length seconds, repeat
 *                        time seconds, repeat count, reset time)
 *   static=A-B [...]     a row of the static access control list, the same
 *                        tokens but the preview
 *   grant=G [s=SRC] [a=ANI] [u=UNI] [d=MINUTES]
 *                        a row of the allowed preview groups table of ME 310
 *                        (attribute 7): group G is fully authorized
 *   allow_overflow=1     the OLT sent more ranges than fit: not enforced
 *   bw=A-B N             the imputed bandwidth of a dynamic range, bytes a
 *                        second; a line only for a row that imputes one
 *   max_bandwidth=N      ME 310 attribute 4, bytes a second; a line only
 *                        when the OLT set one (0 is no limit)
 *   bw_enforce=1         ME 310 attribute 5: a join past it is refused; a
 *                        line only when set
 *   allow6=A-B           an IPv6 range of the dynamic list (A and B in the
 *                        RFC 5952 text form), for igmpd -6 (MLD)
 *   static6=A-B          an IPv6 range of the static list
 *   allow6_overflow=1    more IPv6 ranges than fit: not enforced
 *
 * The subscriber is the one UNI: the profile is taken from the ME 310 whose
 * instance is a bridge port of the PPTP Ethernet UNI (else of the VEIP, else
 * the first ME 310 there is).
 */
#include "omcid.h"

#define MCAST_POLICY_PATH     "/var/run/odi-mcast.conf"
#define MCAST_POLICY_TMP_PATH "/var/run/odi-mcast.conf.tmp"

#define MCAST_STATE_PATH      "/var/run/odi-mcast.state"
#define MCAST_METER_PATH      "/var/run/odi-mcast.meter"
#define CLS_MCAST_SUBSCRIBER   310
#define CLS_BRIDGE_PORT        47
#define MC_MAX_RANGES          32

#define TP_PPTP_ETH_UNI        1
#define TP_VEIP                11

/* Starts set: a fresh or resumed omcid writes the file once, so it is never
 * older than the MIB it was derived from. */
int mcast_dirty = 1;

/* What the file last said: the OLT asks for snooping. Only then can igmpd
 * be metering anything, so only then is its meter file read. */
static int mcast_snooping;

/* The classes the file is derived from. */
int mcast_policy_class(uint16_t cls)
{
	return cls == CLS_MCAST_OPER_PROFILE || cls == CLS_EXT_MCAST_OPER_PROFILE ||
	       cls == CLS_MCAST_SUBSCRIBER || cls == CLS_PRIVATE_MCAST_TAG ||
	       cls == CLS_BRIDGE_PORT || cls == OMCI_ME_MCAST_GEM_IW_TP;
}

/* The widest valid file (see IGMP_POLICY_MAX_BYTES in igmp/policy.h). igmpd
 * reads it with the same bound. */
static char pbuf[16384];
static uint32_t plen;
/* What was last written, so a MIB change that leaves the policy as it was
 * (every Set of an unrelated entity) writes nothing. */
static char last[sizeof pbuf];
static uint32_t last_len;
static int last_valid;

static void pc(char ch)
{
	if (plen < sizeof pbuf)
		pbuf[plen++] = ch;
}

static void ps(const char *s)
{
	while (*s)
		pc(*s++);
}

static void pd(uint32_t v)
{
	char d[10];
	int n = 0;

	do {
		d[n++] = (char)('0' + v % 10);
		v /= 10;
	} while (v);
	while (n)
		pc(d[--n]);
}

static void pkv(const char *k, uint32_t v)
{
	ps(k);
	pc('=');
	pd(v);
	pc('\n');
}

static void pip(uint32_t a)
{
	for (int i = 3; i >= 0; i--) {
		pd((a >> (8 * i)) & 0xff);
		if (i)
			pc('.');
	}
}

static uint32_t be32(const uint8_t *p)
{
	return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) |
	       ((uint32_t)p[2] << 8) | p[3];
}

/* The ME 310 that stands for the UNI, or 0. */
static struct mib_row *subscriber_row(void)
{
	const struct omci_class *c47 = find_class(CLS_BRIDGE_PORT);
	struct mib_row *first = 0, *veip = 0;

	for (int i = 0; i < MIB_ROWS; i++) {
		struct mib_row *r = mib_row_at(i);
		struct mib_row *bp;
		uint32_t tp;

		if (!r || r->classId != CLS_MCAST_SUBSCRIBER)
			continue;
		if (!first)
			first = r;
		bp = c47 ? mib_find(CLS_BRIDGE_PORT, r->inst) : 0;
		if (!bp)
			continue;
		tp = row_u32(bp, c47, 3);                 /* TP type; 4 is the pointer */
		if (tp == TP_PPTP_ETH_UNI)
			return r;
		if (tp == TP_VEIP && !veip)
			veip = r;
	}
	return veip ? veip : first;
}

/* Whether any multicast GEM interworking TP holds an IPv4 or IPv6 row. */
static int gem_carries_groups(void)
{
	for (int i = 0; i < MIB_ROWS; i++) {
		const struct mib_row *r = mib_row_at(i);

		if (r && r->classId == OMCI_ME_MCAST_GEM_IW_TP &&
		    (tbl_rows(r, 9) || tbl_rows(r, 10)))
			return 1;
	}
	return 0;
}

/* G.988 table control word of a stored ACL row: the row part is bits 13-11
 * and the row key bits 9-0. The part bits are kept only when the reported
 * OMCC version is 0xA1 or later (mibstore.c), so with an older OMCC every
 * row reads as part 0, which is what such an OLT sends. */
#define ACL_PART(e) (((e)[0] >> 3) & 7)
#define ACL_KEY(e)  (((e)[0] << 8 | (e)[1]) & 0x3ff)

/* Whether the 12 leading bytes of a part 1 or part 2 row make the 4-byte
 * address of the part 0 row an IPv4 address: ten zero bytes, then 0000 or
 * ffff (the preferred form), as G.988 9.3.27 says. Anything else is an IPv6
 * address, which igmpd does not take. */
static int acl_v4_prefix(const uint8_t *p)
{
	for (int i = 0; i < 10; i++)
		if (p[i])
			return 0;
	return p[10] == p[11] && (p[10] == 0x00 || p[10] == 0xff);
}

/* Part `part` of the logical row of `key`, or 0 when the row has none. */
static const uint8_t *acl_part(const struct mib_row *r, unsigned attr, unsigned key,
			       unsigned part)
{
	for (uint8_t i = r->tbl_head; i != MIB_TBL_NONE; i = tblpool[i].next) {
		const uint8_t *e = tblpool[i].data;

		if (tblpool[i].attr == attr && ACL_PART(e) == part &&
		    ACL_KEY(e) == key)
			return e;
	}
	return 0;
}

/* Whether the logical row of `key` has a part `part` that turns the part 0
 * addresses into IPv6 ones. A row without that part is IPv4. */
static int acl_part_is_v6(const struct mib_row *r, unsigned attr, unsigned key,
			  unsigned part)
{
	const uint8_t *e = acl_part(r, attr, key, part);

	return e && !acl_v4_prefix(e + 2);
}

/* The IPv4 range of one part 0 row of an access control list, into *lo and
 * *hi: 0 for a row that is not one. A row is the 24 bytes of G.988 part 0:
 * control 2, GEM port 2, VLAN 2, source 4, start 4, end 4, bandwidth 4,
 * reserved 2. Parts 1 and 2 (IPv6 source and destination prefixes, preview
 * fields) are other rows of the same key and are not ranges: they are never
 * read as one, and a part 0 row they make IPv6 is left out here
 * (acl6_lines() lists those with an IPv6 destination for igmpd -6). */
static int acl_row_v4(const struct mib_row *r, unsigned attr, const uint8_t *e,
		      uint32_t *lo, uint32_t *hi)
{
	if (ACL_PART(e) != 0)
		return 0;
	if (acl_part_is_v6(r, attr, ACL_KEY(e), 1) ||
	    acl_part_is_v6(r, attr, ACL_KEY(e), 2))
		return 0;
	*lo = be32(e + 10);
	*hi = be32(e + 14);
	/* An end below the start is a row nobody can match; an end of
	 * zero is the single-address form some OLTs send. */
	if (!*lo)
		return 0;
	if (!*hi)
		*hi = *lo;
	return *hi >= *lo;
}

/* One access control list table of the profile, as `key=A-B` lines. An
 * IPv6-only table lists no IPv4 range, and nothing IPv4 is enforced. Returns how many
 * rows it listed, or -1 when there were more than fit. */
/* The preview fields (row part 1, bytes 14 to 21) of the logical row of
 * `key`, or 0 when it has no part 1. */
static const uint8_t *acl_part1(const struct mib_row *r, unsigned attr, unsigned key)
{
	for (uint8_t i = r->tbl_head; i != MIB_TBL_NONE; i = tblpool[i].next) {
		const uint8_t *e = tblpool[i].data;

		if (tblpool[i].attr == attr && ACL_PART(e) == 1 && ACL_KEY(e) == key)
			return e;
	}
	return 0;
}

static uint32_t be16(const uint8_t *p)
{
	return (uint32_t)p[0] << 8 | p[1];
}

static void ptok(const char *name, uint32_t v)
{
	pc(' ');
	ps(name);
	pc('=');
	pd(v);
}

static int acl_lines(const struct mib_row *r, unsigned attr, const char *key)
{
	int n = 0;

	for (uint8_t i = r->tbl_head; i != MIB_TBL_NONE; i = tblpool[i].next) {
		const uint8_t *e = tblpool[i].data;
		uint32_t lo, hi;

		if (tblpool[i].attr != attr || !acl_row_v4(r, attr, e, &lo, &hi))
			continue;
		if (n >= MC_MAX_RANGES)
			return -1;
		ps(key);
		pc('=');
		pip(lo);
		pc('-');
		pip(hi);
		/* What the row says about the join. A VLAN of 0 (untagged
		 * downstream), 4096, 4097 (any tagged) and 0xffff (unspecified)
		 * names no VLAN to hold a join against; a source of 0.0.0.0 is
		 * "ignored", by G.988. */
		if (be16(e + 4) >= 1 && be16(e + 4) <= 4095)
			ptok("v", be16(e + 4));
		if (be32(e + 6)) {
			pc(' ');
			ps("s=");
			pip(be32(e + 6));
		}
		if (be16(e + 2) && be16(e + 2) != 0xffff)
			ptok("g", be16(e + 2));
		if (be32(e + 18))
			ptok("b", be32(e + 18));
		if (attr == 7) {
			const uint8_t *p1 = acl_part1(r, attr, ACL_KEY(e));

			/* A length of 0 is a group fully authorized, and the
			 * rest of the part is then ignored (G.988). */
			if (p1 && be16(p1 + 14)) {
				ps(" p=");
				pd(be16(p1 + 14));
				pc(',');
				pd(be16(p1 + 16));
				pc(',');
				pd(be16(p1 + 18));
				pc(',');
				pd(be16(p1 + 20));
			}
		}
		pc('\n');
		n++;
	}
	return n;
}

/* The allowed preview groups of ME 310 (attribute 7, G.988 9.3.28) as
 * `grant=` lines. A row is two parts of 22 bytes under one key: part 0 the
 * source address (16 bytes), the VLAN on the ANI side and on the UNI side;
 * part 1 the destination address (16 bytes), the duration in minutes and the
 * time left, which the ONU counts down and igmpd does from when it first sees
 * the row. Only IPv4 rows (the first 12 bytes of the address zero, or the
 * ::ffff form) and only whole rows are listed. Returns how many. */
static int grant_lines(const struct mib_row *sub)
{
	int n = 0;

	for (uint8_t i = sub->tbl_head; i != MIB_TBL_NONE && n < MC_MAX_RANGES;
	     i = tblpool[i].next) {
		const uint8_t *e = tblpool[i].data, *p0 = 0;

		if (tblpool[i].attr != 7 || ACL_PART(e) != 1 || !acl_v4_prefix(e + 2))
			continue;
		for (uint8_t k = sub->tbl_head; k != MIB_TBL_NONE; k = tblpool[k].next)
			if (tblpool[k].attr == 7 && ACL_PART(tblpool[k].data) == 0 &&
			    ACL_KEY(tblpool[k].data) == ACL_KEY(e))
				p0 = tblpool[k].data;
		if (!p0 || !be32(e + 14))
			continue;
		ps("grant=");
		pip(be32(e + 14));
		if (acl_v4_prefix(p0 + 2) && be32(p0 + 14)) {
			ps(" s=");
			pip(be32(p0 + 14));
		}
		ptok("a", be16(p0 + 18) & 0x0fff);
		ptok("u", be16(p0 + 20) & 0x0fff);
		if (be16(e + 18))
			ptok("d", be16(e + 18));
		pc('\n');
		n++;
	}
	return n;
}

/* The imputed bandwidth of the dynamic list (G.988 9.3.27 attribute 7,
 * bytes 18 to 21 of the row, bytes a second), as `bw=A-B N` lines for the
 * rows that impute one: what igmpd weighs a join against ME 310's maximum
 * by. A row of 0 imputes nothing, which G.988 makes a group the maximum
 * does not apply to, so it needs no line. As many as acl_lines() lists. */
static void bw_lines(const struct mib_row *r)
{
	int n = 0;

	for (uint8_t i = r->tbl_head; i != MIB_TBL_NONE; i = tblpool[i].next) {
		const uint8_t *e = tblpool[i].data;
		uint32_t lo, hi, bw;

		if (tblpool[i].attr != 7 || !acl_row_v4(r, 7, e, &lo, &hi))
			continue;
		if (n++ >= MC_MAX_RANGES)
			return;
		bw = be32(e + 18);
		if (!bw)
			continue;
		ps("bw=");
		pip(lo);
		pc('-');
		pip(hi);
		pc(' ');
		pd(bw);
		pc('\n');
	}
}

/* An IPv6 address in the RFC 5952 text form: lower case, no leading zeros,
 * the longest run of two or more zero fields as "::". */
static void pip6(const uint8_t *a)
{
	static const char hex[] = "0123456789abcdef";
	int best = -1, best_len = 1, run = 0;

	for (int k = 0; k < 8; k++) {
		if (!a[2 * k] && !a[2 * k + 1]) {
			if (++run > best_len) {
				best_len = run;
				best = k - run + 1;
			}
		} else {
			run = 0;
		}
	}
	for (int k = 0; k < 8; k++) {
		uint32_t v = (uint32_t)a[2 * k] << 8 | a[2 * k + 1];
		int lead = 1;

		if (k == best) {
			pc(':');
			if (k == 0)
				pc(':');
			k += best_len - 1;
			continue;
		}
		for (int sh = 12; sh >= 0; sh -= 4) {
			uint32_t d = (v >> sh) & 0xf;

			if (d || !lead || !sh) {
				pc(hex[d]);
				lead = 0;
			}
		}
		if (k < 7)
			pc(':');
	}
}

/* The longest line acl6_lines() writes, "static6=" and two full addresses,
 * and the overflow line after it: a line is written only while both still
 * fit, so the file stays under the size igmpd reads. */
#define ACL6_LINE_MAX  (8 + 39 + 1 + 39 + 1)
#define ACL6_TAIL      (sizeof "allow6_overflow=1\n")

/* The IPv6 rows of one list, as `key=A-B` lines for igmpd -6: a part 0 row
 * whose part 2 makes its destinations IPv6 (acl_lines() leaves those out),
 * the 12 leading bytes from part 2 and the last 4 of the start and end from
 * part 0, an end of zero the single-address form as for IPv4. A row whose
 * part 1 makes only its source IPv6 has IPv4 destinations and is neither
 * here nor there (no source is filtered). Returns how many rows it listed,
 * or -1 when there were more than fit. */
static int acl6_lines(const struct mib_row *r, unsigned attr, const char *key)
{
	int n = 0;

	for (uint8_t i = r->tbl_head; i != MIB_TBL_NONE; i = tblpool[i].next) {
		const uint8_t *e = tblpool[i].data, *p2;
		uint8_t lo[16], hi[16];
		int k, zlo = 1, zhi = 1, cmp = 0;

		if (tblpool[i].attr != attr || ACL_PART(e) != 0)
			continue;
		p2 = acl_part(r, attr, ACL_KEY(e), 2);
		if (!p2 || acl_v4_prefix(p2 + 2))
			continue;
		for (k = 0; k < 12; k++)
			lo[k] = hi[k] = p2[2 + k];
		for (k = 0; k < 4; k++) {
			lo[12 + k] = e[10 + k];
			hi[12 + k] = e[14 + k];
			if (hi[12 + k])
				zhi = 0;
		}
		for (k = 0; k < 16; k++)
			if (lo[k])
				zlo = 0;
		if (zlo)
			continue;
		if (zhi)
			for (k = 12; k < 16; k++)
				hi[k] = lo[k];
		for (k = 0; k < 16 && !cmp; k++)
			cmp = lo[k] < hi[k] ? -1 : lo[k] > hi[k] ? 1 : 0;
		if (cmp > 0)
			continue;
		if (n >= MC_MAX_RANGES || plen + ACL6_LINE_MAX + ACL6_TAIL >= sizeof pbuf)
			return -1;
		ps(key);
		pc('=');
		pip6(lo);
		pc('-');
		pip6(hi);
		pc('\n');
		n++;
	}
	return n;
}

static uint32_t or_default(uint32_t v, uint32_t d)
{
	return v ? v : d;
}

/* Tenths of a second to whole seconds, at least one. */
static uint32_t tenths_to_s(uint32_t v, uint32_t d_tenths)
{
	uint32_t s = or_default(v, d_tenths) / 10;

	return s ? s : 1;
}

/* ---- which profiles the subscriber names -------------------------------- */

/* A multicast operations profile: ME 309, or 65531 (the extended one, whose
 * scalar attributes 1 to 16 sit where 309 has them; its access control rows
 * are another layout, ext_row() below). */
struct prof {
	const struct mib_row *row;
	const struct omci_class *cls;
};

#define MAX_PROFILES 8

/* The profile an instance names: 309 first, else 65531. */
static int prof_find(uint16_t inst, struct prof *p)
{
	const struct omci_class *c309 = find_class(CLS_MCAST_OPER_PROFILE);
	const struct omci_class *c65531 = find_class(CLS_EXT_MCAST_OPER_PROFILE);
	const struct mib_row *r = c309 ? mib_find(CLS_MCAST_OPER_PROFILE, inst) : 0;

	if (r) {
		p->row = r;
		p->cls = c309;
		return 1;
	}
	r = c65531 ? mib_find(CLS_EXT_MCAST_OPER_PROFILE, inst) : 0;
	if (!r)
		return 0;
	p->row = r;
	p->cls = c65531;
	return 1;
}

static int prof_is_ext(const struct prof *p)
{
	return p->row->classId == CLS_EXT_MCAST_OPER_PROFILE;
}

/* A numeric attribute of a profile. Not row_u32(): the extended profile is
 * wider than the stored row, and its attributes 12 and up lie in the side
 * pool, which attr_value() reads and row_u32() does not. */
static uint32_t pv(const struct prof *p, unsigned k)
{
	uint8_t v[32] = { 0 };
	uint16_t w = attr_width(p->cls, k);
	uint32_t x = 0;

	if (!w || w > sizeof v)
		return 0;
	attr_value(p->cls, p->row->inst, k, v);
	for (uint16_t i = 0; i < w && i < 4; i++)
		x = (x << 8) | v[i];
	return x;
}

/* G.988 has the service package table (310 attribute 6) name the profiles,
 * and the profile pointer (attribute 2) ignored while the table has rows. One
 * row is 20 bytes: control 2, VLAN of the UNI 2, group limit 2, bandwidth
 * limit 4, profile pointer 2, reserved 8. The profiles the rows name are
 * collected here, each once, in row key order, the first as the one whose scalar
 * attributes are exported. Choosing among them by the VLAN of a join is not done: igmpd has
 * one policy and no VLAN per join to select by, so every named profile is
 * exported and a join is allowed when any of them allows it (build()). With
 * no row naming an existing profile the one the pointer names is used, as
 * before the table was read. Returns how many profiles. */
static int profiles(const struct mib_row *sub, struct prof *out, int max)
{
	const struct omci_class *c310 = find_class(CLS_MCAST_SUBSCRIBER);
	unsigned key[MAX_PROFILES];
	int n = 0;

	if (!sub || !c310)
		return 0;
	for (uint8_t i = sub->tbl_head; i != MIB_TBL_NONE; i = tblpool[i].next) {
		const uint8_t *e = tblpool[i].data;
		struct prof p;
		int k;

		if (tblpool[i].attr != 6 || !prof_find((uint16_t)be16(e + 10), &p))
			continue;
		for (k = 0; k < n && out[k].row != p.row; k++)
			;
		if (k < n && ACL_KEY(e) >= key[k])
			continue;
		if (k == n) {
			if (n == max)
				continue;
			n++;
		}
		out[k] = p;
		key[k] = ACL_KEY(e);
	}
	/* By row key, so the first is the same whatever order the table is
	 * kept in. */
	for (int a = 1; a < n; a++)
		for (int b = a; b > 0 && key[b] < key[b - 1]; b--) {
			struct prof tp = out[b];
			unsigned tk = key[b];

			out[b] = out[b - 1];
			key[b] = key[b - 1];
			out[b - 1] = tp;
			key[b - 1] = tk;
		}
	if (!n && prof_find((uint16_t)row_u32(sub, c310, 2), &out[0]))
		n = 1;
	return n;
}

/* Said once when the OLT first provisions a service package row that names
 * no profile, and again only after no such row was left, so a rebuild does
 * not repeat it. */
static void svcpkg_note(const struct mib_row *sub)
{
	static int said;
	int bad = 0;

	if (sub)
		for (uint8_t i = sub->tbl_head; i != MIB_TBL_NONE; i = tblpool[i].next) {
			struct prof p;

			if (tblpool[i].attr == 6 &&
			    !prof_find((uint16_t)be16(tblpool[i].data + 10), &p))
				bad = 1;
		}
	if (!bad) {
		said = 0;
		return;
	}
	if (said)
		return;
	said = 1;
	out_fmt("   mcast: 310/%04x has a service package row that names no "
		"multicast profile (309 or 65531); it is left out\n",
		(long)sub->inst);
}

/* VLAN (ANI) of each part 0 row of one access control list (bytes 4..5 of
 * the row, in both layouts), each value once. IPv6 rows count too: the VLAN
 * of a group does not depend on its address family. */
static void acl_vids(const struct mib_row *r, unsigned attr, uint16_t *ani,
		     int max, int *n)
{
	for (uint8_t i = r->tbl_head; i != MIB_TBL_NONE; i = tblpool[i].next) {
		const uint8_t *e = tblpool[i].data;
		uint16_t v;
		int k = 0;

		if (tblpool[i].attr != attr || ACL_PART(e) != 0)
			continue;
		v = (uint16_t)(e[4] << 8 | e[5]);
		while (k < *n && ani[k] != v)
			k++;
		if (k == *n && *n < max)
			ani[(*n)++] = v;
	}
}

/* Whether any row of the private multicast tag ME (65282) says strip: its
 * attribute 1, TagStrip, nonzero. Only that reading is taken: the class has
 * no public definition, so a row of 0 is "no say", not "do not strip". */
int mcast_tagstrip(void)
{
	const struct omci_class *c = find_class(CLS_PRIVATE_MCAST_TAG);

	for (int i = 0; c && i < MIB_ROWS; i++) {
		const struct mib_row *r = mib_row_at(i);

		if (r && r->classId == CLS_PRIVATE_MCAST_TAG && row_u32(r, c, 1))
			return 1;
	}
	return 0;
}

int mcast_ds_tag_input(uint8_t tci[3], uint16_t *ani, int max, int *nani)
{
	struct mib_row *sub = subscriber_row();
	struct prof pr[MAX_PROFILES];
	int np = profiles(sub, pr, MAX_PROFILES);
	uint8_t v[8] = { 0 };

	*nani = 0;
	tci[0] = tci[1] = tci[2] = 0;
	if (!np)
		return 0;
	attr_value(pr[0].cls, pr[0].row->inst, 16, v);
	tci[0] = v[0];
	tci[1] = v[1];
	tci[2] = v[2];
	/* The TCI of the first profile; the VLANs of all of them. */
	for (int i = 0; i < np; i++) {
		acl_vids(pr[i].row, 7, ani, max, nani);
		acl_vids(pr[i].row, 8, ani, max, nani);
	}
	return 1;
}

/* ---- the 65531 access control rows ------------------------------------- */

/* The row part of a stored 65531 row: bits 13-12 of the control word. */
#define EXT_PART(e) (((e)[0] >> 4) & 3)

/* Part `part` of the logical row of `key` of a 65531 list, or 0. */
static const uint8_t *ext_part(const struct mib_row *r, unsigned attr, unsigned key,
			       unsigned part)
{
	for (uint8_t i = r->tbl_head; i != MIB_TBL_NONE; i = tblpool[i].next) {
		const uint8_t *e = tblpool[i].data;

		if (tblpool[i].attr == attr && EXT_PART(e) == part && ACL_KEY(e) == key)
			return e;
	}
	return 0;
}

/* A row of the extended profile is 30 bytes: the control word (row key in
 * bits 9-0, part in bits 13-12) and 28 bytes of
 *   part 0: GEM port 2, VLAN (ANI) 2, imputed bandwidth 4, preview length 2,
 *           repeat time 2, repeat count 2, reset time 2, vendor use 4, 8 spare
 *   part 1: start of the destination range, 16 bytes, 12 spare
 *   part 2: end of the destination range, 16 bytes, 12 spare
 * Read from the layout of the stock profile handler; no OLT on file sends
 * one. It is not the 309 row (part 0 of that carries a source and both
 * addresses). An address is IPv4 when its first four bytes are zero (the
 * address is then the last four) and IPv6 otherwise.
 *
 * ext_row() reads the logical row of `key`: 4 or 6 for the family, the ends
 * in lo[] and hi[] (16 bytes), 0 for a row that is no range (no part 1, a
 * zero start, an end below the start). An end of zero, or no part 2, is the
 * single-address form, as in the 309 rows. */
static int ext_row(const struct mib_row *r, unsigned attr, unsigned key,
		   uint8_t lo[16], uint8_t hi[16])
{
	const uint8_t *p1 = ext_part(r, attr, key, 1), *p2 = ext_part(r, attr, key, 2);
	int fam = 4, zlo = 1, zhi = 1, cmp = 0, k;

	if (!p1)
		return 0;
	for (k = 0; k < 16; k++) {
		lo[k] = p1[2 + k];
		hi[k] = p2 ? p2[2 + k] : 0;
		if (lo[k])
			zlo = 0;
		if (hi[k])
			zhi = 0;
	}
	if (zlo)
		return 0;
	if (be32(lo) || (!zhi && be32(hi)))
		fam = 6;
	if (zhi)
		for (k = 0; k < 16; k++)
			hi[k] = lo[k];
	for (k = 0; k < 16 && !cmp; k++)
		cmp = lo[k] < hi[k] ? -1 : lo[k] > hi[k] ? 1 : 0;
	return cmp > 0 ? 0 : fam;
}

/* The lines of one 65531 list: `key=A-B` with the row tokens (VLAN, GEM
 * port, imputed bandwidth, preview) for an IPv4 range, `key6=A-B` for an IPv6
 * one. Returns how many rows it listed, -1 when more than fit. */
static int ext_acl_lines(const struct mib_row *r, unsigned attr, const char *key,
			 const char *key6)
{
	int n = 0;

	for (uint8_t i = r->tbl_head; i != MIB_TBL_NONE; i = tblpool[i].next) {
		const uint8_t *e = tblpool[i].data, *p0;
		uint8_t lo[16], hi[16];
		int fam;

		if (tblpool[i].attr != attr || EXT_PART(e) != 1)
			continue;
		fam = ext_row(r, attr, ACL_KEY(e), lo, hi);
		if (!fam)
			continue;
		if (n >= MC_MAX_RANGES || plen + ACL6_LINE_MAX + ACL6_TAIL >= sizeof pbuf)
			return -1;
		p0 = ext_part(r, attr, ACL_KEY(e), 0);
		if (fam == 6) {
			ps(key6);
			pc('=');
			pip6(lo);
			pc('-');
			pip6(hi);
			pc('\n');
			n++;
			continue;
		}
		ps(key);
		pc('=');
		pip(be32(lo + 12));
		pc('-');
		pip(be32(hi + 12));
		if (p0) {
			if (be16(p0 + 4) >= 1 && be16(p0 + 4) <= 4095)
				ptok("v", be16(p0 + 4));
			if (be16(p0 + 2) && be16(p0 + 2) != 0xffff)
				ptok("g", be16(p0 + 2));
			if (be32(p0 + 6))
				ptok("b", be32(p0 + 6));
			if (attr == 7 && be16(p0 + 10)) {
				ps(" p=");
				pd(be16(p0 + 10));
				pc(',');
				pd(be16(p0 + 12));
				pc(',');
				pd(be16(p0 + 14));
				pc(',');
				pd(be16(p0 + 16));
			}
		}
		pc('\n');
		n++;
	}
	return n;
}

/* `bw=A-B N` for the IPv4 rows of the dynamic list that impute a bandwidth. */
static void ext_bw_lines(const struct mib_row *r)
{
	int n = 0;

	for (uint8_t i = r->tbl_head; i != MIB_TBL_NONE; i = tblpool[i].next) {
		const uint8_t *e = tblpool[i].data, *p0;
		uint8_t lo[16], hi[16];

		if (tblpool[i].attr != 7 || EXT_PART(e) != 1 ||
		    ext_row(r, 7, ACL_KEY(e), lo, hi) != 4)
			continue;
		if (n++ >= MC_MAX_RANGES)
			return;
		p0 = ext_part(r, 7, ACL_KEY(e), 0);
		if (!p0 || !be32(p0 + 6))
			continue;
		ps("bw=");
		pip(be32(lo + 12));
		pc('-');
		pip(be32(hi + 12));
		pc(' ');
		pd(be32(p0 + 6));
		pc('\n');
	}
}

/* Whether a profile lists any row of either list. */
static int prof_has_acl(const struct prof *p)
{
	return tbl_rows(p->row, 7) || tbl_rows(p->row, 8);
}

static void build(void)
{
	const struct omci_class *c310 = find_class(CLS_MCAST_SUBSCRIBER);
	struct mib_row *sub = subscriber_row();
	struct prof pr[MAX_PROFILES];
	int np, snoop = 0, ov = 0, all_acl = 1, unauth = 0;
	uint32_t fun = 0;

	plen = 0;
	svcpkg_note(sub);
	np = profiles(sub, pr, MAX_PROFILES);
	if (np)
		fun = pv(&pr[0], 2);
	/* Snooping is what function 0 means. Function 1 (snooping with proxy
	 * reporting) and 2 (proxy) want the ONU to answer the OLT queries
	 * itself, which this one does not: the multicast then stays as
	 * transparent as with no profile at all. */
	snoop = np && fun == 0 && gem_carries_groups();
	mcast_snooping = snoop;

	ps("# written by omcid from the OLT provisioning, read by igmpd\n");
	pkv("snooping", (uint32_t)snoop);
	if (!np)
		return;
	/* The scalars are those of the first profile. What decides whether a join
	 * may pass is the union over every named profile: a join is allowed
	 * when any of them allows it, so one that lists no group allows them
	 * all, and one that lets unauthorized joins through lets them
	 * through. */
	for (int i = 0; i < np; i++) {
		all_acl &= prof_has_acl(&pr[i]);
		unauth |= pv(&pr[i], 15) != 0;
	}
	pkv("igmp_function", fun);
	/* Only when set: a profile that names none is every version. */
	if (pv(&pr[0], 1))
		pkv("igmp_version", pv(&pr[0], 1));
	/* The querier of the extended profile is not exported: its model is
	 * a 17-byte string and the stock layout 16 bytes, so which bytes hold
	 * an IPv4 address is not known. */
	if (!prof_is_ext(&pr[0]) && pv(&pr[0], 11)) {
		ps("querier=");
		pip(pv(&pr[0], 11));
		pc('\n');
	}
	pkv("immediate_leave", pv(&pr[0], 3) ? 1u : 0u);
	pkv("robustness", or_default(pv(&pr[0], 10), 2));
	pkv("query_interval", or_default(pv(&pr[0], 12), 125));
	pkv("query_max_response", tenths_to_s(pv(&pr[0], 13), 100));
	pkv("last_member_query", tenths_to_s(pv(&pr[0], 14), 10));
	pkv("unauthorized_join", unauth ? 1u : 0u);
	pkv("us_tag_control", pv(&pr[0], 5));
	pkv("us_tci", pv(&pr[0], 4));
	pkv("us_rate", pv(&pr[0], 6));
	pkv("max_groups", row_u32(sub, c310, 3));
	/* A line each only when set, so a profile without a maximum writes
	 * the file it always wrote. */
	if (row_u32(sub, c310, 4))
		pkv("max_bandwidth", row_u32(sub, c310, 4));
	if (row_u32(sub, c310, 5))
		pkv("bw_enforce", 1);
	/* The lists of every named profile, only while each of them has one:
	 * a profile with none leaves the multicast open, and the lists of the
	 * others must not close it again. */
	for (int i = 0; all_acl && i < np; i++) {
		if (prof_is_ext(&pr[i])) {
			if (ext_acl_lines(pr[i].row, 7, "allow", "allow6") < 0)
				ov = 1;
			if (ext_acl_lines(pr[i].row, 8, "static", "static6") < 0)
				ov = 1;
		} else {
			if (acl_lines(pr[i].row, 7, "allow") < 0)
				ov = 1;
			if (acl_lines(pr[i].row, 8, "static") < 0)
				ov = 1;
		}
	}
	if (ov)
		pkv("allow_overflow", 1);
	for (int i = 0; all_acl && i < np; i++) {
		if (prof_is_ext(&pr[i]))
			ext_bw_lines(pr[i].row);
		else
			bw_lines(pr[i].row);
	}
	grant_lines(sub);
	/* The IPv6 rows of the 309 profiles after every IPv4 line, so a file
	 * that had none reads as it always did. */
	ov = 0;
	for (int i = 0; all_acl && i < np; i++) {
		if (prof_is_ext(&pr[i]))
			continue;
		if (acl6_lines(pr[i].row, 7, "allow6") < 0)
			ov = 1;
		if (acl6_lines(pr[i].row, 8, "static6") < 0)
			ov = 1;
	}
	if (ov)
		pkv("allow6_overflow", 1);
}

/* The attributes of a class 309 Create or Set (`mask`, the values in `data`
 * in attribute order, as mib_write reads them) that carry a value G.988
 * 9.3.27 does not define, as a mask. Only the few-valued ones are judged, and
 * only against the values the text defines:
 *
 *   1 IGMP version               1, 2, 3 (IGMP), 16, 17 (MLD)
 *   2 IGMP function              0 snooping, 1 snooping with proxy reporting,
 *                                2 proxy
 *   3 immediate leave            Boolean
 *   5 upstream IGMP tag control  0 to 3
 *   15 unauthorized join         Boolean
 *
 * Applies only while IGMP_SNOOPING is 1 in the config store: an ONU that
 * does not run igmpd answers the profile exactly as it always did.
 *
 * A value that is defined is accepted whether or not this ONU does what it
 * says: function 1 and 2 are stored and answered as set, and the multicast
 * stays transparent (build() above), so an OLT that provisions a proxy still
 * gets its Set accepted. Nothing else of the profile is refused here: its
 * timers and tables take any value. */
uint16_t mcast_value_reject(const struct omci_class *c, uint16_t mask,
			    const uint8_t *data, uint16_t len)
{
	uint16_t bad = 0, used = 0;
	char v[4];

	/* Only for an ONU that runs the multicast feature (the opt-in key
	 * igmpd runs on, read each time: apply.sh igmp changes it without a
	 * reboot). Without it a profile is stored as the OLT sends it, as
	 * before. */
	if (cfg_odi_get(CFG_ODI_PATH, "IGMP_SNOOPING", v, sizeof v) != 1 || v[0] != '1')
		return 0;

	for (unsigned k = 1; k <= 16; k++) {
		uint16_t w;
		uint32_t v;
		int ok = 1;

		if (!(mask & (1u << (16 - k))))
			continue;
		w = attr_width(c, k);
		if (!w || used + w > len)
			break;
		v = data[used];
		switch (k) {
		case 1:
			ok = v == 1 || v == 2 || v == 3 || v == 16 || v == 17;
			break;
		case 2:
			ok = v <= 2;
			break;
		case 3:
		case 15:
			ok = v <= 1;
			break;
		case 5:
			ok = v <= 3;
			break;
		}
		if (!ok)
			bad |= (uint16_t)(1u << (16 - k));
		used = (uint16_t)(used + w);
	}
	return bad;
}

void mcast_policy_export(void)
{
	build();
	if (plen >= sizeof pbuf) {
		/* Not written: igmpd keeps the file it has. Said, so it is not
		 * silent; the bound holds the widest valid setup. */
		out_fmt("   multicast policy too large (%d bytes), not written\n", (long)plen);
		return;
	}
	if (last_valid && plen == last_len) {
		uint32_t i = 0;

		while (i < plen && pbuf[i] == last[i])
			i++;
		if (i == plen) {
			/* Said, so the end of a session is in the log whether
			 * or not the file moved: the test suites wait for one
			 * of the two lines instead of a fixed time. One line
			 * a session, in a log that is volatile. */
			out_fmt("   multicast policy unchanged (%d bytes)\n", (long)plen);
			return;
		}
	}
	if (atomic_write(MCAST_POLICY_PATH, MCAST_POLICY_TMP_PATH,
			 (const uint8_t *)pbuf, plen) < 0) {
		last_valid = 0;
		return;
	}
	for (uint32_t i = 0; i < plen; i++)
		last[i] = pbuf[i];
	last_len = plen;
	last_valid = 1;
	out_fmt("   multicast policy written (%d bytes)\n", (long)plen);
}

/* ---- ME 311: what igmpd reports ----------------------------------------- */

/* The state file, whole, into buf; its length, 0 when there is none. igmpd
 * writes it by rename, so what is read is one complete version. */
static uint32_t state_read(char *buf, uint32_t max)
{
	long fd = sys_open(MCAST_STATE_PATH, O_RDONLY), n;

	if (fd < 0)
		return 0;
	n = sys_read((int)fd, buf, max);
	sys_close((int)fd);
	return n > 0 ? (uint32_t)n : 0;
}

/* A number at the start of s, up to a non-digit; the digits' count in *used. */
static uint32_t dec(const char *s, uint32_t n, uint32_t *used)
{
	uint32_t v = 0, i = 0;

	while (i < n && s[i] >= '0' && s[i] <= '9' && i < 10)
		v = v * 10 + (uint32_t)(s[i++] - '0');
	*used = i;
	return v;
}

uint32_t mcast_state_get(const char *key)
{
	static char buf[4096];
	uint32_t n = state_read(buf, sizeof buf), at = 0;

	while (at < n) {
		const char *l = buf + at;
		uint32_t len = 0, k = 0;

		while (at + len < n && l[len] != '\n')
			len++;
		/* A line without its newline is the cut-off end of a file longer
		 * than the buffer: not one to trust. */
		if (at + len >= n)
			break;
		while (key[k] && k < len && l[k] == key[k])
			k++;
		if (!key[k] && k < len && l[k] == '=') {
			uint32_t used;
			uint32_t v = dec(l + k + 1, len - k - 1, &used);

			return used ? v : 0;
		}
		at += len + 1;
	}
	return 0;
}

/* ---- what igmpd meters (its meter file, src/igmp/meter.h) ------------- */

/* One group line of the meter file:
 *   group=A.B.C.D vid=V client=A.B.C.D joined=T [bps=N] flow=up|lost|unknown */
struct meter_line {
	uint32_t group, vid, client, joined, bps;
	int lost;
};

static int is_digit(char c)
{
	return c >= '0' && c <= '9';
}

/* "A.B.C.D" at l[*pos], up to len; 0 when it is not one. */
static int dotted(const char *l, uint32_t len, uint32_t *pos, uint32_t *out)
{
	uint32_t a = 0, used, v;

	for (int i = 0; i < 4; i++) {
		if (*pos >= len)
			return 0;
		v = dec(l + *pos, len - *pos, &used);
		if (!used || v > 255)
			return 0;
		a = a << 8 | v;
		*pos += used;
		if (i < 3) {
			if (*pos >= len || l[*pos] != '.')
				return 0;
			(*pos)++;
		}
	}
	*out = a;
	return 1;
}

/* The value of ` key=` in a line, as a number or a dotted address. */
static int line_val(const char *l, uint32_t len, const char *key, int ip, uint32_t *out)
{
	for (uint32_t at = 0; at < len; at++) {
		uint32_t k = 0, pos, used;

		if (l[at] != ' ')
			continue;
		while (key[k] && at + 1 + k < len && l[at + 1 + k] == key[k])
			k++;
		if (key[k] || at + 1 + k >= len || l[at + 1 + k] != '=')
			continue;
		pos = at + 2 + k;
		if (ip)
			return dotted(l, len, &pos, out);
		*out = dec(l + pos, len - pos, &used);
		return used && (pos + used == len || l[pos + used] == ' ' ||
				!is_digit(l[pos + used]));
	}
	return 0;
}

static int line_has(const char *l, uint32_t len, const char *word)
{
	for (uint32_t at = 0; at < len; at++) {
		uint32_t k = 0;

		while (word[k] && at + k < len && l[at + k] == word[k])
			k++;
		if (!word[k] && (at + k == len || l[at + k] == ' '))
			return 1;
	}
	return 0;
}

static int meter_parse(const char *l, uint32_t len, struct meter_line *m)
{
	uint32_t pos = 6;

	if (len <= 6 || l[0] != 'g' || l[1] != 'r' || l[2] != 'o' || l[3] != 'u' ||
	    l[4] != 'p' || l[5] != '=' || !dotted(l, len, &pos, &m->group))
		return 0;
	if (!line_val(l, len, "vid", 0, &m->vid) || m->vid > 4095)
		return 0;
	if (!line_val(l, len, "client", 1, &m->client))
		m->client = 0;
	if (!line_val(l, len, "joined", 0, &m->joined))
		m->joined = 0;
	if (!line_val(l, len, "bps", 0, &m->bps))
		m->bps = 0;
	m->lost = line_has(l, len, "flow=lost");
	return 1;
}

/* igmpd's meter file, whole, into a buffer held here; its length, 0 when
 * there is none or nothing asks for snooping. Bigger than the state file:
 * a line per group carries the client, the join time and the flow. */
static char meter_buf[16384];

static uint32_t meter_read(void)
{
	long fd, n;

	if (!mcast_snooping)
		return 0;
	fd = sys_open(MCAST_METER_PATH, O_RDONLY);
	if (fd < 0)
		return 0;
	n = sys_read((int)fd, meter_buf, sizeof meter_buf);
	sys_close((int)fd);
	return n > 0 ? (uint32_t)n : 0;
}

/* The next complete line of buf from *at, its length in *len; 0 at the end
 * or at a last line without its newline (cut off, not trusted). */
static const char *next_line(const char *buf, uint32_t n, uint32_t *at, uint32_t *len)
{
	const char *l = buf + *at;
	uint32_t k = 0;

	if (*at >= n)
		return 0;
	while (*at + k < n && l[k] != '\n')
		k++;
	if (*at + k >= n)
		return 0;
	*at += k + 1;
	*len = k;
	return l;
}

static long mono_now(void)
{
	long s = 0, ns = 0;

	sys_clock_gettime(CLOCK_MONOTONIC, &s, &ns);
	return s;
}

uint32_t mcast_meter_get(const char *key)
{
	uint32_t n = meter_read(), at = 0, len;
	const char *l;

	while ((l = next_line(meter_buf, n, &at, &len)) != 0) {
		uint32_t k = 0, used, v;

		while (key[k] && k < len && l[k] == key[k])
			k++;
		if (!key[k] && k < len && l[k] == '=') {
			v = dec(l + k + 1, len - k - 1, &used);
			return used ? v : 0;
		}
	}
	return 0;
}

/* The profile igmpd's lost groups belong to: the subscriber's. */
static int subscriber_profile(uint16_t *inst)
{
	const struct omci_class *c310 = find_class(CLS_MCAST_SUBSCRIBER);
	struct mib_row *sub = subscriber_row();

	if (!sub || !c310)
		return 0;
	*inst = (uint16_t)row_u32(sub, c310, 2);
	return mib_find(CLS_MCAST_OPER_PROFILE, *inst) != 0;
}

/* G.988 9.3.27, attribute 9, one 10-byte row a lost group: VLAN id 2,
 * source 4 (0.0.0.0, not used: no source filtering here), destination 4.
 * Only the subscriber's profile has any. */
uint16_t mcast_lost_groups(uint16_t inst, uint8_t *out, uint16_t max)
{
	uint32_t n, at = 0, len;
	uint16_t w = 0, prof;
	const char *l;

	if (!subscriber_profile(&prof) || prof != inst)
		return 0;
	n = meter_read();
	while ((l = next_line(meter_buf, n, &at, &len)) != 0) {
		struct meter_line m;

		if (!meter_parse(l, len, &m) || !m.lost)
			continue;
		if (w + 10 > max)
			break;
		out[w] = (uint8_t)(m.vid >> 8);
		out[w + 1] = (uint8_t)m.vid;
		for (int i = 2; i < 6; i++)
			out[w + i] = 0;
		nl_put32(out + w + 6, m.group);
		w = (uint16_t)(w + 10);
	}
	return w;
}

int mcast_lost_alarm(uint16_t *inst)
{
	if (!subscriber_profile(inst))
		return -1;
	return mcast_meter_get("lost") != 0;
}

/* G.988 9.3.29, attribute 5: VLAN id 2, source 4, destination 4, best
 * efforts bandwidth 4, client 4, time since the last join 4, reserved 2.
 * From igmpd's meter file when there is one: a row per (VLAN, group), the
 * bandwidth its counter measured (0 when it has none), the client of its
 * last join and the seconds since. Otherwise from the state file, which
 * knows the group alone, and the rest reads zero. */
static uint16_t meter_groups(uint8_t *out, uint16_t max, uint32_t n)
{
	uint32_t at = 0, len;
	uint32_t now = (uint32_t)mono_now();
	uint16_t w = 0;
	const char *l;

	while ((l = next_line(meter_buf, n, &at, &len)) != 0) {
		struct meter_line m;

		if (!meter_parse(l, len, &m))
			continue;
		if (w + 24 > max)
			break;
		for (int i = 0; i < 24; i++)
			out[w + i] = 0;
		out[w] = (uint8_t)(m.vid >> 8);
		out[w + 1] = (uint8_t)m.vid;
		nl_put32(out + w + 6, m.group);
		nl_put32(out + w + 10, m.bps);
		nl_put32(out + w + 14, m.client);
		/* The same monotonic clock as igmpd's; a join stamped ahead of
		 * it (it cannot be, but) reads as just now. */
		nl_put32(out + w + 18, m.joined && now >= m.joined ? now - m.joined : 0);
		w = (uint16_t)(w + 24);
	}
	return w;
}

uint16_t mcast_active_groups(uint8_t *out, uint16_t max)
{
	static char buf[4096];
	uint32_t n = meter_read(), at = 0;
	uint16_t w = 0;

	if (n)
		return meter_groups(out, max, n);
	n = state_read(buf, sizeof buf);
	while (at < n) {
		const char *l = buf + at;
		uint32_t len = 0;

		while (at + len < n && l[len] != '\n')
			len++;
		if (at + len >= n)
			break;                  /* no newline: cut off, not trusted */
		at += len + 1;
		if (len > 6 && l[0] == 'g' && l[1] == 'r' && l[2] == 'o' && l[3] == 'u' &&
		    l[4] == 'p' && l[5] == '=') {
			uint32_t pos = 6, used, a[4];
			int good = 1;

			if (w + 24 > max)
				break;
			for (int i = 0; i < 4 && good; i++) {
				a[i] = pos < len ? dec(l + pos, len - pos, &used) : (used = 0);
				pos += used + 1;
				good = used && a[i] <= 255;
			}
			if (!good)
				continue;
			for (int i = 0; i < 24; i++)
				out[w + i] = 0;
			for (int i = 0; i < 4; i++)
				out[w + 6 + i] = (uint8_t)a[i];
			w = (uint16_t)(w + 24);
		}
	}
	return w;
}

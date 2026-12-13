/* SPDX-FileCopyrightText: 2026 Andre Ziviani */
/* SPDX-License-Identifier: GPL-2.0-or-later */

/* The multicast policy: the file omcid writes, and what the group table does
 * once it runs on it. Pure arithmetic on text and calls with `now` in the
 * test's hand, like group_test.c.
 */
#include "group.h"
#include "policy.h"
#include "entry.h"
#include "state.h"
#include "io.h"

static int failures;

static void ok(int cond, const char *what)
{
	if (cond) {
		out_fmt("ok    %s\n", what);
	} else {
		out_fmt("FAIL  %s\n", what);
		failures++;
	}
}

static uint32_t slen(const char *s)
{
	uint32_t n = 0;

	while (s[n])
		n++;
	return n;
}

static void parse(const char *text, struct igmp_policy *p)
{
	igmp_policy_parse(text, slen(text), p);
}

static struct igmp_rx mk(uint8_t type, uint8_t port, uint32_t group)
{
	struct igmp_rx rx;

	for (unsigned i = 0; i < sizeof rx; i++)
		((uint8_t *)&rx)[i] = 0;
	rx.type = type;
	rx.port = port;
	rx.group = group;
	return rx;
}

#define G(a, b, c, d) (((uint32_t)(a) << 24) | ((uint32_t)(b) << 16) | ((uint32_t)(c) << 8) | (d))

static void test_parse(void)
{
	struct igmp_policy p;
	int n;

	igmp_policy_defaults(&p);
	ok(!p.snooping && p.robustness == 2 && p.query_interval == 125 &&
	   p.query_max_response == 10 && p.last_member_query == 1,
	   "defaults: not snooping, the RFC 2236 timers");
	ok(igmp_policy_membership_ttl(&p) == IGMP_MEMBERSHIP_TTL,
	   "the default membership interval is 260 s");

	n = igmp_policy_parse("", 0, &p);
	ok(n == 0 && !p.snooping, "an empty file understands nothing and does not snoop");

	parse("# written by omcid\n"
	      "snooping=1\n"
	      "igmp_function=0\n"
	      "immediate_leave=1\n"
	      "robustness=3\n"
	      "query_interval=60\n"
	      "query_max_response=5\n"
	      "last_member_query=2\n"
	      "unauthorized_join=1\n"
	      "max_groups=8\n"
	      "allow=225.0.0.0-225.255.255.255\n"
	      "allow=239.1.1.1-239.1.1.9\n"
	      "static=226.1.2.3-226.1.2.3\n", &p);
	ok(p.snooping && p.immediate_leave && p.unauthorized_join, "the flags");
	ok(p.robustness == 3 && p.query_interval == 60 && p.query_max_response == 5 &&
	   p.last_member_query == 2 && p.max_groups == 8, "the numbers");
	ok(p.nallow == 2 && p.allow[0].lo == G(225, 0, 0, 0) && p.allow[0].hi == G(225, 255, 255, 255) &&
	   p.allow[1].lo == G(239, 1, 1, 1) && p.allow[1].hi == G(239, 1, 1, 9), "two allow ranges, in order");
	ok(p.nstatic == 1 && p.stat[0].lo == p.stat[0].hi && p.stat[0].lo == G(226, 1, 2, 3),
	   "one static range");
	ok(igmp_policy_membership_ttl(&p) == 3 * 60 + 5, "membership interval: robustness * interval + response");
	ok(igmp_policy_last_member_ttl(&p) == 6, "last-member time: robustness * last member interval");

	/* No line ending, a key this igmpd does not know, junk values. */
	parse("snooping=1\nfuture_key=7\nrobustness=abc\nquery_interval=\nmax_groups=4", &p);
	ok(p.snooping && p.robustness == 2 && p.query_interval == 125 && p.max_groups == 4,
	   "unknown keys and bad values are skipped, the last line needs no newline");
	parse("snooping=2\n", &p);
	ok(!p.snooping, "snooping is exactly 1");
	parse("robustness=0\nquery_interval=0\nlast_member_query=0\n", &p);
	ok(p.robustness == 1 && p.query_interval == 1 && p.last_member_query == 1,
	   "zero timers are raised to 1 rather than expiring members at once");
	parse("robustness=1000\nquery_interval=99999999\n", &p);
	ok(p.robustness == 16 && p.query_interval == 86400, "absurd timers are capped");
	parse("allow=239.0.0.9-239.0.0.1\nallow=nonsense\nallow=1.2.3.4\nstatic=a-b\n", &p);
	ok(p.nallow == 0 && p.nstatic == 0, "an inverted, malformed or single-address range is dropped");

	/* More ranges than fit: flagged, and then not enforced. */
	{
		static char big[IGMP_POLICY_MAX_BYTES];
		uint32_t at = 0;

		for (int i = 0; i < IGMP_POLICY_MAX_RANGES + 2; i++) {
			const char *l = "allow=239.0.0.1-239.0.0.2\n";

			for (uint32_t k = 0; k < slen(l); k++)
				big[at++] = l[k];
		}
		igmp_policy_parse(big, at, &p);
		ok(p.nallow == IGMP_POLICY_MAX_RANGES && p.overflow, "past the cap: kept 32, overflow flagged");
		ok(!igmp_policy_acl_active(&p) && igmp_policy_allows(&p, G(224, 5, 5, 5)),
		   "an overflowed list restricts nothing");
	}
}

static void test_acl(void)
{
	struct igmp_policy p;

	parse("snooping=1\n", &p);
	ok(!igmp_policy_acl_active(&p) && igmp_policy_allows(&p, G(239, 9, 9, 9)),
	   "no list, no restriction: the OLT is the authority");
	parse("snooping=1\nallow=225.0.0.0-225.255.255.255\nstatic=226.1.1.1-226.1.1.1\n", &p);
	ok(igmp_policy_acl_active(&p), "a list restricts");
	ok(igmp_policy_allows(&p, G(225, 0, 0, 0)) && igmp_policy_allows(&p, G(225, 255, 255, 255)),
	   "both ends of an allow range are inside it");
	ok(!igmp_policy_allows(&p, G(224, 255, 255, 255)) && !igmp_policy_allows(&p, G(226, 0, 0, 0)),
	   "one outside either end is not");
	ok(igmp_policy_allows(&p, G(226, 1, 1, 1)), "a static group is allowed");
	ok(!igmp_policy_allows(&p, G(239, 1, 1, 1)), "any other is not");
}

static void test_limits(void)
{
	static struct igmp_db db;
	struct igmp_policy p;
	struct igmp_change ch[IGMP_MAX_GROUPS];
	struct igmp_rx rx;
	int n;

	/* A group limit of 2, a profile ACL. */
	igmp_db_init(&db);
	parse("snooping=1\nmax_groups=2\nallow=239.0.0.0-239.255.255.255\n", &p);
	igmp_db_set_policy(&db, &p, ch, IGMP_MAX_GROUPS);

	rx = mk(IGMP_V2_REPORT, 1, G(239, 1, 1, 1));
	n = igmp_db_rx(&db, &rx, 100, 0, ch, 8);
	ok(n == 1 && ch[0].kind == IGMP_CHANGE_SET, "an allowed group joins");
	rx = mk(IGMP_V2_REPORT, 1, G(239, 1, 1, 2));
	igmp_db_rx(&db, &rx, 100, 0, ch, 8);
	rx = mk(IGMP_V2_REPORT, 1, G(239, 1, 1, 3));
	n = igmp_db_rx(&db, &rx, 100, 0, ch, 8);
	ok(n == 0 && igmp_db_count(&db) == 2, "the third group is past the limit and gets no state");
	ok(db.denied == 1 && db.joins == 2, "denied and join counters: the refused join is not a join");
	rx = mk(IGMP_V2_REPORT, 1, G(239, 1, 1, 1));
	n = igmp_db_rx(&db, &rx, 110, 0, ch, 8);
	ok(n == 0 && igmp_db_count(&db) == 2 && db.denied == 1, "a refresh of a held group is not counted against the limit");
	rx = mk(IGMP_V2_REPORT, 1, G(238, 1, 1, 1));
	n = igmp_db_rx(&db, &rx, 110, 0, ch, 8);
	ok(n == 0 && db.denied == 2, "a group outside the list is refused");

	/* A group frees its place when it lapses. */
	n = igmp_db_tick(&db, 100 + igmp_policy_membership_ttl(&p) + 20, ch, 8);
	ok(n >= 1 && igmp_db_count(&db) == 0, "everything lapsed");
	rx = mk(IGMP_V2_REPORT, 1, G(239, 1, 1, 3));
	n = igmp_db_rx(&db, &rx, 1000, 0, ch, 8);
	ok(n == 1, "and the place is free");

	/* A narrower list on a live table removes what it no longer allows. */
	parse("snooping=1\nallow=239.1.1.3-239.1.1.3\n", &p);
	igmp_db_init(&db);
	parse("snooping=1\nallow=239.0.0.0-239.255.255.255\n", &p);
	igmp_db_set_policy(&db, &p, ch, IGMP_MAX_GROUPS);
	rx = mk(IGMP_V2_REPORT, 1, G(239, 1, 1, 1));
	igmp_db_rx(&db, &rx, 100, 0, ch, 8);
	rx = mk(IGMP_V2_REPORT, 1, G(239, 1, 1, 3));
	igmp_db_rx(&db, &rx, 100, 0, ch, 8);
	parse("snooping=1\nallow=239.1.1.3-239.1.1.3\n", &p);
	n = igmp_db_set_policy(&db, &p, ch, IGMP_MAX_GROUPS);
	ok(n == 1 && ch[0].kind == IGMP_CHANGE_DEL && ch[0].group == G(239, 1, 1, 1) &&
	   igmp_db_count(&db) == 1, "a new list removes the group it no longer allows, and only that");

	/* A row that moves a group to another VLAN refuses the join that came
	 * in on the old one, though the group is still in a range. */
	igmp_db_init(&db);
	parse("snooping=1\nallow=239.1.0.0-239.1.255.255 v=100\nallow=239.2.0.0-239.2.255.255 v=200\n", &p);
	igmp_db_set_policy(&db, &p, ch, IGMP_MAX_GROUPS);
	rx = mk(IGMP_V2_REPORT, 1, G(239, 1, 1, 1));
	rx.vid = 100;
	igmp_db_rx(&db, &rx, 100, 0, ch, 8);
	ok(igmp_db_count(&db) == 1, "a join on VLAN 100 for the row of VLAN 100 is held");
	parse("snooping=1\nallow=239.1.0.0-239.1.255.255 v=200\nallow=239.2.0.0-239.2.255.255 v=100\n", &p);
	n = igmp_db_set_policy(&db, &p, ch, IGMP_MAX_GROUPS);
	ok(n == 1 && ch[0].kind == IGMP_CHANGE_DEL && igmp_db_count(&db) == 0,
	   "the group now on VLAN 200 only is removed from the VLAN 100 join");

	/* An allowed preview row that runs out takes the group it admitted with
	 * it at the next tick, not only at the next join. */
	igmp_db_init(&db);
	parse("snooping=1\nallow=239.9.0.0-239.9.255.255\ngrant=239.5.5.5 a=0 u=0 d=1\n", &p);
	igmp_db_set_policy(&db, &p, ch, IGMP_MAX_GROUPS);
	rx = mk(IGMP_V2_REPORT, 1, G(239, 5, 5, 5));
	igmp_db_rx(&db, &rx, 100, 0, ch, 8);
	ok(igmp_db_count(&db) == 1, "a group admitted by an allowed preview row is held");
	n = igmp_db_tick(&db, 130, ch, 8);
	ok(n == 0 && igmp_db_count(&db) == 1, "within its minute it stays");
	n = igmp_db_tick(&db, 161, ch, 8);
	ok(n == 1 && ch[0].kind == IGMP_CHANGE_DEL && igmp_db_count(&db) == 0,
	   "past its minute the tick removes it");
}

static void test_leave(void)
{
	static struct igmp_db db;
	struct igmp_policy p;
	struct igmp_change ch[8];
	struct igmp_rx rx;
	int n;

	/* Without immediate leave: the last-member time, from the profile. */
	igmp_db_init(&db);
	parse("snooping=1\nrobustness=3\nlast_member_query=2\n", &p);
	igmp_db_set_policy(&db, &p, ch, 8);
	rx = mk(IGMP_V2_REPORT, 1, G(239, 1, 1, 1));
	igmp_db_rx(&db, &rx, 100, 0, ch, 8);
	rx = mk(IGMP_V2_LEAVE, 1, G(239, 1, 1, 1));
	n = igmp_db_rx(&db, &rx, 200, 0, ch, 8);
	ok(n == 0 && igmp_db_count(&db) == 1, "a leave without immediate leave keeps the group for now");
	n = igmp_db_tick(&db, 200 + 6 - 1, ch, 8);
	ok(n == 0, "one second before robustness * last member interval it is still there");
	n = igmp_db_tick(&db, 200 + 6, ch, 8);
	ok(n == 1 && ch[0].kind == IGMP_CHANGE_DEL, "and gone on the deadline");

	/* A report in the window keeps it: the answer to the OLT's query. */
	rx = mk(IGMP_V2_REPORT, 1, G(239, 1, 1, 1));
	igmp_db_rx(&db, &rx, 300, 0, ch, 8);
	rx = mk(IGMP_V2_LEAVE, 1, G(239, 1, 1, 1));
	igmp_db_rx(&db, &rx, 400, 0, ch, 8);
	rx = mk(IGMP_V2_REPORT, 1, G(239, 1, 1, 1));
	igmp_db_rx(&db, &rx, 402, 0, ch, 8);
	n = igmp_db_tick(&db, 410, ch, 8);
	ok(n == 0 && igmp_db_count(&db) == 1, "a report after the leave holds the membership");

	/* Immediate leave: at once, and only that port. */
	igmp_db_init(&db);
	parse("snooping=1\nimmediate_leave=1\n", &p);
	igmp_db_set_policy(&db, &p, ch, 8);
	rx = mk(IGMP_V2_REPORT, 1, G(239, 1, 1, 1));
	igmp_db_rx(&db, &rx, 100, 0, ch, 8);
	rx = mk(IGMP_V2_REPORT, 3, G(239, 1, 1, 1));
	igmp_db_rx(&db, &rx, 100, 0, ch, 8);
	rx = mk(IGMP_V2_LEAVE, 1, G(239, 1, 1, 1));
	n = igmp_db_rx(&db, &rx, 101, 0, ch, 8);
	ok(n == 1 && ch[0].kind == IGMP_CHANGE_SET && ch[0].ports == IGMP_PORTBIT(3),
	   "immediate leave takes that port out now, the other stays");
	rx = mk(IGMP_V2_LEAVE, 3, G(239, 1, 1, 1));
	n = igmp_db_rx(&db, &rx, 102, 0, ch, 8);
	ok(n == 1 && ch[0].kind == IGMP_CHANGE_DEL && igmp_db_count(&db) == 0,
	   "the last one out removes the group");
}

static void test_static(void)
{
	static struct igmp_db db;
	struct igmp_policy p;
	static struct igmp_change ch[IGMP_MAX_GROUPS];
	struct igmp_rx rx;
	int n;

	igmp_db_init(&db);
	parse("snooping=1\nallow=225.0.0.0-225.0.0.255\nstatic=226.1.1.1-226.1.1.3\n", &p);
	n = igmp_db_set_policy(&db, &p, ch, IGMP_MAX_GROUPS);
	ok(n == 3 && ch[0].kind == IGMP_CHANGE_SET && ch[0].ports == IGMP_PORTBIT(1),
	   "each static group is a row with the UNI as its member");
	ok(igmp_db_count(&db) == 3 && igmp_db_dynamic_count(&db) == 0 && !db.static_overflow,
	   "three live, none of them counted against the group limit");
	n = igmp_db_tick(&db, 100 + 100000, ch, IGMP_MAX_GROUPS);
	ok(n == 0 && igmp_db_count(&db) == 3, "a static group never expires");
	rx = mk(IGMP_V2_LEAVE, 1, G(226, 1, 1, 2));
	n = igmp_db_rx(&db, &rx, 100, 0, ch, 8);
	igmp_db_tick(&db, 101 + 100, ch, 8);
	ok(igmp_db_count(&db) == 3, "a leave does not take it away");

	/* Setting the same policy again changes nothing. */
	n = igmp_db_set_policy(&db, &p, ch, IGMP_MAX_GROUPS);
	ok(n == 0, "the same policy again emits nothing");

	/* A wider range than one row a group can name: not enforced, said so. */
	parse("snooping=1\nstatic=226.1.1.0-226.1.1.255\n", &p);
	n = igmp_db_set_policy(&db, &p, ch, IGMP_MAX_GROUPS);
	ok(db.static_overflow, "a static range of 256 groups is too wide to name");
	n = igmp_db_tick(&db, 301, ch, IGMP_MAX_GROUPS);
	ok(igmp_db_count(&db) == 0, "and the groups of the old list are gone");

	/* More static groups than the table holds: the ones that did not fit
	 * are no rows, so the PON drop stays off, as for a range too wide. */
	{
		static char txt[512];
		static const char head[] = "snooping=1\n";
		static const char tmpl[] = "static=226.2.N.1-226.2.N.16\n";
		uint32_t at = 0;

		for (uint32_t i = 0; head[i]; i++)
			txt[at++] = head[i];
		for (char r = '1'; r <= '9'; r++)
			for (uint32_t i = 0; tmpl[i]; i++)
				txt[at++] = tmpl[i] == 'N' ? r : tmpl[i];
		txt[at] = 0;
		parse(txt, &p);
		n = igmp_db_set_policy(&db, &p, ch, IGMP_MAX_GROUPS);
		ok(igmp_db_count(&db) == IGMP_MAX_GROUPS && db.static_overflow,
		   "144 static groups in a table of 128: overflow");
		ok((igmp_policy_lease(&p, db.static_overflow, 200, 100, 1) &
		    ODI_SW_MC_SNOOP_PON_DROP) == 0, "so the PON drop stays off");
		parse("snooping=1\nstatic=226.2.1.1-226.2.1.16\n", &p);
		igmp_db_set_policy(&db, &p, ch, IGMP_MAX_GROUPS);
		ok(!db.static_overflow, "a list that fits clears it again");
	}

	/* A static group let go of is held by its joins, and only by them. */
	igmp_db_init(&db);
	parse("snooping=1\nstatic=226.1.1.1-226.1.1.2\n", &p);
	igmp_db_set_policy(&db, &p, ch, IGMP_MAX_GROUPS);
	rx = mk(IGMP_V2_REPORT, 1, G(226, 1, 1, 1));
	igmp_db_rx(&db, &rx, 500, 0, ch, 8);
	parse("snooping=1\n", &p);
	igmp_db_set_policy(&db, &p, ch, IGMP_MAX_GROUPS);
	n = igmp_db_tick(&db, 501, ch, IGMP_MAX_GROUPS);
	ok(n == 1 && ch[0].kind == IGMP_CHANGE_DEL && ch[0].group == G(226, 1, 1, 2) &&
	   igmp_db_count(&db) == 1,
	   "a delisted static group nobody joined lapses at once; the joined one stays");
	n = igmp_db_tick(&db, 500 + IGMP_MEMBERSHIP_TTL - 1, ch, IGMP_MAX_GROUPS);
	ok(n == 0, "the joined one keeps its own deadline, not the delisting time");
	n = igmp_db_tick(&db, 500 + IGMP_MEMBERSHIP_TTL, ch, IGMP_MAX_GROUPS);
	ok(n == 1 && igmp_db_count(&db) == 0, "and lapses on it");

	/* A link-local group is never restricted, so never held. */
	parse("snooping=1\nstatic=224.0.0.1-224.0.0.2\n", &p);
	n = igmp_db_set_policy(&db, &p, ch, IGMP_MAX_GROUPS);
	ok(n == 0 && igmp_db_count(&db) == 0, "224.0.0.x is flooded, not given a row");
}

static int starts(const char *buf, uint32_t n, const char *prefix)
{
	for (uint32_t i = 0; prefix[i]; i++)
		if (i >= n || buf[i] != prefix[i])
			return 0;
	return 1;
}

static void test_lease(void)
{
	struct igmp_policy p;

	parse("snooping=0\n", &p);
	ok(igmp_policy_lease(&p, 0, 1000, 0, 1) == 0, "not snooping: no lease");
	parse("snooping=1\n", &p);
	ok(igmp_policy_lease(&p, 0, 1000, 1260, 1) == ODI_SW_MC_SNOOP_COPY,
	   "snooping, still learning: the copy alone, the PON keeps flooding");
	ok(igmp_policy_lease(&p, 0, 1259, 1260, 1) == ODI_SW_MC_SNOOP_COPY, "one second before the end of learning");
	ok(igmp_policy_lease(&p, 0, 1260, 1260, 1) == (ODI_SW_MC_SNOOP_COPY | ODI_SW_MC_SNOOP_PON_DROP),
	   "at the end of learning: the copy and the drop");
	ok(igmp_policy_lease(&p, 1, 5000, 1260, 1) == ODI_SW_MC_SNOOP_COPY,
	   "a static range too wide to name: the drop stays off");
	parse("snooping=1\nallow_overflow=1\n", &p);
	ok(igmp_policy_lease(&p, 0, 5000, 1260, 1) == ODI_SW_MC_SNOOP_COPY,
	   "lists longer than fit: the drop stays off, their static groups could not be named");
	parse("snooping=1\n", &p);
	ok(igmp_policy_lease(&p, 0, 5000, 1260, 0) == ODI_SW_MC_SNOOP_COPY,
	   "drop not opted in: the copy alone, long after learning");
	ok(igmp_policy_lease(&p, 0, 1000, 1260, 0) == ODI_SW_MC_SNOOP_COPY,
	   "drop not opted in, still learning: the copy alone");
	/* The second counter wraps between the start of learning and the end of
	 * it: the deadline is 0x10 and now is 0xfffffff0. */
	ok(igmp_policy_lease(&p, 0, 0xfffffff0u, 0x10u, 1) == ODI_SW_MC_SNOOP_COPY,
	   "before a deadline that lies past the wrap: still learning");
	ok(igmp_policy_lease(&p, 0, 0x10u, 0x10u, 1) == (ODI_SW_MC_SNOOP_COPY | ODI_SW_MC_SNOOP_PON_DROP),
	   "and on it, after the wrap: the drop");
}

/* When the reports are taken (ODI_SW_MC_SNOOP_TRAP) and igmpd sends them up:
 * only for what the switch cannot do on its own (uplink.h). */
static void test_take(void)
{
	struct igmp_policy p;

	parse("snooping=1\n", &p);
	ok(!igmp_policy_takes(&p) && igmp_policy_lease(&p, 0, 5000, 1260, 1) ==
	   (ODI_SW_MC_SNOOP_COPY | ODI_SW_MC_SNOOP_PON_DROP),
	   "no tag, no rate, no lists: a copy, as before");
	parse("snooping=1\nus_tag_control=0\nus_tci=420\nus_rate=0\nunauthorized_join=0\n", &p);
	ok(!igmp_policy_takes(&p) && p.us_tci == 420,
	   "tag control 0 and rate 0, written out: a copy (the TCI alone asks nothing)");
	parse("snooping=1\nus_tag_control=1\nus_tci=41380\n", &p);
	ok(igmp_policy_takes(&p) && p.us_tag_control == 1 && p.us_tci == 41380,
	   "tag control 1: taken");
	ok(igmp_policy_lease(&p, 0, 1000, 1260, 1) == (ODI_SW_MC_SNOOP_COPY | ODI_SW_MC_SNOOP_TRAP),
	   "taken from the start, while still learning");
	ok(igmp_policy_lease(&p, 0, 5000, 1260, 1) ==
	   (ODI_SW_MC_SNOOP_COPY | ODI_SW_MC_SNOOP_TRAP | ODI_SW_MC_SNOOP_PON_DROP),
	   "and with the drop once learning is over");
	ok(igmp_policy_lease(&p, 0, 5000, 1260, 0) == (ODI_SW_MC_SNOOP_COPY | ODI_SW_MC_SNOOP_TRAP),
	   "the drop is still its own opt-in");
	parse("snooping=1\nus_tag_control=2\n", &p);
	ok(igmp_policy_takes(&p), "tag control 2: taken");
	parse("snooping=1\nus_tag_control=3\n", &p);
	ok(igmp_policy_takes(&p), "tag control 3: taken");
	parse("snooping=1\nus_tag_control=7\n", &p);
	ok(!igmp_policy_takes(&p), "a tag control G.988 does not define: left a copy");
	parse("snooping=1\nus_rate=2\n", &p);
	ok(igmp_policy_takes(&p), "a rate: taken");
	parse("snooping=1\nallow=225.0.0.0-225.255.255.255\n", &p);
	ok(igmp_policy_takes(&p), "lists, unauthorized joins discarded (the default): taken");
	parse("snooping=1\nallow=225.0.0.0-225.255.255.255\nunauthorized_join=1\n", &p);
	ok(!igmp_policy_takes(&p), "lists, unauthorized joins forwarded: a copy");
	parse("snooping=1\nallow=225.0.0.0-225.255.255.255\nallow_overflow=1\n", &p);
	ok(!igmp_policy_takes(&p), "lists not enforced (too many): a copy");
	parse("snooping=0\nus_tag_control=1\nus_rate=5\n", &p);
	ok(!igmp_policy_takes(&p) && igmp_policy_lease(&p, 0, 5000, 1260, 1) == 0,
	   "not snooping: nothing taken, no lease");
}

static void test_state(void)
{
	static struct igmp_db db;
	struct igmp_policy p;
	static struct igmp_change ch[IGMP_MAX_GROUPS];
	static char buf[IGMP_STATE_MAX];
	struct igmp_rx rx;
	uint32_t n;
	static const char want[] =
		"joins=2\ndenied=1\ngroups=2\nrefused_limit=1\ngroup=239.1.1.1\ngroup=239.1.1.2\n"
		"refused=limit 239.1.1.3 vid=0 at=100 n=1\n";

	igmp_db_init(&db);
	parse("snooping=1\nmax_groups=2\nallow=239.0.0.0-239.255.255.255\nstatic=226.1.1.1-226.1.1.1\n", &p);
	igmp_db_set_policy(&db, &p, ch, IGMP_MAX_GROUPS);
	rx = mk(IGMP_V2_REPORT, 1, G(239, 1, 1, 1));
	igmp_db_rx(&db, &rx, 100, 0, ch, 8);
	rx = mk(IGMP_V2_REPORT, 1, G(239, 1, 1, 2));
	igmp_db_rx(&db, &rx, 100, 0, ch, 8);
	rx = mk(IGMP_V2_REPORT, 1, G(239, 1, 1, 3));
	igmp_db_rx(&db, &rx, 100, 0, ch, 8);
	n = igmp_state_format(&db, buf, sizeof buf);
	ok(n == sizeof want - 1 && starts(buf, n, want), "the state file: counters, then the joined groups");
	ok(igmp_state_format(&db, buf, 10) == 0, "a buffer too small is reported, not truncated");

	/* The reader: what was written comes back, and a file cut off at any
	 * byte gives the complete lines before the cut and nothing from the
	 * last, partial one. */
	{
		static struct igmp_state_view v;
		static const char odd[] = "joins=7\nfuture=1\nrefused=bogus 1.2.3.4 vid=0 at=1 n=1\n"
				    "refused=acl 239.1.1.1 vid=99999 at=1 n=1\ngroup=300.1.1.1\n"
				    "denied=x\ngroups=3\n";
		uint32_t cut;

		ok(igmp_state_parse(buf, n, &v) == 7 && v.joins == 2 && v.denied == 1 &&
		   v.groups == 2 && v.refused[IGMP_REFUSE_LIMIT] == 1 && v.ngroup == 2 &&
		   v.group[1] == G(239, 1, 1, 2) && v.nrefusal == 1 &&
		   v.ref[0].reason == IGMP_REFUSE_LIMIT && v.ref[0].group == G(239, 1, 1, 3) &&
		   v.ref[0].at == 100 && v.ref[0].count == 1,
		   "the reader gives back what the writer wrote");
		for (cut = 0; cut < n; cut++) {
			int lines = 0;

			for (uint32_t i = 0; i < cut; i++)
				if (buf[i] == '\n')
					lines++;
			if (igmp_state_parse(buf, cut, &v) != lines)
				break;
		}
		ok(cut == n, "cut anywhere, the reader takes the whole lines and drops the partial one");
		ok(igmp_state_parse(odd, sizeof odd - 1, &v) == 2 &&
		   v.joins == 7 && v.groups == 3 && v.nrefusal == 0 && v.ngroup == 0,
		   "unknown keys and malformed lines are skipped, not trusted");
	}
}


/* The rows' own fields, the allowed preview table, the version and the
 * querier: what omcid writes (respond/mcast.c), read back. */
static void test_rules(void)
{
	struct igmp_policy p;
	struct igmp_join j;
	const struct igmp_range *row;
	static const uint8_t s1[4] = { 10, 0, 0, 5 }, s2[4] = { 10, 0, 0, 9 };

	parse("snooping=1\nigmp_version=2\nquerier=10.1.2.3\n"
	      "allow=225.0.0.0-225.255.255.255 v=100 s=10.0.0.5 g=4000 b=125000 p=30,60,3,24\n"
	      "allow=226.0.0.0-226.255.255.255\n"
	      "static=227.1.1.1-227.1.1.1 v=5\n"
	      "grant=239.5.5.5 s=10.0.0.1 a=100 u=0 d=90\n"
	      "grant=239.6.6.6 a=0 u=20\n", &p);
	ok(p.igmp_version == 2 && p.querier == G(10, 1, 2, 3), "the IGMP version and the querier are stored");
	ok(p.nallow == 2 && p.allow[0].vid == 100 && p.allow[0].src == G(10, 0, 0, 5) &&
	   p.allow[0].gem == 4000 && p.allow[0].imputed_bw == 125000 &&
	   p.allow[0].pv_len == 30 && p.allow[0].pv_repeat == 60 &&
	   p.allow[0].pv_count == 3 && p.allow[0].pv_reset == 24,
	   "a row's VLAN, source, GEM port, imputed bandwidth and preview fields are read");
	ok(p.allow[1].vid == 0 && p.allow[1].src == 0 && p.allow[1].gem == 0 &&
	   p.allow[1].imputed_bw == 0 && p.allow[1].pv_len == 0,
	   "a bare row leaves every one of them at the wildcard");
	ok(p.nstatic == 1 && p.stat[0].vid == 5, "a static row is read too");
	ok(p.ngrant == 2 && p.grant[0].group == G(239, 5, 5, 5) && p.grant[0].src == G(10, 0, 0, 1) &&
	   p.grant[0].ani == 100 && p.grant[0].uni == 0 && p.grant[0].minutes == 90 &&
	   p.grant[1].uni == 20 && p.grant[1].minutes == 0, "the allowed preview rows are read");

	parse("snooping=1\nallow=225.0.0.0-225.255.255.255 v=0 v=99999 s=nonsense p=1,2,3 x=4 q\n", &p);
	ok(p.nallow == 1 && p.allow[0].vid == 0 && p.allow[0].src == 0 && p.allow[0].pv_len == 0,
	   "a token that is malformed, out of range or unknown leaves its field a wildcard");
	parse("snooping=1\nallow=225.0.0.0-225.255.255.255 p=30,60,3,24 v=7\n", &p);
	ok(p.allow[0].vid == 7 && p.allow[0].pv_len == 30, "the tokens come in any order");

	/* The decision. */
	parse("snooping=1\n"
	      "allow=225.1.0.0-225.1.255.255 v=100\n"
	      "allow=225.2.0.0-225.2.255.255 v=200\n"
	      "allow=225.3.0.0-225.3.255.255\n"
	      "allow=232.0.0.0-232.0.255.255 s=10.0.0.5\n"
	      "allow=239.9.0.0-239.9.255.255 p=30,60,2,0\n"
	      "static=226.1.1.1-226.1.1.1 v=300\n", &p);
	for (unsigned i = 0; i < sizeof j; i++)
		((uint8_t *)&j)[i] = 0;
	j.group = G(225, 1, 1, 1);
	j.uni_vid = 0;
	j.ani_known = 1;
	j.ani_vid = 100;
	ok(igmp_policy_join(&p, &j, &row) == IGMP_JOIN_FULL, "VLAN 100, the row for VLAN 100: in");
	j.group = G(225, 2, 1, 1);
	ok(igmp_policy_join(&p, &j, &row) == IGMP_JOIN_DENY,
	   "VLAN 100, the row for VLAN 200 (a VLAN some row names): out");
	j.ani_vid = 200;
	ok(igmp_policy_join(&p, &j, &row) == IGMP_JOIN_FULL, "VLAN 200, the row for VLAN 200: in");
	j.ani_vid = 420;
	ok(igmp_policy_join(&p, &j, &row) == IGMP_JOIN_FULL,
	   "a VLAN no row names: the ranges alone decide");
	/* A priority only TCI is VID 0; the row with no VLAN stores 0 too. */
	j.ani_vid = 0;
	j.group = G(225, 1, 1, 1);
	ok(igmp_policy_join(&p, &j, &row) == IGMP_JOIN_FULL,
	   "VID 0 names no stream VLAN: a row with a VLAN is not skipped");
	j.group = G(225, 2, 1, 1);
	ok(igmp_policy_join(&p, &j, &row) == IGMP_JOIN_FULL,
	   "VID 0: the ranges alone decide, whatever the row's VLAN");
	j.ani_known = 0;
	j.group = G(225, 1, 1, 1);
	ok(igmp_policy_join(&p, &j, &row) == IGMP_JOIN_FULL, "a VLAN not known: the ranges alone decide");
	j.ani_known = 1;
	j.ani_vid = 100;
	j.group = G(225, 3, 1, 1);
	ok(igmp_policy_join(&p, &j, &row) == IGMP_JOIN_FULL, "a row naming no VLAN takes any");
	j.group = G(226, 1, 1, 1);
	ok(igmp_policy_join(&p, &j, &row) == IGMP_JOIN_FULL,
	   "a static group goes in whatever the row's VLAN says");
	j.group = G(239, 1, 1, 1);
	ok(igmp_policy_join(&p, &j, &row) == IGMP_JOIN_DENY, "a group in no row: out");

	j.ani_known = 0;
	j.group = G(232, 0, 1, 1);
	ok(igmp_policy_join(&p, &j, &row) == IGMP_JOIN_FULL, "a v2 join (no sources) of a source row: in");
	j.has_src = 1;
	j.srcs = s1;
	j.nsrc = 1;
	ok(igmp_policy_join(&p, &j, &row) == IGMP_JOIN_FULL, "INCLUDE the row's source: in");
	j.srcs = s2;
	ok(igmp_policy_join(&p, &j, &row) == IGMP_JOIN_DENY, "INCLUDE another source: out");
	j.exclude = 1;
	ok(igmp_policy_join(&p, &j, &row) == IGMP_JOIN_FULL, "EXCLUDE another source: in");
	j.srcs = s1;
	ok(igmp_policy_join(&p, &j, &row) == IGMP_JOIN_DENY, "EXCLUDE the row's source: out");
	j.has_src = j.exclude = 0;
	j.group = G(239, 9, 1, 1);
	ok(igmp_policy_join(&p, &j, &row) == IGMP_JOIN_PREVIEW && row && row->pv_len == 30,
	   "a row with a preview length: a preview, with the row");
	igmp_policy_defaults(&p);
	parse("snooping=1\n", &p);
	j.group = G(239, 1, 1, 1);
	ok(igmp_policy_join(&p, &j, &row) == IGMP_JOIN_FULL, "no lists: everything is in");

	/* The tag control says which VLAN a join goes up on. */
	parse("snooping=1\nus_tag_control=1\nus_tci=40996\n", &p);   /* 0xa024: pri 5, VID 36 */
	for (unsigned i = 0; i < sizeof j; i++)
		((uint8_t *)&j)[i] = 0;
	j.uni_vid = 7;
	igmp_policy_ani(&p, &j);
	ok(j.ani_known && j.ani_vid == 36, "tag control 1: the profile's VID, whatever the host sent");
	parse("snooping=1\n", &p);
	igmp_policy_ani(&p, &j);
	ok(j.ani_known && j.ani_vid == 7, "tag control 0, a tagged join: the VID it came with");
	j.uni_vid = 0;
	igmp_policy_ani(&p, &j);
	ok(!j.ani_known, "tag control 0, an untagged join: unknown");

	/* The version. */
	parse("snooping=1\nigmp_version=2\n", &p);
	ok(igmp_policy_version_ok(&p, IGMP_V1_REPORT) && igmp_policy_version_ok(&p, IGMP_V2_REPORT) &&
	   igmp_policy_version_ok(&p, IGMP_V2_LEAVE) && !igmp_policy_version_ok(&p, IGMP_V3_REPORT) &&
	   igmp_policy_version_ok(&p, IGMP_QUERY), "version 2: v1 and v2 messages, not v3");
	parse("snooping=1\nigmp_version=1\n", &p);
	ok(igmp_policy_version_ok(&p, IGMP_V1_REPORT) && !igmp_policy_version_ok(&p, IGMP_V2_REPORT) &&
	   !igmp_policy_version_ok(&p, IGMP_V2_LEAVE) && !igmp_policy_version_ok(&p, IGMP_V3_REPORT),
	   "version 1: the v1 report only");
	parse("snooping=1\nigmp_version=3\n", &p);
	ok(igmp_policy_version_ok(&p, IGMP_V3_REPORT), "version 3: all");
	parse("snooping=1\nigmp_version=17\n", &p);
	ok(igmp_policy_version_ok(&p, IGMP_V3_REPORT), "an MLD version says nothing of IGMP: all");
	parse("snooping=1\n", &p);
	ok(igmp_policy_version_ok(&p, IGMP_V3_REPORT), "no version: all");
	parse("snooping=0\nigmp_version=2\n", &p);
	ok(igmp_policy_version_ok(&p, IGMP_V3_REPORT), "not snooping: all");
}

int main(void)
{
	test_lease();
	test_take();
	test_state();
	test_parse();
	test_acl();
	test_limits();
	test_leave();
	test_static();
	test_rules();
	out_fmt("\n%s\n", failures ? "FAILURES" : "all ok");
	out_flush();
	return failures ? 1 : 0;
}

/* SPDX-FileCopyrightText: 2026 Andre Ziviani */
/* SPDX-License-Identifier: GPL-2.0-or-later */

/* igmpd: IGMP snooping for the one UNI.
 *
 * What it does, when the OLT asks for snooping (omcid writes the profile to
 * /var/run/odi-mcast.conf, policy.h): take the switch's snooping lease
 * (a copy of the host port's IGMP to the CPU, switch_opt.h), keep the group
 * state those reports imply, and program one static L2 multicast row a
 * group, the host and the PON as members. With -d, once every group the host
 * already watches has had a chance to report again (one membership interval),
 * it also turns on the PON's drop of IPv4 multicast no row names, so a group
 * nobody on the UNI joined stays off the UNI link. Without -d the PON keeps
 * flooding.
 *
 * When the profile asks for what the switch cannot do on its own (an
 * upstream IGMP tag, a rate, the discard of joins outside its lists), the
 * copy becomes a take: the switch hands the report to the CPU and forwards
 * nothing, and this daemon sends each message up itself, tagged as the
 * profile says, or withholds it (uplink.h).
 *
 * What it never does: receive a frame from the fibre. The copy is made only
 * for frames entering the UNI port, the OLT's queries are not copied and not
 * needed (the host answers them by itself, the PON is a member of every
 * row, and the answers are the reports this daemon sees). The one thing it
 * transmits is the host's own report, taken, toward the OLT.
 *
 * The lease is the descriptor of /dev/odi_sw this process holds: if the
 * daemon dies, the switch goes back to flooding and the rows it wrote are
 * deleted, which is what an image without snooping does.
 *
 * With -6 it does the same for the host's MLD (IPv6, mld.h): the switch
 * copies (or takes) it too, IPv6 groups get rows keyed on 33:33 MACs, and
 * with -d the PON also drops IPv6 multicast no row names, the link-scope
 * and solicited-node groups excepted. Without -6 nothing of it runs and an
 * MLD frame is described and dropped as before.
 *
 * The programming is OFF unless -w is given: with it off the daemon prints
 * every row it would write and holds no lease, so a policy can be watched
 * before it is trusted. -j and -l drive the row path by hand.
 */
#include "sys.h"
#include "io.h"
#include "igmpd.h"
#include "group.h"
#include "program.h"
#include "rows.h"
#include "entry.h"
#include "policy.h"
#include "state.h"
#include "status.h"
#include "replay.h"
#include "uplink.h"
#include "meter.h"
#include "mld.h"
#include "../omci/nl.h"
#include "../omci/redirect_guard.h"

/* The receive timeout is also the tick: nothing else moves time forward, and
 * every expiry in group.c is in whole seconds. */
#define RCV_TIMEOUT_US  1000000u
/* Changes one frame, one tick or one policy can make. A v3 report of the
 * largest size the redirect carries holds about 190 records and each can
 * change a group; a tick can lapse every group and move the router port; a
 * policy can set a fixed group and remove a joined one. */
#define MAX_CHANGES     (2 * IGMP_MAX_GROUPS + 4)

static void out_mac(const uint8_t *m)
{
	for (int i = 0; i < 6; i++) {
		if (i)
			out_char(':');
		out_hex(m[i], 2);
	}
}

static void out_ip(uint32_t a)
{
	out_udec((a >> 24) & 0xff);
	out_char('.');
	out_udec((a >> 16) & 0xff);
	out_char('.');
	out_udec((a >> 8) & 0xff);
	out_char('.');
	out_udec(a & 0xff);
}

static void describe(const struct igmp_rx *rx, enum igmp_parse_rc rc)
{
	/* Too short for an Ethernet header: igmp_parse set no addresses, and
	 * not the port either, so there is nothing to print but the reason. */
	if (!rx->eth) {
		out_fmt("short redirect  DROP: %s\n", igmp_parse_str(rc));
		return;
	}
	out_fmt("port %d  ", rx->port);
	if (rx->tagged)
		out_fmt("vlan %d  ", rx->vid);
	else
		out("untagged  ");

	out_mac(rx->src);
	out(" -> ");
	out_mac(rx->dst);

	if (rc != IGMP_OK) {
		out_fmt("  DROP: %s\n", igmp_parse_str(rc));
		return;
	}

	out_fmt("  %s", igmp_type_str(rx->type));
	if (rx->type == IGMP_V3_REPORT) {
		out_fmt(" (%d records)", rx->nrec);
	} else {
		out("  group ");
		out_ip(rx->group);
	}
	out("  src ");
	out_ip(rx->sip);
	/* Both belong in the line rather than in a check: a report with ttl 255
	 * or without the router alert is still a report, and a snooper that
	 * refuses it stops forwarding traffic somebody asked for. Worth seeing,
	 * not worth dropping. */
	if (rx->ttl != 1)
		out_fmt("  ttl %d", rx->ttl);
	if (!rx->router_alert)
		out("  no-alert");
	out_char('\n');
}

/* The PON is a member of every row: the OLT's side is where the querier and
 * the multicast source are, so a report the host sends to a group has to
 * reach it, and without the PON in the row it goes nowhere but back.
 * Hardware port 2. */
#define PON_PORTBIT     0x4u

/* The switch holds the lease only while it is taken: rows written without
 * it would not be taken back when this process dies. */
static uint32_t lease;

/* Set when a row write or delete failed (the table engine busy, a full
 * bucket): the table and the switch no longer agree, and with the PON's drop
 * on a group whose row never went in is a stream that never arrives. The
 * rows are written again from the table, a few seconds on. */
static int rows_dirty;
static uint32_t resync_at;

static struct igmp_rows rows;
static uint32_t rows_wanted(void *ctx, const uint8_t *mac);

static int row_set(const struct igmp_db *db, uint16_t vid, uint32_t group)
{
	/* One hardware row per MAC, not per group: groups that alias, or the
	 * same group on two VLANs, share it. The row carries the union of
	 * their members, and goes only when nothing is left on it. The db is
	 * already in its final state for this batch, so the union is the same
	 * whichever change of the batch is applied first. */
	uint32_t u = igmp_db_mac_ports(db, group);

	uint8_t mac[6];

	igmp_group_mac(mac, group);
	return igmp_rows_write(&rows, vid, mac, u ? u | PON_PORTBIT : 0);
}

/* Every live group, written again: after the lease is taken, since rows
 * written before it are not the lease's to delete, and after a failed
 * write. */
static void resync6(void);

static void resync(const struct igmp_db *db)
{
	if (igmp_rows_retry(&rows, rows_wanted, (void *)db))
		rows_dirty = 1;
	for (int i = 0; i < IGMP_MAX_GROUPS; i++)
		if (db->g[i].in_use && row_set(db, db->g[i].vid, db->g[i].group))
			rows_dirty = 1;
	resync6();
}

/* Apply what changed. A count past cap is never read: resync reconciles
 * tracked MACs against current membership, then writes every live group. */
static void apply(const struct igmp_db *db, const struct igmp_change *ch,
		  int n, int cap)
{
	if (n > cap) {
		out_fmt("  %d changes, only %d recorded: writing every group again\n", n, cap);
		if (lease || !igmp_hw_enabled())
			resync(db);
		return;
	}
	for (int i = 0; i < n; i++) {
		switch (ch[i].kind) {
		case IGMP_CHANGE_ROUTER:
			/* Recorded, not programmed: the PON is already a member
			 * of every row, which is where the router is. A query
			 * that came in on the UNI port (a router behind the
			 * stick) would show up here, and its port is a member
			 * of the groups it joined like any other. */
			out_fmt("  router ports -> 0x%x\n", ch[i].ports);
			break;
		default:
			if ((lease || !igmp_hw_enabled()) &&
			    row_set(db, ch[i].vid, ch[i].group))
				rows_dirty = 1;
			break;
		}
	}
}

/* Replay (replay.c): the transcript drives the clock and the policy, and
 * nothing here touches the device. Both are plain variables rather than hooks
 * in the callers, so the decision code below is the daemon's own, unchanged. */
static int replaying;
static uint32_t replay_now;
static const char *replay_pol;
static uint32_t replay_pol_len;

/* Monotonic seconds. A failure here is not fatal: time stops advancing, which
 * freezes every expiry, and a snooper that forgets nothing over-forwards. That
 * is the safe direction, and the message says it happened. */
static uint32_t now_seconds(int *warned)
{
	long sec = 0, nsec = 0;

	if (replaying)
		return replay_now;

	if (sys_clock_gettime(CLOCK_MONOTONIC, &sec, &nsec) != 0) {
		if (!*warned) {
			out("clock_gettime failed: nothing will expire\n");
			*warned = 1;
		}
		return 0;
	}
	return (uint32_t)sec;
}

/* ---- the log budget ---------------------------------------------------- */

/* The daemon's lines go to the services log on /var, a 6 MB tmpfs the
 * trimmer looks at once a minute, and a host on the LAN decides how many
 * come a second: a report with a bad checksum is a line a frame, a v3 report
 * that joins 128 groups and one that leaves them are 256 rows and about
 * 13 KB. So the daemon says at most LOG_BUDGET bytes a second and, once the
 * second is over, how much it held back. 4096 a second keeps a minute below
 * the trimmer's LOG_MAX (rcs-lib.sh). Only the log is limited: the frames,
 * the rows, the state file and igmpd -s are not, and -r and the one-shot
 * forms never install it. */
#define LOG_BUDGET      4096u

static uint32_t log_now, log_sec, log_used, log_held;

/* Whether n more bytes may go out this second; what may not is counted. */
static int log_admit(uint32_t n)
{
	if (log_used + n > LOG_BUDGET) {
		log_held += n;
		return 0;
	}
	log_used += n;
	return 1;
}

static void log_write(const char *s, uint32_t n)
{
	while (n) {
		long w = sys_write(STDOUT_FILENO, s, n);

		if (w <= 0)
			return;    /* as io.c: nothing to recover to */
		s += w;
		n -= (uint32_t)w;
	}
}

/* A new second: the budget starts again, after a line on what the last one
 * held back, which is charged to the new one: the bound is 4096 bytes a
 * second, the summary included. Formatted here, not with out_fmt: this runs
 * inside a flush. */
static void log_roll(void)
{
	static const char head[] = "log limited: ", tail[] = " bytes not shown\n";
	char line[sizeof head + 10 + sizeof tail];
	char digits[10];
	uint32_t n = 0, d = 0, v = log_held;

	if (log_now == log_sec)
		return;
	log_sec = log_now;
	log_used = 0;
	if (!log_held)
		return;
	log_held = 0;
	do {
		digits[d++] = (char)('0' + v % 10);
		v /= 10;
	} while (v);
	for (uint32_t i = 0; head[i]; i++)
		line[n++] = head[i];
	while (d)
		line[n++] = digits[--d];
	for (uint32_t i = 0; tail[i]; i++)
		line[n++] = tail[i];
	log_used = n;
	log_write(line, n);
}

static void log_sink(const char *s, int n)
{
	log_roll();
	if (n > 0 && log_admit((uint32_t)n))
		log_write(s, (uint32_t)n);
}

static void usage(void)
{
	out("usage: igmpd [-w] [-d] [-6] [-f] [-n COUNT]\n"
	    "       igmpd [-6] -r FILE\n"
	    "       igmpd -s [STATE [POLICY [STATE6]]]\n"
	    "       igmpd [-w] -j GROUP -p PORTS [-v VID]\n"
	    "       igmpd [-w] -l GROUP [-v VID]\n"
	    "  Registers for packet-redirect uid 4, describes every IGMP control\n"
	    "  frame the switch traps to the CPU, and keeps the group state.\n"
	    "  -w         WRITE the entries to the switch (svc-igmpd.sh passes it).\n"
	    "             Off by default: the daemon then prints what it would do,\n"
	    "             since a wrong multicast entry misforwards rather than failing.\n"
	    "  -d         also drop IPv4 multicast no row names on the PON side,\n"
	    "             after one membership interval. Off by default: it is the\n"
	    "             one part that can cut a stream\n"
	    "  -6         MLD (IPv6) as well: the host's MLD copied or taken like\n"
	    "             its IGMP, IPv6 groups kept and programmed, and with -d\n"
	    "             IPv6 multicast no row names dropped too (never ff02::/16\n"
	    "             or a solicited-node group). Off by default\n"
	    "  -n COUNT   stop after COUNT frames (0, the default, is forever)\n"
	    "  -f         start even if a live process holds uid 4\n"
	    "  -j GROUP   one-shot: program GROUP (a.b.c.d) with member PORTS\n"
	    "             (-p, hardware port bits: 0x1 the UNI) and exit; the\n"
	    "             same switch path the daemon uses, no uid 4, no state\n"
	    "  -l GROUP   one-shot: remove GROUP from the switch and exit\n"
	    "  -v VID     the VID the one-shot names (default 0); printed only:\n"
	    "             the entry is keyed on filtering id 0 (SVL)\n"
	    "  -r FILE    replay a transcript of timestamped events (- is stdin) through\n"
	    "             the same decision code and print what it decides; touches\n"
	    "             neither /dev/odi_sw nor uid 4 (format: replay.c)\n"
	    "  -s         print the policy in force, the groups held and the last\n"
	    "             refused joins, IPv6 too, from the daemon's files (or the\n"
	    "             ones named), and exit; touches neither the switch nor uid 4\n"
	    "  -h         this text; registers nothing\n");
}

/* The one-shot join or leave: the daemon own switch path, driven by hand, so
 * a trial can check an entry lands in the table (diag l2-table get all)
 * without an IGMP frame ever reaching the CPU. */
static int one_shot(int join, uint32_t group, uint32_t ports, uint32_t vid)
{
	int rc;

	if ((group >> 28) != 0xe) {
		out("not an IPv4 multicast group (224.0.0.0/4)\n");
		return 2;
	}
	igmp_hw_probe();
	rc = join ? igmp_hw_group_set((uint16_t)vid, group, ports)
		  : igmp_hw_group_del((uint16_t)vid, group);
	out_flush();
	return rc ? 1 : 0;
}

static int parse_uint(const char *s, uint32_t *out_v)
{
	uint32_t v = 0;
	int n = 0;

	for (; *s; s++, n++) {
		if (*s < '0' || *s > '9')
			return 0;
		v = v * 10 + (uint32_t)(*s - '0');
	}
	*out_v = v;
	return n > 0;
}

/* ---- the policy and the lease ------------------------------------- */

static struct igmp_policy pol;
static char pol_text[IGMP_POLICY_MAX_BYTES];
static uint32_t pol_len;
/* The PON's drop waits until this second: every group the host already
 * watches has to be able to report once before an unregistered one is a
 * group nobody wants. */
static uint32_t learn_until;
/* The second from which a lease change that failed is tried again, and
 * the same for a release that failed: each its own, so a change in its
 * back-off does not hold up a release. */
static uint32_t lease_retry;
static uint32_t release_retry;
/* -d: the PON's drop is wanted at all (IGMP_PON_DROP, svc-igmpd.sh). */
static int pon_drop;
/* -6: MLD as well (MLD_SNOOPING, svc-igmpd.sh), its lists and its table. */
static int mld_on;
static struct mld_policy pol6;
static struct mld_db db6;

/* Reads the policy file into buf. Returns its length, 0 when there is none
 * (omcid has not written it yet, or the MIB was reset and it says no
 * snooping anyway). */
static uint32_t read_policy(char *buf, uint32_t max)
{
	long fd, n;

	if (replaying) {
		n = replay_pol_len < max ? replay_pol_len : max;
		for (long i = 0; i < n; i++)
			buf[i] = replay_pol[i];
		return (uint32_t)n;
	}
	fd = sys_open(IGMP_POLICY_PATH, O_RDONLY);
	if (fd < 0)
		return 0;
	n = sys_read((int)fd, buf, max);
	sys_close((int)fd);
	return n > 0 ? (uint32_t)n : 0;
}

static int same_text(const char *a, uint32_t an, const char *b, uint32_t bn)
{
	if (an != bn)
		return 0;
	for (uint32_t i = 0; i < an; i++)
		if (a[i] != b[i])
			return 0;
	return 1;
}

/* What to hold at this second. With -6 the MLD flags join it, and the IPv6
 * lists can make it a take: there is one take for both, the profile's. */
static uint32_t wanted_lease(const struct igmp_db *db, uint32_t now)
{
	uint32_t l = igmp_policy_lease(&pol, db->static_overflow, now, learn_until, pon_drop);

	if (!mld_on || !l)
		return l;
	l |= mld_policy_lease(&pol, &pol6, db6.static_overflow, now, learn_until, pon_drop);
	if (mld_policy_takes(&pol, &pol6))
		l |= ODI_SW_MC_SNOOP_TRAP;
	return l;
}

/* Bring the lease to `want`. A failure is retried every ten seconds, and
 * says so once per change of mind. A release is not held back by the
 * back-off of a change: the policy says "not snooping" once, and a release
 * skipped then would leave the copy and the PON drop on with nothing left
 * to ask again. A release that fails has a back-off of its own, so it is
 * not asked again, and logged, every second. */
static void settle_lease(struct igmp_db *db, uint32_t want, uint32_t now)
{
	int rc;

	if (want == lease ||
	    (int32_t)(now - (want ? lease_retry : release_retry)) < 0)
		return;
	rc = igmp_hw_snoop(want);
	if (rc) {
		if (want)
			lease_retry = now + 10;
		else
			release_retry = now + 10;
		return;
	}
	if (!want)
		igmp_rows_clear(&rows);
	if (!lease && want)
		resync(db);            /* rows kept while no lease was held */
	lease = want;
}

/* The join and refusal counts the state file last carried: reports that
 * change nothing still count, and the file follows them once a second at
 * most. */
static uint32_t state_joins, state_refusals, state_up, state_bw;

static uint32_t refusal_total(const struct igmp_db *db)
{
	uint32_t t = 0;

	for (uint32_t r = 1; r < IGMP_REFUSE_REASONS; r++)
		t += db->refused[r];
	return t;
}

/* The way-up counts move with every taken message, a refresh included; the
 * file follows them at most once a second, like the joins. */
static uint32_t up_total(const struct igmp_db *db)
{
	return db->up_sent + db->up_withheld + db->up_limited + db->up_unsent;
}

static void write_state(const struct igmp_db *db)
{
	static char buf[IGMP_STATE_MAX];
	uint32_t n = igmp_state_format(db, buf, sizeof buf);
	long fd;

	state_joins = db->joins;
	state_refusals = refusal_total(db);
	state_up = up_total(db);
	state_bw = db->bw_exceeded;
	if (!n || !igmp_hw_enabled())
		return;
	fd = sys_create(IGMP_STATE_TMP_PATH, O_WRONLY | O_CREAT | O_TRUNC, 0644);
	if (fd < 0)
		return;
	if (sys_write((int)fd, buf, n) != (long)n) {
		sys_close((int)fd);
		sys_unlink(IGMP_STATE_TMP_PATH);
		return;
	}
	sys_close((int)fd);
	if (sys_rename(IGMP_STATE_TMP_PATH, IGMP_STATE_PATH) < 0)
		sys_unlink(IGMP_STATE_TMP_PATH);
}

/* ---- MLD (-6): the IPv6 table's rows and its state file ------------- */

/* The IPv6 state file's counts as last written, as for IPv4. */
static uint32_t state6_joins, state6_refusals;

static uint32_t refusal_total6(void)
{
	uint32_t t = 0;

	for (uint32_t r = 1; r < IGMP_REFUSE_REASONS; r++)
		t += db6.refused[r];
	return t;
}

static void write_state6(void)
{
	static char buf[MLD_STATE_MAX];
	uint32_t n;
	long fd;

	if (!mld_on)
		return;
	n = mld_state_format(&db6, buf, sizeof buf);
	state6_joins = db6.joins;
	state6_refusals = refusal_total6();
	if (!n || !igmp_hw_enabled())
		return;
	fd = sys_create(MLD_STATE_TMP_PATH, O_WRONLY | O_CREAT | O_TRUNC, 0644);
	if (fd < 0)
		return;
	if (sys_write((int)fd, buf, n) != (long)n) {
		sys_close((int)fd);
		sys_unlink(MLD_STATE_TMP_PATH);
		return;
	}
	sys_close((int)fd);
	if (sys_rename(MLD_STATE_TMP_PATH, MLD_STATE_PATH) < 0)
		sys_unlink(MLD_STATE_TMP_PATH);
}

/* One row per MAC, the union of every IPv6 group on it (row_set() says
 * why), the PON a member. */
static int row_set6(uint16_t vid, const uint8_t g[16])
{
	uint32_t u = mld_db_mac_ports(&db6, g);
	uint8_t mac[6];

	mld_group_mac(mac, g);
	return igmp_rows_write(&rows, vid, mac, u ? u | PON_PORTBIT : 0);
}

/* Retry against current membership, never the ports cached at failure:
 * an aliased group or a rejoin may now own the same hardware MAC. */
static uint32_t rows_wanted(void *ctx, const uint8_t *mac)
{
	const struct igmp_db *db = ctx;
	uint32_t ports = 0;
	uint8_t m[6];

	for (int i = 0; i < IGMP_MAX_GROUPS; i++) {
		if (!db->g[i].in_use)
			continue;
		igmp_group_mac(m, db->g[i].group);
		if (same_text((const char *)m, 6, (const char *)mac, 6))
			ports |= db->g[i].ports;
	}
	for (int i = 0; mld_on && i < MLD_MAX_GROUPS; i++) {
		if (!db6.g[i].in_use)
			continue;
		mld_group_mac(m, db6.g[i].group);
		if (same_text((const char *)m, 6, (const char *)mac, 6))
			ports |= db6.g[i].ports;
	}
	return ports ? ports | PON_PORTBIT : 0;
}

static void resync6(void)
{
	if (!mld_on)
		return;
	for (int i = 0; i < MLD_MAX_GROUPS; i++)
		if (db6.g[i].in_use && row_set6(db6.g[i].vid, db6.g[i].group))
			rows_dirty = 1;
}

/* apply() for the IPv6 table. */
static void apply6(const struct mld_change *ch, int n, int cap)
{
	if (n > cap) {
		rows_dirty = 1; /* reconcile tracked MACs, including vanished groups */
		out_fmt("  %d changes, only %d recorded: writing every IPv6 group again\n", n, cap);
		if (lease || !igmp_hw_enabled())
			resync6();
		return;
	}
	for (int i = 0; i < n; i++) {
		if (ch[i].kind == IGMP_CHANGE_ROUTER) {
			out_fmt("  MLD router ports -> 0x%x\n", ch[i].ports);
			continue;
		}
		if ((lease || !igmp_hw_enabled()) && row_set6(ch[i].vid, ch[i].group))
			rows_dirty = 1;
	}
}

static void out_ip6(const uint8_t a[16])
{
	char t[40];

	mld_format_ipv6(t, a);
	out(t);
}

static void describe6(const struct mld_rx *rx, enum mld_parse_rc rc)
{
	out_fmt("port %d  ", rx->port);
	if (rx->tagged)
		out_fmt("vlan %d  ", rx->vid);
	else
		out("untagged  ");
	out_mac(rx->src);
	out(" -> ");
	out_mac(rx->dst);
	if (rc != MLD_OK) {
		out_fmt("  DROP: %s\n", mld_parse_str(rc));
		return;
	}
	out_fmt("  MLD %s", mld_type_str(rx->type));
	if (rx->type == MLD_V2_REPORT) {
		out_fmt(" (%d records)", rx->nrec);
	} else {
		out("  group ");
		out_ip6(rx->group);
	}
	out("  src ");
	out_ip6(rx->sip);
	if (rx->hop_limit != 1)
		out_fmt("  hop limit %d", rx->hop_limit);
	if (!rx->router_alert)
		out("  no-alert");
	out_char('\n');
}

static void mld_policy_describe(const struct mld_policy *p)
{
	out_fmt("policy6: %d allow + %d static IPv6 ranges%s\n", (long)p->nallow,
		(long)p->nstatic, p->overflow ? " (too many: not enforced)" : "");
}

/* Once a second: has the OLT changed what it asks for, and does the lease
 * match it. */
static void policy_tick(struct igmp_db *db, uint32_t now, int first)
{
	static char tmp[IGMP_POLICY_MAX_BYTES];
	static struct igmp_change ch[MAX_CHANGES];
	static struct mld_change ch6[MAX_CHANGES];
	uint32_t n = read_policy(tmp, sizeof tmp);

	if (first || !same_text(tmp, n, pol_text, pol_len)) {
		struct igmp_policy np;
		int was = pol.snooping, changes;

		for (uint32_t i = 0; i < n; i++)
			pol_text[i] = tmp[i];
		pol_len = n;
		igmp_policy_parse(tmp, n, &np);
		pol = np;
		igmp_policy_describe(&pol);
		if (mld_on) {
			mld_policy_parse(tmp, n, &pol6);
			mld_policy_describe(&pol6);
		}
		if (!pol.snooping) {
			/* Back to flooding. Releasing the lease deletes the rows,
			 * so the table starts again from nothing. */
			settle_lease(db, 0, now);
			igmp_db_init(db);
			igmp_db_set_policy(db, &pol, ch, MAX_CHANGES);
			write_state(db);
			if (mld_on) {
				mld_db_init(&db6);
				mld_db_set_policy(&db6, &pol, &pol6, ch6, MAX_CHANGES);
				write_state6();
			}
			return;
		}
		if (!was)
			learn_until = now + igmp_policy_membership_ttl(&pol);
		/* The lease first: the rows the policy gives rise to (static
		 * groups) are written under it. */
		settle_lease(db, wanted_lease(db, now), now);
		changes = igmp_db_set_policy(db, &pol, ch, MAX_CHANGES);
		apply(db, ch, changes, MAX_CHANGES);
		write_state(db);
		if (mld_on) {
			changes = mld_db_set_policy(&db6, &pol, &pol6, ch6, MAX_CHANGES);
			apply6(ch6, changes, MAX_CHANGES);
			write_state6();
		}
		/* And again, now for this policy: the lease above was worked
		 * out from the static list before it. A static group that
		 * cannot be a row keeps the PON drop off (static_overflow),
		 * and it does from this tick, not the next one. */
		settle_lease(db, wanted_lease(db, now), now);
		return;
	}
	settle_lease(db, pol.snooping ? wanted_lease(db, now) : 0, now);
}

/* ---- the metering of the groups (meter.h) ---------------------------- */

static struct igmp_meter meter;

static int meter_hw_install(uint32_t slot, uint32_t group)
{
	return igmp_hw_count_set(slot, group);
}

static int meter_hw_remove(uint32_t slot)
{
	return igmp_hw_count_del(slot);
}

static int meter_hw_read(uint32_t slot, uint32_t group, uint32_t *total)
{
	(void)group;
	return igmp_hw_count_get(slot, total);
}

/* A transcript's counters (replay.c): every rule goes in, and reads what
 * the transcript says the group's MAC has counted. */
static int meter_replay_install(uint32_t slot, uint32_t group)
{
	(void)slot;
	(void)group;
	return 0;
}

static int meter_replay_remove(uint32_t slot)
{
	(void)slot;
	return 0;
}

static int meter_replay_read(uint32_t slot, uint32_t group, uint32_t *total)
{
	(void)slot;
	*total = igmp_replay_counter(group);
	return 0;
}

static const struct igmp_meter_ops meter_hw = {
	meter_hw_install, meter_hw_remove, meter_hw_read
};
static const struct igmp_meter_ops meter_replay = {
	meter_replay_install, meter_replay_remove, meter_replay_read
};
/* A dry run on a stick: no counters, so every flow is unknown. */
static const struct igmp_meter_ops meter_dry = { 0, 0, 0 };

static const struct igmp_meter_ops *meter_ops(void)
{
	return replaying ? &meter_replay : igmp_hw_enabled() ? &meter_hw : &meter_dry;
}

/* The meter file follows the table and the counters, written when its text
 * changed: a client's report, a group in or out, a flow lost or back, a
 * bandwidth that moved (at most every IGMP_METER_WINDOW_S seconds). */
static void write_meter(const struct igmp_db *db)
{
	static char buf[IGMP_METER_MAX], last[IGMP_METER_MAX];
	static uint32_t last_len;
	static int last_ok;
	uint32_t n = igmp_meter_format(&meter, db, buf, sizeof buf);
	long fd;

	if (!n || !igmp_hw_enabled())
		return;
	if (last_ok && n == last_len) {
		uint32_t i = 0;

		while (i < n && buf[i] == last[i])
			i++;
		if (i == n)
			return;
	}
	fd = sys_create(IGMP_METER_TMP_PATH, O_WRONLY | O_CREAT | O_TRUNC, 0644);
	if (fd < 0)
		return;
	if (sys_write((int)fd, buf, n) != (long)n) {
		sys_close((int)fd);
		sys_unlink(IGMP_METER_TMP_PATH);
		return;
	}
	sys_close((int)fd);
	if (sys_rename(IGMP_METER_TMP_PATH, IGMP_METER_PATH) < 0) {
		sys_unlink(IGMP_METER_TMP_PATH);
		last_ok = 0;
		return;
	}
	for (uint32_t i = 0; i < n; i++)
		last[i] = buf[i];
	last_len = n;
	last_ok = 1;
}

/* One second of the daemon: the policy file, the expiries, the rows that
 * failed to write, the state file. The loop in main runs it when the second
 * changes; replay.c runs it when the transcript's clock does. */
void igmpd_tick(struct igmp_db *db, uint32_t now, int first)
{
	static struct igmp_change ch[MAX_CHANGES];
	static struct mld_change ch6[MAX_CHANGES];
	int changes, changes6 = 0;

	policy_tick(db, now, first);
	changes = igmp_db_tick(db, now, ch, MAX_CHANGES);
	apply(db, ch, changes, MAX_CHANGES);
	if (mld_on) {
		changes6 = mld_db_tick(&db6, now, ch6, MAX_CHANGES);
		apply6(ch6, changes6, MAX_CHANGES);
	}
	if (rows_dirty && lease && (int32_t)(now - resync_at) >= 0) {
		rows_dirty = 0;
		resync_at = now + 5;
		resync(db);
	}
	if (changes || db->joins != state_joins || refusal_total(db) != state_refusals ||
	    up_total(db) != state_up || db->bw_exceeded != state_bw)
		write_state(db);
	/* The counters only while the lease is held: a group is metered while
	 * its row is the lease's, and goes with it. */
	igmp_meter_tick(&meter, db, meter_ops(), lease != 0 && pol.snooping, now);
	write_meter(db);
	if (mld_on && (changes6 || db6.joins != state6_joins ||
		       refusal_total6() != state6_refusals))
		write_state6();
}

/* ---- the way up, for a report the switch took (uplink.h) ---------- */

static struct igmp_up_rate up_rate;

static void out_tci(uint16_t tci)
{
	out_fmt("vid %d pri %d", tci & 0x0fff, tci >> 13);
}

/* The tags of a frame, as a route request carries them. */
static void route_tags(struct odi_sw_mc_route *r, const struct igmp_up_tags *t)
{
	r->ethertype = t->ethertype;
	r->stag = (uint32_t)t->stag;
	r->svid = t->stci & 0x0fffu;
	r->spri = (uint32_t)t->stci >> 13;
	r->ctag = (uint32_t)t->ctag;
	r->cvid = t->ctci & 0x0fffu;
	r->cpri = (uint32_t)t->ctci >> 13;
}

/* Send one taken message up as the profile says, or say why it is not.
 * `type` is the message's IGMP type (IGMP_QUERY for an MLD query too, any
 * other value for the rest of MLD, 0 for a message that did not parse) and
 * `all_refused` whether the lists refused every join it carried. `say`: the
 * frame was described (a dry run, a change, an error), so the outcome is
 * said too; a refresh that went up, or was withheld again, says nothing but
 * its count. A message that should have gone up and could not is always
 * said. Returns whether the message went up (in a dry run: would have).
 * IGMP and MLD share the counts and the rate: the profile's rate is one, on
 * the UNI's IGMP and MLD messages together. */
static int uplink(struct igmp_db *db, const uint8_t *eth, uint32_t eth_len,
		  uint8_t type, int all_refused, uint32_t now, int say)
{
	static uint8_t frame[IGMP_UP_MAX_FRAME];
	struct odi_sw_mc_route r;
	struct igmp_up_tags t;
	enum igmp_up_verdict v;
	uint32_t ctl = pol.us_tag_control, n = 0;
	uint16_t vid = 0;
	uint8_t pri = 0;

	/* A message that did not parse is not judged by the lists (it named
	 * no group this daemon could read), but it is still the host's IGMP,
	 * which the switch would have forwarded: it goes up like any other,
	 * under the same tag and rate. */
	v = igmp_up_decide(&pol, type, all_refused, &up_rate, now);
	if (v != IGMP_UP_SEND) {
		/* Counted, and said with the frame: a set-top box asking
		 * again for a refused group does so every query interval. */
		if (v == IGMP_UP_RATE)
			db->up_limited++;
		else
			db->up_withheld++;
		if (say)
			out_fmt("  up: %s\n", igmp_up_verdict_str(v));
		return 0;
	}
	if (!igmp_up_read_tags(eth, eth_len, &t)) {
		db->up_unsent++;
		out("  up: not sent: the frame is too short for its tags\n");
		return 0;
	}
	for (unsigned i = 0; i < sizeof r; i++)
		((uint8_t *)&r)[i] = 0;
	route_tags(&r, &t);
	if (ctl >= IGMP_US_TAG_ADD && ctl <= IGMP_US_TAG_VID) {
		n = igmp_up_retag(eth, eth_len, ctl, (uint16_t)pol.us_tci,
				  frame, sizeof frame, &vid, &pri);
		if (!n) {
			db->up_unsent++;
			out("  up: not sent: the tagged frame does not fit\n");
			return 0;
		}
		r.mode = ODI_SW_MC_ROUTE_TAG;
		r.want_vid = vid;
		r.want_pri = pri;
	} else {
		r.mode = ODI_SW_MC_ROUTE_FRAME;
	}

	if (!igmp_hw_enabled()) {
		db->up_sent++;
		if (r.mode == ODI_SW_MC_ROUTE_TAG)
			out_fmt("  up: send with vid %d pri %d (tag control %d)  (not sent)\n",
				vid, pri, ctl);
		else
			out("  up: send as the switch tags it (tag control 0)  (not sent)\n");
		return 1;
	}
	if (igmp_hw_route(&r)) {
		db->up_unsent++;
		return 0;
	}
	if (r.verdict != ODI_SW_US_FWD) {
		db->up_unsent++;
		out_fmt("  up: not sent: %s\n", r.verdict == ODI_SW_US_DISCARD ?
			"the extended VLAN rules discard it" :
			"no upstream row takes it (the switch would have dropped it)");
		return 0;
	}
	if (r.mode == ODI_SW_MC_ROUTE_FRAME) {
		n = igmp_up_treat(eth, eth_len, &r, frame, sizeof frame);
		if (!n) {
			db->up_unsent++;
			out_fmt("  up: not sent: row %d treats the tags in a way not done here\n",
				r.row);
			return 0;
		}
	}
	if (igmp_hw_send(frame, n, r.flow)) {
		db->up_unsent++;
		return 0;
	}
	db->up_sent++;
	if (say) {
		struct igmp_up_tags o;

		out_fmt("  up: sent on flow %d (row %d", r.flow, r.row);
		if (igmp_up_read_tags(frame, n, &o) && (o.stag || o.ctag)) {
			out(", ");
			out_tci(o.stag ? o.stci : o.ctci);
		}
		out(")\n");
	}
	return 1;
}

/* An MLD message (-6): igmpd_frame() below, for the IPv6 table. `db` is
 * the IPv4 one, for the group limit and the way-up counts. */
static void mld_frame(struct igmp_db *db, const uint8_t *payload, uint32_t len,
		      uint32_t now)
{
	static struct mld_change ch[MAX_CHANGES];
	struct mld_rx rx;
	enum mld_parse_rc prc = mld_parse(payload, len, &rx);
	int changes = 0, say;

	db6.rx_acl_refused = db6.rx_passable = 0;
	if (prc == MLD_OK && pol.snooping)
		changes = mld_db_rx(&db6, &rx, now, (uint32_t)igmp_db_dynamic_count(db),
				    ch, MAX_CHANGES);
	say = !igmp_hw_enabled() || changes || prc != MLD_OK || !pol.snooping;
	if (say)
		describe6(&rx, prc);
	if (rx.taken && rx.eth && (lease & ODI_SW_MC_SNOOP_TRAP))
		uplink(db, rx.eth, rx.eth_len,
		       prc != MLD_OK ? 0 : rx.type == MLD_QUERY ? IGMP_QUERY : rx.type,
		       prc == MLD_OK && db6.rx_acl_refused && !db6.rx_passable, now, say);
	if (changes) {
		apply6(ch, changes, MAX_CHANGES);
		write_state6();
	}
}

/* One redirect payload, prefix included, NLMSG header already removed. */
void igmpd_frame(struct igmp_db *db, const uint8_t *payload, uint32_t len,
		 uint32_t now)
{
	static struct igmp_change ch[MAX_CHANGES];
	struct igmp_rx rx;
	enum igmp_parse_rc prc = igmp_parse(payload, len, &rx);
	int changes = 0, say;

	if (mld_on && prc == IGMP_IS_MLD) {
		mld_frame(db, payload, len, now);
		return;
	}

	db->rx_acl_refused = db->rx_passable = 0;
	/* Only while snooping: a copy that arrives after the
	 * policy said stop is not state to keep. */
	if (prc == IGMP_OK && pol.snooping) {
		changes = igmp_db_rx(db, &rx, now, (uint32_t)mld_db_dynamic_count(&db6),
					     ch, MAX_CHANGES);
		igmp_meter_rx(&meter, db, &rx, now);
	}
	/* A refresh changes nothing and says nothing: reports
	 * come every few seconds per group, and this goes to a
	 * log on a small tmpfs. A dry run, which exists to be
	 * watched, and anything refused or malformed, is said. */
	say = !igmp_hw_enabled() || changes || prc != IGMP_OK || !pol.snooping;
	if (say)
		describe(&rx, prc);
	/* Taken, not copied: the switch has not sent it, so it goes up only
	 * from here. Only under the take this daemon holds: a frame taken
	 * under a lease since given back is one the kernel would refuse. */
	if (rx.taken && rx.eth && (lease & ODI_SW_MC_SNOOP_TRAP))
		uplink(db, rx.eth, rx.eth_len, prc == IGMP_OK ? rx.type : 0,
		       prc == IGMP_OK && db->rx_acl_refused && !db->rx_passable, now, say);
	if (changes) {
		apply(db, ch, changes, MAX_CHANGES);
		write_state(db);
	}
}

/* The lease held, for replay.c: a frame it builds is taken while it is. */
uint32_t igmpd_lease(void)
{
	return lease;
}

/* The daemon's state at start. */
void igmpd_reset(struct igmp_db *db)
{
	igmp_db_init(db);
	igmp_meter_init(&meter);
	igmp_policy_defaults(&pol);
	mld_db_init(&db6);
	mld_policy_parse("", 0, &pol6);
	up_rate.started = 0;
}

/* Run on a transcript instead of the redirect device (replay.c). The policy
 * text is what the file would hold; the clock is the one the transcript
 * sets. */
void igmpd_replay_clock(uint32_t now)
{
	replaying = 1;
	replay_now = now;
}

void igmpd_replay_policy(const char *text, uint32_t len)
{
	replay_pol = text;
	replay_pol_len = len;
}

void igmpd_state_dump(const struct igmp_db *db)
{
	static char buf[IGMP_STATE_MAX];
	static char buf6[MLD_STATE_MAX];
	uint32_t n = igmp_state_format(db, buf, sizeof buf);

	out_n(buf, (int)n);
	if (!mld_on)
		return;
	n = mld_state_format(&db6, buf6, sizeof buf6);
	out("# " MLD_STATE_PATH "\n");
	out_n(buf6, (int)n);
}

void igmpd_meter_dump(const struct igmp_db *db)
{
	static char buf[IGMP_METER_MAX];
	uint32_t n = igmp_meter_format(&meter, db, buf, sizeof buf);

	out_n(buf, (int)n);
}

void igmpd_status_dump(const struct igmp_db *db)
{
	static char buf[IGMP_STATE_MAX];
	static char buf6[MLD_STATE_MAX];
	uint32_t n = igmp_state_format(db, buf, sizeof buf);

	igmp_status_print(&pol, 1, buf, n, 0);
	if (!mld_on)
		return;
	n = mld_state_format(&db6, buf6, sizeof buf6);
	mld_status_print(&pol6, buf6, n, 0);
}

int main(int argc, char **argv)
{
	static uint8_t buf[NLMSG_HDR + IGMP_MAX_PAYLOAD];
	static struct igmp_db db;
	uint32_t last_tick = 0;
	int clock_warned = 0;
	/* nl_open fills tid only on success, and gcc cannot see the early
	 * return between the two. */
	uint32_t tid = 0, want = 0, seen = 0;
	int force = 0, shot = 0;
	const char *replay_file = 0;
	uint32_t shot_group = 0, shot_ports = 0, shot_vid = 0;
	int have_ports = 0;
	long fd;

	for (int i = 1; i < argc; i++) {
		if (str_eq(argv[i], "-h") || str_eq(argv[i], "--help")) {
			usage();
			return 0;
		} else if (str_eq(argv[i], "-f") || str_eq(argv[i], "--force")) {
			force = 1;
		} else if (str_eq(argv[i], "-w")) {
			igmp_hw_set_enabled(1);
		} else if (str_eq(argv[i], "-d")) {
			pon_drop = 1;
		} else if (str_eq(argv[i], "-6")) {
			mld_on = 1;
		} else if (str_eq(argv[i], "-s")) {
			const char *sp = i + 1 < argc ? argv[i + 1] : 0;
			const char *pp = sp && i + 2 < argc ? argv[i + 2] : 0;
			const char *sp6 = pp && i + 3 < argc ? argv[i + 3] : 0;

			return igmp_status_run(sp, pp, sp6);
		} else if (str_eq(argv[i], "-r") && i + 1 < argc) {
			replay_file = argv[++i];
		} else if (str_eq(argv[i], "-n") && i + 1 < argc) {
			if (!parse_uint(argv[++i], &want)) {
				usage();
				return 2;
			}
		} else if ((str_eq(argv[i], "-j") || str_eq(argv[i], "-l")) &&
			   i + 1 < argc && !shot) {
			shot = argv[i][1] == 'j' ? 1 : 2;
			if (!igmp_parse_ipv4(argv[++i], &shot_group)) {
				usage();
				return 2;
			}
		} else if (str_eq(argv[i], "-p") && i + 1 < argc) {
			if (!igmp_parse_num(argv[++i], &shot_ports)) {
				usage();
				return 2;
			}
			have_ports = 1;
		} else if (str_eq(argv[i], "-v") && i + 1 < argc) {
			if (!igmp_parse_num(argv[++i], &shot_vid) || shot_vid > 4095) {
				usage();
				return 2;
			}
		} else {
			usage();
			return 2;
		}
	}

	if (shot) {
		if (shot == 1 && !have_ports) {
			usage();
			return 2;
		}
		return one_shot(shot == 1, shot_group, shot_ports, shot_vid);
	}

	if (replay_file) {
		/* -w would write what a transcript decided to the real switch. */
		if (igmp_hw_enabled()) {
			out("-r never writes to the switch: drop -w\n");
			return 2;
		}
		return igmp_replay(replay_file);
	}

	fd = nl_open(&tid, RCV_TIMEOUT_US);
	if (fd < 0) {
		out_fmt("netlink open failed: %d\n", (int)fd);
		return 1;
	}
	/* The same one-receiver-per-uid rule omcid lives by: a second igmpd
	 * would take uid 4 from the first and, on exit, leave it with none. */
	if (redirect_guard("igmpd", IGMP_REDIRECT_UID, force, tid)) {
		sys_close((int)fd);
		return 1;
	}
	/* There is one receiver per uid: registering takes the channel from
	 * the vendor igmpd if it is running, and it takes it back when it
	 * registers again. Say so rather than let it look like a coincidence. */
	if (nl_redirect((int)fd, tid, IGMP_REDIRECT_UID, NL_ACT_REG,
			IGMP_MAX_PAYLOAD) < 0) {
		out("redirect register failed\n");
		sys_close((int)fd);
		return 1;
	}
	igmpd_reset(&db);
	igmp_hw_probe();
	out_fmt("listening on redirect uid %d, mtu %d, %s%s\n",
		IGMP_REDIRECT_UID, IGMP_MAX_PAYLOAD,
		igmp_hw_enabled() ? "WRITING to the switch" : "dry run (-w writes)",
		mld_on ? ", MLD too" : "");
	out_flush();
	out_set_sink(log_sink);

	for (int first = 1;; first = 0) {
		uint32_t len = 0;
		uint32_t now;
		long rc = nl_recv((int)fd, buf, sizeof buf, &len);

		now = now_seconds(&clock_warned);
		log_now = now;
		log_roll();
		/* Expiries first, so a frame that arrives in the same second as
		 * a lapse is applied to the state after the lapse rather than
		 * before it. */
		if (now != last_tick || first) {
			last_tick = now;
			igmpd_tick(&db, now, first);
		}
		if (rc <= 0 || len == 0) {    /* the receive timeout, mostly */
			out_flush();
			continue;
		}
		igmpd_frame(&db, buf + NLMSG_HDR, len, now);
		out_flush();
		if (want && ++seen >= want)
			break;
	}

	nl_redirect((int)fd, tid, IGMP_REDIRECT_UID, NL_ACT_DEREG,
		    IGMP_MAX_PAYLOAD);
	sys_close((int)fd);
	return 0;
}

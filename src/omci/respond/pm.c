/* SPDX-FileCopyrightText: 2026 Andre Ziviani */
/* SPDX-License-Identifier: GPL-2.0-or-later */

/* Performance monitoring history data: the 15-minute interval framework, and
 * ME 312 (FEC PMHD), ME 341 (GEM port network CTP PMHD), ME 267 (GEM port
 * PMHD) and the Ethernet classes 24, 296, 321, 322 and 334 on it.
 *
 * G.988 9.2.9 and the PM rules of clause I.4 in short: a history entity
 * counts in an interval of 15 minutes. At the end of one the counts are kept
 * as the "completed interval" (what a Get returns, together with the Interval
 * end time) and counting starts again from zero; Get current data returns
 * the interval in progress. The OLT places the interval boundaries with
 * Synchronize time (ME 256): they fall on multiples of 15 minutes of the time
 * of day it sends, and the message restarts the intervals, so every count is
 * cleared and Interval end time starts again from 0. Without one the
 * intervals run from the moment omcid started. Interval end time is an 8-bit
 * counter of completed intervals since the entity was created.
 *
 * The values do not come from a register read here. The GPON MAC counters are
 * clear-on-read, so the driver is their only reader and keeps 64-bit running
 * totals (odi_gpon_ctr.c, listed in /proc/odi_gpon/counters). An entity keeps
 * the totals at the start of its interval, and a count is the difference.
 * Nothing in the hardware is cleared, so another reader of the totals (the
 * metrics exporter) is never disturbed by an interval ending.
 *
 * The attributes, and where each comes from:
 *
 *   Corrected bytes        ds_fec_corrected_bytes
 *   Corrected code words   ds_fec_corrected_cw
 *   Uncorrectable code w.  ds_fec_uncorrectable_cw
 *   FEC seconds            seconds in which the uncorrectable total grew,
 *                          counted here from a once-a-second look: G.988
 *                          defines it as seconds with a FEC anomaly, and an
 *                          uncorrectable code word is the anomaly that
 *                          matters; a second that only had corrections is a
 *                          working FEC, not an anomaly.
 *   Total code words       ds_fec_total_cw, which the driver derives: 153
 *                          code words in each downstream frame with FEC on
 *                          (152 of 255 bytes and a shortened last one,
 *                          G.984.3 13.2.1) for every 125 us frame the
 *                          downstream superframe counter advanced, counted
 *                          only between samples that saw FEC on and
 *                          LOS/LOF clear. A driver that does not publish
 *                          it leaves this at 0, "not reported".
 *   Threshold data 1/2 id  the OLT's own pointer, kept by the MIB store. No
 *                          threshold crossing alert is raised: the
 *                          thresholds (ME 273/274) are held and never
 *                          compared, because no alarm is built on the FEC
 *                          counters and an alarm that never fires is a
 *                          claim the line cannot back.
 *
 * The GEM classes, 341 and 267, count from /proc/odi_gpon/flows instead
 * (odi_gpon_flow.c): the driver samples the per-flow registers, which clear
 * on read, into 64-bit totals per flow. A PM entity shares its instance id
 * with the GEM port network CTP (ME 268) it measures (G.988 9.2.13), and the
 * port id of that CTP names the flows. Only the downstream GEM frame count
 * is reported, because it is the one counter whose meaning is established:
 *
 *   ME 341 attr 4  Received GEM frames   gem_frames of the downstream flows
 *                                        of the port. On a stick it equals
 *                                        eth_rx and eth_fwd of the same flow
 *                                        (docs/TOOLS.md, "flows"), so it is a
 *                                        count of frames, not of 48-byte
 *                                        blocks, and a G.988 "GEM frame".
 *   ME 267 attr 5  Received packets      the same count. The attribute is the
 *                                        stock model number 5 (ReceivedPkts,
 *                                        8 bytes), where G.984.4 has received
 *                                        blocks; frames are what the model
 *                                        names it for.
 *
 * Left at 0, each for a reason a measurement would settle:
 *   - Transmitted GEM frames (341 attr 3, 267 attr 9): the upstream
 *     gem_frames of a flow has been seen at 6.6 times its eth_frames, and 10
 *     times on a handful of ARP frames; that is not one count per GEM frame
 *     until a known frame stream shows what it counts.
 *   - Received and transmitted payload bytes (341 attr 5, 6): the byte
 *     registers are named bytes of the GEM layer, and whether the 5-byte GEM
 *     header is in them is not measured. G.988 asks for payload.
 *   - Blocks (267 attr 6, 7): bytes divided by 48 is an estimate, and a GEM
 *     block is a unit of the upstream allocation, not of the flow.
 *   - Encryption key errors (341 attr 7), lost, misinserted and impaired
 *     (267 attr 3, 4, 8): no register of ours counts them.

 * The Ethernet classes, 24 (Ethernet PMHD), 296 (Ethernet PMHD 3), 321 and
 * 322 (Ethernet frame PMHD downstream and upstream) and 334 (Ethernet frame
 * extended PMHD), count the one Ethernet UNI of the stick, switch port 0,
 * from /proc/odi_sw_mib (odi_switch_mib.c, odi_sw_uni_mib: the same hardware
 * counters `diag mib dump counter port 0` shows, under the names of
 * src/diag/src/mib.h). The counters are 32-bit and wrap (the two octet
 * counters are 64-bit), so a look takes the difference to the last look,
 * modulo 2^32, and adds it to the entity interval, like the GEM classes. The
 * UNI is the host side: what port 0 receives is what the subscriber sends,
 * upstream; what the switch transmits on port 0 is downstream. G.988 counts
 * these classes at the UNI, so 322 and the receive side of 296 and 24 read
 * the port RX counters, and 321 the port TX counters. A PM entity shares its
 * instance id with the PPTP Ethernet UNI (class 11, which the ONU creates itself) it measures; one with no
 * such UNI (a VEIP-only provisioning) answers 0. ME 334 names its parent in
 * its control block: a PPTP Ethernet UNI, or a MAC bridge port whose
 * termination point is one, with no VID or priority filter, no accumulation
 * control and the interval (not the continuous) mode; anything else, and
 * every other parent, answers 0, because a port counter cannot be cut by
 * VLAN or priority, and the parents behind the GEM ports have no counter of
 * this kind. Its direction is bit 2 of the control fields (1 downstream).
 * A change of the control block starts the entity again.
 *
 * Only a counter whose meaning is the attribute is used; each other
 * attribute stays 0 and the reason is on its line. "RX" and "TX" are the
 * port counters, and the names are the diag ones.
 *
 *  ME 24, one UNI (G.988 9.5.2)
 *   3 FCS errors            RX etherStatsCRCAlignErrors: frames of 64 to 1518
 *                           octets with a bad FCS; the hardware counter does
 *                           not tell an alignment error (attr 15) from an FCS
 *                           error, so that one includes them (on a full-duplex
 *                           1G or 2.5G link there are none to tell apart)
 *   4 Excessive collisions  dot3StatsExcessiveCollisions
 *   5 Late collisions       dot3StatsLateCollisions
 *   9 Single collision      dot3StatsSingleCollisionFrames
 *  10 Multiple collisions   dot3StatsMultipleCollisionFrames
 *  12 Deferred              dot3StatsDeferredTransmissions
 *   6 Frames too long       0: the oversize counter is frames over 1518
 *                           octets, which a tagged frame of 1522 is not
 *                           "too long" for; no counter holds the maximum
 *                           frame size of the port
 *   7, 8 Buffer overflows   0: no counter of buffer overflows
 *  11 SQE, 13 internal MAC transmit error, 14 carrier sense, 15 alignment,
 *  16 internal MAC receive error: 0, no counter (the symbol error counter is
 *     a PHY count, not the MAC one)
 *
 *  ME 296, received frames (G.988 9.5.4, the RMON etherStats of the port)
 *   3 Drop events           RX etherStatsDropEvents. A frame count where
 *                           G.988 counts events, as the RMON counter does
 *   4 Octets                RX ifInOctets
 *   5 Packets               the sum of the RX frames by size: undersize,
 *                           fragments, the six size buckets and the 1519 to
 *                           maximum bucket, which the vendor text says holds
 *                           bad frames too; G.988 asks for bad ones included
 *   6, 7 Broadcast, multicast  RX ifInBroadcastPkts, ifInMulticastPkts
 *   8 Undersize             RX etherStatsRxUndersizePkts
 *   9 Fragments             RX etherStatsFragments
 *  10 Jabbers               RX etherStatsJabbers
 *  11-16 64, 65-127, 128-255, 256-511, 512-1023, 1024-1518 octets
 *                           RX etherStatsRxPkts<size>Octets
 *
 *  ME 322 upstream and 334 with direction 0, received frames
 *   3 Drop events, 4 Octets, 5 Frames, 6 Broadcast, 7 Multicast, 11-16 the
 *   size buckets: as ME 296
 *   8 CRC errored frames    RX etherStatsCRCAlignErrors (the 64 to 1518 text
 *                           of G.988 is the one of the register)
 *   9 Undersize             RX etherStatsRxUndersizePkts
 *  10 Oversize              RX etherStatsRxOversizePkts
 *
 *  ME 321 downstream and 334 with direction 1, transmitted frames
 *   4 Octets                TX etherStatsTxOctets
 *   5 Frames                the sum of the TX frames by size: undersize, the
 *                           six buckets and the 1519 to maximum bucket
 *   6, 7 Broadcast, multicast  TX etherStatsTxBroadcastPkts, MulticastPkts
 *   9 Undersize, 10 Oversize   TX etherStatsTxUndersizePkts, OversizePkts
 *  11-16 the size buckets   TX etherStatsTxPkts<size>Octets
 *   3 Drop events           0: the one outbound discard counter counts
 *                           frames discarded by policy as well
 *   8 CRC errored frames    0: the transmit counter of it is not mapped
 *
 * Threshold crossing alerts. A completed interval is not what is compared:
 * the count of the interval in progress is, every look, against the
 * threshold of the same number in the threshold data the entity points to
 * (ME 273 for thresholds 1 to 7, ME 274 for 8 to 14, the ids of one
 * instance), and when it has reached it the alarm of that attribute is set
 * in the entity bitmap (alarm.c sends the notification in the next second).
 * A threshold of 0 or 4 294 967 295 is off, as the stock stack takes it.
 * The alarms end with the interval, and on Synchronize time, as a message
 * with the bit cleared. Which attribute has which alarm number:
 *   ME 24     alarm n for attribute n + 3, thresholds 1 to 14
 *   ME 296    0 drop events, 1 undersize, 2 fragments, 3 jabbers
 *   ME 321/322 0 drop events, 1 CRC errored, 2 undersize, 3 oversize
 *   ME 334    the same four, numbered 1 to 4 (alarm 0 is not used); its
 *             thresholds are those of the id in the control block, and a
 *             control block with any TCA disable bit set raises nothing
 * Alarms for attributes whose counter is not mapped never fire: the count
 * stays 0. The GEM classes and ME 312 raise none (see above).
 *
 * A flow is followed by its index: one that is created again (its total
 * falls, or the port it names changes) counts again from zero, and a port
 * with several flows sums them. A flow created again and past its old total
 * between two looks, a second apart, is read as one that only grew. With no
 * flows file nothing advances and every count is 0.
 *
 * Counts stop at the most their attribute holds (4 294 967 295, 65 535 for
 * FEC seconds) rather than wrap.
 *
 * Not kept across a respawn of omcid: an entity the MIB snapshot brings back
 * starts counting at the first look, with Interval end time 0, as one just
 * created would. The OLT sees a PM entity whose history began again, which
 * is true of it.
 *
 * Time comes from CLOCK_MONOTONIC, or from the -t file in tests, so a test
 * moves the 15 minutes by writing a number.
 */
#include "omcid.h"
#include "../procparse.h"

#define PM_MAX        32                 /* 7 GEM ports are 14 entities with both classes */
#define PM_INTERVAL_S 900
#define PM_CTRS       5                  /* the order of pm_ctr_name below */
#define PM_CLS_FEC    312
#define PM_CLS_GEMCTP 341                /* GEM port network CTP PMHD */
#define PM_CLS_GEM    267                /* GEM port PMHD */
#define PM_CLS_ETH    24                 /* Ethernet PMHD */
#define PM_CLS_ETH3   296                /* Ethernet PMHD 3 */
#define PM_CLS_ETHDS  321                /* Ethernet frame PMHD downstream */
#define PM_CLS_ETHUS  322                /* Ethernet frame PMHD upstream */
#define PM_CLS_ETHEXT 334                /* Ethernet frame extended PMHD */
#define ME_PPTP_UNI   11
#define ME_MBPCD      47
#define MBPCD_TP_ATTR 3                  /* termination point type */
#define MBPCD_TPID_ATTR 4                /* and its pointer */
#define ETH_SLOTS     14                 /* attributes 3 to 16 */
#define ETH_FILE_BUF  4096               /* 33 lines of under 70 bytes */
#define ME_GEM_CTP    268                /* its instance id names the port */
#define GEMCTP_PORT_ATTR 1               /* port id of ME 268 */
#define FLOW_MAX      64                 /* ODI_GPON_FLOWS_DS */
#define FLOWS_BUF     20480              /* 128 lines of under 160 bytes */

enum { C_COR_BYTES, C_COR_CW, C_UNCOR_CW, C_FEC_SECS, C_TOTAL_CW };

static const char *const pm_ctr_name[3] = {
	"ds_fec_corrected_bytes", "ds_fec_corrected_cw", "ds_fec_uncorrectable_cw",
};

struct pm_ent {
	uint16_t cls, inst;
	uint8_t used;
	uint8_t end_time;                /* Interval end time */
	uint64_t base[PM_CTRS];          /* the totals when this interval began */
	uint32_t prev[PM_CTRS];          /* the completed interval */
	/* The GEM classes: the downstream frames of the port, summed. */
	uint64_t gcur;                   /* the interval in progress */
	uint64_t gprev;                  /* the completed interval */
	/* The Ethernet classes: attributes 3 to 16, by their number less 3. */
	uint32_t ecur[ETH_SLOTS];
	uint32_t eprev[ETH_SLOTS];
	uint16_t esig;                   /* ME 334: the control block it counts by */
	uint8_t esig_ok;
};

static struct pm_ent ent[PM_MAX];

/* The latest totals, and whether there has ever been a reading: with none
 * (no driver, as under a test with no -n file) every value is 0 and nothing
 * advances. */
static uint64_t tot[PM_CTRS];
static int tot_ok;

static int clock_started;
static long next_end_s;                  /* the clock second the interval ends */
static long last_sample_s = -1;
static uint64_t last_uncor;
static int uncor_seen;

const char *pm_counters_path = "/proc/odi_gpon/counters";
const char *pm_flows_path = "/proc/odi_gpon/flows";
const char *pm_eth_path = "/proc/odi_sw_mib";
const char *pm_clock_path;               /* -t, test only */
static int cur_view;                     /* Get current data in progress */

static long pm_now(void)
{
	long s = 0, ns = 0;

	if (pm_clock_path) {
		char b[24];
		long fd = sys_open(pm_clock_path, O_RDONLY), n;

		s = 0;
		if (fd >= 0) {
			n = sys_read((int)fd, b, sizeof b - 1);
			sys_close((int)fd);
			for (long i = 0; i < n && b[i] >= '0' && b[i] <= '9'; i++)
				s = s * 10 + (b[i] - '0');
		}
		return s;
	}
	sys_clock_gettime(CLOCK_MONOTONIC, &s, &ns);
	return s;
}

/* A count since `base`, held at what a 32-bit attribute holds. A total below
 * its base means the driver's counters restarted (a reload of the module):
 * that interval's count is 0, not 2^32. */
static uint32_t sat32(uint64_t tot_now, uint64_t base)
{
	uint64_t d = tot_now >= base ? tot_now - base : 0;

	return d > 0xffffffffULL ? 0xffffffffU : (uint32_t)d;
}

/* Read the driver's totals into tot[]. FEC seconds is ours, kept in tot[]
 * across reads. */
static void read_totals(void)
{
	static char buf[6144];
	long fd = sys_open(pm_counters_path, O_RDONLY);
	unsigned len = 0;
	uint64_t v[3], t;

	if (fd < 0)
		return;
	for (;;) {
		long n = sys_read((int)fd, buf + len, sizeof buf - len);

		if (n <= 0)
			break;
		len += (unsigned)n;
		if (len >= sizeof buf)
			break;
	}
	sys_close((int)fd);
	for (int i = 0; i < 3; i++)
		if (pp_ctr(buf, len, pm_ctr_name[i], &v[i]) != 0)
			return;              /* cannot tell: keep what we had */
	tot[C_COR_BYTES] = v[0];
	tot[C_COR_CW] = v[1];
	tot[C_UNCOR_CW] = v[2];
	/* Optional: only a driver that derives it publishes it. */
	if (pp_ctr(buf, len, "ds_fec_total_cw", &t) == 0)
		tot[C_TOTAL_CW] = t;
	tot_ok = 1;
}

static void start_clock(long now)
{
	if (clock_started)
		return;
	clock_started = 1;
	next_end_s = now + PM_INTERVAL_S;
}

static int gem_class(uint16_t cls)
{
	return cls == PM_CLS_GEMCTP || cls == PM_CLS_GEM;
}

static int eth_class(uint16_t cls)
{
	return cls == PM_CLS_ETH || cls == PM_CLS_ETH3 || cls == PM_CLS_ETHDS ||
	       cls == PM_CLS_ETHUS || cls == PM_CLS_ETHEXT;
}


/* The downstream flows of /proc/odi_gpon/flows, kept per flow index: the GEM
 * port the flow was created with, its frame total at the last step, and what
 * the last step added (fl_delta). Entities take their counts from the deltas,
 * so a flow that is created again, or is new on another port, never takes
 * counts from, or gives them to, another one. */
static uint16_t fl_port[FLOW_MAX];
static uint64_t fl_last[FLOW_MAX];
static uint64_t fl_delta[FLOW_MAX];
static uint8_t fl_valid[FLOW_MAX];
static int fl_seeded;                    /* a first step has set fl_last */

/* Past the end of the key `key` (with its spaces) in the line [a, b), or 0. */
static const char *line_key(const char *a, const char *b, const char *key)
{
	for (; a < b; a++) {
		unsigned k = 0;

		while (key[k] && a + k < b && a[k] == key[k])
			k++;
		if (!key[k])
			return a + k;
	}
	return 0;
}

/* A decimal at p, up to the next space or the end of the line; 0 and *v,
 * or -1. */
static int line_u64(const char *p, const char *b, uint64_t *v)
{
	uint64_t x = 0;
	const char *q = p;

	for (; q < b && *q >= '0' && *q <= '9'; q++) {
		unsigned d = (unsigned)(*q - '0');

		/* 2^64 / 10 spelled out: no 64-bit division in a freestanding
		 * build. */
		if (x > 1844674407370955161ULL || (x == 1844674407370955161ULL && d > 5))
			return -1;
		x = x * 10 + d;
	}
	if (q == p || (q < b && *q != ' '))
		return -1;
	*v = x;
	return 0;
}

/* One step over /proc/odi_gpon/flows: the frames each downstream flow added
 * since the last step, into fl_delta[]. The first step after the last gem
 * entity was created only seeds the totals (fl_seeded): what was counted
 * before an entity existed is not its. A file that cannot be read, does not
 * end inside the buffer or has a line that does not parse changes nothing:
 * nothing is guessed from half a file. */
static void flows_step(void)
{
	static char buf[FLOWS_BUF];
	static uint16_t np[FLOW_MAX];
	static uint64_t nf[FLOW_MAX];
	static uint8_t nv[FLOW_MAX];
	long fd = sys_open(pm_flows_path, O_RDONLY);
	unsigned len = 0;

	/* A step that cannot read adds nothing: the deltas of the one before
	 * must not be folded in again. */
	for (unsigned i = 0; i < FLOW_MAX; i++)
		fl_delta[i] = 0;
	if (fd < 0)
		return;
	for (;;) {
		long r = sys_read((int)fd, buf + len, sizeof buf - len);

		if (r <= 0)
			break;
		len += (unsigned)r;
		if (len >= sizeof buf)
			break;
	}
	sys_close((int)fd);
	if (len >= sizeof buf)
		return;
	for (unsigned i = 0; i < FLOW_MAX; i++)
		nv[i] = 0;
	for (unsigned i = 0; i < len;) {
		const char *a = buf + i, *b = a;
		const char *gi, *gp, *gf;
		uint64_t idx, port, frames;

		while (b < buf + len && *b != '\n')
			b++;
		i = (unsigned)(b - buf) + 1;
		if (b - a < 4 || a[0] != 'd' || a[1] != 's' || a[2] != ' ')
			continue;
		gi = a + 3;
		gp = line_key(a, b, " gem ");
		gf = line_key(a, b, " gem_frames ");
		if (!gp || !gf || line_u64(gi, b, &idx) || idx >= FLOW_MAX ||
		    line_u64(gp, b, &port) || port > 0xffff ||
		    line_u64(gf, b, &frames))
			return;
		np[idx] = (uint16_t)port;
		nf[idx] = frames;
		nv[idx] = 1;
	}
	for (unsigned i = 0; i < FLOW_MAX; i++) {
		uint64_t d = 0;

		if (nv[i] && fl_seeded) {
			if (fl_valid[i] && fl_port[i] == np[i] && nf[i] >= fl_last[i])
				d = nf[i] - fl_last[i];
			else
				d = nf[i];       /* new, or created again */
		}
		fl_delta[i] = d;
		fl_valid[i] = nv[i];
		fl_port[i] = nv[i] ? np[i] : 0;
		fl_last[i] = nv[i] ? nf[i] : 0;
	}
	fl_seeded = 1;
}

/* The GEM port a PM entity measures: the port id of the GEM port network CTP
 * of its own instance id, or -1 while the OLT has not created one. */
static long gem_port_of(uint16_t inst)
{
	const struct omci_class *c = find_class(ME_GEM_CTP);
	uint8_t b[8];

	if (!c || !mib_find(ME_GEM_CTP, inst) ||
	    attr_width(c, GEMCTP_PORT_ATTR) != 2)
		return -1;
	attr_value(c, inst, GEMCTP_PORT_ATTR, b);
	return (long)(((unsigned)b[0] << 8) | b[1]);
}

/* Fold what the flows of the entity port added in the last step into the
 * interval in progress. */
static void gem_update(struct pm_ent *e)
{
	long port = gem_port_of(e->inst);

	if (port < 0)
		return;
	for (unsigned i = 0; i < FLOW_MAX; i++)
		if (fl_valid[i] && fl_port[i] == (uint16_t)port)
			e->gcur += fl_delta[i];
}

static void ent_restart(struct pm_ent *e)
{
	e->end_time = 0;
	for (int i = 0; i < PM_CTRS; i++) {
		e->base[i] = tot[i];
		e->prev[i] = 0;
	}
	e->gcur = 0;
	e->gprev = 0;
	for (int i = 0; i < ETH_SLOTS; i++) {
		e->ecur[i] = 0;
		e->eprev[i] = 0;
	}
	e->esig_ok = 0;
	if (eth_class(e->cls))
		alarm_pm_clear(e->cls, e->inst);
}

/* Count the seconds with new uncorrectable code words. At most once per clock
 * second however often it is called, so a Get and the main loop's tick in the
 * same second do not count it twice; growth that falls between two looks in
 * one second is picked up by the next. */
static void sample(long now)
{
	if (now == last_sample_s)
		return;
	last_sample_s = now;
	if (!tot_ok)
		return;
	if (uncor_seen && tot[C_UNCOR_CW] > last_uncor)
		tot[C_FEC_SECS]++;
	last_uncor = tot[C_UNCOR_CW];
	uncor_seen = 1;
}

/* End every interval that has passed. When more than one has passed with
 * nobody looking (a stopped clock, in practice only a test jumping it) the
 * counts of the older ones cannot be told apart, so the completed interval
 * is the last, empty, one and they are dropped. */
static void advance(long now)
{
	long passed;

	if (!clock_started || now < next_end_s)
		return;
	passed = (now - next_end_s) / PM_INTERVAL_S + 1;
	for (unsigned i = 0; i < PM_MAX; i++) {
		struct pm_ent *e = &ent[i];

		if (!e->used)
			continue;
		for (int k = 0; k < PM_CTRS; k++) {
			e->prev[k] = passed == 1 ? sat32(tot[k], e->base[k]) : 0;
			e->base[k] = tot[k];
		}
		e->gprev = passed == 1 ? e->gcur : 0;
		e->gcur = 0;
		for (int k = 0; k < ETH_SLOTS; k++) {
			e->eprev[k] = passed == 1 ? e->ecur[k] : 0;
			e->ecur[k] = 0;
		}
		/* The alerts end with the interval they were raised in. */
		if (eth_class(e->cls))
			alarm_pm_clear(e->cls, e->inst);
		e->end_time = (uint8_t)(e->end_time + passed);
	}
	next_end_s += passed * PM_INTERVAL_S;
}

/* Step the flows, only while some GEM entity wants them, and give every one
 * its counts. Before advance(): the counts up to an interval boundary belong
 * to the interval that ends there. With no entity the totals are forgotten,
 * so the first step for the next one only seeds them. */
static void gem_refresh(void)
{
	int any = 0;

	for (unsigned i = 0; i < PM_MAX; i++)
		if (ent[i].used && gem_class(ent[i].cls))
			any = 1;
	if (!any) {
		fl_seeded = 0;
		return;
	}
	flows_step();
	for (unsigned i = 0; i < PM_MAX; i++)
		if (ent[i].used && gem_class(ent[i].cls))
			gem_update(&ent[i]);
}

/* ------------------------------------------------------------ Ethernet */

/* The port counters read, in the order of eth_name[]. */
enum {
	E_RX_OCT, E_RX_MC, E_RX_BC, E_RX_DROP, E_RX_CRC, E_RX_FRAG, E_RX_JAB,
	E_RX_UNDER, E_RX_OVER, E_RX_64, E_RX_127, E_RX_255, E_RX_511, E_RX_1023,
	E_RX_1518, E_RX_JUMBO,
	E_TX_OCT, E_TX_MC, E_TX_BC, E_TX_UNDER, E_TX_OVER, E_TX_64, E_TX_127,
	E_TX_255, E_TX_511, E_TX_1023, E_TX_1518, E_TX_JUMBO,
	E_SINGLE, E_MULTI, E_DEFER, E_LATE, E_EXC,
	E_N
};

static const char *const eth_name[E_N] = {
	"ifInOctets", "ifInMulticastPkts", "ifInBroadcastPkts",
	"etherStatsDropEvents", "etherStatsCRCAlignErrors",
	"etherStatsFragments", "etherStatsJabbers", "etherStatsRxUndersizePkts",
	"etherStatsRxOversizePkts", "etherStatsRxPkts64Octets",
	"etherStatsRxPkts65to127Octets", "etherStatsRxPkts128to255Octets",
	"etherStatsRxPkts256to511Octets", "etherStatsRxPkts512to1023Octets",
	"etherStatsRxPkts1024to1518Octets", "etherStatsRxPkts1519toMaxOctets",
	"etherStatsTxOctets", "etherStatsTxMulticastPkts",
	"etherStatsTxBroadcastPkts", "etherStatsTxUndersizePkts",
	"etherStatsTxOversizePkts", "etherStatsTxPkts64Octets",
	"etherStatsTxPkts65to127Octets", "etherStatsTxPkts128to255Octets",
	"etherStatsTxPkts256to511Octets", "etherStatsTxPkts512to1023Octets",
	"etherStatsTxPkts1024to1518Octets", "etherStatsTxPkts1519toMaxOctets",
	"dot3StatsSingleCollisionFrames", "dot3StatsMultipleCollisionFrames",
	"dot3StatsDeferredTransmissions", "dot3StatsLateCollisions",
	"dot3StatsExcessiveCollisions",
};

static uint64_t eth_last[E_N];           /* the raw values at the last step */
static uint64_t eth_d[E_N];              /* what the last step added */
static int eth_seeded;

/* What an attribute counts: the sum of up to 9 port counters, ended by -1;
 * an empty list is an attribute left at 0. */
struct eth_slot {
	int8_t c[10];
};

#define S0 { { -1 } }
#define S1(a) { { a, -1 } }

/* ME 24: see the table at the top. */
static const struct eth_slot prof_eth24[ETH_SLOTS] = {
	S1(E_RX_CRC), S1(E_EXC), S1(E_LATE), S0, S0, S0, S1(E_SINGLE),
	S1(E_MULTI), S0, S1(E_DEFER), S0, S0, S0, S0,
};
/* ME 296: the frames the port received. */
static const struct eth_slot prof_eth3[ETH_SLOTS] = {
	S1(E_RX_DROP), S1(E_RX_OCT),
	{ { E_RX_UNDER, E_RX_FRAG, E_RX_64, E_RX_127, E_RX_255, E_RX_511,
	    E_RX_1023, E_RX_1518, E_RX_JUMBO, -1 } },
	S1(E_RX_BC), S1(E_RX_MC), S1(E_RX_UNDER), S1(E_RX_FRAG), S1(E_RX_JAB),
	S1(E_RX_64), S1(E_RX_127), S1(E_RX_255), S1(E_RX_511), S1(E_RX_1023),
	S1(E_RX_1518),
};
/* ME 322 and ME 334 upstream: the frames the port received. */
static const struct eth_slot prof_us[ETH_SLOTS] = {
	S1(E_RX_DROP), S1(E_RX_OCT),
	{ { E_RX_UNDER, E_RX_FRAG, E_RX_64, E_RX_127, E_RX_255, E_RX_511,
	    E_RX_1023, E_RX_1518, E_RX_JUMBO, -1 } },
	S1(E_RX_BC), S1(E_RX_MC), S1(E_RX_CRC), S1(E_RX_UNDER), S1(E_RX_OVER),
	S1(E_RX_64), S1(E_RX_127), S1(E_RX_255), S1(E_RX_511), S1(E_RX_1023),
	S1(E_RX_1518),
};
/* ME 321 and ME 334 downstream: the frames the port sent. */
static const struct eth_slot prof_ds[ETH_SLOTS] = {
	S0, S1(E_TX_OCT),
	{ { E_TX_UNDER, E_TX_64, E_TX_127, E_TX_255, E_TX_511, E_TX_1023,
	    E_TX_1518, E_TX_JUMBO, -1 } },
	S1(E_TX_BC), S1(E_TX_MC), S0, S1(E_TX_UNDER), S1(E_TX_OVER),
	S1(E_TX_64), S1(E_TX_127), S1(E_TX_255), S1(E_TX_511), S1(E_TX_1023),
	S1(E_TX_1518),
};

/* The attribute behind each threshold crossing alert, in alarm order: the
 * threshold of the same position (1 to 14) is the one it is compared with. */
static const uint8_t tca_eth24[14] = { 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
static const uint8_t tca_eth3[4] = { 3, 8, 9, 10 };
static const uint8_t tca_frame[4] = { 3, 8, 9, 10 };

/* Read the port counters; the difference to the last read, modulo 2^32 for
 * a 32-bit counter, goes into eth_d[]. The first read only seeds. A file that
 * is missing, is cut or lacks a counter changes nothing. */
static void eth_step(void)
{
	static char buf[ETH_FILE_BUF];
	uint64_t v[E_N];
	long fd = sys_open(pm_eth_path, O_RDONLY);
	unsigned len = 0;

	/* A step that cannot read adds nothing: the deltas of the one before
	 * must not be folded in again. */
	for (unsigned i = 0; i < E_N; i++)
		eth_d[i] = 0;
	if (fd < 0)
		return;
	for (;;) {
		long r = sys_read((int)fd, buf + len, sizeof buf - len);

		if (r <= 0)
			break;
		len += (unsigned)r;
		if (len >= sizeof buf)
			break;
	}
	sys_close((int)fd);
	if (len >= sizeof buf)
		return;
	for (unsigned i = 0; i < E_N; i++)
		if (pp_ctr(buf, len, eth_name[i], &v[i]) != 0)
			return;
	for (unsigned i = 0; i < E_N; i++) {
		uint64_t d = 0;

		if (eth_seeded) {
			if (i == E_RX_OCT || i == E_TX_OCT)      /* 64-bit counters */
				d = v[i] >= eth_last[i] ? v[i] - eth_last[i] : 0;
			else
				d = (uint32_t)((uint32_t)v[i] - (uint32_t)eth_last[i]);
		}
		eth_d[i] = d;
		eth_last[i] = v[i];
	}
	eth_seeded = 1;
}

static void sat_add(uint32_t *p, uint64_t d)
{
	uint64_t s;

	if (d > 0xffffffffULL)
		d = 0xffffffffULL;
	s = (uint64_t)*p + d;
	*p = s > 0xffffffffULL ? 0xffffffffU : (uint32_t)s;
}

static uint16_t be16(const uint8_t *b)
{
	return (uint16_t)(((unsigned)b[0] << 8) | b[1]);
}

/* What an entity counts by. 1 when it counts the UNI: *prof is its slot table,
 * *tca its alert table of *ntca entries with the alarm number `*abase` for
 * the first, *thr the id of its threshold data and *tca_ok whether alerts may
 * be raised; 0 when it answers 0 (see the table at the top). *sig a value of the
 * control block whose change starts the entity again. */
static int eth_cfg(const struct pm_ent *e, const struct eth_slot **prof,
		   const uint8_t **tca, unsigned *ntca, unsigned *abase,
		   uint16_t *thr, int *tca_ok, uint16_t *sig)
{
	const struct omci_class *c = find_class(e->cls);
	uint8_t b[16];
	int down;

	*sig = 0;
	*tca_ok = 1;
	*abase = 0;
	if (!c)
		return 0;
	if (e->cls != PM_CLS_ETHEXT) {
		if (attr_width(c, 2) != 2 || !instance_is_autonomous(ME_PPTP_UNI, e->inst))
			return 0;
		attr_value(c, e->inst, 2, b);
		*thr = be16(b);
		switch (e->cls) {
		case PM_CLS_ETH:
			*prof = prof_eth24; *tca = tca_eth24; *ntca = 14;
			break;
		case PM_CLS_ETH3:
			*prof = prof_eth3; *tca = tca_eth3; *ntca = 4;
			break;
		case PM_CLS_ETHDS:
			*prof = prof_ds; *tca = tca_frame; *ntca = 4;
			break;
		default:
			*prof = prof_us; *tca = tca_frame; *ntca = 4;
			break;
		}
		return 1;
	}
	/* Control block: threshold id, parent class, parent instance,
	 * accumulation disable, TCA disable, control fields, TCI, reserved. */
	if (attr_width(c, 2) != 16)
		return 0;
	attr_value(c, e->inst, 2, b);
	*thr = be16(b);
	*sig = (uint16_t)(be16(b + 2) ^ (be16(b + 4) * 3U) ^ (be16(b + 6) * 5U) ^
			  (be16(b + 8) * 7U) ^ (be16(b + 10) * 11U) ^
			  (be16(b + 12) * 13U));
	if (be16(b + 6) != 0 ||                  /* accumulation control */
	    (be16(b + 10) & 0xc001))             /* VID, priority filter; continuous mode */
		return 0;
	if (be16(b + 2) == ME_PPTP_UNI) {
		if (!instance_is_autonomous(ME_PPTP_UNI, be16(b + 4)))
			return 0;
	} else if (be16(b + 2) == ME_MBPCD) {
		const struct omci_class *m = find_class(ME_MBPCD);
		uint8_t t[4];

		if (!m || !mib_find(ME_MBPCD, be16(b + 4)) ||
		    attr_width(m, MBPCD_TP_ATTR) != 1 ||
		    attr_width(m, MBPCD_TPID_ATTR) != 2)
			return 0;
		attr_value(m, be16(b + 4), MBPCD_TP_ATTR, t);
		if (t[0] != MBPCD_TP_PPTP_ETH_UNI)
			return 0;
		attr_value(m, be16(b + 4), MBPCD_TPID_ATTR, t);
		if (!instance_is_autonomous(ME_PPTP_UNI, be16(t)))
			return 0;
	} else {
		return 0;
	}
	down = (be16(b + 10) >> 1) & 1;
	*prof = down ? prof_ds : prof_us;
	*tca = tca_frame;
	*ntca = 4;
	*abase = 1;
	*tca_ok = be16(b + 8) == 0;
	return 1;
}

/* Threshold `idx` (1 to 14) of the threshold data `id`: ME 273 holds 1 to 7,
 * ME 274 8 to 14. 0 and *v, or -1 when there is no such value or it is off
 * (0 and 4 294 967 295 are, as the stock stack takes them). */
static int eth_threshold(uint16_t id, unsigned idx, uint32_t *v)
{
	uint16_t cls = idx <= 7 ? 273 : 274;
	unsigned k = idx <= 7 ? idx : idx - 7;
	const struct omci_class *c = find_class(cls);
	uint8_t b[4];
	uint32_t t;

	if (!c || !mib_find(cls, id) || attr_width(c, k) != 4)
		return -1;
	attr_value(c, id, k, b);
	t = ((uint32_t)b[0] << 24) | ((uint32_t)b[1] << 16) | ((uint32_t)b[2] << 8) | b[3];
	if (t == 0 || t == 0xffffffffU)
		return -1;
	*v = t;
	return 0;
}

/* The counts of the interval in progress against the thresholds. */
static void eth_tca(const struct pm_ent *e, const uint8_t *tca, unsigned ntca,
		    unsigned abase, uint16_t thr)
{
	for (unsigned j = 0; j < ntca; j++) {
		uint32_t t;
		int on = eth_threshold(thr, j + 1, &t) == 0 &&
			 e->ecur[tca[j] - 3] >= t;

		alarm_pm_set(e->cls, e->inst, abase + j, on);
	}
}

/* Step the port counters, only while some Ethernet entity wants them, and
 * give every one its counts and its alerts. With no entity the totals are
 * forgotten, so the first step for the next one only seeds them. */
static void eth_refresh(void)
{
	int any = 0;

	for (unsigned i = 0; i < PM_MAX; i++)
		if (ent[i].used && eth_class(ent[i].cls))
			any = 1;
	if (!any) {
		eth_seeded = 0;
		return;
	}
	eth_step();
	for (unsigned i = 0; i < PM_MAX; i++) {
		struct pm_ent *e = &ent[i];
		const struct eth_slot *prof;
		const uint8_t *tca;
		unsigned ntca, abase;
		uint16_t thr, sig;
		int tca_ok;

		if (!e->used || !eth_class(e->cls))
			continue;
		if (!eth_cfg(e, &prof, &tca, &ntca, &abase, &thr, &tca_ok, &sig)) {
			if (e->esig_ok) {
				/* It counted, and no longer does: start again. */
				ent_restart(e);
			}
			continue;
		}
		if (e->esig_ok && e->esig != sig)
			ent_restart(e);
		e->esig = sig;
		e->esig_ok = 1;
		for (unsigned k = 0; k < ETH_SLOTS; k++)
			for (unsigned n = 0; prof[k].c[n] >= 0; n++)
				sat_add(&e->ecur[k], eth_d[(unsigned)prof[k].c[n]]);
		if (tca_ok)
			eth_tca(e, tca, ntca, abase, thr);
	}
}

static void look(void)
{
	long now = pm_now();

	start_clock(now);
	read_totals();
	sample(now);
	gem_refresh();
	eth_refresh();
	advance(now);
}

static struct pm_ent *ent_find(uint16_t cls, uint16_t inst)
{
	for (unsigned i = 0; i < PM_MAX; i++)
		if (ent[i].used && ent[i].cls == cls && ent[i].inst == inst)
			return &ent[i];
	return 0;
}

/* An entity that exists in the MIB but not here is one the snapshot brought
 * back, or one created when all slots were taken. */
static struct pm_ent *ent_get(uint16_t cls, uint16_t inst)
{
	struct pm_ent *e = ent_find(cls, inst);

	if (e)
		return e;
	for (unsigned i = 0; i < PM_MAX; i++) {
		if (ent[i].used)
			continue;
		ent[i].used = 1;
		ent[i].cls = cls;
		ent[i].inst = inst;
		ent_restart(&ent[i]);
		return &ent[i];
	}
	return 0;
}

int pm_class(uint16_t cls)
{
	return cls == PM_CLS_FEC || gem_class(cls) || eth_class(cls);
}

void pm_create(uint16_t cls, uint16_t inst)
{
	struct pm_ent *e;

	if (!pm_class(cls))
		return;
	look();
	e = ent_get(cls, inst);
	if (e)
		ent_restart(e);
	/* The first GEM entity: seed the flow totals now, so its counts start
	 * at its Create and not at the next second. */
	if (gem_class(cls) && !fl_seeded)
		gem_refresh();
	if (eth_class(cls) && !eth_seeded)
		eth_refresh();
}

void pm_delete(uint16_t cls, uint16_t inst)
{
	struct pm_ent *e = ent_find(cls, inst);

	if (e) {
		e->used = 0;
		if (eth_class(cls))
			alarm_pm_forget(cls, inst);
	}
}

void pm_mib_reset(void)
{
	for (unsigned i = 0; i < PM_MAX; i++) {
		if (ent[i].used && eth_class(ent[i].cls))
			alarm_pm_forget(ent[i].cls, ent[i].inst);
		ent[i].used = 0;
	}
}

/* Synchronize time: hour, minute, second of the OLT's clock. The next
 * interval ends at the next multiple of 15 minutes of it, and every entity
 * starts again. A time that is not a time is ignored, so a garbled message
 * cannot wipe the history. */
void pm_sync_time(unsigned hh, unsigned mm, unsigned ss)
{
	long now;
	unsigned tod;

	if (hh > 23 || mm > 59 || ss > 59)
		return;
	look();
	now = pm_now();
	tod = hh * 3600 + mm * 60 + ss;
	clock_started = 1;
	next_end_s = now + (long)(PM_INTERVAL_S - tod % PM_INTERVAL_S);
	for (unsigned i = 0; i < PM_MAX; i++)
		if (ent[i].used)
			ent_restart(&ent[i]);
}

void pm_tick(void)
{
	look();
}

/* Which view the next pm_attr calls answer: 1 for Get current data. */
void pm_view(int current)
{
	cur_view = current;
	if (current)
		look();
}

/* An attribute of a PM entity, big-endian, `n` bytes wide. 1 when the
 * attribute is one pm.c answers (the caller keeps what it had otherwise). */
int pm_attr(uint16_t cls, uint16_t inst, unsigned k, uint8_t *out, uint16_t n)
{
	struct pm_ent *e;
	uint64_t v;
	uint32_t hi, lo;

	if (cls == PM_CLS_FEC) {
		/* Attributes 1 (interval end time) and 3-7. 2, the threshold
		 * pointer, is left to the OLT. */
		if (k != 1 && (k < 3 || k > 7))
			return 0;
	} else if (cls == PM_CLS_GEMCTP) {
		if (k != 1 && k != 4)        /* the rest: see the top */
			return 0;
	} else if (cls == PM_CLS_GEM) {
		if (k != 1 && k != 5)
			return 0;
	} else if (eth_class(cls)) {
		/* Interval end time and the counts; 2 is the threshold pointer
		 * (or the ME 334 control block), which belong to the OLT. */
		if (k != 1 && (k < 3 || k > 16))
			return 0;
	} else {
		return 0;
	}
	if (!cur_view)
		look();
	/* Only an entity the OLT created: asking for one that is not in the MIB
	 * must not take a slot. */
	if (!mib_find(cls, inst))
		return 0;
	e = ent_get(cls, inst);
	if (!e)
		return 0;
	if (eth_class(cls)) {
		v = k == 1 ? e->end_time : cur_view ? e->ecur[k - 3] : e->eprev[k - 3];
	} else if (gem_class(cls)) {
		v = k == 1 ? e->end_time : cur_view ? e->gcur : e->gprev;
		/* 32-bit attributes stop at the most they hold. */
		if (n == 4 && v > 0xffffffffULL)
			v = 0xffffffffULL;
	} else {
		switch (k) {
		case 1: v = e->end_time; break;
		case 3: v = cur_view ? sat32(tot[C_COR_BYTES], e->base[C_COR_BYTES]) : e->prev[C_COR_BYTES]; break;
		case 4: v = cur_view ? sat32(tot[C_COR_CW], e->base[C_COR_CW]) : e->prev[C_COR_CW]; break;
		case 5: v = cur_view ? sat32(tot[C_UNCOR_CW], e->base[C_UNCOR_CW]) : e->prev[C_UNCOR_CW]; break;
		case 6: v = cur_view ? sat32(tot[C_TOTAL_CW], e->base[C_TOTAL_CW]) : e->prev[C_TOTAL_CW]; break;
		default:
			v = cur_view ? sat32(tot[C_FEC_SECS], e->base[C_FEC_SECS]) : e->prev[C_FEC_SECS];
			if (v > 0xffff)
				v = 0xffff;
			break;
		}
	}
	/* Byte by byte from two 32-bit halves: a variable shift of a 64-bit
	 * value would call libgcc, which the freestanding build does not link. */
	hi = (uint32_t)(v >> 32);
	lo = (uint32_t)v;
	for (uint16_t i = 0; i < n; i++) {
		unsigned p = 8u * (unsigned)(n - 1 - i);

		out[i] = p >= 64 ? 0 : p >= 32 ? (uint8_t)(hi >> (p - 32)) :
			 (uint8_t)(lo >> p);
	}
	return 1;
}

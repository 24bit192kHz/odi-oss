/* SPDX-FileCopyrightText: 2026 Andre Ziviani */
/* SPDX-FileCopyrightText: 2026 Tomás Correia */
/* SPDX-License-Identifier: GPL-2.0-or-later */

/* The bridge connections: the service table, the bridge rule of cmd 51
 * (bdgconn_add()), the VLAN rules, and the rebuild that derives every
 * connection from the MIB (bdgconn_rebuild()). See omcid.h.
 */
#include "omcid.h"
#include "../extvlan.h"
#include "../mcastvlan.h"
#include "../procparse.h"

int conn_dirty;

/* ------------------------------------------------- the bridge connection
 *
 * Command 51 takes a 160-byte bridge rule descriptor and is what makes the
 * stick forward: with the connections torn down by deactiveBdgConn, upstream
 * traffic stops even with every GEM flow and T-CONT in place. Three
 * behaviours of the stock daemon are reproduced:
 *
 * 1. A rule is not a zeroed struct. Six fields start set, two to non-zero
 *    "ignore" sentinels (OMCI_PRI_ANY 8, OMCI_VID_ANY 4096); a zeroed rule
 *    filters on VID 0 and priority 0, is accepted, and drops everything.
 * 2. Two ingresses that differ in nothing else share one service, the new
 *    ingress ORed into the stored entry: on ISP1 all six services read
 *    UNIMASK=5 while the connection dump prints twelve rules.
 * 3. A refused descriptor gives its service id back, or the table drifts
 *    out of step with the driver on the first failure.
 */
#define SERV_MAX 256                     /* the service-id limit, and the number of
					  * rows omcicli dump srvflow prints */

struct omci_bdgconn servtab[SERV_MAX];

/* What a rebuild started from, and whether it is planning: while serv_plan
 * is set, bdgconn_add() fills servtab without sending, and serv_commit()
 * then sends only what differs from serv_was (bdgconn_rebuild()). */
static struct omci_bdgconn serv_was[SERV_MAX];
static int serv_plan;


static int serv_avail(void)
{
	for (int i = 0; i < SERV_MAX; i++)
		if (!servtab[i].in_use)
			return i;
	return -1;
}

/* Whether two rules are the same service apart from the ingress: vlan_op,
 * both flow ids and the direction. A merge may differ in uni_mask,
 * service_id, in_use, latch, the two Dp fields, is_mcast and ds_tag_op;
 * the last two live inside vlan_op, so its word compare skips them. */
static int serv_same_except_uni(const struct omci_bdgconn *a,
				const struct omci_bdgconn *b)
{
	const uint32_t *x = (const uint32_t *)&a->vlan_op;
	const uint32_t *y = (const uint32_t *)&b->vlan_op;
	/* Word indices within vlan_op: out starts at +88, so is_mcast is
	 * at +92 and ds_tag_op at +108. */
	enum { W_IS_MC_RULE = 92 / 4, W_DS_TAG_OPER = 108 / 4 };

	if (a->us_flow != b->us_flow || a->ds_flow != b->ds_flow ||
	    a->dir != b->dir)
		return 0;
	for (unsigned i = 0; i < sizeof a->vlan_op / 4; i++) {
		if (i == W_IS_MC_RULE || i == W_DS_TAG_OPER)
			continue;
		if (x[i] != y[i])
			return 0;
	}
	return 1;
}

/* Merge into an existing service if one matches, else
 * store at the id the caller already allocated. Returns the service id. */
static int serv_update(const struct omci_bdgconn *r)
{
	for (int i = 0; i < SERV_MAX; i++)
		if (servtab[i].in_use == 1 && serv_same_except_uni(r, &servtab[i])) {
			servtab[i].uni_mask |= r->uni_mask;
			return i;
		}
	if (r->service_id < 0 || r->service_id >= SERV_MAX)
		return -1;
	servtab[r->service_id] = *r;
	return r->service_id;
}

/* The initial state of a new rule: zero plus the six fields that are not
 * (point 1 above). */
static void rule_init(struct omci_bdgconn *r)
{
	for (unsigned i = 0; i < sizeof *r / 4; i++)
		((uint32_t *)r)[i] = 0;
	r->vlan_op.filter.outer_mode = OMCI_TAGF_ANY;
	r->vlan_op.filter.inner_mode = OMCI_TAGF_ANY;
	r->vlan_op.outer_act.tag_op = OMCI_TAGOP_PASS;
	r->vlan_op.inner_act.tag_op = OMCI_TAGOP_PASS;
	r->vlan_op.out.out_tag.pri = OMCI_PRI_ANY;
	r->vlan_op.out.out_tag.vid = OMCI_VID_ANY;
	r->vlan_op.out.is_mcast = 0;
}

/* The Ethernet UNIs a VEIP fronts (the class 298 question, not which port
 * the VEIP is: see ingress_switch_port()): the capability slot of the VEIP
 * when the blob has one (PPTP is type 2, VEIP type 1;
 * docs/kb/rtl9601-omci-device-capabilities.md), else every PPTP slot. The
 * UNI-G rows the stock stack follows carry no values here; the blob gives
 * the same set. */
uint32_t veip_uni_port_mask(uint16_t veipId)
{
	int own = uni_switch_port(veipId, OMCI_UNI_SLOT_VEIP);

	if (own >= 0)
		return 1u << (unsigned)own;
	return all_eth_uni_mask();
}

/* The host lane: the SFP's Ethernet side, toward the router, which is the
 * first Ethernet UNI slot of the capability table. -1 without one. */
static int host_lane_port(void)
{
	uint32_t m = all_eth_uni_mask();

	for (int port = 0; port < 32; port++)
		if (m & (1u << port))
			return port;
	return -1;
}

/* Whether IP host `id` is the voice one: a SIP agent (class 150) names, by
 * its TCP/UDP pointer (attribute 5), a TCP/UDP config data (136) whose IP
 * host pointer (4) names it -- the path the SIP signalling takes (G.988
 * 9.9.3, 9.4.3). A pointer decides, not the class: an OLT builds IP hosts for
 * other things too, TR-069 management among them, and those are not the
 * router's business. With OMCI_POTS_PORTS at 0 no SIP agent is ever held. */
int iphost_is_voice(uint16_t id)
{
	const struct omci_class *c150 = find_class(OMCI_ME_SIP_AGENT_CFG_DATA);
	const struct omci_class *c136 = find_class(OMCI_ME_TCP_UDP_CFG_DATA);

	if (!c150 || !c136)
		return 0;
	for (int i = 0; i < MIB_ROWS; i++) {
		struct mib_row *r = mib_row_at(i), *tu;

		if (!r || r->classId != OMCI_ME_SIP_AGENT_CFG_DATA)
			continue;
		tu = mib_find(OMCI_ME_TCP_UDP_CFG_DATA, (uint16_t)row_u32(r, c150, 5));
		if (tu && row_u32(tu, c136, 4) == id)
			return 1;
	}
	return 0;
}

/* The switch port the bridge port of IP host `id` stands for. The stock
 * choice is the CPU port, and that is what it stays for every IP host but
 * the voice one, and for that one too while OMCI_POTS_PORTS is 0. With phone
 * ports on, the voice IP host's SIP client is the router: the host lane.
 * Never the CPU port toward the fibre either way -- the PON isolation cuts
 * it, and no bridge rule is built for any other IP host at all. */
int iphost_switch_port(uint16_t id)
{
	if (!caps_ok)
		return -1;
	if (pots_ports && iphost_is_voice(id))
		return host_lane_port();
	return (int)caps_u32(OMCI_CAPS_OFF_CPUPORT);
}

/* The switch port of an ingress entity: a VEIP is the PON port, an IP
 * host what iphost_switch_port() says, anything else a UNI slot of the
 * capability table.
 * Returns 0xFFFF for "no particular UNI" (the stock all-UNIs-plus-PON
 * sentinel) and -1, fatal for the rule, for an entity in no slot. These
 * are ONU-created, so omci_autonomous[] is checked as well as the store.
 * Measured: UNIMASK=5 on ISP1 is the VEIP PON bit (1<<2) | the UNI (1<<0).
 */
static int ingress_switch_port(int ingress)
{
	uint16_t id = (uint16_t)ingress;

	if (ingress < 0)
		return 0xFFFF;
	if (!caps_ok)
		return -1;       /* without the blob there is no port map, and
				  * guessing one puts a rule on the wrong port */
	if (mib_find(OMCI_ME_VEIP, id) || instance_is_autonomous(OMCI_ME_VEIP, id))
		return (int)caps_u32(OMCI_CAPS_OFF_PONPORT);
	if (mib_find(OMCI_ME_IP_HOST_CONFIG_DATA, id) ||
	    instance_is_autonomous(OMCI_ME_IP_HOST_CONFIG_DATA, id))
		return iphost_switch_port(id);
	return uni_switch_port(id, OMCI_UNI_SLOT_PPTP);
}

/* Every Ethernet UNI switch port, for the 0xFFFF case, from the capability
 * table. */
uint32_t all_eth_uni_mask(void)
{
	uint32_t m = 0;

	if (!caps_ok)
		return 0;
	for (unsigned i = 0; i < OMCI_CAPS_UNI_SLOTS; i++)
		if (caps[i * 2] == OMCI_UNI_SLOT_PPTP)
			m |= 1u << i;
	return m;
}

/* The bridge rule for one ingress and GEM port, sent as cmd 51. `vr` is the
 * VLAN rule, already generated; the rest is filled in here. Returns the
 * service id, or -1. */
int bdgconn_add(int ingress, uint16_t gemPort, uint32_t dir,
		       const struct omci_vlan_oper *vr)
{
	struct omci_bdgconn r, scratch;
	uint32_t nflows = caps_flows();
	int uniPort, service_id, rc;

	rule_init(&r);
	r.vlan_op = *vr;
	r.dir = dir;

	uniPort = ingress_switch_port(ingress);
	if (uniPort < 0) {
		out_fmt("   [hw] no UNI for ingress %04x gem %d\n",
			(long)ingress, (long)gemPort);
		return -1;
	}

	/* Not found is the GEM port count, the convention of setDsBcGemFlow.
	 * Either flow missing is fatal: a rule naming a flow that does not
	 * exist is worse than no rule. */
	if (dir == OMCI_DIR_US || dir == OMCI_DIR_BI) {
		int id = flow_find(0, gemPort);

		r.us_flow = id < 0 ? nflows : (uint32_t)id;
		/* The stock daemon starts us_dp_flow here; zero would name a
		 * real, different flow and install a second rule. */
		r.us_dp_flow = r.us_flow;
	}
	if (dir == OMCI_DIR_DS || dir == OMCI_DIR_BI) {
		int id = flow_find(1, gemPort);

		r.ds_flow = id < 0 ? nflows : (uint32_t)id;
	}
	if (r.us_flow == nflows || r.ds_flow == nflows) {
		out_fmt("   [hw] no flow id for ingress %04x gem %d\n",
			(long)ingress, (long)gemPort);
		return -1;
	}

	r.uni_mask = (uniPort == 0xFFFF)
		  ? all_eth_uni_mask() | (1u << caps_u32(OMCI_CAPS_OFF_PONPORT))
		  : (1u << (unsigned)uniPort);
	/* A VEIP ingress fronts the Ethernet UNIs, so its mask carries them:
	 * on ISP2 the VEIP is the only ingress and a mask of 4 alone leaves
	 * host frames on port 0 unmatched, although the stock dump reads 4
	 * (docs/kb/rtl9601-omci-bridge-connection.md). */
	if (mib_find(OMCI_ME_VEIP, (uint16_t)ingress) ||
	    instance_is_autonomous(OMCI_ME_VEIP, (uint16_t)ingress))
		r.uni_mask |= veip_uni_port_mask((uint16_t)ingress);

	service_id = serv_avail();
	if (service_id < 0) {
		out("   [hw] service table full\n");
		return -1;
	}
	r.service_id = service_id;
	r.in_use = 1;

	service_id = serv_update(&r);
	if (service_id < 0)
		return -1;

	/* Send the stored entry, not the local copy: a merge put another
	 * ingress in its uni_mask and the local copy does not have it. Through a
	 * scratch buffer, as the stock daemon does. */
	scratch = servtab[service_id];

	if (!apply_hw) {
		/* Dry run: print the 160 bytes instead, to be read and diffed
		 * against a provisioned stick with nothing at risk. */
		const uint8_t *b = (const uint8_t *)&scratch;

		out_fmt("   [dry] serv %d ingress %04x gem %d dir %d\n",
			(long)service_id, (long)ingress, (long)gemPort, (long)dir);
		for (unsigned i = 0; i < OMCI_BDGCONN_LEN; i += 16) {
			out("   ");
			out_hex(i, 3);
			out("  ");
			for (unsigned k = 0; k < 16; k++)
				out_hex(b[i + k], 2);
			out_char('\n');
		}
		return service_id;
	}
	if (serv_plan) {
		/* Planned: serv_commit() sends it once the plan is whole, and
		 * only when the driver does not hold it already. */
		out_fmt("   [hw] bdgconn ingress %04x gem %d dir %d serv %d "
			"us %d ds %d unimask %d planned\n",
			(long)ingress, (long)gemPort, (long)dir, (long)service_id,
			(long)servtab[service_id].us_flow, (long)servtab[service_id].ds_flow,
			(long)servtab[service_id].uni_mask);
		return service_id;
	}

	rc = omci_activeBdgConn(&scratch);
	out_fmt("   [hw] bdgconn ingress %04x gem %d dir %d serv %d "
		"us %d ds %d unimask %d -> %d\n",
		(long)ingress, (long)gemPort, (long)dir, (long)service_id,
		(long)servtab[service_id].us_flow, (long)servtab[service_id].ds_flow,
		(long)servtab[service_id].uni_mask, (long)rc);
	if (rc != 0) {
		servtab[service_id].in_use = 0;      /* give the slot back */
		return -1;
	}
	sys_nanosleep(0, 1000 * 1000);            /* 1 ms between sends, as the stock daemon paces them */
	return service_id;
}

/* The no-VLAN-filter rule for one ingress, the N:1 all-pass case only: the
 * initialised rule plus rule_gen = OMCI_VLAN_OPER_FORWARD_ALL. The 802.1p
 * and extended-VLAN variants are not modelled; a guess would be accepted
 * and wrong.
 */
void gen_no_vlan_filter_rule(struct omci_vlan_oper *vr)
{
	struct omci_bdgconn tmp;

	rule_init(&tmp);
	*vr = tmp.vlan_op;
	vr->rule_gen = OMCI_VLAN_OPER_FORWARD_ALL;
}

/* The rule a stick in manual VLAN mode runs, every field pinned by the
 * stock `omcicli dump conn` (ISP2 adds VID 10, ISP1 11: `VLAN_MANU_TAG_VID`
 * from the config store; class 171 carries only the 4096 "no VID").
 * Upstream (`isMc` 0): accept untagged, ADD a C-TAG. Downstream multicast
 * (`isMc` 1): match priority/VID zero, remove both tags, emit no tag.
 * `isMc` 2 is the same match with the tag kept as received, for a profile
 * whose downstream tag control (309 attribute 16) is type 0, transparent.
 * `any_pri` is 1 when the downstream half matches the VID alone (the manual
 * tag, any_pri_note() says when); 0 keeps the priority in the match, as the
 * stock rule does and as a class 171 tag needs (DsMode).
 */
void gen_manual_vlan_rule(struct omci_vlan_oper *vr, int vid, int pri, int isMc, int any_pri)
{
	struct omci_bdgconn tmp;

	rule_init(&tmp);
	*vr = tmp.vlan_op;
	vr->rule_gen = OMCI_VLAN_OPER_EXTVLAN;
	/* Untagged in, both tags. NO_TAG rather than NO_CARE: the stock
	 * dump reads "filter S-TAG Mode: NO TAG". */
	vr->filter.outer_mode = OMCI_TAGF_UNTAGGED;
	vr->filter.inner_mode = isMc ?
		(OMCI_TAGF_VID | OMCI_TAGF_PRI) : OMCI_TAGF_UNTAGGED;
	vr->filter.outer.pri = 0;
	vr->filter.outer.vid = 0;
	vr->filter.outer.tpid = OMCI_FILTER_TPID_DO_NOT;
	vr->filter.inner.pri = 0;
	vr->filter.inner.vid = isMc ? 0u : (uint32_t)vid;
	vr->filter.inner.tpid = OMCI_FILTER_TPID_DO_NOT;
	vr->filter.ethertype = OMCI_ETHTYPE_NO_CARE;
	vr->outer_act.tag_op = isMc == 1 ? OMCI_TAGOP_POP : OMCI_TAGOP_PASS;
	vr->outer_act.vid_op  = OMCI_VIDOP_SET;
	vr->outer_act.pri_op  = OMCI_PRIOP_SET;
	vr->inner_act.tag_op = isMc == 1 ? OMCI_TAGOP_POP :
			       isMc == 2 ? OMCI_TAGOP_PASS : OMCI_TAGOP_PUSH;
	vr->inner_act.vid_op  = OMCI_VIDOP_SET;
	vr->inner_act.pri_op  = OMCI_PRIOP_SET;
	vr->inner_act.set_tag.pri  = (uint32_t)pri;
	vr->inner_act.set_tag.vid  = (uint32_t)vid;
	vr->inner_act.set_tag.tpid = OMCI_TREAT_TPID_COPY_INNER;
	vr->out.is_default = 0;
	vr->out.is_mcast = isMc ? 1u : 0u;
	vr->out.tag_count = isMc == 1 ? 0u : 1u;
	vr->out.tpid = OMCI_OUT_TPID_8100;
	vr->out.ds_mode = 0;
	vr->out.ds_tag_op = 0;
	if (isMc) {
		vr->out.out_tag.pri  = 0;
		vr->out.out_tag.vid  = 0;
		vr->out.out_tag.tpid = OMCI_TREAT_TPID_COPY_INNER;
	} else {
		/* The downstream half of this rule matches out_tag (the driver,
		 * bdgconn_derive()). The stock stack matches the VID and the
		 * priority of the pushed tag, so a line whose OLT sends a
		 * priority other than VLAN_MANU_TAG_PRI loses those frames; the
		 * ignore sentinel makes the row match the VID alone, whatever
		 * the priority. A deliberate improvement over stock: the
		 * priority only sets what the upstream tag carries. A class 171
		 * tag keeps its priority in the match (DsMode), and so does any case
		 * any_pri_note() stops. */
		vr->out.out_tag.pri  = any_pri ? OMCI_PRI_ANY : (uint32_t)pri;
		vr->out.out_tag.vid  = (uint32_t)vid;
		vr->out.out_tag.tpid = OMCI_TREAT_TPID_COPY_INNER;
	}
}


/* ------------------------------------------------ connections from the MIB
 *
 * As the stock `omcicli dump conn` shows on ISP1: one connection per
 * (UNI-side bridge port) x (GEM-side bridge port), direction Both, ingress
 * 0x0101 (PPTP Ethernet UNI) and 0x0601 (VEIP), egress the GEM port of the
 * GEM IW TP of the bridge port, and the VLAN rules from the class 84 row on
 * the GEM-side port (bp_rules()): per its forward operation, one filter per
 * list entry, an untagged or a tagged rule, or with no filter entries
 * untagged in and the manual VLAN added (stock service 0: NO TAG, assign
 * VID 11).
 * Multicast (direction 2 CTPs) is left to bc_gem_update. Derived whole
 * OLT_QUIET_MS after the last OMCI frame, since the OLT sends these
 * entities in no reliable order, and then sent as a difference: services
 * the new plan no longer has are withdrawn, changed ones are sent again
 * in place, and unchanged ones are left alone (bdgconn_rebuild()). */

static void gen_vid_filter_rule(struct omci_vlan_oper *vr, unsigned vid, int pbit)
{
	struct omci_bdgconn tmp;

	rule_init(&tmp);
	*vr = tmp.vlan_op;
	vr->rule_gen = OMCI_VLAN_OPER_FILTER_SINGLETAG;
	vr->filter.outer_mode = OMCI_TAGF_ANY;
	vr->filter.inner_mode = OMCI_TAGF_VID |
		(pbit >= 0 ? OMCI_TAGF_PRI : 0);
	vr->filter.inner.pri = pbit >= 0 ? (uint32_t)pbit : 0;
	vr->filter.inner.vid = vid;
	vr->filter.inner.tpid = OMCI_FILTER_TPID_DO_NOT;
	vr->filter.ethertype = OMCI_ETHTYPE_NO_CARE;
	vr->outer_act.tag_op = OMCI_TAGOP_PASS;
	vr->outer_act.vid_op  = OMCI_VIDOP_SET;
	vr->outer_act.pri_op  = OMCI_PRIOP_SET;
	vr->inner_act.tag_op = OMCI_TAGOP_PASS;
	vr->inner_act.vid_op  = OMCI_VIDOP_SET;
	vr->inner_act.pri_op  = OMCI_PRIOP_SET;
	vr->inner_act.set_tag.tpid = OMCI_TREAT_TPID_COPY_INNER;
	vr->out.is_default = 0;
	vr->out.is_mcast = 0;
	vr->out.tag_count = 1;
	vr->out.tpid = OMCI_OUT_TPID_8100;
	vr->out.ds_mode = 0;
	vr->out.ds_tag_op = 0;
	/* The stock dump carries the p-bit in the out tag as well as in the
	 * filter for 802.1P-mapped services (PRI 4 for VID 13, 5 for VID 12),
	 * and the ignore sentinel 8 only for the VID-only ones. */
	vr->out.out_tag.pri  = pbit >= 0 ? (uint32_t)pbit : OMCI_PRI_ANY;
	vr->out.out_tag.vid  = vid;
	vr->out.out_tag.tpid = OMCI_TREAT_TPID_COPY_INNER;
}

/* Class 84, VLAN tagging filter data: its forward operation (FwdOp), G.988
 * table 9.3.11-1. Each code is two halves: what happens to a tagged frame
 * (bridged without looking, discarded, or investigated against the VLAN
 * filter list by VID, priority or the whole TCI) and to an untagged one
 * (bridged or discarded). The list holds up to twelve TCIs, the first
 * NumOfEntries valid.
 *
 * What a bridge rule can say: forward everything, forward untagged only,
 * forward tagged only, and a positive filter on VID, priority or both --
 * the (h) action, "admitted if and only if it matches, both ways". It
 * cannot say (g), negative filtering (forward all BUT the listed TCIs), or
 * (j), positive filtering by TCI and destination MAC with no flooding:
 * those codes are built as 0x10 is, and logged once (event=vlan_fwdop).
 * The table repeats itself (0x0f/0x1c are 0x03 again, and so on); the
 * repeats differ only in the letter, not in what reaches a rule here. */
enum { FWD_TAG_ALL, FWD_TAG_NONE, FWD_TAG_VID, FWD_TAG_PRI, FWD_TAG_TCI };

struct fwdop { uint8_t tagged, untagged_fwd, supported; };

#define FWDOP_MANDATORY 0x10

static struct fwdop fwdop_decode(uint32_t code)
{
	struct fwdop f = { FWD_TAG_VID, 0, 1 };

	switch (code) {
	case 0x00: f.tagged = FWD_TAG_ALL;  f.untagged_fwd = 1; break;
	case 0x01: f.tagged = FWD_TAG_NONE; f.untagged_fwd = 1; break;
	case 0x02: case 0x15:
		f.tagged = FWD_TAG_ALL; break;
	case 0x03: case 0x0f: case 0x1c:
		f.untagged_fwd = 1; break;
	case 0x04: case 0x10: case 0x1d:
		break;
	case 0x07: case 0x11: case 0x1e:
		f.tagged = FWD_TAG_PRI; f.untagged_fwd = 1; break;
	case 0x08: case 0x12: case 0x1f:
		f.tagged = FWD_TAG_PRI; break;
	case 0x0b: case 0x13: case 0x20:
		f.tagged = FWD_TAG_TCI; f.untagged_fwd = 1; break;
	case 0x0c: case 0x14: case 0x21:
		f.tagged = FWD_TAG_TCI; break;
	default:                         /* (g), (j), and past the table */
		f.supported = 0;
		break;
	}
	return f;
}

/* Every frame from the UNI into the bridge, untagged only: no tag added,
 * none removed, and the downstream leg matches untagged frames only. */
static void gen_untagged_rule(struct omci_vlan_oper *vr)
{
	struct omci_bdgconn tmp;

	rule_init(&tmp);
	*vr = tmp.vlan_op;
	vr->rule_gen = OMCI_VLAN_OPER_FORWARD_UNTAG;
	vr->filter.outer_mode = OMCI_TAGF_UNTAGGED;
	vr->filter.inner_mode = OMCI_TAGF_UNTAGGED;
	vr->filter.outer.tpid = OMCI_FILTER_TPID_DO_NOT;
	vr->filter.inner.tpid = OMCI_FILTER_TPID_DO_NOT;
	vr->filter.ethertype = OMCI_ETHTYPE_NO_CARE;
	vr->out.tag_count = 0;
	vr->out.tpid = OMCI_OUT_TPID_8100;
}

/* Tagged frames of any VID and priority, unchanged. */
static void gen_tagged_rule(struct omci_vlan_oper *vr)
{
	struct omci_bdgconn tmp;

	rule_init(&tmp);
	*vr = tmp.vlan_op;
	vr->rule_gen = OMCI_VLAN_OPER_FORWARD_SINGLETAG;
	vr->filter.inner_mode = OMCI_TAGF_TAGGED;
	vr->filter.inner.tpid = OMCI_FILTER_TPID_DO_NOT;
	vr->filter.ethertype = OMCI_ETHTYPE_NO_CARE;
	vr->out.tag_count = 1;
	vr->out.tpid = OMCI_OUT_TPID_8100;
}

/* Tagged frames of one priority, any VID, unchanged: the (h) action on the
 * user priority, the 802.1p mapper code 0x12. */
static void gen_pri_filter_rule(struct omci_vlan_oper *vr, unsigned pri)
{
	struct omci_bdgconn tmp;

	rule_init(&tmp);
	*vr = tmp.vlan_op;
	vr->rule_gen = OMCI_VLAN_OPER_FILTER_INNER_PRI;
	vr->filter.inner_mode = OMCI_TAGF_TAGGED | OMCI_TAGF_PRI;
	vr->filter.inner.pri = pri;
	vr->filter.inner.tpid = OMCI_FILTER_TPID_DO_NOT;
	vr->filter.ethertype = OMCI_ETHTYPE_NO_CARE;
	vr->out.tag_count = 1;
	vr->out.tpid = OMCI_OUT_TPID_8100;
	vr->out.out_tag.pri = pri;
}

/* The priority of the tag the manual rules add: VLAN_MANU_TAG_PRI, or the
 * one the OLT's class 171 names (olt_tag()). Set by bdgconn_rebuild(). */
static int tag_pri;

/* Whether that tag came from the OLT's class 171 rather than the manual
 * settings. Set by bdgconn_rebuild(). */
static int tag_from_olt;

/* Whether that class 171 table lets single-tagged frames through as they are
 * (its single-tag default rule passes, or it has none). Set by olt_tag(). */
static int olt_tagged_pass;

/* The tag the OLT's class 171 provisions on the UNI, when the stick is not in
 * manual mode (VLAN_CFG_TYPE other than 1, as the stock firmware gates it):
 * the one shape evtocd_olt_tag() accepts, in the instance associated with the
 * Ethernet UNI (AssociationType 2). Our ISPs run type 1, so neither reaches
 * this (ISP1's UNI instance adds VID 1, which is not its service VID 11).
 * Returns the VID with *pri set, or -1 for none; any other shape stays
 * transparent and is logged once, which is what an operator reports.
 * Called before the rules are built, so a change of class 171 (Set, Create,
 * Delete) is picked up by the rebuild it sets conn_dirty for. */
#define EXTVLAN_ASSOC_ETH_UNI 2

/* The entries of one class 171 table that are read: as many as an ingress
 * keeps (EV_RULES_MAX rules and EV_DROPS_MAX discards, below) and the default
 * rules for single- and double-tagged frames, 16 bytes each on the stack. A
 * longer table is refused whole and said so, never read in part: new entries
 * go at the head of the list, so the ones past the cap are those the OLT
 * wrote first. */
#define EXTVLAN_ENTRIES_MAX   34

static const char EV_TOO_LONG[] = "more entries than omcid keeps";
static const char EV_DSMODE[] = "a downstream mode the manual tag rule does not follow";

/* The entries of a class 171 row into `tbl`, in the order G.988 gives the
 * table: by its filter words (the first eight bytes of an entry), lowest
 * first, so the more specific filters come before the "any" ones and the
 * default rules last, whatever order the OLT set them in. Entries with the
 * same filter cannot both be in the table (a Set replaces), so the order is
 * total. `place[i]` is the place entry i had in the row, which is the number
 * the dump and the log give it. Returns how many, or -1 when there are more
 * than EXTVLAN_ENTRIES_MAX. */
static int ev_copy(const struct mib_row *r, uint8_t *tbl, uint8_t *place)
{
	int n = 0;

	for (uint8_t t = r->tbl_head; t != MIB_TBL_NONE; t = tblpool[t].next, n++) {
		int at = n;

		if (n >= EXTVLAN_ENTRIES_MAX)
			return -1;
		/* Insertion sort on the filter words, into the place the new
		 * entry takes among those already copied. */
		while (at > 0) {
			const uint8_t *prev = tbl + (at - 1) * EVTOCD_ENTRY_LEN;
			int cmp = 0;

			for (int b = 0; b < 8 && !cmp; b++)
				cmp = (int)prev[b] - (int)tblpool[t].data[b];
			if (cmp <= 0)
				break;
			for (int b = 0; b < EVTOCD_ENTRY_LEN; b++)
				tbl[at * EVTOCD_ENTRY_LEN + b] = prev[b];
			place[at] = place[at - 1];
			at--;
		}
		for (int b = 0; b < EVTOCD_ENTRY_LEN; b++)
			tbl[at * EVTOCD_ENTRY_LEN + b] = tblpool[t].data[b];
		place[at] = (uint8_t)n;
	}
	return n;
}

static const char *olt_logged;
static int olt_logged_vid = -1, olt_logged_pri = -1;

/* Say once, and again only when it changes, why the OLT's class 171 was not
 * applied. NULL forgets what was said, so a reason that comes back after the
 * table was applied is said again. */
static void olt_note(const char *why)
{
	if (!why) {
		olt_logged = 0;
		return;
	}
	if (why != olt_logged) {
		out_fmt("   ext vlan: OLT rule not applied (%s), transparent\n", why);
		olt_logged = why;
		olt_logged_vid = -1;
		olt_logged_pri = -1;
	}
}

static int olt_tag(int *pri, const char **why_out)
{
	const struct omci_class *c171 = find_class(OMCI_ME_EXT_VLAN_TAGGING_OP_CFG_DATA);
	const char *why = 0;
	int vid = -1;

	*why_out = 0;
	if (!c171 || !cfg_olt_tagging())
		return -1;
	for (int i = 0; i < MIB_ROWS; i++) {
		struct mib_row *r = mib_row_at(i);
		uint8_t tbl[EXTVLAN_ENTRIES_MAX * EVTOCD_ENTRY_LEN], place[EXTVLAN_ENTRIES_MAX];
		int n, p = 0, v = 0;

		if (!r || r->classId != OMCI_ME_EXT_VLAN_TAGGING_OP_CFG_DATA ||
		    row_u32(r, c171, 1) != EXTVLAN_ASSOC_ETH_UNI)
			continue;
		n = ev_copy(r, tbl, place);
		if (n < 0) {
			why = EV_TOO_LONG;
			break;
		}
		/* The manual add-tag rule takes the tag off downstream frames
		 * of that VID and priority: the inverse (DsMode 0), or on both
		 * (2, 5). Any other DsMode (1: forward as they are, 3 and 4:
		 * match less, 6 to 8) is a downstream half it does not have, so
		 * the table is left to ev_build(), which follows DsMode. */
		if (row_u32(r, c171, 5) != EVTOCD_DSMODE_INVERSE &&
		    row_u32(r, c171, 5) != EVTOCD_DSMODE_VID_PRI &&
		    row_u32(r, c171, 5) != EVTOCD_DSMODE_VID_PRI_DROP) {
			why = EV_DSMODE;
			break;
		}
		why = evtocd_olt_tag(tbl, n, (uint16_t)row_u32(r, c171, 4), &v, &p,
				     &olt_tagged_pass);
		if (!why) {
			vid = v;
			*pri = p;
			if (olt_logged || olt_logged_vid != v || olt_logged_pri != p)
				out_fmt("   ext vlan 171/%04x: untagged frames get VLAN %d pri %d from the OLT\n",
					(long)r->inst, (long)v, (long)p);
			olt_logged = 0;
			olt_logged_vid = v;
			olt_logged_pri = p;
			return vid;
		}
		break;
	}
	*why_out = why;
	return -1;
}

/* The tag the OLT provisions in class 78 (VLAN tagging operation
 * configuration data) on the Ethernet UNI, for an OLT that sends no class 171
 * there. Class 78 is the older G.988 way to the same thing: UsTagOpMode and
 * UsTagTci (attributes 1 and 2) name the tag an upstream frame gets, and
 * DsTagOpMode (3) what happens to it downstream. Two modes are applied, both
 * as the add-tag rule of the manual tag, which is what a line of this kind
 * needs set by hand otherwise (VLAN_MANU_TAG_VID):
 *   1     G.988 "add a tag": with DsTagOpMode 1 (strip it downstream).
 *   0x0f  not a G.988 value; one OLT make provisions it on its UNI, and the
 *         stock stack reads it as untagged frames get the tag in UsTagTci,
 *         both ways.
 * Mode 1 as G.988 words it also tags frames that arrive tagged; the rules
 * here tag untagged ones only, as the class 171 shape does, and the tagged
 * ones go by the class 84 rules of the line. Mode 0 (no tagging) and any
 * other mode are left alone, and the same goes for an instance on an IP host
 * (association type 1): that is the management path, not the UNI.
 * Class 171 on the Ethernet UNI wins: this is not read when one is there, nor
 * when another class 171 table is applied (ev_build()). Returns the VID with
 * *pri set, or -1 for none. The tag is built as the manual one is (the same
 * rules, so the same downstream strip), not as a tag from class 171. */
#define VLANTAG78_ASSOC_ETH_UNI   0
#define VLANTAG78_MODE_ADD        1
#define VLANTAG78_MODE_UNTAGGED   0x0f
#define VLANTAG78_DS_STRIP        1

static const char *me78_logged;
static int me78_logged_vid = -1, me78_logged_pri = -1;

static int me78_tag(int *pri)
{
	const struct omci_class *c78 = find_class(OMCI_ME_VLAN_TAGGING_OP_CFG_DATA);
	const struct omci_class *c171 = find_class(OMCI_ME_EXT_VLAN_TAGGING_OP_CFG_DATA);
	const char *why = 0;
	int vid = -1;

	if (!c78 || !cfg_olt_tagging())
		return -1;
	for (int i = 0; c171 && i < MIB_ROWS; i++) {
		struct mib_row *r = mib_row_at(i);

		if (r && r->classId == OMCI_ME_EXT_VLAN_TAGGING_OP_CFG_DATA &&
		    row_u32(r, c171, 1) == EXTVLAN_ASSOC_ETH_UNI)
			return -1;
	}
	for (int i = 0; i < MIB_ROWS && vid < 0; i++) {
		struct mib_row *r = mib_row_at(i);
		uint32_t mode, tci;

		if (!r || r->classId != OMCI_ME_VLAN_TAGGING_OP_CFG_DATA ||
		    row_u32(r, c78, 4) != VLANTAG78_ASSOC_ETH_UNI)
			continue;
		mode = row_u32(r, c78, 1);
		tci = row_u32(r, c78, 2);
		if (mode == 0)
			continue;
		if (mode != VLANTAG78_MODE_ADD && mode != VLANTAG78_MODE_UNTAGGED)
			why = "an upstream mode the add-tag rule does not follow";
		else if (mode == VLANTAG78_MODE_ADD && row_u32(r, c78, 3) != VLANTAG78_DS_STRIP)
			why = "a downstream mode that does not strip the tag";
		else if ((tci & 0xfff) < 1 || (tci & 0xfff) > 4094)
			why = "the added VID is not a concrete 1..4094";
		else if (tci & 0x1000)
			why = "a drop-eligible tag";
		else {
			vid = (int)(tci & 0xfff);
			*pri = (int)(tci >> 13);
			if (me78_logged || me78_logged_vid != vid || me78_logged_pri != *pri)
				out_fmt("   vlan tag 78/%04x: untagged frames get VLAN %d pri %d from the OLT\n",
					(long)r->inst, (long)vid, (long)*pri);
			me78_logged = 0;
			me78_logged_vid = vid;
			me78_logged_pri = *pri;
			return vid;
		}
	}
	if (why && why != me78_logged) {
		out_fmt("   vlan tag 78: OLT tag not applied (%s), transparent\n", why);
		me78_logged = why;
		me78_logged_vid = me78_logged_pri = -1;
	} else if (!why) {
		me78_logged = 0;
	}
	return -1;
}

/* The rules of one GEM-side bridge port: at most one per filter entry, one
 * for untagged frames, one for tagged ones. */
#define BP_RULES_MAX 14

/* Whether the manual-mode multicast row strips the tag of priority-tagged
 * frames, set by mcast_tag_plan() from the profile before the rules are made. */
static int mcv_vid0_strip = 1;

struct bp_rule {
	struct omci_vlan_oper vr;
	const char *kind;
	int vid, pri;                    /* for the log line; -1 none */
	uint32_t gen_dir;                /* 0: installed in the direction of the
					  * GEM port; else the one direction a
					  * rule_gen 7 descriptor carries */
};

/* What an ingress whose class 171 table is applied (ev_build()) leaves of the
 * class 84 rules. The table's own entries stand in for the frames they handle;
 * what is left is whatever its default rules do not discard. */
struct ev_ctl {
	int skip_untagged;       /* an entry handles untagged frames */
	int untagged_rest;       /* one of them names no EtherType: it takes the
				  * untagged frames no EtherType entry names */
	int skip_tagged;         /* the single-tag default rule discards */
};

/* The two kinds that name the VID a frame carries, the only class 84 rules a
 * bridge port on the host lane gets for an IP host (lane_rule_ok()). */
static const char KIND_VID_FILTER[] = "vid-filter";
static const char KIND_TCI_FILTER[] = "tci-filter";
/* The manual add-tag rule, which the EAPOL rules follow (eapol_at), as they
 * follow the class 171 rule that tags the untagged frames (ev_out.untag_add). */
static const char KIND_MANUAL_ADD[] = "manual-add";

static int bp_put(struct bp_rule *rules, int n, const char *kind, int vid, int pri)
{
	for (int i = 0; i < n; i++)
		if (rules[i].kind == kind && rules[i].vid == vid && rules[i].pri == pri)
			return n;        /* a repeated list entry: one rule */
	if (n >= BP_RULES_MAX)
		return n;
	rules[n].kind = kind;
	rules[n].vid = vid;
	rules[n].pri = pri;
	rules[n].gen_dir = 0;
	return n + 1;
}

/* VLAN_EAPOL_UNTAGGED as omcid runs with it (cfg_eapol_untagged()), read by
 * bdgconn_plan() at every rebuild: 802.1X EAPOL frames cross untagged while a
 * rule of the line adds a tag to the other untagged frames. That rule is the
 * manual add-tag rule (the stick tags, and the one class 171 shape or the
 * class 78 tag, which are built as it is), or the class 171 rule for untagged
 * frames that adds a tag (ev_for_port()). With no such rule the key builds
 * nothing and eapol_install() says why. */
static int eapol_on;

/* Some OLT table applied by ev_build() names EAPOL (EtherType 0x888e) for
 * untagged frames itself: the OLT then says what EAPOL gets, and the key
 * builds nothing. Both rows would name the same EtherType in the second
 * layout, where the one installed first, the table one, wins. */
static int eapol_olt_names;

/* The GEM port the EAPOL rules go on: the one whose rule for untagged frames
 * takes them up. That rule names no VID: the manual add-tag rule always sits
 * in the bottom region, and so does the class 171 one while the key is on
 * (ev_for_port() sends it as the rule for the untagged frames whose EtherType
 * no entry names, REST). The bottom region fills from row 254 down, and the
 * lowest matching row wins: when two GEM ports both get the rule, the one
 * installed last takes the frames. An EtherType row fills the second layout
 * from its first row up, where the one installed first would win. So the
 * EAPOL rules are installed once, after every unicast port, on the port
 * recorded here by the last such rule whose upstream row went in
 * (eapol_install()). */
static struct {
	int set;
	uint16_t bp;             /* the GEM-side bridge port, for the log */
	int bridge;              /* its bridge: the ingresses the rules are for */
	int use_ev;              /* as for the other rules of the port */
	int from_ev;             /* recorded from a class 171 rule: the rules go
				  * on the ingresses in ingmask, the ones whose
				  * table put that rule on this port */
	unsigned ingmask;        /* bit g: ingress g, when from_ev */
	uint16_t port;           /* the GEM port */
	uint32_t dir;
	unsigned pmask, unmarked;
} eapol_at;

#define EAPOL_ETHERTYPE 0x888e

enum { EAPOL_UP, EAPOL_DOWN, EAPOL_DOWN_VID0 };

/* Why the key set builds no rule. Said once, and again when the reason
 * changes or after the key was off or the rules were built in between. */
static const char EAPOL_NO_RULE_T1[] =
	"nothing adds a tag to untagged frames (VLAN_CFG_TYPE 1 without the manual tag:"
	" the OLT rules are not read)";
static const char EAPOL_NO_RULE[] = "no rule of the line adds a tag to untagged frames";
static const char EAPOL_OLT_NAMES[] =
	"an OLT rule (class 171) names EAPOL (EtherType 0x888e) for untagged frames itself";
static const char *eapol_said;

static void eapol_note(const char *why)
{
	if (why && why != eapol_said)
		out_fmt("   vlan: VLAN_EAPOL_UNTAGGED has no effect: %s\n", why);
	eapol_said = why;
}

/* Record the class 171 rule for untagged frames that ingress `g` got on GEM
 * port `port` of bridge port `bp` as the one the EAPOL rules follow. A rule on
 * another port, installed later, takes the place of the one before (the later
 * row wins, above); the same rule for another ingress adds that ingress. The
 * GEM port was chosen by the priority the rule gives the frame (ev_for_port()),
 * so pmask is every priority: bp_install() asks nothing more of it. */
static void eapol_at_ev(uint16_t bp, int bridge, uint16_t port, uint32_t dir,
			unsigned unmarked, int g)
{
	if (!eapol_at.set || !eapol_at.from_ev || eapol_at.bp != bp ||
	    eapol_at.port != port) {
		eapol_at.set = 1;
		eapol_at.from_ev = 1;
		eapol_at.ingmask = 0;
		eapol_at.bp = bp;
		eapol_at.bridge = bridge;
		eapol_at.use_ev = 1;
		eapol_at.port = port;
		eapol_at.dir = dir;
		eapol_at.pmask = 0xffu;
		eapol_at.unmarked = unmarked;
	}
	eapol_at.ingmask |= 1u << g;
}

/* One EAPOL rule as a rule_gen 7 descriptor (one direction, both halves
 * stated outright, extvlan.c). Upstream and downstream name the EtherType of
 * an untagged frame and change no tag. The VID 0 one names a priority-tagged
 * frame (VID 0, any priority) and no EtherType, as the classifier is not
 * known to compare the EtherType behind a tag, and takes the tag off. */
static void gen_eapol_rule(struct omci_vlan_oper *vr, int which)
{
	struct evtocd_plan p;

	for (unsigned i = 0; i < sizeof p; i++)
		((uint8_t *)&p)[i] = 0;
	p.s.f_vid = p.c.f_vid = -1;
	p.s.f_pri = p.c.f_pri = -1;
	p.s.vid = p.c.vid = -1;
	p.s.pri = p.c.pri = -1;
	p.out_vid = -1;
	p.out_pri = -1;
	if (which == EAPOL_DOWN_VID0) {
		p.c.in = 1;
		p.c.op = EVTOCD_OP_POP;
		p.c.f_vid = 0;
	}
	evtocd_plan_oper(&p, vr);
	if (which != EAPOL_DOWN_VID0)
		evtocd_oper_ethertype(vr, EAPOL_ETHERTYPE);
}

/* The rules VLAN_EAPOL_UNTAGGED puts beside the rule that tags the untagged
 * frames (the manual add-tag rule, or the class 171 one), on the GEM port of
 * eapol_at, into rules[] (3). That rule is left as it is: it names no VID,
 * and its upstream row is in the bottom region (the class 171 one as REST
 * while the key is on), behind every row that names an EtherType
 * (docs/SWITCH.md, "Extended VLAN rules"), and the EAPOL rule wins for the
 * frames it names:
 *  - eapol-up: untagged EAPOL from the router goes up as it is,
 *  - eapol-down: untagged EAPOL from the OLT reaches the router as it is,
 *  - eapol-down-vid0: a priority-tagged frame (VID 0, any priority) reaches
 *    it untagged. Some OLTs send their EAPOL that way, and a router with one
 *    untagged WAN interface may not take it tagged (odi-oss #301). The row
 *    cannot tell EAPOL from the rest behind a tag, so every VID 0 frame
 *    loses its tag. A row that names VID 0 and a priority ranks ahead of it:
 *    the multicast VID 0 priority 0 row, and with the manual VID 0 the
 *    downstream half of the add-tag rule, which strips at VLAN_MANU_TAG_PRI
 *    as well.
 *    So does a class 171 downstream row that names VID 0 (the way back of an
 *    entry that tags with VID 0), or a priority and no VID (DsMode 4): it is
 *    of a lower class, or of the same class and installed first.
 * The downstream rows match the frames of every GEM port, and a class 171
 * downstream row that matches untagged frames (the way back of an entry
 * that takes a tag off going up) is in the ordered region, ahead of
 * eapol-down, and gives them its tag. */
static int bp_eapol(struct bp_rule *rules)
{
	static const struct { const char *kind; int which; uint32_t dir; } r[] = {
		{ "eapol-up", EAPOL_UP, OMCI_DIR_US },
		{ "eapol-down", EAPOL_DOWN, OMCI_DIR_DS },
		{ "eapol-down-vid0", EAPOL_DOWN_VID0, OMCI_DIR_DS },
	};
	int n = 0;

	for (unsigned i = 0; i < sizeof r / sizeof r[0]; i++) {
		n = bp_put(rules, n, r[i].kind, -1, -1);
		gen_eapol_rule(&rules[n - 1].vr, r[i].which);
		rules[n - 1].gen_dir = r[i].dir;
	}
	return n;
}

/* Whether the downstream half of the manual add-tag rule matches the VID at
 * every priority (see gen_manual_vlan_rule()). Set by bdgconn_rebuild(); 0
 * whenever a guard below stops it, and then the rule is the stock one, VID
 * and VLAN_MANU_TAG_PRI. The idea and the guards follow a proposal by
 * Optic00 (odi-oss #370). */
static int any_pri_on;
static const char *any_pri_said;

int manual_any_pri(void)
{
	return any_pri_on;
}

/* Whether a class 84 row with a list investigates tagged frames by priority
 * alone, after the owner override (RTK_DEVINFO_SPECVER), as bp_rules() reads
 * it. */
static int c84_pri_filter(void)
{
	const struct omci_class *c84 = find_class(OMCI_ME_VLAN_TAGGING_FILTER_DATA);

	if (!c84)
		return 0;
	for (int i = 0; i < MIB_ROWS; i++) {
		struct mib_row *r = mib_row_at(i);
		struct fwdop f;
		uint32_t code;

		if (!r || r->classId != OMCI_ME_VLAN_TAGGING_FILTER_DATA ||
		    !row_u32(r, c84, 3))
			continue;
		code = cfg_fwdop(r->inst, row_u32(r, c84, 2));
		f = fwdop_decode(code);
		if (!f.supported)
			f = fwdop_decode(FWDOP_MANDATORY);
		if (f.tagged == FWD_TAG_PRI)
			return 1;
	}
	return 0;
}

/* Whether the manual tag is stripped downstream at any priority, given the
 * manual VID (-1 none, or a tag from class 171), whether a class 84 filter of
 * the line goes by priority alone, and whether an IP host lane has rules from
 * its own class 171 table. The row that names the VID alone ranks after the
 * rows that name a priority, so either of the latter could take frames of the
 * manual VID first and pass them tagged; the manual VID 0 row would sort
 * behind the multicast VID 0 priority 0 row. In those cases the stock row
 * stays. Why is said once, and again when the reason changes. */
static int any_pri_note(int mvid, int pri_filter, int lane_ev)
{
	const char *why = 0;

	if (mvid < 0) {
		any_pri_said = 0;
		return 0;
	}
	if (mvid < 1 || mvid > 4094)
		why = "with the manual VID 0";
	else if (pri_filter)
		why = "beside a VLAN filter (class 84) that goes by priority";
	else if (lane_ev)
		why = "beside the class 171 rules of an IP host";
	if (!why) {
		any_pri_said = 0;
		return 1;
	}
	if (any_pri_said != why)
		out_fmt("   vlan: the manual tag is stripped downstream only at"
			" VLAN_MANU_TAG_PRI %s\n", why);
	any_pri_said = why;
	return 0;
}

/* Untagged frames passed unchanged and nothing else: all that is left of a
 * "forward everything" port once the class 171 default rule discards tagged
 * frames. None at all when an entry of the table handles the untagged ones. */
static void ev_untagged_only(struct bp_rule *rules, int *n, const struct ev_ctl *ev)
{
	if (ev && ev->skip_untagged)
		return;
	*n = bp_put(rules, *n, "untagged", -1, -1);
	gen_untagged_rule(&rules[*n - 1].vr);
}

/* What a code that forwards everything leaves beside a class 171 table: the
 * untagged frames when the table discards the tagged ones (above); the tagged
 * frames when an entry of the table that names no EtherType handles the
 * untagged ones; else both, forward-all. The forward-all row, and the
 * untagged row bp_install() gives it on a mapper that splits the priorities,
 * name no VID, so they sit in the bottom region, which fills from row 254
 * down; they go in after the table rules and so rank ahead of the table row
 * there, the rule for the untagged frames whose EtherType no entry names
 * (REST), and took those frames up untagged. The table rule for untagged
 * frames that is not REST is in the ordered region, ahead of them, and
 * "tagged" changes nothing for it. When every entry for untagged frames
 * names an EtherType there is no such rule: the EtherType rows sit in the
 * second layout, ahead of the bottom region, and the untagged frames of the
 * other EtherTypes pass as G.988 has the default rule pass them, by the
 * forward-all, as before. */
static void ev_forward_all(struct bp_rule *rules, int *n, const struct ev_ctl *ev)
{
	if (ev && ev->skip_tagged) {
		ev_untagged_only(rules, n, ev);
	} else if (ev && ev->untagged_rest) {
		*n = bp_put(rules, *n, "tagged", -1, -1);
		gen_tagged_rule(&rules[*n - 1].vr);
	} else {
		*n = bp_put(rules, *n, "forward-all", -1, -1);
		gen_no_vlan_filter_rule(&rules[*n - 1].vr);
	}
}

/* The manual tag, when on, is the untagged handoff (kb and SETTINGS.md,
 * "manual VLAN"): VLAN_MANU_TAG_VID added to what comes in untagged. The
 * stock stack builds it for the class 84 entry that carries that VID, and
 * with no class 84 at all; so does this, and it stands in for the plain
 * untagged rule of a code that bridges untagged frames. */
/* *manual says whether the list itself names the manual VID: such a port
 * is installed first (the caller orders by it, as the stock stack does). */
static int bp_rules(uint16_t bp, int pbit, int mvid, uint32_t dir,
		    struct bp_rule *rules, int *manual, const struct ev_ctl *ev)
{
	const struct omci_class *c84 = find_class(OMCI_ME_VLAN_TAGGING_FILTER_DATA);
	struct mib_row *vt = c84 ? mib_find(OMCI_ME_VLAN_TAGGING_FILTER_DATA, bp) : 0;
	uint32_t nent = vt ? row_u32(vt, c84, 3) : 0, code = vt ? row_u32(vt, c84, 2) : 0;
	struct fwdop f;
	uint8_t tbl[24];
	int n = 0;

	*manual = 0;
	/* Downstream only (multicast) under the manual tag: the tag comes off. */
	if (dir == 2 && mvid >= 0) {
		/* The profile's downstream tag control decides whether the
		 * priority-tagged groups lose their tag (mcv_vid0_strips()). */
		n = bp_put(rules, n, mcv_vid0_strip ? "manual-remove" : "manual-pass",
			   mvid, tag_pri);
		gen_manual_vlan_rule(&rules[0].vr, mvid, tag_pri,
				     mcv_vid0_strip ? 1 : 2, 1);
		return n;
	}
	/* No class 84, or one with an empty list: as before any FwdOp was
	 * read -- the manual tag, else everything forwarded. An investigating
	 * code over an empty list would discard every tagged frame, which no
	 * line has been seen to mean. A tag from class 171 is added to
	 * untagged frames only; the tagged ones go by the table's single-tag
	 * default rule, which passes them unchanged unless it discards them.
	 * The manual tag keeps the stock stack's one rule. */
	if (!vt || !nent) {
		/* A FwdOp that says what happens to tagged or untagged frames
		 * outright still holds with an empty list: it forwards or
		 * discards them whatever the list names. Only the codes that
		 * investigate by the list read as before. */
		const struct fwdop fo = vt ? fwdop_decode(cfg_fwdop(bp, code)) :
					     (struct fwdop){ FWD_TAG_ALL, 1, 1 };
		const int no_tagged = fo.supported && fo.tagged == FWD_TAG_NONE;
		const int no_untagged = fo.supported && fo.tagged == FWD_TAG_ALL && !fo.untagged_fwd;

		if (mvid < 0 && (no_tagged || no_untagged)) {
			if (no_tagged) {
				ev_untagged_only(rules, &n, ev);
			} else if (!(ev && ev->skip_tagged)) {
				n = bp_put(rules, n, "tagged", -1, -1);
				gen_tagged_rule(&rules[n - 1].vr);
			}
			return n;
		}
		if (mvid >= 0) {
			/* The add-tag rule takes untagged frames, which a code
			 * that discards them (0x02) does not bridge: tagged
			 * frames only, as over a list with entries. */
			if (!no_untagged) {
				n = bp_put(rules, n, KIND_MANUAL_ADD, mvid, tag_pri);
				gen_manual_vlan_rule(&rules[0].vr, mvid, tag_pri, 0, any_pri_on);
			}
			if (no_untagged || (tag_from_olt && olt_tagged_pass && !no_tagged)) {
				n = bp_put(rules, n, "tagged", -1, -1);
				gen_tagged_rule(&rules[n - 1].vr);
			}
		} else {
			ev_forward_all(rules, &n, ev);
		}
		return n;
	}
	/* The owner may override what the OLT wrote (RTK_DEVINFO_SPECVER). */
	if (cfg_fwdop(bp, code) != code) {
		ev_vlan_fwdop_override(bp, (uint8_t)code, (uint8_t)cfg_fwdop(bp, code));
		code = cfg_fwdop(bp, code);
	}
	f = fwdop_decode(code);
	if (!f.supported) {
		ev_vlan_fwdop(bp, (uint8_t)code, FWDOP_MANDATORY);
		f = fwdop_decode(FWDOP_MANDATORY);
	}
	if (nent > 12)
		nent = 12;
	for (unsigned b = 0; b < sizeof tbl; b++)
		tbl[b] = 0;
	attr_value(c84, bp, 1, tbl);

	if (f.tagged == FWD_TAG_ALL && f.untagged_fwd && mvid < 0) {
		ev_forward_all(rules, &n, ev);
		return n;
	}
	if (ev && ev->skip_tagged)
		f.tagged = FWD_TAG_NONE;
	for (unsigned e = 0; e < nent && f.tagged >= FWD_TAG_VID; e++) {
		int vid = (int)(((unsigned)tbl[2 * e] << 8 | tbl[2 * e + 1]) & 0xfff);
		int pri = tbl[2 * e] >> 5;
		int had = n;

		if (f.tagged != FWD_TAG_PRI && vid == mvid && !*manual) {
			/* The service VID is the untagged handoff. OEM still has
			 * a class-84 row for it, but builds the manual add-tag
			 * rule. */
			n = bp_put(rules, n, KIND_MANUAL_ADD, mvid, tag_pri);
			if (n > had) {
				gen_manual_vlan_rule(&rules[had].vr, mvid, tag_pri, 0, any_pri_on);
				*manual = 1;
			}
			had = n;
		}
		/* A manual tag replaces the entry. A tag from class 171 does not:
		 * that table adds a tag to untagged frames only, and G.988 leaves
		 * frames that arrive tagged on its default rule (forward as they
		 * are), so the entry still passes them. The add-tag rule is
		 * installed first and so still takes the downstream frames. */
		if (f.tagged != FWD_TAG_PRI && vid == mvid && !tag_from_olt)
			continue;
		if (f.tagged == FWD_TAG_VID) {
			n = bp_put(rules, n, KIND_VID_FILTER, vid, pbit);
			if (n > had)
				gen_vid_filter_rule(&rules[had].vr, (unsigned)vid, pbit);
		} else if (f.tagged == FWD_TAG_TCI) {
			n = bp_put(rules, n, KIND_TCI_FILTER, vid, pri);
			if (n > had)
				gen_vid_filter_rule(&rules[had].vr, (unsigned)vid, pri);
		} else {
			n = bp_put(rules, n, "pri-filter", -1, pri);
			if (n > had)
				gen_pri_filter_rule(&rules[had].vr, (unsigned)pri);
		}
	}
	if (f.tagged == FWD_TAG_ALL) {
		int had = n;

		n = bp_put(rules, n, "tagged", -1, -1);
		if (n > had)
			gen_tagged_rule(&rules[had].vr);
	}
	if (f.untagged_fwd && !*manual && !(ev && ev->skip_untagged)) {
		int had = n;

		if (mvid >= 0) {
			n = bp_put(rules, n, KIND_MANUAL_ADD, mvid, tag_pri);
			if (n > had)
				gen_manual_vlan_rule(&rules[had].vr, mvid, tag_pri, 0, any_pri_on);
		} else {
			n = bp_put(rules, n, "untagged", -1, -1);
			if (n > had)
				gen_untagged_rule(&rules[had].vr);
		}
	}
	return n;
}

/* Record each installed descriptor, including expanded mapper rules. The
 * temporary bridge-port list remains bounded independently of expansion. */
static int bp_add(int ingress, uint16_t port, uint32_t dir,
		  const struct omci_vlan_oper *vr)
{
	int id = bdgconn_add(ingress, port, dir, vr);

	if (id < 0) {
		/* Said here, with the port: a split mapper can turn one rule
		 * into eight, and a rule that finds no room would otherwise
		 * be a VLAN or a priority lost without a word. */
		out_fmt("   [%s] bridge rule not installed: ingress %04x gem %d dir %d\n",
			apply_hw ? "hw" : "dry", (long)ingress, (long)port, (long)dir);
		return 0;
	}
	return 1;
}

/* A downstream-only descriptor needs the inverse treatment explicitly:
 * the kernel derives that inverse automatically only for a BI descriptor. */
static int bp_install(int ingress, uint16_t port, uint32_t dir,
		      const struct bp_rule *r, unsigned pmask, unsigned unmarked)
{
	struct omci_vlan_oper vr;
	int added = 0, downstream = (dir & OMCI_DIR_DS) != 0;
	int untagged = r->vr.filter.inner_mode == OMCI_TAGF_UNTAGGED;
	int all = r->vr.rule_gen == OMCI_VLAN_OPER_FORWARD_ALL;

	/* An EAPOL rule is one direction, installed on the GEM port that
	 * carries the manual tag: on a mapper that splits the priorities, the
	 * one whose priorities hold the tag priority. One that follows a class
	 * 171 rule comes with every priority (eapol_at_ev()). */
	if (r->gen_dir) {
		if (!(dir & r->gen_dir))
			return 0;
		if (pmask != 0xffu && !(tag_pri < 8 && (pmask & (1u << tag_pri))))
			return 0;
		return bp_add(ingress, port, r->gen_dir, &r->vr);
	}
	if (pmask == 0xffu || !(dir & OMCI_DIR_US))
		return bp_add(ingress, port, dir, &r->vr);
	if ((r->vr.filter.inner_mode & OMCI_TAGF_PRI) &&
	    r->vr.filter.inner.pri < 8 &&
	    (pmask & (1u << r->vr.filter.inner.pri)))
		return bp_add(ingress, port, dir, &r->vr);
	if (untagged) {
		unsigned owner = r->vid >= 0 ? (unsigned)tag_pri : unmarked;

		if (owner < 8 && (pmask & (1u << owner)))
			return bp_add(ingress, port, dir, &r->vr);
	} else if (!(r->vr.filter.inner_mode & OMCI_TAGF_PRI)) {
		for (unsigned pri = 0; pri < 8; pri++) {
			uint32_t leg = OMCI_DIR_US;

			if (!(pmask & (1u << pri)))
				continue;
			vr = r->vr;
			if (all) {
				gen_pri_filter_rule(&vr, pri);
				vr.out = r->vr.out;
			} else {
				vr.filter.inner_mode |= OMCI_TAGF_PRI;
				vr.filter.inner.pri = pri;
			}
			/* Keep one original downstream inverse on a BI descriptor.
			 * It also owns the VID membership row in the kernel. */
			if (downstream) {
				leg |= OMCI_DIR_DS;
				downstream = 0;
			}
			added += bp_add(ingress, port, leg, &vr);
		}
		if (all && unmarked < 8 && (pmask & (1u << unmarked))) {
			gen_untagged_rule(&vr);
			added += bp_add(ingress, port, OMCI_DIR_US, &vr);
		}
	}
	if (downstream) {
		evtocd_fallback_ds(&vr, &r->vr);
		added += bp_add(ingress, port, OMCI_DIR_DS, &vr);
	}
	return added;
}

/* Whether an 802.1p mapper sends its priorities to more than one GEM IW
 * TP. Only then do the rules of a target need the priorities it carries: a
 * mapper with one target and some priorities unmapped is the plain service,
 * and keeps the single rule it always had. */
static int mapper_splits(const struct mib_row *mapper, const struct omci_class *c130)
{
	uint32_t first = 0;

	for (int pri = 0; mapper && pri < 8; pri++) {
		uint32_t id = row_u32(mapper, c130, 2 + pri);

		if (id == 0 || id == 0xffff)
			continue;
		if (!first)
			first = id;
		else if (id != first)
			return 1;
	}
	return 0;
}

/* The target of a GEM-side bridge port that takes the class 171 rules that
 * belong to no GEM port (ev_for_port()): the GEM IW TP the mapper sends
 * untagged frames to (priority `unmarked`), else the first one it names.
 * Without a mapper, the one target of the bridge port. -1 when that IW TP is
 * not one of `tgt`: on a mapper whose targets each have a bridge port of
 * their own, another bridge port takes them. */
static int ev_once(const struct mib_row *mapper, const struct omci_class *c130,
		   unsigned unmarked, struct mib_row *const *tgt, int ntgt)
{
	uint32_t id = 0;

	if (!mapper)
		return ntgt > 0 ? 0 : -1;
	if (unmarked < 8)
		id = row_u32(mapper, c130, 2 + unmarked);
	for (int pri = 0; (id == 0 || id == 0xffff) && pri < 8; pri++)
		id = row_u32(mapper, c130, 2 + pri);
	for (int t = 0; t < ntgt; t++)
		if (tgt[t]->inst == id)
			return t;
	return -1;
}

/* ------------------------------------------------------ class 171, in full
 *
 * With the manual tag off and the one shape olt_tag() accepts not present,
 * the OLT's extended VLAN tagging operation is applied entry by entry
 * (extvlan.c, evtocd_plan()): one bridge rule upstream per entry, and the
 * downstream rule that undoes it when the entry's DsMode has one. The table
 * is applied whole or not at all -- one entry the classifier cannot carry out
 * leaves every frame as it comes, and says which entry and why, once. A line
 * on the manual tag never gets here, so none of this touches the shapes our
 * two lines run.
 *
 * What the class 84 filter of the GEM-side port still says is kept: an entry
 * whose result is a VID the list does not admit is not installed on that port
 * (the ONU would discard it), and the pass-through rules the list gives for
 * the VIDs it names stand after the entries, unless the table's single-tag
 * default rule discards, in which case they are not made.
 *
 * Which GEM port an entry goes up is the priority of the tag it leaves the
 * frame with, through the 802.1p mapper; an entry that leaves it following
 * the frame's own, on a mapper that splits the priorities over several GEM
 * ports, becomes one rule per priority. Frames left untagged go to the port
 * of the priority the mapper gives untagged frames, as the class 84 rules do
 * (bp_install()). */
#define EV_RULES_MAX   24
#define EV_DROPS_MAX   8
/* Each rule is a bridge rule per EtherType (PPPoE has two) and per GEM port
 * its priorities spread over; a discard is one rule a priority it covers. */
#define EV_OUT_MAX     (EV_RULES_MAX * 8 + EV_DROPS_MAX * 8)

struct ev_rule {
	struct evtocd_plan u, d;
	uint8_t dsmode;
	uint8_t entry;           /* index in the table, for the log */
	uint16_t inst;
};

/* An entry that discards what it names, and the priorities of its VID the
 * ACL may discard (the rest belong to entries that name them). */
struct ev_drop {
	struct evtocd_drop d;
	unsigned pmask;
	uint8_t entry;
	uint16_t inst;
};

struct ev_ing {
	int active, nrules, ndrops;
	int nskip;               /* entries left out (ev_skip()) */
	const char *skip_why;    /* the reason of the first of them, for the log */
	uint8_t skip_entry;      /* that first one */
	uint16_t skip_inst;
	struct ev_ctl ctl;
	struct ev_rule rules[EV_RULES_MAX];
	struct ev_drop drops[EV_DROPS_MAX];
};

static struct ev_ing ev_tab[8];

/* The S-VLAN TPID setting as the switch driver reports it, read at every
 * rebuild (bdgconn_plan()): 1 plans an outer 0x8100 tag as the S-tag
 * (evtocd_plan_stag()). The driver applies it at the end of switch_init,
 * before omcid starts, and a replay of the svlan verb clears it, so it is
 * read when the rules are made, never kept from a start. */
const char *omci_proc_path = "/proc/odi_omci";
static int ev_s8100;

int stag8100_now(void)
{
	char buf[512];
	long fd = sys_open(omci_proc_path, O_RDONLY), n;

	if (fd < 0)
		return -1;
	n = sys_read((int)fd, buf, sizeof buf);
	sys_close((int)fd);
	return n > 0 ? pp_stag8100(buf, (unsigned)n) : -1;
}

static void ev_note_s8100(int on)
{
	static int said;
	/* 0 off, 1 on and read, 2 on while VLAN_CFG_TYPE 1 means the class 171
	 * tables are not read (cfg_olt_tagging()), so nothing is planned with it. */
	int state = on ? (cfg_olt_tagging() ? 1 : 2) : 0;

	/* Nothing is said while it is off and was never on, so a line without
	 * the setting logs what it always logged. */
	if (state == said)
		return;
	out_fmt("   ext vlan: S-VLAN TPID %s (stag8100 %d): %s\n", on ? "0x8100" : "0x88a8",
		(long)on, state == 1 ? "an outer 0x8100 tag is planned as the S-tag" :
			  state == 2 ? "set, but no class 171 rule is planned with it: VLAN_CFG_TYPE 1 does not read the OLT rules" :
				       "the S-tag is a 0x88a8 tag again");
	said = state;
}

/* The first entry that was not a plan, of the table being read. */
static const char *ev_bad_why;
static int ev_bad_entry;
static uint16_t ev_bad_inst;

static void ev_bad(const char *why, int entry, uint16_t inst)
{
	if (ev_bad_why)
		return;
	ev_bad_why = why;
	ev_bad_entry = entry;
	ev_bad_inst = inst;
}

/* An entry left out (ev_read()), counted, the first kept for the log. */
static void ev_skip(struct ev_ing *ev, const char *why, int entry, uint16_t inst)
{
	if (!ev->nskip) {
		ev->skip_why = why;
		ev->skip_entry = (uint8_t)entry;
		ev->skip_inst = inst;
	}
	ev->nskip++;
}

/* The entries of one class 171 instance into `ev`. Returns the rules it added.
 * `skip`: an entry that has no rule is left out and counted in ev->nskip
 * instead of refusing the table, for two reasons only. With the S-VLAN TPID
 * at 0x8100, an entry that leaves three tags on the frame: the classifier acts
 * on two tag positions (G.988 9.3.13 allows a third tag). With it at 0x88a8,
 * a double-tag filter on two tags of one kind (both 0x8100): the filter names
 * no S-tag, and the classifier tells a tag by its TPID. The table categories
 * are separate, so leaving an entry out changes only frames of its own
 * category; and the UNI, not an S-VLAN uplink, is not expected to tell a
 * router frame with two 0x8100 tags from one with a single tag
 * (docs/SWITCH.md, "Extended VLAN rules"), so those frames would meet the
 * single-tag rule of their outer tag anyway. Any other refusal still refuses
 * the table. */
static int ev_read(const struct omci_class *c171, struct mib_row *r, struct ev_ing *ev,
		   int skip)
{
	uint16_t in_tpid = (uint16_t)row_u32(r, c171, 3), out_tpid = (uint16_t)row_u32(r, c171, 4);
	uint8_t dsmode = (uint8_t)row_u32(r, c171, 5);
	int n, added = 0;
	uint8_t tbl[EXTVLAN_ENTRIES_MAX * EVTOCD_ENTRY_LEN], place[EXTVLAN_ENTRIES_MAX];

	if (!in_tpid)
		in_tpid = EVTOCD_TPID_C;
	if (!out_tpid)
		out_tpid = EVTOCD_TPID_C;
	n = ev_copy(r, tbl, place);
	if (n < 0) {
		ev_bad(EV_TOO_LONG, EXTVLAN_ENTRIES_MAX, r->inst);
		return 0;
	}

	for (int i = 0; i < n; i++) {
		struct evtocd_entry e;
		struct evtocd_action a;
		const char *why;
		struct ev_rule *er;
		int dt;

		evtocd_decode(tbl + i * EVTOCD_ENTRY_LEN, &e);
		dt = evtocd_default_rule_tags(&e);
		if (dt >= 0) {
			/* A default rule discards or passes; one that adds or
			 * removes a tag is not a shape the classifier has. */
			evtocd_action(&e, in_tpid, out_tpid, &a);
			if (a.discard) {
				if (dt == 1)
					ev->ctl.skip_tagged = 1;
			} else if (skip && ev_s8100 &&
				   a.tags_in - a.tags_removed + a.tags_added > 2) {
				ev_skip(ev, evtocd_three_tags, place[i], r->inst);
			} else if (!a.transparent) {
				ev_bad("a default rule adds or removes tags", place[i], r->inst);
			}
			continue;
		}
		if (e.remove_tags == EVTOCD_T_DISCARD_FRAME) {
			struct ev_drop *dr = &ev->drops[ev->ndrops];

			if (ev->ndrops >= EV_DROPS_MAX) {
				ev_bad("more discards than omcid keeps", place[i], r->inst);
				continue;
			}
			why = evtocd_drop(&e, in_tpid, &dr->d);
			if (why) {
				ev_bad(why, place[i], r->inst);
				continue;
			}
			dr->pmask = evtocd_drop_all(&dr->d);
			dr->entry = place[i];
			dr->inst = r->inst;
			ev->ndrops++;
			added++;
			continue;
		}
		if (ev->nrules >= EV_RULES_MAX) {
			ev_bad("more rules than omcid keeps", place[i], r->inst);
			continue;
		}
		er = &ev->rules[ev->nrules];
		why = evtocd_plan_stag(&e, in_tpid, out_tpid, ev_s8100, &er->u);
		if (skip && ((why == evtocd_three_tags && ev_s8100) ||
			     (why == evtocd_one_kind && !ev_s8100))) {
			ev_skip(ev, why, place[i], r->inst);
			continue;
		}
		if (why) {
			ev_bad(why, place[i], r->inst);
			continue;
		}
		er->dsmode = dsmode;
		er->entry = place[i];
		er->inst = r->inst;
		/* DsMode 5 to 8 say what else the OLT wants discarded; the
		 * classifier has no drop action here, so it is forwarded. */
		if (dsmode >= EVTOCD_DSMODE_VID_PRI_DROP && dsmode <= EVTOCD_DSMODE_DROP_ALL)
			out_fmt("   ext vlan 171/%04x entry %d: downstream mode %d discards frames, which is not done\n",
				(long)r->inst, (long)place[i], (long)dsmode);
		if (!er->u.s.in && !er->u.c.in) {
			ev->ctl.skip_untagged = 1;
			if (!er->u.et_n)
				ev->ctl.untagged_rest = 1;
		}
		ev->nrules++;
		added++;
	}
	return added;
}

/* Whether a class 171 instance is the one for this ingress: its pointer
 * names the UNI or VEIP (association type 2 or 10) or the UNI-side bridge
 * port (0). `legacy` is the fallback of olt_tag(): any instance on a PPTP
 * Ethernet UNI, whatever it points at. */
static int ev_match(const struct omci_class *c171, const struct mib_row *r,
		    uint16_t ingress, uint16_t bport, int legacy)
{
	uint32_t type = row_u32(r, c171, 1), point = row_u32(r, c171, 7);

	if (legacy)
		return type == EXTVLAN_ASSOC_ETH_UNI;
	if (type == EXTVLAN_ASSOC_ETH_UNI || type == 10)
		return point == ingress;
	if (type == 0)
		return point == bport;
	return 0;
}

/* Read the table for every ingress into ev_tab. Returns how many ingresses
 * have one that is applied; 0, with ev_bad_why set, when an entry was not
 * a plan. An IP host's (`iphost`) is not read here: lane_ev_build(). */
static int ev_build(const int *ingress, const int *bport, const int *iphost, int ning)
{
	const struct omci_class *c171 = find_class(OMCI_ME_EXT_VLAN_TAGGING_OP_CFG_DATA);
	int active = 0, anygood = 0;

	ev_bad_why = 0;
	for (int g = 0; g < 8; g++)
		ev_tab[g].active = ev_tab[g].nskip = 0;
	if (!c171 || !cfg_olt_tagging())
		return 0;
	for (int g = 0; g < ning; g++) {
		struct ev_ing *ev = &ev_tab[g];
		int got = 0;

		if (iphost[g])
			continue;
		ev->nrules = ev->ndrops = ev->nskip = 0;
		ev->ctl.skip_untagged = ev->ctl.untagged_rest = ev->ctl.skip_tagged = 0;
		for (int pass = 0; pass < 2 && !got; pass++) {
			ev->nrules = ev->ndrops = ev->nskip = 0;
			ev->ctl.skip_untagged = ev->ctl.untagged_rest = ev->ctl.skip_tagged = 0;
			for (int i = 0; i < MIB_ROWS; i++) {
				struct mib_row *r = mib_row_at(i);

				if (!r || r->classId != OMCI_ME_EXT_VLAN_TAGGING_OP_CFG_DATA ||
				    !ev_match(c171, r, (uint16_t)ingress[g], (uint16_t)bport[g], pass))
					continue;
				got += ev_read(c171, r, ev, 1);
			}
		}
		/* A discard is an ACL rule, which decides before the classifier:
		 * the priorities of its VID that another entry names are left
		 * out of it, and an overlap nothing orders is not a table to
		 * apply. */
		for (int k = 0; k < ev->ndrops; k++) {
			struct ev_drop *dr = &ev->drops[k];

			for (int i = 0; i < ev->nrules; i++) {
				const char *why = evtocd_drop_shadow(&dr->d, &ev->rules[i].u, &dr->pmask);

				if (why) {
					ev_bad(why, dr->entry, dr->inst);
					break;
				}
			}
		}
		ev->active = got > 0;
		active += ev->active;
		anygood += got;
	}
	/* Not one entry was a plan: that is not a table to apply, and the
	 * reason olt_tag() found is the one to give. A table too long to read
	 * is said here, as olt_tag() reads only the instances on the UNI.
	 * With the S-VLAN TPID at 0x8100 olt_tag() is not asked, so the
	 * reason is the one found here. */
	if (ev_bad_why && !anygood && ev_bad_why != EV_TOO_LONG && !ev_s8100)
		ev_bad_why = 0;
	if (ev_bad_why) {
		for (int g = 0; g < 8; g++)
			ev_tab[g].active = 0;
		return 0;
	}
	return active;
}

/* Whether a table ev_build() applied names EAPOL (EtherType 0x888e) for
 * untagged frames itself (eapol_olt_names). Only the UNI-side ingresses are
 * active here: the IP hosts are read later (lane_ev_build()). */
static int ev_names_eapol(int ning)
{
	for (int g = 0; g < ning; g++)
		for (int i = 0; ev_tab[g].active && i < ev_tab[g].nrules; i++)
			for (int k = 0; k < ev_tab[g].rules[i].u.et_n && k < 2; k++)
				if (ev_tab[g].rules[i].u.et[k] == EAPOL_ETHERTYPE)
					return 1;
	return 0;
}

/* Say what is wrong with the table, once per reason. */
static const char *ev_said_why;
static int ev_said_entry = -1;
static uint16_t ev_said_inst;

static void ev_note_bad(void)
{
	if (ev_bad_why == ev_said_why && ev_bad_entry == ev_said_entry &&
	    ev_bad_inst == ev_said_inst)
		return;
	out_fmt("   ext vlan 171/%04x entry %d: OLT rule not applied (%s), transparent\n",
		(long)ev_bad_inst, (long)ev_bad_entry, ev_bad_why);
	ev_said_why = ev_bad_why;
	ev_said_entry = ev_bad_entry;
	ev_said_inst = ev_bad_inst;
}

/* Say the entries a table that was not refused left out (ev_read(), skip),
 * once, and again only when what was left out changes. The reason is the
 * first one's: one build leaves out for one reason, which one depends on
 * ev_s8100. */
static void ev_note_skip(int ning)
{
	static int said_n, said_entry = -1, said_inst = -1;
	static const char *said_why;
	const char *why = 0;
	int n = 0, entry = -1, inst = -1, active = 0;

	for (int g = 0; g < ning; g++) {
		active |= ev_tab[g].active;
		if (!ev_tab[g].nskip)
			continue;
		if (!n) {
			why = ev_tab[g].skip_why;
			entry = ev_tab[g].skip_entry;
			inst = ev_tab[g].skip_inst;
		}
		n += ev_tab[g].nskip;
	}
	if (n == said_n && entry == said_entry && inst == said_inst && why == said_why)
		return;
	if (n)
		out_fmt("   ext vlan 171/%04x entry %d: %d entr%s left out (%s), %s\n",
			(long)inst, (long)entry, (long)n, n == 1 ? "y" : "ies", why,
			active ? "the rest applied" : "nothing else to apply");
	said_n = n;
	said_entry = entry;
	said_inst = inst;
	said_why = why;
}

/* ---- an IP host's table, on the host lane
 *
 * With OMCI_POTS_PORTS on, the bridge port of the voice IP host is the host
 * lane (iphost_switch_port()), and the class 171 instance that names the IP host
 * (association type 3) or its bridge port (0) says what its frames carry,
 * the voice VLAN. It is read whatever VLAN_CFG_TYPE says: the manual tag is
 * the untagged handoff of the data service, which the voice is not. Each
 * entry is made into what the lane can carry (evtocd_plan_lane()): the router
 * sends the voice tagged, as the OLT sets it, and nothing that comes in
 * untagged is taken. The table's default rules and discards are about the IP
 * host's other frames, which on the lane are other services', so they are
 * not applied there. One entry that cannot go on the lane leaves the table
 * out, said once, and the IP host gets the class 84 rules that name a VID
 * (lane_rule_ok()). */
#define EXTVLAN_ASSOC_IP_HOST 3

static const char *lane_said_why;
static int lane_said_entry = -1;
static uint16_t lane_said_inst;

static int plane_same(const struct evtocd_plane *a, const struct evtocd_plane *b)
{
	return a->in == b->in && a->out == b->out && a->op == b->op &&
	       a->f_vid == b->f_vid && a->f_pri == b->f_pri &&
	       a->vid == b->vid && a->pri == b->pri && a->pri_dscp == b->pri_dscp;
}

static int lane_ev_build(struct ev_ing *ev, uint16_t iphost, uint16_t bport)
{
	const struct omci_class *c171 = find_class(OMCI_ME_EXT_VLAN_TAGGING_OP_CFG_DATA);
	int n = 0;

	ev->active = ev->nrules = ev->ndrops = ev->nskip = 0;
	ev->ctl.skip_untagged = ev->ctl.untagged_rest = ev->ctl.skip_tagged = 0;
	ev_bad_why = 0;
	if (!c171)
		return 0;
	for (int i = 0; i < MIB_ROWS; i++) {
		struct mib_row *r = mib_row_at(i);
		uint32_t type, point;

		if (!r || r->classId != OMCI_ME_EXT_VLAN_TAGGING_OP_CFG_DATA)
			continue;
		type = row_u32(r, c171, 1);
		point = row_u32(r, c171, 7);
		/* No entry is left out on the lane: it carries what the
		 * router sends, and a rule it cannot carry refuses the table
		 * as before. */
		if ((type == EXTVLAN_ASSOC_IP_HOST && point == iphost) ||
		    (type == 0 && point == bport))
			ev_read(c171, r, ev, 0);
	}
	ev->ndrops = 0;
	ev->ctl.skip_untagged = ev->ctl.untagged_rest = ev->ctl.skip_tagged = 0;
	/* Made into lane rules in place; entries that become the same rule
	 * (IPoE and ARP of one VLAN, say) are one. */
	for (int i = 0; i < ev->nrules && !ev_bad_why; i++) {
		struct ev_rule *er = &ev->rules[i];
		const char *why = evtocd_plan_lane(&er->u, &er->dsmode);
		int k;

		if (why) {
			ev_bad(why, er->entry, er->inst);
			break;
		}
		for (k = 0; k < n; k++)
			if (plane_same(&ev->rules[k].u.c, &er->u.c) &&
			    plane_same(&ev->rules[k].u.s, &er->u.s) &&
			    ev->rules[k].u.et_n == er->u.et_n &&
			    ev->rules[k].dsmode == er->dsmode)
				break;
		if (k == n)
			ev->rules[n++] = *er;
	}
	if (ev_bad_why) {
		if (ev_bad_why != lane_said_why || ev_bad_entry != lane_said_entry ||
		    ev_bad_inst != lane_said_inst)
			out_fmt("   ext vlan 171/%04x entry %d: IP host %04x rule not applied on the host lane (%s)\n",
				(long)ev_bad_inst, (long)ev_bad_entry, (long)iphost, ev_bad_why);
		lane_said_why = ev_bad_why;
		lane_said_entry = ev_bad_entry;
		lane_said_inst = ev_bad_inst;
		ev_bad_why = 0;
		ev->nrules = 0;
		return 0;
	}
	ev->nrules = n;
	ev->active = n > 0;
	return ev->active;
}

/* Whether a class 84 rule may go on the host lane for an IP host: one that
 * names the VID, which the router sends tagged. Any other would take frames
 * of every service the lane carries -- untagged, or tagged with any VID. */
static int lane_rule_ok(const char *kind)
{
	return kind == KIND_VID_FILTER || kind == KIND_TCI_FILTER;
}

static void lane_refused(uint16_t bp, uint32_t gem, const char *kind, int iphost)
{
	out_fmt("   [%s] 47/%04x gem %d rule %s: not for IP host %04x, on the host lane it takes every service's frames\n",
		apply_hw ? "hw" : "dry", (long)bp, (long)gem, kind, (long)iphost);
}

/* ---- what one GEM-side bridge port gets of it */

struct ev_out {
	struct omci_vlan_oper us, ds;
	int has_ds;
	int pt;                  /* matches priority-tagged frames (C-VID 0) */
	int untag_add;           /* takes the untagged frames of every EtherType
				  * no entry names and adds a tag: the rule the
				  * EAPOL rules follow (eapol_at_ev()) */
	int vid, pri;            /* the match, for the log */
	uint16_t inst;
	uint8_t entry;
	const char *kind;
};
static struct ev_out ev_outs[EV_OUT_MAX];

/* Whether the class 84 filter of GEM-side port `bp` lets a frame whose
 * outermost tag is (vid, pri), or which has none (vid < 0 and tags 0)
 * through. No filter, an empty list, or a code that bridges everything:
 * everything. */
static int ev_admits(uint16_t bp, int tags, int vid, int pri)
{
	const struct omci_class *c84 = find_class(OMCI_ME_VLAN_TAGGING_FILTER_DATA);
	struct mib_row *vt = c84 ? mib_find(OMCI_ME_VLAN_TAGGING_FILTER_DATA, bp) : 0;
	uint32_t nent, code;
	struct fwdop f;
	uint8_t tbl[24];

	if (!vt)
		return 1;
	nent = row_u32(vt, c84, 3);
	code = cfg_fwdop(bp, row_u32(vt, c84, 2));
	f = fwdop_decode(code);
	/* An empty list admits everything the code leaves to it, but not what
	 * the code itself forwards or discards (bp_rules()). */
	if (!nent && (!f.supported || (f.tagged != FWD_TAG_NONE &&
					!(f.tagged == FWD_TAG_ALL && !f.untagged_fwd))))
		return 1;
	if (!f.supported)
		f = fwdop_decode(FWDOP_MANDATORY);
	if (!tags)
		return f.untagged_fwd;
	if (f.tagged == FWD_TAG_ALL)
		return 1;
	if (f.tagged == FWD_TAG_NONE)
		return 0;
	if (vid < 0 && pri < 0)
		return 1;             /* the frame's own VID is not known here */
	if (nent > 12)
		nent = 12;
	for (unsigned b = 0; b < sizeof tbl; b++)
		tbl[b] = 0;
	attr_value(c84, bp, 1, tbl);
	for (unsigned e = 0; e < nent; e++) {
		int lv = (int)(((unsigned)tbl[2 * e] << 8 | tbl[2 * e + 1]) & 0xfff);
		int lp = tbl[2 * e] >> 5;

		if (f.tagged == FWD_TAG_VID && (vid < 0 || lv == vid))
			return 1;
		if (f.tagged == FWD_TAG_PRI && (pri < 0 || lp == pri))
			return 1;
		if (f.tagged == FWD_TAG_TCI && (vid < 0 || lv == vid) && (pri < 0 || lp == pri))
			return 1;
	}
	return 0;
}

/* The plane of the outermost tag the frame leaves with, or NULL. */
static struct evtocd_plane *ev_outer(struct evtocd_plan *u)
{
	if (u->s.out)
		return &u->s;
	if (u->c.out)
		return &u->c;
	return 0;
}

/* The match a plan names, for the log. */
static void ev_match_of(const struct evtocd_plan *u, int *vid, int *pri)
{
	const struct evtocd_plane *q = u->cmp == EVTOCD_CMP_S ? &u->s : &u->c;

	*vid = q->f_vid;
	*pri = q->f_pri;
}

/* `rest`: the rule is for untagged frames and the table has rules that name
 * an EtherType, which must come first. An entry that names one is a rule for
 * each EtherType (PPPoE is two); the downstream rule undoes the tag by its
 * VID, so it is sent once, with the first. */
static int ev_add_out(int n, const struct ev_rule *er, const struct evtocd_plan *u, int rest)
{
	struct evtocd_plan d;
	const char *dwhy = 0;
	int nrules = u->et_n ? u->et_n : 1;

	for (int k = 0; k < nrules; k++) {
		struct ev_out *o;

		if (n >= EV_OUT_MAX)
			return n;
		o = &ev_outs[n];
		evtocd_plan_oper(u, &o->us);
		if (u->et_n)
			evtocd_oper_ethertype(&o->us, u->et[k]);
		else if (rest)
			evtocd_oper_rest(&o->us);
		o->has_ds = k == 0 && evtocd_plan_ds(u, er->dsmode, &d, &dwhy);
		if (o->has_ds)
			evtocd_plan_oper(&d, &o->ds);
		o->pt = !u->s.in && u->c.in && u->c.f_vid == 0;
		o->untag_add = !u->s.in && !u->c.in && !u->et_n && u->out_tags;
		ev_match_of(u, &o->vid, &o->pri);
		o->inst = er->inst;
		o->entry = er->entry;
		if (u->c.pri_dscp || u->s.pri_dscp)
			o->kind = u->et_n ? "ext-vlan ethertype pri-from-dscp" : "ext-vlan pri-from-dscp";
		else
			o->kind = u->et_n ? "ext-vlan ethertype" : "ext-vlan";
		n++;
	}
	return n;
}

static const char ev_discard_kind[] = "ext-vlan discard";

static int ev_add_drop(int n, const struct ev_drop *dr, int pri)
{
	struct ev_out *o;

	if (n >= EV_OUT_MAX)
		return n;
	o = &ev_outs[n];
	evtocd_drop_oper(&dr->d, pri, &o->us);
	o->has_ds = 0;
	o->pt = 0;
	o->untag_add = 0;
	o->vid = dr->d.vid;
	o->pri = pri;
	o->inst = dr->inst;
	o->entry = dr->entry;
	o->kind = ev_discard_kind;
	return n + 1;
}

/* Rules that tag their frames alike have downstream rules that match the same
 * frames, and the switch applies the first. A rule for priority-tagged frames
 * (C-VID 0) would give them back with a VID 0 tag, where the other rule keeps
 * the tag or removes it: a table that tags VID 0, VID 1033 and untagged
 * frames all as 1033 sent the router its PPPoE replies with VID 0 (odi-oss
 * #560). So such a rule drops its downstream half whenever another rule
 * undoes the same tag, and the frames come back as the other rule says. */
static int ev_tag_eq(const struct omci_vlan *a, const struct omci_vlan *b)
{
	return a->pri == b->pri && a->vid == b->vid && a->tpid == b->tpid;
}

static int ev_filter_eq(const struct omci_vlan_filter *a, const struct omci_vlan_filter *b)
{
	return ev_tag_eq(&a->outer, &b->outer) && ev_tag_eq(&a->inner, &b->inner) &&
	       a->outer_mode == b->outer_mode && a->inner_mode == b->inner_mode &&
	       a->ethertype == b->ethertype;
}

static void ev_yield_pt(int n, int once)
{
	for (int i = 0; i < n; i++) {
		struct ev_out *o = &ev_outs[i];

		if (!o->has_ds || !o->pt)
			continue;
		for (int j = 0; j < n; j++) {
			const struct ev_out *q = &ev_outs[j];

			if (j == i || !q->has_ds || q->pt ||
			    !ev_filter_eq(&q->ds.filter, &o->ds.filter))
				continue;
			o->has_ds = 0;
			if (once)
				out_fmt("   ext vlan 171/%04x entry %d: no downstream rule for priority-tagged frames, entry %d undoes the same tag\n",
					(long)o->inst, (long)o->entry, (long)q->entry);
			break;
		}
	}
}

/* The rules of ingress `g` for one GEM-side port, whose 802.1p mapper sends
 * the priorities in `pmask` (bit n: priority n) to this GEM port, and
 * untagged upstream frames as priority `unmarked`. `once`: this port takes
 * the rules that belong to no GEM port (ev_once()). */
static int ev_for_port(const struct ev_ing *ev, uint16_t bp, unsigned pmask,
		       unsigned unmarked, int once)
{
	int n = 0, has_et = 0;

	for (int i = 0; i < ev->nrules; i++)
		has_et |= ev->rules[i].u.et_n != 0;
	for (int i = 0; i < ev->nrules; i++) {
		const struct ev_rule *er = &ev->rules[i];
		struct evtocd_plan u = er->u;
		struct evtocd_plane *q = ev_outer(&u);
		/* The rule for untagged frames that names no EtherType goes
		 * after the EtherType rows: as REST, in the bottom region. With
		 * VLAN_EAPOL_UNTAGGED on, one that adds a tag goes there in any
		 * table, so that the EAPOL row, in the second layout, ranks
		 * ahead of it; in the ordered region, where it would be with no
		 * EtherType entry, it would take the EAPOL frames first. It
		 * matches the same frames in either place, and on its ingress
		 * nothing else in the bottom region takes untagged frames
		 * (ev_forward_all(), ev_untagged_only()). */
		int rest = !u.et_n && !u.s.in && !u.c.in && (has_et || (eapol_on && u.out_tags));

		if (!u.out_tags) {
			/* Left untagged: it goes where the mapper sends
			 * untagged frames, and is admitted by the untagged half
			 * of FwdOp. */
			if (unmarked < 8 && (pmask >> unmarked & 1u) &&
			    ev_admits(bp, 0, -1, -1))
				n = ev_add_out(n, er, &u, rest);
			continue;
		}
		if (u.out_pri >= 0) {
			if ((pmask >> u.out_pri & 1u) && ev_admits(bp, u.out_tags, u.out_vid, u.out_pri))
				n = ev_add_out(n, er, &u, rest);
			continue;
		}
		/* Its priority is the frame's own. One GEM port for every
		 * priority needs no split; otherwise a rule for each priority
		 * this port carries, which needs the filter to be able to name
		 * it. */
		if (pmask == 0xffu) {
			if (ev_admits(bp, u.out_tags, u.out_vid, -1))
				n = ev_add_out(n, er, &u, rest);
			continue;
		}
		/* A priority from the DSCP is not known until a frame comes,
		 * so a mapper that splits the priorities cannot pick the GEM
		 * port for it. */
		if (q && q->pri_dscp) {
			if (once)
				out_fmt("   ext vlan 171/%04x entry %d: not applied, its priority comes from the DSCP and the mapper splits the priorities over GEM ports\n",
					(long)er->inst, (long)er->entry);
			continue;
		}
		{
			const struct evtocd_plane *oth = q == &u.s ? &u.c : &u.s;

			if (!q || (oth->in && (oth->f_vid >= 0 || oth->f_pri >= 0))) {
				if (once)
					out_fmt("   ext vlan 171/%04x entry %d: not applied, its priorities are split over GEM ports and the rule names another tag\n",
						(long)er->inst, (long)er->entry);
				continue;
			}
		}
		for (int pr = 0; pr < 8; pr++) {
			struct evtocd_plan v = er->u;
			struct evtocd_plane *w = ev_outer(&v);

			if (!(pmask >> pr & 1u) || !ev_admits(bp, v.out_tags, v.out_vid, pr))
				continue;
			w->f_pri = (int8_t)pr;
			v.out_pri = (int8_t)pr;
			v.cmp = w == &v.s ? EVTOCD_CMP_S : EVTOCD_CMP_C;
			n = ev_add_out(n, er, &v, 0);
		}
	}
	ev_yield_pt(n, once);
	/* The discards belong to no GEM port: they are sent once. */
	if (once)
		for (int k = 0; k < ev->ndrops; k++) {
			const struct ev_drop *dr = &ev->drops[k];
			unsigned all = evtocd_drop_all(&dr->d);

			if (dr->pmask == all && dr->d.pri < 0) {
				n = ev_add_drop(n, dr, -1);
				continue;
			}
			for (int pr = 0; pr < 8; pr++)
				if (dr->pmask >> pr & 1u)
					n = ev_add_drop(n, dr, pr);
		}
	return n;
}

/* ------------------------------------------- the multicast tag control
 *
 * Class 309 attribute 16 (../mcastvlan.h) as rules of the multicast bridge
 * ports, in front of the rules the port has from the VLAN keys or class 84
 * (the manual tag's removal, or forward-all). The switch tells multicast
 * from unicast by the VLAN alone, so the treatment goes on the VLANs the
 * profile's access control lists name, and a VLAN a unicast rule of the line
 * names is left to that rule: uc_vids is every VID the unicast rules of this
 * rebuild named, which is why the plan is made when the multicast ports'
 * pass begins. */
static uint8_t uc_vids[MCV_VIDMAP_BYTES];
/* The same, without the VIDs only an extended VLAN discard names. A discard
 * is an upstream ACL row on the UNI ports: it has no downstream row and no
 * VLAN row (bdgconn_derive() is not asked for it, SWITCH.md "Extended VLAN
 * rules"), so a multicast rule on its VID has nothing to share a row with.
 * The multicast tag plan and OMCI_MCAST_VID read this one; the management
 * VLAN list (svc_vids_publish()) reads uc_vids, where a discarded VID is
 * still a VLAN of the OLT. */
static uint8_t uc_row_vids[MCV_VIDMAP_BYTES];

static void uc_mark(const struct omci_vlan_oper *vr, int discard)
{
	mcv_mark(uc_vids, vr);
	if (!discard)
		mcv_mark(uc_row_vids, vr);
}
/* The VLAN (ANI) of the profile's access control rows of this rebuild, which
 * svc_vids_publish() also counts as VLANs of the OLT. */
static uint16_t mc_ani[32];
static int mc_nani;
/* The rule mcast_vid_install() applied in this rebuild (OMCI_MCAST_VID), for
 * svc_vids_publish(); mcast_vid_on is 0 when none was. It is not in uc_vids:
 * mcast_vid_install() reads uc_row_vids to see whether a unicast rule owns the
 * VID. */
static struct mcv_rule mcast_vid_rule;
static int mcast_vid_on;
static struct mcv_out mcv, mcv_said;
static int mcv_said_valid;

/* Whether what the attribute came to differs from what was last logged. */
static int mcv_changed(void)
{
	if (!mcv_said_valid || mcv.type != mcv_said.type || mcv.why != mcv_said.why ||
	    mcv.nrule != mcv_said.nrule || mcv.nskip != mcv_said.nskip)
		return 1;
	for (int i = 0; i < mcv.nrule; i++)
		if (mcv.rule[i].vid != mcv_said.rule[i].vid)
			return 1;
	for (int i = 0; i < mcv.nskip; i++)
		if (mcv.skip[i].vid != mcv_said.skip[i].vid ||
		    mcv.skip[i].why != mcv_said.skip[i].why)
			return 1;
	return 0;
}

static void mcast_tag_plan(void)
{
	uint16_t *ani = mc_ani;
	struct mcv_in in;

	mc_nani = 0;
	mcv_vid0_strip = 1;          /* no profile: the strip the row always had */

	in.force_strip = (custom_mcast & CUSTOM_MCAST_DS_UNTAGGED) != 0 ||
			 mcast_tagstrip();
	in.ani = ani;
	in.unicast = uc_row_vids;
	if (mcast_ds_tag_input(in.tci, ani, 32, &in.nani)) {
		mc_nani = in.nani;
		mcv_vid0_strip = mcv_vid0_strips(in.tci, in.force_strip);
		mcv_plan(&in, &mcv);
	} else {
		mcv.type = MCV_PASS;     /* no profile: nothing to apply */
		mcv.why = 0;
		mcv.nrule = 0;
		mcv.nskip = 0;
	}
	/* Said when it changes, not on every rebuild: a line whose profile
	 * asks for what cannot be done says so once. */
	if (!mcv_changed())
		return;
	mcv_said = mcv;
	mcv_said_valid = 1;
	if (mcv.why)
		out_fmt("   mcast: downstream tag control %d (309 or 65531 attribute 16) not "
			"applied: %s\n", (long)mcv.type, mcv.why);
	for (int i = 0; i < mcv.nskip; i++)
		out_fmt("   mcast: downstream tag control %d, VLAN %d left to the "
			"rules of the line: %s\n", (long)mcv.type, (long)mcv.skip[i].vid,
			mcv.skip[i].why);
}

/* The EAPOL rules of VLAN_EAPOL_UNTAGGED, once, on the GEM port eapol_at
 * names, for every ingress of its bridge, as for the other rules of that port.
 * Returns how many descriptors were installed. */
static int eapol_install(const int *ingress, const int *ingress_bridge,
			 const int *ingress_iphost, int ning)
{
	struct bp_rule rules[3];
	int n, added = 0;

	if (!eapol_on) {
		eapol_said = 0;
		return 0;
	}
	if (!eapol_at.set) {
		eapol_note(eapol_olt_names ? EAPOL_OLT_NAMES :
			   !cfg_olt_tagging() && cfg_manual_vid() < 0 ? EAPOL_NO_RULE_T1 :
			   EAPOL_NO_RULE);
		return 0;
	}
	eapol_note(0);
	n = bp_eapol(rules);
	for (int k = 0; k < n; k++) {
		out_fmt("   [%s] 47/%04x gem %d rule %s vid %d pri %d\n",
			apply_hw ? "hw" : "dry", (long)eapol_at.bp, (long)eapol_at.port,
			rules[k].kind, (long)rules[k].vid, (long)rules[k].pri);
		uc_mark(&rules[k].vr, 0);
		for (int g = 0; g < ning; g++) {
			if (ingress_bridge[g] != eapol_at.bridge)
				continue;
			/* After a class 171 rule: the ingresses whose table put
			 * it there. After the add-tag rule: the ingresses that
			 * got it, the ones whose table is not applied. */
			if (eapol_at.from_ev ? !(eapol_at.ingmask >> g & 1u) :
			    (eapol_at.use_ev && ev_tab[g].active))
				continue;
			if (ingress_iphost[g] && !lane_rule_ok(rules[k].kind)) {
				lane_refused(eapol_at.bp, eapol_at.port, rules[k].kind, ingress[g]);
				continue;
			}
			added += bp_install(ingress[g], eapol_at.port, eapol_at.dir,
					    &rules[k], eapol_at.pmask, eapol_at.unmarked);
		}
	}
	return added;
}

/* Deactivate again the services a rebuild left pending, and only those: a
 * live service is not touched. Returns how many are still pending after it,
 * so the caller knows whether to come back; a dry run just frees them. */
int bdgconn_retry_pending(void)
{
	int left = 0;

	for (int i = 0; i < SERV_MAX; i++) {
		if (servtab[i].in_use != SERV_PENDING)
			continue;
		if (apply_hw) {
			int rc = omci_deactiveBdgConn((uint32_t)i);

			if (rc) {
				out_fmt("   [hw] bridge connection %d deactivate -> %d, still pending\n",
					(long)i, (long)rc);
				left++;
				continue;
			}
		}
		servtab[i].in_use = 0;
	}
	return left;
}

/* The planned table against the one the rebuild started from, sent: what
 * the plan no longer has is withdrawn, then every planned service the
 * driver does not hold byte for byte is sent, in service-id order. A
 * service the plan left as it was is not touched, so a VLAN edit on one
 * service does not interrupt the others. Sending to an id the driver holds
 * replaces its rule, as a merge in bdgconn_add() always has. A withdraw
 * that fails keeps the id as SERV_PENDING; a send that fails gives the id
 * back, after withdrawing what the driver held there. */
static void serv_commit(void)
{
	int kept = 0, sent = 0, gone = 0;

	for (int i = 0; i < SERV_MAX; i++) {
		int rc;

		if (serv_was[i].in_use != 1 || servtab[i].in_use == 1)
			continue;
		rc = omci_deactiveBdgConn((uint32_t)i);
		if (rc) {
			out_fmt("   [hw] bridge connection %d deactivate -> %d, kept pending\n",
				(long)i, (long)rc);
			servtab[i].in_use = SERV_PENDING;
			continue;
		}
		gone++;
	}
	for (int i = 0; i < SERV_MAX; i++) {
		struct omci_bdgconn scratch;
		const uint8_t *a = (const uint8_t *)&servtab[i];
		const uint8_t *b = (const uint8_t *)&serv_was[i];
		unsigned k = 0;
		int rc;

		if (servtab[i].in_use != 1)
			continue;
		if (serv_was[i].in_use == 1) {
			while (k < OMCI_BDGCONN_LEN && a[k] == b[k])
				k++;
			if (k == OMCI_BDGCONN_LEN) {
				kept++;
				continue;
			}
		}
		scratch = servtab[i];
		rc = omci_activeBdgConn(&scratch);
		out_fmt("   [hw] bdgconn serv %d us %d ds %d unimask %d -> %d\n",
			(long)i, (long)servtab[i].us_flow, (long)servtab[i].ds_flow,
			(long)servtab[i].uni_mask, (long)rc);
		if (rc != 0) {
			servtab[i].in_use = 0;
			if (serv_was[i].in_use == 1 && omci_deactiveBdgConn((uint32_t)i))
				servtab[i].in_use = SERV_PENDING;
		} else {
			sent++;
		}
		sys_nanosleep(0, 1000 * 1000);    /* 1 ms between sends, as the stock daemon paces them */
	}
	out_fmt("   [hw] bridge connections sent: %d, unchanged and not sent: %d, withdrawn: %d\n",
		(long)sent, (long)kept, (long)gone);
}

static int plan_ning, plan_added;
static int bdgconn_plan(void);

/* ------------------------------------- the VLANs of the OLT, for the management VLAN
 *
 * Every VID the bridge rules of this rebuild name (uc_vids: the filters, the
 * tags they add or rewrite to, the tag a rule leaves on the PON side) plus
 * the multicast VLANs of the profile, as a list written to the odi_switch
 * parameter service_vids. The driver keeps the management VLAN (MGMT_VLAN)
 * off the switch while its VID is in the list, so a VLAN the OLT uses for a
 * service is never trapped to the CPU nor dropped from the PON. The list is
 * written after every rebuild, empty included, so the rules come back by
 * themselves when the service goes. A kernel without the parameter refuses
 * the write: nothing is guarded then, and nothing is said. */
const char *mgmt_param_dir = "/sys/module/odi_switch/parameters";

#define SVC_LIST_MAX 4000

static int mgmt_param_path(char *p, int max, const char *name)
{
	int n = 0;

	for (const char *s = mgmt_param_dir; *s && n < max - 1; s++)
		p[n++] = *s;
	if (n && p[n - 1] != '/' && n < max - 1)
		p[n++] = '/';
	for (const char *s = name; *s && n < max - 1; s++)
		p[n++] = *s;
	p[n] = 0;
	return n;
}

static int svc_has(const uint8_t *map, unsigned vid)
{
	return vid >= 1 && vid <= 4094 && (map[vid >> 3] >> (vid & 7) & 1u);
}

/* The VIDs of `map` as "2,100-110"; whole entries only, so a list too long
 * for `max` ends early and says so (*cut). */
static int svc_list(const uint8_t *map, char *out, int max, int *cut)
{
	int n = 0;

	*cut = 0;
	for (unsigned v = 1; v <= 4094; v++) {
		unsigned end;
		char t[16];
		int k = 0;

		if (!svc_has(map, v))
			continue;
		for (end = v; end < 4094 && svc_has(map, end + 1); end++)
			;
		if (n)
			t[k++] = ',';
		{
			char d[6];
			int i = 0;
			unsigned x = v;

			do { d[i++] = (char)('0' + x % 10); x /= 10; } while (x);
			while (i)
				t[k++] = d[--i];
			if (end > v) {
				t[k++] = '-';
				x = end;
				do { d[i++] = (char)('0' + x % 10); x /= 10; } while (x);
				while (i)
					t[k++] = d[--i];
			}
		}
		if (n + k >= max) {
			*cut = 1;
			break;
		}
		for (int i = 0; i < k; i++)
			out[n++] = t[i];
		v = end;
	}
	out[n] = 0;
	return n;
}

/* The management VLAN the switch keeps out because a service of the OLT holds
 * its VID (odi_switch.mgmt_vlan_clash), 0 when none or when the driver has no
 * such parameter. */
unsigned mgmt_vlan_clash(void)
{
	char path[160], b[16];
	unsigned v = 0;
	long fd, r;

	mgmt_param_path(path, sizeof path, "mgmt_vlan_clash");
	fd = sys_open(path, O_RDONLY);
	if (fd < 0)
		return 0;
	r = sys_read((int)fd, b, sizeof b - 1);
	sys_close((int)fd);
	for (int i = 0; i < r && b[i] >= '0' && b[i] <= '9'; i++)
		v = v * 10 + (unsigned)(b[i] - '0');
	return v;
}

static void svc_vids_publish(void)
{
	static uint8_t svc[MCV_VIDMAP_BYTES];
	static char list[SVC_LIST_MAX + 2];
	char path[160], b[16];
	int n, cut, want = 0;
	long fd;

	for (unsigned i = 0; i < sizeof svc; i++)
		svc[i] = uc_vids[i];
	/* A multicast rule names the VLAN it matches and, for a replace or an
	 * add, the one it writes: the stream reaches the host port on that one,
	 * so mcv_mark() counts both, as for the unicast rules. */
	for (int k = 0; k < mcv.nrule; k++) {
		if (mcv.rule[k].vid >= 1 && mcv.rule[k].vid <= 4094)
			svc[mcv.rule[k].vid >> 3] |= (uint8_t)(1u << (mcv.rule[k].vid & 7));
		mcv_mark(svc, &mcv.rule[k].vr);
	}
	/* The OMCI_MCAST_VID rule, when it was applied: its VID is the one the
	 * stream reaches the host port on. */
	if (mcast_vid_on) {
		if (mcast_vid_rule.vid >= 1 && mcast_vid_rule.vid <= 4094)
			svc[mcast_vid_rule.vid >> 3] |= (uint8_t)(1u << (mcast_vid_rule.vid & 7));
		mcv_mark(svc, &mcast_vid_rule.vr);
	}
	for (int k = 0; k < mcv.nskip; k++)
		if (mcv.skip[k].vid >= 1 && mcv.skip[k].vid <= 4094)
			svc[mcv.skip[k].vid >> 3] |= (uint8_t)(1u << (mcv.skip[k].vid & 7));
	for (int k = 0; k < mc_nani; k++)
		if (mc_ani[k] >= 1 && mc_ani[k] <= 4094)
			svc[mc_ani[k] >> 3] |= (uint8_t)(1u << (mc_ani[k] & 7));

	n = svc_list(svc, list, SVC_LIST_MAX, &cut);
	out_fmt("   [%s] service VIDs: %s%s\n", apply_hw ? "hw" : "dry",
		n ? list : "none", cut ? " (list cut)" : "");
	if (!apply_hw)
		return;

	list[n++] = '\n';
	mgmt_param_path(path, sizeof path, "service_vids");
	fd = sys_open(path, O_WRONLY | O_TRUNC);
	if (fd < 0)
		return;
	if (sys_write((int)fd, list, (unsigned long)n) != n) {
		sys_close((int)fd);
		return;
	}
	if (sys_close((int)fd) < 0)
		return;

	/* The driver took the list. What it did with the VID asked for is its
	 * own business; the line below says what the owner should know. */
	mgmt_param_path(path, sizeof path, "mgmt_vlan");
	fd = sys_open(path, O_RDONLY);
	if (fd >= 0) {
		long r = sys_read((int)fd, b, sizeof b - 1);

		sys_close((int)fd);
		for (int i = 0; i < r && b[i] >= '0' && b[i] <= '9'; i++)
			want = want * 10 + (b[i] - '0');
	}
	if (want && svc_has(svc, (unsigned)want))
		ev_mgmt_vlan((unsigned)want, "suspended");
	else
		ev_mgmt_vlan((unsigned)want, "resumed");
}

void bdgconn_rebuild(void)
{
	int rc;

	/* Every service in servtab, not a list this process kept beside it:
	 * snapshot_load restores servtab, so a resumed omcid has the services
	 * of the last one here and would have had an empty list. The plan
	 * starts from a free table; serv_was keeps what the driver holds, for
	 * serv_commit() to compare against. A slot left SERV_PENDING by a
	 * deactivate that failed (a netlink send lost before the kernel ran
	 * it) still has its rule in the switch: the deactivate is tried again
	 * first, and while it fails the slot stays owned, so the plan does not
	 * hand its id out. Freeing it would forget a rule that a shrunk plan
	 * never replaces. No conn_dirty for a failure: bdgconn_retry_pending()
	 * tries again on its own, paced by the main loop. A dry run sends
	 * nothing and builds the whole table again. */
	for (int i = 0; i < SERV_MAX; i++) {
		serv_was[i] = servtab[i];
		if (servtab[i].in_use == SERV_PENDING && apply_hw) {
			int rc = omci_deactiveBdgConn((uint32_t)i);

			if (rc) {
				out_fmt("   [hw] bridge connection %d deactivate -> %d, kept pending\n",
					(long)i, (long)rc);
				serv_was[i].in_use = 0;
				continue;
			}
		}
		servtab[i].in_use = 0;
		serv_was[i].in_use = serv_was[i].in_use == 1;
	}
	if (!apply_hw) {
		if (bdgconn_plan() == 0) {
			out_fmt("   [dry] bridge connections rebuilt: %d ingress x gem = %d\n",
				(long)plan_ning, (long)plan_added);
			svc_vids_publish();
		}
		return;
	}
	serv_plan = 1;
	rc = bdgconn_plan();
	serv_plan = 0;
	serv_commit();
	if (rc == 0) {
		out_fmt("   [hw] bridge connections rebuilt: %d ingress x gem = %d\n",
			(long)plan_ning, (long)plan_added);
		svc_vids_publish();
	}
}

/* OMCI_MCAST_VID: the multicast GEM an OLT creates (class 281) and never
 * attaches to a bridge port of TP type 6. Nothing above then builds a rule
 * for it, the switch has no row for its frames and drops them (its
 * classifier has no GEM match: a row compares tags, never the GEM port).
 * With the key set, each such class 281 instance gets one downstream-only
 * connection to every UNI-side ingress, matching the key VID alone and
 * forwarding the frames as they come, plus the VLAN row of that VID with the
 * UNI and PON ports as members (the driver writes both from the one
 * descriptor, as for the multicast tag rules). Nothing goes upstream, the CPU
 * port is in neither the rule nor the row, and a class 281 that a TP type 6
 * port points to is left to the rules of that port. A key set to a VID that a
 * unicast rule of the line also names is not applied: that rule already owns
 * the VID. Returns how many descriptors were installed. */
static int mcast_vid_bad_said;
/* The VID a unicast rule owned at the last rebuild, 0 for none: the line is
 * said once per VID, and again when the key names another VID a unicast rule
 * also owns. */
static int mcast_vid_skip_said;

static int mcast_vid_install(const struct omci_class *c47, const struct omci_class *c281,
			     const struct omci_class *c268, const int *ingress,
			     const int *ingress_iphost, int ning)
{
	struct mcv_rule rule;
	int vid = cfg_mcast_vid(), added = 0, skipped = 0;

	if (!vid) {
		if (cfg_mcast_vid_bad() && !mcast_vid_bad_said)
			out("   mcast: OMCI_MCAST_VID is not a VID 2 to 4094, ignored\n");
		mcast_vid_bad_said = cfg_mcast_vid_bad();
		mcast_vid_skip_said = 0;
		return 0;
	}
	mcast_vid_bad_said = 0;
	mcv_vid_pass((unsigned)vid, &rule);
	for (int i = 0; i < MIB_ROWS; i++) {
		struct mib_row *m = mib_row_at(i), *ctp;
		uint32_t port, dir;
		int bridged = 0;

		if (!m || m->classId != OMCI_ME_MCAST_GEM_IW_TP)
			continue;
		for (int k = 0; k < MIB_ROWS && !bridged; k++) {
			struct mib_row *r = mib_row_at(k);

			bridged = r && r->classId == OMCI_ME_MAC_BRIDGE_PORT_CFG_DATA &&
				  row_u32(r, c47, 3) == 6 &&
				  row_u32(r, c47, 4) == m->inst;
		}
		if (bridged)
			continue;
		ctp = mib_find(OMCI_ME_GEM_PORT_CTP, (uint16_t)row_u32(m, c281, 1));
		if (!ctp)
			continue;
		port = row_u32(ctp, c268, 1);
		dir = row_u32(ctp, c268, 3);
		if (!(dir & OMCI_DIR_DS))
			continue;
		if (uc_row_vids[vid >> 3] >> (vid & 7) & 1u) {
			if (mcast_vid_skip_said != vid && !skipped)
				out_fmt("   mcast: OMCI_MCAST_VID %d is a VLAN of a unicast rule of "
					"the line, not applied\n", (long)vid);
			skipped = vid;
			continue;
		}
		out_fmt("   [%s] 281/%04x gem %d rule %s vid %d pri %d\n",
			apply_hw ? "hw" : "dry", (long)m->inst, (long)port,
			rule.kind, (long)rule.vid, -1L);
		for (int g = 0; g < ning; g++) {
			if (ingress_iphost[g])
				continue;
			if (bdgconn_add(ingress[g], (uint16_t)port, OMCI_DIR_DS, &rule.vr) >= 0) {
				added++;
				mcast_vid_rule = rule;
				mcast_vid_on = 1;
			}
		}
	}
	mcast_vid_skip_said = skipped;
	return added;
}

static int bdgconn_plan(void)
{
	const struct omci_class *c47 = find_class(OMCI_ME_MAC_BRIDGE_PORT_CFG_DATA);
	const struct omci_class *c266 = find_class(OMCI_ME_GEM_IW_TP);
	const struct omci_class *c268 = find_class(OMCI_ME_GEM_PORT_CTP);
	const struct omci_class *c281 = find_class(OMCI_ME_MCAST_GEM_IW_TP);
	const struct omci_class *c84 = find_class(OMCI_ME_VLAN_TAGGING_FILTER_DATA);
	const struct omci_class *c130 = find_class(OMCI_ME_DOT1P_MAPPER_SERVICE_PROFILE);
	int ingress[8], ingress_bridge[8], ingress_bport[8], ingress_iphost[8];
	int ning = 0, added = 0, mvid, nev = 0;

	for (unsigned i = 0; i < sizeof uc_vids; i++)
		uc_vids[i] = uc_row_vids[i] = 0;
	mcast_vid_on = 0;
	if (!c47 || !c266 || !c268 || !c281 || !c84)
		return -1;
	for (int i = 0; i < MIB_ROWS && ning < 8; i++) {
		struct mib_row *r = mib_row_at(i);
		uint32_t tp;

		if (!r || r->classId != OMCI_ME_MAC_BRIDGE_PORT_CFG_DATA)
			continue;
		tp = row_u32(r, c47, 3);
		/* Ethernet UNI, VEIP; and with phone ports on, the voice IP host,
		 * whose bridge port is the host lane (iphost_switch_port()). Any
		 * other IP host's bridge port, and every one with the key off,
		 * gets no rule, as in the stock stack, where it is the CPU port
		 * and the PON isolation cuts it anyway. */
		if ((tp == 1 || tp == 11 ||
		     (tp == MBPCD_TP_IP_HOST && pots_ports &&
		      iphost_is_voice((uint16_t)row_u32(r, c47, 4)))) &&
		    ning < 8) {
			ingress_bridge[ning] = (int)row_u32(r, c47, 1);
			ingress_bport[ning] = r->inst;
			ingress_iphost[ning] = tp == MBPCD_TP_IP_HOST;
			ingress[ning++] = (int)row_u32(r, c47, 4);
		}
	}
	/* The manual tag, gated on VLAN_CFG_TYPE and VLAN_MANU_MODE as the
	 * stock stack gates it (cfgstore.c); -1 builds no manual tag. */
	mvid = cfg_manual_vid();
	eapol_on = cfg_eapol_untagged();
	eapol_at.set = 0;
	eapol_olt_names = 0;
	tag_pri = vlanCfg.pri;
	tag_from_olt = 0;
	olt_tagged_pass = 0;
	for (int g = 0; g < 8; g++)
		ev_tab[g].active = 0;
	/* Read for every rebuild: a replay of the svlan verb can clear it
	 * under a running omcid (procparse.h, pp_stag8100()). Only the class
	 * 171 tables are planned by it. */
	ev_s8100 = stag8100_now() == 1;
	ev_note_s8100(ev_s8100);
	if (mvid < 0) {
		const char *why = 0;

		/* With the S-VLAN TPID at 0x8100 the one shape is planned with
		 * the rest of the table, where its added tag is the S-tag that
		 * the PON reads, not the C-tag of the manual rule. */
		mvid = ev_s8100 ? -1 : olt_tag(&tag_pri, &why);
		tag_from_olt = mvid >= 0;
		if (mvid < 0) {
			/* The one shape was not there; the whole table, entry by
			 * entry, may still be. */
			nev = ev_build(ingress, ingress_bport, ingress_iphost, ning);
			eapol_olt_names = nev && ev_names_eapol(ning);
			if (!ev_bad_why)
				ev_note_skip(ning);
			if (nev)
				olt_note(0);
			else if (ev_bad_why)
				ev_note_bad();
			else if (why)
				olt_note(why);
		}
		/* No class 171 applied: the OLT may say it in class 78. Built
		 * as the manual tag is (tag_from_olt stays 0). */
		if (mvid < 0 && !nev)
			mvid = me78_tag(&tag_pri);
	}
	/* The loop above set the first ning entries. */
	for (int g = 0; g < ning; g++)
		/* cppcheck-suppress uninitvar */
		if (ingress_iphost[g])
			lane_ev_build(&ev_tab[g], (uint16_t)ingress[g], (uint16_t)ingress_bport[g]);
	{
		int lane_ev = 0;

		for (int g = 0; g < ning; g++)
			lane_ev |= ingress_iphost[g] && ev_tab[g].active;
		/* The manual tag only (tag_from_olt: the class 171 path). */
		any_pri_on = any_pri_note(tag_from_olt ? -1 : mvid,
					  c84_pri_filter(), lane_ev);
	}
	/* Service ids are classifier priority. OEM installs the configured
	 * untagged service first, the other unicast services in reverse MIB order,
	 * and the broad downstream multicast rule last. */
	for (int pass = 0; pass < 3; pass++) {
		if (pass == 2) {
			/* After every unicast port, before the multicast plan
			 * reads the unicast VIDs. */
			added += eapol_install(ingress, ingress_bridge, ingress_iphost,
					       ning);
			mcast_tag_plan();
		}
		for (int i = 0; i < MIB_ROWS; i++) {
			int row = pass == 1 ? MIB_ROWS - 1 - i : i;
			struct mib_row *r = mib_row_at(row), *iw, *ctp, *mapper = 0;
			struct mib_row *tgt_iw[8];
			int tgt_pbit[8], ntgt = 0;
			unsigned tgt_pmask[8];   /* the priorities each target carries */
			uint32_t tpType;

			if (!r || r->classId != OMCI_ME_MAC_BRIDGE_PORT_CFG_DATA)
				continue;
			tpType = row_u32(r, c47, 3);
			if ((pass < 2 && tpType != 3 && tpType != MBPCD_TP_GEM_IWTP) ||
			    (pass == 2 && tpType != 6))
				continue;
			/* TPType 3 ("802.1p mapper", G.988): ISP1 points TPPointer at
			 * the GEM IW TP (mapper via ServProPtr), ISP2 at the mapper. One
			 * connection per distinct IW TP, with its p-bit when exactly
			 * one lands on it, VID-only when several do. */
			/* TPType 5 ("GEM interworking TP", G.988): the port names the
			 * GEM IW TP itself, with no mapper, so one connection with no
			 * p-bit. Seen on a line in 2026-10: skipping it left the stick
			 * with no service at all (provision_end services=0). An IW TP
			 * with interworking option 6 is the downstream broadcast GEM,
			 * which apply_qos.c programs as the broadcast flow instead. */
			if (tpType == MBPCD_TP_GEM_IWTP) {
				iw = mib_find(OMCI_ME_GEM_IW_TP, (uint16_t)row_u32(r, c47, 4));
				if (iw && row_u32(iw, c266, 2) != 6) {
					tgt_iw[0] = iw; tgt_pbit[0] = -1; tgt_pmask[0] = 0xffu; ntgt = 1;
				}
			} else if (tpType == 3) {
				uint16_t ptr = (uint16_t)row_u32(r, c47, 4);

				iw = mib_find(OMCI_ME_GEM_IW_TP, ptr);
				/* ISP3 points TPPointer at the mapper, as G.988 says, and
				 * also has a GEM IW TP of the same instance id (the
				 * mapper's p-bit 0 one), with the priorities spread over
				 * eight GEM ports. Taking the IW TP builds the p-bit 0
				 * GEM alone, and what the OLT sends on the others is
				 * dropped (on ISP3, DHCP on p-bit 5 and ARP on 7). A
				 * mapper of that id naming another IW TP decides it is
				 * the mapper. */
				mapper = mib_find(OMCI_ME_DOT1P_MAPPER_SERVICE_PROFILE, ptr);
				if (iw && mapper) {
					int other = 0;

					for (int pri = 0; pri < 8; pri++) {
						uint32_t id = row_u32(mapper, c130, 2 + pri);

						if (id != 0 && id != 0xffff && id != ptr)
							other = 1;
					}
					if (other)
						iw = 0;
				}
				if (iw) {
					int pbit = -1;
					unsigned pmask = 0xffu;

					mapper = mib_find(OMCI_ME_DOT1P_MAPPER_SERVICE_PROFILE, (uint16_t)row_u32(iw, c266, 3));
					if (mapper) {
						int matches = 0;

						pmask = 0;
						for (int pri = 0; pri < 8; pri++)
							if (row_u32(mapper, c130, 2 + pri) == iw->inst) {
								pbit = pri;
								matches++;
								pmask |= 1u << pri;
							}
						if (matches != 1)
							pbit = -1;
					}
					tgt_iw[0] = iw; tgt_pbit[0] = pbit; tgt_pmask[0] = pmask; ntgt = 1;
				} else if ((mapper = mib_find(OMCI_ME_DOT1P_MAPPER_SERVICE_PROFILE, ptr)) != 0) {
					for (int pri = 0; pri < 8; pri++) {
						uint32_t id = row_u32(mapper, c130, 2 + pri);
						int k;

						if (id == 0 || id == 0xffff)
							continue;
						/* The first ntgt entries are set. */
						for (k = 0; k < ntgt; k++)
							/* cppcheck-suppress uninitvar */
							if (tgt_iw[k]->inst == id)
								break;
						if (k < ntgt) {
							tgt_pbit[k] = -1;    /* several p-bits: VID only */
							tgt_pmask[k] |= 1u << pri;
							continue;
						}
						iw = mib_find(OMCI_ME_GEM_IW_TP, (uint16_t)id);
						if (!iw || ntgt >= 8)
							continue;
						tgt_iw[ntgt] = iw; tgt_pbit[ntgt] = pri; tgt_pmask[ntgt] = 1u << pri; ntgt++;
					}
					/* All eight on one IW TP is the plain service, not a
					 * p-bit 0 service. */
					if (ntgt == 1) {
						tgt_pbit[0] = -1;
						tgt_pmask[0] = 0xffu;
					}
				}
			} else {
				iw = mib_find(OMCI_ME_MCAST_GEM_IW_TP, (uint16_t)row_u32(r, c47, 4));
				if (iw) {
					tgt_iw[0] = iw; tgt_pbit[0] = -1; tgt_pmask[0] = 0xffu; ntgt = 1;
				}
			}
			/* The owner of untagged upstream frames is the mapper
			 * default priority when its unmarked-frame option (attribute
			 * 10) is 1. With the DSCP option the priority would come from
			 * the DSCP mapping, which these rules cannot express: priority
			 * 0 is assumed. */
			unsigned unmarked = mapper && row_u32(mapper, c130, 10) == 1 ?
					    row_u32(mapper, c130, 12) : 0;
			int splits = mapper_splits(mapper, c130);
			int once = ev_once(mapper, c130, unmarked, tgt_iw, ntgt);

			for (int t = 0; t < ntgt; t++) {
			struct bp_rule rules[BP_RULES_MAX];
			/* The priorities bp_install() and ev_for_port() hold this
			 * target to: all of them unless the mapper really splits. */
			unsigned split_pmask = splits ? tgt_pmask[t] : 0xffu;
			uint32_t port, dir;
			int nrules, manual, use_ev, plain = 0;

			iw = tgt_iw[t];
			ctp = mib_find(OMCI_ME_GEM_PORT_CTP, (uint16_t)row_u32(iw, tpType == 6 ? c281 : c266, 1));
			if (!ctp)
				continue;
			port = row_u32(ctp, c268, 1);
			dir = row_u32(ctp, c268, 3);
			nrules = bp_rules(r->inst, tgt_pbit[t], mvid, dir, rules, &manual, 0);
			if (tpType != 6 && ((pass == 0 && !manual) ||
					    (pass == 1 && manual)))
				continue;
			/* An ingress with its class 171 table applied gets the
			 * table's rules and what is left of the class 84 ones
			 * (ev_for_port()); the others the rules above. */
			use_ev = 0;
			if (tpType != 6 && (dir & OMCI_DIR_US))
				for (int g = 0; g < ning; g++)
					if (ev_tab[g].active &&
					    ingress_bridge[g] == (int)row_u32(r, c47, 1))
						use_ev++;
			for (int g = 0; g < ning; g++)
				if (ingress_bridge[g] == (int)row_u32(r, c47, 1) &&
				    !(use_ev && ev_tab[g].active))
					plain++;
			/* A multicast port: the profile's tag control first, on
			 * the VLANs it names; the port's own rules below take
			 * every other frame. Downstream only, as the port is. */
			for (int k = 0; tpType == 6 && k < mcv.nrule; k++) {
				out_fmt("   [%s] 47/%04x gem %d rule %s vid %d pri %d\n",
					apply_hw ? "hw" : "dry", (long)r->inst, (long)port,
					mcv.rule[k].kind, (long)mcv.rule[k].vid, -1L);
				for (int g = 0; g < ning; g++) {
					int id;

					if (ingress_bridge[g] != (int)row_u32(r, c47, 1))
						continue;
					id = bdgconn_add(ingress[g], (uint16_t)port, OMCI_DIR_DS,
							 &mcv.rule[k].vr);
					if (id >= 0)
						added++;
				}
			}
			for (int k = 0; k < nrules && (!use_ev || plain); k++) {
			int got = 0;

			out_fmt("   [%s] 47/%04x gem %d rule %s vid %d pri %d\n",
				apply_hw ? "hw" : "dry", (long)r->inst, (long)port,
				rules[k].kind, (long)rules[k].vid, (long)rules[k].pri);
			if (tpType != 6)
				uc_mark(&rules[k].vr, 0);
			for (int g = 0; g < ning; g++) {
				/* Only ingresses of the SAME bridge. Two bridges are
				 * covered only by the ISP2 fixture in QEMU; every stick
				 * seen has one. */
				if (ingress_bridge[g] != (int)row_u32(r, c47, 1))
					continue;
				if (use_ev && ev_tab[g].active)
					continue;
				if (ingress_iphost[g] && !lane_rule_ok(rules[k].kind)) {
					lane_refused(r->inst, port, rules[k].kind, ingress[g]);
					continue;
				}
				got += bp_install(ingress[g], (uint16_t)port, dir,
						  &rules[k], split_pmask, unmarked);
			}
			added += got;
			/* The add-tag rule whose upstream row went in last takes
			 * the untagged frames up; the EAPOL rules follow it. The
			 * test is the one bp_install() makes for them. */
			if (rules[k].kind == KIND_MANUAL_ADD && got && (dir & OMCI_DIR_US) &&
			    (split_pmask == 0xffu ||
			     (tag_pri < 8 && (split_pmask & (1u << tag_pri))))) {
				eapol_at.set = 1;
				eapol_at.from_ev = 0;
				eapol_at.bp = r->inst;
				eapol_at.bridge = (int)row_u32(r, c47, 1);
				eapol_at.use_ev = use_ev;
				eapol_at.port = (uint16_t)port;
				eapol_at.dir = dir;
				eapol_at.pmask = split_pmask;
				eapol_at.unmarked = unmarked;
			}
			}                        /* rules of this target */
			for (int g = 0; use_ev && g < ning; g++) {
				struct ev_ing *ev = &ev_tab[g];
				struct bp_rule rest[BP_RULES_MAX];
				int nout, nrest, mf;

				if (!ev->active || ingress_bridge[g] != (int)row_u32(r, c47, 1))
					continue;
				nout = ev_for_port(ev, r->inst, split_pmask, unmarked, t == once);
				for (int k = 0; k < nout; k++) {
					const struct ev_out *o = &ev_outs[k];
					int id;

					out_fmt("   [%s] 47/%04x gem %d rule %s vid %d pri %d\n",
						apply_hw ? "hw" : "dry", (long)r->inst, (long)port,
						o->kind, (long)o->vid, (long)o->pri);
					uc_mark(&o->us, o->kind == ev_discard_kind);
					if (o->has_ds)
						uc_mark(&o->ds, 0);
					id = bdgconn_add(ingress[g], (uint16_t)port, OMCI_DIR_US, &o->us);
					if (id >= 0)
						added++;
					/* The rule that tags the untagged frames, whose
					 * upstream row went in: the EAPOL rules follow
					 * the last one (eapol_at). */
					if (id >= 0 && o->untag_add && eapol_on && !eapol_olt_names &&
					    (dir & OMCI_DIR_US) && !ingress_iphost[g])
						eapol_at_ev(r->inst, (int)row_u32(r, c47, 1),
							    (uint16_t)port, dir, unmarked, g);
					if (o->has_ds && (dir & OMCI_DIR_DS)) {
						id = bdgconn_add(ingress[g], (uint16_t)port, OMCI_DIR_DS, &o->ds);
						if (id >= 0)
							added++;
					}
				}
				nrest = bp_rules(r->inst, tgt_pbit[t], mvid, dir, rest, &mf, &ev->ctl);
				for (int k = 0; k < nrest; k++) {

					if (ingress_iphost[g] && !lane_rule_ok(rest[k].kind)) {
						lane_refused(r->inst, port, rest[k].kind, ingress[g]);
						continue;
					}
					out_fmt("   [%s] 47/%04x gem %d rule %s vid %d pri %d\n",
						apply_hw ? "hw" : "dry", (long)r->inst, (long)port,
						rest[k].kind, (long)rest[k].vid, (long)rest[k].pri);
					uc_mark(&rest[k].vr, 0);
					added += bp_install(ingress[g], (uint16_t)port, dir,
							    &rest[k], split_pmask, unmarked);
				}
			}
			}                        /* targets of this bridge port */
		}
	}
	added += mcast_vid_install(c47, c281, c268, ingress, ingress_iphost, ning);
	plan_ning = ning;
	plan_added = added;
	return 0;
}

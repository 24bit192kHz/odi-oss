// SPDX-FileCopyrightText: 2026 Andre Ziviani
// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * odi_switch_port.c -- port and L2 leaves: L2 ageing (cmd 62), the UNI PHY
 * auto-negotiation (cmd 30), the port force select (cmd 32), the flood
 * mask (cmd 64), and the PAUSE policy and the 1000BASE-X auto-negotiation
 * of the host port.
 * odi_switch_dal.h has the contract, docs/SWITCH.md#command-leaves the
 * capture each sequence reproduces.
 */
#include "odi_switch_dal.h"
#include "odi_switch_reg.h"

/* The three UNI PHY registers cmd 30 reads and writes, named by their
 * indirect PHY address: their fields are not decoded.
 */
#define ODI_SW_PHY_ADDR_A400		0xa400U
#define ODI_SW_PHY_ADDR_A408		0xa408U
#define ODI_SW_PHY_ADDR_A412		0xa412U

void odi_sw_l2_aging_set(uint32_t age_spd, uint32_t linkdown_ageout)
{
	uint32_t reg = odi_reg_read(ODI_SW_L2_LOOKUP_SETUP_OFF);

	reg = ODI_SW_L2_LOOKUP_SETUP_AGE_TICKS_SET(reg, age_spd);
	reg = ODI_SW_L2_LOOKUP_SETUP_AGE_ON_LINK_DOWN_SET(reg, linkdown_ageout);
	odi_reg_write(ODI_SW_L2_LOOKUP_SETUP_OFF, reg);
}

void odi_sw_port_autoneg_get(void)
{
	uint32_t reg;

	reg = ODI_SW_PHY_ACCESS_CMD_START_SET(0, 1);
	reg = ODI_SW_PHY_ACCESS_CMD_ADDRESS_SET(reg, ODI_SW_PHY_ADDR_A400);
	odi_reg_write(ODI_SW_PHY_ACCESS_CMD_OFF, reg);
	odi_reg_write(ODI_SW_PHY_ACCESS_CMD_OFF, reg);

	reg = ODI_SW_PHY_ACCESS_CMD_ADDRESS_SET(reg, ODI_SW_PHY_ADDR_A408);
	odi_reg_write(ODI_SW_PHY_ACCESS_CMD_OFF, reg);
	reg = ODI_SW_PHY_ACCESS_CMD_ADDRESS_SET(reg, ODI_SW_PHY_ADDR_A412);
	odi_reg_write(ODI_SW_PHY_ACCESS_CMD_OFF, reg);

	reg = ODI_SW_PHY_ACCESS_CMD_ADDRESS_SET(reg, ODI_SW_PHY_ADDR_A400);
	odi_reg_write(ODI_SW_PHY_ACCESS_CMD_OFF, reg);
	odi_reg_write(ODI_SW_PHY_ACCESS_CMD_OFF, reg);

	reg = ODI_SW_PHY_ACCESS_CMD_ADDRESS_SET(reg, ODI_SW_PHY_ADDR_A408);
	odi_reg_write(ODI_SW_PHY_ACCESS_CMD_OFF, reg);
	reg = ODI_SW_PHY_ACCESS_CMD_ADDRESS_SET(reg, ODI_SW_PHY_ADDR_A412);
	odi_reg_write(ODI_SW_PHY_ACCESS_CMD_OFF, reg);
}

/* The caller runs odi_sw_port_autoneg_get() first, in the same command,
 * as the capture does; the read command on a400 before its write is in
 * the capture too.
 */
void odi_sw_port_autoneg_set(uint32_t reg_a408, uint32_t reg_a412, uint32_t reg_a400)
{
	uint32_t cmd;

	odi_reg_write(ODI_SW_PHY_ACCESS_DATA_OFF, ODI_SW_PHY_ACCESS_DATA_WRITE_DATA_SET(0, reg_a408));
	cmd = ODI_SW_PHY_ACCESS_CMD_WRITE_SET(0, 1);
	cmd = ODI_SW_PHY_ACCESS_CMD_START_SET(cmd, 1);
	cmd = ODI_SW_PHY_ACCESS_CMD_ADDRESS_SET(cmd, ODI_SW_PHY_ADDR_A408);
	odi_reg_write(ODI_SW_PHY_ACCESS_CMD_OFF, cmd);

	odi_reg_write(ODI_SW_PHY_ACCESS_DATA_OFF, ODI_SW_PHY_ACCESS_DATA_WRITE_DATA_SET(0, reg_a412));
	cmd = ODI_SW_PHY_ACCESS_CMD_WRITE_SET(0, 1);
	cmd = ODI_SW_PHY_ACCESS_CMD_START_SET(cmd, 1);
	cmd = ODI_SW_PHY_ACCESS_CMD_ADDRESS_SET(cmd, ODI_SW_PHY_ADDR_A412);
	odi_reg_write(ODI_SW_PHY_ACCESS_CMD_OFF, cmd);

	cmd = ODI_SW_PHY_ACCESS_CMD_START_SET(0, 1);
	cmd = ODI_SW_PHY_ACCESS_CMD_ADDRESS_SET(cmd, ODI_SW_PHY_ADDR_A400);
	odi_reg_write(ODI_SW_PHY_ACCESS_CMD_OFF, cmd);

	odi_reg_write(ODI_SW_PHY_ACCESS_DATA_OFF, ODI_SW_PHY_ACCESS_DATA_WRITE_DATA_SET(0, reg_a400));
	cmd = ODI_SW_PHY_ACCESS_CMD_WRITE_SET(0, 1);
	cmd = ODI_SW_PHY_ACCESS_CMD_START_SET(cmd, 1);
	cmd = ODI_SW_PHY_ACCESS_CMD_ADDRESS_SET(cmd, ODI_SW_PHY_ADDR_A400);
	odi_reg_write(ODI_SW_PHY_ACCESS_CMD_OFF, cmd);
}

bool odi_sw_host_pause;

/* The stock firmware's port admin enable, as its OMCI layer reaches it for
 * a port with no forced ability: a lock forces the LINK ability to down,
 * the value first and then its select bit; an unlock clears the select bit
 * and the port follows its PHY or SerDes again. Field writes of bit 4 only,
 * so the host-port TX_PAUSE force (below) and anything else forced is kept.
 * The capture's unlock is this read and write on a word that held 0.
 */
void odi_sw_port_admin_set(uint32_t port, int enable)
{
	uint32_t reg;

	/* A forced host port (odi_sw_host_forced) has no SerDes link for the
	 * port to fall back to: an unlock that cleared the select bit would
	 * leave it with none. Lock and unlock move the forced LINK value
	 * instead, the value first, and the select bit stays set.
	 */
	if (port == ODI_SW_HOST_PORT && odi_sw_host_forced) {
		reg = odi_reg_read(ODI_SW_PORT_FORCE_ABILITY(port));
		odi_reg_write(ODI_SW_PORT_FORCE_ABILITY(port),
			      ODI_SW_PORT_FORCE_ABILITY_LINK_SET(reg, enable ? 1U : 0U));
		reg = odi_reg_read(ODI_SW_PORT_FORCE_SELECT(port));
		odi_reg_write(ODI_SW_PORT_FORCE_SELECT(port), ODI_SW_PORT_FORCE_SELECT_LINK_SET(reg, 1U));
		return;
	}
	if (!enable) {
		reg = odi_reg_read(ODI_SW_PORT_FORCE_ABILITY(port));
		odi_reg_write(ODI_SW_PORT_FORCE_ABILITY(port), ODI_SW_PORT_FORCE_ABILITY_LINK_SET(reg, 0));
	}
	reg = odi_reg_read(ODI_SW_PORT_FORCE_SELECT(port));
	odi_reg_write(ODI_SW_PORT_FORCE_SELECT(port), ODI_SW_PORT_FORCE_SELECT_LINK_SET(reg, enable ? 0U : 1U));
}

/* PAUSE toward the host on, three ways:
 * - off (host_pause N): TX_PAUSE forced to 0.
 * - negotiated (host_pause Y, Fiber 1G or 2500BASE-X): the select bit
 *   clear, the value 0; the port runs on what its PCS reports.
 * - forced on (host_pause Y in HiSGMII, that is the port forced with the
 *   PCS auto-negotiation on): TX_PAUSE forced to 1. In HiSGMII the port
 *   read TX_PAUSE 0 with the select bit clear (PORT_ABILITY(0) 0x16 on a
 *   2IY3 behind a 2.5G media converter), and sent PAUSE only once forced;
 *   2500BASE-X read 1 with the select bit clear on the same stick, so it
 *   keeps the negotiated way.
 */
static bool odi_sw_host_pause_forced_on(void)
{
	return odi_sw_host_pause && odi_sw_host_forced && odi_sw_host_autoneg;
}

void odi_sw_host_pause_apply(void)
{
	bool forced_on = odi_sw_host_pause_forced_on();
	uint32_t reg;

	/* The value first, then the select, so the port never runs with a
	 * stale forced value; the value is 0 unless forced on.
	 */
	reg = odi_reg_read(ODI_SW_PORT_FORCE_ABILITY(ODI_SW_HOST_PORT));
	reg = ODI_SW_PORT_FORCE_ABILITY_TX_PAUSE_SET(reg, forced_on ? 1 : 0);
	odi_reg_write(ODI_SW_PORT_FORCE_ABILITY(ODI_SW_HOST_PORT), reg);

	reg = odi_reg_read(ODI_SW_PORT_FORCE_SELECT(ODI_SW_HOST_PORT));
	reg = ODI_SW_PORT_FORCE_SELECT_TX_PAUSE_SET(reg, (odi_sw_host_pause && !forced_on) ? 0 : 1);
	odi_reg_write(ODI_SW_PORT_FORCE_SELECT(ODI_SW_HOST_PORT), reg);

	reg = odi_reg_read(ODI_SW_PORT_ABILITY(ODI_SW_HOST_PORT));
	ODI_SW_LOG("host port PAUSE toward the host %s: ability 0x%03x (link %u, tx pause %u, rx pause %u)\n",
		   forced_on ? "forced on" : odi_sw_host_pause ? "negotiated" : "off", (unsigned int)reg,
		   (unsigned int)ODI_SW_PORT_ABILITY_LINK_UP_GET(reg),
		   (unsigned int)ODI_SW_PORT_ABILITY_TX_PAUSE_GET(reg),
		   (unsigned int)ODI_SW_PORT_ABILITY_RX_PAUSE_GET(reg));
}

bool odi_sw_host_forced;

/* The host port forced the way a stock HSGQ stick runs it, read off one:
 * PORT_FORCE_ABILITY(0) 0x16 (link up, full duplex, 1000 Mbit/s) and
 * PORT_FORCE_SELECT(0) 0xfff (every field forced). In 2500BASE-X and
 * HiSGMII the 1000BASE-X PCS reports no link to the port, so without the
 * force the port never has one. The value first, then the select, as the
 * admin lock writes them.
 *
 * Forcing saves the two words as they were; leaving the force puts them
 * back, so Fiber 1G after a trial of another mode holds the registers a
 * boot leaves. Two bits are not taken from the saved words: TX_PAUSE,
 * which the PAUSE policy owns (applied again after either way), and LINK,
 * which carries the admin lock (cmd 32: forced LINK 0 with its select bit
 * set). A lock is kept across both directions: forcing a locked port
 * writes LINK 0 into the forced value, and leaving the force keeps the
 * LINK select bit and value 0 of a port locked meanwhile; an unlocked port
 * gets its LINK select bit clear, and the saved LINK value back.
 */
#define ODI_SW_HOST_FORCED_ABILITY	0x016U
#define ODI_SW_HOST_FORCED_SELECT	0xfffU

static uint32_t odi_sw_host_forced_saved_ability;
static uint32_t odi_sw_host_forced_saved_select;
static bool odi_sw_host_forced_saved;

void odi_sw_host_forced_apply(void)
{
	uint32_t ability = odi_reg_read(ODI_SW_PORT_FORCE_ABILITY(ODI_SW_HOST_PORT));
	uint32_t select = odi_reg_read(ODI_SW_PORT_FORCE_SELECT(ODI_SW_HOST_PORT));
	uint32_t locked = ODI_SW_PORT_FORCE_SELECT_LINK_GET(select) &&
			  !ODI_SW_PORT_FORCE_ABILITY_LINK_GET(ability);

	if (odi_sw_host_forced) {
		if (!odi_sw_host_forced_saved) {
			odi_sw_host_forced_saved_ability = ability;
			odi_sw_host_forced_saved_select = select;
			odi_sw_host_forced_saved = true;
		}
		odi_reg_write(ODI_SW_PORT_FORCE_ABILITY(ODI_SW_HOST_PORT),
			      ODI_SW_PORT_FORCE_ABILITY_LINK_SET(ODI_SW_HOST_FORCED_ABILITY, locked ? 0U : 1U));
		odi_reg_write(ODI_SW_PORT_FORCE_SELECT(ODI_SW_HOST_PORT), ODI_SW_HOST_FORCED_SELECT);
	} else {
		ability = odi_sw_host_forced_saved ? odi_sw_host_forced_saved_ability : ability;
		select = odi_sw_host_forced_saved ? odi_sw_host_forced_saved_select : 0U;
		if (locked)
			ability = ODI_SW_PORT_FORCE_ABILITY_LINK_SET(ability, 0U);
		odi_reg_write(ODI_SW_PORT_FORCE_ABILITY(ODI_SW_HOST_PORT), ability);
		odi_reg_write(ODI_SW_PORT_FORCE_SELECT(ODI_SW_HOST_PORT),
			      ODI_SW_PORT_FORCE_SELECT_LINK_SET(select, locked));
		odi_sw_host_forced_saved = false;
	}
	odi_sw_host_pause_apply();
	ODI_SW_LOG("host port %s%s: force ability 0x%03x, force select 0x%03x, ability 0x%03x\n",
		   odi_sw_host_forced ? "forced (link up, 1000 full duplex)" : "follows its SerDes",
		   locked ? ", admin locked" : "",
		   (unsigned int)odi_reg_read(ODI_SW_PORT_FORCE_ABILITY(ODI_SW_HOST_PORT)),
		   (unsigned int)odi_reg_read(ODI_SW_PORT_FORCE_SELECT(ODI_SW_HOST_PORT)),
		   (unsigned int)odi_reg_read(ODI_SW_PORT_ABILITY(ODI_SW_HOST_PORT)));
}

void odi_sw_host_forced_set(bool on, bool mapped)
{
	if (!on && !odi_sw_host_forced)
		return;
	odi_sw_host_forced = on;
	if (mapped)
		odi_sw_host_forced_apply();
}

bool odi_sw_pon_isolate = true;

/* The PON port isolated from the CPU side, both ways, with
 * odi_sw_pon_isolate:
 * - the PON port's mask loses the CPU port and every extension port (the
 *   CPU side): a frame that enters from the PON may be forwarded to the
 *   UNIs only, whatever the L2 lookup, a flood mask or a classifier row
 *   decides;
 * - the CPU port's mask loses the PON port: a frame the CPU sends that the
 *   switch forwards by lookup (a broadcast, an unknown unicast) never
 *   leaves by the PON. The OMCI replies are not forwarded by lookup: they
 *   carry PORT_SEL and the PON port mask (odi_omci.c), a directed TX, which
 *   the vendor forwarding engine filters by isolation in software because
 *   the hardware does not (docs/SWITCH.md#pon-port-isolation). The frames
 *   of the IP stack carry a host-port mask (odi_nic_stack_tx_mask()), so
 *   this half only matters should the switch forward those by lookup.
 * Without it the bits are set again, the all-open reset value. Ports 2
 * and 3 share the word: one read-modify-write. Ingress from the UNIs is
 * untouched: the host reaches the CPU and the fibre.
 */
#define ODI_SW_PON_PORT			2U
#define ODI_SW_CPU_PORT			3U
#define ODI_SW_ISOLATION_CPU_SIDE	(0x7f0U | (1U << ODI_SW_CPU_PORT))	/* extension ports, CPU port */
#define ODI_SW_ISOLATION_PON		(1U << ODI_SW_PON_PORT)
/* The two ports share one word, so the apply is one write. */
typedef char odi_sw_pon_cpu_share_a_word[(ODI_SW_PORT_ISOLATION(ODI_SW_PON_PORT) ==
					 ODI_SW_PORT_ISOLATION(ODI_SW_CPU_PORT)) ? 1 : -1];

void odi_sw_pon_isolate_apply(void)
{
	uint32_t off = ODI_SW_PORT_ISOLATION(ODI_SW_PON_PORT);
	uint32_t pon_item = ODI_SW_PON_PORT % 2U, cpu_item = ODI_SW_CPU_PORT % 2U;
	uint32_t reg, pon, cpu;

	reg = odi_reg_read(off);
	pon = ODI_SW_PORT_ISOLATION_EGRESS_GET(reg, pon_item);
	cpu = ODI_SW_PORT_ISOLATION_EGRESS_GET(reg, cpu_item);
	if (odi_sw_pon_isolate) {
		pon &= ~ODI_SW_ISOLATION_CPU_SIDE;
		cpu &= ~ODI_SW_ISOLATION_PON;
	} else {
		pon |= ODI_SW_ISOLATION_CPU_SIDE;
		cpu |= ODI_SW_ISOLATION_PON;
	}
	reg = ODI_SW_PORT_ISOLATION_EGRESS_SET(reg, pon_item, pon);
	reg = ODI_SW_PORT_ISOLATION_EGRESS_SET(reg, cpu_item, cpu);
	odi_reg_write(off, reg);

	reg = odi_reg_read(off);
	pon = ODI_SW_PORT_ISOLATION_EGRESS_GET(reg, pon_item);
	cpu = ODI_SW_PORT_ISOLATION_EGRESS_GET(reg, cpu_item);
	ODI_SW_LOG("PON port isolation %s: the PON port forwards to 0x%03x%s, the CPU port to 0x%03x%s\n",
		   odi_sw_pon_isolate ? "on" : "off", (unsigned int)pon,
		   (pon & ODI_SW_ISOLATION_CPU_SIDE) ? " (the CPU included)" : " (never the CPU)",
		   (unsigned int)cpu,
		   (cpu & ODI_SW_ISOLATION_PON) ? " (the PON included)" : " (never the PON by lookup)");
}

/* SA_MOVED (0x01c000), two bits a port: what the switch does with a frame
 * whose source MAC is a learned row on another port. 0 (the reset value
 * and the stock image's) moves the row to the port the frame came in by;
 * 1 drops the frame and leaves the row where it is. Set to 1 on the PON
 * port and on the UNI, so whichever side learned a MAC first keeps it:
 *  - PON: no host moves from the UNI to the fibre, but a frame the OLT
 *    reflects, or one forged there, carrying a host's source MAC would
 *    otherwise move that host's row to the PON port, and traffic to the
 *    host would then be switched toward the fibre. Another open
 *    implementation measured that on a reflecting OLT (pings failed both
 *    ways until the PON port was set to 1).
 *  - UNI: on an SFP stick a MAC from the fibre side never legitimately
 *    appears behind the one UNI, but a router that floods an OLT frame back
 *    out of its SFP port (an IGMP query, odi-oss #369) made the switch learn
 *    the OLT MAC on the UNI, and the PON field then dropped every frame of
 *    that MAC from the fibre until the row aged out (about 250 s). The
 *    reflected frame is dropped here instead and the row stays on the PON.
 *    A MAC whose row has already aged out of the PON is still learned from
 *    such a frame; the field only protects a row that is there.
 * A static row (the pin of a stick MAC on the CPU port) is not moved either
 * way, as the other implementation reads it; this setting is a second guard
 * there. The CPU port and the unused port 1 stay at move. One read-modify-write, only
 * when a field differs.
 */
#define ODI_SW_SA_MOVED_OFF		0x1c000U
#define ODI_SW_SA_MOVED_DROP		1U
#define ODI_SW_SA_MOVED_UNI_PORT	0U

void odi_sw_sa_moved_apply(void)
{
	uint32_t pon = 2U * ODI_SW_PON_PORT, uni = 2U * ODI_SW_SA_MOVED_UNI_PORT;
	uint32_t mask = (3U << pon) | (3U << uni);
	uint32_t want = (ODI_SW_SA_MOVED_DROP << pon) | (ODI_SW_SA_MOVED_DROP << uni);
	uint32_t reg = odi_reg_read(ODI_SW_SA_MOVED_OFF);

	if ((reg & mask) != want)
		odi_reg_write(ODI_SW_SA_MOVED_OFF, (reg & ~mask) | want);
	ODI_SW_LOG("SA_MOVED 0x%08x: a frame from the PON port or the UNI with a source MAC learned on another port is dropped, the row stays\n",
		   (unsigned int)odi_reg_read(ODI_SW_SA_MOVED_OFF));
}

/* A line whose S-tag and C-tag both carry TPID 0x8100 (odi-oss #586). The
 * switch recognises an S-tag by the primary S-VLAN TPID, and only on a port
 * in S-VLAN uplink mode. With the primary TPID at 0x8100 and the UNI out
 * of uplink mode, the UNI sees the host tag as a C-tag and the classifier
 * can put an S-tag in front of it (and take it off downstream) with the
 * TPID the OLT uses. The PON port stays an uplink. Opt-in: on a line with
 * one 0x8100 tag, every downstream frame was dropped at the PON port with
 * the TPID at 0x8100, whatever the uplink bit.
 *
 * Not touched when off, except to put back what a previous setting or an
 * earlier run left: a register that already holds the default is not
 * written. The UNI is switch port 0 (ODI_SW_HOST_PORT).
 */
/* SVLAN_TPID_CFG (0x0230cc, not a named register in regnames.txt). The low half is the primary S-VLAN TPID (0x88a8
 * on a stick that has not been touched), the high half the second TPID
 * (reads 0x8100, disabled: 0x0230c8 reads 0). Only the primary is written.
 */
#define ODI_SW_SVLAN_TPID_CFG_OFF	0x230ccU
#define ODI_SW_SVLAN_TPID_PRIMARY_MASK	0xffffU
#define ODI_SW_STAG_TPID_DEFAULT	0x88a8U
#define ODI_SW_STAG_TPID_8100		0x8100U
/* The PON port, switch port 2: it must stay an S-VLAN uplink. */
#define ODI_SW_STAG_PON_PORT		2U

bool odi_sw_stag8100;
bool odi_sw_stag8100_active;

void odi_sw_stag8100_apply(void)
{
	uint32_t tpid0 = odi_reg_read(ODI_SW_SVLAN_TPID_CFG_OFF);
	uint32_t up0 = odi_reg_read(ODI_SW_SVLAN_UPLINK_PORTS_BASE);
	uint32_t want_tpid = (tpid0 & ~ODI_SW_SVLAN_TPID_PRIMARY_MASK) |
			     (odi_sw_stag8100 ? ODI_SW_STAG_TPID_8100 : ODI_SW_STAG_TPID_DEFAULT);
	uint32_t want_up = ODI_SW_SVLAN_UPLINK_PORTS_UPLINK_SET(up0, ODI_SW_HOST_PORT,
								odi_sw_stag8100 ? 0U : 1U);
	uint32_t tpid, up;

	/* The PON port has to be an uplink for this setting to mean anything.
	 * After the svlan verb of /proc/odi_init, SVLAN_UPLINK_PORTS is 0 and
	 * the UNI bit would already read as wanted, so the readback below would
	 * pass with the PON port not an uplink. Only a switch_init replay sets
	 * the uplink bits again; until then nothing is written. */
	if (odi_sw_stag8100 && !(up0 & (1U << ODI_SW_STAG_PON_PORT))) {
		odi_sw_stag8100_active = false;
		ODI_SW_WARN("S-VLAN TPID 0x8100 not applied: SVLAN_UPLINK_PORTS 0x%x has the PON port out of uplink mode (run switch_init); registers untouched\n",
			    (unsigned int)up0);
		return;
	}

	if (odi_sw_stag8100) {
		if (tpid0 != want_tpid)
			odi_reg_write(ODI_SW_SVLAN_TPID_CFG_OFF, want_tpid);
		if (up0 != want_up)
			odi_reg_write(ODI_SW_SVLAN_UPLINK_PORTS_BASE, want_up);
	} else {
		if (up0 != want_up)
			odi_reg_write(ODI_SW_SVLAN_UPLINK_PORTS_BASE, want_up);
		if (tpid0 != want_tpid)
			odi_reg_write(ODI_SW_SVLAN_TPID_CFG_OFF, want_tpid);
	}
	tpid = odi_reg_read(ODI_SW_SVLAN_TPID_CFG_OFF);
	up = odi_reg_read(ODI_SW_SVLAN_UPLINK_PORTS_BASE);
	if (tpid == want_tpid && up == want_up) {
		odi_sw_stag8100_active = odi_sw_stag8100;
		if (tpid0 != want_tpid || up0 != want_up)
			ODI_SW_LOG("S-VLAN TPID 0x8100 %s: SVLAN_TPID_CFG 0x%08x -> 0x%08x, SVLAN_UPLINK_PORTS 0x%x -> 0x%x\n",
				   odi_sw_stag8100 ? "on" : "off (defaults put back)", (unsigned int)tpid0,
				   (unsigned int)tpid, (unsigned int)up0, (unsigned int)up);
		return;
	}
	/* The readback differs: undo, and say the setting did not take. */
	odi_sw_stag8100_active = false;
	odi_reg_write(ODI_SW_SVLAN_UPLINK_PORTS_BASE, up0);
	odi_reg_write(ODI_SW_SVLAN_TPID_CFG_OFF, tpid0);
	ODI_SW_WARN("S-VLAN TPID 0x8100 not applied: SVLAN_TPID_CFG read 0x%08x (wanted 0x%08x), SVLAN_UPLINK_PORTS 0x%x (wanted 0x%x); both put back\n",
		    (unsigned int)tpid, (unsigned int)want_tpid, (unsigned int)up, (unsigned int)want_up);
}

bool odi_sw_host_autoneg = true;

/* Only the AUTONEG bit of the PCS control word moves; speed (1000) and
 * duplex (full) stay as the Fiber 1G mode set left them, so clearing it
 * leaves the PCS forced to 1000BASE-X full duplex. Turning it back on
 * also sets AUTONEG_RESTART (self-clearing), so the PCS negotiates again
 * at once rather than at the next loss of sync. Nothing is written when
 * the bit already holds the wanted value: a write that restarts the
 * negotiation would flap a working link.
 */
void odi_sw_host_autoneg_apply(void)
{
	uint32_t before, reg;

	before = odi_reg_read(ODI_SW_HOST_FIBER_CTRL_OFF);
	if (ODI_SW_HOST_FIBER_CTRL_AUTONEG_GET(before) == (odi_sw_host_autoneg ? 1U : 0U)) {
		ODI_SW_LOG("host port auto-negotiation already %s: control 0x%04x\n",
			   odi_sw_host_autoneg ? "on" : "off (forced 1000BASE-X full duplex)",
			   (unsigned int)before);
		return;
	}
	reg = ODI_SW_HOST_FIBER_CTRL_AUTONEG_SET(before, odi_sw_host_autoneg ? 1U : 0U);
	reg = ODI_SW_HOST_FIBER_CTRL_AUTONEG_RESTART_SET(reg, odi_sw_host_autoneg ? 1U : 0U);
	odi_reg_write(ODI_SW_HOST_FIBER_CTRL_OFF, reg);
	ODI_SW_LOG("host port auto-negotiation %s: control 0x%04x -> 0x%04x, ability 0x%03x\n",
		   odi_sw_host_autoneg ? "on" : "off (forced 1000BASE-X full duplex)",
		   (unsigned int)before, (unsigned int)reg,
		   (unsigned int)odi_reg_read(ODI_SW_PORT_ABILITY(ODI_SW_HOST_PORT)));
}

uint32_t odi_sw_host_link_up(void)
{
	return ODI_SW_PORT_ABILITY_LINK_UP_GET(odi_reg_read(ODI_SW_PORT_ABILITY(ODI_SW_HOST_PORT)));
}

static uint32_t odi_sw_l2_flood_reg(uint32_t type)
{
	switch (type) {
	case ODI_SW_FLOOD_BCAST:
		return ODI_SW_FLOOD_BCAST_PORTS_BASE;
	case ODI_SW_FLOOD_UNKN_MCAST:
		return ODI_SW_FLOOD_UNKN_MCAST_PORTS_BASE;
	default:
		return ODI_SW_FLOOD_UNKN_UCAST_PORTS_BASE;
	}
}

uint32_t odi_sw_l2_flood_mask_get(uint32_t type)
{
	return odi_reg_read(odi_sw_l2_flood_reg(type));
}

/* One word holds the bit of every port. The stock SDK writes it once per
 * port, each a field write of that port's bit, so the capture shows the
 * same word four times; the host replay compares the repeat count too.
 */
void odi_sw_l2_flood_mask_set(uint32_t type, uint32_t mask)
{
	unsigned int i;

	for (i = 0; i < ODI_SW_PORT_COUNT; i++)
		odi_reg_write(odi_sw_l2_flood_reg(type), mask);
}

/* ---- UNI limits: learning depth (cmd 53) and rates (cmd 67) --------------
 *
 * Addresses read on a stick and checked against another open implementation's
 * measurements of the same chip (docs/SWITCH.md#uni-limits). They are local
 * to this file, like the PHY addresses above: the names in odi_switch_hw.h
 * are held to the diag register table, and these are not in it.
 *
 *   0x017008 + 4 * (p / 2)  learn limit, 11 bits at 11 * (p % 2); reads
 *                           0x00220440 on a stick (1088 for ports 0 and 1)
 *   0x020010 + 0x400 * p    ingress meter: bits 20..2 rate in 8 kbit/s,
 *                           bit 1 flow control, which stays as it is
 *   0x02d804 + 4 * p        egress shaper: bits 19..1 rate in 8 kbit/s
 *   0x02d8b8                port 0 shaper, second register: bits 18..0 the
 *                           same rate in 16 kbit/s, bit 19 the 2.5G override
 */
#define ODI_SW_L2_LEARN_LIMIT_BASE	0x17008U
#define ODI_SW_L2_LEARN_LIMIT_MASK	0x7ffU
#define ODI_SW_UNI_POLICE_BASE		0x20010U
#define ODI_SW_UNI_POLICE_PORT_STRIDE	0x400U
#define ODI_SW_UNI_SHAPE_BASE		0x2d804U
#define ODI_SW_UNI_SHAPE_PORT0_2ND	0x2d8b8U
#define ODI_SW_UNI_SHAPE_2ND_MASK	0x3ffffU

uint32_t odi_sw_l2_aging_ticks_get(void)
{
	return ODI_SW_L2_LOOKUP_SETUP_AGE_TICKS_GET(odi_reg_read(ODI_SW_L2_LOOKUP_SETUP_OFF));
}

static uint32_t learn_limit_reg(uint32_t port)
{
	return ODI_SW_L2_LEARN_LIMIT_BASE + 4U * (port / 2U);
}

uint32_t odi_sw_l2_learn_limit_get(uint32_t port)
{
	unsigned int sh = 11U * (port % 2U);

	return (odi_reg_read(learn_limit_reg(port)) >> sh) & ODI_SW_L2_LEARN_LIMIT_MASK;
}

void odi_sw_l2_learn_limit_set(uint32_t port, uint32_t limit)
{
	unsigned int sh = 11U * (port % 2U);
	uint32_t reg = odi_reg_read(learn_limit_reg(port));

	reg = (reg & ~(ODI_SW_L2_LEARN_LIMIT_MASK << sh)) |
	      ((limit & ODI_SW_L2_LEARN_LIMIT_MASK) << sh);
	odi_reg_write(learn_limit_reg(port), reg);
}

static uint32_t uni_police_reg(uint32_t port)
{
	return ODI_SW_UNI_POLICE_BASE + ODI_SW_UNI_POLICE_PORT_STRIDE * port;
}

uint32_t odi_sw_uni_police_get(uint32_t port)
{
	return (odi_reg_read(uni_police_reg(port)) >> 2) & ODI_SW_UNI_RATE_NONE;
}

void odi_sw_uni_police_set(uint32_t port, uint32_t units)
{
	uint32_t reg = odi_reg_read(uni_police_reg(port));

	reg = (reg & ~(ODI_SW_UNI_RATE_NONE << 2)) | ((units & ODI_SW_UNI_RATE_NONE) << 2);
	odi_reg_write(uni_police_reg(port), reg);
}

uint32_t odi_sw_uni_shape_get(uint32_t port)
{
	return (odi_reg_read(ODI_SW_UNI_SHAPE_BASE + 4U * port) >> 1) & ODI_SW_UNI_RATE_NONE;
}

void odi_sw_uni_shape_set(uint32_t port, uint32_t units)
{
	uint32_t reg = odi_reg_read(ODI_SW_UNI_SHAPE_BASE + 4U * port);

	reg = (reg & ~(ODI_SW_UNI_RATE_NONE << 1)) | ((units & ODI_SW_UNI_RATE_NONE) << 1);
	odi_reg_write(ODI_SW_UNI_SHAPE_BASE + 4U * port, reg);
	if (port == ODI_SW_HOST_PORT) {
		/* Rounded up, so the smallest rate is not 0, and capped at the
		 * reset value of the field so "none" stays exactly that. */
		uint32_t half = (units + 1U) / 2U;
		uint32_t second = odi_reg_read(ODI_SW_UNI_SHAPE_PORT0_2ND);

		if (half > ODI_SW_UNI_SHAPE_2ND_MASK)
			half = ODI_SW_UNI_SHAPE_2ND_MASK;
		second = (second & ~ODI_SW_UNI_SHAPE_2ND_MASK) | half;
		odi_reg_write(ODI_SW_UNI_SHAPE_PORT0_2ND, second);
	}
}

/* ---- Storm control and the meter pool (cmd 59 and 60) --------------------
 *
 * Register facts from another open implementation's measurements of the same
 * chip; the broadcast class of port 0 was then measured on a stick of this
 * tree, the other classes were not (docs/SWITCH.md#storm-control):
 *
 *   0x017048 / 0x017058  broadcast: enable (bit p), meter select (4 bits at
 *                        4p)
 *   0x017044 / 0x017054  multicast, the same layout
 *   0x017040 / 0x017050  unknown unicast, the same layout
 *   0x025004 + 8m        meter m high word, bits 18..0 the rate
 *   0x025008 + 8m        meter m low word, bits 16..1 the bucket, bit 17 the
 *                        unit (1 counts packets)
 *   0x025084             one latched bit a meter, set when it drops a frame,
 *                        cleared by writing a one
 *
 * Every meter reads rate 0x7ffff and bucket 0x3fff out of reset: no limit.
 * Packet mode is the one measured to drop a storm class (broadcast, on a
 * stick of this tree); a byte-mode meter bound to a class set its latch without
 * a drop being seen, which is why the unit here is a packet and not a byte.
 */
#define ODI_SW_STORM_EN_BASE(c)		((c) == ODI_SW_STORM_UC ? 0x17040U : \
					 (c) == ODI_SW_STORM_MC ? 0x17044U : 0x17048U)
#define ODI_SW_STORM_SEL_BASE(c)	(ODI_SW_STORM_EN_BASE(c) + 0x10U)
#define ODI_SW_METER_HI(m)		(0x25004U + 8U * (m))
#define ODI_SW_METER_LO(m)		(0x25008U + 8U * (m))
#define ODI_SW_METER_EXCEEDED		0x25084U
#define ODI_SW_METER_LO_BURST_SHIFT	1U
#define ODI_SW_METER_LO_BURST_MASK	(0xffffU << 1)
#define ODI_SW_METER_LO_PACKET		(1U << 17)
#define ODI_SW_METER_BURST_DEFAULT	0x3fffU

/* Meter 15 is not the pool: module load sets it to rate 0x1388 (5000) in
 * packet mode (low word 0x00027fff, tools/regtrace/tables/modload.txt, the
 * writes of 0x00025080 and 0x0002507c), the meter the CPU port queues are
 * limited against. A storm class bound to it, or a reset of it, would change
 * that limit, so the pool never hands it out and never writes it.
 */
#define ODI_SW_METER_RESERVED		(1U << 15)

static uint32_t odi_sw_meter_used;	/* bit m: the pool holds meter m */

/* Forget the pool without writing: a test, or a module starting over. */
void odi_sw_meter_pool_reset(void)
{
	odi_sw_meter_used = 0;
}

static void meter_reset(uint32_t meter)
{
	uint32_t hi = odi_reg_read(ODI_SW_METER_HI(meter));
	uint32_t lo = odi_reg_read(ODI_SW_METER_LO(meter));

	hi = (hi & ~ODI_SW_METER_RATE_MAX) | ODI_SW_METER_RATE_MAX;
	lo = (lo & ~(ODI_SW_METER_LO_BURST_MASK | ODI_SW_METER_LO_PACKET)) |
	     (ODI_SW_METER_BURST_DEFAULT << ODI_SW_METER_LO_BURST_SHIFT);
	odi_reg_write(ODI_SW_METER_HI(meter), hi);
	odi_reg_write(ODI_SW_METER_LO(meter), lo);
}

int odi_sw_meter_alloc(void)
{
	uint32_t m;

	for (m = 0; m < ODI_SW_METER_COUNT; m++) {
		if ((odi_sw_meter_used | ODI_SW_METER_RESERVED) & (1U << m))
			continue;
		odi_sw_meter_used |= 1U << m;
		meter_reset(m);
		odi_reg_write(ODI_SW_METER_EXCEEDED, 1U << m);
		return (int)m;
	}
	return -1;
}

void odi_sw_meter_free(uint32_t meter)
{
	if (meter >= ODI_SW_METER_COUNT || (ODI_SW_METER_RESERVED & (1U << meter)))
		return;
	meter_reset(meter);
	odi_sw_meter_used &= ~(1U << meter);
}

void odi_sw_meter_pps_set(uint32_t meter, uint32_t pps)
{
	uint32_t hi, lo;

	if (meter >= ODI_SW_METER_COUNT || (ODI_SW_METER_RESERVED & (1U << meter)))
		return;
	hi = odi_reg_read(ODI_SW_METER_HI(meter));
	lo = odi_reg_read(ODI_SW_METER_LO(meter));
	hi = (hi & ~ODI_SW_METER_RATE_MAX) | (pps & ODI_SW_METER_RATE_MAX);
	lo = (lo & ~ODI_SW_METER_LO_BURST_MASK) | ODI_SW_METER_LO_PACKET |
	     (ODI_SW_METER_BURST_DEFAULT << ODI_SW_METER_LO_BURST_SHIFT);
	odi_reg_write(ODI_SW_METER_HI(meter), hi);
	odi_reg_write(ODI_SW_METER_LO(meter), lo);
}

uint32_t odi_sw_meter_pps_get(uint32_t meter)
{
	return odi_reg_read(ODI_SW_METER_HI(meter)) & ODI_SW_METER_RATE_MAX;
}

uint32_t odi_sw_meter_exceeded(uint32_t meter)
{
	return (odi_reg_read(ODI_SW_METER_EXCEEDED) >> meter) & 1U;
}

void odi_sw_storm_bind(uint32_t cls, uint32_t port, uint32_t meter)
{
	uint32_t sel_reg = ODI_SW_STORM_SEL_BASE(cls);
	uint32_t en_reg = ODI_SW_STORM_EN_BASE(cls);
	uint32_t sel = odi_reg_read(sel_reg);

	sel = (sel & ~(0xfU << (4U * port))) | ((meter & 0xfU) << (4U * port));
	odi_reg_write(sel_reg, sel);
	odi_reg_write(en_reg, odi_reg_read(en_reg) | (1U << port));
}

void odi_sw_storm_unbind(uint32_t cls, uint32_t port)
{
	uint32_t sel_reg = ODI_SW_STORM_SEL_BASE(cls);
	uint32_t en_reg = ODI_SW_STORM_EN_BASE(cls);

	odi_reg_write(en_reg, odi_reg_read(en_reg) & ~(1U << port));
	odi_reg_write(sel_reg, odi_reg_read(sel_reg) & ~(0xfU << (4U * port)));
}

int odi_sw_storm_on(uint32_t cls, uint32_t port)
{
	return (odi_reg_read(ODI_SW_STORM_EN_BASE(cls)) >> port) & 1U;
}

// SPDX-FileCopyrightText: 2026 Andre Ziviani
// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * odi_omci.c -- the OMCI frame transport between omcid and the PON: a
 * ODI_OMCI_NETLINK kernel socket speaking the protocol of src/omci/nl.h
 * (restated as pack/unpack functions in odi_omci_wire.h, which the host
 * test shares), with frames going in and out through odi_nic.
 *
 * RX (PON -> omcid): an rxhook above every other takes the frames with RX
 * reason 246, the OMCI trap code, and delivers them to the registered pid.
 *
 * TX (omcid -> PON): an OP_SEND is sent with odi_nic_tx_words(), with the
 * descriptor words a stock OMCI reply carries and the port and GEM stream
 * of the last request, since a reply goes where its request came from.
 *
 * OP_CMD carries one odi_switch_cmd() call; /proc/odi_omci shows the
 * registrations and counters and takes the one switch_init write.
 *
 * The host's IGMP (and MLD) rides the same RX hook table to igmpd (redirect type 4),
 * and, while igmpd takes the reports rather than copying them, igmpd's
 * re-sent report goes up the PON through odi_igmp_send_to_pon() below, the
 * one transmit toward the fibre besides the OMCI replies.
 */

#include <linux/module.h>
#include <linux/kernel.h>
#include <linux/netlink.h>
#include <linux/skbuff.h>
#include <linux/net.h>
#include <net/sock.h>
#include <net/net_namespace.h>
#include <linux/spinlock.h>
#include <linux/atomic.h>
#include <linux/mutex.h>
#include <linux/ratelimit.h>
#include <linux/capability.h>

#include "odi_nic_hw.h"
#include "odi_nic.h"
#include "odi_omci_wire.h"
#include "odi_igmp_rx.h"
#include "odi_igmp_tx.h"
#include "odi_switch_mcast.h"
#include "odi_switch_acl_probe.h"
#include "odi_switch_mgmt.h"

#include "odi_switch_cmd.h"
#include "odi_switch_reg.h" /* odi_switch_lock */
#include "odi_switch_api.h" /* odi_switch_boot_init() */

#define DRV_NAME "odi_omci"

/* A priority high enough to run ahead of any other rxhook registration
 * without needing to know its exact numeric priority --
 * odi_dispatch_rxhooks() in odi_nic.c walks
 * hooks from the highest priority down, so this simply wins.
 */
#define ODI_OMCI_RXHOOK_PRIO	(INT_MAX - 1)
/* All ports: an OMCI frame is identified by its RX reason alone
 * (opts3.reason is 246 for OMCI on the RTL9602C) -- matched here rather
 * than also gating on a specific source port number, which never needed
 * pinning down.
 */
#define ODI_OMCI_RXHOOK_PORTMASK 0xFFU

#define ODI_OMCI_REASON		ODI_NIC_RX_REASON_OMCI	/* 246, odi_nic_hw.h */

/* ---- Registration table: redirect type -> the pid that registered it.
 * Only type 1 (omcid) is used on this image; the table is per type because
 * the protocol is.
 */
#define ODI_OMCI_MAX_REGS 4

struct odi_omci_reg {
	int used;
	unsigned int type;
	u32 pid;
};

static struct odi_omci_reg odi_omci_regs[ODI_OMCI_MAX_REGS];
static DEFINE_SPINLOCK(odi_omci_reg_lock);

/* The PON port/GEM stream id a reply belongs on: remembered from the most
 * recent RX frame rather than assumed, since OMCI is strictly request/reply
 * on the OLT side and a reply is only ever built after a request came in.
 */
static u32 odi_omci_last_src_port;
static u32 odi_omci_last_stream;
static int odi_omci_have_last;
static DEFINE_SPINLOCK(odi_omci_last_lock);

static struct sock *odi_omci_nlsk;

/* ---- /proc/odi_omci counters: with the registration, they tell whether
 * omcid registered, left, or never got a frame.
 *
 * The three RX counters are plain u32: their one writer is
 * odi_omci_rxhook(), which odi_nic calls from its NAPI poll, one instance
 * at a time. The four netlink-side counters are atomic_t, because netlink
 * input is NOT serialised: the input callback of a kernel netlink socket
 * runs in the sendmsg() of each sender, so two senders increment them
 * concurrently.
 */
static u32 odi_omci_cnt_frames_delivered;
static u32 odi_omci_cnt_dropped_unregistered;
static u32 odi_omci_cnt_unicast_fail;
static atomic_t odi_omci_cnt_replies_sent = ATOMIC_INIT(0);
static atomic_t odi_omci_cnt_tx_fail = ATOMIC_INIT(0);
static atomic_t odi_omci_cnt_cmd_reqs = ATOMIC_INIT(0);
static atomic_t odi_omci_cnt_cmd_replies = ATOMIC_INIT(0);

static void odi_omci_reg_set(unsigned int type, u32 pid)
{
	unsigned long flags;
	int i, free = -1;

	pr_info(DRV_NAME ": OP_REG type %u pid %u\n", type, pid);
	spin_lock_irqsave(&odi_omci_reg_lock, flags);
	for (i = 0; i < ODI_OMCI_MAX_REGS; i++) {
		if (odi_omci_regs[i].used && odi_omci_regs[i].type == type) {
			odi_omci_regs[i].pid = pid;
			spin_unlock_irqrestore(&odi_omci_reg_lock, flags);
			return;
		}
		if (free < 0 && !odi_omci_regs[i].used)
			free = i;
	}
	if (free >= 0) {
		odi_omci_regs[free].used = 1;
		odi_omci_regs[free].type = type;
		odi_omci_regs[free].pid = pid;
	}
	spin_unlock_irqrestore(&odi_omci_reg_lock, flags);
	if (free < 0)
		pr_warn(DRV_NAME ": registration table full, type %u pid %u dropped\n", type, pid);
}

static void odi_omci_reg_clear(unsigned int type)
{
	unsigned long flags;
	int i;

	pr_info(DRV_NAME ": OP_DEREG type %u\n", type);
	spin_lock_irqsave(&odi_omci_reg_lock, flags);
	for (i = 0; i < ODI_OMCI_MAX_REGS; i++)
		if (odi_omci_regs[i].used && odi_omci_regs[i].type == type)
			odi_omci_regs[i].used = 0;
	spin_unlock_irqrestore(&odi_omci_reg_lock, flags);
}

/* Returns 0 and *pid on a hit, -1 if nothing is registered for this type
 * (the caller drops the frame and says so, rate-limited).
 */
static int odi_omci_reg_get(unsigned int type, u32 *pid)
{
	unsigned long flags;
	int i, found = -1;

	spin_lock_irqsave(&odi_omci_reg_lock, flags);
	for (i = 0; i < ODI_OMCI_MAX_REGS; i++) {
		if (odi_omci_regs[i].used && odi_omci_regs[i].type == type) {
			*pid = odi_omci_regs[i].pid;
			found = 0;
			break;
		}
	}
	spin_unlock_irqrestore(&odi_omci_reg_lock, flags);
	return found;
}

/* ---- RX: PON -> omcid ---------------------------------------------------- */

static DEFINE_RATELIMIT_STATE(odi_omci_rx_drop_rl, 5 * HZ, 3);
static DEFINE_RATELIMIT_STATE(odi_omci_tx_drop_rl, 5 * HZ, 3);

static int odi_omci_rxhook(struct sk_buff *skb, const struct odi_rx_words *info)
{
	unsigned int reason = (info->opts3 >> ODI_RXD_REASON_SHIFT) & ODI_RXD_REASON_MASK;
	unsigned int src_port = (info->opts3 >> ODI_RXD_SRC_PORT_SHIFT) & ODI_RXD_SRC_PORT_MASK;
	unsigned int stream = (info->opts2 >> ODI_RXD_GEM_SHIFT) & ODI_RXD_GEM_MASK;
	struct sk_buff *nskb;
	unsigned long flags;
	u32 dst_pid, total;
	u8 *buf;

	if (reason != ODI_OMCI_REASON)
		return ODI_RXHOOK_CONTINUE;

	spin_lock_irqsave(&odi_omci_last_lock, flags);
	odi_omci_last_src_port = src_port;
	odi_omci_last_stream = stream;
	odi_omci_have_last = 1;
	spin_unlock_irqrestore(&odi_omci_last_lock, flags);

	if (odi_omci_reg_get(ODI_OMCI_REDIRECT_TYPE, &dst_pid)) {
		odi_omci_cnt_dropped_unregistered++;
		if (__ratelimit(&odi_omci_rx_drop_rl))
			pr_info(DRV_NAME ": OMCI frame, nobody registered for type %u, dropped\n",
				ODI_OMCI_REDIRECT_TYPE);
		return ODI_RXHOOK_STOP;
	}

	total = odi_omci_rx_total(skb->len);
	nskb = alloc_skb(total, GFP_ATOMIC);
	if (!nskb) {
		if (__ratelimit(&odi_omci_rx_drop_rl))
			pr_info(DRV_NAME ": OMCI frame, no memory for the netlink copy, dropped\n");
		return ODI_RXHOOK_STOP;
	}
	buf = skb_put(nskb, total);
	odi_omci_build_rx(buf, skb->data, skb->len);

	if (netlink_unicast(odi_omci_nlsk, nskb, dst_pid, MSG_DONTWAIT) < 0) {
		odi_omci_cnt_unicast_fail++;
		if (__ratelimit(&odi_omci_rx_drop_rl))
			pr_info(DRV_NAME ": OMCI frame, netlink_unicast to pid %u failed (omcid gone?)\n",
				dst_pid);
		/* netlink_unicast() frees nskb on failure. */
	} else {
		odi_omci_cnt_frames_delivered++;
	}

	return ODI_RXHOOK_STOP;
}

/* ---- RX: host port -> igmpd ------------------------------------------- */

/* Below the OMCI hook, and only for the UNI port: the copy (or, in the
 * lease's TRAP mode, the take) of an IGMP or MLD frame the switch's ACL
 * rules make (odi_switch_mcast.c) is the one thing the CPU wants from that
 * port beyond what the net devices take. A frame from the PON port never
 * reaches this hook, the hook would refuse it if it did
 * (odi_igmp_rx_takes(), odi_mld_rx_takes()), and the NIC still drops every
 * PON frame no hook took, so nothing here widens what the fibre can reach.
 * The igmp_* counters count both.
 */
#define ODI_IGMP_RXHOOK_PRIO	(INT_MAX - 2)
#define ODI_IGMP_RXHOOK_PORTMASK (1U << 0)

static u32 odi_igmp_cnt_delivered;
static u32 odi_igmp_cnt_dropped;
static atomic_t odi_igmp_cnt_sent = ATOMIC_INIT(0);
static atomic_t odi_igmp_cnt_send_fail = ATOMIC_INIT(0);
static DEFINE_RATELIMIT_STATE(odi_igmp_rx_drop_rl, 5 * HZ, 3);

static int odi_igmp_rxhook(struct sk_buff *skb, const struct odi_rx_words *info)
{
	unsigned int src_port = (info->opts3 >> ODI_RXD_SRC_PORT_SHIFT) & ODI_RXD_SRC_PORT_MASK;
	struct sk_buff *nskb;
	u32 dst_pid, total;
	int taken;

	/* A frame of the management VLAN is traffic of the stick itself with
	 * the router, IGMP or MLD included: it goes to its VLAN device, never to
	 * igmpd, which would send a report it takes on toward the fibre. */
	if (odi_sw_mgmt_frame(READ_ONCE(odi_sw_mgmt_vid), skb->data, skb->len))
		return ODI_RXHOOK_CONTINUE;
	if (!odi_igmp_rx_takes(READ_ONCE(odi_sw_mcast_copy_on), src_port,
			       skb->data, skb->len) &&
	    !odi_mld_rx_takes(READ_ONCE(odi_sw_mcast_mld_on), src_port,
			      skb->data, skb->len))
		return ODI_RXHOOK_CONTINUE;
	/* Read as the frame is handed on: the switch took it, or copied it,
	 * by the mode of the moment (odi_switch_mcast.c orders the change so a
	 * frame on the edge is at worst sent up twice). */
	taken = READ_ONCE(odi_sw_mcast_trap_on) != 0;

	/* The frame is a copy, the original went on by the switch: a copy
	 * nobody wants is dropped, not handed to the IP stack. */
	if (odi_omci_reg_get(ODI_IGMP_REDIRECT_TYPE, &dst_pid)) {
		odi_igmp_cnt_dropped++;
		return ODI_RXHOOK_STOP;
	}
	total = odi_igmp_rx_total(skb->len);
	nskb = alloc_skb(total, GFP_ATOMIC);
	if (!nskb) {
		odi_igmp_cnt_dropped++;
		return ODI_RXHOOK_STOP;
	}
	/* The VLAN id in the prefix is 0: no row is keyed on it (every VLAN here
	 * is shared, docs/KERNEL.md) and a tag still on the frame is read from
	 * the frame itself by igmpd. */
	odi_igmp_build_rx(skb_put(nskb, total), src_port, 0, taken, skb->data, skb->len);
	if (netlink_unicast(odi_omci_nlsk, nskb, dst_pid, MSG_DONTWAIT) < 0) {
		odi_igmp_cnt_dropped++;
		if (__ratelimit(&odi_igmp_rx_drop_rl))
			pr_info(DRV_NAME ": IGMP frame, netlink_unicast to pid %u failed (igmpd gone?)\n",
				dst_pid);
	} else {
		odi_igmp_cnt_delivered++;
	}
	return ODI_RXHOOK_STOP;
}

/* Registers the hook the first time igmpd takes its lease. Called under
 * odi_switch_lock, before the ACL rule that makes the copies is written, so
 * no copy arrives unhooked. The hook table has no unregister: after the
 * first lease the hook stays, and returns at once while the copy is off. */
static void odi_igmp_rx_enable(void)
{
	static bool registered;

	if (registered)
		return;
	if (odi_nic_rxhook_register(ODI_IGMP_RXHOOK_PORTMASK, ODI_IGMP_RXHOOK_PRIO,
				    odi_igmp_rxhook))
		pr_warn(DRV_NAME ": IGMP rxhook not registered\n");
	else
		registered = true;
}

/* ---- TX: igmpd -> PON, a taken report sent up in its place ------------- */

/* Called by odi_switch_mcast_send() under odi_switch_lock, after it checked
 * the take is held, the frame is IGMP to a multicast MAC and the flow is one
 * an upstream bridge rule queues on. The descriptor is odi_igmp_tx.h's: a
 * directed transmit to the PON port on that flow, never learnt from. */
static DEFINE_RATELIMIT_STATE(odi_igmp_tx_fail_rl, 5 * HZ, 3);

static int odi_igmp_send_to_pon(const u8 *frame, u32 len, u32 flow)
{
	struct odi_tx_words ti = { 0 };
	int rc;

	ti.opts1 = ODI_IGMP_TX_OPTS1;
	ti.opts2 = ODI_IGMP_TX_OPTS2;
	ti.opts3 = odi_igmp_tx_opts3(flow);
	rc = odi_nic_tx_words(frame, (unsigned short)len, &ti);
	if (rc) {
		atomic_inc(&odi_igmp_cnt_send_fail);
		if (__ratelimit(&odi_igmp_tx_fail_rl))
			pr_info(DRV_NAME ": IGMP report up flow %u, odi_nic_tx_words failed (%d)\n",
				flow, rc);
		return rc < 0 ? rc : -EIO;
	}
	atomic_inc(&odi_igmp_cnt_sent);
	return 0;
}

/* ---- RX: what the ACL probes send the CPU ------------------------------ */

/* Below the IGMP hook (the probes and the snooping lease are never in at
 * the same time), for every port: a frame an ACL probe sent the CPU is
 * counted by its reason, and then goes on exactly as it would have. The
 * hook takes nothing, so a frame from the PON is still dropped by the NIC,
 * and a frame from the UNI still reaches the net device. */
#define ODI_PROBE_RXHOOK_PRIO	(INT_MAX - 3)

static int odi_probe_rxhook(struct sk_buff *skb, const struct odi_rx_words *info)
{
	unsigned int reason = (info->opts3 >> ODI_RXD_REASON_SHIFT) & ODI_RXD_REASON_MASK;
	unsigned int src_port = (info->opts3 >> ODI_RXD_SRC_PORT_SHIFT) & ODI_RXD_SRC_PORT_MASK;

	if (!READ_ONCE(odi_sw_probe_on))
		return ODI_RXHOOK_CONTINUE;
	odi_sw_probe_rx(reason, src_port, skb->len,
			src_port == 0 && odi_igmp_frame_wanted(skb->data, skb->len));
	return ODI_RXHOOK_CONTINUE;
}

/* Registered the first time a probe is installed, before its rule, for the
 * same reason as the IGMP hook: an image nobody probes pays nothing. */
static void odi_probe_rx_enable(void)
{
	static bool registered;

	if (registered)
		return;
	if (odi_nic_rxhook_register(ODI_OMCI_RXHOOK_PORTMASK, ODI_PROBE_RXHOOK_PRIO,
				    odi_probe_rxhook))
		pr_warn(DRV_NAME ": ACL probe rxhook not registered\n");
	else
		registered = true;
}

/* ---- TX: omcid -> PON ----------------------------------------------------- */

/* The words a stock OMCI reply carries: opts1 bit 25, NO_LEARN and
 * PORT_SEL (without PORT_SEL the switch ignores the port mask and the reply
 * never reaches the PON port), opts2 TAGGED and bit 19, opts3 the PON port
 * mask and the OMCC GEM stream id.
 */
#define ODI_OMCI_TXINFO_OPTS1	(ODI_TXD_BIT25 | ODI_TXD_NO_LEARN | ODI_TXD_PORT_SEL)
#define ODI_OMCI_TXINFO_OPTS2	(ODI_TXD_TAGGED | ODI_TXD_BIT19)

static void odi_omci_send_to_pon(const u8 *frame, u32 len)
{
	struct odi_tx_words ti = { 0 };
	unsigned long flags;
	u32 src_port, stream;
	int have;

	spin_lock_irqsave(&odi_omci_last_lock, flags);
	have = odi_omci_have_last;
	src_port = odi_omci_last_src_port;
	stream = odi_omci_last_stream;
	spin_unlock_irqrestore(&odi_omci_last_lock, flags);

	if (!have) {
		if (__ratelimit(&odi_omci_tx_drop_rl))
			pr_info(DRV_NAME ": OMCI reply with no prior RX frame to answer, dropped\n");
		return;
	}
	if (len > 0xFFFFU)
		len = 0xFFFFU;

	ti.opts1 = ODI_OMCI_TXINFO_OPTS1;
	ti.opts2 = ODI_OMCI_TXINFO_OPTS2;
	ti.opts3 = ((1U << src_port) << ODI_TXD_PORTS_SHIFT) |
		   ((stream & ODI_TXD_GEM_MASK) << ODI_TXD_GEM_SHIFT);

	if (odi_nic_tx_words(frame, (unsigned short)len, &ti)) {
		atomic_inc(&odi_omci_cnt_tx_fail);
		if (__ratelimit(&odi_omci_tx_drop_rl))
			pr_info(DRV_NAME ": OMCI reply, odi_nic_tx_words failed\n");
	} else {
		atomic_inc(&odi_omci_cnt_replies_sent);
	}
}

/* ---- ODI_OMCI_OP_CMD: one odi_switch_cmd() call (odi_switch_cmd.h) over
 * the same socket, sent by omci_drv_call() (src/omci/respond/drv.c).
 *
 * Copies the request argument into a kernel buffer (never trusts the skb
 * past the length the request declares, odi_omci_parse() already
 * bounds-checked), calls odi_switch_cmd(cmd, buf, len) and replies with
 * its status and the argument bytes, which the getters fill in.
 */
static DEFINE_RATELIMIT_STATE(odi_omci_cmd_reply_drop_rl, 5 * HZ, 3);

static void odi_omci_cmd(struct sk_buff *skb, const struct odi_omci_msg *msg, u32 sender_portid)
{
	/* __aligned(4): odi_switch_cmd() (odi_switch_cmd.c) casts this buffer
	 * to struct omci_* pointers (cmd_tcont(), cmd_gem_flow(), ...) and
	 * dereferences uint32_t fields through them -- an unaligned word load
	 * traps on this core.
	 */
	u8 argbuf[ODI_OMCI_CMD_MAX_LEN] __aligned(4);
	struct sk_buff *nskb;
	u32 total;
	int status;
	u8 *rbuf;

	if (msg->cmd_len > ODI_OMCI_CMD_MAX_LEN)
		return; /* odi_omci_parse() already refuses this; belt and braces */
	memcpy(argbuf, skb->data + msg->cmd_off, msg->cmd_len);
	atomic_inc(&odi_omci_cnt_cmd_reqs);

	/* odi_switch_lock (odi_switch.c): this callback runs in the
	 * sendmsg() of whichever process sent the message, so two senders
	 * reach this point concurrently.
	 */
	mutex_lock(&odi_switch_lock);
	status = odi_switch_cmd(msg->cmd_num, argbuf, msg->cmd_len);
	mutex_unlock(&odi_switch_lock);

	total = odi_omci_cmd_reply_total(msg->cmd_len);
	nskb = alloc_skb(total, GFP_ATOMIC);
	if (!nskb) {
		if (__ratelimit(&odi_omci_cmd_reply_drop_rl))
			pr_info(DRV_NAME ": ODI_OMCI_OP_CMD reply, no memory, dropped (cmd %u)\n",
				msg->cmd_num);
		return;
	}
	rbuf = skb_put(nskb, total);
	odi_omci_build_cmd_reply(rbuf, msg->cmd_num, status, argbuf, msg->cmd_len);

	if (netlink_unicast(odi_omci_nlsk, nskb, sender_portid, MSG_DONTWAIT) < 0) {
		if (__ratelimit(&odi_omci_cmd_reply_drop_rl))
			pr_info(DRV_NAME ": ODI_OMCI_OP_CMD reply, netlink_unicast to pid %u failed (cmd %u)\n",
				sender_portid, msg->cmd_num);
	} else {
		atomic_inc(&odi_omci_cnt_cmd_replies);
	}
}

/* ---- Netlink input: dispatch is on the op field of the payload, never on
 * nlmsg_type (nl.h). One skb is one message: omcid sends each with one
 * sendmsg(), and nothing is reassembled here.
 */
static void odi_omci_nl_input(struct sk_buff *skb)
{
	struct odi_omci_msg msg;

	/* Opening a netlink socket of any protocol number, ours included,
	 * takes no privilege, and every op here either drives the switch or
	 * speaks to the OLT.
	 */
	if (!netlink_capable(skb, CAP_NET_ADMIN)) {
		pr_warn_ratelimited(DRV_NAME ": dropped message from unprivileged portid %u\n",
				    NETLINK_CB(skb).portid);
		return;
	}

	if (odi_omci_parse(skb->data, skb->len, &msg))
		return;

	if (msg.op == ODI_OMCI_OP_REG) {
		if (msg.reg_action == ODI_OMCI_ACT_REG)
			odi_omci_reg_set(msg.type, msg.reg_pid);
		else if (msg.reg_action == ODI_OMCI_ACT_DEREG)
			odi_omci_reg_clear(msg.type);
		return;
	}

	if (msg.op == ODI_OMCI_OP_CMD) {
		/* Reply to the socket the kernel says sent this, not to a pid
		 * taken from the payload.
		 */
		odi_omci_cmd(skb, &msg, NETLINK_CB(skb).portid);
		return;
	}

	/* ODI_OMCI_OP_SEND: only REDIRECT_TYPE(1) is ours -- no other
	 * redirect user runs on this image.
	 */
	if (msg.type == ODI_OMCI_REDIRECT_TYPE)
		odi_omci_send_to_pon(skb->data + msg.send_off, msg.send_len);
}

/* ---- /proc/odi_omci: who holds each redirect type (the first line, which
 * apply.sh and the omci tools read) and the frame and command counters.
 */
#include <linux/seq_file.h>
#include <linux/proc_fs.h>
#include <linux/uaccess.h>

static int odi_omci_proc_show(struct seq_file *seq, void *v)
{
	unsigned long flags;
	int i;

	seq_printf(seq, "registered:");
	spin_lock_irqsave(&odi_omci_reg_lock, flags);
	for (i = 0; i < ODI_OMCI_MAX_REGS; i++)
		if (odi_omci_regs[i].used)
			seq_printf(seq, " type=%u pid=%u", odi_omci_regs[i].type, odi_omci_regs[i].pid);
	spin_unlock_irqrestore(&odi_omci_reg_lock, flags);
	seq_printf(seq, "\n");
	/* 1 only when odi_switch.stag8100 is on and both registers read back
	 * as written: the signal omcid plans an S-tag over a C-tag on, read
	 * at every rebuild of its rules (src/omci/respond/apply_bridge.c).
	 */
	seq_printf(seq, "stag8100 %u\n", READ_ONCE(odi_sw_stag8100_active) ? 1U : 0U);
	seq_printf(seq, "frames_delivered %u\n", odi_omci_cnt_frames_delivered);
	seq_printf(seq, "dropped_unregistered %u\n", odi_omci_cnt_dropped_unregistered);
	seq_printf(seq, "unicast_fail %u\n", odi_omci_cnt_unicast_fail);
	seq_printf(seq, "replies_sent_to_pon %u\n", (u32)atomic_read(&odi_omci_cnt_replies_sent));
	seq_printf(seq, "tx_fail %u\n", (u32)atomic_read(&odi_omci_cnt_tx_fail));
	seq_printf(seq, "cmd_requests %u\n", (u32)atomic_read(&odi_omci_cnt_cmd_reqs));
	seq_printf(seq, "cmd_replies %u\n", (u32)atomic_read(&odi_omci_cnt_cmd_replies));
	seq_printf(seq, "igmp_delivered %u\n", odi_igmp_cnt_delivered);
	seq_printf(seq, "igmp_dropped %u\n", odi_igmp_cnt_dropped);
	seq_printf(seq, "igmp_sent_to_pon %u\n", (u32)atomic_read(&odi_igmp_cnt_sent));
	seq_printf(seq, "igmp_send_fail %u\n", (u32)atomic_read(&odi_igmp_cnt_send_fail));
	return 0;
}

static int odi_omci_proc_open(struct inode *inode, struct file *file)
{
	return single_open(file, odi_omci_proc_show, NULL);
}

/* /proc/odi_omci write: "switch_init", which rcS writes once, runs the
 * switch-core init of the stock module load (odi_switch_boot_init()). It
 * runs synchronously in that write(), so a hang there stops the write and
 * not the boot, and the ramlog shows which write it was.
 */
static ssize_t odi_omci_proc_write(struct file *file, const char __user *ubuf,
				    size_t count, loff_t *ppos)
{
	char buf[16];
	size_t len = count;
	int rc;

	(void)file;
	(void)ppos;

	if (len >= sizeof(buf))
		return -EINVAL;
	if (copy_from_user(buf, ubuf, len))
		return -EFAULT;
	buf[len] = '\0';
	buf[strcspn(buf, "\r\n")] = '\0'; /* drop a trailing newline, echo adds one */
	if (strcmp(buf, "switch_init") != 0)
		return -EINVAL;

	pr_info(DRV_NAME ": switch_init\n");
	mutex_lock(&odi_switch_lock);
	rc = odi_switch_boot_init();
	mutex_unlock(&odi_switch_lock);
	return rc ? rc : (ssize_t)count;
}

static const struct proc_ops odi_omci_proc_fops = {
	.proc_open = odi_omci_proc_open, .proc_read = seq_read,
	.proc_lseek = seq_lseek, .proc_release = single_release,
	.proc_write = odi_omci_proc_write,
};

/* ---- Module init/exit ----------------------------------------------------- */

static int __init odi_omci_init(void)
{
	struct netlink_kernel_cfg cfg = { .input = odi_omci_nl_input };
	int rc;

	odi_omci_nlsk = netlink_kernel_create(&init_net, ODI_OMCI_NETLINK, &cfg);
	if (!odi_omci_nlsk) {
		pr_err(DRV_NAME ": netlink_kernel_create failed\n");
		return -ENODEV;
	}

	rc = odi_nic_rxhook_register(ODI_OMCI_RXHOOK_PORTMASK, ODI_OMCI_RXHOOK_PRIO, odi_omci_rxhook);
	if (rc) {
		pr_err(DRV_NAME ": odi_nic_rxhook_register failed, rc %d\n", rc);
		netlink_kernel_release(odi_omci_nlsk);
		odi_omci_nlsk = NULL;
		return -ENODEV;
	}

	/* The IGMP hook is registered when the copy is first installed, not
	 * here: until then no frame needs it. */
	odi_sw_mcast_rx_enable = odi_igmp_rx_enable;
	odi_sw_mcast_tx = odi_igmp_send_to_pon;
	odi_sw_probe_rx_enable = odi_probe_rx_enable;

	if (!proc_create("odi_omci", 0644, NULL, &odi_omci_proc_fops))
		pr_warn(DRV_NAME ": /proc/odi_omci create failed (non-fatal)\n");

	pr_info(DRV_NAME ": ready, netlink %d, rxhook priority %d\n", ODI_OMCI_NETLINK, ODI_OMCI_RXHOOK_PRIO);
	return 0;
}

module_init(odi_omci_init);

MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("odi-oss OMCI frame transport");

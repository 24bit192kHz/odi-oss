#!/bin/sh
# SPDX-FileCopyrightText: 2026 Andre Ziviani
# SPDX-License-Identifier: GPL-2.0-or-later

#
# vlan-probe.sh -- settle, on a stick, whether a management VLAN on the host
# link can work with fixed switch rules of its own (issue #457): the router
# reaches the stick on VLAN $VID, tagged, beside the untagged management of
# today, and no frame of that VLAN goes up the fibre. Runs ON THE STICK,
# under busybox ash, on any image of this tree (it needs no kernel change):
#
#     nohup sh /var/tmp/vlan-probe.sh > /var/tmp/vlan-probe.log 2>&1 &
#
# `sh vlan-probe.sh check` reads and prints everything the run starts from
# (the ACL map, the registers below, VLAN row $VID) and changes nothing.
# `sh vlan-probe.sh restore` undoes what a run killed with SIGKILL left
# behind, from its state file.
#
# What it answers, one window each (WIN_S seconds, 60 by default):
#
#   w1  a counting rule only (ACL entry $ENTRY, template $TMPL slot 0 the
#       C-tag, ingress port 0, VID $VID, log counter $CNT; the log class
#       alone leaves forwarding as it is): do the router frames of VLAN $VID
#       enter the UNI tagged, do they reach the stick IP stack today (a
#       VLAN device on eth0.2 counts them), does the stick reach the router
#       on that VLAN (it pings the router and reads its neighbour entry),
#       and how many of them leave by the PON port (port 2 out broadcast and
#       multicast, against what the rule counted).
#   w2  the same rule as a trap (forwarding decision 3, empty mask): do the
#       frames reach the CPU and the IP stack with the tag, with the receive
#       reason 128 + $ENTRY (the first RX descriptors, odi_nic.debug), and
#       does port 2 stop sending them.
#   w3  only when the stick reached nobody in w2 (ROW_TEST=auto): VLAN row
#       $VID given the UNI and the CPU as members, untagged on none. If the
#       stick reaches the router only then, the tag needs a VLAN row, which
#       the OLT provisioning rewrites (cmd 51 sweeps rows 2 to 4094), and
#       the design of fixed rules alone does not hold.
#
# The router side, during the whole run (a Linux router; RIF is its port to
# the stick, with VLAN $VID and $PEER/30 on it as below):
#
#     ip link add link RIF name RIF.4000 type vlan id 4000
#     ip addr add 192.168.40.1/30 dev RIF.4000 && ip link set RIF.4000 up
#     tcpdump -e -n -i RIF vlan 4000 -w /tmp/v4000.pcap &   # what the stick sends
#     ping -D 192.168.40.2 > /tmp/v4000-ping.txt &           # unicast, both ways
#     ping -b -i 0.2 192.168.40.3 > /dev/null &               # 5 broadcasts a second
#
# and take the VLAN device down again afterwards. The broadcasts give the
# rule something to count and the PON port something to send; the unicast
# ping, answered or not, says whether the stick answers tagged. The router
# firewall must let ICMP in on RIF.4000 for the stick ping to be answered.
#
# What it changes, and puts back on every way out (the EXIT trap; restore
# for SIGKILL): ACL entry $ENTRY (both planes and the action) and its class
# word, slot 0 of ACL template $TMPL, VLAN row $VID (w3 only), the VLAN
# device $NETDEV with $ADDR, and odi_nic.debug for w2. Nothing else: no
# flash, no config store, no boot slot variable, no service. The ACL rule
# only ever matches tagged frames of VLAN $VID entering the UNI, so a rule
# left behind by a SIGKILL takes only those, and is gone at the next boot.
#
# The rows are written through the switch table engine with `diag register
# set`, as odi_switch_table_write() does, one command at a time: the kernel
# could write a table between two of them (omcid provisioning, a pin). So
# it refuses to run beside igmpd, an ACL probe, a group counter or the
# management VLAN of the image itself (MGMT_VLAN, whose rules hold entries
# 6 and 7 and template 0; turn the key off first), every
# row it writes is read back, and the omcid driver calls made during each
# write are counted and reported.
#
# Settings, from the environment:
#   VID ADDR PEER    the VLAN, the stick address/len on it, the router (4000,
#                    192.168.40.2/30, 192.168.40.1)
#   ENTRY TMPL CNT   ACL entry (2 to 7), template (0), log counter (31)
#   NETDEV PARENT    the VLAN device and the port device (vprobe, eth0.2)
#   WIN_S PINGS      window length and stick pings a window (60, 20)
#   ROW_TEST         auto (w3 when w2 reached nothing), 1 always, 0 never
#   OUT              snapshots, state and results (/var/tmp/vlan-probe)
#   PROC SYS         /proc and /sys, for test/vlan_probe_test.sh only
#
# POSIX sh; busybox timeout, awk, sed, ping, dmesg, pidof; iproute2 ip.

PATH=${PATH:+$PATH:}/sbin:/usr/sbin:/bin:/usr/bin
export PATH
set -u
trap '' HUP

MODE=${1:-run}
VID=${VID:-4000}
ADDR=${ADDR:-192.168.40.2/30}
PEER=${PEER:-192.168.40.1}
ENTRY=${ENTRY:-6}
TMPL=${TMPL:-0}
CNT=${CNT:-31}
NETDEV=${NETDEV:-vprobe}
PARENT=${PARENT:-eth0.2}
WIN_S=${WIN_S:-60}
PINGS=${PINGS:-20}
ROW_TEST=${ROW_TEST:-auto}
OUT=${OUT:-/var/tmp/vlan-probe}
PROC=${PROC:-/proc}
SYS=${SYS:-/sys}

DIAG_S=10	# one diag batch: a few hundred register commands at most
IP_S=5		# one ip call
CAT_S=5		# one read of a /proc or /sys file
STATE=$OUT/state
RES=$OUT/results.txt
DEBUG_P=$SYS/module/odi_nic/parameters/debug

# Switch registers (docs/SWITCH.md, odi_switch_hw.h, odi_switch_mcast.h).
TBL_CMD=0x12000		# TABLE_CMD: START 31, ROW 20:9, METHOD 6:4, IS_WRITE 3, KIND 2:0
TBL_STATUS=0x12004	# bit 13 set while an operation runs
TBL_WR=0x12008		# TABLE_WRITE_WORD(0..4): word i takes the row word n-1-i
TBL_RD=0x1201c		# TABLE_READ_WORD(0..4), the same order
KIND_VLAN=1
KIND_ACL=2		# the pattern planes: the ones plane at row entry + 128
KIND_ACT=3
ACL_TMPL=0x15008	# template t: two words from 0x15008 + 8t, 7 bits a slot
ACL_PORT_EN=0x15040
ACL_PERMIT=0x15044
ACL_ACT_EN=0x15048	# the class word of entry i at + 4i; 0x7f at reset
LOG_CNT=0x32600		# log counter i at + 4i
FIELD_CTAG=0x09
VALID=0x10000		# bit 16 of word 0 of the ones plane

exec 5>&1
say() { echo "vlan-probe: $*" >&5; }
die() { say "$*"; exit 1; }
res() { echo "$*" >> "$RES"; echo "$*" >&5; }

hex() { printf '0x%08x' $(( $1 & 0xffffffff )); }
dg() { timeout "$DIAG_S" diag 4>&-; }
nap() {
	sleep "$1" 4>&- &
	wait $!
}
ipr() { timeout "$IP_S" ip "$@"; }
rd() { timeout "$CAT_S" cat "$1" 2>/dev/null; }

# regs ADDR N: the N register words from ADDR, one a line.
regs() {
	printf 'register get %s %s\n' "$(hex "$1")" "$2" | dg |
		awk '$1 ~ /^0x[0-9a-f]+$/ { for (i = 2; i <= NF; i++) print $i }'
}
reg() { regs "$1" 1; }
setr() {
	printf 'register set %s %s\n' "$(hex "$1")" "$(hex "$2")" | dg > /dev/null ||
		{ say "register set $(hex "$1") $(hex "$2") failed"; return 1; }
}

# The table command word for KIND, ROW, read (0) or write (1): the word the
# engine holds, its fields replaced, as odi_switch_table_write() builds it.
ctrl() {
	_c=$(( CTRL0 & ~(0x80000000 | (0xfff << 9) | (7 << 4) | (1 << 3) | 7) ))
	hex $(( _c | 0x80000000 | (($2 & 0xfff) << 9) | (1 << 4) | ($3 << 3) | $1 ))
}

cmd_reqs() { rd "$PROC/odi_omci" | awk '$1 == "cmd_requests" { print $2 }'; }

# tw KIND ROW WORD...: write one row, its words most significant first, and
# check that the engine went idle.
tw() {
	_k=$1 _r=$2
	shift 2
	_n=$#
	_i=0
	{
		while [ "$_i" -lt "$_n" ]; do
			eval "_w=\${$((_n - _i))}"
			# shellcheck disable=SC2154 # _w is set by the eval above
			printf 'register set %s %s\n' "$(hex $((TBL_WR + 4 * _i)))" "$(hex "$_w")"
			_i=$((_i + 1))
		done
		printf 'register set %s %s\n' "$(hex $TBL_CMD)" "$(ctrl "$_k" "$_r" 1)"
		printf 'register get %s 1\n' "$(hex $TBL_STATUS)"
	} | dg > "$OUT/tw.out" || { say "table write $_k/$_r: diag failed"; return 1; }
	_s=$(awk '$1 ~ /^0x[0-9a-f]+$/ { print $2 }' "$OUT/tw.out" | tail -n 1)
	[ -n "$_s" ] && [ $(( _s & 0x2000 )) = 0 ] ||
		{ say "table write $_k/$_r: engine status ${_s:-unread}"; return 1; }
}

# tr KIND ROW N: the N words of one row, most significant first, on one line.
tr_() {
	{
		printf 'register set %s %s\n' "$(hex $TBL_CMD)" "$(ctrl "$1" "$2" 0)"
		printf 'register get %s %s\n' "$(hex $TBL_RD)" "$3"
	} | dg | awk -v n="$3" '$1 ~ /^0x[0-9a-f]+$/ { for (i = 2; i <= NF; i++) w[k++] = $i }
		END { if (k != n) exit 1; s = w[n - 1]; for (i = n - 2; i >= 0; i--) s = s " " w[i]; print s }'
}

# The three rows of the rule at ENTRY: the ones plane, the zeros plane, the
# action, as "ones|zeros|action".
rule_rows() {
	# The zeros plane reads back with the valid bit of the entry set in its
	# word 0 (measured on ISP2): it is left out of the comparison.
	_zr=$(tr_ $KIND_ACL "$ENTRY" 5)
	if [ -n "$_zr" ]; then
		_zr="$(hex $(( ${_zr%% *} & ~VALID ))) ${_zr#* }"
	fi
	echo "$(tr_ $KIND_ACL $((ENTRY + 128)) 5)|$_zr|$(tr_ $KIND_ACT "$ENTRY" 3)"
}

# The words written, the same way: VID, port 0, template TMPL; the action
# counts in CNT, and traps with $1 = trap.
want_rows() {
	_o4=$(( ((VID & 0xfff) << 16) | (1 << 10) | TMPL ))
	_z4=$(( ((~VID & 0xfff) << 16) | ((0x3f & ~1) << 10) | (7 & ~TMPL) ))
	_a1=$(( (1 << 3) | (CNT >> 2) ))
	[ "$1" = trap ] && _a1=$(( _a1 | (3 << 9) ))
	_a2=$(( (CNT & 3) << 30 ))
	echo "$(hex $VALID) 0x00000000 0x00000000 0x00000000 $(hex $_o4)|0x00000000 0x00000000 0x00000000 0x00000000 $(hex $_z4)|0x00000000 $(hex $_a1) $(hex $_a2)"
}

note() { echo "$1" >> "$STATE"; }
# unnote KEY...: forget what has been put back already.
unnote() {
	for _k in "$@"; do
		grep -v "^$_k=" "$STATE" > "$STATE.new"
		mv "$STATE.new" "$STATE"
	done
}

# ---- the way back ---------------------------------------------------------

restore() {
	trap '' INT TERM
	[ -f "$STATE" ] || return 0
	RULE='' CLASS_OLD='' TMPL_OLD='' ROW_OLD='' ROW_NEW='' DEV='' DEBUG_OLD='' CTRL0=''
	# shellcheck disable=SC1090 # written by this script
	. "$STATE"
	[ -n "$CTRL0" ] || CTRL0=$(reg $TBL_CMD)
	bad=0
	if [ -n "$RULE" ]; then
		# The valid bit first, so the rule stops matching before the rest goes.
		tw $KIND_ACL $((ENTRY + 128)) 0 0 0 0 0 || bad=1
		tw $KIND_ACL "$ENTRY" 0 0 0 0 0 || bad=1
		tw $KIND_ACT "$ENTRY" 0 0 0 || bad=1
	fi
	[ -z "$CLASS_OLD" ] || setr $((ACL_ACT_EN + 4 * ENTRY)) "$CLASS_OLD" || bad=1
	[ -z "$TMPL_OLD" ] || setr $((ACL_TMPL + 8 * TMPL)) "$TMPL_OLD" || bad=1
	if [ -n "$ROW_OLD" ]; then
		now=$(tr_ $KIND_VLAN "$VID" 1)
		if [ "$now" = "$ROW_NEW" ]; then
			tw $KIND_VLAN "$VID" "$ROW_OLD" || bad=1
		else
			# Rewritten by someone else since (a cmd 51): theirs now.
			say "VLAN row $VID reads $now, not what w3 wrote: left as it is"
		fi
	fi
	[ -z "$DEV" ] || ipr link del "$NETDEV" 2>/dev/null || bad=1
	if [ -n "$DEBUG_OLD" ]; then
		timeout "$CAT_S" sh -c 'echo "$1" > "$2"' sh "$DEBUG_OLD" "$DEBUG_P" || bad=1
	fi
	# Read back.
	left=''
	if [ -n "$RULE" ]; then
		v=$(tr_ $KIND_ACL $((ENTRY + 128)) 5 | awk '{ print $1 }')
		[ -n "$v" ] && [ $(( v & VALID )) = 0 ] || left="$left entry$ENTRY"
	fi
	[ -z "$CLASS_OLD" ] || [ "$(reg $((ACL_ACT_EN + 4 * ENTRY)))" = "$CLASS_OLD" ] || left="$left class"
	[ -z "$TMPL_OLD" ] || [ "$(reg $((ACL_TMPL + 8 * TMPL)))" = "$TMPL_OLD" ] || left="$left template"
	[ -z "$DEV" ] || ! ipr link show "$NETDEV" > /dev/null 2>&1 || left="$left $NETDEV"
	if [ "$bad" = 0 ] && [ -z "$left" ]; then
		mv "$STATE" "$STATE.done"
		say "restored: nothing left"
		[ ! -f "$RES" ] || echo "restored: nothing left" >> "$RES"
	else
		say "restore INCOMPLETE:${left:- a write failed}; run: sh $0 restore"
		[ ! -f "$RES" ] || echo "restore INCOMPLETE:${left:- a write failed}" >> "$RES"
	fi
}

if [ "$MODE" = restore ]; then
	[ -f "$STATE" ] || die "no $STATE: nothing to restore"
	restore
	[ -f "$STATE" ] && exit 1
	exit 0
fi
case $MODE in
run|check) ;;
*) die "usage: $0 [run|check|restore]" ;;
esac

# ---- preconditions --------------------------------------------------------

mkdir -p "$OUT" || die "cannot create $OUT"
[ ! -f "$STATE" ] || die "$STATE exists: a run did not finish; run: sh $0 restore"
rm -f "$OUT"/*.snap "$OUT"/*.ping "$OUT"/*.out "$RES" "$STATE.done"
command -v diag > /dev/null || die "no diag"
command -v ip > /dev/null || die "no ip"
case $VID in
*[!0-9]*|'') die "VID must be 2 to 4094" ;;
esac
[ "$VID" -ge 2 ] && [ "$VID" -le 4094 ] || die "VID must be 2 to 4094"
case $ENTRY in
[234567]) ;;
*) die "ENTRY must be 2 to 7: below the snooping copy (8) and the discards (16 up), not the replayed rule (1)" ;;
esac
[ "$TMPL" = 0 ] || die "TMPL must be 0, the one template no rule of this image names"
[ "$CNT" = 31 ] || die "CNT must be 31, the one log counter no owner here uses"
grep -q '^state 5 ' "$PROC/odi_gpon/status" 2>/dev/null ||
	die "the ONU is not in O5: the run is about a provisioned line ($(rd "$PROC/odi_gpon/status" | head -n 1))"
if pidof igmpd > /dev/null 2>&1; then
	die "igmpd is running: its rules and counters write the same tables; run this with IGMP_SNOOPING unset"
fi
printf 'acl-probe show %s\n' 0 1 2 3 4 5 6 7 | dg > "$OUT/probes.out" 2>&1
[ "$(grep -c ' empty$' "$OUT/probes.out")" = 8 ] || die "an ACL probe is in (diag acl-probe show): remove it first"
printf 'mc-count show %s\n' 0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 | dg > "$OUT/mcc.out" 2>&1
[ "$(grep -c ' empty$' "$OUT/mcc.out")" = 16 ] || die "a group counter is in (diag mc-count show): remove it first"
[ -d "$SYS/class/net/$PARENT" ] || die "no $PARENT"
! ipr link show "$NETDEV" > /dev/null 2>&1 || die "$NETDEV exists already"
if [ "$MODE" = run ] && ipr -4 -o addr show | grep -q " ${ADDR%.*/*}\."; then
	die "an address in ${ADDR%.*/*}.x is on the stick already"
fi

CTRL0=$(reg $TBL_CMD)
[ -n "$CTRL0" ] || die "cannot read the table engine (diag register get)"

say "baseline"
{
	echo "# registers: name address words"
	for r in "VLAN_ACCEPT_FRAMES 0x13000 1" "VLAN_INGRESS_CHECK 0x13004 1" "VLAN_SETUP 0x13008 1" \
		 "PORT_VLAN_INDEX 0x1300c 2" "PORT_EGRESS_TAG_MODE 0x2a000 4" "PORT_ISOLATION 0x27000 2" \
		 "CLASSIFY_SETUP 0x1600c 1" "SVLAN_UPLINK_PORTS 0x230c4 1" "ACL_PORT_ENABLE 0x15040 1" \
		 "ACL_DEFAULT_PERMIT 0x15044 1" "ACL_TMPL$TMPL $(hex $((ACL_TMPL + 8 * TMPL))) 2" \
		 "ACL_ACT_EN$ENTRY $(hex $((ACL_ACT_EN + 4 * ENTRY))) 1" "TABLE_CMD 0x12000 1"; do
		# shellcheck disable=SC2086 # three words, on purpose
		set -- $r
		echo "$1 $2 $(regs "$2" "$3" | tr '\n' ' ')"
	done
	echo "VLAN_ROW$VID $(tr_ $KIND_VLAN "$VID" 1)"
} > "$OUT/baseline.txt"
cat "$OUT/baseline.txt" >&5

# The whole ACL, the ones plane of each entry: which are valid, on which
# template (the bits that must be 1) and ports.
i=0
while [ "$i" -lt 96 ]; do
	printf 'register set %s %s\nregister get %s 5\n' "$(hex $TBL_CMD)" \
		"$(ctrl $KIND_ACL $((i + 128)) 0)" "$(hex $TBL_RD)"
	i=$((i + 1))
done | dg | awk '$1 ~ /^0x[0-9a-f]+$/ { for (i = 2; i <= NF; i++) w[k++] = $i }
	END { for (e = 0; e * 5 < k; e++) print e, w[e * 5 + 4], w[e * 5] }' > "$OUT/acl.txt"
n=$(awk 'END { print NR }' "$OUT/acl.txt")
[ "$n" = 96 ] || die "the ACL scan read $n of 96 entries"
: > "$OUT/acl-valid.txt"
while read -r e w0 w4; do
	[ $(( w0 & VALID )) != 0 ] || continue
	echo "entry $e template-ones $(( w4 & 7 )) ports $(hex $(( (w4 >> 10) & 0x3f )))" >> "$OUT/acl-valid.txt"
	if [ "$e" = "$ENTRY" ] && [ "$MODE" = run ]; then die "ACL entry $ENTRY is in use"; fi
	if [ "$MODE" = run ] && [ $(( w4 & 7 )) = "$TMPL" ]; then
		die "ACL entry $e may use template $TMPL (its ones plane names none of bits 2:0)"
	fi
done < "$OUT/acl.txt"
say "valid ACL entries: $(awk 'END { print NR }' "$OUT/acl-valid.txt")"
cat "$OUT/acl-valid.txt" >&5

PERMIT=$(reg $ACL_PERMIT)
PORT_EN=$(reg $ACL_PORT_EN)
[ $(( PERMIT & 1 )) = 1 ] && [ $(( PORT_EN & 1 )) = 1 ] ||
	die "ACL lookup or default permit off on the UNI ($PORT_EN, $PERMIT): not the state this image leaves"
ROW0=$(tr_ $KIND_VLAN "$VID" 1)
# No service on the VID: its row (members 3:0, untagged 7:4) is 0 as the
# provisioning sweep leaves it, the boot sentinel 0xf0, or 0x5 (UNI and PON,
# tagged) only when its neighbour reads 0x5 too, which is every row while a
# rule passes any VID. A row of its own is the OLT naming the VID.
case $(( ROW0 & 0xff )) in
0|240) ;;
5)
	nb=$((VID - 1))
	[ "$nb" -ge 2 ] || nb=$((VID + 1))
	[ $(( $(tr_ $KIND_VLAN "$nb" 1) & 0xff )) = 5 ] ||
		die "VLAN row $VID reads $ROW0 and row $nb does not: the OLT provisions VLAN $VID; pick another VID"
	;;
*) die "VLAN row $VID reads $ROW0: the OLT provisions VLAN $VID; pick another VID" ;;
esac
[ "$MODE" = check ] && { say "check done, nothing changed"; exit 0; }

trap restore EXIT
trap 'exit 130' INT TERM
# What restore needs to undo this run, whatever the environment then.
printf 'CTRL0=%s\nENTRY=%s\nTMPL=%s\nVID=%s\nNETDEV=%s\n' "$CTRL0" "$ENTRY" "$TMPL" "$VID" "$NETDEV" > "$STATE"

# ---- snapshots ------------------------------------------------------------

stat_dev() { rd "$SYS/class/net/$1/statistics/$2" || echo 0; }

snap() {
	{
		printf 'mib dump counter port 0,2\nregister get %s 1\n' "$(hex $((LOG_CNT + 4 * CNT)))" | dg
		echo "rx_dev $(stat_dev "$NETDEV" rx_packets)"
		echo "tx_dev $(stat_dev "$NETDEV" tx_packets)"
		echo "rx_parent $(stat_dev "$PARENT" rx_packets)"
		rd "$PROC/odi_nic" | awk '$1 == "rx_pon" || $1 == "rx_pon_dropped"'
		rd "$PROC/odi_omci" | awk '$1 == "frames_delivered" || $1 == "cmd_requests"'
		echo "uptime $(awk '{ print int($1) }' "$PROC/uptime")"
	} > "$OUT/$1.snap"
}

# v SNAP KEY: one value; mib SNAP PORT NAME: one port counter.
v() {
	awk -v k="$2" -v c="$(hex $((LOG_CNT + 4 * CNT)))" '
		$1 == k { print $2; exit }
		k == "log" && tolower($1) == c { print $2; exit }' "$OUT/$1.snap"
}
mib() {
	awk -v p="$2" -v n="$3" '/^Port:/ { cur = $2 } cur == p && $1 == n { print $3; exit }' \
		"$OUT/$1.snap"
}
d() {
	_a=$(v "$1" "$3") _b=$(v "$2" "$3")
	if [ -n "$_a" ] && [ -n "$_b" ]; then echo $(( (_b - _a) & 0xffffffff )); else echo '?'; fi
}
dm() {
	_s=0
	for _n in $4; do
		_a=$(mib "$1" "$3" "$_n") _b=$(mib "$2" "$3" "$_n")
		[ -n "$_a" ] && [ -n "$_b" ] || { echo '?'; return; }
		_s=$(( _s + _b - _a ))
	done
	echo "$_s"
}

neigh() {
	ipr neigh show "$PEER" dev "$NETDEV" 2>/dev/null | awk '{ print $NF }' | head -n 1
}

# window NAME: snapshots around the stick pings and the rest of WIN_S.
window() {
	say "window $1: $WIN_S s ($(date))"
	snap "$1.a"
	t0=$(awk '{ print int($1) }' "$PROC/uptime")
	timeout $((PINGS + 10)) ping -c "$PINGS" -W 1 -I "$NETDEV" "$PEER" > "$OUT/$1.ping" 2>&1
	echo "neigh $(neigh)" >> "$OUT/$1.ping"
	t1=$(awk '{ print int($1) }' "$PROC/uptime")
	rest=$((WIN_S - (t1 - t0)))
	[ "$rest" -le 0 ] || nap "$rest"
	snap "$1.b"
	say "window $1 done ($(date))"
}

got() { sed -n 's/.* \([0-9]*\) packets received.*/\1/p' "$OUT/$1.ping" | head -n 1; }

# ---- the rule --------------------------------------------------------------

# install ACTION: write the rule as odi_sw_acl_drop_set() does, the valid bit
# last; change ACTION (count or trap) of a rule already in. Either is read
# back.
install() {
	_q0=$(cmd_reqs)
	_want=$(want_rows "$1")
	_ones=${_want%%|*} _rest=${_want#*|}
	_zeros=${_rest%%|*} _act=${_rest#*|}
	_cls=0x08
	[ "$1" = trap ] && _cls=0x18
	if [ -z "$(grep '^RULE=' "$STATE")" ]; then
		note "RULE=1"
		# shellcheck disable=SC2086 # the words, on purpose
		tw $KIND_ACL $((ENTRY + 128)) 0 0 0 0 0 &&
			tw $KIND_ACL "$ENTRY" $_zeros &&
			tw $KIND_ACT "$ENTRY" $_act || die "writing the rule failed"
		note "CLASS_OLD=$(reg $((ACL_ACT_EN + 4 * ENTRY)))"
		setr $((ACL_ACT_EN + 4 * ENTRY)) "$_cls" || die "the class word failed"
		# shellcheck disable=SC2086
		tw $KIND_ACL $((ENTRY + 128)) $_ones || die "writing the rule failed"
	else
		# shellcheck disable=SC2086
		tw $KIND_ACT "$ENTRY" $_act || die "rewriting the action failed"
		setr $((ACL_ACT_EN + 4 * ENTRY)) "$_cls" || die "the class word failed"
	fi
	_q1=$(cmd_reqs)
	_got=$(rule_rows)
	[ "$_got" = "$_want" ] || die "rule read back as [$_got], written [$_want]"
	[ "$(reg $((ACL_ACT_EN + 4 * ENTRY)))" = "$(hex $_cls)" ] || die "the class word did not take"
	say "rule $1: entry $ENTRY, VID $VID from port 0, read back as written (omcid driver calls meanwhile: $(( ${_q1:-0} - ${_q0:-0} )))"
	echo "install $1: omcid driver calls during the write: $(( ${_q1:-0} - ${_q0:-0} ))" >> "$OUT/writes.txt"
}

# ---- the run ----------------------------------------------------------------

# Slot 0 of the template to the C-tag field; the other slots are left alone,
# since the rule compares none of them.
T=$(reg $((ACL_TMPL + 8 * TMPL)))
note "TMPL_OLD=$T"
setr $((ACL_TMPL + 8 * TMPL)) $(( (T & ~0x7f) | FIELD_CTAG )) || die "the template write failed"
install count

ipr link add link "$PARENT" name "$NETDEV" type vlan id "$VID" || die "ip link add failed"
note "DEV=1"
ipr addr add "$ADDR" dev "$NETDEV" && ipr link set "$NETDEV" up || die "cannot bring $NETDEV up"
nap 2

window w1

install trap
DEBUG_OLD=$(rd "$DEBUG_P")
DESC0=$(timeout "$CAT_S" dmesg 2>/dev/null | grep -c 'odi_nic: rx ring')
if [ "$DEBUG_OLD" = N ]; then
	note "DEBUG_OLD=N"
	timeout "$CAT_S" sh -c 'echo 1 > "$1"' sh "$DEBUG_P"
fi
window w2
if [ "$DEBUG_OLD" = N ]; then
	timeout "$CAT_S" sh -c 'echo N > "$1"' sh "$DEBUG_P" && unnote DEBUG_OLD
fi
timeout "$CAT_S" dmesg 2>/dev/null | grep 'odi_nic: rx ring' | tail -n +$((DESC0 + 1)) > "$OUT/desc.txt"

RAN3=0
if [ "$ROW_TEST" = 1 ] || { [ "$ROW_TEST" = auto ] && [ "$(got w2)" = 0 ]; }; then
	RAN3=1
	ROW_NEW=$(hex $(( (ROW0 & ~0xff) | 0x09 )))
	note "ROW_OLD=$ROW0"
	note "ROW_NEW=$ROW_NEW"
	tw $KIND_VLAN "$VID" "$ROW_NEW" || die "the VLAN row write failed"
	[ "$(tr_ $KIND_VLAN "$VID" 1)" = "$ROW_NEW" ] || die "the VLAN row did not take"
	say "VLAN row $VID: $ROW0 -> $ROW_NEW (members UNI and CPU, untagged on none)"
	window w3
	if [ "$(tr_ $KIND_VLAN "$VID" 1)" = "$ROW_NEW" ]; then
		tw $KIND_VLAN "$VID" "$ROW0" && unnote ROW_OLD ROW_NEW
	fi
fi

# ---- results ----------------------------------------------------------------

rate() { awk -v n="$1" -v s="$2" 'BEGIN { if (s > 0 && n ~ /^[0-9]+$/) printf "%.2f", n / s; else print "?" }'; }

: > "$RES"
res "vlan-probe: VID $VID, entry $ENTRY, template $TMPL, counter $CNT, $NETDEV on $PARENT, $ADDR, peer $PEER"
res "baseline: $(tr '\n' ';' < "$OUT/baseline.txt")"
res "valid ACL entries: $(tr '\n' ';' < "$OUT/acl-valid.txt")"
for w in w1 w2 w3; do
	[ -f "$OUT/$w.b.snap" ] || continue
	s=$(d "$w.a" "$w.b" uptime)
	n=$(d "$w.a" "$w.b" log)
	rx=$(d "$w.a" "$w.b" rx_dev)
	tx=$(d "$w.a" "$w.b" tx_dev)
	p2=$(dm "$w.a" "$w.b" 2 "ifOutBroadcastPkts ifOutMulticastPkts")
	p0=$(dm "$w.a" "$w.b" 0 "ifInBroadcastPkts ifInMulticastPkts")
	eval "S_$w=\$s N_$w=\$n RX_$w=\$rx P2_$w=\$p2"
	res "$w ($s s): counted $n ($(rate "$n" "$s")/s), $NETDEV rx $rx tx $tx," \
		"port 0 in bcast+mcast $p0, port 2 out bcast+mcast $p2 ($(rate "$p2" "$s")/s)," \
		"stick ping $(got "$w")/$PINGS, neighbour $PEER $(sed -n 's/^neigh //p' "$OUT/$w.ping")," \
		"rx_pon_dropped +$(d "$w.a" "$w.b" rx_pon_dropped), omci frames +$(d "$w.a" "$w.b" frames_delivered)," \
		"omcid driver calls +$(d "$w.a" "$w.b" cmd_requests)"
done
res "writes: $(tr '\n' ';' < "$OUT/writes.txt")"

# The first RX descriptors after odi_nic.debug went on, decoded: reason
# (opts3 20:13), source port (31:28), the descriptor C-tag flag and field
# (opts2 16, 15:0), and bytes 12-15 of the frame (0x8100 then the TCI when
# the tag is still in it).
if [ -s "$OUT/desc.txt" ]; then
	while read -r line; do
		o2=$(echo "$line" | sed -n 's/.*opts2=\(0x[0-9a-f]*\).*/\1/p')
		o3=$(echo "$line" | sed -n 's/.*opts3=\(0x[0-9a-f]*\).*/\1/p')
		b=$(echo "$line" | sed -n 's/.*bytes 12-23 \([0-9a-f]*\) .*/\1/p')
		[ -n "$o2" ] && [ -n "$o3" ] || continue
		res "descriptor: reason $(( (o3 >> 13) & 0xff )) src_port $(( (o3 >> 28) & 0xf ))" \
			"ctag_flag $(( (o2 >> 16) & 1 )) ctag_field $(hex $(( o2 & 0xffff ))) bytes12-15 $b"
	done < "$OUT/desc.txt"
else
	res "descriptor: none logged (odi_nic.debug logs the first 6 since boot, and was ${DEBUG_OLD:-?} before)"
fi

res "verdicts:"
N1=${N_w1:-?} N2=${N_w2:-?} R1=${RX_w1:-?} R2=${RX_w2:-?} B1=${P2_w1:-?} B2=${P2_w2:-?}
num() { case $1 in *[!0-9]*|'') return 1 ;; esac; }
if ! num "$N1" || ! num "$N2" || [ $((N1 + N2)) = 0 ]; then
	res "  frames of VLAN $VID from the router: NONE counted -- is the router VLAN up and the broadcast ping running? Nothing below is conclusive"
else
	res "  frames of VLAN $VID from the router counted on the UNI: $N1 + $N2 (the C-tag rule matches)"
fi
if num "$R1" && num "$N1"; then
	if [ "$R1" -gt 0 ]; then
		res "  without the trap, tagged frames reached $NETDEV ($R1 of $N1 counted): the tag survives the way to the CPU today"
	else
		res "  without the trap, none reached $NETDEV"
	fi
fi
if num "$R2" && num "$N2" && [ "$N2" -gt 0 ]; then
	if [ $((R2 * 10)) -ge $((N2 * 9)) ]; then
		res "  trap to the IP stack: PASS ($R2 frames on $NETDEV for $N2 counted)"
	elif [ "$R2" -gt 0 ]; then
		res "  trap to the IP stack: PARTIAL ($R2 frames on $NETDEV for $N2 counted)"
	else
		res "  trap to the IP stack: FAIL (none of $N2 reached $NETDEV; see the descriptors: the tag may be taken off)"
	fi
fi
for w in w1 w2 w3; do
	[ -f "$OUT/$w.ping" ] || continue
	g=$(got "$w") s=$(sed -n 's/^neigh //p' "$OUT/$w.ping")
	case "$g:$s" in
	0:REACHABLE|0:STALE|0:DELAY|0:PROBE|[1-9]*:*)
		res "  $w the stick reaches the router tagged: PASS (ping $g/$PINGS, neighbour $s)" ;;
	*)
		res "  $w the stick reaches the router tagged: FAIL (ping $g/$PINGS, neighbour ${s:-none}; check the router capture for untagged frames from the stick)" ;;
	esac
done
if num "$B2" && num "$N2" && [ "$N2" -gt 0 ]; then
	if [ $((B2 * 10)) -lt "$N2" ]; then
		res "  with the trap, VLAN $VID kept off the PON port: PASS (port 2 sent $B2 broadcast+multicast for $N2 counted; w1 sent $B1 for $N1)"
	else
		res "  with the trap, VLAN $VID kept off the PON port: FAIL or noise (port 2 sent $B2 broadcast+multicast for $N2 counted; w1 sent $B1 for $N1)"
	fi
fi
[ "$RAN3" = 1 ] && res "  w3 ran: compare its ping with w2; reaching the router only with the VLAN row is a NO-GO for rules of our own alone"
res "  isolation: rx_pon_dropped w1 +$(d w1.a w1.b rx_pon_dropped) w2 +$(d w2.a w2.b rx_pon_dropped) (0 expected)"
grep -q '^state 5 ' "$PROC/odi_gpon/status" 2>/dev/null && res "  ONU still O5" || res "  ONU NOT in O5 at the end"
exit 0

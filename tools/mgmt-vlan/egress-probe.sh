#!/bin/sh
# SPDX-FileCopyrightText: 2026 Andre Ziviani
# SPDX-License-Identifier: GPL-2.0-or-later

#
# egress-probe.sh -- whether the frames the stick sends on its management
# VLAN (MGMT_VLAN, docs/SWITCH.md, "The management VLAN") leave the host port
# tagged, and which switch state decides it (issue #457). Runs ON THE STICK,
# under busybox ash, on any image of this tree:
#
#     nohup sh /var/tmp/egress-probe.sh > /var/tmp/egress-probe.log 2>&1 &
#
# The tag itself is seen only on the far side of the host port: capture
# there for the whole run (tcpdump -e -n -i <port to the stick> vlan or arp)
# and match the phases below by their times, printed as they start and end.
# The stick pings an address nobody holds, so what it sends is ARP requests,
# which the capture shows tagged (802.1Q vlan $VID) or not.
#
#   on   MGMT_VLAN=$VID and MGMT_VLAN_ADDR=$ADDR saved with flash set and
#        applied with apply.sh mgmt-vlan; the switch state read; $PINGS pings
#        of $PEER out of the VLAN device.
#   row  only when VLAN row $VID still has the host port in its untag set
#        (ROW_TEST=auto, the default; 0 never, 1 whenever that is so): the
#        row written with the host port out of the set, the pings again, the
#        row put back. On an image whose driver keeps the row itself
#        (odi_sw_vlan_mgmt_row()) the bit is already clear and this is
#        skipped; on one without it, the capture tells whether that one bit
#        is what takes the tag off.
#
# The registers read, before the keys, with the VLAN on and at the end:
# VLAN row $VID and row $REF_VID (no management VLAN on it) through the table
# engine, the four egress tag modes, VLAN_SETUP, VLAN_INGRESS_CHECK,
# VLAN_ACCEPT_FRAMES, the PVIDs, SVLAN_SETUP, SVLAN_UPLINK_PORTS, the port
# isolation words, ACL template 0 and the class words of entries 6 and 7.
#
# What it changes, and puts back on every way out (the EXIT trap; `restore`
# after a SIGKILL, from the state file): the two keys (back to what they held
# before, empty when they were not set, then apply.sh mgmt-vlan again) and,
# in the row phase, VLAN row $VID (put back only while it still reads what
# this script wrote: a cmd 51 since has rewritten it, and its word stands).
# Nothing else: no boot slot variable, no service, no link. The row is
# written with `diag register set`, as odi_switch_table_write() does, one
# command at a time, so a kernel table write could fall between two of them:
# the row is read back after each write, and the omcid driver calls made
# meanwhile are reported.
#
# `sh egress-probe.sh check` prints the state the run would start from and
# changes nothing.
#
# Settings, from the environment:
#   VID ADDR PEER    the VLAN, the stick address/len on it, the address
#                    pinged (2222, 192.168.222.1/24, 192.168.222.9)
#   REF_VID          a row to compare with, no management VLAN on it (VID+1)
#   PINGS            pings a phase (6)
#   ROW_TEST         auto, 1 or 0 (above)
#   OUT              snapshots, state and results (/var/tmp/egress-probe)
#   PROC SYS         /proc and /sys, for a host run against stubs
#   FLASH APPLY      the flash accessor and apply.sh, the same
#
# POSIX sh; busybox timeout, awk, sed, ping, pidof; iproute2 ip; diag; flash.

PATH=${PATH:+$PATH:}/sbin:/usr/sbin:/bin:/usr/bin
export PATH
set -u
trap '' HUP

MODE=${1:-run}
VID=${VID:-2222}
ADDR=${ADDR:-192.168.222.1/24}
PEER=${PEER:-192.168.222.9}
REF_VID=${REF_VID:-$((VID + 1))}
PINGS=${PINGS:-6}
ROW_TEST=${ROW_TEST:-auto}
OUT=${OUT:-/var/tmp/egress-probe}
PROC=${PROC:-/proc}
SYS=${SYS:-/sys}
FLASH=${FLASH:-/etc/scripts/flash}
APPLY=${APPLY:-/etc/scripts/apply.sh}

DIAG_S=10	# one diag batch: a few register commands
IP_S=5		# one ip call
CAT_S=5		# one read of a /proc or /sys file
FLASH_S=15	# one flash set: a rewrite of odi.conf on jffs2
APPLY_S=30	# apply.sh itself; the change runs one second later, in the background
SETTLE_S=20	# for the applied change to show in the parameter and the device
STATE=$OUT/state
RES=$OUT/results.txt
PARAM=$SYS/module/odi_switch/parameters/mgmt_vlan
CLASH=$SYS/module/odi_switch/parameters/mgmt_vlan_clash
SVC=$SYS/module/odi_switch/parameters/service_vids
NETDEV=mgmt

# The table engine (odi_switch_hw.h, docs/SWITCH.md).
TBL_CMD=0x12000		# TABLE_CMD: START 31, ROW 20:9, METHOD 6:4, IS_WRITE 3, KIND 2:0
TBL_STATUS=0x12004	# bit 13 set while an operation runs
TBL_WR=0x12008		# TABLE_WRITE_WORD(0)
TBL_RD=0x1201c		# TABLE_READ_WORD(0)
KIND_VLAN=1
UNTAG_HOST=0x10		# a VLAN row: members 3:0, untagged 7:4; the host port is port 0

exec 5>&1
say() { echo "egress-probe: $(date +%H:%M:%S) $*" >&5; }
die() { say "$*"; exit 1; }
res() { echo "$*" >> "$RES"; say "$*"; }

hex() { printf '0x%08x' $(( $1 & 0xffffffff )); }
dg() { timeout "$DIAG_S" diag 4>&-; }
nap() {
	sleep "$1" 4>&- &
	wait $!
}
ipr() { timeout "$IP_S" ip "$@"; }
rd() { timeout "$CAT_S" cat "$1" 2>/dev/null; }
fl() { timeout "$FLASH_S" "$FLASH" "$@"; }
key() { fl get "$1" 2>/dev/null | sed -n "s/^$1=//p" | head -n 1; }

regs() {
	printf 'register get %s %s\n' "$(hex "$1")" "$2" | dg |
		awk '$1 ~ /^0x[0-9a-f]+$/ { for (i = 2; i <= NF; i++) print $i }'
}
reg() { regs "$1" 1; }

# The table command word for ROW of the VLAN table, read (0) or write (1):
# the word the engine holds, its fields replaced.
ctrl() {
	_c=$(( CTRL0 & ~(0x80000000 | (0xfff << 9) | (7 << 4) | (1 << 3) | 7) ))
	hex $(( _c | 0x80000000 | (($1 & 0xfff) << 9) | (1 << 4) | ($2 << 3) | KIND_VLAN ))
}

# vrow ROW: one VLAN row word, empty when the read failed.
vrow() {
	{
		printf 'register set %s %s\n' "$(hex $TBL_CMD)" "$(ctrl "$1" 0)"
		printf 'register get %s 1\n' "$(hex $TBL_RD)"
	} | dg | awk '$1 ~ /^0x[0-9a-f]+$/ { print $2 }' | tail -n 1
}

# vset ROW WORD: write one VLAN row, check the engine went idle and the row
# reads WORD back.
vset() {
	{
		printf 'register set %s %s\n' "$(hex $TBL_WR)" "$(hex "$2")"
		printf 'register set %s %s\n' "$(hex $TBL_CMD)" "$(ctrl "$1" 1)"
		printf 'register get %s 1\n' "$(hex $TBL_STATUS)"
	} | dg > "$OUT/vset.out" || { say "VLAN row $1: diag failed"; return 1; }
	_s=$(awk '$1 ~ /^0x[0-9a-f]+$/ { print $2 }' "$OUT/vset.out" | tail -n 1)
	[ -n "$_s" ] && [ $(( _s & 0x2000 )) = 0 ] || { say "VLAN row $1: engine status ${_s:-unread}"; return 1; }
	_r=$(vrow "$1")
	[ -n "$_r" ] && [ $(( _r )) = $(( $2 )) ] || { say "VLAN row $1 reads ${_r:-nothing}, not $(hex "$2")"; return 1; }
}

cmd_reqs() { rd "$PROC/odi_omci" | awk '$1 == "cmd_requests" { print $2 }'; }

# snap NAME: every register of the header, to OUT/NAME.txt and the log.
snap() {
	_snap=$1
	{
		echo "# $_snap $(date +%H:%M:%S): name address words"
		echo "VLAN_ROW$VID $(vrow "$VID")"
		echo "VLAN_ROW$REF_VID $(vrow "$REF_VID")"
		for r in "PORT_EGRESS_TAG_MODE 0x2a000 4" "VLAN_ACCEPT_FRAMES 0x13000 1" \
			 "VLAN_INGRESS_CHECK 0x13004 1" "VLAN_SETUP 0x13008 1" "PORT_VLAN_INDEX 0x1300c 2" \
			 "SVLAN_SETUP 0x1400c 1" "SVLAN_UPLINK_PORTS 0x230c4 1" "PORT_ISOLATION 0x27000 2" \
			 "ACL_TMPL0 0x15008 2" "ACL_ACT_EN6 0x15060 2"; do
			# shellcheck disable=SC2086 # three words, on purpose
			set -- $r
			echo "$1 $2 $(regs "$2" "$3" | tr '\n' ' ')"
		done
		echo "mgmt_vlan $(rd "$PARAM") clash $(rd "$CLASH") service_vids $(rd "$SVC")"
		echo "onu $(rd "$PROC/odi_gpon/status" | head -n 1)"
		echo "dev $(ipr -o -4 addr show dev $NETDEV 2>/dev/null | awk '{ print $4 }') tx $(rd "$SYS/class/net/$NETDEV/statistics/tx_packets")"
	} > "$OUT/$_snap.txt"
	cat "$OUT/$_snap.txt" >&5
}

# pings NAME: the pings of one phase, between two time stamps.
pings() {
	say "phase $1: $PINGS pings of $PEER out of $NETDEV, start"
	timeout $((PINGS + 10)) ping -c "$PINGS" -W 1 -I "$NETDEV" "$PEER" > "$OUT/$1.ping" 2>&1
	say "phase $1: end ($(sed -n 's/.* \([0-9]*\) packets transmitted.*/\1/p' "$OUT/$1.ping" | head -n 1) sent)"
}

# settle WANT [ADDRESS]: wait until the parameter reads WANT and, with an
# ADDRESS (a.b.c.d/len), the device holds it; bounded by SETTLE_S.
settle() {
	_n=0
	while [ "$_n" -lt "$SETTLE_S" ]; do
		_p=$(rd "$PARAM")
		if [ "$_p" = "$1" ]; then
			[ -z "${2:-}" ] && return 0
			ipr -o -4 addr show dev $NETDEV 2>/dev/null | grep -q " ${2%/*}/" && return 0
		fi
		nap 1
		_n=$((_n + 1))
	done
	return 1
}

# apply KEYS: flash set each KEY=VALUE word, then apply.sh mgmt-vlan.
apply_keys() {
	for _kv in "$@"; do
		fl set "${_kv%%=*}" "${_kv#*=}" > /dev/null || { say "flash set ${_kv%%=*} failed"; return 1; }
	done
	timeout "$APPLY_S" "$APPLY" mgmt-vlan >> "$OUT/apply.out" 2>&1 ||
		{ say "apply.sh mgmt-vlan failed (see $OUT/apply.out)"; return 1; }
}

# ---- the way back ---------------------------------------------------------

restore() {
	trap '' INT TERM
	[ -f "$STATE" ] || return 0
	OLD_VLAN='' OLD_ADDR='' ROW_OLD='' ROW_NEW='' CTRL0='' KEYS=''
	# shellcheck disable=SC1090 # written by this script
	. "$STATE"
	[ -n "$CTRL0" ] || CTRL0=$(reg $TBL_CMD)
	bad=0
	if [ -n "$ROW_OLD" ]; then
		now=$(vrow "$VID")
		if [ -n "$now" ] && [ $(( now )) = $(( ROW_NEW )) ]; then
			vset "$VID" "$ROW_OLD" || bad=1
		else
			say "VLAN row $VID reads ${now:-nothing}, not what the row phase wrote: left as it is"
		fi
	fi
	if [ -n "$KEYS" ]; then
		apply_keys "MGMT_VLAN=$OLD_VLAN" "MGMT_VLAN_ADDR=$OLD_ADDR" || bad=1
		if [ -n "$OLD_VLAN" ] && [ "$OLD_VLAN" != 0 ] && [ -n "$OLD_ADDR" ]; then
			settle "$OLD_VLAN" "$OLD_ADDR" || { say "mgmt_vlan reads $(rd "$PARAM"), not $OLD_VLAN"; bad=1; }
		else
			settle 0 || { say "mgmt_vlan reads $(rd "$PARAM"), not 0"; bad=1; }
		fi
	fi
	if [ "$bad" = 0 ]; then
		mv "$STATE" "$STATE.done"
		say "restored: MGMT_VLAN='$(key MGMT_VLAN)' MGMT_VLAN_ADDR='$(key MGMT_VLAN_ADDR)' mgmt_vlan $(rd "$PARAM")"
		[ ! -f "$RES" ] || echo "restored" >> "$RES"
	else
		say "restore INCOMPLETE; run: sh $0 restore"
		[ ! -f "$RES" ] || echo "restore INCOMPLETE" >> "$RES"
	fi
}

note() { echo "$1" >> "$STATE"; }
# unnote KEY...: forget what has been put back already.
unnote() {
	for _k in "$@"; do
		grep -v "^$_k=" "$STATE" > "$STATE.new"
		mv "$STATE.new" "$STATE"
	done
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
rm -f "$OUT"/*.txt "$OUT"/*.ping "$OUT"/*.out "$STATE.done"
command -v diag > /dev/null || die "no diag"
[ -x "$FLASH" ] || die "no $FLASH"
[ -x "$APPLY" ] || die "no $APPLY"
[ -w "$PARAM" ] || die "no $PARAM: this image has no management VLAN"
for n in "$VID" "$REF_VID"; do
	case $n in
	*[!0-9]*|'') die "VID and REF_VID must be 2 to 4094" ;;
	esac
	[ "$n" -ge 2 ] && [ "$n" -le 4094 ] || die "VID and REF_VID must be 2 to 4094"
done
case $ROW_TEST in
auto|0|1) ;;
*) die "ROW_TEST must be auto, 0 or 1" ;;
esac
OLD_VLAN=$(key MGMT_VLAN)
OLD_ADDR=$(key MGMT_VLAN_ADDR)
CTRL0=$(reg $TBL_CMD)
[ -n "$CTRL0" ] || die "cannot read the table engine (diag register get)"
[ -n "$(vrow "$VID")" ] || die "cannot read VLAN row $VID"

say "MGMT_VLAN='$OLD_VLAN' MGMT_VLAN_ADDR='$OLD_ADDR' before the run"
snap before
[ "$MODE" = check ] && { say "check done, nothing changed"; exit 0; }
if [ -n "$OLD_VLAN" ] && [ "$OLD_VLAN" != 0 ] && [ "$OLD_VLAN" != "$VID" ]; then
	die "MGMT_VLAN is $OLD_VLAN: turn it off first, or run with VID=$OLD_VLAN"
fi

trap restore EXIT
trap 'exit 130' INT TERM
printf "CTRL0=%s\nVID=%s\nOLD_VLAN='%s'\nOLD_ADDR='%s'\n" "$CTRL0" "$VID" "$OLD_VLAN" "$OLD_ADDR" > "$STATE"
: > "$RES"

# ---- on -------------------------------------------------------------------

note "KEYS=1"
apply_keys "MGMT_VLAN=$VID" "MGMT_VLAN_ADDR=$ADDR" || die "the keys did not apply"
settle "$VID" "$ADDR" || die "the management VLAN did not come up: mgmt_vlan $(rd "$PARAM"), clash $(rd "$CLASH"); see the network lines of /var/log/services.log"
snap on
pings on
ROW=$(vrow "$VID")
res "on: VLAN row $VID $ROW, host port $( [ $(( ${ROW:-0} & UNTAG_HOST )) = 0 ] && echo tagged || echo untagged) by the row; egress tag modes $(regs 0x2a000 4 | tr '\n' ' ')"

# ---- row ------------------------------------------------------------------

if [ "$ROW_TEST" != 0 ] && [ -n "$ROW" ] && [ $(( ROW & UNTAG_HOST )) != 0 ]; then
	NEW=$(hex $(( ROW & ~UNTAG_HOST )))
	q0=$(cmd_reqs)
	note "ROW_OLD=$ROW"
	note "ROW_NEW=$NEW"
	vset "$VID" "$NEW" || die "the row write failed"
	say "VLAN row $VID $ROW -> $NEW"
	pings row
	snap row
	now=$(vrow "$VID")
	if [ -n "$now" ] && [ $(( now )) = $(( NEW )) ]; then
		vset "$VID" "$ROW" || die "putting the row back failed"
		unnote ROW_OLD ROW_NEW
		say "VLAN row $VID back to $ROW"
	else
		say "VLAN row $VID reads ${now:-nothing} after the row phase: rewritten meanwhile, left as it is"
		unnote ROW_OLD ROW_NEW
	fi
	res "row: VLAN row $VID written $NEW for the phase; omcid driver calls meanwhile $(( $(cmd_reqs) - q0 ))"
else
	res "row: skipped (ROW_TEST=$ROW_TEST, VLAN row $VID ${ROW:-unread})"
fi

snap after
res "compare the far-side capture over the phases above: ARP requests from ${ADDR%/*} tagged 802.1Q vlan $VID, or not"
exit 0

#!/bin/sh
# SPDX-FileCopyrightText: 2026 Andre Ziviani
# SPDX-License-Identifier: GPL-2.0-or-later

#
# storm-probe.sh -- settle, on a stick, whether the switch storm control block
# the driver uses for ME 298 (docs/SWITCH.md#storm-control) does what the
# register facts say: a meter in packet mode bound to the broadcast class of a
# port drops the broadcasts of that port above its rate, and the latch of the
# meter says so. Runs ON THE STICK, under busybox ash, on any image of this
# tree (it writes the registers itself through `diag register`, it does not
# need the kernel commands):
#
#     nohup sh /var/tmp/storm-probe.sh > /var/tmp/storm-probe.log 2>&1 &
#
# `sh storm-probe.sh check` reads and prints the registers and changes
# nothing. `sh storm-probe.sh restore` undoes what a run killed with SIGKILL
# left behind, from its state file.
#
# What it measures, one window each (WIN_S seconds, 20 by default):
#
#   a  baseline: broadcasts at about WORKERS a second enter port $PORT, no
#      limit. Counted: port $PORT in broadcast, port 0 out broadcast, port 2
#      out broadcast (MIB counters), and the latch of meter $METER.
#   b  the same with meter $METER in packet mode at $RATE_PPS packets a
#      second, bound to the broadcast class of port $PORT (selector first,
#      then the enable bit, as the driver does it). The frames that leave
#      should fall to about $RATE_PPS a second and the latch should be set.
#
# Where the frames come from, by PORT:
#
#   3 (default)  the stick itself: WORKERS parallel busybox arping runs send
#                broadcast ARP requests of their own, which enter the switch
#                from the CPU port. Measured on the ISP2 test stick (5 packets/s, meter 14,
#                20 s windows): the meter latched but 400 of 400 broadcasts
#                still left, so frames the CPU sends are NOT dropped by storm
#                control. They carry a CPU tag naming their destination ports
#                (odi_nic_hw.h, odi_nic_tx_pack), which may be why; that is an
#                inference. This mode therefore only shows that a meter counts
#                a class, never that it drops: not policed. Use PORT 0 for a drop.
#   0            the UNI: the host has to send the broadcasts. Run on the host,
#                on the interface that faces the stick, for the whole run
#                (about 2 * WIN_S + 30 s):
#
#                  python3 -c 'import socket,time; s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); s.setsockopt(socket.SOL_SOCKET,socket.SO_BROADCAST,1); s.setsockopt(socket.SOL_SOCKET,socket.SO_BINDTODEVICE,b"IFACE\0"); [(s.sendto(b"x"*40,("255.255.255.255",9)),time.sleep(0.01)) for _ in range(6000)]'
#
#                that is 100 broadcasts a second. Measured on the ISP2 test stick with the
#                router sending 100 a second (5 packets/s, meter 14, 20 s):
#                1965 entered port 0 and 1965 left the PON port with no
#                limit; with the meter 1968 entered and 107 left, latch set.
#                While meter $METER is bound
#                to port 0 the host broadcasts above $RATE_PPS a second are
#                dropped, ARP from the router included, for WIN_S seconds.
#                A frame to the CPU from the host was held back by neither
#                storm control nor a CPU limit on the other implementation
#                board, so the stick management is not expected to go.
#
# What it changes, and puts back on every way out (the EXIT trap; restore for
# SIGKILL): the broadcast class enable and selector words for port $PORT,
# meter $METER (rate, bucket, unit) and its latch bit. Nothing else: no flash,
# no config store, no boot slot variable, no service. Meter $METER defaults
# to 14, the top of the pool the driver draws from the bottom of (meter 15 is
# the CPU port queue meter, rate 5000 after module load); the run
# refuses to start when any storm class is already on for the port or the
# meter is not at its reset value, so it never takes over something the
# driver or the other implementation set.
#
# Settings, from the environment:
#   PORT        0 (UNI, host sends) or 3 (CPU, the stick sends); default 3
#   METER       the meter to use (14; never 15, the CPU port queue meter)
#   RATE_PPS    the limit in packets a second (5)
#   WIN_S       window length in seconds (20)
#   WORKERS     parallel arping runs, PORT 3 only (20)
#   DEV         the interface the arping runs use (the first with an IPv4)
#   OUT         state and results (/var/tmp/storm-probe)
#   DIAG_S      bound of one diag call, seconds (10)
#
# Output to send back: $OUT/results and the output of `sh storm-probe.sh
# check` before and after.
#
# POSIX sh; busybox timeout, awk, arping, ip, sleep.
set -u

PORT=${PORT:-3}
METER=${METER:-14}
RATE_PPS=${RATE_PPS:-5}
WIN_S=${WIN_S:-20}
WORKERS=${WORKERS:-20}
OUT=${OUT:-/var/tmp/storm-probe}
DIAG_S=${DIAG_S:-10}
DEV=${DEV:-}

EN=0x17048      # broadcast class, enable, one bit a port
SEL=0x17058     # broadcast class, meter select, four bits a port
LATCH=0x25084   # meter exceeded latches, write one to clear

STATE=$OUT/state
RES=$OUT/results

trap '' HUP
mkdir -p "$OUT" 2>/dev/null
exec 5>&1
say() { echo "storm-probe: $*" >&5; }
die() { say "$*"; exit 1; }
res() { echo "$*" >> "$RES"; echo "$*" >&5; }

hex() { printf '0x%08x' $(( $1 & 0xffffffff )); }
dg() { timeout "$DIAG_S" diag 4>&-; }
nap() {
	sleep "$1" 4>&- &
	wait $!
}

regs() {
	printf 'register get %s %s\n' "$(hex "$1")" "$2" | dg |
		awk '$1 ~ /^0x[0-9a-f]+$/ { for (i = 2; i <= NF; i++) print $i }'
}
reg() { regs "$1" 1; }
setr() {
	printf 'register set %s %s\n' "$(hex "$1")" "$(hex "$2")" | dg > /dev/null ||
		{ say "register set $(hex "$1") $(hex "$2") failed"; return 1; }
}

# latch: the exceeded bit of the meter, 0 or 1.
latch() {
	_l=$(reg $LATCH)
	_s=$(( _l >> METER ))
	echo $(( _s & 1 ))
}

mhi() { echo $((0x25004 + 8 * METER)); }
mlo() { echo $((0x25008 + 8 * METER)); }

# mib LABEL PORT NAME: one counter from the saved dump LABEL.
mib() {
	awk -v p="$2" -v n="$3" '/^Port:/ { cur = $2 } cur == p && $1 == n { print $3; exit }' \
		"$OUT/$1.mib"
}
mibd() {
	a=$(mib "$1" "$3" "$4")
	b=$(mib "$2" "$3" "$4")
	if [ -n "$a" ] && [ -n "$b" ]; then echo $((b - a)); else echo '?'; fi
}
snap() { printf 'mib dump counter port 0,2,3\n' | dg > "$OUT/$1.mib" 2>&1; }

show_win() {
	r_in=$(mibd "$1.a" "$1.b" "$PORT" ifInBroadcastPkts)
	r_h=$(mibd "$1.a" "$1.b" 0 ifOutBroadcastPkts)
	r_p=$(mibd "$1.a" "$1.b" 2 ifOutBroadcastPkts)
	r_d=$(mibd "$1.a" "$1.b" "$PORT" ifInDiscards)
	r_l=$(latch)
	res "window $1, $WIN_S s: port $PORT in $r_in, port 0 out $r_h, port 2 out $r_p, port $PORT in discards $r_d, latch $r_l"
}

print_regs() {
	say "enable  $EN = $(reg $EN)"
	say "select  $SEL = $(reg $SEL)"
	say "unicast enable 0x17040 = $(reg 0x17040), multicast enable 0x17044 = $(reg 0x17044)"
	say "meter $METER high $(hex "$(mhi)") = $(reg "$(mhi)"), low $(hex "$(mlo)") = $(reg "$(mlo)")"
	say "latches $LATCH = $(reg $LATCH)"
}

# What a run puts back: the words as they were, saved before anything is
# written. Written to the state file at once, so restore works after SIGKILL.
save_state() {
	{
		echo "EN_WORD=$(reg $EN)"
		echo "SEL_WORD=$(reg $SEL)"
		echo "HI_WORD=$(reg "$(mhi)")"
		echo "LO_WORD=$(reg "$(mlo)")"
		echo "PORT=$PORT"
		echo "METER=$METER"
	} > "$STATE"
}

restored=0
do_restore() {
	[ "$restored" = 0 ] || return 0
	[ -f "$STATE" ] || return 0
	restored=1
	# shellcheck disable=SC1090
	. "$STATE"
	# Off first, then the selector, then the meter: the class is never live
	# against a meter that is being changed.
	setr $EN "$EN_WORD"
	setr $SEL "$SEL_WORD"
	setr "$(mhi)" "$HI_WORD"
	setr "$(mlo)" "$LO_WORD"
	setr $LATCH $((1 << METER))
	say "restored: enable $(reg $EN), select $(reg $SEL), meter $METER $(reg "$(mhi)") $(reg "$(mlo)")"
	rm -f "$STATE"
}

case "${1:-run}" in
check)
	print_regs
	exit 0 ;;
restore)
	do_restore
	exit 0 ;;
run) ;;
*) die "usage: sh storm-probe.sh [run|check|restore]" ;;
esac

[ "$PORT" = 0 ] || [ "$PORT" = 3 ] || die "PORT must be 0 or 3"
[ "$METER" -ge 0 ] && [ "$METER" -le 14 ] || die "METER must be 0 to 14 (15 is the CPU port queue meter)"
[ ! -f "$STATE" ] || die "a state file is left from an earlier run: sh storm-probe.sh restore"

# A run starts only from the reset state, so it cannot take over anything.
for r in 0x17040 0x17044 0x17048; do
	v=$(reg $r)
	[ -n "$v" ] || die "cannot read the switch (diag register get)"
	bit=$(( 1 << PORT ))
	[ $(( v & bit )) -eq 0 ] || die "a storm class is already on for port $PORT ($r = $v)"
done
hi=$(reg "$(mhi)")
[ $(( hi & 0x7ffff )) -eq $((0x7ffff)) ] || die "meter $METER is not at its reset rate ($hi): something uses it"

if [ "$PORT" = 3 ]; then
	if [ -z "$DEV" ]; then
		DEV=$(ip -o -4 addr show 2>/dev/null | awk '$2 != "lo" { print $2; exit }')
	fi
	[ -n "$DEV" ] || die "no interface with an IPv4 address for arping (set DEV)"
	SRC=$(ip -o -4 addr show dev "$DEV" 2>/dev/null | awk '{ print $4; exit }')
	SRC=${SRC%%/*}
	[ -n "$SRC" ] || die "$DEV has no IPv4 address"
fi

rm -f "$RES"
save_state
trap 'do_restore' EXIT INT TERM
say "run: port $PORT meter $METER limit $RATE_PPS packets/s window ${WIN_S}s"
print_regs

# window LABEL: traffic for WIN_S seconds, counters before and after.
window() {
	TMO=$((WIN_S + 5))
	snap "$1.a"
	if [ "$PORT" = 3 ]; then
		i=0
		while [ "$i" -lt "$WORKERS" ]; do
			timeout "$TMO" arping -b -c "$WIN_S" -w "$WIN_S" -I "$DEV" -s "$SRC" 192.0.2.77 > /dev/null 2>&1 4>&- &
			i=$((i + 1))
		done
	fi
	nap "$WIN_S"
	snap "$1.b"
	wait
}

setr $LATCH $((1 << METER))
window a
show_win a

# The limit, in the order the driver writes it: the meter, the selector, then
# the enable bit. LO: bucket 0x3fff in bits 16..1, bit 17 the packet unit.
lo=$(reg "$(mlo)")
newhi=$(( hi & ~0x7ffff ))
newhi=$(( newhi | RATE_PPS ))
newlo=$(( lo & ~0x3fffe ))
newlo=$(( newlo | 0x7ffe ))
newlo=$(( newlo | 0x20000 ))
setr "$(mhi)" "$newhi"
setr "$(mlo)" "$newlo"
rb_hi=$(reg "$(mhi)")
rb_lo=$(reg "$(mlo)")
res "meter $METER read back: high $rb_hi low $rb_lo, want rate $RATE_PPS and unit bit 17 set"
sel=$(reg $SEL)
shift4=$(( 4 * PORT ))
selmask=$(( 0xf << shift4 ))
newsel=$(( sel & ~selmask ))
newsel=$(( newsel | (METER << shift4) ))
setr $SEL "$newsel"
en=$(reg $EN)
setr $EN $(( en | (1 << PORT) ))
rb_en=$(reg $EN)
rb_sel=$(reg $SEL)
res "class read back: enable $rb_en select $rb_sel"
setr $LATCH $((1 << METER))
window b
show_win b
rb_l=$(latch)
res "latch after window b: $rb_l"

do_restore
expect=$((RATE_PPS * WIN_S))
res "---- done: compare port 0 out broadcast of a and b, about $expect expected in b ----"
exit 0

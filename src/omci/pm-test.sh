#!/bin/sh
# SPDX-FileCopyrightText: 2026 Andre Ziviani
# SPDX-License-Identifier: GPL-2.0-or-later

# FEC performance monitoring history data (class 312) on omcid's 15-minute
# interval framework (respond/pm.c).
#
# The counters come in through -n, a file in the shape of
# /proc/odi_gpon/counters, and the interval clock through -t, a file holding
# seconds, so a test moves 15 minutes by writing a number.
#
# Covered: Create as the OLT does it (threshold data id only); a Get before
# anything happens; Get current data against Get (the interval in progress
# against the completed one); each attribute following its driver counter
# (corrected bytes, corrected code words, uncorrectable code words; total code
# words stays 0); FEC seconds counting only seconds with new uncorrectable
# code words; the interval ending on the 15-minute mark and Interval end time
# stepping; two intervals passing unobserved; Synchronize time moving the
# boundary to the OLT's quarter hour and clearing the counts; saturation at
# 32 bits; a second entity with its own baseline; Delete, MIB reset and a new
# Create starting from zero.
#
# GEM port network CTP PM (class 341) and GEM port PM (class 267) count from
# the flows file (-p, the shape of /proc/odi_gpon/flows): Received GEM frames
# (341 attr 4) and Received packets (267 attr 5) are the downstream gem_frames
# of the flows of the port the GEM port network CTP of the same instance id
# names; the rest stay 0. Covered: a count since Create over two intervals,
# a second flow of the port adding in, flows of other ports and every upstream
# line ignored, a flow created again (its total falls) counting from zero
# without touching the other flow, a flow gone and back, a flow that existed
# before the entity not counted, no flows file at all, the unmapped attributes
# at 0, and Synchronize time clearing the history.
#
# The Ethernet classes (24, 296, 321, 322, 334) count the UNI port counters
# (-u, the shape of /proc/odi_sw_mib): each attribute follows the counter the
# table at the top of respond/pm.c names, receive counters upstream (322, 334
# up, 296) and transmit counters downstream (321, 334 down), the counters it
# has no source for stay 0, a 32-bit counter that wraps and a 64-bit one past
# 32 bits are counted right, a control block of ME 334 it cannot count by
# (a VLAN filter, another parent) answers 0, and a Set of it starts the entity
# again. Threshold crossing alerts: a count that reaches its threshold in ME
# 273 or 274 sets the alarm of the attribute, as a notification; the bit goes
# at the end of the interval and on Synchronize time; a threshold of 0 raises
# nothing; a Delete removes the bitmap.
#
# Run from src/omci, inside the toolchain image (make test-omci-pm):
#   docker run --rm -v "$PWD/../..":/src -w /src/src/omci "$(../../toolchain/image.sh diag)" \
#          sh pm-test.sh
set -u
Q=qemu-mips-static
fail=0
. ./testlib.sh

check() {
	if [ "$2" = "$3" ]; then
		echo "ok    $1"
	else
		echo "FAIL  $1"
		echo "--- expected"; printf '%s\n' "$3"
		echo "--- got";      printf '%s\n' "$2"
		fail=$((fail + 1))
	fi
}

frame() {
	_c=$5
	while [ "${#_c}" -lt 64 ]; do _c="${_c}0"; done
	printf '%s%s0a%s%s%s0000002800000000' "$1" "$2" "$3" "$4" "$_c"
}
send() {   # send <tci> <type> <class> <inst> <contents>
	inject_wait "$log" "$(frame "$1" "$2" "$3" "$4" "$5")"
}
answer() { grep -- "^-> $1" "$log" | tail -1 | cut -c20-83; }

# A fresh transaction id each call; a file, so a call inside $(...) counts too.
rm -f /tmp/pm-n
tci() {
	_n=$(cat /tmp/pm-n 2>/dev/null || echo 0)
	_n=$((_n + 1))
	echo "$_n" > /tmp/pm-n
	printf '%04x' "$_n"
}

# ctrs <cor bytes> <cor cw> <uncor cw> [total cw]: the driver totals. Written
# by rename, so omcid never reads half a file. The total code words line is
# only there when given, as with a driver that does not publish it.
ctrs() {
	printf 'ctr_samples 9\nctr ds_fec_corrected_bits 0\nctr ds_fec_corrected_bytes %s\nctr ds_fec_corrected_cw %s\nctr ds_fec_uncorrectable_cw %s\nctr ds_superframe_loss 0\n' \
		"$1" "$2" "$3" > /tmp/pm-ctr.new
	[ -z "${4:-}" ] || printf 'ctr ds_fec_total_cw %s\n' "$4" >> /tmp/pm-ctr.new
	mv /tmp/pm-ctr.new /tmp/pm-ctr
}
clock() { printf '%s\n' "$1" > /tmp/pm-clk.new; mv /tmp/pm-clk.new /tmp/pm-clk; }

# get <inst> <hist|cur>: attributes 1 and 3-7 of class 312 as hex: interval
# end time (1 byte), corrected bytes, corrected code words, uncorrectable code
# words, total code words (4 each), FEC seconds (2).
get() {
	_t=$(tci)
	if [ "$2" = cur ]; then _ty=5c; else _ty=49; fi
	send "$_t" "$_ty" 0138 "$1" be00
	answer "$_t" | cut -c7-44
}
Z="00000000"
CLS=0138
I1=8001
I2=8002

CAPS=020000ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00000000000000010000000300000002ffffffff000000000000001000000040000000800000000800000000000000100000000f00000440

mkdir -p /var/config /var/run /var/log
# No refusals left from another suite: the checks below read what this one
# was told no.
rm -f /var/log/omcid-unknown.txt
rm -f /var/config/odi.conf /var/config/lastgood.xml /var/config/lastgood_hs.xml \
      /var/config/omci-identity.on /var/run/omcid-mib.snap /var/run/omcid-resume-decision
printf 'state 5 (O5)\nonu_id 1\nsn 4f44495400000001\nalloc_ids 0\n' > /tmp/pm-gpon
ctrs 1000 100 5
clock 1000
printf 'flow_ack_timeouts 0\nflow_saturated 0\n' > /tmp/pm-flows

log=/tmp/omcid-pm.log
: > "$log"
# The UNI counters: every one at a start value, the shape of /proc/odi_sw_mib.
ETHN="ifInOctets ifInMulticastPkts ifInBroadcastPkts etherStatsDropEvents
etherStatsCRCAlignErrors etherStatsFragments etherStatsJabbers
etherStatsRxUndersizePkts etherStatsRxOversizePkts etherStatsRxPkts64Octets
etherStatsRxPkts65to127Octets etherStatsRxPkts128to255Octets
etherStatsRxPkts256to511Octets etherStatsRxPkts512to1023Octets
etherStatsRxPkts1024to1518Octets etherStatsRxPkts1519toMaxOctets
etherStatsTxOctets etherStatsTxMulticastPkts etherStatsTxBroadcastPkts
etherStatsTxUndersizePkts etherStatsTxOversizePkts etherStatsTxPkts64Octets
etherStatsTxPkts65to127Octets etherStatsTxPkts128to255Octets
etherStatsTxPkts256to511Octets etherStatsTxPkts512to1023Octets
etherStatsTxPkts1024to1518Octets etherStatsTxPkts1519toMaxOctets
dot3StatsSingleCollisionFrames dot3StatsMultipleCollisionFrames
dot3StatsDeferredTransmissions dot3StatsLateCollisions
dot3StatsExcessiveCollisions"
# eth name=value name+delta ...: set counters or add to them (the rest keep
# their value), the file written by rename.
eth() {
	for _a in "$@"; do
		case $_a in
		*=*) eval "EV_${_a%%=*}=${_a#*=}" ;;
		*+*) _k=${_a%%+*}; eval "EV_$_k=\$(( \${EV_$_k:-0} + ${_a#*+} ))" ;;
		esac
	done
	{
		for _n in $ETHN; do
			eval "_v=\${EV_$_n:-0}"
			printf 'ctr %s %s\n' "$_n" "$_v"
		done
	} > /tmp/pm-eth.new
	mv /tmp/pm-eth.new /tmp/pm-eth
}
eth ifInOctets=5000 etherStatsCRCAlignErrors=10 dot3StatsSingleCollisionFrames=4 \
    dot3StatsDeferredTransmissions=7

$Q respond/build/omcid -d -c "$CAPS" -g /tmp/pm-gpon -n /tmp/pm-ctr -p /tmp/pm-flows -t /tmp/pm-clk -u /tmp/pm-eth > "$log" 2>&1 &
pid=$!
omcid_up "$log"
send "$(tci)" 4f 0002 0000 ""                      # MIB reset, as the OLT starts

# Create as an OLT does: the threshold data id, nothing else.
send "$(tci)" 44 $CLS $I1 000a
check "Get after Create: interval 0, every count 0" \
      "$(get $I1 hist)" "00${Z}${Z}${Z}${Z}0000"

# 100 bytes in 10 code words corrected, 3 uncorrectable, in one second.
ctrs 1100 110 8
clock 1001
check "Get current data: the three counts since Create, FEC seconds 1" \
      "$(get $I1 cur)" "00$(printf '%08x%08x%08x' 100 10 3)${Z}0001"
check "Get: the completed interval is still empty" \
      "$(get $I1 hist)" "00${Z}${Z}${Z}${Z}0000"
T=$(tci)
send "$T" 49 $CLS $I1 4000
check "the threshold data id is the OLT's, untouched" "$(answer "$T" | cut -c7-10)" "000a"

# The interval ends at 1000 + 900.
clock 1900
check "interval end: Get returns the counts, interval end time 1" \
      "$(get $I1 hist)" "01$(printf '%08x%08x%08x' 100 10 3)${Z}0001"
check "interval end: Get current data starts again from 0" \
      "$(get $I1 cur)" "01${Z}${Z}${Z}${Z}0000"

# Corrections only: a working FEC, not a FEC second.
ctrs 1200 115 8
clock 1901
check "corrected-only second: counted in bytes and code words, not in FEC seconds" \
      "$(get $I1 cur)" "01$(printf '%08x%08x' 100 5)${Z}${Z}0000"

# Synchronize time, 10:07:30: the next boundary is 7.5 minutes away (10:15:00),
# and every count restarts. Contents: year 2026, month 10, day 20, 10:07:30.
send "$(tci)" 58 0100 0000 "07ea0a140a071e"
check "Synchronize time: interval end time and history cleared" \
      "$(get $I1 hist)" "00${Z}${Z}${Z}${Z}0000"
ctrs 1300 120 9
clock 2000
check "after the sync: counts accumulate again, one FEC second" \
      "$(get $I1 cur)" "00$(printf '%08x%08x%08x' 100 5 1)${Z}0001"
clock 2350
check "one second before 10:15:00 the interval is still open" \
      "$(get $I1 hist)" "00${Z}${Z}${Z}${Z}0000"
clock 2351
check "on 10:15:00 it ends: the 10:07:30-10:15:00 counts" \
      "$(get $I1 hist)" "01$(printf '%08x%08x%08x' 100 5 1)${Z}0001"
clock 3251
check "the next boundary is 15 minutes later: interval end time 2, empty" \
      "$(get $I1 hist)" "02${Z}${Z}${Z}${Z}0000"

# A second entity is created now: its own baseline, its own interval numbers.
ctrs 1400 130 9
clock 3300
send "$(tci)" 44 $CLS $I2 000b
ctrs 1450 131 9
clock 3301
check "a second entity counts from its own Create" \
      "$(get $I2 cur)" "00$(printf '%08x%08x' 50 1)${Z}${Z}0000"
check "the first entity is unaffected by the second" \
      "$(get $I1 cur)" "02$(printf '%08x%08x' 150 11)${Z}${Z}0000"

# Two intervals pass with nobody looking: the older counts cannot be told
# apart and are dropped; the interval number still advances by two.
ctrs 1500 140 9
clock 5200
check "two intervals unobserved: interval end time +2, the completed one empty" \
      "$(get $I1 hist)" "04${Z}${Z}${Z}${Z}0000"

# Saturation: a count above 32 bits holds at the most the attribute holds.
ctrs 9000000000 140 9
clock 5201
check "a count past 32 bits stops at 4294967295" \
      "$(get $I1 cur)" "04ffffffff${Z}${Z}${Z}0000"

# Delete, and a new Create: back to interval 0 and a fresh baseline.
send "$(tci)" 46 $CLS $I2 ""
send "$(tci)" 44 $CLS $I2 000b
check "Delete then Create: interval 0 and nothing carried over" \
      "$(get $I2 hist)" "00${Z}${Z}${Z}${Z}0000"

# A MIB reset removes the entity and its history.
send "$(tci)" 4f 0002 0000 ""
send "$(tci)" 44 $CLS $I1 000a
check "MIB reset then Create: interval 0 and nothing carried over" \
      "$(get $I1 hist)" "00${Z}${Z}${Z}${Z}0000"
ctrs 9000000010 141 9
clock 5202
check "after the reset the baseline is the Create's" \
      "$(get $I1 cur)" "00$(printf '%08x%08x' 10 1)${Z}${Z}0000"

# Total code words: the driver's ds_fec_total_cw, counted per interval like
# the rest. One second of frames with FEC on is 8000 x 153 = 1224000 (0x12ad40).
ctrs 9000000010 141 9 5000000
clock 5203
send "$(tci)" 4f 0002 0000 ""
send "$(tci)" 44 $CLS $I1 000a
ctrs 9000000010 141 9 6224000
clock 5204
check "total code words: the count since Create, one second of frames" \
      "$(get $I1 cur)" "00${Z}${Z}${Z}0012ad400000"
ctrs 9000000010 141 9 99000000000
clock 5205
check "total code words: a count past 32 bits stops at 4294967295" \
      "$(get $I1 cur)" "00${Z}${Z}${Z}ffffffff0000"


# ---------------------------------------------------------------- GEM classes
# flows <lines>: the flows file, by rename like the counters. A line is
# "ds <flow> <port> <gem_frames>" or "us <flow> <port> <gem_frames>".
flows() {
	{
		printf 'flow_ack_timeouts 0\nflow_saturated 0\n'
		for l in "$@"; do
			set -- $l
			if [ "$1" = ds ]; then
				printf 'ds %s gem %s gem_frames %s bytes %s eth_rx %s eth_fwd %s\n' "$2" "$3" "$4" "$(($4 * 1400))" "$4" "$4"
			else
				printf 'us %s gem %s gem_frames %s eth_frames 1 bytes %s\n' "$2" "$3" "$4" "$(($4 * 90))"
			fi
		done
	} > /tmp/pm-flows.new
	mv /tmp/pm-flows.new /tmp/pm-flows
}
# gget <class hex> <inst> <hist|cur> <mask>: the values of the Get as hex.
gget() {
	_t=$(tci)
	if [ "$3" = cur ]; then _ty=5c; else _ty=49; fi
	send "$_t" "$_ty" "$1" "$2" "$4"
	answer "$_t" | cut -c7-56
}
C341=0155
C267=010b
C268=010c

send "$(tci)" 4f 0002 0000 ""
# Flows that exist before any entity does: a port the OLT has not made a
# GEM port network CTP for yet, flow 0 on port 1434 with 1000 frames already.
flows "ds 0 1434 1000" "ds 1 1435 500" "us 0 1434 9999"
clock 6000
# GEM port network CTP 1 on port 1434 (0x059a), 2 on port 1435 (0x059b).
send "$(tci)" 44 $C268 0001 "059a8000038006"
send "$(tci)" 44 $C268 0002 "059b8000038006"
send "$(tci)" 44 $C341 0001 000a
send "$(tci)" 44 $C341 0002 000b
send "$(tci)" 44 $C267 0001 000a
send "$(tci)" 44 $C341 0003 000c            # no GEM port network CTP of its own
# Synchronize time, 10:00:00: the interval ends at 6900.
send "$(tci)" 58 0100 0000 "07ea0a140a0000"

# Attributes 1 and 4 of class 341 (mask 9000): end time and Received GEM
# frames. Attributes 1 and 5 of class 267 (mask 8800): end time and Received
# packets, 8 bytes.
check "341: nothing counted at Create, 1000 frames before it are not its" \
      "$(gget $C341 0001 cur 9000 | cut -c1-10)" "0000000000"
flows "ds 0 1434 1030" "ds 1 1435 500" "us 0 1434 20000"
clock 6001
check "341: 30 downstream frames of the port, upstream lines ignored" \
      "$(gget $C341 0001 cur 9000 | cut -c1-10)" "000000001e"
check "341: the other port saw no frames" \
      "$(gget $C341 0002 cur 9000 | cut -c1-10)" "0000000000"
check "267: the same 30, in the 8-byte Received packets" \
      "$(gget $C267 0001 cur 8800 | cut -c1-18)" "00000000000000001e"
check "341: the completed interval is still empty" \
      "$(gget $C341 0001 hist 9000 | cut -c1-10)" "0000000000"
check "341 without a GEM port network CTP: 0" \
      "$(gget $C341 0003 cur 9000 | cut -c1-10)" "0000000000"

# A second flow of the port is created and adds in; it starts at 0 whatever
# its total says it has, and the first one goes on counting.
flows "ds 0 1434 1040" "ds 1 1435 500" "ds 7 1434 5" "us 0 1434 20000"
clock 6002
check "341: a second flow of the port adds its 5 to the first one 10" \
      "$(gget $C341 0001 cur 9000 | cut -c1-10)" "000000002d"

# The interval ends at 6900: the count is the completed interval, and the
# interval in progress starts from 0.
flows "ds 0 1434 1090" "ds 1 1435 500" "ds 7 1434 5" "us 0 1434 20000"
clock 6900
check "341: interval end: end time 1 and 95 frames (45 + 50)" \
      "$(gget $C341 0001 hist 9000 | cut -c1-10)" "010000005f"
check "341: interval end: Get current data starts again from 0" \
      "$(gget $C341 0001 cur 9000 | cut -c1-10)" "0100000000"
check "267: interval end: 95 in Received packets" \
      "$(gget $C267 0001 hist 8800 | cut -c1-18)" "01000000000000005f"

# Flow 0 is created again on the same port (its registers cleared, so its
# total falls to 7): its 7 count, and flow 7 is not counted twice.
flows "ds 0 1434 7" "ds 1 1435 500" "ds 7 1434 5" "us 0 1434 20000"
clock 6901
check "341: a flow created again counts its new total, the other flow nothing" \
      "$(gget $C341 0001 cur 9000 | cut -c1-10)" "0100000007"
# Flow 0 gone (the flow state emptied) and back on the port with 3 frames.
flows "ds 1 1435 500" "ds 7 1434 5" "us 0 1434 20000"
clock 6902
check "341: a flow that is gone adds nothing" \
      "$(gget $C341 0001 cur 9000 | cut -c1-10)" "0100000007"
flows "ds 0 1434 3" "ds 1 1435 500" "ds 7 1434 5" "us 0 1434 20000"
clock 6903
check "341: the flow back counts from zero" \
      "$(gget $C341 0001 cur 9000 | cut -c1-10)" "010000000a"
# Index 0 now carries another port: not the first one, a new flow of it.
flows "ds 0 1435 40" "ds 1 1435 500" "ds 7 1434 5" "us 0 1434 20000"
clock 6904
check "341: a flow index that names another port is a new flow of that port" \
      "$(gget $C341 0002 cur 9000 | cut -c1-10)" "0100000028"
check "341: and counts nothing for the port it left" \
      "$(gget $C341 0001 cur 9000 | cut -c1-10)" "010000000a"

# A step that cannot read the flows file adds nothing: the 5 frames of the
# step before are not counted again.
flows "ds 0 1435 45" "ds 1 1435 500" "ds 7 1434 5" "us 0 1434 20000"
clock 6904
check "341: a step that adds 5 frames" \
      "$(gget $C341 0002 cur 9000 | cut -c1-10)" "010000002d"
rm -f /tmp/pm-flows
clock 6904
check "341: a missing flows file does not repeat the last step" \
      "$(gget $C341 0002 cur 9000 | cut -c1-10)" "010000002d"
flows "ds 0 1435 45" "ds 1 1435 500" "ds 7 1434 5" "us 0 1434 20000"
clock 6904

# The attributes with no source stay 0 whatever the flows do: 341 attributes
# 3, 5 and 6 (Transmitted frames, both byte counts) and 7 (key errors), 267
# attributes 3, 4, 6, 7 (lost, misinserted, blocks).
check "341: transmitted frames and both payload byte counts stay 0" \
      "$(gget $C341 0001 cur 2c00 | cut -c1-40)" "$(printf '%08x%016x%016x' 0 0 0)"
check "341: encryption key errors stay 0" \
      "$(gget $C341 0001 cur 0200 | cut -c1-8)" "$Z"
check "267: lost, misinserted packets and both block counts stay 0" \
      "$(gget $C267 0001 cur 3600 | cut -c1-48)" "$(printf '%08x%08x%016x%016x' 0 0 0 0)"

# Synchronize time clears every count.
flows "ds 0 1434 9" "ds 1 1435 500" "ds 7 1434 5" "us 0 1434 20000"
clock 6905
send "$(tci)" 58 0100 0000 "07ea0a140a0000"
check "Synchronize time: the history of the GEM entity is cleared" \
      "$(gget $C341 0001 hist 9000 | cut -c1-10)" "0000000000"
check "Synchronize time: counting resumes from the sync, not from before it" \
      "$(gget $C341 0001 cur 9000 | cut -c1-10)" "0000000000"

# A count past 32 bits holds at 4294967295 in the 4-byte attribute, and is
# whole in the 8-byte one.
flows "ds 0 1434 5000000009" "ds 1 1435 500" "ds 7 1434 5" "us 0 1434 20000"
clock 6906
check "341: 32-bit attribute stops at the most it holds" \
      "$(gget $C341 0001 cur 9000 | cut -c1-10)" "00ffffffff"
check "267: the 8-byte attribute is whole" \
      "$(gget $C267 0001 cur 8800 | cut -c1-18)" "00000000012a05f200"

# No flows file: nothing advances.
rm -f /tmp/pm-flows
clock 6907
check "no flows file: the last count stands and nothing is invented" \
      "$(gget $C341 0001 cur 9000 | cut -c1-10)" "00ffffffff"
flows "ds 0 1434 5000000009" "ds 1 1435 500" "ds 7 1434 5"
send "$(tci)" 4f 0002 0000 ""


# ------------------------------------------------------------ Ethernet classes
# vals <class> <inst> <hist|cur> <mask> <bytes>: the first bytes of the values
# of a Get, as hex.
vals() { gget "$1" "$2" "$3" "$4" | cut -c1-$(( $5 * 2 )); }
h8() { printf '%08x' "$1"; }
# bm <first bytes>: an alarm bitmap of 28 bytes as the notification prints it.
bm() {
	_b=$1
	while [ "${#_b}" -lt 56 ]; do _b="${_b}0"; done
	printf '%s' "$_b"
}
# note <class> <inst> <bitmap>: the notifications of that bitmap so far.
note() { grep -c -- "^=> 0000100a$1$2$(bm "$3")" "$log"; }
# waitnote <class> <inst> <bitmap> [count]
waitnote() { need "$log" "^=> 0000100a$1$2$(bm "$3")" 10 "${4:-1}"; }
# nonotes <class>: the notifications of a class, any instance.
nonotes() { grep -c -- "^=> 0000100a$1" "$log"; }

send "$(tci)" 4f 0002 0000 ""
eth ifInOctets=5000 etherStatsCRCAlignErrors=10 dot3StatsSingleCollisionFrames=4 \
    dot3StatsDeferredTransmissions=7
clock 7000
send "$(tci)" 58 0100 0000 "07ea0a140a0000"          # intervals end at 7900
C24=0018; C296=0128; C321=0141; C322=0142; C334=014e; C273=0111; C274=0112
U=0101
# Threshold data 000a: threshold 1 (FCS errors) 3, and in ME 274 of it
# threshold 10 (deferred transmissions, the 3rd of ME 274) 2; the collision
# thresholds are 0. 000c: threshold 2 (CRC errored frames) 2. 000d: threshold
# 4 (jabbers of ME 296, oversize frames of the frame classes) 1.
send "$(tci)" 44 $C273 000a "00000003"
send "$(tci)" 44 $C274 000a "0000000000000000""00000002"
send "$(tci)" 44 $C273 000c "00000000""00000002"
send "$(tci)" 44 $C273 000d "00000000""00000000""00000000""00000001"
send "$(tci)" 44 $C24 $U 000a
send "$(tci)" 44 $C24 0999 000a                     # no such UNI
clock 7001
eth etherStatsCRCAlignErrors+2 dot3StatsSingleCollisionFrames+1 \
    dot3StatsDeferredTransmissions+1
check "24: attributes 1 and 3-7: 2 FCS errors, the rest 0" \
      "$(vals $C24 $U cur be00 21)" "00$(h8 2)${Z}${Z}${Z}${Z}"
check "24: single, multiple collisions and deferred: 1, 0, 1" \
      "$(vals $C24 $U cur 00d0 12)" "$(h8 1)${Z}$(h8 1)"
check "24: the completed interval is empty" "$(vals $C24 $U hist be00 21)" "00${Z}${Z}${Z}${Z}${Z}"
check "24 of an instance with no PPTP Ethernet UNI: 0" \
      "$(vals $C24 0999 cur be00 21)" "00${Z}${Z}${Z}${Z}${Z}"
sleep 3
check "nothing is at its threshold: no notification of 24" "$(nonotes $C24)" "0"
# 1 more FCS error: 3, the threshold of alarm 0.
eth etherStatsCRCAlignErrors+1
waitnote $C24 $U 80
# Deferred 8 -> 9: 2 in the interval, threshold 10 (ME 274): alarm 9.
eth dot3StatsDeferredTransmissions+1
waitnote $C24 $U 8040
check "24: threshold 10 is read from ME 274: alarm 9 joins alarm 0, two messages" \
      "$(nonotes $C24)" "2"
# The interval ends: the counts are the completed interval, the alarms go.
clock 7900
waitnote $C24 $U 00
check "24: interval end: the history holds the 3 FCS errors and 2 deferred" \
      "$(vals $C24 $U hist be00 5)-$(vals $C24 $U hist 0010 4)" "01$(h8 3)-$(h8 2)"
check "24: and Get current data starts from 0" "$(vals $C24 $U cur be00 5)" "01${Z}"
# The next interval raises it again, and a Synchronize time takes it down.
eth etherStatsCRCAlignErrors+3
waitnote $C24 $U 80 2
send "$(tci)" 58 0100 0000 "07ea0a140a0000"
waitnote $C24 $U 00 2
check "24: Synchronize time: the history is cleared" "$(vals $C24 $U hist be00 5)" "00${Z}"
check "24: four messages in all, none for the collisions" "$(nonotes $C24)" "5"

# ME 322 (upstream: what the UNI received), ME 321 (downstream: what it sent)
# and ME 296 (received), created together; the counters move by these amounts.
clock 7901
send "$(tci)" 44 $C322 $U 000c
send "$(tci)" 44 $C321 $U 000c
send "$(tci)" 44 $C296 $U 000d
eth ifInOctets+1000 etherStatsDropEvents+1 etherStatsCRCAlignErrors+2 \
    etherStatsFragments+1 etherStatsJabbers+1 etherStatsRxUndersizePkts+1 \
    etherStatsRxOversizePkts+1 etherStatsRxPkts64Octets+3 \
    etherStatsRxPkts65to127Octets+2 etherStatsRxPkts1024to1518Octets+1 \
    etherStatsRxPkts1519toMaxOctets+1 ifInBroadcastPkts+1 ifInMulticastPkts+2 \
    etherStatsTxOctets+5000 etherStatsTxPkts64Octets+4 \
    etherStatsTxPkts1024to1518Octets+1 etherStatsTxUndersizePkts+1 \
    etherStatsTxBroadcastPkts+2 etherStatsTxMulticastPkts+3 \
    etherStatsTxOversizePkts+1 etherStatsTxPkts1519toMaxOctets+1
clock 7902
# Frames received: undersize 1, fragment 1, buckets 3 + 2 + 1, 1519 or more 1.
check "322: drop events, octets, frames, broadcast, multicast" \
      "$(vals $C322 $U cur 3e00 20)" "$(h8 1)$(h8 1000)$(h8 9)$(h8 1)$(h8 2)"
check "322: CRC errored, undersize, oversize, the 64, 65-127, 128-255 buckets" \
      "$(vals $C322 $U cur 01f8 24)" "$(h8 2)$(h8 1)$(h8 1)$(h8 3)$(h8 2)${Z}"
check "322: the 256-511, 512-1023, 1024-1518 buckets" \
      "$(vals $C322 $U cur 0007 12)" "${Z}${Z}$(h8 1)"
check "321: drop events 0, octets, frames, broadcast, multicast: the transmitted ones" \
      "$(vals $C321 $U cur 3e00 20)" "${Z}$(h8 5000)$(h8 7)$(h8 2)$(h8 3)"
check "321: CRC errored 0, undersize, oversize, the 64 bucket" \
      "$(vals $C321 $U cur 01f8 24)" "${Z}$(h8 1)$(h8 1)$(h8 4)${Z}${Z}"
check "296: drop events, octets, packets, broadcast, multicast" \
      "$(vals $C296 $U cur 3e00 20)" "$(h8 1)$(h8 1000)$(h8 9)$(h8 1)$(h8 2)"
check "296: undersize, fragments, jabbers, the 64, 65-127, 128-255 buckets" \
      "$(vals $C296 $U cur 01f8 24)" "$(h8 1)$(h8 1)$(h8 1)$(h8 3)$(h8 2)${Z}"
# 322: threshold 2 (CRC errored, 2) reached; 296: threshold 4 (jabbers, 1)
# reached; 321 has the same threshold data as 322 but no CRC errored count.
waitnote $C322 $U 40
waitnote $C296 $U 10
check "321: no alarm, its CRC errored count is 0" "$(nonotes $C321)" "0"
check "322 and 296: one message each" "$(nonotes $C322)-$(nonotes $C296)" "1-1"

# A 32-bit counter that wraps, and a 64-bit one past 32 bits, in a new 296.
eth ifInBroadcastPkts=4294967290
send "$(tci)" 46 $C296 $U ""
send "$(tci)" 44 $C296 $U 000d
check "296: Delete then Create starts from 0" "$(vals $C296 $U cur 3e00 20)" "${Z}${Z}${Z}${Z}${Z}"
eth ifInBroadcastPkts=4 ifInOctets+5000000000
clock 7903
check "296: a broadcast counter that wrapped adds 10 across the wrap" \
      "$(vals $C296 $U cur 0400 4)" "$(h8 10)"
check "296: 5000000000 octets stop at 4294967295 in the 32-bit attribute" \
      "$(vals $C296 $U cur 1000 4)" "ffffffff"
# A file with counters missing is not read at all; once whole again, what the
# counters did in the gap is counted.
printf 'ctr ifInOctets 1\n' > /tmp/pm-eth.new; mv /tmp/pm-eth.new /tmp/pm-eth
clock 7904
check "a file that lacks counters is not read: nothing changes" \
      "$(vals $C296 $U cur 0400 4)" "$(h8 10)"
eth ifInBroadcastPkts+10
clock 7905
check "the whole file again: the 10 of the gap are counted" \
      "$(vals $C296 $U cur 0400 4)" "$(h8 20)"
rm -f /tmp/pm-eth
clock 7906
check "no file: the last count stands" "$(vals $C296 $U cur 0400 4)" "$(h8 20)"
eth ifInBroadcastPkts+0

# ME 334: the parent and the direction are in the control block: threshold
# data id, parent class and instance, accumulation disable, TCA disable and
# control fields (bit 2 set: downstream), then the TCI and a reserved word.
cb() { printf '%s%s%s%s%s%s00000000' "$1" "$2" "$3" "$4" "$5" "$6"; }
# A MAC bridge port whose termination point is the UNI (1), and one whose is
# an IP host (4).
send "$(tci)" 44 002f 0001 "000101010101""0101"
send "$(tci)" 44 002f 0002 "000202040000"
send "$(tci)" 44 $C334 0001 "$(cb 000d 000b 0101 0000 0000 0000)"       # up
send "$(tci)" 44 $C334 0002 "$(cb 000d 000b 0101 0000 0000 0002)"       # down
send "$(tci)" 44 $C334 0003 "$(cb 000d 000b 0101 0000 0000 8000)"       # a VID filter
send "$(tci)" 44 $C334 0004 "$(cb 000d 010a 0101 0000 0000 0000)"       # a GEM IWTP
send "$(tci)" 44 $C334 0005 "$(cb 000d 000b 0101 0000 0000 0001)"       # continuous
send "$(tci)" 44 $C334 0006 "$(cb 000d 000b 0101 0000 0001 0000)"       # a TCA disabled
send "$(tci)" 44 $C334 0007 "$(cb 000d 000b 0777 0000 0000 0000)"       # no such UNI
send "$(tci)" 44 $C334 0008 "$(cb 000d 002f 0001 0000 0000 0000)"       # bridge port to the UNI
send "$(tci)" 44 $C334 0009 "$(cb 000d 002f 0002 0000 0000 0000)"       # bridge port to a host
send "$(tci)" 44 $C334 000a "$(cb 000d 000b 0101 0001 0000 0000)"       # accumulation control
clock 7907
eth ifInOctets+1000 etherStatsRxPkts64Octets+10 etherStatsRxOversizePkts+1 \
    etherStatsRxPkts1519toMaxOctets+1 etherStatsTxOctets+2000 \
    etherStatsTxPkts64Octets+20 etherStatsTxOversizePkts+2 \
    etherStatsTxPkts1519toMaxOctets+2
clock 7908
# attributes 4, 5 (octets, frames) and 10 (oversize frames)
for p in "0001 $(h8 1000) $(h8 11) $(h8 1)" "0002 $(h8 2000) $(h8 22) $(h8 2)" \
         "0006 $(h8 1000) $(h8 11) $(h8 1)" "0008 $(h8 1000) $(h8 11) $(h8 1)"; do
	set -- $p
	check "334 $1: octets, frames, oversize of the right direction" \
	      "$(vals $C334 "$1" cur 1800 8)$(vals $C334 "$1" cur 0040 4)" "$2$3$4"
done
for i in 0003 0004 0005 0007 0009 000a; do
	check "334 $i: a control block it cannot count by answers 0" \
	      "$(vals $C334 $i cur 1800 8)$(vals $C334 $i cur 0040 4)" "${Z}${Z}${Z}"
done
# Threshold 4 of 000d (oversize, alarm number 4 for ME 334: the byte 0x08).
waitnote $C334 0001 08
waitnote $C334 0002 08
waitnote $C334 0008 08
check "334: alerts only where it counts and may raise" "$(nonotes $C334)" "3"
# A Set of the control block starts the entity again, in the other direction.
send "$(tci)" 48 $C334 0001 "4000$(cb 000d 000b 0101 0000 0000 0002)"
clock 7909
check "334: a Set of the control block starts the counts again" \
      "$(vals $C334 0001 cur 1800 8)" "${Z}${Z}"
eth etherStatsTxOctets+300 etherStatsTxPkts64Octets+3
clock 7910
check "334: and it now counts what was transmitted" \
      "$(vals $C334 0001 cur 1800 8)" "$(h8 300)$(h8 3)"
# A Delete takes the entity and its bitmap: the same Create raises it again.
send "$(tci)" 46 $C334 0002 ""
send "$(tci)" 44 $C334 0002 "$(cb 000d 000b 0101 0000 0000 0002)"
eth etherStatsTxOversizePkts+1
clock 7911
waitnote $C334 0002 08 2

# An entity that does not exist answers nothing it was not given.
check "a Get of an instance that was never created: zeros" \
      "$(get 8009 hist)" "00${Z}${Z}${Z}${Z}0000"

# A Get whose attributes do not all fit the 25 bytes of values: GEM port PM
# history data (class 267) asked for attributes 1 and 3-7, as an OLT polls it,
# is 1 + 4 + 4 + 8 + 8 + 8 = 33 bytes. Result 9: the first five (25 bytes)
# under the mask answered, attribute 7 in the attribute execution mask
# (contents 30-31), none in the optional-attribute mask (28-29).
send "$(tci)" 44 010b 0001 000a
T=$(tci)
send "$T" 49 010b 0001 be00
A=$(answer "$T")
check "Get past 25 bytes: result 9, mask answered bc00" "$(echo "$A" | cut -c1-6)" "09bc00"
check "Get past 25 bytes: attribute 7 failed, none unsupported" "$(echo "$A" | cut -c57-64)" "00000200"
T=$(tci)
send "$T" 49 010b 0001 0200
check "the attribute that failed, asked alone: ok" "$(answer "$T" | cut -c1-6)" "000200"
# The same split for Get current data, as an OLT polls the interval running.
T=$(tci)
send "$T" 5c 010b 0001 be00
check "Get current data past 25 bytes: result 9, mask answered bc00" \
      "$(answer "$T" | cut -c1-6)" "09bc00"
# Attribute 16 is past the class's last: unsupported, the rest answered.
T=$(tci)
send "$T" 49 010b 0001 8001
A=$(answer "$T")
check "an attribute the class does not have: result 9, the rest answered" \
      "$(echo "$A" | cut -c1-6)" "098000"
check "and it is in the optional-attribute mask, not the failed one" \
      "$(echo "$A" | cut -c57-64)" "00010000"
# What was refused: the attribute the class does not have. The answers split
# because they did not fit are not refusals (the OLT asks again, as above),
# so class 267 has one rejected line, for that Get, naming attribute 16 only.
need /var/log/omcid-unknown.txt '^rejected class=267 op=get ' 10
check "a split Get is not counted as rejected, an unsupported attribute is" \
      "$(grep '^rejected class=267 ' /var/log/omcid-unknown.txt | sed 's/ first_uptime_s=[0-9]*$//')" \
      "rejected class=267 op=get mt=9 result=attr_failed attrs=0x0001 count=1"
omcid_stop "$pid"

[ "$fail" -eq 0 ] || keep_log "$log" pm-test.log
if [ "$fail" -eq 0 ]; then echo "pm-test.sh: all checks passed"; else echo "FAILED ($fail)"; fi
suite_exit

#!/bin/sh
# SPDX-FileCopyrightText: 2026 Andre Ziviani
# SPDX-License-Identifier: GPL-2.0-or-later

#
# dscp-probe.sh -- settle, on a stick, the register facts of the DSCP to
# priority path of issue #526 (docs/SWITCH.md, "DSCP to priority"): that the
# switch-wide DSCP-to-priority table takes a known map and gives it back, that
# the classifier action row stores the "priority from the DSCP" source (3-bit
# field value 5), and that both go back to what they were. Runs ON THE STICK,
# under busybox ash:
#
#     nohup sh /var/tmp/dscp-probe.sh > /var/tmp/dscp-probe.log 2>&1 &
#
# `sh dscp-probe.sh check` reads and prints everything the run starts from and
# changes nothing. `sh dscp-probe.sh restore` undoes what a run killed with
# SIGKILL left behind, from its state file.
#
# What it does, in order (each step is read back):
#
#   1. Reads the DSCP table (7 words from 0x01c0d4), the priority-selection
#      weights (0x01c0f4, 0x01c0f8, the table in force named by bit 0 of
#      0x01c0fc) and the port priority word (0x01c0f0), and REFUSES to write
#      anything when the DSCP weight (bits 8:6 of the table in force) is not
#      0: with that weight the map would change which queue frames take.
#   2. Writes a known map (DSCP n gets priority (3n + 1) mod 8, so no word is
#      0 and no two neighbours match) through cmd 52 with `omciprobe -f 52`,
#      the path omcid uses, and reads the 7 words back against the words this
#      script works out for itself from the formula. An image without cmd 52
#      answers "not implemented"; the map is then written by register, so the
#      step still says what the chip does, and the report says which it was.
#   3. Puts the words it saved back (register writes, so the bits above the
#      table come back too) and reads them.
#   4. Picks a free classifier row, writes ONLY its action row with the C-tag
#      priority source 5 (the DSCP map) and VID source 1, reads it back,
#      puts the saved words back and reads them. The match rows of that index
#      are never written, so the row stays invalid and matches no frame.
#
# How the row is chosen (a row no service can be using): the rule row must be
# invalid (bit 48, bit 16 of the high word of the rule table at row + 256) and its
# action row all zero. The scan starts at ROW (254, the lowest priority: the
# lowest matching index wins, services sit low, 255 is the replayed catch-all)
# and walks down to 200; the first row that is free and stays free in a
# second read is used. A run that finds none stops with the map step done.
#
# What it changes, and puts back on every way out (the EXIT trap; restore for
# SIGKILL): the seven DSCP table words and the action row it picked. Nothing
# else: no flash, no config store, no boot variable, no service, no match
# row, no weight. A MIB reset between the write and the put-back (an OLT
# re-provisioning) writes the table to 0 on an image with cmd 52 and only
# after a cmd 52; the put-back then writes the saved words again.
#
# The rows are written through the table engine with `diag register set`, as
# odi_switch_table_write() does, one command at a time: the kernel could write
# a table between two of them (omcid provisioning). So the omcid driver calls
# made during each write are counted and reported, and the CF step is skipped
# when the call counter moved while the row was being chosen.
#
# What it cannot show: the P-bit of a frame on the wire. That needs a tagged
# capture past the PON port while a rule with the new action is live, which is
# for the tester of issue #526 to run.
#
# Settings, from the environment:
#   ROW        first row of the scan (254)
#   OUT        state and results (/var/tmp/dscp-probe)
#   PROC       /proc, for a test only
#
# POSIX sh; busybox timeout, awk, sed, grep, mkdir, mv.

PATH=${PATH:+$PATH:}/sbin:/usr/sbin:/bin:/usr/bin
export PATH
set -u
trap '' HUP

MODE=${1:-run}
ROW=${ROW:-254}
OUT=${OUT:-/var/tmp/dscp-probe}
PROC=${PROC:-/proc}

DIAG_S=10	# one diag batch
PROBE_S=10	# one omciprobe call
CAT_S=5		# one read of a /proc file
STATE=$OUT/state
RES=$OUT/results.txt
LOW=200		# the lowest row of the scan

DSCP0=0x1c0d4	# QOS_DSCP_TO_PRIO, 7 words
PORT_PRIO=0x1c0f0
WEIGHT0=0x1c0f4	# two weight tables, one word each
WEIGHT1=0x1c0f8
WEIGHT_SEL=0x1c0fc
TBL_CMD=0x12000	# TABLE_CMD: START 31, ROW 20:9, METHOD 6:4, IS_WRITE 3, KIND 2:0
TBL_STATUS=0x12004	# bit 13 set while an operation runs
TBL_WR=0x12008	# TABLE_WRITE_WORD(0..4): word i takes the row word n-1-i
TBL_RD=0x1201c	# TABLE_READ_WORD(0..4), the same order
KIND_CLS=4	# CLS_RULE_*, CLS_MASK_*: the rule rows are at row + 256
KIND_ACT=5	# CLS_US_ACTION, CLS_DS_ACTION
RULE_OFF=256
VALID_HI=0x10000	# bit 48: bit 16 of the high word of the rule row

# The action row written: C-tag priority source 5 at bits 55..53 (word 1 bits
# 23..21), C-tag VID source 1 (20..18), VID 3999 (14..3), C-tag action 1 (2..1);
# word 2 has the S-tag action 4 (transparent) like every row of this tree.
ACT_W0=0x00000000
ACT_W1=$(( (5 << 21) | (1 << 18) | (3999 << 3) | (1 << 1) ))
ACT_W2=0x00000004

exec 5>&1
say() { echo "dscp-probe: $*" >&5; }
die() { say "$*"; exit 1; }
res() { echo "$*" >> "$RES"; echo "$*" >&5; }

hex() { printf '0x%08x' $(( $1 & 0xffffffff )); }
dg() { timeout "$DIAG_S" diag 4>&-; }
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

# tr_ KIND ROW N: the N words of one row, most significant first, on one line.
tr_() {
	{
		printf 'register set %s %s\n' "$(hex $TBL_CMD)" "$(ctrl "$1" "$2" 0)"
		printf 'register get %s %s\n' "$(hex $TBL_RD)" "$3"
	} | dg | awk -v n="$3" '$1 ~ /^0x[0-9a-f]+$/ { for (i = 2; i <= NF; i++) w[k++] = $i }
		END { if (k != n) exit 1; s = w[n - 1]; for (i = n - 2; i >= 0; i--) s = s " " w[i]; print s }'
}

# norm WORDS...: each word as 0x%08x, so a read and a computed value compare.
norm() {
	for _v in "$@"; do hex "$_v"; printf ' '; done
	echo
}
# norms "W W W": the same for a string of words.
norms() {
	# shellcheck disable=SC2086 # words, on purpose
	set -- $1
	norm "$@"
}

# ---- the known map --------------------------------------------------------

# map_byte N: the priority of DSCP N, (3N + 1) mod 8.
map_byte() { echo $(( (3 * $1 + 1) % 8 )); }

# map_words: the seven words the table must hold for the map, worked out here
# (ten 3-bit entries a word, entry 0 lowest), the top two bits 0.
map_words() {
	_w=0
	while [ "$_w" -lt 7 ]; do
		_v=0
		_k=0
		while [ "$_k" -lt 10 ]; do
			_n=$(( _w * 10 + _k ))
			[ "$_n" -lt 64 ] && _v=$(( _v | ($(map_byte "$_n") << (3 * _k)) ))
			_k=$(( _k + 1 ))
		done
		hex "$_v"
		printf ' '
		_w=$(( _w + 1 ))
	done
	echo
}

# map_hex: the 64 bytes of the map as the hex words omciprobe takes.
map_hex() {
	_n=0
	while [ "$_n" -lt 64 ]; do
		printf '%02x ' "$(map_byte "$_n")"
		_n=$(( _n + 1 ))
	done
	echo
}

# table_words: the seven words now, normalised, on one line.
table_words() { norms "$(regs $DSCP0 7 | tr '\n' ' ')"; }

# table_entries: the same with bits 31:30 of every word cleared, which hold no
# entry: what the map is compared on, since a word keeps whatever they held.
table_entries() {
	# shellcheck disable=SC2046 # words, on purpose
	set -- $(regs $DSCP0 7)
	_o=''
	for _v in "$@"; do _o="$_o$(hex $(( _v & 0x3fffffff ))) "; done
	echo "$_o"
}

# ---- the way back ---------------------------------------------------------

restore() {
	trap '' INT TERM
	[ -f "$STATE" ] || return 0
	MAP_OLD='' ROW_IDX='' ROW_OLD='' CTRL0=''
	# shellcheck disable=SC1090 # written by this script
	. "$STATE"
	[ -n "$CTRL0" ] || CTRL0=$(reg $TBL_CMD)
	bad=0
	left=''
	if [ -n "$MAP_OLD" ]; then
		i=0
		for w in $MAP_OLD; do
			setr $(( DSCP0 + 4 * i )) "$w" || bad=1
			i=$(( i + 1 ))
		done
		[ "$(table_words)" = "$(norms "$MAP_OLD")" ] || left="$left dscp-table"
	fi
	if [ -n "$ROW_IDX" ] && [ -n "$ROW_OLD" ]; then
		# shellcheck disable=SC2086 # three words, on purpose
		tw $KIND_ACT "$ROW_IDX" $ROW_OLD || bad=1
		[ "$(tr_ $KIND_ACT "$ROW_IDX" 3)" = "$(norms "$ROW_OLD" | sed 's/ $//')" ] || left="$left action-row$ROW_IDX"
	fi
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
rm -f "$OUT"/*.out "$RES" "$STATE.done"
command -v diag > /dev/null || die "no diag"
case $ROW in
*[!0-9]*|'') die "ROW must be $LOW to 254" ;;
esac
[ "$ROW" -ge "$LOW" ] && [ "$ROW" -le 254 ] || die "ROW must be $LOW to 254: 255 is the replayed catch-all"
grep -q '^state 5 ' "$PROC/odi_gpon/status" 2>/dev/null ||
	die "the ONU is not in O5: the run is about a provisioned line ($(rd "$PROC/odi_gpon/status" | head -n 1))"

CTRL0=$(reg $TBL_CMD)
[ -n "$CTRL0" ] || die "cannot read the table engine (diag register get)"

MAP_OLD=$(table_words)
PRIO_OLD=$(reg $PORT_PRIO)
W0=$(reg $WEIGHT0)
W1=$(reg $WEIGHT1)
SEL=$(reg $WEIGHT_SEL)
[ -n "$MAP_OLD" ] && [ -n "$PRIO_OLD" ] && [ -n "$W0" ] && [ -n "$W1" ] && [ -n "$SEL" ] ||
	die "cannot read the QoS registers (diag register get)"
if [ $(( SEL & 1 )) = 1 ]; then INFORCE=$W1; else INFORCE=$W0; fi
DSCP_WEIGHT=$(( (INFORCE >> 6) & 7 ))
say "baseline"
{
	echo "dscp table:      $MAP_OLD"
	echo "port priority:   $(hex "$PRIO_OLD")"
	echo "weights:         $(hex "$W0") $(hex "$W1") select $(hex "$SEL") (in force $(hex "$INFORCE"), DSCP weight $DSCP_WEIGHT)"
	echo "omcid cmd count: $(cmd_reqs)"
} | tee "$RES" >&5
if [ "$MODE" = check ]; then
	exit 0
fi
[ "$DSCP_WEIGHT" = 0 ] ||
	die "the DSCP weight is $DSCP_WEIGHT, not 0: a map written now would change which queue frames take; nothing written"

# From here every way out puts back what was saved.
printf 'CTRL0=%s\nMAP_OLD="%s"\n' "$CTRL0" "$MAP_OLD" > "$STATE"
trap 'restore' EXIT
trap 'exit 1' INT TERM

# ---- 1. the map -----------------------------------------------------------

WANT=$(map_words)
say "map: DSCP n gets priority (3n + 1) mod 8; word 0 should read $(echo "$WANT" | cut -d' ' -f1), word 6 $(echo "$WANT" | cut -d' ' -f7)"
REQ0=$(cmd_reqs)
PATHUSED=cmd52
# shellcheck disable=SC2046 # the bytes are words of hex, on purpose
OUTP=$(timeout "$PROBE_S" omciprobe -f 52 $(map_hex) 2>&1)
RC=$?
echo "$OUTP" > "$OUT/omciprobe.out"
if [ "$(table_words)" = "$MAP_OLD" ]; then
	# cmd 52 changed nothing: an image without it (not implemented), or no
	# omciprobe. The map goes in by register, so the chip is still tested.
	PATHUSED="registers (omciprobe rc $RC: $(echo "$OUTP" | head -n 1))"
	i=0
	for w in $WANT; do
		setr $(( DSCP0 + 4 * i )) "$w" || die "register write failed"
		i=$(( i + 1 ))
	done
fi
GOT=$(table_entries)
if [ "$GOT" = "$WANT" ]; then
	res "dscp table via $PATHUSED: all 7 words read back as the map: PASS"
else
	res "dscp table via $PATHUSED: FAIL"
	res "  wanted $WANT"
	res "  got    $GOT"
fi
res "port priority word unchanged: $([ "$(reg $PORT_PRIO)" = "$PRIO_OLD" ] && echo PASS || echo FAIL)"
res "priority weights unchanged:   $([ "$(reg $WEIGHT0)" = "$W0" ] && [ "$(reg $WEIGHT1)" = "$W1" ] && [ "$(reg $WEIGHT_SEL)" = "$SEL" ] && echo PASS || echo FAIL)"
res "omcid driver calls during the map step: $(( $(cmd_reqs) - REQ0 ))"

# Back to what it was, and checked, before the next step.
i=0
for w in $MAP_OLD; do
	setr $(( DSCP0 + 4 * i )) "$w" || die "put-back write failed"
	i=$(( i + 1 ))
done
res "dscp table put back: $([ "$(table_words)" = "$MAP_OLD" ] && echo PASS || echo FAIL)"

# ---- 2. the action row ----------------------------------------------------

REQ0=$(cmd_reqs)
IDX=''
r=$ROW
while [ "$r" -ge "$LOW" ]; do
	rule=$(tr_ $KIND_CLS $(( r + RULE_OFF )) 2) || rule=''
	act=$(tr_ $KIND_ACT "$r" 3) || act=''
	if [ -n "$rule" ] && [ -n "$act" ]; then
		hi=$(( ${rule%% *} ))
		if [ $(( hi & VALID_HI )) = 0 ] && [ "$act" = "0x00000000 0x00000000 0x00000000" ]; then
			# A second read, the same: nothing is writing it.
			[ "$(tr_ $KIND_ACT "$r" 3)" = "$act" ] && IDX=$r && break
		fi
	fi
	r=$(( r - 1 ))
done
if [ -z "$IDX" ]; then
	res "no free classifier row between $LOW and $ROW: the action step is not run"
	exit 0
fi
if [ "$(cmd_reqs)" != "$REQ0" ]; then
	res "omcid made driver calls while the row was chosen: the action step is not run (run again)"
	exit 0
fi
RULE_BEFORE=$(tr_ $KIND_CLS $(( IDX + RULE_OFF )) 2)
ROW_OLD=$(tr_ $KIND_ACT "$IDX" 3)
printf 'ROW_IDX=%s\nROW_OLD="%s"\n' "$IDX" "$ROW_OLD" >> "$STATE"
say "free row $IDX: rule row $RULE_BEFORE (invalid), action row $ROW_OLD (zero)"
WANT_ACT=$(norm $ACT_W0 $ACT_W1 $ACT_W2 | sed 's/ $//')
REQ0=$(cmd_reqs)
tw $KIND_ACT "$IDX" $ACT_W0 $ACT_W1 $ACT_W2 || die "action row write failed"
GOT_ACT=$(tr_ $KIND_ACT "$IDX" 3)
if [ "$GOT_ACT" = "$WANT_ACT" ]; then
	res "action row $IDX: C-tag priority source 5 (DSCP map) stored and read back: PASS ($GOT_ACT)"
else
	res "action row $IDX: FAIL"
	res "  wanted $WANT_ACT"
	res "  got    $GOT_ACT"
fi
res "rule row $IDX untouched (still invalid): $([ "$(tr_ $KIND_CLS $(( IDX + RULE_OFF )) 2)" = "$RULE_BEFORE" ] && echo PASS || echo FAIL)"
res "omcid driver calls during the action step: $(( $(cmd_reqs) - REQ0 ))"
# shellcheck disable=SC2086 # three words, on purpose
tw $KIND_ACT "$IDX" $ROW_OLD || die "action row put-back failed"
res "action row put back: $([ "$(tr_ $KIND_ACT "$IDX" 3)" = "$ROW_OLD" ] && echo PASS || echo FAIL)"
exit 0

#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Andre Ziviani
# SPDX-License-Identifier: GPL-2.0-or-later

# dscp_probe_test.sh -- runs tools/dscp-probe/dscp-probe.sh against stub diag
# (a register file with the table engine behind TABLE_CMD, kinds 4 and 5),
# omciprobe (a model of cmd 52, or an image without it), timeout and the /proc
# files: the words it writes, word by word and worked out here by hand, the
# verdicts, what it refuses, how it picks a free classifier row, and that it
# puts every register and row back however it ends -- at the end of a run, and
# after a kill with `restore`. Part of `make test-host`.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT=$ROOT/tools/dscp-probe/dscp-probe.sh
W=$(mktemp -d -t dscp_probe_test.XXXXXX)
trap '[ -n "${KEEP:-}" ] || rm -rf "$W"' EXIT
fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }

mkdir -p "$W/bin"

# The register file: one file a register, the table rows one file a row with
# its words in TABLE_WRITE_WORD order. A write of TABLE_CMD with START runs the
# engine at once, as the hardware does before diag can look.
cat > "$W/bin/diag" <<'STUB'
#!/bin/sh
S=$FAKE_STATE
key() { printf '%08x' $(( $1 )); }
R() { if [ -f "$S/reg_$(key "$1")" ]; then cat "$S/reg_$(key "$1")"; else echo 0x00000000; fi; }
Wr() { printf '0x%08x\n' $(( $2 & 0xffffffff )) > "$S/reg_$(key "$1")"; }
nwords() { case $1 in 4) echo 2 ;; 5) echo 3 ;; *) echo 0 ;; esac; }
engine() {
	v=$1
	[ $(( v & 0x80000000 )) != 0 ] || return 0
	kind=$(( v & 7 )) row=$(( (v >> 9) & 0xfff )) wr=$(( (v >> 3) & 1 ))
	n=$(nwords "$kind") t=$S/tbl_${kind}_$row i=0
	if [ "$wr" = 1 ]; then
		: > "$t.new"
		while [ "$i" -lt "$n" ]; do R $((0x12008 + 4 * i)) >> "$t.new"; i=$((i + 1)); done
		mv "$t.new" "$t"
		echo "W $kind $row $(tr '\n' ' ' < "$t")" >> "$S/log"
	else
		while [ "$i" -lt "$n" ]; do
			x=$(sed -n "$((i + 1))p" "$t" 2> /dev/null)
			Wr $((0x1201c + 4 * i)) "${x:-0}"
			i=$((i + 1))
		done
	fi
	Wr 0x12000 $(( v & 0x7fffffff ))
}
run() {
	# shellcheck disable=SC2086 # words, on purpose
	set -- $1
	case "$1 ${2:-}" in
	"register get")
		a=$(( $3 )) i=0
		while [ "$i" -lt "$4" ]; do
			[ $((i % 4)) = 0 ] && printf '\n0x%08x ' "$a"
			printf '%s ' "$(R "$a")"
			a=$((a + 4)) i=$((i + 1))
		done
		echo ;;
	"register set")
		echo "S $(key "$3") $4" >> "$S/log"
		Wr "$3" "$4"
		[ $(( $3 )) = $((0x12000)) ] && engine "$4" ;;
	esac
}
while read -r line; do echo "RTK.0> $line"; run "$line"; done
exit 0
STUB

# omciprobe: cmd 52 as the driver runs it (64 bytes in hex, ten 3-bit entries a
# word, the two top bits of a word kept), or an image that does not have it.
cat > "$W/bin/omciprobe" <<'STUB'
#!/bin/sh
S=$FAKE_STATE
[ "$1" = -f ] && shift
echo "omciprobe $*" >> "$S/log"
if [ "${FAKE_CMD52:-ok}" != ok ]; then
	echo "odi_switch: cmd 52 not implemented"
	exit 1
fi
shift
w=0
while [ "$w" -lt 7 ]; do
	old=$(cat "$S/reg_$(printf '%08x' $((0x1c0d4 + 4 * w)))" 2> /dev/null || echo 0)
	v=$(( old & 0xc0000000 )) k=0
	while [ "$k" -lt 10 ]; do
		n=$(( w * 10 + k ))
		if [ "$n" -lt 64 ]; then
			eval "b=\${$((n + 1))}"
			# shellcheck disable=SC2154 # b is set by the eval above
			v=$(( v | (0x$b << (3 * k)) ))
		fi
		k=$((k + 1))
	done
	printf '0x%08x\n' $(( v & 0xffffffff )) > "$S/reg_$(printf '%08x' $((0x1c0d4 + 4 * w)))"
	w=$((w + 1))
done
exit 0
STUB

cat > "$W/bin/timeout" <<'STUB'
#!/bin/sh
[ "$1" = -s ] && shift 2
shift
exec "$@"
STUB
chmod +x "$W/bin/"*

reg() { printf 'reg_%08x' $((0x$1)); }
# The words the map (3n + 1) mod 8 must give, worked out by hand: DSCP 0..9 is
# 1 4 7 2 5 0 3 6 1 4, so word 0 is
#   1 | 4<<3 | 7<<6 | 2<<9 | 5<<12 | 0<<15 | 3<<18 | 6<<21 | 1<<24 | 4<<27
# = 0x01 + 0x20 + 0x1c0 + 0x400 + 0x5000 + 0 + 0xc0000 + 0xc00000 + 0x1000000
#   + 0x20000000: 0x55e1, then 0xcc55e1, then 0x21cc55e1. The script computes
# its own and the two must agree.
WANT0=0x21cc55e1
# Word 6 holds DSCP 60..63: (3*60+1) mod 8 = 5, 0, 3, 6 -> 5 | 0<<3 | 3<<6 | 6<<9
# = 0x5 + 0xc0 + 0xc00 = 0xcc5
WANT6=0x00000cc5

setup() {
	rm -rf "$W/state" "$W/out" "$W/proc"
	mkdir -p "$W/state" "$W/proc/odi_gpon"
	echo "state 5 (O5)" > "$W/proc/odi_gpon/status"
	printf 'frames_delivered 5\ncmd_requests 7\n' > "$W/proc/odi_omci"
	S=$W/state
	echo 0x02000000 > "$S/$(reg 12000)"	# a TABLE_CMD word with a bit outside every field
	echo 0x00000011 > "$S/$(reg 1c0d4)"	# a map that is not all 0, to see it come back
	echo 0xc0000123 > "$S/$(reg 1c0ec)"	# and bits above the table
	echo 0x00000003 > "$S/$(reg 1c0f0)"
	echo 0x00000003 > "$S/$(reg 1c0f4)"	# the weights: port 3, DSCP 0
	echo 0x00000000 > "$S/$(reg 1c0f8)"
	echo 0x00000000 > "$S/$(reg 1c0fc)"
	export FAKE_STATE=$S
	export PATH="$W/bin:$PATH" PROC=$W/proc OUT=$W/out
	unset FAKE_CMD52 ROW
}
regv() { cat "$W/state/$(reg "$1")" 2> /dev/null || echo 0x00000000; }
row() { tr '\n' ' ' < "$W/state/tbl_$1" 2> /dev/null | sed 's/ $//'; }
all_back() {
	[ "$(regv 1c0d4)" = 0x00000011 ] && [ "$(regv 1c0d8)" = 0x00000000 ] &&
		[ "$(regv 1c0ec)" = 0xc0000123 ] && [ "$(regv 1c0f0)" = 0x00000003 ] &&
		[ "$(regv 1c0f4)" = 0x00000003 ]
}

# 1. check: reads, changes nothing.
setup
if sh "$SCRIPT" check > "$W/run.log" 2>&1; then ok "check ends with status 0"; else bad "check failed"; cat "$W/run.log"; fi
[ -z "$(grep '^S ' "$W/state/log" 2> /dev/null | grep -v ' 00012000 ')" ] &&
	ok "check writes no register but the table command of its reads" || bad "check wrote a register"
grep -q '^W ' "$W/state/log" 2> /dev/null && bad "check wrote a table row" || ok "check writes no table row"
grep -q 'DSCP weight 0' "$W/run.log" && ok "check says the DSCP weight" || { bad "no weight line"; cat "$W/run.log"; }
[ ! -f "$W/out/state" ] && ok "check leaves no state" || bad "check left a state file"

# 2. A whole run through cmd 52.
setup
if sh "$SCRIPT" > "$W/run.log" 2>&1; then ok "a run ends with status 0"; else bad "a run failed"; cat "$W/run.log"; fi
R=$W/out/results.txt
grep -q '^omciprobe 52 ' "$W/state/log" && ok "the map goes in through cmd 52" || bad "no omciprobe call"
grep -q '^omciprobe 52 01 04 07 02 05 00 03 06 01 04 ' "$W/state/log" &&
	ok "the bytes are (3n + 1) mod 8: 1 4 7 2 5 0 3 6 1 4 ..." || { bad "the map bytes"; grep '^omciprobe' "$W/state/log"; }
grep -q 'dscp table via cmd52: all 7 words read back as the map: PASS' "$R" && ok "verdict: the table holds the map" ||
	{ bad "no map PASS"; cat "$R"; }
grep -q "word 0 should read $WANT0, word 6 $WANT6" "$W/run.log" &&
	ok "the words it expects are the hand-worked ones ($WANT0 and $WANT6)" || { bad "expected words"; head -5 "$W/run.log"; }
grep -q 'port priority word unchanged: PASS' "$R" && grep -q 'priority weights unchanged:   PASS' "$R" &&
	ok "the port priority and the weights are unchanged" || bad "port priority or weights"
grep -q 'dscp table put back: PASS' "$R" && ok "the table is put back, high bits included" || bad "table not put back"
# Row 254, the first the scan tries: C-tag priority source 5, VID source 1,
# VID 3999, C-tag action 1: word 1 is 0x00a47cfa; word 2 0x4. TBL_WRITE order
# is low word first.
grep -q '^W 5 254 0x00000004 0x00a47cfa 0x00000000 $' "$W/state/log" &&
	ok "action row 254: priority source 5 (DSCP map), VID 3999, add" || { bad "action row words"; grep '^W 5 ' "$W/state/log"; }
grep -q 'action row 254: C-tag priority source 5 (DSCP map) stored and read back: PASS' "$R" &&
	ok "verdict: the row stores source 5" || { bad "no row PASS"; cat "$R"; }
grep -q 'rule row 254 untouched (still invalid): PASS' "$R" && ok "the match rows are not written" || bad "rule row"
grep -q '^W 4 ' "$W/state/log" && bad "a rule row was written" || ok "no rule or mask row is written at all"
grep -q 'action row put back: PASS' "$R" && ok "the action row is put back" || bad "action row not put back"
[ "$(row 5_254)" = '0x00000000 0x00000000 0x00000000' ] && ok "and reads zero" || bad "action row not zero"
all_back && ok "everything put back" || bad "a register is left changed"
[ -f "$W/out/state.done" ] && grep -q '^restored: nothing left$' "$R" && ok "the state file is retired" || bad "state file not retired"
keep=1
while read -r _ _ val; do (( val & 0x02000000 )) || keep=0; done < <(grep '^S 00012000 ' "$W/state/log")
[ "$keep" = 1 ] && ok "every table command keeps the bits outside its fields" || bad "a table command lost a bit"

# 3. An image without cmd 52: the map goes in by register, and says so.
setup
FAKE_CMD52=no sh "$SCRIPT" > "$W/run.log" 2>&1 || { bad "run 3 failed"; cat "$W/run.log"; }
grep -q 'dscp table via registers (omciprobe rc 1: odi_switch: cmd 52 not implemented): all 7 words read back as the map: PASS' "$W/out/results.txt" &&
	ok "without cmd 52 it writes the registers and says why" || { bad "register path"; cat "$W/out/results.txt"; }
all_back && ok "and puts them back" || bad "register path left a change"

# 4. A DSCP weight that is not 0: nothing is written.
setup
echo 0x00000043 > "$W/state/$(reg 1c0f4)"	# DSCP weight (bits 8:6) 1
if sh "$SCRIPT" > "$W/run.log" 2>&1; then bad "a run started with a DSCP weight"; else ok "a non-zero DSCP weight refuses the run"; fi
grep -q 'DSCP weight is 1, not 0' "$W/run.log" && ok "and says why" || bad "no reason"
[ -z "$(grep -v ' 00012000 ' "$W/state/log" 2> /dev/null | grep '^S ')" ] && ok "and wrote nothing" || bad "it wrote"
# The weight table in force is the one bit 0 of the select word names.
setup
echo 0x00000043 > "$W/state/$(reg 1c0f4)"
echo 0x00000001 > "$W/state/$(reg 1c0fc)"	# table 1 in force, its DSCP weight is 0
sh "$SCRIPT" > "$W/run.log" 2>&1 && ok "the table that is not in force is not looked at" || { bad "ran against the wrong table"; cat "$W/run.log"; }

# 5. Not in O5.
setup
echo "state 1 (O1)" > "$W/proc/odi_gpon/status"
if sh "$SCRIPT" > "$W/run.log" 2>&1; then bad "a run started outside O5"; else ok "a run outside O5 is refused"; fi

# 6. Rows in use are skipped; with none free, the action step is not run.
setup
printf '0x00000000\n0x00010000\n' > "$W/state/tbl_4_510"	# rule row 254 (254 + 256) valid
printf '0x00000000\n0x00000000\n0x00000001\n' > "$W/state/tbl_5_253"	# action row 253 not zero
sh "$SCRIPT" > "$W/run.log" 2>&1 || { bad "run 6 failed"; cat "$W/run.log"; }
grep -q '^W 5 252 ' "$W/state/log" && ok "rows 254 (valid rule) and 253 (action set) are skipped: 252 is used" || { bad "row choice"; grep '^W 5 ' "$W/state/log"; }
grep -q '^W 5 25[34] ' "$W/state/log" && bad "a row in use was written" || ok "no row in use was written"
setup
for r in $(seq 200 254); do printf '0x00000000\n0x00010000\n' > "$W/state/tbl_4_$((r + 256))"; done
sh "$SCRIPT" > "$W/run.log" 2>&1 || { bad "run 6b failed"; cat "$W/run.log"; }
grep -q 'no free classifier row between 200 and 254' "$W/out/results.txt" && ok "no free row: said, the map step still done" || bad "no-free-row line"
grep -q '^W ' "$W/state/log" && bad "a row was written with none free" || ok "and no row written"
all_back && ok "and the registers are back" || bad "registers left"

# 7. ROW out of range.
setup
if ROW=255 sh "$SCRIPT" > "$W/run.log" 2>&1; then bad "ROW 255 accepted"; else ok "ROW 255 (the catch-all) is refused"; fi

# 8. After a kill: restore, from the state file.
setup
echo 0x00000fff > "$W/state/$(reg 1c0d4)"	# what a killed run left
echo 0x00000fff > "$W/state/$(reg 1c0d8)"
printf '0x00000004\n0x00a47cfa\n0x00000000\n' > "$W/state/tbl_5_254"
mkdir -p "$W/out"
cat > "$W/out/state" <<STATE
CTRL0=0x02000000
MAP_OLD="0x00000011 0x00000000 0x00000000 0x00000000 0x00000000 0x00000000 0xc0000123 "
ROW_IDX=254
ROW_OLD="0x00000000 0x00000000 0x00000000"
STATE
if sh "$SCRIPT" > "$W/run.log" 2>&1; then bad "a run started over an unfinished one"; else ok "a run refuses beside an unfinished state"; fi
if sh "$SCRIPT" restore > "$W/run.log" 2>&1; then ok "restore ends with status 0"; else bad "restore failed"; cat "$W/run.log"; fi
all_back && [ "$(row 5_254)" = '0x00000000 0x00000000 0x00000000' ] &&
	ok "restore puts the table and the row back" || { bad "restore left a change"; cat "$W/run.log"; }
[ -f "$W/out/state.done" ] && ok "and retires the state file" || bad "state kept"

[ "$fail" = 0 ] || exit 1
echo "dscp_probe_test: ok"

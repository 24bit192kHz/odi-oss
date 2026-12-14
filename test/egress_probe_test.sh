#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Andre Ziviani
# SPDX-License-Identifier: GPL-2.0-or-later

# egress_probe_test.sh -- runs tools/mgmt-vlan/egress-probe.sh against stub
# diag (a register file with the VLAN table behind TABLE_CMD), flash,
# apply.sh, ip, ping, timeout and sleep: the row it writes in the row phase
# and only there, what it reads, what it refuses, and that it puts the keys
# and the row back however it ends -- at the end of a run and after SIGKILL
# with `restore`. Part of `make test-host`.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT=$ROOT/tools/mgmt-vlan/egress-probe.sh
W=$(mktemp -d -t egress_probe_test.XXXXXX)
trap '[ -n "${KEEP:-}" ] || rm -rf "$W"' EXIT
fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }

mkdir -p "$W/bin"

# The register file: one file a register, a VLAN row one file with its word.
# A write of TABLE_CMD with START runs the engine at once.
cat > "$W/bin/diag" <<'STUB'
#!/bin/sh
S=$FAKE_STATE
key() { printf '%08x' $(( $1 )); }
R() { if [ -f "$S/reg_$(key "$1")" ]; then cat "$S/reg_$(key "$1")"; else echo 0x00000000; fi; }
Wr() { printf '0x%08x\n' $(( $2 & 0xffffffff )) > "$S/reg_$(key "$1")"; }
engine() {
	v=$1
	[ $(( v & 0x80000000 )) != 0 ] || return 0
	[ $(( v & 7 )) = 1 ] || return 0
	row=$(( (v >> 9) & 0xfff )) t=$S/tbl_1_$(( (v >> 9) & 0xfff ))
	if [ $(( (v >> 3) & 1 )) = 1 ]; then
		R 0x12008 > "$t"
		echo "W 1 $row $(cat "$t")" >> "$S/log"
	else
		Wr 0x1201c "$(cat "$t" 2> /dev/null || echo 0)"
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

# The odi keys: one file a key.
cat > "$W/bin/flash" <<'STUB'
#!/bin/sh
S=$FAKE_STATE
case "$1" in
get) printf '%s=%s\n' "$2" "$(cat "$S/key_$2" 2> /dev/null)" ;;
set)
	echo "flash set $2 $3" >> "$S/log"
	if [ -n "$3" ]; then echo "$3" > "$S/key_$2"; else rm -f "$S/key_$2"; fi ;;
esac
STUB

# apply.sh mgmt-vlan: the parameter and the device from the keys. With
# FAKE_HOLD=1 the driver holds the VLAN row (bit 4 cleared while on, the
# word given back after), as odi_sw_vlan_mgmt_row() does.
cat > "$W/bin/apply" <<'STUB'
#!/bin/sh
S=$FAKE_STATE
P=$FAKE_SYS/module/odi_switch/parameters/mgmt_vlan
D=$FAKE_SYS/class/net/mgmt
echo "apply $*" >> "$S/log"
vid=$(cat "$S/key_MGMT_VLAN" 2> /dev/null)
addr=$(cat "$S/key_MGMT_VLAN_ADDR" 2> /dev/null)
old=$(cat "$P")
if [ "${FAKE_HOLD:-0}" = 1 ] && [ "$old" != 0 ] && [ -f "$S/held" ]; then
	cp "$S/held" "$S/tbl_1_$old"
	rm -f "$S/held"
fi
if [ -n "$vid" ] && [ -n "$addr" ]; then
	echo "$vid" > "$P"
	mkdir -p "$D/statistics"
	echo 0 > "$D/statistics/tx_packets"
	echo "$addr" > "$D/addr"
	if [ "${FAKE_HOLD:-0}" = 1 ]; then
		w=$(cat "$S/tbl_1_$vid" 2> /dev/null || echo 0)
		echo "$w" > "$S/held"
		printf '0x%08x\n' $(( w & ~0x10 )) > "$S/tbl_1_$vid"
	fi
else
	echo 0 > "$P"
	rm -rf "$D"
fi
STUB

cat > "$W/bin/ip" <<'STUB'
#!/bin/sh
d=$FAKE_SYS/class/net
case "$*" in
"-o -4 addr show dev mgmt") [ -f "$d/mgmt/addr" ] && echo "5: mgmt    inet $(cat "$d/mgmt/addr") scope global mgmt" ;;
*) exit 0 ;;
esac
STUB

# The pings: FAKE_CMD51=1 rewrites the row under the row phase, as a cmd 51
# would (its first pass, then 0).
cat > "$W/bin/ping" <<'STUB'
#!/bin/sh
echo "ping $*" >> "$FAKE_STATE/log"
if [ "${FAKE_CMD51:-0}" = 1 ] && grep -q '^W 1 2222 0x000000e0' "$FAKE_STATE/log"; then
	echo 0x00000000 > "$FAKE_STATE/tbl_1_2222"
fi
echo "6 packets transmitted, 0 packets received, 100% packet loss"
STUB

cat > "$W/bin/timeout" <<'STUB'
#!/bin/sh
shift
exec "$@"
STUB
cat > "$W/bin/sleep" <<'STUB'
#!/bin/sh
exit 0
STUB
chmod +x "$W/bin/"*

setup() {
	rm -rf "$W/state" "$W/out" "$W/proc" "$W/sys"
	mkdir -p "$W/state" "$W/proc/odi_gpon" "$W/sys/module/odi_switch/parameters"
	echo "state 1 (O1)" > "$W/proc/odi_gpon/status"
	printf 'frames_delivered 5\ncmd_requests 7\n' > "$W/proc/odi_omci"
	echo 0 > "$W/sys/module/odi_switch/parameters/mgmt_vlan"
	echo 0 > "$W/sys/module/odi_switch/parameters/mgmt_vlan_clash"
	: > "$W/sys/module/odi_switch/parameters/service_vids"
	S=$W/state
	echo 0x02000000 > "$S/reg_00012000"	# a TABLE_CMD word with a bit outside every field
	echo 0x000000f0 > "$S/tbl_1_2222"	# the boot sweep
	echo 0x000000f0 > "$S/tbl_1_2223"
	: > "$S/log"
	export FAKE_STATE=$S FAKE_SYS=$W/sys
	export PATH="$W/bin:$PATH" PROC=$W/proc SYS=$W/sys OUT=$W/out APPLY=$W/bin/apply FLASH=$W/bin/flash
	unset FAKE_HOLD FAKE_CMD51 ROW_TEST
}
row() { cat "$W/state/tbl_1_$1" 2> /dev/null; }
keys_gone() {
	[ ! -f "$W/state/key_MGMT_VLAN" ] && [ ! -f "$W/state/key_MGMT_VLAN_ADDR" ] &&
		[ "$(cat "$W/sys/module/odi_switch/parameters/mgmt_vlan")" = 0 ] &&
		[ ! -d "$W/sys/class/net/mgmt" ]
}

# 1. check: reads, changes nothing.
setup
if sh "$SCRIPT" check > "$W/run.log" 2>&1; then ok "check ends with status 0"; else bad "check failed"; cat "$W/run.log"; fi
grep -q '^VLAN_ROW2222 0x000000f0$' "$W/run.log" && ok "check prints VLAN row 2222" || { bad "no row"; cat "$W/run.log"; }
grep -q '^VLAN_ROW2223 0x000000f0$' "$W/run.log" && ok "and the reference row 2223" || bad "no reference row"
grep -q '^PORT_EGRESS_TAG_MODE 0x2a000 ' "$W/run.log" && ok "and the egress tag modes" || bad "no egress tag modes"
[ -z "$(grep '^S ' "$W/state/log" | grep -v ' 00012000 ')" ] && ! grep -q '^W \|^flash set\|^apply' "$W/state/log" &&
	ok "check writes nothing but the table command of its reads" || { bad "check wrote"; cat "$W/state/log"; }
[ ! -f "$W/out/state" ] && ok "check leaves no state" || bad "check left a state file"

# 2. Never provisioned, a driver without the row hold: the row phase runs.
setup
if sh "$SCRIPT" > "$W/run.log" 2>&1; then ok "a run ends with status 0"; else bad "a run failed"; cat "$W/run.log"; fi
grep -q '^flash set MGMT_VLAN 2222$' "$W/state/log" && grep -q '^flash set MGMT_VLAN_ADDR 192.168.222.1/24$' "$W/state/log" &&
	ok "the keys are saved" || bad "keys not saved"
grep -q '^ping -c 6 -W 1 -I mgmt 192.168.222.9$' "$W/state/log" && ok "six pings out of mgmt" || { bad "no ping"; grep ping "$W/state/log"; }
[ "$(grep -c '^ping ' "$W/state/log")" = 2 ] && ok "two phases of pings: on and row" || bad "not two phases"
grep -q '^W 1 2222 0x000000e0$' "$W/state/log" && ok "the row phase writes 0xe0: bit 4 cleared, nothing else" ||
	{ bad "row write"; grep '^W ' "$W/state/log"; }
[ "$(grep -c '^W ' "$W/state/log")" = 2 ] && ok "two row writes: the phase and the way back" || bad "row writes: $(grep -c '^W ' "$W/state/log")"
[ "$(row 2222)" = 0x000000f0 ] && ok "row 2222 put back" || bad "row 2222 left at $(row 2222)"
[ "$(row 2223)" = 0x000000f0 ] && ok "row 2223 untouched" || bad "row 2223 written"
keys_gone && ok "keys back to empty, the VLAN off" || { bad "keys or VLAN left"; ls "$W/state"; }
[ -f "$W/out/state.done" ] && ok "the state file is retired" || bad "state file not retired"
grep -q 'on: VLAN row 2222 0x000000f0, host port untagged by the row' "$W/out/results.txt" &&
	ok "results: untagged by the row" || { bad "no on line"; cat "$W/out/results.txt"; }
keep=1
while read -r _ _ val; do (( val & 0x02000000 )) || keep=0; done < <(grep '^S 00012000 ' "$W/state/log")
[ "$keep" = 1 ] && ok "every table command keeps the bits outside its fields" || bad "a table command lost a bit"

# 3. A driver that holds the row: nothing to clear, the row phase skipped.
setup
export FAKE_HOLD=1
if sh "$SCRIPT" > "$W/run.log" 2>&1; then ok "a run on the held row ends with status 0"; else bad "run 3 failed"; cat "$W/run.log"; fi
grep -q 'on: VLAN row 2222 0x000000e0, host port tagged by the row' "$W/out/results.txt" &&
	ok "results: tagged by the row" || { bad "no tagged line"; cat "$W/out/results.txt"; }
grep -q '^row: skipped' "$W/out/results.txt" && ok "row phase skipped" || bad "row phase ran"
! grep -q '^W ' "$W/state/log" && ok "no row written by the script" || bad "the script wrote a row"
[ "$(row 2222)" = 0x000000f0 ] && keys_gone && ok "the driver gave the row back, keys empty" || bad "run 3 left something"

# 4. A cmd 51 under the row phase: its word stands.
setup
export FAKE_CMD51=1
sh "$SCRIPT" > "$W/run.log" 2>&1 || { bad "run 4 failed"; cat "$W/run.log"; }
[ "$(row 2222)" = 0x00000000 ] && ok "a row rewritten meanwhile is left as it is" || bad "row 2222 is $(row 2222)"
[ "$(grep -c '^W ' "$W/state/log")" = 1 ] && ok "and not written back" || bad "written back"
keys_gone && ok "keys back to empty" || bad "keys left"

# 5. Refusals.
setup
echo 4000 > "$W/state/key_MGMT_VLAN"
echo 192.168.40.2/30 > "$W/state/key_MGMT_VLAN_ADDR"
if sh "$SCRIPT" > "$W/run.log" 2>&1; then bad "ran over another MGMT_VLAN"; else ok "refuses: another MGMT_VLAN is set"; fi
! grep -q '^flash set\|^W ' "$W/state/log" && ok "and wrote nothing" || bad "wrote something"
setup
ROW_TEST=yes sh "$SCRIPT" > "$W/run.log" 2>&1 && bad "ran with ROW_TEST=yes" || ok "refuses: ROW_TEST=yes"

# 6. The keys held a value before: they get it back.
setup
echo 2222 > "$W/state/key_MGMT_VLAN"
echo 192.168.222.1/24 > "$W/state/key_MGMT_VLAN_ADDR"
"$W/bin/apply" mgmt-vlan
sh "$SCRIPT" > "$W/run.log" 2>&1 || { bad "run 6 failed"; cat "$W/run.log"; }
[ "$(cat "$W/state/key_MGMT_VLAN")" = 2222 ] && [ "$(cat "$W/sys/module/odi_switch/parameters/mgmt_vlan")" = 2222 ] &&
	ok "a key that held 2222 holds it again, the VLAN on" || bad "the old keys were not put back"

# 7. SIGKILL in the row phase: `restore` puts the row and the keys back.
setup
cat > "$W/bin/ping" <<'STUB'
#!/bin/sh
echo "ping $*" >> "$FAKE_STATE/log"
grep -q '^W 1 2222' "$FAKE_STATE/log" && kill -KILL "$PPID"
echo "6 packets transmitted, 0 packets received, 100% packet loss"
STUB
chmod +x "$W/bin/ping"
{ sh "$SCRIPT" > "$W/run.log" 2>&1 & wait $!; } 2> /dev/null || true
[ "$(row 2222)" = 0x000000e0 ] && ok "SIGKILL: the row is left written" || bad "SIGKILL: row is $(row 2222)"
if sh "$SCRIPT" > "$W/run2.log" 2>&1; then bad "a second run started over a stale state"; else ok "a second run refuses while the state is there"; fi
if VID=10 sh "$SCRIPT" restore > "$W/restore.log" 2>&1; then ok "restore ends with status 0"; else bad "restore failed"; cat "$W/restore.log"; fi
[ "$(row 2222)" = 0x000000f0 ] && keys_gone && ok "restore puts the row and the keys back, whatever the environment says" ||
	{ bad "restore left something"; cat "$W/restore.log"; }

[ "$fail" = 0 ] && echo "egress_probe_test: all checks passed"
exit "$fail"

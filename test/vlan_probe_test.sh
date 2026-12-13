#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Andre Ziviani
# SPDX-License-Identifier: GPL-2.0-or-later

# vlan_probe_test.sh -- runs tools/mgmt-vlan/vlan-probe.sh against stub diag
# (a register file with the switch table engine behind TABLE_CMD), ip, ping,
# dmesg, timeout, pidof and sleep: the rule it writes, word by word, the
# results and verdicts, what it refuses, and that it puts every register,
# row, device and parameter back however it ends -- at the end of a run, on
# SIGTERM, and after SIGKILL with `restore`. Part of `make test-host`.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT=$ROOT/tools/mgmt-vlan/vlan-probe.sh
W=$(mktemp -d -t vlan_probe_test.XXXXXX)
trap '[ -n "${KEEP:-}" ] || rm -rf "$W"' EXIT
fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }

mkdir -p "$W/bin"

# The register file: one file a register, the table rows one file a row
# with its words in TABLE_WRITE_WORD order. A write of TABLE_CMD with START
# runs the engine at once, as the hardware does before diag can look.
cat > "$W/bin/diag" <<'STUB'
#!/bin/sh
S=$FAKE_STATE
key() { printf '%08x' $(( $1 )); }
R() { if [ -f "$S/reg_$(key "$1")" ]; then cat "$S/reg_$(key "$1")"; else echo 0x00000000; fi; }
Wr() { printf '0x%08x\n' $(( $2 & 0xffffffff )) > "$S/reg_$(key "$1")"; }
nwords() { case $1 in 1) echo 1 ;; 2) echo 5 ;; 3) echo 3 ;; *) echo 0 ;; esac; }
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
			# The zeros plane of an entry reads back with the valid bit
			# of its ones plane in word 0, as the hardware does.
			if [ "$kind" = 2 ] && [ "$row" -lt 128 ] && [ "$i" = 4 ]; then
				o=$(sed -n 5p "$S/tbl_2_$((row + 128))" 2> /dev/null)
				x=$(( ${x:-0} | (${o:-0} & 0x10000) ))
			fi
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
	"mib dump")
		for p in 0 2; do
			echo "Port: $p"
			echo "ifInBroadcastPkts                  :                       $(cat "$S/p${p}b")"
			echo "ifInMulticastPkts                  :                       0"
			echo "ifOutBroadcastPkts                 :                       $(cat "$S/p${p}o")"
			echo "ifOutMulticastPkts                 :                       0"
		done ;;
	"acl-probe show"|"mc-count show") echo "slot=$3 entry=0 counter=0 empty" ;;
	esac
}
while read -r line; do echo "RTK.0> $line"; run "$line"; done
exit 0
STUB

# The clock and the traffic: each second of the stub sleep, the router sends
# FAKE_RATE frames of the VLAN; the rule counts them while it is valid, the
# PON port sends them unless the rule traps, and the VLAN device receives
# them while it exists (FAKE_NO_RX=1: never).
cat > "$W/bin/sleep" <<'STUB'
#!/bin/sh
S=$FAKE_STATE
case "$1" in
*[!0-9]*|'') exec /bin/sleep "$@" ;;
esac
[ "${FAKE_REAL_SLEEP:-0}" = 1 ] && exec /bin/sleep "$@"
n=$(( $1 * ${FAKE_RATE:-5} ))
echo $(( $(cat "$FAKE_CLOCK") + $1 )) > "$FAKE_CLOCK"
echo "$(cat "$FAKE_CLOCK").00 1.00" > "$FAKE_PROC/uptime"
w0=$(sed -n 5p "$S/tbl_2_134" 2> /dev/null)
a1=$(sed -n 2p "$S/tbl_3_6" 2> /dev/null)
valid=$(( ${w0:-0} & 0x10000 ))
trap=$(( (${a1:-0} >> 9) & 3 ))
echo $(( $(cat "$S/p0b") + n )) > "$S/p0b"
if [ "$valid" != 0 ]; then
	c=$(cat "$S/reg_0003267c" 2> /dev/null || echo 0)
	printf '0x%08x\n' $(( c + n )) > "$S/reg_0003267c"
fi
[ "$trap" = 3 ] && [ "$valid" != 0 ] || echo $(( $(cat "$S/p2o") + n )) > "$S/p2o"
[ "$(cat "$FAKE_SYS/module/odi_nic/parameters/debug")" = 1 ] && : > "$S/debug_was_on"
d=$FAKE_SYS/class/net/vprobe/statistics
if [ -d "$d" ] && [ "${FAKE_NO_RX:-0}" != 1 ]; then
	echo $(( $(cat "$d/rx_packets") + n )) > "$d/rx_packets"
fi
exit 0
STUB

cat > "$W/bin/ip" <<'STUB'
#!/bin/sh
d=$FAKE_SYS/class/net
echo "ip $*" >> "$FAKE_STATE/log"
case "$*" in
"link add link "*) mkdir -p "$d/$6/statistics"; echo 0 > "$d/$6/statistics/rx_packets"; echo 0 > "$d/$6/statistics/tx_packets" ;;
"link del "*) [ -d "$d/$3" ] && rm -rf "${d:?}/$3" ;;
"link show "*) [ -d "$d/$3" ] ;;
"-4 -o addr show") echo "4: br0    inet 192.168.1.1/24 brd 192.168.1.255 scope global br0" ;;
"neigh show "*)
	if [ "${FAKE_PING_LOSS:-0}" = 1 ]; then echo "$3 dev vprobe FAILED"; else echo "$3 dev vprobe lladdr 00:00:00:00:00:01 REACHABLE"; fi ;;
*) exit 0 ;;
esac
STUB

cat > "$W/bin/ping" <<'STUB'
#!/bin/sh
r=20
[ "${FAKE_PING_LOSS:-0}" = 1 ] && r=0
echo "20 packets transmitted, $r packets received, $(( (20 - r) * 5 ))% packet loss"
STUB

cat > "$W/bin/dmesg" <<'STUB'
#!/bin/sh
echo "[   1.000000] odi_nic: up"
if [ -f "$FAKE_STATE/debug_was_on" ]; then
	echo "[ 100.000000] odi_nic: rx ring 0 desc[3] opts1=0x36000048 opts2=0x00000000 opts3=0x0010c000 len=64 src_port=0 bytes 12-23 81000fa0 08060001 08000604"
fi
STUB

cat > "$W/bin/timeout" <<'STUB'
#!/bin/sh
[ "$1" = -s ] && shift 2
shift
exec "$@"
STUB
cat > "$W/bin/pidof" <<'STUB'
#!/bin/sh
[ -n "${FAKE_IGMPD:-}" ]
STUB
chmod +x "$W/bin/"*

setup() {
	rm -rf "$W/state" "$W/out" "$W/proc" "$W/sys"
	mkdir -p "$W/state" "$W/proc/odi_gpon" "$W/sys/class/net/eth0.2/statistics" \
		"$W/sys/module/odi_nic/parameters"
	echo 1000 > "$W/clock"
	echo "1000.00 1.00" > "$W/proc/uptime"
	echo "state 5 (O5)" > "$W/proc/odi_gpon/status"
	printf 'rx_pon 10\nrx_pon_dropped 0\n' > "$W/proc/odi_nic"
	printf 'frames_delivered 5\ncmd_requests 7\n' > "$W/proc/odi_omci"
	echo 0 > "$W/sys/class/net/eth0.2/statistics/rx_packets"
	echo N > "$W/sys/module/odi_nic/parameters/debug"
	S=$W/state
	for f in p0b p0o p2b p2o; do echo 0 > "$S/$f"; done
	echo 0x0000007f > "$S/reg_00015060"	# ACL_ACT_EN(6), its reset value
	echo 0x0a1b2c3d > "$S/reg_00015008"	# template 0, word 0
	echo 0x00000005 > "$S/reg_00015040"	# ACL lookup on the UNI and the PON
	echo 0x0000000f > "$S/reg_00015044"	# default permit
	echo 0x02000000 > "$S/reg_00012000"	# a TABLE_CMD word with a bit outside every field
	# The replayed rule: entry 1, valid, template 3, ports 0-2.
	printf '0x00001c03\n0x00000000\n0x00000000\n0x00000000\n0x00010040\n' > "$S/tbl_2_129"
	export FAKE_STATE=$S FAKE_PROC=$W/proc FAKE_SYS=$W/sys FAKE_CLOCK=$W/clock FAKE_REAL_SLEEP=0
	export PATH="$W/bin:$PATH" PROC=$W/proc SYS=$W/sys OUT=$W/out WIN_S=4 PINGS=2
	unset FAKE_PING_LOSS FAKE_NO_RX FAKE_IGMPD ROW_TEST
}
regv() { cat "$W/state/reg_$1" 2> /dev/null || echo 0x00000000; }
row() { tr '\n' ' ' < "$W/state/tbl_$1" 2> /dev/null | sed 's/ $//'; }
zero5='0x00000000 0x00000000 0x00000000 0x00000000 0x00000000'
put_back() {
	[ "$(regv 00015060)" = 0x0000007f ] && [ "$(regv 00015008)" = 0x0a1b2c3d ] &&
		[ "$(row 2_134)" = "$zero5" ] && [ "$(row 2_6)" = "$zero5" ] &&
		[ "$(row 3_6)" = '0x00000000 0x00000000 0x00000000' ] &&
		[ ! -d "$W/sys/class/net/vprobe" ] &&
		[ "$(cat "$W/sys/module/odi_nic/parameters/debug")" = N ]
}

# 1. check: reads, changes nothing.
setup
if sh "$SCRIPT" check > "$W/run.log" 2>&1; then ok "check ends with status 0"; else bad "check failed"; cat "$W/run.log"; fi
[ -z "$(grep '^S ' "$W/state/log" 2> /dev/null | grep -v ' 00012000 ')" ] &&
	ok "check writes no register but the table command of its reads" || bad "check wrote a register"
grep -q '^W ' "$W/state/log" 2> /dev/null && bad "check wrote a table row" || ok "check writes no table row"
grep -q 'entry 1 template-ones 3 ports 0x00000007' "$W/run.log" && ok "check lists the replayed rule" ||
	{ bad "no ACL map"; cat "$W/run.log"; }
[ ! -f "$W/out/state" ] && ok "check leaves no state" || bad "check left a state file"
# check on an image whose own management VLAN holds entries 6 and 7 on
# template 0: listed, not refused.
setup
printf '0x00000400\n0\n0\n0\n0x00010000\n' > "$W/state/tbl_2_134"
printf '0x00001000\n0\n0\n0\n0x00010000\n' > "$W/state/tbl_2_135"
if sh "$SCRIPT" check > "$W/run.log" 2>&1; then ok "check runs beside the management VLAN"; else bad "check refused"; cat "$W/run.log"; fi
grep -q 'entry 6 template-ones 0 ports 0x00000001' "$W/run.log" && grep -q 'entry 7 template-ones 0 ports 0x00000004' "$W/run.log" &&
	ok "and lists its two rules" || bad "the rules are not listed"
if sh "$SCRIPT" > "$W/run.log" 2>&1; then bad "a run started beside the management VLAN"; else ok "a run refuses beside it"; fi

# 2. A whole run: the rule as written, the verdicts, everything back.
setup
if sh "$SCRIPT" > "$W/run.log" 2>&1; then ok "a run ends with status 0"; else bad "a run failed"; cat "$W/run.log"; fi
# The rows, in TABLE_WRITE_WORD order (low word first): the ones plane at
# row 134 (VID 0xfa0 at 31:16, port 0 at bit 10, template 0, valid at bit
# 16 of the top word), the zeros plane at row 6, then the trap action.
grep -q '^W 2 134 0x0fa00400 0x00000000 0x00000000 0x00000000 0x00010000 $' "$W/state/log" &&
	ok "ones plane: VID 4000, port 0, template 0, valid" || { bad "ones plane"; grep '^W 2 134' "$W/state/log"; }
grep -q '^W 2 6 0x005ff807 0x00000000 0x00000000 0x00000000 0x00000000 $' "$W/state/log" &&
	ok "zeros plane: the other VID bits, the other ports, the template bits" || { bad "zeros plane"; grep '^W 2 6 ' "$W/state/log"; }
grep -q '^W 3 6 0xc0000000 0x0000000f 0x00000000 $' "$W/state/log" &&
	ok "count action: log class, counter 31" || { bad "count action"; grep '^W 3 6 ' "$W/state/log"; }
grep -q '^W 3 6 0xc0000000 0x0000060f 0x00000000 $' "$W/state/log" &&
	ok "trap action: decision 3 beside the counter" || bad "trap action"
first=$(grep -n '^W 2 134 0x0fa00400' "$W/state/log" | head -1 | cut -d: -f1)
zeros=$(grep -n '^W 2 6 0x005ff807' "$W/state/log" | head -1 | cut -d: -f1)
[ "$zeros" -lt "$first" ] && ok "the valid bit goes in last" || bad "valid bit written before the zeros plane"
grep -q '^S 00015008 0x0a1b2c09$' "$W/state/log" && ok "template 0 slot 0 to the C-tag, the rest kept" ||
	bad "template word"
grep -q '^S 00015060 0x00000018$' "$W/state/log" && ok "class word 0x18 for the trap" || bad "trap class word"
keep=1
while read -r _ _ val; do (( val & 0x02000000 )) || keep=0; done < <(grep '^S 00012000 ' "$W/state/log")
[ "$keep" = 1 ] && ok "every table command keeps the bits outside its fields" || bad "a table command lost a bit"
put_back && ok "everything put back" || { bad "something left after a run"; ls "$W/state" "$W/sys/class/net"; }
[ -f "$W/out/state.done" ] && ok "the state file is retired" || bad "state file not retired"
R=$W/out/results.txt
grep -q 'trap to the IP stack: PASS' "$R" && ok "verdict: trap reaches the stack" || { bad "no trap PASS"; cat "$R"; }
grep -q 'kept off the PON port: PASS' "$R" && ok "verdict: off the PON" || { bad "no PON PASS"; cat "$R"; }
grep -q 'w2 the stick reaches the router tagged: PASS' "$R" && ok "verdict: stick reaches the router" || bad "no reach PASS"
grep -q 'descriptor: reason 134 src_port 0 ctag_flag 0 ctag_field 0x00000000 bytes12-15 81000fa0' "$R" &&
	ok "descriptor decoded: reason 128 + 6, the tag in the frame" || { bad "descriptor"; grep descriptor "$R"; }
grep -q '^restored: nothing left$' "$R" && ok "results say restored" || bad "no restored line"
[ ! -f "$W/state/tbl_1_4000" ] && ok "no VLAN row written when w2 reached the router" || bad "VLAN row written"

# 3. The stick reaches nothing: w3 runs with the VLAN row, then puts it back.
setup
echo 0x00000000 > "$W/state/tbl_1_4000"
FAKE_PING_LOSS=1 sh "$SCRIPT" > "$W/run.log" 2>&1 || { bad "run 3 failed"; cat "$W/run.log"; }
grep -q '^W 1 4000 0x00000009 $' "$W/state/log" && ok "w3 writes row 4000: UNI and CPU" || bad "no row write"
[ "$(row 1_4000)" = 0x00000000 ] && ok "and puts it back" || bad "row left at $(row 1_4000)"
grep -q 'w2 the stick reaches the router tagged: FAIL' "$W/out/results.txt" && ok "verdict: FAIL in w2" || bad "no FAIL"
grep -q 'w3 ran' "$W/out/results.txt" && ok "w3 reported" || bad "w3 not reported"
put_back && ok "everything else put back" || bad "something left after run 3"

# 4. Refusals, before anything is written.
for c in igmpd entry template service tagged; do
	setup
	case $c in
	igmpd) export FAKE_IGMPD=1 ;;
	entry) printf '0\n0\n0\n0\n0x00010000\n' > "$W/state/tbl_2_134" ;;
	template) printf '0x00000400\n0\n0\n0\n0x00010000\n' > "$W/state/tbl_2_140" ;;
	service) echo 0x00000015 > "$W/state/tbl_1_4000" ;;
	tagged) echo 0x00000005 > "$W/state/tbl_1_4000" ;;
	esac
	if sh "$SCRIPT" > "$W/run.log" 2>&1; then bad "ran with $c"; else ok "refuses: $c"; fi
	[ -z "$(grep '^W \|^S ' "$W/state/log" 2> /dev/null | grep -v '^S 00012000 ')" ] &&
		ok "$c: wrote nothing" || bad "$c: wrote something"
done

# 5. SIGTERM mid-window: the trap puts everything back.
setup
export WIN_S=30 FAKE_REAL_SLEEP=1
sh "$SCRIPT" > "$W/run.log" 2>&1 &
pid=$!
for _ in $(seq 100); do grep -q 'window w1:' "$W/run.log" && break; /bin/sleep 0.1; done
/bin/sleep 0.5
kill -TERM "$pid"
wait "$pid" 2> /dev/null || true
put_back && ok "SIGTERM: everything put back" || { bad "SIGTERM: something left"; cat "$W/run.log"; }
grep -q 'restored: nothing left' "$W/run.log" && ok "SIGTERM: it says so" || bad "SIGTERM: no restored line"

# 6. SIGKILL mid-window: nothing runs; `restore` puts it back from the state.
setup
export WIN_S=30 FAKE_REAL_SLEEP=1
sh "$SCRIPT" > "$W/run.log" 2>&1 &
pid=$!
for _ in $(seq 100); do grep -q 'window w1:' "$W/run.log" && break; /bin/sleep 0.1; done
/bin/sleep 0.5
{ kill -KILL "$pid"; wait "$pid"; } 2> /dev/null || true
put_back && bad "SIGKILL: nothing was in" || ok "SIGKILL: the rule and the device are left"
if sh "$SCRIPT" > "$W/run2.log" 2>&1; then bad "a second run started over a stale state"; else ok "a second run refuses while the state is there"; fi
if ENTRY=5 VID=10 sh "$SCRIPT" restore > "$W/restore.log" 2>&1; then ok "restore ends with status 0"; else bad "restore failed"; cat "$W/restore.log"; fi
put_back && ok "restore puts everything back, whatever the environment says" || { bad "restore left something"; cat "$W/restore.log"; }

[ "$fail" = 0 ] && echo "vlan_probe_test: all checks passed"
exit "$fail"

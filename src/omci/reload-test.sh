#!/bin/sh
# SPDX-FileCopyrightText: 2026 Andre Ziviani
# SPDX-License-Identifier: GPL-2.0-or-later

# The SIGHUP reload: what omcid does when apply.sh omci tells it to reread
# the config store (respond/reload.c, docs/SETTINGS.md "How apply works").
#
# Three things are proved here, against omcid-drvtrace (every driver call
# logged and answered with success, drv-test.sh) running under qemu-user:
#
#   1. A VLAN-only change is rebuilt in place, and the rules are the ones a
#      fresh omcid builds. For each ISP session and two new VLAN settings
#      (another tag, and transparent mode) the daemon is run on the old
#      settings, sent SIGHUP with the store changed, and its bridge-rule
#      driver calls (command 51) and connection dump after the reload are
#      compared byte for byte with a second daemon that ran the same session
#      with the new settings from its first frame. The MIB is compared
#      before and after too: a reload does not touch it.
#   2. An identity change re-registers without a restart: the driver verbs
#      arrive in the order rcS uses (gpondeact, gponsn, gponpw, gponact,
#      written to a file with -i), the MIB is cleared, the loop is still
#      served during the hold, the reload finishes when the ONU is back in O5
#      with its services, and the pid never changes. The failure paths (a
#      verb that fails, a PLOAM password the driver would not take and the
#      apply after it, O5 never reached, O5 without services) and a burst of
#      SIGHUPs during a re-registration are covered.
#   2b. Every re-registration is recorded with the OLT answer (rereg.c):
#      a refusal (three Deactivate_ONU-IDs before O5, or O7), a timeout,
#      the guard that holds the third change back until it is confirmed,
#      a live reload that defers an identity change,
#      a revert that the count skips, and the record surviving a restart.
#   2c. The identity trial file (identity-trial.sh) is read over the store:
#      its serial number is the one handed to the driver, and taking the
#      file away goes back to the stored one.
#   3. Which key lands in which class, one key at a time, in a dry-run
#      instance (no driver, no waiting), including the rule that the report
#      keys count only while the identity switch is on.
#
# Run from src/omci, inside the toolchain image, after drv-test.sh:
#   docker run --rm -v "$PWD/../..":/src -w /src/src/omci "$(../../toolchain/image.sh diag)" \
#          sh reload-test.sh
set -u
Q=qemu-mips-static
FIX=../../test/fixtures
fail=0
. ./testlib.sh

CAPS=020000ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00000000000000010000000300000002ffffffff000000000000001000000040000000800000000800000000000000100000000f00000440

CS=/var/config/lastgood.xml
HS=/var/config/lastgood_hs.xml
ODI=/var/config/odi.conf
SW=/var/config/omci-identity.on
STATUS=/var/run/omcid-reload
INITLOG=/tmp/rl-init
REREG=/var/config/odi-reregister
CONFIRM=/var/run/omcid-reregister.confirm
HOLDF=/var/run/omcid-reregister.hold
TRIALF=/var/run/identity-trial.conf

mkdir -p /var/config /var/run
clean_state() {
	# The stuck-status case below makes the status immutable; a run cut
	# short there must not leave it so for the next one.
	chattr -i "$STATUS" 2>/dev/null
	rm -f "$HS" "$ODI" "$SW" "$REREG" "$CONFIRM" "$TRIALF" "$HOLDF" /var/run/omcid-mib.snap /var/run/omcid-mib.snap.tmp /var/run/omcid-reregister.boot \
	      /var/run/omcid-resume-decision "$STATUS" "$INITLOG"
	: > "$INITLOG"
	# A store always has a serial on a stick in service; without one a
	# re-registration leaves the ONU down (the no_serial case below).
	hs_sn ODIT00000001
}

# The whole MIB, without what is live or follows the stored VLAN keys and so
# differs between two dumps by design: SysUpTime, and the private VLAN
# configuration (class 65535), which shows the stored manual VLAN.
mibdump() {
	$Q cli/build/omcli mib get all 2>&1 | grep -v '^    SysUpTime ' |
		awk '/^65535 /{skip=1; next} /^[0-9]+ /{skip=0} !skip'
}

ok()  { echo "ok    $*"; }
bad() { echo "FAIL  $*"; fail=$((fail + 1)); }
check() {   # check <label> <want> <got>
	if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: want '$2', got '$3'"; fi
}
# The line may trail what the check waited for: omcid writes its status file
# before the event line reaches the log through qemu, so a line that is not
# there yet gets up to 5 s.
check_grep() {   # check_grep <label> <pattern> <file>
	i=0
	while ! grep -q -- "$2" "$3" && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
	if grep -q -- "$2" "$3"; then ok "$1"; else bad "$1: no '$2' in $3"; sed -n '1,3p' "$3"; fi
}

# The config store: the four VLAN keys, then whatever extra <Value> lines.
store() {   # store <mode> <vid> <pri> [extra lines]
	cat > "$CS" <<EOF
<Config Name="ROOT">
	<Dir Name="MIB_TABLE">
		<Value Name="VLAN_CFG_TYPE" Value="1"/>
		<Value Name="VLAN_MANU_MODE" Value="$1"/>
		<Value Name="VLAN_MANU_TAG_VID" Value="$2"/>
$(if [ -n "$3" ]; then printf '\t\t<Value Name="VLAN_MANU_TAG_PRI" Value="%s"/>\n' "$3"; fi)
${4:-}	</Dir>
</Config>
EOF
}
hs_sn() {   # hs_sn <label>
	cat > "$HS" <<EOF
<Config Name="ROOT">
	<Dir Name="HW_MIB_TABLE">
		<Value Name="GPON_SN" Value="$1"/>
	</Dir>
</Config>
EOF
}
val() { printf '\t\t<Value Name="%s" Value="%s"/>\n' "$1" "$2"; }

# DEACT, once set, is the deact_directed line the kernel adds (Deactivate_ONU-ID
# PLOAMs for our own ONU-ID); before that the file has none, like an older
# kernel, and omcid counts nothing.
DEACT=
# LOS, once set ("<last_los_ms> <0|1>"), is the last_los_ms line the kernel adds.
LOS=
gpon() {   # gpon <file> <state> <alloc_ids line value>
	printf 'state %s (O%s)\nonu_id 26\nsn 4f44495400000001\neqd multiframe 0 inframe 0\nploam ds_rx 0 us_tx 0\nalloc_ids %s\n' \
		"$2" "$2" "$3" > "$1.new"
	[ -z "$DEACT" ] || printf 'deact_directed %s\n' "$DEACT" >> "$1.new"
	[ -z "$LOS" ] || printf 'last_los_ms %s state %s\n' "${LOS% *}" "${LOS#* }" >> "$1.new"
	mv "$1.new" "$1"
}
gpon /tmp/rl-gpon-isp1 5 "5 282 794 1050 1306 538"
gpon /tmp/rl-gpon-isp2 5 "1 348"

st() { sed -n "s/^$1=//p" "$STATUS" 2>/dev/null | head -n 1; }

# wait_count <file> <pattern> <count> <seconds>: the pattern shows at least
# <count> times within the time.
wait_count() {
	i=0
	while [ "$i" -lt $(( $4 * 10 )) ]; do
		[ "$(grep -c -- "$2" "$1")" -ge "$3" ] && return 0
		sleep 0.1
		i=$((i + 1))
	done
	return 1
}
# wait_done <previous id> <seconds>: the status file names a finished run
# other than the previous one.
# The file is read once per look: state and id read one after the other can
# come from two runs, the done state of the last one and the id of the one
# the signal just started, and the wait then ends before that run has.
wait_done() {
	i=0
	while [ "$i" -lt $(( $2 * 10 )) ]; do
		_s=$(cat "$STATUS" 2>/dev/null)
		[ "$(printf '%s\n' "$_s" | sed -n 's/^state=//p' | head -n 1)" = "done" ] &&
			[ "$(printf '%s\n' "$_s" | sed -n 's/^id=//p' | head -n 1)" != "$1" ] && return 0
		sleep 0.1
		i=$((i + 1))
	done
	return 1
}

# start_omcid <log> [extra args]: the traced daemon, in the background;
# sets pid. -d: it runs until told to stop.
start_omcid() {
	log=$1
	shift
	: > "$log"
	$Q respond/build/omcid-drvtrace -a -d -c "$CAPS" -i "$INITLOG" "$@" > "$log" 2>&1 &
	pid=$!
	wait_count "$log" 'answering as' 1 30 || bad "$log: omcid did not come up"
}
stop_omcid() {
	kill "$pid" 2>/dev/null
	wait "$pid" 2>/dev/null
}
inject() {   # inject <isp>
	$Q cli/build/omcli --inject-file "$FIX/omci-session-$1.txt" > /tmp/rl-inject.txt 2>&1
	frames=$(grep -c '^[0-9a-f]' "$FIX/omci-session-$1.txt")
	grep -q "injected $frames frames" /tmp/rl-inject.txt || bad "$1: omcli did not inject all $frames frames"
}
# settle <log> <rebuilds>: the quiet second after the last frame has passed
# and the bridge connections have been rebuilt <rebuilds> times in all.
settle() {
	wait_count "$1" 'bridge connections rebuilt' "$2" 15 || bad "$1: no bridge rebuild after the session"
	sync_send "$1"     # whatever the rebuild queued behind it has been served
}
# The bridge rules the driver holds, in service-id order: every cmd 51 of
# the log sets its id (the third word), every cmd 50 frees one. A rebuild
# sends only the services that changed, so the rules of a rebuild are the
# table after it, not the calls it made.
rules_table() {      # rules_table <log> last|inplace
	awk -v mode="$2" '
	function hex(s,   i, n) {
		n = 0
		for (i = 1; i <= length(s); i++)
			n = n * 16 + index("0123456789abcdef", substr(s, i, 1)) - 1
		return n
	}
	function dump(   i, o) {
		o = ""
		for (i = 0; i < 256; i++)
			if (i in t)
				o = o t[i] "\n"
		return o
	}
	/^drv 51 / { t[hex(substr($4, 17, 8))] = $0 }
	/^drv 50 / { delete t[hex($4)] }
	/event=reload changed=vlan/ { on = 1 }
	/bridge connections rebuilt/ {
		if (mode == "last")
			last = dump()
		else if (on) {
			printf "%s", dump()
			exit
		}
	}
	END { if (mode == "last") printf "%s", last }' "$1"
}
rules_in_place() {   # the bridge rules after the rebuild a reload made
	rules_table "$1" inplace
}
rules_last() {       # the bridge rules after the last rebuild of a run
	rules_table "$1" last
}

# ------------------------------------------------ 1. VLAN, in place vs fresh
#
# gpon file per ISP as drv-test.sh gives them: ISP1 binds five PLOAM Alloc-IDs.
for isp in isp1 isp2; do
	case $isp in
	isp1) vid0=11 ;;
	*)    vid0=10 ;;
	esac
	for variant in tag transparent; do
		case $variant in
		tag)         mode=1; vid=20; pri=3; keys=VLAN_MANU_TAG_VID,VLAN_MANU_TAG_PRI
			     [ "$vid0" = 20 ] && vid=21 ;;
		transparent) mode=0; vid=$vid0; pri=0; keys=VLAN_MANU_MODE ;;
		esac
		label="$isp -> $variant"

		# In place: the old settings, the session, then the change.
		clean_state
		store 1 "$vid0" 0
		log=/tmp/rl-inplace.log
		start_omcid "$log" -g /tmp/rl-gpon-$isp
		inject "$isp"
		settle "$log" 1
		rules_last "$log" > /tmp/rl-rules-before.txt
		mib_before=$(mibdump)
		conn_before=$($Q cli/build/omcli conn 2>&1)
		store "$mode" "$vid" "$pri"
		old_id=$(st id)
		kill -HUP "$pid"
		if ! wait_done "$old_id" 15; then
			bad "$label: the reload did not finish"
			cat "$STATUS" 2>/dev/null
		fi
		mib_after=$(mibdump)
		conn_after=$($Q cli/build/omcli conn 2>&1)
		rules_in_place "$log" > /tmp/rl-rules-inplace.txt
		alive=$(kill -0 "$pid" 2>/dev/null && echo yes || echo no)
		starts=$(grep -c 'event=start ' "$log")
		stop_omcid

		check_grep "$label: reload logged as a rebuild" \
			"event=reload changed=vlan action=rebuild keys=$keys\$" "$log"
		check_grep "$label: reload logged as done" \
			"event=reload_done changed=vlan action=rebuild result=ok" "$log"
		check "$label: the process is the same one, never restarted" "yes:1" "$alive:$starts"
		check "$label: the status file says done, ok, vlan" "done ok vlan rebuild" \
			"$(st state) $(st result) $(st changed) $(st action)"
		check "$label: the MIB is untouched by the reload" "$mib_before" "$mib_after"
		if [ -s /tmp/rl-rules-inplace.txt ]; then ok "$label: the driver holds bridge rules after the reload ($(wc -l < /tmp/rl-rules-inplace.txt))"
		else bad "$label: the driver holds no bridge rules after the reload"; fi
		if cmp -s /tmp/rl-rules-before.txt /tmp/rl-rules-inplace.txt; then
			bad "$label: the rules did not change with the setting"
		else ok "$label: the rules differ from the ones before the reload"; fi

		# Fresh: the new settings from the first frame.
		clean_state
		store "$mode" "$vid" "$pri"
		flog=/tmp/rl-fresh.log
		start_omcid "$flog" -g /tmp/rl-gpon-$isp
		inject "$isp"
		settle "$flog" 1
		rules_last "$flog" > /tmp/rl-rules-fresh.txt
		conn_fresh=$($Q cli/build/omcli conn 2>&1)
		stop_omcid

		if cmp -s /tmp/rl-rules-inplace.txt /tmp/rl-rules-fresh.txt; then
			ok "$label: the rebuilt rules are byte for byte a fresh daemon's"
		else
			bad "$label: rebuilt rules differ from a fresh daemon's"
			diff /tmp/rl-rules-inplace.txt /tmp/rl-rules-fresh.txt | head -20
		fi
		check "$label: the connection dump equals a fresh daemon's" "$conn_fresh" "$conn_after"
		if [ "$conn_before" = "$conn_after" ] && [ "$variant" = tag ]; then
			bad "$label: the connection dump did not change with the VID"
		fi
	done
done

# ------------------------------------------------ unchanged, and an old store
clean_state
store 1 11 0
log=/tmp/rl-none.log
start_omcid "$log" -g /tmp/rl-gpon-isp1
inject isp1
settle "$log" 1
: > "$INITLOG"
drv_before=$(grep -c '^drv ' "$log")
kill -HUP "$pid"
wait_count "$log" 'event=reload_done' 1 10 || bad "unchanged: no reload_done"
drv_after=$(grep -c '^drv ' "$log")
check_grep "unchanged: logged as changed=none" "event=reload changed=none action=none\$" "$log"
check "unchanged: no driver call" "$drv_before" "$drv_after"
check "unchanged: no driver verb" "0" "$(wc -c < "$INITLOG" | tr -d ' ')"
check "unchanged: status done none" "done none ok" "$(st state) $(st changed) $(st result)"
stop_omcid

# ------------------------------------------------ VLAN_EAPOL_UNTAGGED, latched
# The key is held with the VLAN keys: an edit of odi.conf changes nothing
# until the reload, even when the OLT makes omcid rebuild before it (here the
# session sent again), and the reload then sees the change and rebuilds.
clean_state
store 1 10 0
log=/tmp/rl-eapol.log
start_omcid "$log" -g /tmp/rl-gpon-isp2
inject isp2
settle "$log" 1
rules_last "$log" > /tmp/rl-eapol-off.txt
printf 'VLAN_EAPOL_UNTAGGED=1\n' > "$ODI"
inject isp2
settled "$log"
rules_last "$log" > /tmp/rl-eapol-edited.txt
if cmp -s /tmp/rl-eapol-off.txt /tmp/rl-eapol-edited.txt; then
	ok "EAPOL key set, no reload: a rebuild by the OLT keeps the rules without it"
else
	bad "EAPOL key set, no reload: a rebuild by the OLT changed the rules"
	diff /tmp/rl-eapol-off.txt /tmp/rl-eapol-edited.txt | head -10
fi
old_id=$(st id)
kill -HUP "$pid"
wait_done "$old_id" 15 || bad "EAPOL key set: the reload did not finish"
check_grep "EAPOL key set: the reload sees it" \
	"event=reload changed=vlan action=rebuild keys=VLAN_EAPOL_UNTAGGED\$" "$log"
rules_in_place "$log" > /tmp/rl-eapol-on.txt
check "EAPOL key set: the reload adds the three EAPOL rules" \
	"$(( $(wc -l < /tmp/rl-eapol-off.txt) + 3 ))" "$(wc -l < /tmp/rl-eapol-on.txt | tr -d ' ')"
printf 'VLAN_EAPOL_UNTAGGED=0\n' > "$ODI"
inject isp2
settled "$log"
rules_last "$log" > /tmp/rl-eapol-edited.txt
if cmp -s /tmp/rl-eapol-on.txt /tmp/rl-eapol-edited.txt; then
	ok "EAPOL key cleared, no reload: a rebuild by the OLT keeps the EAPOL rules"
else
	bad "EAPOL key cleared, no reload: a rebuild by the OLT changed the rules"
	diff /tmp/rl-eapol-on.txt /tmp/rl-eapol-edited.txt | head -10
fi
old_id=$(st id)
done_n=$(grep -c 'event=reload_done' "$log")
kill -HUP "$pid"
wait_done "$old_id" 15 || bad "EAPOL key cleared: the reload did not finish"
# The status file can read done a few milliseconds before the rebuild of the
# reload is logged; the rules are read once its end line is there.
wait_count "$log" 'event=reload_done' $((done_n + 1)) 15 || bad "EAPOL key cleared: no end line of the reload"
check "EAPOL key cleared: the reload sees it" \
	"event=reload changed=vlan action=rebuild keys=VLAN_EAPOL_UNTAGGED" \
	"$(grep 'event=reload ' "$log" | tail -n 1)"
rules_last "$log" > /tmp/rl-eapol-back.txt
if cmp -s /tmp/rl-eapol-off.txt /tmp/rl-eapol-back.txt; then
	ok "EAPOL key cleared: the rules are the ones without it, byte for byte"
else
	bad "EAPOL key cleared: the rules differ from the ones without it"
	diff /tmp/rl-eapol-off.txt /tmp/rl-eapol-back.txt | head -10
fi
stop_omcid
rm -f "$ODI"

# ------------------------------------------------ OMCI_MCAST_VID, latched
# A multicast GEM no TP type 6 port points to (the ISP2 session without that
# port): the key is held with the VLAN keys, an edit changes nothing until the
# reload, and the reload rebuilds in place (no re-registration), adding the
# rule, then taking it out again when the key is cleared.
clean_state
store 1 10 0
log=/tmp/rl-mcv.log
start_omcid "$log" -g /tmp/rl-gpon-isp2
grep -v '^#' "$FIX/omci-session-isp2.txt" | awk 'substr($0, 9, 8) == "002f0ffe" { next } { print }' > /tmp/rl-mcv-session.txt
$Q cli/build/omcli --inject-file /tmp/rl-mcv-session.txt > /tmp/rl-inject.txt 2>&1
settle "$log" 1
mcv_n() { grep -c '\] 281/8ffe gem 4094 rule mcast-vid vid 2104 ' "$log" | tr -d ' '; }
check "MCAST_VID: no key, no rule" "0" "$(mcv_n)"
printf 'OMCI_MCAST_VID=2104\n' > "$ODI"
$Q cli/build/omcli --inject-file /tmp/rl-mcv-session.txt > /tmp/rl-inject.txt 2>&1
settled "$log"
check "MCAST_VID set, no reload: a rebuild by the OLT builds no rule" "0" "$(mcv_n)"
got=$($Q cli/build/omcli vlan 2>&1)
check "MCAST_VID set, no reload: omcli vlan shows the stored VID" \
	"mcast vid   2104 (OMCI_MCAST_VID: an unbridged multicast GEM, that VID only)" \
	"$(printf '%s\n' "$got" | grep '^mcast vid')"
check "MCAST_VID set, no reload: omcli vlan names the key not applied" \
	"not applied OMCI_MCAST_VID (apply.sh omci)" "$(printf '%s\n' "$got" | grep '^not applied')"
old_id=$(st id)
kill -HUP "$pid"
wait_done "$old_id" 15 || bad "MCAST_VID set: the reload did not finish"
check_grep "MCAST_VID set: the reload sees it and rebuilds in place" \
	"event=reload changed=vlan action=rebuild keys=OMCI_MCAST_VID\$" "$log"
check "MCAST_VID set: the reload builds the rule" "1" "$(mcv_n)"
check "MCAST_VID set: omcli vlan has nothing left to apply" "" \
	"$($Q cli/build/omcli vlan 2>&1 | grep '^not applied')"
printf 'OMCI_MCAST_VID=\n' > "$ODI"
old_id=$(st id)
done_n=$(grep -c 'event=reload_done' "$log")
kill -HUP "$pid"
wait_done "$old_id" 15 || bad "MCAST_VID cleared: the reload did not finish"
wait_count "$log" 'event=reload_done' $((done_n + 1)) 15 || bad "MCAST_VID cleared: no end line of the reload"
check "MCAST_VID cleared: the reload sees it" \
	"event=reload changed=vlan action=rebuild keys=OMCI_MCAST_VID" \
	"$(grep 'event=reload ' "$log" | tail -n 1)"
# Empty to an invalid value: the VID stays 0, but the reload must still see the
# edit and rebuild, since the rebuild is what says the value is ignored.
printf 'OMCI_MCAST_VID=abc\n' > "$ODI"
old_id=$(st id)
done_n=$(grep -c 'event=reload_done' "$log")
kill -HUP "$pid"
wait_done "$old_id" 15 || bad "MCAST_VID invalid: the reload did not finish"
wait_count "$log" 'event=reload_done' $((done_n + 1)) 15 || bad "MCAST_VID invalid: no end line of the reload"
check "MCAST_VID empty to invalid: the reload sees it" \
	"event=reload changed=vlan action=rebuild keys=OMCI_MCAST_VID" \
	"$(grep 'event=reload ' "$log" | tail -n 1)"
check "MCAST_VID invalid: said once that it is ignored" "1" \
	"$(grep -c 'OMCI_MCAST_VID is not a VID 2 to 4094, ignored' "$log" | tr -d ' ')"
check "MCAST_VID invalid: no rule" "1" "$(mcv_n)"
check "MCAST_VID invalid: omcli vlan says it is ignored" \
	"mcast vid   OMCI_MCAST_VID is not a VID 2 to 4094, ignored" \
	"$($Q cli/build/omcli vlan 2>&1 | grep '^mcast vid')"
# The bounds as omcli vlan reads the stored key, with no reload: 2 and 4094 are
# VIDs, 1 and 4095 are not.
for v in 2 4094; do
	printf 'OMCI_MCAST_VID=%s\n' "$v" > "$ODI"
	check "OMCI_MCAST_VID=$v: omcli vlan takes it" \
		"mcast vid   $v (OMCI_MCAST_VID: an unbridged multicast GEM, that VID only)" \
		"$($Q cli/build/omcli vlan 2>&1 | grep '^mcast vid')"
done
# Leading zeros read as the other numeric keys read them.
for pair in 0210:210 02104:2104; do
	v=${pair%%:*}
	printf 'OMCI_MCAST_VID=%s\n' "$v" > "$ODI"
	check "OMCI_MCAST_VID=$v: omcli vlan takes it, leading zeros dropped" \
		"mcast vid   ${pair##*:} (OMCI_MCAST_VID: an unbridged multicast GEM, that VID only)" \
		"$($Q cli/build/omcli vlan 2>&1 | grep '^mcast vid')"
done
for v in 1 4095; do
	printf 'OMCI_MCAST_VID=%s\n' "$v" > "$ODI"
	check "OMCI_MCAST_VID=$v: omcli vlan says it is ignored" \
		"mcast vid   OMCI_MCAST_VID is not a VID 2 to 4094, ignored" \
		"$($Q cli/build/omcli vlan 2>&1 | grep '^mcast vid')"
done
printf 'OMCI_MCAST_VID=abc\n' > "$ODI"
# A VID a unicast rule owns (the manual tag, VID 10): not applied, said once;
# then the manual tag and the key move to 11 in one edit: said again, for 11.
owned_n() { grep -c "OMCI_MCAST_VID $1 is a VLAN of a unicast rule of the line, not applied" "$log" | tr -d ' '; }
printf 'OMCI_MCAST_VID=10\n' > "$ODI"
old_id=$(st id)
done_n=$(grep -c 'event=reload_done' "$log")
kill -HUP "$pid"
wait_done "$old_id" 15 || bad "MCAST_VID 10: the reload did not finish"
wait_count "$log" 'event=reload_done' $((done_n + 1)) 15 || bad "MCAST_VID 10: no end line of the reload"
check "MCAST_VID on the manual VID 10: said once that it is not applied" "1" "$(owned_n 10)"
check "MCAST_VID on the manual VID 10: no rule" "1" "$(mcv_n)"
store 1 11 0
printf 'OMCI_MCAST_VID=11\n' > "$ODI"
old_id=$(st id)
done_n=$(grep -c 'event=reload_done' "$log")
kill -HUP "$pid"
wait_done "$old_id" 15 || bad "MCAST_VID 11: the reload did not finish"
wait_count "$log" 'event=reload_done' $((done_n + 1)) 15 || bad "MCAST_VID 11: no end line of the reload"
check "MCAST_VID moved with the manual VID to 11: said for 11 too" "1" "$(owned_n 11)"
check "and not again for 10" "1" "$(owned_n 10)"
stop_omcid
rm -f "$ODI"

# ------------------------------------------------ 2. identity: re-register
clean_state
store 1 11 0 "$(val GPON_PLOAM_PASSWD 3132333435)
"
hs_sn ODIT00000001
gpon /tmp/rl-gpon-isp1 5 "5 282 794 1050 1306 538"
log=/tmp/rl-ident.log
start_omcid "$log" -g /tmp/rl-gpon-isp1
inject isp1
settle "$log" 1
mib_before=$(mibdump)
conn_before=$($Q cli/build/omcli conn 2>&1)
: > "$INITLOG"
old_id=$(st id)

# The new serial number, and the ONU never sees O5 until the test says so.
hs_sn ODIT00000002
gpon /tmp/rl-gpon-isp1 1 "0"
kill -HUP "$pid"
wait_count "$INITLOG" gpondeact 1 5 || bad "identity: no gpondeact"
# Elapsed time on purpose: the daemon holds the ONU down for a second after
# gpondeact, and nothing else may be written meanwhile.
sleep 1
check "identity: still held down a second in (only gpondeact so far)" "gpondeact" \
	"$(tr '\n' ' ' < "$INITLOG" | sed 's/ $//')"
check "identity: running, MIB cleared, no services" "running 0" "$(st state) $(st services)"
served=$($Q cli/build/omcli state 2>&1 | wc -l | tr -d ' ')
[ "$served" -gt 0 ] && ok "identity: the loop still answers the CLI during the hold" \
	|| bad "identity: the CLI got no answer during the hold"
wait_count "$INITLOG" gponact 1 8 || bad "identity: no gponact"
check "identity: the verbs, in rcS order" "gpondeact gponsn ODIT00000002 gponpw 3132333435 gponact" \
	"$(tr '\n' ' ' < "$INITLOG" | sed 's/ $//')"
check_grep "identity: the MIB reset is logged" "event=mib_reset side=local" "$log"
check "identity: activated, not yet done" "running activated" "$(st state) $(st result)"

# The OLT: O5 and the session again.
gpon /tmp/rl-gpon-isp1 5 "5 282 794 1050 1306 538"
inject isp1
if wait_done "$old_id" 20; then ok "identity: finished once O5 and the services were back"
else bad "identity: never finished"; cat "$STATUS"; fi
check "identity: result ok" "done ok identity reregister" \
	"$(st state) $(st result) $(st changed) $(st action)"
[ -n "$(st o5_ms)" ] && ok "identity: the time to O5 is reported ($(st o5_ms) ms)" || bad "identity: no o5_ms"
[ "$(st services)" -gt 0 ] && ok "identity: services are back ($(st services))" || bad "identity: no services"
check_grep "identity: logged" "event=reload changed=identity action=reregister keys=GPON_SN\$" "$log"
check_grep "identity: done logged" "event=reload_done changed=identity action=reregister result=ok" "$log"
check "identity: the process was never restarted" "1" "$(grep -c 'event=start ' "$log")"
kill -0 "$pid" 2>/dev/null && ok "identity: the process is still the same one" || bad "identity: the process died"
check "identity: the serial number was read from the kernel again" "2" \
	"$(grep -c 'serial number: from the kernel' "$log")"
sync_send "$log"
check "identity: the MIB is what the session builds" "$mib_before" "$(mibdump)"
check "identity: the connections are what the session builds" "$conn_before" "$($Q cli/build/omcli conn 2>&1)"
stop_omcid

# ------------------------------------------------ no serial number
# A store with GPON_SN empty (config-reseed.sh recreated it, or the owner
# emptied the key): the re-registration takes the ONU down and leaves it
# there, as rcS does at boot, rather than activating it on the serial the
# driver starts with.
clean_state
store 1 11 0
gpon /tmp/rl-gpon-isp1 1 "0"
log=/tmp/rl-nosn.log
start_omcid "$log" -g /tmp/rl-gpon-isp1 -j 4
old_id=$(st id)
hs_sn ""
kill -HUP "$pid"
if wait_done "$old_id" 20; then
	check "no serial: result no_serial" "done no_serial identity" "$(st state) $(st result) $(st changed)"
else bad "no serial: never finished"; fi
check "no serial: deactivated, and no gponsn or gponact" "gpondeact" \
	"$(tr '\n' ' ' < "$INITLOG" | sed 's/ $//')"
check_grep "no serial: logged" "event=reload_done changed=identity action=reregister result=no_serial" "$log"
# The ONU is left deactivated, as after a failed gponact: the next reload
# re-registers, a VLAN change alone too, and says why (retry=1). A rebuild
# in place would report the ONU as still in O5.
: > "$INITLOG"
old_id=$(st id)
store 1 12 0
kill -HUP "$pid"
if wait_done "$old_id" 20; then
	check "no serial, then a VLAN change: re-registers, and says it is a retry" \
		"done no_serial reregister 1" "$(st state) $(st result) $(st action) $(st retry)"
else bad "no serial, then a VLAN change: never finished"; fi
check "no serial, then a VLAN change: deactivated again, still no gponact" "gpondeact" \
	"$(tr '\n' ' ' < "$INITLOG" | sed 's/ $//')"
stop_omcid

# The same with the key gone from both files instead of emptied: an absent
# key reads as -1, not 0, and must stop the activation all the same.
clean_state
store 1 11 0
gpon /tmp/rl-gpon-isp1 1 "0"
log=/tmp/rl-nosn-absent.log
start_omcid "$log" -g /tmp/rl-gpon-isp1 -j 4
old_id=$(st id)
rm -f "$HS"
kill -HUP "$pid"
if wait_done "$old_id" 20; then
	check "no serial key: result no_serial" "done no_serial identity" "$(st state) $(st result) $(st changed)"
else bad "no serial key: never finished"; fi
check "no serial key: deactivated, and no gponsn or gponact" "gpondeact" \
	"$(tr '\n' ' ' < "$INITLOG" | sed 's/ $//')"
stop_omcid

# A store that opens but cannot be read (a directory here, EIO on a
# flash) is not a store without a serial number: nothing changes, and the
# ONU stays on the line, where reading it as absent took it off.
clean_state
store 1 11 0
gpon /tmp/rl-gpon-isp1 5 "0"
log=/tmp/rl-unreadable.log
start_omcid "$log" -g /tmp/rl-gpon-isp1 -j 4
old_id=$(st id)
rm -f "$HS"
mkdir "$HS"
kill -HUP "$pid"
if wait_done "$old_id" 20; then
	check "unreadable store: result unreadable, nothing changed" "done unreadable none" \
		"$(st state) $(st result) $(st changed)"
else bad "unreadable store: never finished"; fi
check "unreadable store: no driver verb" "0" "$(wc -c < "$INITLOG" | tr -d ' ')"
rmdir "$HS"
hs_sn ODIT00000001
old_id=$(st id)
kill -HUP "$pid"
wait_done "$old_id" 20 || bad "unreadable store: the reload after it did not finish"
check "unreadable store: readable again, nothing to do" "done ok none" \
	"$(st state) $(st result) $(st changed)"
stop_omcid

# ------------------------------------------------ the failure paths
# -j 4: give up on O5 after four seconds instead of 150.
clean_state
store 1 11 0 "$(val LOID_OLD user1)
$(val LOID user1)
"
gpon /tmp/rl-gpon-isp1 1 "0"
log=/tmp/rl-fail.log
start_omcid "$log" -g /tmp/rl-gpon-isp1 -j 4
old_id=$(st id)
store 1 11 0 "$(val LOID_OLD user2)
$(val LOID user2)
"
kill -HUP "$pid"
if wait_done "$old_id" 20; then
	check "O5 never reached: result timeout" "done timeout" "$(st state) $(st result)"
else bad "O5 never reached: never gave up"; fi
check_grep "O5 never reached: logged" "event=reload_done changed=identity action=reregister result=timeout" "$log"
check "O5 never reached: no gponsn (serial unchanged)" "gpondeact gponact" \
	"$(tr '\n' ' ' < "$INITLOG" | sed 's/ $//')"

# O5 without services, and a burst of SIGHUPs during the wait: exactly one
# more reload follows, and it finds nothing to do.
gpon /tmp/rl-gpon-isp1 5 "0"
old_id=$(st id)
store 1 11 0 "$(val LOID_OLD user3)
$(val LOID user3)
"
before=$(grep -c 'event=reload ' "$log")
kill -HUP "$pid"
wait_count "$INITLOG" gponact 2 10 || bad "no second gponact"
kill -HUP "$pid"; kill -HUP "$pid"; kill -HUP "$pid"
# The coalesced reload finishes within milliseconds of this one and takes the
# status file, so the outcome is read from the log line.
wait_count "$log" 'event=reload_done .*result=no_services' 1 20 || bad "O5 without services: never gave up"
check_grep "O5 without services: result no_services" \
	"event=reload_done changed=identity action=reregister result=no_services" "$log"
wait_count "$log" 'event=reload changed=none' 1 10 || bad "the coalesced SIGHUPs led to no reload"
# Elapsed time on purpose: the check is that no further reload follows.
sleep 1
after=$(grep -c 'event=reload ' "$log")
check "three SIGHUPs during a reload: one reload on top of the running one" "2" "$((after - before))"
stop_omcid

# A verb that fails: the daemon goes back to what it was running with.
clean_state
store 1 11 0 "$(val LOID_OLD user1)
$(val LOID user1)
"
gpon /tmp/rl-gpon-isp1 5 "5 282 794 1050 1306 538"
log=/tmp/rl-verbfail.log
start_omcid "$log" -g /tmp/rl-gpon-isp1 -i /nonexistent/odi_init
inject isp1
settle "$log" 1
mib_before=$(mibdump)
old_id=$(st id)
store 1 11 0 "$(val LOID_OLD user2)
$(val LOID user2)
"
# An EAPOL edit with it: the failed re-registration puts the old value back
# with the rest, so the retry still names it.
printf 'VLAN_EAPOL_UNTAGGED=1\n' > "$ODI"
kill -HUP "$pid"
wait_done "$old_id" 10 || bad "verb failure: no outcome"
check "verb failure: result failed" "done failed" "$(st state) $(st result)"
check_grep "verb failure: the step is logged" "event=reload_step verb=gpondeact rc=2" "$log"
check "verb failure: the MIB was not touched" "$mib_before" "$(mibdump)"
old_id=$(st id)
kill -HUP "$pid"
wait_done "$old_id" 10 || bad "verb failure: no outcome on the retry"
check "verb failure: the next SIGHUP still sees the change and tries again" "identity failed" \
	"$(st changed) $(st result)"
check "verb failure: and still names the EAPOL key" \
	"event=reload changed=identity action=reregister keys=LOID,VLAN_EAPOL_UNTAGGED" \
	"$(grep 'event=reload ' "$log" | tail -n 1)"
stop_omcid

# A PLOAM password the driver would refuse (eleven to nineteen characters):
# not sent, and the ONU comes back on the old one, which is not ok.
clean_state
store 1 11 0
gpon /tmp/rl-gpon-isp1 5 "5 282 794 1050 1306 538"
log=/tmp/rl-pw.log
start_omcid "$log" -g /tmp/rl-gpon-isp1
inject isp1
settle "$log" 1
: > "$INITLOG"
old_id=$(st id)
store 1 11 0 "$(val GPON_PLOAM_PASSWD 0123456789abcde)
"
kill -HUP "$pid"
wait_count "$INITLOG" gponact 1 8 || bad "bad password: no gponact"
inject isp1
wait_done "$old_id" 20 || bad "bad password: never finished"
check "bad password: result pw_not_applied" "done pw_not_applied identity" "$(st state) $(st result) $(st changed)"
check "bad password: not sent to the driver" "gpondeact gponact" \
	"$(tr '\n' ' ' < "$INITLOG" | sed 's/ $//')"
check_grep "bad password: the step is logged as refused" "event=reload_step verb=gponpw rc=22" "$log"
n=$(grep -c '0123456789abcde' "$log")
check "bad password: the value is not logged" "0" "$n"
# Applied again with nothing changed: still not ok, and no second
# re-registration for the same refused value.
: > "$INITLOG"
old_id=$(st id)
kill -HUP "$pid"
wait_done "$old_id" 10 || bad "bad password, again: no outcome"
check "bad password, again: still pw_not_applied, nothing re-registered" "done pw_not_applied identity none" \
	"$(st state) $(st result) $(st changed) $(st action)"
check "bad password, again: no driver verb" "0" "$(wc -c < "$INITLOG" | tr -d ' ')"
# Fixed in the store: re-registers, sends it, and ends ok.
old_id=$(st id)
store 1 11 0 "$(val GPON_PLOAM_PASSWD 0123456789)
"
kill -HUP "$pid"
wait_count "$INITLOG" gponact 1 8 || bad "fixed password: no gponact"
inject isp1
wait_done "$old_id" 20 || bad "fixed password: never finished"
check "fixed password: result ok" "done ok identity" "$(st state) $(st result) $(st changed)"
check "fixed password: sent" "gpondeact gponpw 0123456789 gponact" \
	"$(tr '\n' ' ' < "$INITLOG" | sed 's/ $//')"
stop_omcid

# An activation that fails: the ONU is left deactivated, so the next apply
# re-registers even with nothing changed, rather than reporting ok.
clean_state
store 1 11 0
gpon /tmp/rl-gpon-isp1 5 "5 282 794 1050 1306 538"
log=/tmp/rl-act.log
start_omcid "$log" -g /tmp/rl-gpon-isp1
inject isp1
settle "$log" 1
: > "$INITLOG"
old_id=$(st id)
store 1 11 0 "$(val LOID_OLD actfail1)
$(val LOID actfail1)
"
kill -HUP "$pid"
# The deactivate goes through; then the driver file is gone, so gponact
# fails (open without O_CREAT).
wait_count "$INITLOG" gpondeact 1 8 || bad "failed activation: no gpondeact"
rm -f "$INITLOG"
wait_done "$old_id" 20 || bad "failed activation: never finished"
check "failed activation: result failed" "done failed" "$(st state) $(st result)"
check "failed activation: an identity change, no retry" "" "$(st retry)"
check_grep "failed activation: the step is logged" "event=reload_step verb=gponact rc=2" "$log"
: > "$INITLOG"
old_id=$(st id)
kill -HUP "$pid"
wait_count "$INITLOG" gponact 1 8 || bad "failed activation, again: no gponact"
inject isp1
wait_done "$old_id" 20 || bad "failed activation, again: never finished"
check "failed activation, again: re-registers and ends ok" "done ok identity reregister" \
	"$(st state) $(st result) $(st changed) $(st action)"
check "failed activation, again: the status says it is a retry" "1" "$(st retry)"
check "failed activation, again: deactivate and activate" "gpondeact gponact" \
	"$(tr '\n' ' ' < "$INITLOG" | sed 's/ $//')"
old_id=$(st id)
kill -HUP "$pid"
wait_done "$old_id" 10 || bad "failed activation, then: no outcome"
check "failed activation, then: nothing changed is ok again" "done ok none none" \
	"$(st state) $(st result) $(st changed) $(st action)"
check "failed activation, then: no retry any more" "" "$(st retry)"
stop_omcid

# A VLAN change after a failed activation re-registers too: the line is
# down, and a rebuild in place would leave it down with nothing said.
clean_state
store 1 11 0
gpon /tmp/rl-gpon-isp1 5 "5 282 794 1050 1306 538"
log=/tmp/rl-act2.log
start_omcid "$log" -g /tmp/rl-gpon-isp1
inject isp1
settle "$log" 1
: > "$INITLOG"
old_id=$(st id)
store 1 11 0 "$(val LOID_OLD actfail2)
$(val LOID actfail2)
"
kill -HUP "$pid"
wait_count "$INITLOG" gpondeact 1 8 || bad "failed activation, VLAN: no gpondeact"
rm -f "$INITLOG"
wait_done "$old_id" 20 || bad "failed activation, VLAN: never finished"
check "failed activation, VLAN: the first one failed" "done failed" "$(st state) $(st result)"
: > "$INITLOG"
old_id=$(st id)
store 1 12 0 "$(val LOID_OLD actfail2)
$(val LOID actfail2)
"
kill -HUP "$pid"
wait_count "$INITLOG" gponact 1 8 || bad "failed activation, VLAN: no gponact"
inject isp1
wait_done "$old_id" 20 || bad "failed activation, VLAN: never finished again"
check "failed activation, then a VLAN change: re-registers, not a rebuild in place" \
	"done ok reregister 1" "$(st state) $(st result) $(st action) $(st retry)"
check "failed activation, then a VLAN change: deactivate and activate" "gpondeact gponact" \
	"$(tr '\n' ' ' < "$INITLOG" | sed 's/ $//')"
stop_omcid

# A retry that brings a new serial number or password is an identity change
# like any other: omci-live defers it, as it does with the line up, rather
# than re-registering with values no one confirmed.
clean_state
store 1 11 0
gpon /tmp/rl-gpon-isp1 5 "5 282 794 1050 1306 538"
log=/tmp/rl-act3.log
start_omcid "$log" -g /tmp/rl-gpon-isp1
inject isp1
settle "$log" 1
: > "$INITLOG"
old_id=$(st id)
store 1 11 0 "$(val LOID_OLD actfail3)
$(val LOID actfail3)
"
kill -HUP "$pid"
wait_count "$INITLOG" gpondeact 1 8 || bad "failed activation, new LOID: no gpondeact"
rm -f "$INITLOG"
wait_done "$old_id" 20 || bad "failed activation, new LOID: never finished"
check "failed activation, new LOID: the first one failed" "done failed" "$(st state) $(st result)"
: > "$INITLOG"
store 1 11 0 "$(val LOID_OLD actfail4)
$(val LOID actfail4)
"
echo "live $pid" > "$CONFIRM"
old_id=$(st id)
kill -HUP "$pid"
wait_done "$old_id" 15 || bad "failed activation, new LOID by omci-live: never finished"
check "failed activation, then a new LOID by omci-live: deferred, no driver verb" \
	"done deferred 0" "$(st state) $(st result) $(wc -c < "$INITLOG" | tr -d ' ')"
stop_omcid

# ------------------------------------------------ 3. which key, which class
# A dry-run daemon (no -a, no driver): every reload is decided and logged,
# and a re-registration completes at once, so a long list of edits is quick.
clean_state
store 1 11 0
log=/tmp/rl-keys.log
: > "$log"
$Q respond/build/omcid -d -c "$CAPS" -g /tmp/rl-gpon-isp1 > "$log" 2>&1 &
pid=$!
wait_count "$log" 'answering as' 1 30 || bad "$log: omcid did not come up"
nrel=0
# reload_is <label> <changed> <keys>: SIGHUP, then the line that came of it.
reload_is() {
	nrel=$((nrel + 1))
	kill -HUP "$pid"
	wait_count "$log" 'event=reload_done' "$nrel" 10 || { bad "$1: no reload"; tail -n 6 "$log"; return; }
	line=$(grep 'event=reload ' "$log" | sed -n "${nrel}p")
	if [ -n "${3:-}" ]; then
		check "$1" "event=reload changed=$2 action=$4 keys=$3" "$line"
	else
		check "$1" "event=reload changed=$2 action=$4" "$line"
	fi
}
reload_is "same store"                         none ""                    none
store 1 11 ""
reload_is "VLAN_MANU_TAG_PRI removed (absent reads as 0, but the tag stops applying)" vlan VLAN_MANU_TAG_PRI rebuild
store 1 11 0
reload_is "VLAN_MANU_TAG_PRI back, still 0" vlan VLAN_MANU_TAG_PRI     rebuild
store 1 11 5
reload_is "VLAN_MANU_TAG_PRI"                  vlan VLAN_MANU_TAG_PRI     rebuild
store 1 12 5
reload_is "VLAN_MANU_TAG_VID"                  vlan VLAN_MANU_TAG_VID     rebuild
# Bit 1 of OMCI_CUSTOM_MCAST changes the multicast rule (309 attribute 16
# forced to strip): a rebuild. Its other bits select stock plugins omcid does
# not act on.
store 1 12 5 "$(val OMCI_CUSTOM_MCAST 1)
"
reload_is "OMCI_CUSTOM_MCAST bit 1"            vlan OMCI_CUSTOM_MCAST     rebuild
store 1 12 5 "$(val OMCI_CUSTOM_MCAST 3)
"
reload_is "OMCI_CUSTOM_MCAST 1 to 3, bit 1 kept: not a change" none ""   none
# The views read the store and leave what omcid runs with alone: an edit
# shown by them is not applied, they say so, and the reload still sees it.
store 1 13 5 "$(val OMCI_CUSTOM_MCAST 3)
"
got=$($Q cli/build/omcli vlan 2>&1)
check "omcli vlan: shows the stored VID" "vlan vid    13" "$(printf '%s\n' "$got" | grep '^vlan vid')"
check "omcli vlan: names the key not applied" "not applied VLAN_MANU_TAG_VID (apply.sh omci)" \
	"$(printf '%s\n' "$got" | grep '^not applied')"
check "omcli vlan: the OLT still sees the running VID" "ManualTagVid 000c" \
	"$($Q cli/build/omcli mib get all 2>&1 | awk '/^65535 /{on=1; next} /^[0-9]+ /{on=0} on && $1 == "ManualTagVid" {print $1, $2}')"
reload_is "VLAN_MANU_TAG_VID after omcli vlan"  vlan VLAN_MANU_TAG_VID     rebuild
check "omcli vlan: nothing left to apply after the reload" "" \
	"$($Q cli/build/omcli vlan 2>&1 | grep '^not applied')"
store 1 12 5 "$(val OMCI_CUSTOM_MCAST 3)
"
reload_is "VLAN_MANU_TAG_VID back"             vlan VLAN_MANU_TAG_VID     rebuild
hs_sn ODIT00000002
got=$($Q cli/build/omcli ident 2>&1)
check "omcli ident: shows the stored serial" "serial      ODIT00000002" "$(printf '%s\n' "$got" | grep '^serial')"
check "omcli ident: names the key not applied" "not applied GPON_SN (apply.sh omci)" \
	"$(printf '%s\n' "$got" | grep '^not applied')"
check "omcli ident: still not applied when asked again" "not applied GPON_SN (apply.sh omci)" \
	"$($Q cli/build/omcli ident 2>&1 | grep '^not applied')"
reload_is "GPON_SN after omcli ident"           identity GPON_SN          reregister
hs_sn ODIT00000001
reload_is "GPON_SN back"                        identity GPON_SN          reregister
store 1 12 5
reload_is "OMCI_CUSTOM_MCAST removed"          vlan OMCI_CUSTOM_MCAST     rebuild
# The stock FwdOp override changes the rules of the ports it names: a rebuild.
store 1 12 5 "$(val RTK_DEVINFO_SPECVER 0x1102:0x00)
"
reload_is "RTK_DEVINFO_SPECVER"                vlan RTK_DEVINFO_SPECVER   rebuild
store 1 12 5 "$(val RTK_DEVINFO_SPECVER 0x1102:0x02)
"
reload_is "RTK_DEVINFO_SPECVER, another code"  vlan RTK_DEVINFO_SPECVER   rebuild
store 1 12 5
reload_is "RTK_DEVINFO_SPECVER removed"        vlan RTK_DEVINFO_SPECVER   rebuild
# VLAN_EAPOL_UNTAGGED, an odi-only key in odi.conf, changes the rules of the
# manual tag: a rebuild, and 0 for absent is not a change.
store 1 12 5
printf 'VLAN_EAPOL_UNTAGGED=1\n' > "$ODI"
reload_is "VLAN_EAPOL_UNTAGGED 1"              vlan VLAN_EAPOL_UNTAGGED   rebuild
printf 'VLAN_EAPOL_UNTAGGED=0\n' > "$ODI"
reload_is "VLAN_EAPOL_UNTAGGED 0"              vlan VLAN_EAPOL_UNTAGGED   rebuild
rm -f "$ODI"
reload_is "VLAN_EAPOL_UNTAGGED absent, still off: not a change" none ""   none
store 0 12 5
reload_is "VLAN_MANU_MODE 0, transparent"      vlan VLAN_MANU_MODE        rebuild
store 0 12 5 "$(val VLAN_CFG_TYPE 2)
"
# A second VLAN_CFG_TYPE line is ignored: the first one wins, as elsewhere.
reload_is "a duplicate key is not a change"    none ""                    none
store 1 12 5 "$(val OMCI_SW_VER1 V1.2.3)
"
reload_is "VLAN_MANU_MODE back, and an SW version while the switch is off" vlan VLAN_MANU_MODE rebuild
: > "$SW"
reload_is "the identity switch turned on"      identity "omci-identity.on" reregister
store 1 12 5 "$(val OMCI_SW_VER1 V1.2.4)
"
reload_is "OMCI_SW_VER1"                       identity OMCI_SW_VER1      reregister
store 1 12 5 "$(val OMCI_SW_VER1 V1.2.4)
$(val OMCI_SW_VER2 V2.0)
"
reload_is "OMCI_SW_VER2"                       identity OMCI_SW_VER2      reregister
store 1 12 5 "$(val OMCI_SW_VER1 V1.2.4)
$(val OMCI_SW_VER2 V2.0)
$(val OMCC_VER 160)
"
reload_is "OMCC_VER"                           identity OMCC_VER          reregister
store 1 12 5 "$(val OMCI_SW_VER1 V1.2.4)
$(val OMCI_SW_VER2 V2.0)
$(val OMCC_VER 160)
$(val OMCI_VENDOR_PRODUCT_CODE 4242)
"
reload_is "OMCI_VENDOR_PRODUCT_CODE"           identity OMCI_VENDOR_PRODUCT_CODE reregister
X="$(val OMCI_SW_VER1 V1.2.4)
$(val OMCI_SW_VER2 V2.0)
$(val OMCC_VER 160)
$(val OMCI_VENDOR_PRODUCT_CODE 4242)
"
store 1 12 5 "$X$(val GPON_ONU_MODEL MODEL-X)
"
reload_is "GPON_ONU_MODEL"                     identity GPON_ONU_MODEL    reregister
X="$X$(val GPON_ONU_MODEL MODEL-X)
"
printf 'ONU_HW_VERSION=HW-2\n' > "$ODI"
reload_is "ONU_HW_VERSION"                     identity ONU_HW_VERSION    reregister
printf 'ONU_HW_VERSION=HW-2\nONU_VENDOR_ID=HWTC\n' > "$ODI"
reload_is "ONU_VENDOR_ID"                      identity ONU_VENDOR_ID     reregister
printf 'ONU_HW_VERSION=HW-2\n' > "$ODI"
reload_is "ONU_VENDOR_ID removed"              identity ONU_VENDOR_ID     reregister
printf 'ONU_HW_VERSION=HW-2\nOMCI_UNKNOWN_ME_OK=1\n' > "$ODI"
reload_is "OMCI_UNKNOWN_ME_OK"                 identity OMCI_UNKNOWN_ME_OK reregister
printf 'ONU_HW_VERSION=HW-2\nOMCI_UNKNOWN_ME_OK=1\nOMCI_FIXED_ME=200:0102\n' > "$ODI"
reload_is "OMCI_FIXED_ME"                     identity OMCI_FIXED_ME reregister
printf 'ONU_HW_VERSION=HW-2\nOMCI_UNKNOWN_ME_OK=1\nOMCI_FIXED_ME=200:0102\nOMCI_PRIVATE_ME=0\n' > "$ODI"
reload_is "OMCI_PRIVATE_ME"                   identity OMCI_PRIVATE_ME reregister
printf 'ONU_HW_VERSION=HW-2\nOMCI_UNKNOWN_ME_OK=1\nOMCI_FIXED_ME=200:0102\nOMCI_PRIVATE_ME=0\nOLT_SW_DOWNLOAD=reject\nOMCI_ACCEPT_REBOOT=1\nSYSLOG_SERVER=10.0.0.1\n' > "$ODI"
reload_is "OLT_SW_DOWNLOAD, OMCI_ACCEPT_REBOOT and other odi keys are not a reload" none ""   none
# OMCI_POTS_PORTS: 0 is what an absent key reads as, so writing it is no
# change; 2 is, and so is a value out of range, which reads as 0 again. The
# classes the ONU accepts change with it, so it re-registers.
ODIX='ONU_HW_VERSION=HW-2\nOMCI_UNKNOWN_ME_OK=1\nOMCI_FIXED_ME=200:0102\nOMCI_PRIVATE_ME=0\nOLT_SW_DOWNLOAD=reject\nOMCI_ACCEPT_REBOOT=1\nSYSLOG_SERVER=10.0.0.1\n'
# shellcheck disable=SC2059  # ODIX is the format on purpose: its \n are the lines
printf "${ODIX}OMCI_POTS_PORTS=0\n" > "$ODI"
reload_is "OMCI_POTS_PORTS=0 is the same as absent" none ""                none
# shellcheck disable=SC2059
printf "${ODIX}OMCI_POTS_PORTS=2\n" > "$ODI"
reload_is "OMCI_POTS_PORTS"                    identity OMCI_POTS_PORTS   reregister
# shellcheck disable=SC2059
printf "${ODIX}OMCI_POTS_PORTS=3\n" > "$ODI"
reload_is "OMCI_POTS_PORTS out of range reads as 0, a change back" identity OMCI_POTS_PORTS reregister
# OMCI_POTS_SLOT_ID moves the phone ports, which the OLT has to see again;
# with no ports it changes nothing.
# shellcheck disable=SC2059
printf "${ODIX}OMCI_POTS_SLOT_ID=9\n" > "$ODI"
reload_is "OMCI_POTS_SLOT_ID with no ports is not a change" none ""      none
# shellcheck disable=SC2059
printf "${ODIX}OMCI_POTS_SLOT_ID=9\nOMCI_POTS_PORTS=1\n" > "$ODI"
reload_is "OMCI_POTS_PORTS on, in slot 9"      identity OMCI_POTS_PORTS   reregister
# shellcheck disable=SC2059
printf "${ODIX}OMCI_POTS_SLOT_ID=11\nOMCI_POTS_PORTS=1\n" > "$ODI"
reload_is "OMCI_POTS_SLOT_ID"                  identity OMCI_POTS_SLOT_ID reregister
# shellcheck disable=SC2059
printf "${ODIX}OMCI_POTS_SLOT_ID=11\nOMCI_POTS_PORTS=2\n" > "$ODI"
reload_is "OMCI_POTS_PORTS from 1 to 2"        identity OMCI_POTS_PORTS   reregister
# shellcheck disable=SC2059
printf "${ODIX}OMCI_POTS_PORTS=0\n" > "$ODI"
reload_is "OMCI_POTS_PORTS off, the slot key gone with it" identity OMCI_POTS_PORTS reregister
X="$X$(val OMCI_VEIP_SLOT_ID 14)
"
store 1 12 5 "$X"
reload_is "OMCI_VEIP_SLOT_ID"                  identity OMCI_VEIP_SLOT_ID reregister
X="$X$(val OMCI_CUSTOM_ME 65792)
"
store 1 12 5 "$X"
reload_is "OMCI_CUSTOM_ME bit 256 puts the VEIP in the slot" identity OMCI_VEIP_SLOT_ID reregister
store 1 12 5 "$X$(val GPON_PLOAM_PASSWD 3132333435)
"
reload_is "GPON_PLOAM_PASSWD"                  identity GPON_PLOAM_PASSWD reregister
store 1 12 5 "$X$(val GPON_PLOAM_PASSWD 3132333435)
$(val LOID_OLD u1)
$(val LOID u1)
"
reload_is "LOID"                               identity LOID              reregister
store 1 12 5 "$X$(val GPON_PLOAM_PASSWD 3132333435)
$(val LOID_OLD u1)
$(val LOID u1)
$(val LOID_PASSWD p1)
$(val LOID_PASSWD_OLD p1)
"
reload_is "LOID_PASSWD"                        identity LOID_PASSWD       reregister
hs_sn ODIT00000009
reload_is "GPON_SN"                            identity GPON_SN           reregister
hs_sn ODIT00000009
store 1 13 5 "$X$(val GPON_PLOAM_PASSWD 3132333436)
$(val LOID_OLD u1)
$(val LOID u1)
$(val LOID_PASSWD p1)
$(val LOID_PASSWD_OLD p1)
"
reload_is "an identity and a VLAN key together" identity "GPON_PLOAM_PASSWD,VLAN_MANU_TAG_VID" reregister
rm -f "$SW"
store 1 13 5 "$X$(val GPON_PLOAM_PASSWD 3132333436)
$(val LOID_OLD u1)
$(val LOID u1)
$(val LOID_PASSWD p1)
$(val LOID_PASSWD_OLD p1)
"
reload_is "the identity switch turned off"     identity "omci-identity.on" reregister
store 1 13 5 "$(val OMCI_VEIP_SLOT_ID 14)
$(val OMCI_CUSTOM_ME 65792)
$(val OMCI_SW_VER1 V9)
$(val GPON_PLOAM_PASSWD 3132333436)
$(val LOID_OLD u1)
$(val LOID u1)
$(val LOID_PASSWD p1)
$(val LOID_PASSWD_OLD p1)
"
reload_is "a report key while the switch is off is not a reload" none "" none
kill -0 "$pid" 2>/dev/null && ok "dry run: still the same process after $nrel reloads" || bad "dry run: died"
check "dry run: never restarted" "1" "$(grep -c 'event=start ' "$log")"
check "dry run: no driver verb was written" "0" "$(wc -c < "$INITLOG" | tr -d ' ')"
stop_omcid

# ------------------------------------------------ 2b. record and guard
#
# deact N: the kernel has counted N Deactivate_ONU-ID for our ONU-ID; the
# line goes into the gpon file as it stands. -j 4 as for the failure paths.
deact() {
	DEACT=$1
	{ grep -v '^deact_directed ' /tmp/rl-gpon-isp1; printf 'deact_directed %s\n' "$1"; } > /tmp/rl-gpon-isp1.new
	mv /tmp/rl-gpon-isp1.new /tmp/rl-gpon-isp1
}
rr_line() { sed -n "${1}p" "$REREG" 2>/dev/null | cut -d' ' -f2-; }
rr_state() { $Q cli/build/omcli state 2>&1 | sed -n 's/^reregister : //p'; }
# change <serial>: a new serial in the store, the signal, the outcome.
change() {
	hs_sn "$1"
	old_id=$(st id)
	kill -HUP "$pid"
	wait_done "$old_id" 15 || bad "$1: the reload did not finish"
}

clean_state
deact 2
store 1 11 0 "$(val LOID_OLD user1)
$(val LOID user1)
"
hs_sn ODIT00000001
gpon /tmp/rl-gpon-isp1 5 "0"
log=/tmp/rl-rereg.log
start_omcid "$log" -g /tmp/rl-gpon-isp1 -j 4
check "record: none at the start" "0 recorded  refused in a row 0" \
	"$(rr_state | sed 's/  accepted.*//')"

# 1. Refused: the OLT deactivates the ONU three times before O5. One or two
# do not end the wait (an OLT may need a few windows); the third does.
gpon /tmp/rl-gpon-isp1 3 "0"
hs_sn ODIT00000002
old_id=$(st id)
kill -HUP "$pid"
wait_count "$INITLOG" gponact 1 8 || bad "refused: no gponact"
deact 4
sleep 1.5
check "refused: two deactivations are not yet a refusal" "running" "$(st state)"
deact 5
if wait_done "$old_id" 3; then ok "refused: the third ends the wait before the deadline"
else bad "refused: the wait did not end"; fi
check "refused: result and count" "refused 3 1" "$(st result) $(st refusals) $(st streak)"
check_grep "refused: logged" "event=reload_done changed=identity action=reregister result=refused .*refusals=3" "$log"
check "refused: recorded" "c refused 3 GPON_SN" "$(rr_line 1)"

# 2. Timeout: no O5, no deactivation (an unknown serial is never ranged).
change ODIT00000003
check "timeout: result, two in a row" "timeout 0 2" "$(st result) $(st refusals) $(st streak)"
check "timeout: recorded" "c timeout 0 GPON_SN" "$(rr_line 2)"
check "timeout: the hold file for flash" "streak 2" "$(cat "$HOLDF" 2>/dev/null)"

# 3. Held: the third change in a row, unconfirmed. Nothing reaches the
# driver and nothing is recorded.
: > "$INITLOG"
change ODIT00000004
check "held: result" "done held identity held" "$(st state) $(st result) $(st changed) $(st action)"
check "held: no driver verb" "0" "$(wc -c < "$INITLOG" | tr -d ' ')"
check "held: not recorded" "2" "$(wc -l < "$REREG" | tr -d ' ')"
check_grep "held: logged" "event=reload changed=identity action=held keys=GPON_SN" "$log"
case $(rr_state) in
*"refused in a row 2"*"held: apply.sh omci --confirm; ends by itself 24 h after the last refusal"*) ok "held: omcli state says so" ;;
*) bad "held: omcli state says '$(rr_state)'" ;;
esac
# A further reload is held again: the daemon kept the identity it ran.
change ODIT00000004
check "held: still held on the next signal" "held" "$(st result)"

# 4. Confirmed: the change goes through. O7 now, the OLT disabled it.
gpon /tmp/rl-gpon-isp1 7 "0"
echo "confirm $pid" > "$CONFIRM"
change ODIT00000004
check "confirmed: re-registered, O7 is a refusal at once" "refused 0 3" "$(st result) $(st refusals) $(st streak)"
[ ! -e "$CONFIRM" ] && ok "confirmed: the confirmation is used up" || bad "confirmed: the file is still there"

# 5. A revert is recorded and skipped by the count; accepted resets it.
gpon /tmp/rl-gpon-isp1 5 "0"
echo "revert $pid" > "$CONFIRM"
change ODIT00000001
check "revert: recorded as one" "r no_services 0 GPON_SN" "$(rr_line 4)"
check "revert: the count is unchanged" "3" "$(st streak)"
stop_omcid

# 6. The record survives a restart; an accepted change ends the run.
start_omcid "$log" -g /tmp/rl-gpon-isp1 -j 4
check "restart: the record is read back" "4 recorded  refused in a row 3" \
	"$(rr_state | sed 's/  accepted.*//')"
check "restart: the hold file is written again" "streak 3" "$(cat "$HOLDF" 2>/dev/null)"
echo "confirm $pid" > "$CONFIRM"
change ODIT00000005
check "accepted: the run of refusals ends" "no_services 0" "$(st result) $(st streak)"
check "accepted: five lines" "5" "$(wc -l < "$REREG" | tr -d ' ')"
[ ! -e "$HOLDF" ] && ok "accepted: the hold file is gone" || bad "accepted: the hold file is still there"
# A confirmation left for a reload that does not need one is taken anyway.
echo "confirm $pid" > "$CONFIRM"
change ODIT00000005
[ ! -e "$CONFIRM" ] && ok "unused confirmation: taken by the reload" || bad "unused confirmation: left behind"

# A live reload (apply.sh omci-live, what the web UI sends after a VLAN
# save) changes nothing that re-registers the ONU: a serial number saved
# earlier is not applied with it, nor anything else, and nothing is
# recorded. The next plain reload applies it.
: > "$INITLOG"
echo "live $pid" > "$CONFIRM"
change ODIT00000006
check "live: deferred" "done deferred identity deferred" "$(st state) $(st result) $(st changed) $(st action)"
check "live: no driver verb" "0" "$(wc -c < "$INITLOG" | tr -d ' ')"
check "live: not recorded" "5" "$(wc -l < "$REREG" | tr -d ' ')"
check_grep "live: logged" "event=reload changed=identity action=deferred keys=GPON_SN" "$log"
[ ! -e "$CONFIRM" ] && ok "live: the request is used up" || bad "live: the file is still there"
# Only the words apply.sh writes confirm anything. An empty file (what a
# reader finds between the open by echo and its write) or a cut one defers
# like omci-live, rather than applying the serial number as --confirm would.
for m in "" "conf"; do
	printf '%s' "$m" > "$CONFIRM"
	change ODIT00000006
	check "marker '$m': deferred, not confirmed" "deferred 0" \
		"$(st result) $(wc -c < "$INITLOG" | tr -d ' ')"
done
old_id=$(st id)
kill -HUP "$pid"
wait_done "$old_id" 15 || bad "live: the plain reload after it did not finish"
check "live: a plain reload then applies the serial number" "gpondeact gponsn ODIT00000006 gponact" \
	"$(tr '\n' ' ' < "$INITLOG" | sed 's/ $//')"
stop_omcid

# 7. The wait for O5 does not run while the fibre is dark (issue 591). The
# fake status file carries the last_los_ms line the kernel adds; omcid reads
# it every second of the wait. Every phase is timed against the 1 s poll with
# at least 3 s to spare, since a loaded runner stretches sleeps: 7a runs with
# -j 5 (wait 5 s, cap 20 s), the rest with -j 10 (wait 10 s, cap 40 s).
# begin <serial>: the change and the signal, no waiting for the end.
begin() {
	hs_sn "$1"
	old_id=$(st id)
	n=$(grep -c gponact "$INITLOG")
	kill -HUP "$pid"
	wait_count "$INITLOG" gponact $((n + 1)) 8 || bad "$1: no gponact"
}
clean_state
deact 0
hs_sn ODIT00000001
LOS="100 0"
gpon /tmp/rl-gpon-isp1 5 "0"
log=/tmp/rl-nolight.log
start_omcid "$log" -g /tmp/rl-gpon-isp1 -j 5
# 7a. Dark until the cap (20 s): no_light, twice, no streak and no hold (an
# unextended wait ends at 5 s).
LOS="100 1"
gpon /tmp/rl-gpon-isp1 1 "0"
t0=$(date +%s)
begin ODIT0000000A
wait_done "$old_id" 60 || bad "no_light: the wait never ended"
t1=$(date +%s)
check "no_light: dark until the cap" "no_light 0 0" "$(st result) $(st refusals) $(st streak)"
[ $((t1 - t0)) -ge 12 ] && ok "no_light: the wait ran to the cap, not the 5 s deadline" || bad "no_light: ended after $((t1 - t0)) s"
check_grep "no_light: logged" "event=reload_done changed=identity action=reregister result=no_light " "$log"
check "no_light: recorded" "c no_light 0 GPON_SN" "$(rr_line 1)"
begin ODIT0000000B
wait_done "$old_id" 60 || bad "no_light: the second wait never ended"
check "no_light: twice, still no streak" "no_light 0" "$(st result) $(st streak)"
[ ! -e "$HOLDF" ] && ok "no_light: no hold file" || bad "no_light: a hold file was written"
stop_omcid
start_omcid "$log" -g /tmp/rl-gpon-isp1 -j 10
# 7b. The shape of the report: dark for 14 s (the plain wait is 10), light
# comes back, the ONU ranges to O5, the OLT deactivates it (O2), it ranges
# again 4 s after the light, all inside the extended wait (about 24 s):
# accepted (no services are built in this fixture). An unextended wait ends
# at 10 s, in the dark.
LOS="100 1"
gpon /tmp/rl-gpon-isp1 1 "0"
begin ODIT0000000C
sleep 14
LOS="100 0"
gpon /tmp/rl-gpon-isp1 5 "0"
sleep 2
gpon /tmp/rl-gpon-isp1 2 "0"
sleep 2
gpon /tmp/rl-gpon-isp1 5 "0"
wait_done "$old_id" 60 || bad "dark then O5: the wait never ended"
check "dark, then O5 after a Deactivate, inside the extended wait: accepted" "no_services 0" "$(st result) $(st streak)"
# 7c. The same, but the OLT never lets it back to O5: a timeout, a refusal.
# The unextended wait gives no_light at 10 s.
LOS="100 1"
gpon /tmp/rl-gpon-isp1 1 "0"
begin ODIT0000000D
sleep 14
LOS="100 0"
gpon /tmp/rl-gpon-isp1 3 "0"
wait_done "$old_id" 60 || bad "dark then no O5: the wait never ended"
check "dark, light back, never O5 inside the extended wait: timeout" "timeout 1" "$(st result) $(st streak)"
# 7d. A LOS line that is not there (an older kernel): the wait is as it was.
LOS=
gpon /tmp/rl-gpon-isp1 1 "0"
begin ODIT0000000E
wait_done "$old_id" 60 || bad "no LOS line: the wait never ended"
check "no LOS line: a plain timeout at the deadline" "timeout 2" "$(st result) $(st streak)"
stop_omcid

# 8. A line with no clock ends after REREG_BOOTS boots. The two lines are
# old-format (no boots field, time 0). The boot marker on tmpfs tells a new
# boot from a respawn; removing it stands for a reboot.
clean_state
deact 0
hs_sn ODIT00000001
gpon /tmp/rl-gpon-isp1 5 "0"
printf '0 c refused 3 GPON_SN\n0 c timeout 0 GPON_SN\n' > "$REREG"
log=/tmp/rl-boots.log
start_omcid "$log" -g /tmp/rl-gpon-isp1 -j 4
check "boots: boot 1, the old lines still count" "2 recorded  refused in a row 2" \
	"$(rr_state | sed 's/  accepted.*//')"
check "boots: boot 1, the hold file is written" "streak 2" "$(cat "$HOLDF" 2>/dev/null)"
check "boots: boot 1, each line says one boot" "0 c refused 3 GPON_SN 1 0 c timeout 0 GPON_SN 1" \
	"$(tr '\n' ' ' < "$REREG" | sed 's/ $//')"
stop_omcid
start_omcid "$log" -g /tmp/rl-gpon-isp1 -j 4
check "boots: a respawn is the same boot" "0 c refused 3 GPON_SN 1 0 c timeout 0 GPON_SN 1" \
	"$(tr '\n' ' ' < "$REREG" | sed 's/ $//')"
check "boots: a respawn, still held" "2 recorded  refused in a row 2" \
	"$(rr_state | sed 's/  accepted.*//')"
stop_omcid
rm -f /var/run/omcid-reregister.boot
start_omcid "$log" -g /tmp/rl-gpon-isp1 -j 4
check "boots: boot 2, the lines no longer count" "2 recorded  refused in a row 0" \
	"$(rr_state | sed 's/  accepted.*//')"
[ ! -e "$HOLDF" ] && ok "boots: boot 2, the hold file is gone" || bad "boots: boot 2, the hold file is still there"
check "boots: the lines settle at 2 boots" "0 c refused 3 GPON_SN 2 0 c timeout 0 GPON_SN 2" \
	"$(tr '\n' ' ' < "$REREG" | sed 's/ $//')"
change ODIT00000011
check "boots: a change is not held, and is recorded" "no_services 3" "$(st result) $(wc -l < "$REREG" | tr -d ' ')"
stop_omcid
rm -f /var/run/omcid-reregister.boot
start_omcid "$log" -g /tmp/rl-gpon-isp1 -j 4
check "boots: a settled line stays at 2 boots" "0 c refused 3 GPON_SN 2" "$(sed -n 1p "$REREG")"
stop_omcid

# ------------------------------------------------ 2c. the identity trial file
clean_state
deact 0
store 1 11 0 "$(val LOID_OLD user1)
$(val LOID user1)
"
hs_sn ODIT00000001
gpon /tmp/rl-gpon-isp1 5 "0"
log=/tmp/rl-trial.log
start_omcid "$log" -g /tmp/rl-gpon-isp1 -j 2
: > "$INITLOG"
printf 'GPON_SN=ODIT0000ABCD\nLOID=trialuser\n' > "$TRIALF"
old_id=$(st id)
kill -HUP "$pid"
wait_done "$old_id" 15 || bad "trial file: the reload did not finish"
check "trial file: its serial goes to the driver" "gpondeact gponsn ODIT0000ABCD gponact" \
	"$(tr '\n' ' ' < "$INITLOG" | sed 's/ $//')"
check "trial file: the keys it changes" "GPON_SN,LOID" "$(st keys)"
: > "$INITLOG"
rm -f "$TRIALF"
old_id=$(st id)
kill -HUP "$pid"
wait_done "$old_id" 15 || bad "trial file gone: the reload did not finish"
check "trial file gone: back to the stored serial" "gpondeact gponsn ODIT00000001 gponact" \
	"$(tr '\n' ' ' < "$INITLOG" | sed 's/ $//')"
stop_omcid

# ------------------------------------------------ 2c2. a confirmation for another omcid
# apply.sh names the omcid it signals. A confirmation left for an omcid that
# died before its reload names another pid: it confirms nothing here and
# defers like omci-live, rather than re-registering for the changed serial
# number as a confirmed reload would.
clean_state
store 1 11 0
gpon /tmp/rl-gpon-isp1 5 "0"
log=/tmp/rl-oldconfirm.log
start_omcid "$log" -g /tmp/rl-gpon-isp1
: > "$INITLOG"
hs_sn ODIT00000009
echo "confirm $((pid + 1))" > "$CONFIRM"
old_id=$(st id)
kill -HUP "$pid"
wait_done "$old_id" 15 || bad "other pid: the reload did not finish"
check "other pid: deferred, not confirmed" "deferred 0" \
	"$(st result) $(wc -c < "$INITLOG" | tr -d ' ')"
check "other pid: the file is taken away" "absent" \
	"$([ -e "$CONFIRM" ] && echo present || echo absent)"
stop_omcid

# ------------------------------------------------ 2c3. a respawn
# What the ONU runs is the baseline of a reload, not what the store held when
# this process started. A change saved and not applied, or saved while omcid
# was down, is still there for the next apply after a respawn that resumes:
# apply.sh omci said "changed=none, ok" and applied nothing.
resume_session() {   # resume_session <log> <vid>: omcid up on <vid>, a session, then killed
	clean_state
	store 1 "$2" 0
	gpon /tmp/rl-gpon-isp1 5 "5 282 794 1050 1306 538"
	start_omcid "$1" -g /tmp/rl-gpon-isp1
	inject isp1
	settle "$1" 1
	kill -9 "$pid" 2>/dev/null
	wait "$pid" 2>/dev/null
}
resume_omcid() {     # resume_omcid <log> [state]: a respawn, -s <state> standing for the PON state
	start_omcid "$1" -g /tmp/rl-gpon-isp1 -s "${2:-5}"
}

# A VLAN key saved while omcid was down.
resume_session /tmp/rl-rs-a.log 11
store 1 20 3
log=/tmp/rl-rs-b.log
resume_omcid "$log"
check_grep "respawn: resumed from the snapshot" "snapshot loaded" "$log"
old_id=$(st id)
kill -HUP "$pid"
wait_done "$old_id" 15 || bad "respawn, VLAN: the reload did not finish"
check "respawn: a VLAN key saved while omcid was down is applied" "vlan rebuild ok" \
	"$(st changed) $(st action) $(st result)"
stop_omcid

# An identity key saved while omcid was down.
resume_session /tmp/rl-rs-c.log 11
hs_sn ODIT00000009
log=/tmp/rl-rs-d.log
resume_omcid "$log"
check_grep "respawn: resumed again" "snapshot loaded" "$log"
: > "$INITLOG"
old_id=$(st id)
kill -HUP "$pid"
wait_count "$INITLOG" gponact 1 8 || bad "respawn, identity: no gponact"
check "respawn: a serial number saved while omcid was down is applied" \
	"gpondeact gponsn ODIT00000009 gponact" "$(tr '\n' ' ' < "$INITLOG" | sed 's/ $//')"
stop_omcid

# A change a reload deferred survives its own respawn, and a reload that
# changes nothing still changes nothing.
resume_session /tmp/rl-rs-e.log 11
log=/tmp/rl-rs-f.log
resume_omcid "$log"
hs_sn ODIT00000007
echo "confirm $pid 3" > "$CONFIRM"        # not a confirmation: apply.sh omci-live
old_id=$(st id)
kill -HUP "$pid"
wait_done "$old_id" 15 || bad "respawn, deferred: the reload did not finish"
check "respawn: the identity change is deferred first" "deferred" "$(st result)"
kill -9 "$pid" 2>/dev/null
wait "$pid" 2>/dev/null
log=/tmp/rl-rs-g.log
resume_omcid "$log"
: > "$INITLOG"
old_id=$(st id)
kill -HUP "$pid"
wait_count "$INITLOG" gponact 1 8 || bad "respawn, deferred: no gponact"
check "respawn: the deferred serial number is applied by the next plain apply" \
	"gpondeact gponsn ODIT00000007 gponact" "$(tr '\n' ' ' < "$INITLOG" | sed 's/ $//')"
stop_omcid

# A respawn that does not resume registers afresh and the reprovision applies
# the store: nothing is left to apply.
resume_session /tmp/rl-rs-h.log 11
store 1 20 3
log=/tmp/rl-rs-i.log
resume_omcid "$log" 0
check_grep "respawn: not resumed" "falling back to re-registration" "$log"
old_id=$(st id)
kill -HUP "$pid"
wait_done "$old_id" 15 || bad "respawn, not resumed: the reload did not finish"
check "respawn: without a resume the store is what runs" "none" "$(st changed)"
stop_omcid

# ------------------------------------------------ 2d. a status that cannot be written
# The temp file a directory, as good as a full /var: the reload still runs
# and logs, and the status of the run before is gone, not left standing.
clean_state
store 1 11 0
gpon /tmp/rl-gpon-isp1 5 "0"
log=/tmp/rl-nostatus.log
start_omcid "$log" -g /tmp/rl-gpon-isp1
store 1 20 0
old_id=$(st id)
kill -HUP "$pid"
wait_done "$old_id" 15 || bad "no status: the reload before did not finish"
mkdir "$STATUS.tmp"
store 1 21 0
kill -HUP "$pid"
wait_count "$log" 'event=reload_done' 2 15 || bad "no status: the reload did not finish"
check "no status: the reload ran and logged" "2" \
	"$(grep -c 'event=reload_done changed=vlan action=rebuild result=ok' "$log")"
check "no status: the status of the run before is gone" "absent" \
	"$([ -e "$STATUS" ] && echo present || echo absent)"
rmdir "$STATUS.tmp"
store 1 22 0
kill -HUP "$pid"
wait_done "" 15 || bad "no status: the reload after did not write one"
check "no status: once it can be written again, it is" "done ok" "$(st state) $(st result)"
# Neither written nor removed: a status file that cannot be replaced or
# unlinked (immutable, as good as a full /var that keeps the status of the
# run before standing). omcid tries the removal again, without another
# signal, and does not publish the status it could not write, since a run
# id appearing later would read as the answer to a later signal. Needs
# chattr and the right to use it; skipped otherwise.
rm -f "$STATUS"
printf 'id=%s.99\nstate=running\n' "$pid" > "$STATUS"
if chattr +i "$STATUS" 2>/dev/null; then
	n=$(grep -c 'event=reload_done' "$log")
	store 1 23 0
	kill -HUP "$pid"
	wait_count "$log" 'event=reload_done' $((n + 1)) 15 || bad "stuck status: the reload did not finish"
	check "stuck status: the old running stays while it cannot go" "running 99" \
		"$(st state) $(st id | sed 's/.*\.//')"
	chattr -i "$STATUS"
	i=0
	while [ -e "$STATUS" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
	check "stuck status: removed once it can be, with no new signal" "absent" \
		"$([ -e "$STATUS" ] && echo present || echo absent)"
else
	rm -f "$STATUS"
	echo "skip  stuck status: chattr +i not available here"
fi
stop_omcid

echo
[ "$fail" -eq 0 ] && echo "reload-test.sh: all checks passed" || echo "reload-test.sh: $fail check(s) failed"
suite_exit

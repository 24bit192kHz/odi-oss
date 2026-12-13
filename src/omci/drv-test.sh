#!/bin/sh
# SPDX-FileCopyrightText: 2026 Andre Ziviani
# SPDX-License-Identifier: GPL-2.0-or-later

# The driver-call golden: what omcid asks of the switch driver for a whole
# OLT session, per ISP, compared call for call.
#
# omcid-drvtrace (respond/Makefile) is omcid with every driver call logged as
# "drv <cmd> <len> <args hex>" and answered with success, so it runs with -a
# under qemu, where there is no netlink. The sessions in test/fixtures are the
# OLT side of one provisioning run of each ISP, rebuilt from omcid logs by
# tools/session-from-log.py; their headers say what was scrubbed. They are
# injected back to back from one omcli process, a sentinel Get after them
# says when omcid has handled the last one, and the run ends when the
# one-second rebuilds have run (the log says so) -- so it does not depend on
# how fast the host is, and does not wait out omcid's idle exit.
#
# The Alloc-IDs each OLT assigned by PLOAM come in through omcid -g, a file
# in the /proc/odi_gpon/status shape; the scenarios after the goldens swap them for
# other ones, none at all, and a list that changes while omcid runs.
#
# Any change to what omcid sends the driver shows up here, which is the point:
# a refactor of respond/drv.c or apply*.c must leave both goldens identical. A change
# that means to alter them regenerates them with UPDATE=1 and says why.
#
# Run from src/omci, inside the toolchain image (make test-omci-drv):
#   docker run --rm -v "$PWD/../..":/src -w /src/src/omci odi-diag-toolchain \
#          sh drv-test.sh
set -u
Q=qemu-mips-static
FIX=../../test/fixtures
fail=0
. ./testlib.sh

# The capability blob of a real stick, the same one qemu-test.sh uses.
CAPS=020000ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00000000000000010000000300000002ffffffff000000000000001000000040000000800000000800000000000000100000000f00000440

# The config store of each run holds only the manual VLAN keys of that ISP
# (test/fixtures/omci-store-isp*.xml): the connection builder tags the
# untagged handoff with that VID, as on the stick. Nothing else is in it, so
# nothing qemu-test.sh left in this container is read either.
mkdir -p /var/config
rm -f /var/config/lastgood_hs.xml

# The Alloc-IDs each OLT assigned by PLOAM, in the shape /proc/odi_gpon/status
# prints them (omcid -g reads this in its place). ISP1 assigns five and
# never sets a T-CONT over OMCI, so omcid binds 0x8000..0x8004 to them in
# assignment order; ISP2 sets T-CONT 0x8000 to 348 itself.
gpon() {   # gpon <file> <alloc_ids line value>
	printf 'state 5 (O5)\nonu_id 26\nsn 4f44495400000001\neqd multiframe 0 inframe 0\nploam ds_rx 0 us_tx 0\nalloc_ids %s\n' \
		"$2" > "$1"
}
get_frame() {   # get_frame <tci> <class> <inst> <mask>: one Get, as omcli --inject-file reads it
	printf '%s490a%s%s%s%060d00000028%08d\n' "$1" "$2" "$3" "$4" 0 0
}
gpon /tmp/gpon-isp1 "5 282 794 1050 1306 538"
gpon /tmp/gpon-isp2 "1 348"
# ISP3: six data GEMs on three T-CONTs, the Alloc-IDs by PLOAM, in the order
# the OLT assigns them (0x8000..0x8002 bound to them in turn).
gpon /tmp/gpon-isp3 "3 269 525 781"

# finish <log>: settled (testlib.sh: the session is handled and the rebuild
# after it has run, so every driver call is in the log), and the daemon, the
# omcid under test ($pid), stopped.
finish() {
	settled "$1"
	omcid_stop "$pid"
}

for isp in isp1 isp2 isp3; do
	log=/tmp/omcid-drv-$isp.log
	got=/tmp/omci-drv-$isp.txt
	want=$FIX/omci-drv-golden-$isp.txt
	cp "$FIX/omci-store-$isp.xml" /var/config/lastgood.xml

	: > "$log"
	$Q respond/build/omcid-drvtrace -a -w 6 -c "$CAPS" -g /tmp/gpon-$isp > "$log" 2>&1 &
	pid=$!
	omcid_up "$log"
	$Q cli/build/omcli --inject-file "$FIX/omci-session-$isp.txt" > /tmp/inject-$isp.txt 2>&1
	finish "$log"
	grep '^drv ' "$log" > "$got"

	frames=$(grep -c '^[0-9a-f]' "$FIX/omci-session-$isp.txt")
	if ! grep -q "injected $frames frames" /tmp/inject-$isp.txt; then
		echo "FAIL  $isp: omcli did not inject all $frames frames"
		cat /tmp/inject-$isp.txt
		fail=$((fail + 1))
		continue
	fi
	if [ "${UPDATE:-0}" = 1 ]; then
		cp "$got" "$want"
		echo "updated $want ($(wc -l < "$got") driver calls)"
		continue
	fi
	if cmp -s "$want" "$got"; then
		echo "ok    $isp: $(wc -l < "$got") driver calls identical ($frames frames)"
	else
		echo "FAIL  $isp: driver calls differ from $want"
		diff "$want" "$got" | head -40
		keep_log "$log" "drv-test-$isp.log"
		fail=$((fail + 1))
	fi
done

# The rebuilds wait for one quiet second of OMCI frames, not of all
# activity: a client polling omcid every 0.3 s (a metrics scrape does the
# same) must not hold the bridge connections back. The rebuild has to be in
# the log while the client is still polling.
if [ "${UPDATE:-0}" != 1 ]; then
	log=/tmp/omcid-drv-poll.log
	cp "$FIX/omci-store-isp1.xml" /var/config/lastgood.xml
	: > "$log"
	$Q respond/build/omcid-drvtrace -a -w 6 -c "$CAPS" -g /tmp/gpon-isp1 > "$log" 2>&1 &
	pid=$!
	omcid_up "$log"
	$Q cli/build/omcli --inject-file "$FIX/omci-session-isp1.txt" > /dev/null 2>&1
	# The 0.3 s is the point of this scenario, a client polling at that
	# rate; the loop ends as soon as the rebuild shows, or after 13 polls.
	i=0
	while [ "$i" -lt 13 ] && ! grep -q "bridge connections rebuilt" "$log"; do
		$Q cli/build/omcli state > /dev/null 2>&1
		sleep 0.3
		i=$((i + 1))
	done
	if grep -q "bridge connections rebuilt" "$log"; then
		echo "ok    isp1: bridge connections rebuilt while a client polls"
	else
		echo "FAIL  isp1: no bridge rebuild while a client polls every 0.3 s"
		fail=$((fail + 1))
	fi
	omcid_stop "$pid"
fi

# ------------------------------------------------ class 309 attribute 16
#
# The downstream multicast tag control as each line provisions it. The
# session fixtures keep the first 16 bytes of each message, so their profile
# Creates carry no attribute 16; ISP1's OLT sends 01 00 00 (strip the outer
# tag) and ISP2's 00 00 00 (pass), here as a Set after the session. Neither
# profile has an access control list row, so no multicast VLAN is named and
# the rules stay those of the VLAN keys (mcastvlan.h): the driver calls must
# be the goldens, call for call.

# tci_case <isp> <309 instance> <attribute 16 hex>
tci_case() {
	cp "$FIX/omci-store-$1.xml" /var/config/lastgood.xml
	log=/tmp/omcid-drv-tci-$1-$2.log
	: > "$log"
	$Q respond/build/omcid-drvtrace -a -w 6 -c "$CAPS" -g "/tmp/gpon-$1" > "$log" 2>&1 &
	pid=$!
	omcid_up "$log"
	{
		grep -v '^#' "$FIX/omci-session-$1.txt"
		printf '0f01480a0135%s0001%s%054d00000028%08d\n' "$2" "$3" 0 0
	} > /tmp/session-tci.txt
	$Q cli/build/omcli --inject-file /tmp/session-tci.txt > /dev/null 2>&1
	finish "$log"
	if grep '^drv ' "$log" | cmp -s "$FIX/omci-drv-golden-$1.txt" - &&
	   grep -q -- "^-> 0f01280a0135${2}00" "$log"; then
		echo "ok    $1: attribute 16 $3 on profile $2 leaves the driver calls as the golden"
	else
		echo "FAIL  $1: attribute 16 $3 on profile $2 changed the driver calls"
		grep '^drv ' "$log" | diff "$FIX/omci-drv-golden-$1.txt" - | head -20
		fail=$((fail + 1))
	fi
}
if [ "${UPDATE:-0}" != 1 ]; then
	tci_case isp1 0001 010000
	tci_case isp1 0002 010000
	tci_case isp2 8005 000000
fi

# ------------------------------------------------ phone ports (OMCI_POTS_PORTS)
#
# At 0 the key is off: every session's driver calls are the golden, call for
# call. At 2 the ONU tells the OLT of two phone ports, and still nothing of
# them reaches the driver: an OLT session with no voice in it programs the
# switch exactly as before.
if [ "${UPDATE:-0}" != 1 ]; then
	for run in "isp1 0" "isp2 0" "isp3 0" "isp1 2"; do
		set -- $run
		isp=$1
		log=/tmp/omcid-drv-pots-$isp-$2.log
		got=/tmp/omci-drv-pots-$isp-$2.txt
		cp "$FIX/omci-store-$isp.xml" /var/config/lastgood.xml
		printf 'OMCI_POTS_PORTS=%s\n' "$2" > /var/config/odi.conf
		$Q respond/build/omcid-drvtrace -a -w 6 -c "$CAPS" -g /tmp/gpon-$isp > "$log" 2>&1 &
		pid=$!
		omcid_up "$log"
		$Q cli/build/omcli --inject-file "$FIX/omci-session-$isp.txt" > /dev/null 2>&1
		finish "$log"
		grep '^drv ' "$log" > "$got"
		if cmp -s "$FIX/omci-drv-golden-$isp.txt" "$got"; then
			echo "ok    $isp with OMCI_POTS_PORTS=$2: the driver calls are the golden"
		else
			echo "FAIL  $isp with OMCI_POTS_PORTS=$2: driver calls differ from the golden"
			diff "$FIX/omci-drv-golden-$isp.txt" "$got" | head -20
			keep_log "$log" "drv-test-pots-$isp-$2.log"
			fail=$((fail + 1))
		fi
	done
	rm -f /var/config/odi.conf
fi

# ------------------------------------------------ the voice path (OMCI_POTS_PORTS)
#
# The ISP1 session, then a voice session (test/fixtures/omci-session-voice.txt,
# written by hand: no line provisions voice): IP host 1 in a bridge of its
# own with one GEM port that admits VID 200, and a class 171 instance on the
# IP host that tags its untagged frames with VLAN 200 priority 5; a SIP agent
# whose TCP/UDP pointer names IP host 1 is what makes it the voice one. With
# phone ports on, the voice IP host's bridge port is the host lane (switch
# port 0, the router's side), never the CPU port: the router sends and gets the voice
# tagged 200, and the voice rules match only frames tagged 200, so none of
# the data service's untagged frames is taken. The golden is the whole run,
# call for call. With the key off, the IP host gets no bridge rule at all,
# as before: the bridge connections are the ISP1 ones exactly.
voice_run() {   # voice_run <name> <key> <voice session file>
	log=/tmp/omcid-drv-voice-$1.log
	cp "$FIX/omci-store-isp1.xml" /var/config/lastgood.xml
	printf 'OMCI_POTS_PORTS=%s\n' "$2" > /var/config/odi.conf
	$Q respond/build/omcid-drvtrace -a -w 6 -c "$CAPS" -g /tmp/gpon-isp1 > "$log" 2>&1 &
	pid=$!
	omcid_up "$log"
	cat "$FIX/omci-session-isp1.txt" "$3" > /tmp/session-voice-$1.txt
	$Q cli/build/omcli --inject-file /tmp/session-voice-$1.txt > /tmp/inject-voice-$1.txt 2>&1
	finish "$log"
	rm -f /var/config/odi.conf
	grep '^drv ' "$log" > /tmp/omci-drv-voice-$1.txt
}
vchk() { if [ "$2" = "$3" ]; then echo "ok    $1"; else echo "FAIL  $1: '$2', want '$3'"; fail=$((fail + 1)); fi; }
# The uni_mask word of every cmd 51 (descriptor bytes 12-15), one per line.
unimasks() { sed -n 's/^drv 51 160 .\{24\}\(.\{8\}\).*/\1/p' "$1"; }

voice_run on 1 "$FIX/omci-session-voice.txt"
want=$FIX/omci-drv-golden-voice.txt
frames=$(cat "$FIX/omci-session-isp1.txt" "$FIX/omci-session-voice.txt" | grep -c '^[0-9a-f]')
if ! grep -q "injected $frames frames" /tmp/inject-voice-on.txt; then
	echo "FAIL  voice: omcli did not inject all $frames frames"
	fail=$((fail + 1))
elif [ "${UPDATE:-0}" = 1 ]; then
	cp /tmp/omci-drv-voice-on.txt "$want"
	echo "updated $want ($(wc -l < "$want") driver calls)"
elif cmp -s "$want" /tmp/omci-drv-voice-on.txt; then
	echo "ok    voice: $(wc -l < "$want") driver calls identical ($frames frames)"
else
	echo "FAIL  voice: driver calls differ from $want"
	diff "$want" /tmp/omci-drv-voice-on.txt | head -40
	keep_log "$log" drv-test-voice.log
	fail=$((fail + 1))
fi
if [ "${UPDATE:-0}" != 1 ]; then
	# The rules of IP host 0001 on GEM port 1600: the IP host's table made
	# a lane rule (upstream, then downstream), then the class 84 VID 200
	# filter, all three on the UNI alone (unimask 1).
	vchk "voice: the IP host's rules are on the host lane alone" \
	     "$(sed -n 's/.*\] bdgconn ingress 0001 gem 1600 dir \([0-9]\) serv [0-9]* us [0-9]* ds [0-9]* unimask \([0-9]*\) .*/dir \1 unimask \2/p' "$log" | tr '\n' ' ')" \
	     "dir 1 unimask 1 dir 2 unimask 1 dir 3 unimask 1 "
	vchk "voice: the lane rule matches C-VID 200, no untagged frame" \
	     "$(grep -c 'rule ext-vlan vid 200 pri -1$' "$log")" 1
	vchk "voice: no bridge rule names the CPU port (bit 3)" \
	     "$(unimasks /tmp/omci-drv-voice-on.txt | grep -c '[89a-f]$')" 0
	cp "$log" /tmp/omcid-drv-voice-on-kept.log
	# The class 171 rules of the IP host sort ahead of a row that names the
	# VID alone, so the manual rule keeps VLAN_MANU_TAG_PRI downstream
	# (the golden has its descriptor) and omcid says why, once.
	vchk "voice: the manual tag is stripped at its priority only, said once" \
	     "$(grep -c 'manual tag is stripped downstream only at VLAN_MANU_TAG_PRI beside the class 171 rules of an IP host' /tmp/omcid-drv-voice-on-kept.log)" 1

	# Off: the same sessions, and not one bridge rule more than ISP1 has.
	voice_run off 0 "$FIX/omci-session-voice.txt"
	vchk "voice, key off: the IP host gets no bridge rule" \
	     "$(grep -c 'bdgconn ingress 0001 ' "$log")" 0
	vchk "voice, key off: the bridge connections are the ISP1 ones, byte for byte" \
	     "$(grep '^drv 5[01] ' /tmp/omci-drv-voice-off.txt | cksum)" \
	     "$(grep '^drv 5[01] ' "$FIX/omci-drv-golden-isp1.txt" | cksum)"
	vchk "voice, key off: no IP host rules, so nothing is said about the manual tag" \
	     "$(grep -c 'manual tag is stripped downstream only' "$log")" 0
	# The voice rules come first in the service order (the classifier
	# priority, reverse MIB order), so the data rules move to other ids;
	# what they are does not change.
	data_rules() {
		grep -e '\] bdgconn ingress' -e '\] 47/[0-9a-f]* gem [0-9]* rule ' "$1" |
			grep -v ' gem 1600 ' | sed 's/ serv [0-9]*//' | sort
	}
	vchk "voice: the data service rules are the ones of the key off" \
	     "$(data_rules /tmp/omcid-drv-voice-on-kept.log | cksum)" "$(data_rules "$log" | cksum)"

	# No class 171 on the IP host: the class 84 filter alone, VID 200
	# tagged both ways.
	grep -v '^0c0[89a]' "$FIX/omci-session-voice.txt" > /tmp/voice-no171.txt
	voice_run no171 1 /tmp/voice-no171.txt
	vchk "voice, no class 171: the VID 200 filter alone, on the host lane" \
	     "$(sed -n 's/.*\] bdgconn ingress 0001 gem 1600 dir \([0-9]\) .* unimask \([0-9]*\) .*/dir \1 unimask \2/p' "$log" | tr '\n' ' ')" \
	     "dir 3 unimask 1 "

	# A GEM side that forwards everything (no class 84) and no class 171:
	# on the lane that rule would take the data service's untagged frames
	# (with ISP1's manual tag it is the add-tag rule), so the IP host gets
	# none, and says why.
	grep -v '^0c0[789a]' "$FIX/omci-session-voice.txt" > /tmp/voice-open.txt
	voice_run open 1 /tmp/voice-open.txt
	vchk "voice, no VLAN filter: nothing for the IP host on the lane" \
	     "$(grep -c 'bdgconn ingress 0001 ' "$log")" 0
	vchk "voice, no VLAN filter: the log says why" \
	     "$(grep -c 'rule manual-add: not for IP host 0001, on the host lane' "$log")" 1
	vchk "voice, no VLAN filter: no rule names the CPU port" \
	     "$(unimasks /tmp/omci-drv-voice-open.txt | grep -c '[89a-f]$')" 0

	# A second IP host, for management, on its own VLAN (300) with a
	# TCP/UDP config data no SIP agent names: it is not the voice one, so
	# it keeps the stock mapping and gets no rule, and VLAN 300 is in no
	# cmd 51 at all. The voice IP host's rules are unchanged beside it.
	cat "$FIX/omci-session-voice.txt" "$FIX/omci-session-voice-mgmt.txt" > /tmp/voice-mgmt.txt
	voice_run mgmt 1 /tmp/voice-mgmt.txt
	vchk "voice + management IP host: the management one gets no rule" \
	     "$(grep -c 'bdgconn ingress 0002 ' "$log")" 0
	vchk "voice + management IP host: VLAN 300 is in no bridge rule" \
	     "$(grep '^drv 51 ' /tmp/omci-drv-voice-mgmt.txt | grep -c '0000012c')" 0
	vchk "voice + management IP host: the voice rules are as before" \
	     "$(sed -n 's/.*\] bdgconn ingress 0001 gem 1600 dir \([0-9]\) .* unimask \([0-9]*\) .*/dir \1 unimask \2/p' "$log" | tr '\n' ' ')" \
	     "dir 1 unimask 1 dir 2 unimask 1 dir 3 unimask 1 "
	vchk "voice + management IP host: no rule names the CPU port" \
	     "$(unimasks /tmp/omci-drv-voice-mgmt.txt | grep -c '[89a-f]$')" 0

	# The SIP agent after the bridge connections are built: until it
	# names IP host 1, that IP host is no voice one and gets nothing; its
	# Create and the Set of its TCP/UDP pointer bring a rebuild that puts
	# the voice on the lane.
	{
		cat "$FIX/omci-session-isp1.txt"
		grep -v '^0c0[cd]' "$FIX/omci-session-voice.txt"
	} > /tmp/voice-nosip.txt
	log=/tmp/omcid-drv-voice-late.log
	cp "$FIX/omci-store-isp1.xml" /var/config/lastgood.xml
	printf 'OMCI_POTS_PORTS=1\n' > /var/config/odi.conf
	$Q respond/build/omcid-drvtrace -a -w 6 -c "$CAPS" -g /tmp/gpon-isp1 > "$log" 2>&1 &
	pid=$!
	omcid_up "$log"
	$Q cli/build/omcli --inject-file /tmp/voice-nosip.txt > /dev/null 2>&1
	settled "$log"
	n=$(rebuilt "$log")
	vchk "voice, SIP agent not yet there: IP host 1 gets no rule" \
	     "$(grep -c 'bdgconn ingress 0001 ' "$log")" 0
	grep '^0c0[cd]' "$FIX/omci-session-voice.txt" > /tmp/voice-sip.txt
	$Q cli/build/omcli --inject-file /tmp/voice-sip.txt > /dev/null 2>&1
	wait_for "$log" 'bridge connections rebuilt' 30 $((n + 1))
	omcid_stop "$pid"
	rm -f /var/config/odi.conf
	vchk "voice, SIP agent last: the rebuild it brings puts IP host 1 on the lane" \
	     "$(awk -v n="$n" '/bridge connections rebuilt/ { r++ } r >= n' "$log" |
	        sed -n 's/.*\] bdgconn ingress 0001 gem 1600 dir \([0-9]\) .* unimask \([0-9]*\) .*/dir \1 unimask \2/p' | tr '\n' ' ')" \
	     "dir 1 unimask 1 dir 2 unimask 1 dir 3 unimask 1 "
fi

# ------------------------------------------------ Alloc-IDs from this OLT
#
# The T-CONT Alloc-IDs come from the OLT, never from a table: set over OMCI
# (ISP2), or else the PLOAM assignments bound in order (ISP1). An OLT that
# assigns other Alloc-IDs gets exactly the ISP1 driver calls with its own
# Alloc-IDs in them, and nothing else changes.
if [ "${UPDATE:-0}" != 1 ]; then
	cp "$FIX/omci-store-isp1.xml" /var/config/lastgood.xml

	# A synthetic OLT: the ISP1 session, other Alloc-IDs by PLOAM.
	gpon /tmp/gpon-other "5 1000 1001 1002 1003 1004"
	log=/tmp/omcid-drv-other.log
	: > "$log"
	$Q respond/build/omcid-drvtrace -a -w 6 -c "$CAPS" -g /tmp/gpon-other > "$log" 2>&1 &
	pid=$!
	omcid_up "$log"
	{
		cat "$FIX/omci-session-isp1.txt"
		# Get 262/0x8000 and 0x8005, attribute 1 (AllocID).
		get_frame 0e30 0106 8000 8000
		get_frame 0e31 0106 8005 8000
	} > /tmp/session-other.txt
	$Q cli/build/omcli --inject-file /tmp/session-other.txt > /dev/null 2>&1
	finish "$log"
	sed -e '/^drv 21 /s/0000011a$/000003e8/' -e '/^drv 21 /s/0000031a$/000003e9/' \
	    -e '/^drv 21 /s/0000041a$/000003ea/' -e '/^drv 21 /s/0000051a$/000003eb/' \
	    -e '/^drv 21 /s/0000021a$/000003ec/' "$FIX/omci-drv-golden-isp1.txt" > /tmp/want-other.txt
	if grep '^drv ' "$log" | cmp -s /tmp/want-other.txt -; then
		echo "ok    other OLT: the ISP1 calls, with the Alloc-IDs this OLT assigned"
	else
		echo "FAIL  other OLT: driver calls are not the ISP1 golden with its own Alloc-IDs"
		grep '^drv ' "$log" | diff /tmp/want-other.txt - | head -20
		fail=$((fail + 1))
	fi
	# What the OLT reads back: 0x8000 bound to the first, 0x8005 unassigned.
	if grep -q -- '-> 0e30290a0106800000800003e8' "$log" &&
	   grep -q -- '-> 0e31290a0106800500800000ff' "$log"; then
		echo "ok    other OLT: a Get of the T-CONT AllocID answers the PLOAM binding"
	else
		echo "FAIL  other OLT: T-CONT AllocID Gets"
		grep -- '-> 0e3[01]290a' "$log"
		fail=$((fail + 1))
	fi

	# No Alloc-ID assigned yet: nothing to bind, so no T-CONT is programmed
	# (0x00FF is refused), rather than one a table says this OLT uses.
	gpon /tmp/gpon-none "0"
	log=/tmp/omcid-drv-none.log
	: > "$log"
	$Q respond/build/omcid-drvtrace -a -w 6 -c "$CAPS" -g /tmp/gpon-none > "$log" 2>&1 &
	pid=$!
	omcid_up "$log"
	$Q cli/build/omcli --inject-file "$FIX/omci-session-isp1.txt" > /dev/null 2>&1
	finish "$log"
	got=$(grep -c '^drv 21 ' "$log")
	if [ "$got" = 0 ]; then
		echo "ok    no PLOAM Alloc-ID: no T-CONT is programmed"
	else
		echo "FAIL  no PLOAM Alloc-ID: $got T-CONTs programmed anyway"
		fail=$((fail + 1))
	fi

	# ISP2 sets T-CONT 0x8000 to 348. With a second Alloc-ID assigned by
	# PLOAM, the set one keeps 348 and the next unset T-CONT takes 400:
	# an Alloc-ID a T-CONT was set to is never bound twice.
	cp "$FIX/omci-store-isp2.xml" /var/config/lastgood.xml
	gpon /tmp/gpon-isp2b "2 400 348"
	log=/tmp/omcid-drv-isp2b.log
	: > "$log"
	$Q respond/build/omcid-drvtrace -a -w 6 -c "$CAPS" -g /tmp/gpon-isp2b > "$log" 2>&1 &
	pid=$!
	omcid_up "$log"
	{
		cat "$FIX/omci-session-isp2.txt"
		get_frame 0e40 0106 8000 8000
		get_frame 0e41 0106 8001 8000
	} > /tmp/session-isp2b.txt
	$Q cli/build/omcli --inject-file /tmp/session-isp2b.txt > /dev/null 2>&1
	finish "$log"
	if grep '^drv ' "$log" | cmp -s "$FIX/omci-drv-golden-isp2.txt" - &&
	   grep -q -- '-> 0e40290a01068000008000015c' "$log" &&
	   grep -q -- '-> 0e41290a010680010080000190' "$log"; then
		echo "ok    isp2: the set T-CONT keeps 348, the next unset one takes 400"
	else
		echo "FAIL  isp2: OMCI-set and PLOAM-bound Alloc-IDs side by side"
		grep '^drv ' "$log" | diff "$FIX/omci-drv-golden-isp2.txt" - | head -10
		grep -- '-> 0e4[01]290a' "$log"
		fail=$((fail + 1))
	fi

	# One omcid, ISP1 and then ISP2: the MIB reset between them throws the
	# whole ISP1 MIB away, T-CONT map included, and nothing of ISP1 is
	# programmed again after it.
	cp "$FIX/omci-store-isp1.xml" /var/config/lastgood.xml
	log=/tmp/omcid-drv-both.log
	: > "$log"
	$Q respond/build/omcid-drvtrace -a -w 6 -c "$CAPS" -g /tmp/gpon-isp2b > "$log" 2>&1 &
	pid=$!
	omcid_up "$log"
	$Q cli/build/omcli --inject-file "$FIX/omci-session-isp1.txt" > /dev/null 2>&1
	settled "$log"
	$Q cli/build/omcli --inject-file "$FIX/omci-session-isp2.txt" > /dev/null 2>&1
	settled "$log"
	map=$($Q cli/build/omcli tcont 2>&1 | grep -c '^  me [0-9a-f]* -> index')
	omcid_stop "$pid"
	after=$(awk '/<- mib-reset/ { n++ } n >= 2 && /\] gem (1434|1690|1818|1946|1562) us flow/' "$log" | wc -l)
	if [ "$map" = 1 ] && [ "$after" = 0 ]; then
		echo "ok    a MIB reset clears the T-CONT map: ISP1 then ISP2, one T-CONT left"
	else
		echo "FAIL  after ISP1 then ISP2: $map T-CONTs mapped, $after ISP1 upstream flows re-programmed"
		fail=$((fail + 1))
	fi

	# The OLT reassigns: an Alloc-ID released and another assigned, seen
	# in the kernel list while omcid runs. The T-CONT bound to it is
	# reprogrammed with the new one, a quiet second later.
	cp "$FIX/omci-store-isp1.xml" /var/config/lastgood.xml
	gpon /tmp/gpon-move "5 282 794 1050 1306 538"
	log=/tmp/omcid-drv-move.log
	: > "$log"
	$Q respond/build/omcid-drvtrace -a -w 6 -c "$CAPS" -g /tmp/gpon-move > "$log" 2>&1 &
	pid=$!
	omcid_up "$log"
	$Q cli/build/omcli --inject-file "$FIX/omci-session-isp1.txt" > /dev/null 2>&1
	settled "$log"
	gpon /tmp/gpon-move "5 282 2000 1050 1306 538"
	# Seen at the next one-second sample, programmed a quiet second later.
	need "$log" '^drv 21 8 00000001000007d0$' 30
	omcid_stop "$pid"
	if grep -q '^drv 21 8 00000001000007d0$' "$log" &&
	   grep -q '^event=alloc_ids count=5 ids=282,2000,1050,1306,538$' "$log"; then
		echo "ok    a reassigned Alloc-ID reprograms the T-CONT bound to it"
	else
		echo "FAIL  a reassigned Alloc-ID did not reach the driver"
		grep '^drv 21\|^event=alloc_ids' "$log"
		fail=$((fail + 1))
	fi
fi

# ------------------------------------------------ an Alloc-ID PLOAM has not assigned
#
# The kernel binds a T-CONT only to an Alloc-ID the OLT assigned by PLOAM in
# this activation (G.984.3 5.5.4; odi_switch_cmd.c cmd 21, which drvtrace
# answers the same way against the -g list). An OLT that sets T-CONT 0x8000
# to 348 over OMCI before its Assign_Alloc-ID: cmd 21 is refused and no
# upstream flow is created; the assignment then reaches the driver a quiet
# second after the kernel list shows it. Then the OLT takes 348 back (a
# deallocation, or the ONU-ID lost): the flow is deleted, cmd 21 is refused
# again, and nothing re-creates the flow or keeps the old T-CONT index.
if [ "${UPDATE:-0}" != 1 ]; then
	cp "$FIX/omci-store-isp2.xml" /var/config/lastgood.xml
	gpon /tmp/gpon-late "0"
	log=/tmp/omcid-drv-late.log
	: > "$log"
	$Q respond/build/omcid-drvtrace -a -w 6 -c "$CAPS" -g /tmp/gpon-late > "$log" 2>&1 &
	pid=$!
	omcid_up "$log"
	$Q cli/build/omcli --inject-file "$FIX/omci-session-isp2.txt" > /dev/null 2>&1
	settled "$log"
	us_create='^drv 25 68 0000000000000291.*00000001$'
	if grep -q 'drvtrace: cmd 21 refused, alloc 348 not assigned' "$log" &&
	   ! grep -q "$us_create" "$log"; then
		echo "ok    an Alloc-ID set over OMCI only: cmd 21 refused, no upstream flow"
	else
		echo "FAIL  an Alloc-ID set over OMCI only reached the hardware"
		grep '^drv 2[15] \|drvtrace:' "$log"
		fail=$((fail + 1))
	fi
	gpon /tmp/gpon-late "1 348"
	if need "$log" "$us_create" 30; then
		echo "ok    the Assign_Alloc-ID that follows binds the T-CONT and creates the flow"
	fi
	gpon /tmp/gpon-late "0"
	if need "$log" 'drvtrace: cmd 21 refused, alloc 348 not assigned' 30 2; then
		map=$($Q cli/build/omcli tcont 2>&1 | grep -c '^  me [0-9a-f]* -> index')
		creates=$(grep -c "$us_create" "$log")
		deletes=$(grep -c '^drv 25 68 0000000000000000.*00000001$' "$log")
		if [ "$map" = 0 ] && [ "$creates" = 1 ] && [ "$deletes" -ge 1 ]; then
			echo "ok    a deallocated Alloc-ID: flow deleted, T-CONT unbound, nothing re-created"
		else
			echo "FAIL  after the deallocation: $map T-CONTs mapped, $creates creates, $deletes deletes"
			grep '^drv 2[15] \|drvtrace:' "$log"
			fail=$((fail + 1))
		fi
	fi
	omcid_stop "$pid"
fi

# ------------------------------------------------ OMCI_TCONT_ALLOC_UNSET
#
# What a T-CONT the OLT never Set reports as its Alloc-ID (ME 262 attribute
# 1). "ploam" (the default) is the PLOAM-bound value; "unassigned" is 0x00FF
# (G.988 9.2.2). An Alloc-ID the OLT Set is reported as set in both modes,
# and the key never changes what the datapath is given (cmd 21) or the
# pointers of the GEM port network CTP (ME 268). A MIB upload answers from
# the same code as a Get; the upload record of T-CONT 0x8000 is read too.
if [ "${UPDATE:-0}" != 1 ]; then
	up_next() {   # up_next <tci> <seq>: MIB upload next
		printf '%s4e0a00020000%04x%060d00000028%08d\n' "$1" "$2" 0 0
	}
	# unset_run <name> <store> <gpon> <session> <extra frames file>: omcid
	# on the store with the key value of $KEYVAL, the session and the extras
	unset_run() {
		cp "$2" /var/config/lastgood.xml
		if [ -n "$KEYVAL" ]; then
			printf 'OMCI_TCONT_ALLOC_UNSET=%s\n' "$KEYVAL" > /var/config/odi.conf
		else
			rm -f /var/config/odi.conf
		fi
		log=/tmp/omcid-drv-$1.log
		: > "$log"
		$Q respond/build/omcid-drvtrace -a -w 6 -c "$CAPS" -g "$3" > "$log" 2>&1 &
		pid=$!
		omcid_up "$log"
		{
			cat "$4"
			get_frame 0e30 0106 8000 8000
			get_frame 0e31 0106 8005 8000
			get_frame 0e32 010c 0001 e000
			get_frame 0e33 010c 0003 e000
			printf '0d014d0a00020000%064d00000028%08d\n' 0 0
			q=40
			while [ "$q" -lt 100 ]; do up_next "$(printf '1%03x' "$q")" "$q"; q=$((q + 1)); done
		} > /tmp/session-$1.txt
		$Q cli/build/omcli --inject-file /tmp/session-$1.txt > /dev/null 2>&1
		finish "$log"
		rm -f /var/config/odi.conf
	}
	# the upload record of T-CONT 0x8000 and 0x8005: class 262 (0106),
	# the entity id, then attribute 1 (the Alloc-ID, two bytes)
	upload_val() {   # upload_val <log> <inst hex>
		grep -h -- '^-> 1[0-9a-f]\{3\}2e0a00020000' "$1" | grep -o -- "0106${2}[0-9a-f]\{8\}" | head -1 | cut -c13-16
	}
	chk() { if [ "$2" = "$3" ]; then echo "ok    $1"; else echo "FAIL  $1: '$2', want '$3'"; fail=$((fail + 1)); fi; }

	gpon /tmp/gpon-other "5 1000 1001 1002 1003 1004"

	KEYVAL=ploam
	unset_run unset-ploam "$FIX/omci-store-isp1.xml" /tmp/gpon-other "$FIX/omci-session-isp1.txt"
	cp "$log" /tmp/omcid-drv-ploam.log
	grep '^drv ' /tmp/omcid-drv-ploam.log > /tmp/drv-ploam.txt
	chk "ploam: a Get of 0x8000 is the PLOAM binding" "$(grep -c -- '-> 0e30290a0106800000800003e8' /tmp/omcid-drv-ploam.log)" 1
	chk "ploam: a Get of 0x8005 is 0x00ff" "$(grep -c -- '-> 0e31290a0106800500800000ff' /tmp/omcid-drv-ploam.log)" 1
	chk "ploam: the MIB upload record of 0x8000" "$(upload_val /tmp/omcid-drv-ploam.log 8000)" 03e8
	chk "ploam: the MIB upload record of 0x8005" "$(upload_val /tmp/omcid-drv-ploam.log 8005)" 00ff

	KEYVAL=unassigned
	unset_run unset-unassigned "$FIX/omci-store-isp1.xml" /tmp/gpon-other "$FIX/omci-session-isp1.txt"
	cp "$log" /tmp/omcid-drv-unassigned.log
	grep '^drv ' /tmp/omcid-drv-unassigned.log > /tmp/drv-unassigned.txt
	chk "unassigned: a Get of 0x8000 is 0x00ff" "$(grep -c -- '-> 0e30290a0106800000800000ff' /tmp/omcid-drv-unassigned.log)" 1
	chk "unassigned: a Get of 0x8005 is 0x00ff" "$(grep -c -- '-> 0e31290a0106800500800000ff' /tmp/omcid-drv-unassigned.log)" 1
	chk "unassigned: the MIB upload record of 0x8000" "$(upload_val /tmp/omcid-drv-unassigned.log 8000)" 00ff
	chk "unassigned: the MIB upload record of 0x8005" "$(upload_val /tmp/omcid-drv-unassigned.log 8005)" 00ff
	if cmp -s /tmp/drv-ploam.txt /tmp/drv-unassigned.txt; then
		echo "ok    unassigned: the driver calls (cmd 21 included) are the ploam ones, byte for byte"
	else
		echo "FAIL  unassigned: the driver calls differ from the ploam mode"
		diff /tmp/drv-ploam.txt /tmp/drv-unassigned.txt | head -10
		fail=$((fail + 1))
	fi
	chk "unassigned: the ME 268 pointers read the same in both modes" \
	    "$(grep -- '-> 0e3[23]29' /tmp/omcid-drv-ploam.log | sort | cut -c1-200)" \
	    "$(grep -- '-> 0e3[23]29' /tmp/omcid-drv-unassigned.log | sort | cut -c1-200)"
	chk "unassigned: a warning for each T-CONT bound from PLOAM" \
	    "$(grep -c 'OMCI_TCONT_ALLOC_UNSET=unassigned' /tmp/omcid-drv-unassigned.log)" 5
	chk "ploam: no such warning" "$(grep -c 'OMCI_TCONT_ALLOC_UNSET=unassigned' /tmp/omcid-drv-ploam.log)" 0

	# An OLT that Sets T-CONT 0x8000 (ISP2): the set value is reported and
	# programmed in both modes, and the run is the ISP2 golden.
	for KEYVAL in ploam unassigned; do
		gpon /tmp/gpon-isp2b "2 400 348"
		unset_run "unset-isp2-$KEYVAL" "$FIX/omci-store-isp2.xml" /tmp/gpon-isp2b "$FIX/omci-session-isp2.txt"
		chk "$KEYVAL: an OLT Set of 0x8000 (348) then a Get answers 348" \
		    "$(grep -c -- '-> 0e30290a01068000008000015c' "$log")" 1
		chk "$KEYVAL: the Set T-CONT is in the MIB upload as 348" "$(upload_val "$log" 8000)" 015c
		grep '^drv ' "$log" > "/tmp/drv-isp2-$KEYVAL.txt"
	done
	if cmp -s /tmp/drv-isp2-ploam.txt /tmp/drv-isp2-unassigned.txt &&
	   grep -q '^drv 21 .*0000015c$' /tmp/drv-isp2-unassigned.txt; then
		echo "ok    an OLT that Sets the Alloc-ID: the same driver calls in both modes, T-CONT 348 programmed"
	else
		echo "FAIL  an OLT that Sets the Alloc-ID: the driver calls differ between the modes"
		diff /tmp/drv-isp2-ploam.txt /tmp/drv-isp2-unassigned.txt | head -10
		fail=$((fail + 1))
	fi
fi

# ------------------------------------------------ the OLT locks the UNI
#
# Class 11 attribute 5 (AdministrativeState) = 1 is a lock. By default it is
# answered and stored, and the host link stays up (driver command 32 keeps
# state 1). OMCI_UNI_LOCK=1 in odi.conf honours it: the link is forced down
# (state 0), after an event=uni_lock action=applied line that says so. The
# lock must not outlive the MIB it came from: omcid unlocks when it starts
# with an empty MIB and on every MIB reset, because the reset puts the
# attribute back to 0 and the OLT then sends no unlock of its own.
if [ "${UPDATE:-0}" != 1 ]; then
	uni_set() {   # uni_set <tci> <admin state>: Set of ME 11 0x0101, attribute 5
		printf '%s480a000b01010800%02d%058d00000028%08d\n' "$1" "$2" 0 0
	}
	mib_reset() {   # mib_reset <tci>
		printf '%s4f0a00020000%064d00000028%08d\n' "$1" 0 0
	}
	cp "$FIX/omci-store-isp1.xml" /var/config/lastgood.xml
	printf 'OMCI_UNI_LOCK=1\n' > /var/config/odi.conf
	log=/tmp/omcid-drv-lock.log
	: > "$log"
	$Q respond/build/omcid-drvtrace -a -w 6 -c "$CAPS" -g /tmp/gpon-isp1 > "$log" 2>&1 &
	pid=$!
	omcid_up "$log"
	{
		uni_set 0e60 01
		get_frame 0e61 0106 8000 8000
		uni_set 0e62 01
		get_frame 0e63 0106 8000 8000
		mib_reset 0e64
		get_frame 0e65 0106 8000 8000
	} > /tmp/session-lock.txt
	$Q cli/build/omcli --inject-file /tmp/session-lock.txt > /dev/null 2>&1
	need "$log" '^drv 32 ' 20 4
	finish "$log"
	rm -f /var/config/odi.conf
	calls=$(grep '^drv 32 ' "$log" | sed 's/^drv 32 8 0*//; s/^$/0/' | tr '\n' ' ')
	if [ "$calls" = "1 0 0 1 " ]; then
		echo "ok    OMCI_UNI_LOCK=1: unlock at start, the OLT lock honoured, unlock again on the MIB reset"
	else
		echo "FAIL  OMCI_UNI_LOCK=1: cmd 32 states were '$calls', want '1 0 0 1 '"
		grep '^drv 32 ' "$log"
		fail=$((fail + 1))
	fi
	# One warning for the two identical Sets, before the port goes down,
	# and the MIB reset's unlock said too.
	got=$(grep -E '^event=uni_lock |^drv 32 ' "$log" | sed 's/^drv 32 8 0*/drv /; s/^drv $/drv 0/' | tr '\n' '|')
	want='drv 1|event=uni_lock inst=257 port=0 action=applied effect=host_link_down_until_unlock|drv 0|drv 0|event=uni_lock inst=0 port=0 action=cleared|drv 1|'
	if [ "$got" = "$want" ]; then
		echo "ok    OMCI_UNI_LOCK=1: event=uni_lock action=applied once, before the link goes down; cleared on the reset"
	else
		echo "FAIL  OMCI_UNI_LOCK=1 events: got '$got'"
		echo "      want '$want'"
		fail=$((fail + 1))
	fi

	log=/tmp/omcid-drv-lock0.log
	: > "$log"
	$Q respond/build/omcid-drvtrace -a -w 6 -c "$CAPS" -g /tmp/gpon-isp1 > "$log" 2>&1 &
	pid=$!
	omcid_up "$log"
	uni_set 0e66 01 > /tmp/session-lock0.txt
	$Q cli/build/omcli --inject-file /tmp/session-lock0.txt > /dev/null 2>&1
	need "$log" 'lock ignored (OMCI_UNI_LOCK not 1)' 20
	# No bridge rebuild follows (nothing here touches a connection), so
	# settled would wait for one that never comes: the Get answered is the
	# sync point.
	sync_send "$log"
	omcid_stop "$pid"
	calls=$(grep '^drv 32 ' "$log" | sed 's/^drv 32 8 0*//; s/^$/0/' | tr '\n' ' ')
	if [ "$calls" = "1 1 " ] &&
	   grep -q '^event=uni_lock inst=257 port=0 action=ignored$' "$log" &&
	   ! grep -q 'action=applied' "$log"; then
		echo "ok    OMCI_UNI_LOCK unset: the OLT lock is answered but the port stays up (action=ignored)"
	else
		echo "FAIL  OMCI_UNI_LOCK unset: cmd 32 states were '$calls', want '1 1 '"
		grep 'event=uni_lock' "$log"
		fail=$((fail + 1))
	fi
fi

# ------------------------------------------------ ANI-G GEM block length
#
# Class 263 attribute 3 is the GEM block length (G.988 9.2.1), the one
# ANI-G attribute omcid hands to the driver (setGemBlkLen, command 18). A
# Set of attribute 3 reaches it; a Set of attribute 12, the upper optical
# threshold, does not. Neither ISP session sets ANI-G, so both are
# appended to the ISP1 one: 96 bytes, then a threshold of 0xf0.
if [ "${UPDATE:-0}" != 1 ]; then
	cp "$FIX/omci-store-isp1.xml" /var/config/lastgood.xml
	log=/tmp/omcid-drv-anig.log
	: > "$log"
	$Q respond/build/omcid-drvtrace -a -w 6 -c "$CAPS" -g /tmp/gpon-isp1 > "$log" 2>&1 &
	pid=$!
	omcid_up "$log"
	{
		cat "$FIX/omci-session-isp1.txt"
		printf '0e50480a01078001%s%056d00000028%08d\n' 20000060 0 0
		printf '0e51480a01078001%s%058d00000028%08d\n' 0010f0 0 0
	} > /tmp/session-anig.txt
	$Q cli/build/omcli --inject-file /tmp/session-anig.txt > /dev/null 2>&1
	finish "$log"
	calls=$(grep '^drv 18 ' "$log" | tr '\n' ' ')
	if [ "$calls" = "drv 18 2 0060 " ]; then
		echo "ok    ANI-G: attribute 3 sets the GEM block length, attribute 12 does not"
	else
		echo "FAIL  ANI-G: setGemBlkLen calls were '$calls', want 'drv 18 2 0060 '"
		fail=$((fail + 1))
	fi
fi

# ------------------------------------------------ commands the kernel refuses
#
# omcid sends a few driver commands the kernel has no handler for (the UNI
# max frame size and loopback, the GEM block length, the DSCP map, the dot1
# rate limiter, the ToD info). The OLT is answered success and nothing
# changes, so omcid says it once per class and command in an event line,
# not once per Set. The drvtrace build answers success to everything; the
# commands listed in /tmp/omcid-refuse are answered as the kernel does.
# Covered here: ME 11 max frame size (34) and loopback (36), ME 263 (18) and
# the 802.1p mapper DSCP map (52), each Set twice with a changed value; the
# rate limiter and ToD paths share the one note function and are not driven.
if [ "${UPDATE:-0}" != 1 ]; then
	check_n() { if [ "$2" = "$3" ]; then echo "ok    $1"; else echo "FAIL  $1: $2, want $3"; fail=$((fail + 1)); fi; }
	cp "$FIX/omci-store-isp1.xml" /var/config/lastgood.xml
	printf '18 34 36 52 59 60 70\n' > /tmp/omcid-refuse
	log=/tmp/omcid-drv-refused.log
	: > "$log"
	$Q respond/build/omcid-drvtrace -a -w 6 -c "$CAPS" -g /tmp/gpon-isp1 > "$log" 2>&1 &
	pid=$!
	omcid_up "$log"
	{
		cat "$FIX/omci-session-isp1.txt"
		printf '0e70480a000b0101%s%056d00000028%08d\n' 01000600 0 0
		printf '0e71480a000b0101%s%056d00000028%08d\n' 01000700 0 0
		printf '0e72480a000b0101%s%058d00000028%08d\n' 100003 0 0
		printf '0e73480a000b0101%s%058d00000028%08d\n' 100000 0 0
		printf '0e74480a01078001%s%056d00000028%08d\n' 20000061 0 0
		printf '0e75480a01078001%s%056d00000028%08d\n' 20000062 0 0
		printf '0e76480a00820001%s%010d00000028%08d\n' 006000200000000000000000000000000000000000000000000000 0 0
		printf '0e77480a00820001%s%010d00000028%08d\n' 006000400000000000000000000000000000000000000000000000 0 0
	} > /tmp/session-refused.txt
	$Q cli/build/omcli --inject-file /tmp/session-refused.txt > /dev/null 2>&1
	finish "$log"
	rm -f /tmp/omcid-refuse
	for want in "11 34 uni_max_frame_size" "11 36 uni_loopback" \
		    "263 18 gem_block_length" "130 52 dscp_pbit_map"; do
		set -- $want
		check_n "refused command $2 (class $1): one event line" \
			"$(grep -c "^event=unsupported class=$1 cmd=$2 what=$3\$" "$log")" 1
		check_n "refused command $2: sent for both Sets" \
			"$(grep -c "^drv $2 " "$log")" 2
	done
	check_n "refused commands: nothing else is reported as unsupported" \
		"$(grep -c '^event=unsupported ' "$log")" 4
	check_n "no refusal, no event line (the ANI-G run above)" \
		"$(grep -c '^event=unsupported ' /tmp/omcid-drv-anig.log)" 0
fi

# ------------------------------------------------ upstream traffic descriptor
#
# A GEM port CTP's upstream traffic descriptor (class 280, named by class
# 268 attribute 5) gives the rates of its upstream queue, as in the stock
# stack: byte/s divided by 1024. Neither ISP provisions one, so they are
# appended to the ISP2 session: descriptor 1 created with CIR 125000 and
# PIR 250000 (meter type 2), the data CTP 0x0002 pointed at it, then the
# descriptor's CIR raised to 250000, which alone must re-send the queue.
# With OMCI_GEM_US_RATE=1: without it the descriptor is not applied
# (check-test.sh covers that default).
if [ "${UPDATE:-0}" != 1 ]; then
	cp "$FIX/omci-store-isp2.xml" /var/config/lastgood.xml
	printf 'OMCI_GEM_US_RATE=1\n' > /var/config/odi.conf
	log=/tmp/omcid-drv-td.log
	: > "$log"
	$Q respond/build/omcid-drvtrace -a -w 6 -c "$CAPS" -g /tmp/gpon-isp2 > "$log" 2>&1 &
	pid=$!
	omcid_up "$log"
	{
		cat "$FIX/omci-session-isp2.txt"
		printf '0e60440a01180001%s%024d00000028%08d\n' 0001e8480003d090000000000000000000000002 0 0
		printf '0e61480a010c0002%s%056d00000028%08d\n' 08000001 0 0
	} > /tmp/session-td.txt
	$Q cli/build/omcli --inject-file /tmp/session-td.txt > /dev/null 2>&1
	settled "$log"
	first=$(grep '^drv 23 ' "$log" | tail -1)
	n=$(grep -c '^drv 23 ' "$log")
	printf '0e62480a01180001%s%052d00000028%08d\n' 80000003d090 0 0 > /tmp/session-td2.txt
	$Q cli/build/omcli --inject-file /tmp/session-td2.txt > /dev/null 2>&1
	# No bridge rebuild follows a descriptor Set, only the QoS one: wait
	# for its queue call.
	wait_for "$log" '^drv 23 ' 30 $((n + 1))
	omcid_stop "$pid"
	rm -f /var/config/odi.conf
	second=$(grep '^drv 23 ' "$log" | tail -1)
	case "$first" in
	*0000007a000000f4*) echo "ok    traffic descriptor: CIR 122 and PIR 244 (x 8 kbit/s) on the queue" ;;
	*) echo "FAIL  traffic descriptor: last queue call '$first', want CIR 0x7a PIR 0xf4"
	   fail=$((fail + 1)) ;;
	esac
	case "$second" in
	*000000f4000000f4*) echo "ok    traffic descriptor: a Set of its CIR re-sends the queue" ;;
	*) echo "FAIL  traffic descriptor: after the CIR Set '$second', want CIR 0xf4 PIR 0xf4"
	   fail=$((fail + 1)) ;;
	esac
fi

# ------------------------------------------------ the upstream rebuild changes only what changed
#
# After the ISP1 provisioning, four Sets an OLT may send on a live line:
#   A. a referenced queue (class 277) Set to the Weight it already has: the
#      rebuild runs and sends nothing;
#   B. the same queue Set to another Weight: one cmd 23 for that queue, in
#      place, and no T-CONT, queue delete or flow call;
#   C. a traffic scheduler (class 278) no queue names (ISP1 points its
#      queues at 0x8000-0x8007; 0x800f is one of its unused ones): no
#      rebuild at all.
# Before, every rebuild deleted and re-created every upstream queue and
# flow, which on the stick drains the queues and stops all upstream.
if [ "${UPDATE:-0}" != 1 ]; then
	cp "$FIX/omci-store-isp1.xml" /var/config/lastgood.xml
	log=/tmp/omcid-drv-incr.log
	: > "$log"
	$Q respond/build/omcid-drvtrace -a -w 8 -c "$CAPS" -g /tmp/gpon-isp1 > "$log" 2>&1 &
	pid=$!
	omcid_up "$log"
	$Q cli/build/omcli --inject-file "$FIX/omci-session-isp1.txt" > /dev/null 2>&1
	settled "$log"
	me=$(sed -n 's/.*us priq \([0-9]*\) ordinal 0 tcont [0-9]* weight 24 wrr 1 .*/\1/p' "$log" | head -1)
	hex=$(printf '%04x' "${me:-0}")
	nq=$(grep -c 'us qos' "$log")
	calls=$(grep -c '^drv 2[1345] ' "$log")

	printf '0e70480a0115%s0100%s%058d00000028%08d\n' "$hex" 18 0 0 > /tmp/incr-a.txt
	$Q cli/build/omcli --inject-file /tmp/incr-a.txt > /dev/null 2>&1
	if wait_for "$log" 'us qos' 30 $((nq + 1)); then
		if [ "$(grep -c '^drv 2[1345] ' "$log")" = "$calls" ] &&
		   grep 'us qos' "$log" | tail -1 | grep -q '5 T-CONTs kept, 0 built, 5 flows unchanged'; then
			echo "ok    a queue Set that changes nothing sends no driver call"
		else
			echo "FAIL  a queue Set that changes nothing reprogrammed the upstream"
			grep 'us qos' "$log" | tail -1
			fail=$((fail + 1))
		fi
	fi

	printf '0e71480a0115%s0100%s%058d00000028%08d\n' "$hex" 19 0 0 > /tmp/incr-b.txt
	$Q cli/build/omcli --inject-file /tmp/incr-b.txt > /dev/null 2>&1
	if wait_for "$log" 'us qos' 30 $((nq + 2)); then
		new=$(grep '^drv 2[1345] ' "$log" | tail -n +$((calls + 1)))
		if [ "$(printf '%s\n' "$new" | grep -c .)" = 1 ] &&
		   printf '%s\n' "$new" | grep -q '^drv 23 28 .*00190000000000010000000000000001$'; then
			echo "ok    a Weight change re-sends that one queue in place, nothing else"
		else
			echo "FAIL  a Weight change: driver calls were"
			printf '%s\n' "$new"
			fail=$((fail + 1))
		fi
	fi

	# C has no event to wait for: it must cause none. A Get after it is
	# answered first, then twice the one quiet second a rebuild waits for.
	printf '0e72480a0116800f%s%s%058d00000028%08d\n' 2000 01 0 0 > /tmp/incr-c.txt
	get_frame 0e73 0116 800f 2000 >> /tmp/incr-c.txt
	$Q cli/build/omcli --inject-file /tmp/incr-c.txt > /dev/null 2>&1
	wait_for "$log" '0e73290a0116' 30
	sleep 2.5
	if [ "$(grep -c 'us qos' "$log")" = $((nq + 2)) ]; then
		echo "ok    a Set of a traffic scheduler no queue names causes no rebuild"
	else
		echo "FAIL  a Set of an unreferenced traffic scheduler rebuilt the upstream"
		fail=$((fail + 1))
	fi
	omcid_stop "$pid"
fi

# ------------------------------------------------ a bridge Set rebuilds only when it changes something
#
# After the ISP1 provisioning, four Sets an OLT may send on a live line:
#   A. 802.1p mapper 1 Set to the IW TP pointers it already has (the
#      session's own Set of them again): no rebuild;
#   B. the same mapper's DSCP to P-bit map (attribute 11) Set to a new value:
#      a rebuild;
#   C. ext VLAN 1's received-frame table Set to the entry the session wrote
#      last, which leaves the row's own copy of the attribute as it was: a
#      rebuild all the same, a table attribute always counts as a change;
#   D. the VLAN filter of class 84 0x0003 (the bridge port of GEM 1434)
#      Set from VID 10 to 20: a rebuild.
# Before, any Set of a bridge class rebuilt, and a rebuild deactivated and
# re-added every service. A rebuild now sends only the services that
# differ from what the driver holds. The DSCP map of B changes none of
# the ISP1 rules, so B and C send nothing at all; D, a VLAN edit on one
# service, sends that one service and leaves the others alone.
if [ "${UPDATE:-0}" != 1 ]; then
	cp "$FIX/omci-store-isp1.xml" /var/config/lastgood.xml
	log=/tmp/omcid-drv-bdgset.log
	: > "$log"
	$Q respond/build/omcid-drvtrace -a -w 8 -c "$CAPS" -g /tmp/gpon-isp1 > "$log" 2>&1 &
	pid=$!
	omcid_up "$log"
	$Q cli/build/omcli --inject-file "$FIX/omci-session-isp1.txt" > /dev/null 2>&1
	settled "$log"
	n=$(rebuilt "$log")

	# A has no event to wait for, as C of the block above.
	sed -n 's/^ecbd\(480a00820001\)/0e80\1/p' "$FIX/omci-session-isp1.txt" > /tmp/bdgset-a.txt
	get_frame 0e81 0100 0000 8000 >> /tmp/bdgset-a.txt
	$Q cli/build/omcli --inject-file /tmp/bdgset-a.txt > /dev/null 2>&1
	wait_for "$log" '0e81290a0100' 30
	sleep 2.5
	if [ "$(grep -c '^-> 0e80' "$log")" = 1 ] && [ "$(rebuilt "$log")" = "$n" ]; then
		echo "ok    a mapper Set that changes nothing causes no bridge rebuild"
	else
		echo "FAIL  a mapper Set that changes nothing rebuilt the bridge connections ($n -> $(rebuilt "$log"))"
		fail=$((fail + 1))
	fi

	calls=$(grep -c '^drv 5[01] ' "$log")
	inject_wait "$log" "$(printf '0e82480a008200010020%s%012d00000028%08d' \
		"$(printf '%048d' 0 | tr 0 7)" 0 0)"
	if wait_for "$log" 'bridge connections rebuilt' 30 $((n + 1)); then
		echo "ok    a mapper Set that changes a value rebuilds the bridge connections"
		if [ "$(grep -c '^drv 5[01] ' "$log")" = "$calls" ] &&
		   grep 'bridge connections sent:' "$log" | tail -1 | grep -q 'sent: 0, unchanged and not sent: 6, withdrawn: 0'; then
			echo "ok    and its rules are the ones the driver holds: none of the 6 is withdrawn or sent again"
		else
			echo "FAIL  a mapper Set: the rebuild sent bridge connection calls"
			grep '^drv 5[01] ' "$log" | tail -n +$((calls + 1)) | cut -c1-40
			fail=$((fail + 1))
		fi
	fi

	calls=$(grep -c '^drv 5[01] ' "$log")
	inject_wait "$log" "$(sed -n 's/^ed26\(480a00ab0001\)/0e83\1/p' "$FIX/omci-session-isp1.txt")"
	if wait_for "$log" 'bridge connections rebuilt' 30 $((n + 2)); then
		echo "ok    a Set of the class 171 table rebuilds, even with the entry it already holds"
		if [ "$(grep -c '^drv 5[01] ' "$log")" = "$calls" ] &&
		   grep 'bridge connections sent:' "$log" | tail -1 | grep -q 'sent: 0, .* withdrawn: 0'; then
			echo "ok    and that rebuild leaves every service as the driver holds it"
		else
			echo "FAIL  an unchanged rebuild sent bridge connection calls"
			grep 'bridge connections sent:' "$log" | tail -1
			fail=$((fail + 1))
		fi
	fi

	# D. a VLAN edit: the filter of class 84 0x0003 Set from VID 10 to 20.
	calls=$(grep -c '^drv 5[01] ' "$log")
	inject_wait "$log" "$(printf '0e84480a005400038000%s%056d00000028%08d' 0014 0 0)"
	if wait_for "$log" 'bridge connections rebuilt' 30 $((n + 3)); then
		new=$(grep '^drv 5[01] ' "$log" | tail -n +$((calls + 1)))
		if [ "$(printf '%s\n' "$new" | grep -c .)" = 1 ] &&
		   printf '%s\n' "$new" | grep -q '^drv 51 160 000000010000000000000004' &&
		   grep 'bridge connections sent:' "$log" | tail -1 | grep -q 'sent: 1, unchanged and not sent: 5, withdrawn: 0'; then
			echo "ok    a VLAN edit re-sends its one service (4) in place, the 5 others untouched"
		else
			echo "FAIL  a VLAN edit: the rebuild's driver calls were"
			printf '%s\n' "$new" | cut -c1-40
			grep 'bridge connections sent:' "$log" | tail -1
			fail=$((fail + 1))
		fi
	fi
	omcid_stop "$pid"
fi

# A MIB reset from the OLT throws the MIB away, and the stock firmware's
# reset clears the datapath with it. The bridge connections built from the
# old MIB have to go: the rebuild after the reset deactivates every one of
# them, and builds none from the empty MIB.
if [ "${UPDATE:-0}" != 1 ]; then
	cp "$FIX/omci-store-isp1.xml" /var/config/lastgood.xml
	log=/tmp/omcid-drv-reset.log
	: > "$log"
	$Q respond/build/omcid-drvtrace -a -w 6 -c "$CAPS" -g /tmp/gpon-isp1 > "$log" 2>&1 &
	pid=$!
	omcid_up "$log"
	$Q cli/build/omcli --inject-file "$FIX/omci-session-isp1.txt" > /dev/null 2>&1
	settled "$log"
	n=$(rebuilt "$log")
	inject_wait "$log" "$(printf '0e604f0a00020000%064d00000028%08d' 0 0)"
	wait_for "$log" 'bridge connections rebuilt' 30 $((n + 1))
	omcid_stop "$pid"
	after=$(awk '/<- mib-reset/{d=0; a=0} /^drv 50 /{d++} /^drv 51 /{a++} END{print d" "a}' "$log")
	if [ "${after#* }" = 0 ] && [ "${after% *}" -ge 6 ]; then
		echo "ok    MIB reset: the rebuild deactivates the old bridge connections (${after% *}) and builds none"
	else
		echo "FAIL  MIB reset: after it, deactivated/activated were '$after', want >= 6 and 0"
		fail=$((fail + 1))
	fi
fi

# ------------------------------------------------ UNI limits and ME 50
#
# What omcid hands the switch for the limits an OLT provisions on the UNI, in
# the words the kernel takes (uapi/omci_bridgeport.h), and the bridge table
# of a port, which is read from the switch on every Get (command 0x101, a
# page of 30 entries) and served through Get and Get-Next. The driver trace
# plays the switch: 2 addresses on the UNI, 35 on the PON port.
if [ "${UPDATE:-0}" != 1 ]; then
	bt_get() {   # bt_get <tci> <inst>: Get of ME 50, attribute 1
		printf '%s490a0032%s8000%060d00000028%08d\n' "$1" "$2" 0 0
	}
	bt_next() {  # bt_next <tci> <inst> <seq>: Get-Next of ME 50, attribute 1
		printf '%s5a0a0032%s8000%04x%056d00000028%08d\n' "$1" "$2" "$3" 0 0
	}
	bt_body() {  # bt_body <log> <tci>: the answer after its header
		grep -- "^-> $2" "$1" | tail -1 | cut -c20-
	}
	cp "$FIX/omci-store-isp1.xml" /var/config/lastgood.xml
	log=/tmp/omcid-drv-limits.log
	: > "$log"
	$Q respond/build/omcid-drvtrace -a -w 6 -c "$CAPS" -g /tmp/gpon-isp1 > "$log" 2>&1 &
	pid=$!
	omcid_up "$log"
	{
		cat "$FIX/omci-session-isp1.txt"
		# Two traffic descriptors: PIR 131072 B/s (1024 kbit/s) and
		# 524288 B/s (4096 kbit/s); then port 47/0001's outbound and
		# inbound pointers, and NumOfAllowedMac 64.
		printf '0f20440a01188001%s%048d00000028%08d\n' 0000000000020000 0 0
		printf '0f21440a01188002%s%048d00000028%08d\n' 0000000000080000 0 0
		printf '0f22480a002f00010030%s%052d00000028%08d\n' 80018002 0 0
		printf '0f23480a002f00010008%s%058d00000028%08d\n' 40 0 0
		bt_get 0f30 0001
		bt_next 0f31 0001 0
		bt_get 0f32 0002
		for q in 0 1 2 3 4 5 6 7 8 9; do bt_next "0f4$q" 0002 $q; done
	} > /tmp/session-limits.txt
	$Q cli/build/omcli --inject-file /tmp/session-limits.txt > /dev/null 2>&1
	need "$log" '^-> 0f49' 30
	sync_send "$log"
	omcid_stop "$pid"
	got=$(grep -c '^drv 53 8 0000000000000040$' "$log")
	check_n() { if [ "$2" = "$3" ]; then echo "ok    $1"; else echo "FAIL  $1: $2, want $3"; fail=$((fail + 1)); fi; }
	check_n "NumOfAllowedMac 64 reaches the driver as {port 0, limit 64} (cmd 53)" "$got" 1
	got=$(grep -c '^drv 67 12 000000000000000100001000$' "$log")
	check_n "the inbound descriptor is {port 0, dir 1, 4096 kbit/s} (cmd 67)" "$got" 1
	got=$(grep -c '^drv 67 12 000000000000000200000400$' "$log")
	check_n "the outbound descriptor is {port 0, dir 2, 1024 kbit/s} (cmd 67)" "$got" 1
	check_n "ME 50 of the UNI port: 2 entries, 16 bytes" "$(bt_body "$log" 0f30 | cut -c1-14)" 00800000000010
	check_n "and they are the switch's, in table order" "$(bt_body "$log" 0f31 | cut -c7-38)" 12640200000000401264020000000041
	check_n "ME 50 of the VEIP port, the PON port's: 35 entries, 280 bytes" \
	        "$(bt_body "$log" 0f32 | cut -c1-14)" 00800000000118
	check_n "its first entry" "$(bt_body "$log" 0f40 | cut -c7-22)" 1264020000000240
	check_n "its last entry, in the last chunk (the second page of the driver)" \
	        "$(bt_body "$log" 0f49 | cut -c29-44)" 1264020000000262
	check_n "the table cost 3 driver reads, 1 for the UNI and 2 pages for the PON port" \
	        "$(grep -c '^drv 257 256 ' "$log")" 3
	check_n "the second page asked for the 31st address of port 2" \
	        "$(grep -c '^drv 257 256 000000020000001e' "$log")" 1
fi

if [ "$fail" -eq 0 ]; then echo "all ok"; else echo "FAILED ($fail)"; fi
suite_exit

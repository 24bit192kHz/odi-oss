#!/bin/sh
# SPDX-FileCopyrightText: 2026 Andre Ziviani
# SPDX-FileCopyrightText: 2026 Tomás Correia
# SPDX-License-Identifier: GPL-2.0-or-later

# VLAN handling, both line shapes, both modes: the bridge rules omcid builds
# for a whole OLT session of each ISP with the manual tag on (the stick adds
# VLAN_MANU_TAG_VID to untagged frames) and off (transparent: no tag added
# or removed, the router tags). docs/SETTINGS.md, "VLAN handling".
#
# ISP1 is the shape with class 84: five GEM-side bridge ports, each a
# FwdOp 0x10 list of one VID (10 to 14; the manual VID is 11). ISP2 is the
# shape without: one unicast GEM behind a VEIP, no class 84, the manual VID
# 10, and a multicast GEM. The sessions are the same fixtures drv-test.sh
# replays (test/fixtures/omci-session-isp*.txt); only the store changes.
#
# The rebuild logs one "rule" line per bridge rule of a GEM-side port
# (respond/apply_bridge.c, bp_rules()); the last rebuild of the run is
# compared.
#
# Run from src/omci, inside the toolchain image (the Makefile test-omci-vlan
# target):
#   docker run --rm -v "$PWD/../..":/src -w /src/src/omci "$(../../toolchain/image.sh diag)" \
#          sh vlan-test.sh
set -u
Q=qemu-mips-static
FIX=../../test/fixtures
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

CAPS=020000ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00000000000000010000000300000002ffffffff000000000000001000000040000000800000000800000000000000100000000f00000440

mkdir -p /var/config /var/run
rm -f /var/config/lastgood_hs.xml /var/run/omcid-mib.snap /var/run/omcid-resume-decision

# rules <isp> <manual|transparent>: the rules of the last rebuild, one per
# line, "47/<port> gem <n> rule <kind> vid <v> pri <p>", sorted.
rules() {
	if [ "$2" = transparent ]; then
		sed 's/"VLAN_MANU_MODE" Value="1"/"VLAN_MANU_MODE" Value="0"/' \
			"$FIX/omci-store-$1.xml" > /var/config/lastgood.xml
	else
		cp "$FIX/omci-store-$1.xml" /var/config/lastgood.xml
	fi
	log=/tmp/omcid-vlan-$1-$2.log
	: > "$log"
	$Q respond/build/omcid -w 6 -c "$CAPS" > "$log" 2>&1 &
	pid=$!
	omcid_up "$log"
	$Q cli/build/omcli --inject-file "$FIX/omci-session-$1.txt" > /dev/null 2>&1
	settled "$log"
	omcid_stop "$pid"
	awk '/\] 47\/[0-9a-f]+ gem [0-9]+ rule / { sub(/.*\] /, ""); cur = cur $0 "\n" }
	     /bridge connections rebuilt/ { last = cur; cur = "" }
	     END { printf "%s", last }' "$log" | sort
}

got=$(rules isp1 manual)
check "ISP1, manual tag on: VID 11 is the add-tag rule, multicast untagged" "$got" \
"47/0003 gem 1434 rule vid-filter vid 10 pri -1
47/0004 gem 1690 rule vid-filter vid 12 pri 5
47/0005 gem 1818 rule vid-filter vid 13 pri 4
47/0006 gem 1946 rule vid-filter vid 14 pri -1
47/0007 gem 1562 rule manual-add vid 11 pri 0
47/ffff gem 4095 rule manual-remove vid 11 pri 0"
got=$(rules isp1 transparent)
check "ISP1, transparent: every VID a filter, multicast as it comes" "$got" \
"47/0003 gem 1434 rule vid-filter vid 10 pri -1
47/0004 gem 1690 rule vid-filter vid 12 pri 5
47/0005 gem 1818 rule vid-filter vid 13 pri 4
47/0006 gem 1946 rule vid-filter vid 14 pri -1
47/0007 gem 1562 rule vid-filter vid 11 pri -1
47/ffff gem 4095 rule forward-all vid -1 pri -1"
got=$(grep -c 'manual vlan off (transparent)' /tmp/omcid-vlan-isp1-transparent.log)
check "and omcid says so at start" "$got" "1"

got=$(rules isp2 manual)
check "ISP2, manual tag on: VID 10 added upstream, multicast tag passed (attribute 16 type 0)" "$got" \
"47/0ffe gem 4094 rule manual-pass vid 10 pri 0
47/1002 gem 657 rule manual-add vid 10 pri 0"
got=$(rules isp2 transparent)
check "ISP2, transparent: forward-all, every tag passes both ways" "$got" \
"47/0ffe gem 4094 rule forward-all vid -1 pri -1
47/1002 gem 657 rule forward-all vid -1 pri -1"

# ---- the OLT's class 171 drives the tagging (issue #29) --------------------
#
# With VLAN_CFG_TYPE other than 1 the stock firmware applies the OLT's own
# extended-VLAN rule. The ISP2-shaped session (one unicast GEM behind a VEIP,
# a multicast GEM, no class 84) with its class 171 frames replaced by what a
# OLT of issue #29 provisions: instance 1 on the Ethernet UNI (association type 2,
# point 0x0101) whose table adds a VLAN to untagged frames and drops the
# single- and double-tagged default, and instance 2 on the multicast side
# (type 0x0a, point 0x0601) with the default drops only.
#
# The entries, as the table attribute carries them (docs, class 171):
#   untagged -> add VLAN 100 pri 0 tpid 0x8100   f8000000f8000000000f800000000324
#   ISP1's  -> add VLAN 1 pri 0                 f8000000f8000000000f80000000000c
DEF1=f8000000e8000000c00f8000000f8000
DEF2=e8000000e8000000c00f8000000f8000
# The same two defaults passing their frames unchanged (issue #302's OLT).
PASS1=f8000000e8000000000f8000000f8000
PASS2=e8000000e8000000000f8000000f8000
ADD100=f8000000f8000000000f800000000324
ADD1=f8000000f8000000000f80000000000c
ADD100P5=f8000000f8000000000f800000050324
ADD200=f8000000f8000000000f800000000644
ADD200ET=f8000000f8000001000f800000000644
COPYVID=f8000000f8000000000f800000008004
TAGGED=d8000000a8000000000f800000000324
# An EtherType on a tagged frame: C-VID 100 and PPPoE, translated to 1410.
TAGGEDET=f800000080320002400f800000082c14

tid=0
frame() {   # frame <cmd-byte> <class4> <inst4> <contents-hex>: one 48-byte frame
	tid=$((tid + 1))
	printf '%04x%s0a%s%s%s' "$tid" "$1" "$2" "$3" "$4" |
		awk '{ printf "%s", $0; for (i = length($0); i < 86; i++) printf "0"; print "2800000000" }'
}
set171() { frame 48 00ab "$1" "0400$2"; }

# session <entry>...: the isp2 session without its class 171 frames, then the
# two instances above with each <entry> set on instance 1 ("none": no 171).
session() {
	grep -v '^#' "$FIX/omci-session-isp2.txt" |
		awk 'substr($0, 7, 6) == "0a00ab" { next } { print }'
	if [ "$1" = none ]; then return; fi
	frame 44 00ab 0001 "020101"
	frame 48 00ab 0001 "3800810081000000"
	for e in "$@"; do set171 0001 "$e"; done
	frame 44 00ab 0002 "0a0601"
	frame 48 00ab 0002 "3800810081000000"
	set171 0002 "$DEF1"
	set171 0002 "$DEF2"
}

# store <type> <mode> -> /var/config/lastgood.xml, on the isp2 store (VID 10)
store() {
	sed -e "s/\"VLAN_CFG_TYPE\" Value=\"1\"/\"VLAN_CFG_TYPE\" Value=\"$1\"/" \
	    -e "s/\"VLAN_MANU_MODE\" Value=\"1\"/\"VLAN_MANU_MODE\" Value=\"$2\"/" \
	    "$FIX/omci-store-isp2.xml" > /var/config/lastgood.xml
}

# run171 <name> <phase-file>...: omcid with the store in place, each phase file
# injected after the previous one settled (the quiet second has rebuilt).
run171() {
	name=$1; shift
	log=/tmp/omcid-171-$name.log
	: > "$log"
	$Q respond/build/omcid -w 6 -c "$CAPS" > "$log" 2>&1 &
	pid=$!
	omcid_up "$log"
	for f in "$@"; do
		$Q cli/build/omcli --inject-file "$f" > /dev/null 2>&1
		settled "$log"
	done
	omcid_stop "$pid"
}

# rebuild <log> <n>: the rules of the n-th rebuild (0 = the last), sorted.
rebuild() {
	awk -v want="$2" '/\] 47\/[0-9a-f]+ gem [0-9]+ rule / { sub(/.*\] /, ""); cur = cur $0 "\n" }
	     /bridge connections rebuilt/ { n++; if (want == 0 || n == want) last = cur; cur = "" }
	     END { printf "%s", last }' "$1" | sort
}

TRANSPARENT="47/0ffe gem 4094 rule forward-all vid -1 pri -1
47/1002 gem 657 rule forward-all vid -1 pri -1"

# 1. The #29 table, type 0: VID 100 added upstream, removed from multicast.
store 0 0
session "$ADD100" "$DEF1" "$DEF2" > /tmp/s171-29.txt
run171 29 /tmp/s171-29.txt
got=$(rebuild /tmp/omcid-171-29.log 0)
check "#29, VLAN_CFG_TYPE 0: the OLT's VLAN 100 is the add-tag rule" "$got" \
"47/0ffe gem 4094 rule manual-pass vid 100 pri 0
47/1002 gem 657 rule manual-add vid 100 pri 0"
got=$(grep -c 'untagged frames get VLAN 100 pri 0 from the OLT' /tmp/omcid-171-29.log)
check "and the log says where the tag came from" "$got" "1"

# 2. Its priority is the table's.
session "$ADD100P5" "$DEF1" "$DEF2" > /tmp/s171-p5.txt
run171 p5 /tmp/s171-p5.txt
got=$(rebuild /tmp/omcid-171-p5.log 0 | sed -n 2p)
check "the OLT's priority 5 is kept" "$got" "47/1002 gem 657 rule manual-add vid 100 pri 5"

# 2b. The table of issue #302: VLAN 1 added to untagged frames, and the
#     single- and double-tagged defaults pass. Tagged frames (the router's
#     own VLAN) keep going through unchanged beside the add-tag rule; with
#     the #29 table above they do not, its defaults discard them.
session "$ADD1" "$PASS1" "$PASS2" > /tmp/s171-302.txt
run171 302 /tmp/s171-302.txt
got=$(rebuild /tmp/omcid-171-302.log 0)
check "#302, VLAN_CFG_TYPE 0, defaults pass: VLAN 1 added, tagged frames forwarded" "$got" \
"47/0ffe gem 4094 rule manual-pass vid 1 pri 0
47/1002 gem 657 rule manual-add vid 1 pri 0
47/1002 gem 657 rule tagged vid -1 pri -1"
session "$ADD1" > /tmp/s171-302b.txt
run171 302b /tmp/s171-302b.txt
got=$(rebuild /tmp/omcid-171-302b.log 0 | grep -c 'rule tagged')
check "no default rule in the table: tagged frames forwarded too" "$got" "1"

# 3. Manual mode wins: ISP1's table (VLAN 1, not its service VID) and the
#    #29 table both leave the stick's own VID 10.
for t in "$ADD1" "$ADD100"; do
	store 1 1
	session "$t" "$DEF1" "$DEF2" > /tmp/s171-man.txt
	run171 man /tmp/s171-man.txt
	got=$(rebuild /tmp/omcid-171-man.log 0)
	check "manual tag on (type 1, mode 1): VLAN_MANU_TAG_VID 10 wins over $t" "$got" \
"47/0ffe gem 4094 rule manual-pass vid 10 pri 0
47/1002 gem 657 rule manual-add vid 10 pri 0"
done
store 1 0
run171 trans /tmp/s171-man.txt
got=$(rebuild /tmp/omcid-171-trans.log 0)
check "transparent (type 1, mode 0): the OLT rule is not applied either" "$got" "$TRANSPARENT"

# 4. Shapes that are not applied stay transparent and say so, once.
store 0 0
for shape in "copy-vid:$COPYVID:the added VID is not a concrete" \
            "tagged:$TAGGED,$DEF1:a rule for tagged frames" \
            "tagged-etype:$TAGGEDET:a rule for tagged frames" \
            "noadd:$DEF1,$DEF2:no rule for untagged"; do
	sn=${shape%%:*}; rest=${shape#*:}; ents=${rest%%:*}; why=${rest#*:}
	# shellcheck disable=SC2046
	session $(echo "$ents" | tr , ' ') > /tmp/s171-bad.txt
	run171 "bad-$sn" /tmp/s171-bad.txt
	got=$(rebuild "/tmp/omcid-171-bad-$sn.log" 0)
	check "unsupported ($sn): transparent" "$got" "$TRANSPARENT"
	got=$(grep -c "ext vlan: OLT rule not applied ($why" "/tmp/omcid-171-bad-$sn.log")
	check "unsupported ($sn): logged once" "$got" "1"
done
session none > /tmp/s171-none.txt
run171 none /tmp/s171-none.txt
got=$(rebuild /tmp/omcid-171-none.log 0)
check "no class 171 at all: transparent" "$got" "$TRANSPARENT"
got=$(grep -c 'ext vlan' /tmp/omcid-171-none.log)
check "and nothing to log" "$got" "0"

# 4b. The added tag named by the Output TPID attribute (treatment TPID code
# 6, DEI 0) with Output TPID 0x8100: the same tag, applied.
store 0 0
session "f8000000f8000000000f000300000966" "$DEF1" "$DEF2" > /tmp/s171-t6.txt
run171 t6 /tmp/s171-t6.txt
got=$(rebuild /tmp/omcid-171-t6.log 0 | sed -n 2p)
check "output TPID 0x8100, DEI 0: VLAN 300 added" "$got" "47/1002 gem 657 rule manual-add vid 300 pri 0"

# 5. The table changes under a running omcid: Set, then Delete, each rebuilds.
session "$ADD100" "$DEF1" "$DEF2" > /tmp/s171-a.txt
set171 0001 "$ADD200" > /tmp/s171-b.txt
frame 46 00ab 0001 "" > /tmp/s171-c.txt
run171 live /tmp/s171-a.txt /tmp/s171-b.txt /tmp/s171-c.txt
got=$(rebuild /tmp/omcid-171-live.log 1 | sed -n 2p)
check "Create/Set: the table says VLAN 100" "$got" "47/1002 gem 657 rule manual-add vid 100 pri 0"
got=$(rebuild /tmp/omcid-171-live.log 2 | sed -n 2p)
check "Set on the table: the rule follows to VLAN 200" "$got" "47/1002 gem 657 rule manual-add vid 200 pri 0"
got=$(rebuild /tmp/omcid-171-live.log 0 | sed -n 2p)
check "Delete of the instance: back to transparent" "$got" "47/1002 gem 657 rule forward-all vid -1 pri -1"

# 5b. A Delete of the 802.1p mapper alone rebuilds as well: the bridge port
# 0x1002 names a mapper that is gone and keeps no rule. Before, the rules of
# the last rebuild stayed until another change marked the bridge plan.
session none > /tmp/s130-a.txt
frame 46 0082 1002 "" > /tmp/s130-b.txt
run171 del130-before /tmp/s130-a.txt
got=$(rebuild /tmp/omcid-171-del130-before.log 0 | grep -c '^47/1002 ')
check "before the mapper Delete: the bridge port has rules" "$([ "$got" -gt 0 ] && echo yes)" "yes"
run171 del130 /tmp/s130-a.txt /tmp/s130-b.txt
got=$(rebuild /tmp/omcid-171-del130.log 0 | grep -c '^47/1002 ')
check "Delete of the mapper: the last rebuild has no rule on its port" "$got" "0"

sed 's/"VLAN_MANU_MODE" Value="1"/"VLAN_MANU_MODE" Value="0"/' \
	"$FIX/omci-store-isp2.xml" > /tmp/store-transparent.xml
: > /tmp/omcid-vlan-cli.log
$Q respond/build/omcid -w 6 > /tmp/omcid-vlan-cli.log 2>&1 &
pid=$!
omcid_up /tmp/omcid-vlan-cli.log
got=$($Q cli/build/omcli vlan "$FIX/omci-store-isp2.xml" 2>&1 | sed -n '6p')
check "omcli vlan: the manual tag is stick tags" "$got" \
      "handling    stick tags: vid 10 added to untagged frames"
got=$($Q cli/build/omcli vlan /tmp/store-transparent.xml 2>&1 | sed -n '6p')
check "omcli vlan: mode 0 is transparent" "$got" \
      "handling    transparent: no tag added or removed, the router tags"
# Every combination of type and mode (odi-oss #526: type 0 with mode 1 used to
# say "manual tagging on" and "transparent" while the OLT rules were built).
vstore() { # <name> <type> <mode> [drop-pri]
	sed -e "s/\"VLAN_CFG_TYPE\" Value=\"1\"/\"VLAN_CFG_TYPE\" Value=\"$2\"/" \
	    -e "s/\"VLAN_MANU_MODE\" Value=\"1\"/\"VLAN_MANU_MODE\" Value=\"$3\"/" \
	    "$FIX/omci-store-isp2.xml" > "/tmp/store-vlan-$1.xml"
	[ -z "${4:-}" ] || sed -i '/VLAN_MANU_TAG_PRI/d' "/tmp/store-vlan-$1.xml"
}
OLTH="handling    OLT rules: the tagging the OLT provisions (class 171, or class 78) applies; none provisioned is transparent (omcli services)"
vstore t0m1 0 1
check "omcli vlan, type 0 mode 1: the mode is not used" \
      "$($Q cli/build/omcli vlan /tmp/store-vlan-t0m1.xml 2>&1 | sed -n '1p')" \
      "vlan mode   1 (not used: VLAN_CFG_TYPE is not 1)"
check "omcli vlan, type 0 mode 1: no manual tag applied" \
      "$($Q cli/build/omcli vlan /tmp/store-vlan-t0m1.xml 2>&1 | sed -n '5p' | cut -c1-23)" \
      "manual tag  not applied"
check "omcli vlan, type 0 mode 1: the OLT rules are in charge" \
      "$($Q cli/build/omcli vlan /tmp/store-vlan-t0m1.xml 2>&1 | sed -n '6p')" "$OLTH"
vstore t0m0 0 0
check "omcli vlan, type 0 mode 0: the OLT rules are in charge" \
      "$($Q cli/build/omcli vlan /tmp/store-vlan-t0m0.xml 2>&1 | sed -n '6p')" "$OLTH"
vstore t2m1 2 1
check "omcli vlan, type 2 mode 1: the OLT rules are in charge" \
      "$($Q cli/build/omcli vlan /tmp/store-vlan-t2m1.xml 2>&1 | sed -n '6p')" "$OLTH"
vstore t2m0 2 0
check "omcli vlan, type 2 mode 0: the OLT rules are in charge" \
      "$($Q cli/build/omcli vlan /tmp/store-vlan-t2m0.xml 2>&1 | sed -n '6p')" "$OLTH"
check "omcli vlan, type 2 mode 0: the mode is not used" \
      "$($Q cli/build/omcli vlan /tmp/store-vlan-t2m0.xml 2>&1 | sed -n '1p')" \
      "vlan mode   0 (not used: VLAN_CFG_TYPE is not 1)"
# A mode other than 0 and 1 is no manual tag: the mode line and the handling
# line must agree (mode 2 used to read "manual tagging on" beside "transparent").
vstore t1m2 1 2
check "omcli vlan, type 1 mode 2: the mode line says off" \
      "$($Q cli/build/omcli vlan /tmp/store-vlan-t1m2.xml 2>&1 | sed -n '1p')" \
      "vlan mode   2 (manual tagging off)"
check "omcli vlan, type 1 mode 2: transparent" \
      "$($Q cli/build/omcli vlan /tmp/store-vlan-t1m2.xml 2>&1 | sed -n '6p')" \
      "handling    transparent: no tag added or removed, the router tags"
vstore t1m1 1 1
check "omcli vlan, type 1 mode 1: the mode line says on" \
      "$($Q cli/build/omcli vlan /tmp/store-vlan-t1m1.xml 2>&1 | sed -n '1p')" \
      "vlan mode   1 (manual tagging on)"
vstore t1m1np 1 1 drop
check "omcli vlan, type 1 mode 1 without a pri: transparent, and says what is missing" \
      "$($Q cli/build/omcli vlan /tmp/store-vlan-t1m1np.xml 2>&1 | sed -n '6p')" \
      "handling    transparent: mode 1 needs a vid and a pri to tag; no tag added or removed, the OLT rules are not read with type 1"
vstore t1m0 1 0
check "omcli vlan, type 1 mode 0: the mode line says off" \
      "$($Q cli/build/omcli vlan /tmp/store-vlan-t1m0.xml 2>&1 | sed -n '1p')" \
      "vlan mode   0 (manual tagging off)"
omcid_stop "$pid"

# ---- the whole table: one rule per entry, whatever the shape ----------------
#
# Where the single untagged-add shape above is not what the OLT provisions,
# each entry of class 171 becomes its own bridge rule (respond/apply_bridge.c,
# ev_build()); the table is applied whole or not at all. "ext-vlan" lines are
# the rules of the entries, vid and pri what the rule matches (-1: not examined);
# "untagged" and "forward-all" are what the class 84 side leaves: no tagged
# pass-through once the single-tag default rule of the table discards, untagged frames
# passed unless an entry handles them.
#
# The entries, worked out with the layout of class 171 (src/omci/extvlan.h):
TRANS410=f800000080cd0000400f800000082c14   # C-VID 410 -> 1410, priority kept
SPLIT0=f800000000cd0000400f800000082c14     # the same for priority 0 only
SPLIT5=f800000050cd0000400f800000082c14
SPLIT6=f800000060cd0000400f800000082c14
PRIREMAP=f800000030320000400f800000058004   # (VID 100, pri 3) -> priority 5, VID kept
SPUSH=f800000080320000000f800000030646      # C-VID 100: S-VID 200 pri 3 pushed (Output TPID 0x88a8)
SPOP=8064000088000000400f8000000f8000       # S-VID 200 over a C-tag: S-tag popped (Input TPID 0x88a8)
UNTAG_S=f8000000f8000000000f800000030966    # untagged: S-VID 300 pri 3 added
POPANY=f800000088000000400f8000000f8000     # any single tag removed: no way back

# sessionx <input tpid> <output tpid> <entry>...: as session(), with the TPIDs
# of instance 1 and DsMode 0, or the two hex digits in $DSM.
sessionx() {
	in=$1; out=$2; shift 2
	grep -v '^#' "$FIX/omci-session-isp2.txt" |
		awk 'substr($0, 7, 6) == "0a00ab" { next } { print }'
	frame 44 00ab 0001 "020101"
	frame 48 00ab 0001 "3800${in}${out}${DSM:-00}"
	for e in "$@"; do set171 0001 "$e"; done
	frame 44 00ab 0002 "0a0601"
	frame 48 00ab 0002 "3800810081000000"
	set171 0002 "$DEF1"
	set171 0002 "$DEF2"
}

store 0 0
sessionx 8100 8100 "$TRANS410" "$DEF1" "$DEF2" > /tmp/s171-t.txt
run171 ev-trans /tmp/s171-t.txt
got=$(rebuild /tmp/omcid-171-ev-trans.log 0)
check "class 171, translation 410 -> 1410 and the default discards: its own rule, untagged passes, tagged does not" "$got" \
"47/0ffe gem 4094 rule forward-all vid -1 pri -1
47/1002 gem 657 rule ext-vlan vid 410 pri -1
47/1002 gem 657 rule untagged vid -1 pri -1"
got=$(grep -c 'OLT rule not applied' /tmp/omcid-171-ev-trans.log)
check "and nothing is said about a rule not applied" "$got" "0"

sessionx 8100 8100 "$TRANS410" > /tmp/s171-t2.txt
run171 ev-trans-pass /tmp/s171-t2.txt
got=$(rebuild /tmp/omcid-171-ev-trans-pass.log 0)
check "no default rule: the translation, and everything else forwarded" "$got" \
"47/0ffe gem 4094 rule forward-all vid -1 pri -1
47/1002 gem 657 rule ext-vlan vid 410 pri -1
47/1002 gem 657 rule forward-all vid -1 pri -1"

sessionx 8100 8100 "$SPLIT0" "$SPLIT5" "$SPLIT6" "$DEF1" "$DEF2" > /tmp/s171-v.txt
run171 ev-vec /tmp/s171-v.txt
got=$(rebuild /tmp/omcid-171-ev-vec.log 0)
check "the operator vector: one VID, priorities 0, 5 and 6, three rules" "$got" \
"47/0ffe gem 4094 rule forward-all vid -1 pri -1
47/1002 gem 657 rule ext-vlan vid 410 pri 0
47/1002 gem 657 rule ext-vlan vid 410 pri 5
47/1002 gem 657 rule ext-vlan vid 410 pri 6
47/1002 gem 657 rule untagged vid -1 pri -1"

sessionx 8100 8100 "$PRIREMAP" "$DEF1" "$DEF2" > /tmp/s171-p.txt
run171 ev-pri /tmp/s171-p.txt
got=$(rebuild /tmp/omcid-171-ev-pri.log 0 | grep ext-vlan)
check "a priority remap on a VID: the filter names both" "$got" "47/1002 gem 657 rule ext-vlan vid 100 pri 3"

sessionx 8100 88a8 "$SPUSH" "$DEF1" "$DEF2" > /tmp/s171-s.txt
run171 ev-spush /tmp/s171-s.txt
got=$(rebuild /tmp/omcid-171-ev-spush.log 0 | grep ext-vlan)
check "an S-tag pushed in front of C-VID 100 (Output TPID 0x88a8)" "$got" "47/1002 gem 657 rule ext-vlan vid 100 pri -1"

sessionx 88a8 8100 "$SPOP" "$DEF1" "$DEF2" > /tmp/s171-o.txt
run171 ev-spop /tmp/s171-o.txt
got=$(rebuild /tmp/omcid-171-ev-spop.log 0 | grep ext-vlan)
check "an S-tag popped (Input TPID 0x88a8): the match is the S-VID" "$got" "47/1002 gem 657 rule ext-vlan vid 200 pri -1"

sessionx 8100 88a8 "$UNTAG_S" "$DEF1" "$DEF2" > /tmp/s171-u.txt
run171 ev-untag-s /tmp/s171-u.txt
got=$(rebuild /tmp/omcid-171-ev-untag-s.log 0)
check "untagged frames get an S-tag: the entry is the untagged rule, the pass-through is gone" "$got" \
"47/0ffe gem 4094 rule forward-all vid -1 pri -1
47/1002 gem 657 rule ext-vlan vid -1 pri -1"

sessionx 8100 8100 "$POPANY" "$DEF1" "$DEF2" > /tmp/s171-pa.txt
run171 ev-popany /tmp/s171-pa.txt
got=$(rebuild /tmp/omcid-171-ev-popany.log 0 | grep ext-vlan)
check "every single tag removed: applied upstream (no rule comes back down), matching any VID" "$got" \
"47/1002 gem 657 rule ext-vlan vid -1 pri -1"

# One entry the classifier cannot carry out stops the whole table, and the log
# says which one and why.
sessionx 8100 8100 "$TRANS410" "$TAGGEDET" "$DEF1" > /tmp/s171-bad.txt
run171 ev-bad /tmp/s171-bad.txt
got=$(rebuild /tmp/omcid-171-ev-bad.log 0)
check "an entry with an EtherType filter on tagged frames: the table is not applied" "$got" "$TRANSPARENT"
got=$(grep -c 'ext vlan 171/0001 entry 1: OLT rule not applied (an EtherType filter on tagged frames), transparent' /tmp/omcid-171-ev-bad.log)
check "and the log names entry and reason, once" "$got" "1"

# A table longer than omcid reads is refused whole, never read in part. New
# entries go at the head of the list, so the ones a cap leaves out are those
# written first: here the default discards, written before eleven
# translations (VID 401..411 -> 1401..1411). Thirteen entries are read whole,
# and the single-tag default discards the tagged frames no entry names.
# xlate <first> <last>: one translation entry per VID, VID + 1000 out.
xlate() {
	v=$1
	while [ "$v" -le "$2" ]; do
		printf 'f8000000%08x400f8000%08x ' $((0x80000000 | v << 15)) $((0x80004 | (v + 1000) << 3))
		v=$((v + 1))
	done
}
# shellcheck disable=SC2046
sessionx 8100 8100 "$DEF1" "$DEF2" $(xlate 401 411) > /tmp/s171-13.txt
run171 ev-13 /tmp/s171-13.txt
got=$(rebuild /tmp/omcid-171-ev-13.log 0)
check "thirteen entries, the default discards written first: all applied" "$got" \
"47/0ffe gem 4094 rule forward-all vid -1 pri -1
47/1002 gem 657 rule ext-vlan vid 401 pri -1
47/1002 gem 657 rule ext-vlan vid 402 pri -1
47/1002 gem 657 rule ext-vlan vid 403 pri -1
47/1002 gem 657 rule ext-vlan vid 404 pri -1
47/1002 gem 657 rule ext-vlan vid 405 pri -1
47/1002 gem 657 rule ext-vlan vid 406 pri -1
47/1002 gem 657 rule ext-vlan vid 407 pri -1
47/1002 gem 657 rule ext-vlan vid 408 pri -1
47/1002 gem 657 rule ext-vlan vid 409 pri -1
47/1002 gem 657 rule ext-vlan vid 410 pri -1
47/1002 gem 657 rule ext-vlan vid 411 pri -1
47/1002 gem 657 rule untagged vid -1 pri -1"
got=$(grep -c 'OLT rule not applied' /tmp/omcid-171-ev-13.log)
check "and nothing is said about a rule not applied" "$got" "0"

# Thirty-five entries, one past what omcid reads: the table is not applied,
# and the log says so, once.
# shellcheck disable=SC2046
sessionx 8100 8100 "$DEF1" "$DEF2" $(xlate 401 433) > /tmp/s171-35.txt
run171 ev-35 /tmp/s171-35.txt
got=$(rebuild /tmp/omcid-171-ev-35.log 0)
check "thirty-five entries: the table is not applied" "$got" "$TRANSPARENT"
got=$(grep -c 'ext vlan 171/0001 entry 34: OLT rule not applied (more entries than omcid keeps), transparent' /tmp/omcid-171-ev-35.log)
check "and the log says why, once" "$got" "1"

# ---- the EtherType of untagged frames ---------------------------------------
#
# IPoE, PPPoE (two EtherTypes, so two rules) and ARP each to its own VLAN, and
# the untagged frames of any other EtherType to VID 1: the rules that name one
# are sent first and the last one is "the rest", which the switch places
# after them. The way back is by VID, sent once for an entry.
PPPOE201=f8000000f8000002000f80000000064c
ARP202=f8000000f8000003000f800000000654
sessionx 8100 8100 "$ADD200ET" "$PPPOE201" "$ARP202" "$ADD1" "$DEF1" "$DEF2" > /tmp/s171-et.txt
run171 ev-et /tmp/s171-et.txt
got=$(rebuild /tmp/omcid-171-ev-et.log 0)
check "IPoE, PPPoE and ARP of untagged frames each to a VLAN, and the rest to VID 1" "$got" \
"47/0ffe gem 4094 rule forward-all vid -1 pri -1
47/1002 gem 657 rule ext-vlan ethertype vid -1 pri -1
47/1002 gem 657 rule ext-vlan ethertype vid -1 pri -1
47/1002 gem 657 rule ext-vlan ethertype vid -1 pri -1
47/1002 gem 657 rule ext-vlan ethertype vid -1 pri -1
47/1002 gem 657 rule ext-vlan vid -1 pri -1"
got=$(grep -c 'OLT rule not applied' /tmp/omcid-171-ev-et.log)
check "and nothing is said about a rule not applied" "$got" "0"

# The same table with no default rule: single-tagged frames pass, and the
# GEM-side port (no class 84: "forward everything") keeps a rule for them.
# An entry that names no EtherType handles the untagged frames, so that rule
# is "tagged", never forward-all: forward-all goes in after the table rules, in the bottom
# region, where the later row wins, and so took the untagged frames from the
# rule for the rest of them and sent them up untagged
# (test/odi_switch_bdgconn_extvlan_test.c, "the class 84 rule beside a table
# rule for untagged frames").
sessionx 8100 8100 "$ADD200ET" "$PPPOE201" "$ARP202" "$ADD1" > /tmp/s171-etpass.txt
run171 ev-etpass /tmp/s171-etpass.txt
got=$(rebuild /tmp/omcid-171-ev-etpass.log 0)
check "EtherType table, no default rule: tagged frames pass beside it, the untagged ones keep the table rules" "$got" \
"47/0ffe gem 4094 rule forward-all vid -1 pri -1
47/1002 gem 657 rule ext-vlan ethertype vid -1 pri -1
47/1002 gem 657 rule ext-vlan ethertype vid -1 pri -1
47/1002 gem 657 rule ext-vlan ethertype vid -1 pri -1
47/1002 gem 657 rule ext-vlan ethertype vid -1 pri -1
47/1002 gem 657 rule ext-vlan vid -1 pri -1
47/1002 gem 657 rule tagged vid -1 pri -1"
# A table with no EtherType entry gets the same: the untagged rule is then in
# the ordered region, ahead of any bottom row, so nothing changes for a frame.
sessionx 8100 8100 "$TRANS410" "$ADD1" > /tmp/s171-addpass.txt
run171 ev-addpass /tmp/s171-addpass.txt
got=$(rebuild /tmp/omcid-171-ev-addpass.log 0)
check "a translation and an untagged add, no default rule: tagged frames pass beside them" "$got" \
"47/0ffe gem 4094 rule forward-all vid -1 pri -1
47/1002 gem 657 rule ext-vlan vid -1 pri -1
47/1002 gem 657 rule ext-vlan vid 410 pri -1
47/1002 gem 657 rule tagged vid -1 pri -1"
# A table whose entries for untagged frames all name an EtherType (PPPoE
# only) has no rule for the untagged frames of the other EtherTypes: the
# port keeps forward-all, behind the EtherType rows (second layout), and
# those frames pass as they come, as the G.988 default rule passes them.
sessionx 8100 8100 "$PPPOE201" > /tmp/s171-pppoepass.txt
run171 ev-pppoepass /tmp/s171-pppoepass.txt
got=$(rebuild /tmp/omcid-171-ev-pppoepass.log 0)
check "untagged PPPoE to a VLAN, no other untagged entry, no default rule: forward-all for the rest" "$got" \
"47/0ffe gem 4094 rule forward-all vid -1 pri -1
47/1002 gem 657 rule ext-vlan ethertype vid -1 pri -1
47/1002 gem 657 rule ext-vlan ethertype vid -1 pri -1
47/1002 gem 657 rule forward-all vid -1 pri -1"

# ---- the priority from the DSCP (issue #526) --------------------------------
#
# The table an OLT of issue #526 provisions on the Ethernet UNI (DsMode 0):
#   0  single tag, VID 0, any priority   replace with VID 2, priority kept
#   1  double-tag default                discard
#   2  single-tag default                discard
#   3  untagged                          add VID 2, priority 0
#   4  untagged, IPoE                    add VID 2, priority from the DSCP
# Entry 4 used to refuse the whole table ("a priority taken from the DSCP").
VID0TO2=f800000080000000400f800000080014
ADD2=f8000000f8000000000f800000000014
ADD2DSCP=f8000000f8000001000f8000000a0014
sessionx 8100 8100 "$VID0TO2" "$DEF2" "$DEF1" "$ADD2" "$ADD2DSCP" > /tmp/s171-dscp.txt
run171 ev-dscp /tmp/s171-dscp.txt
got=$(rebuild /tmp/omcid-171-ev-dscp.log 0)
check "the #526 table: every entry with a rule is applied, the DSCP one too" "$got" \
"47/0ffe gem 4094 rule forward-all vid -1 pri -1
47/1002 gem 657 rule ext-vlan ethertype pri-from-dscp vid -1 pri -1
47/1002 gem 657 rule ext-vlan vid -1 pri -1
47/1002 gem 657 rule ext-vlan vid 0 pri -1"
got=$(grep -c 'OLT rule not applied' /tmp/omcid-171-ev-dscp.log)
check "and nothing is said about a rule not applied" "$got" "0"

# ---- an entry that discards ---------------------------------------------------
#
# A discard of VID 20 and a translation of VID 20 priority 5: the ACL decides
# before the classifier, so the discard leaves priority 5 out and is one rule
# per priority left.
DROP20=f8000000800a0000c00f8000000f8000
TRANS20P5=f8000000500a0000400f800000082c14
PRIONLY3=f800000038000000400f800000082c14
DROP30P2=f8000000200f0000c00f8000000f8000
sessionx 8100 8100 "$TRANS20P5" "$DROP20" "$DEF1" "$DEF2" > /tmp/s171-dr.txt
run171 ev-drop /tmp/s171-dr.txt
got=$(rebuild /tmp/omcid-171-ev-drop.log 0 | grep ext-vlan)
check "a discard of VID 20 beside a translation of priority 5: the discard names the other seven priorities" "$got" \
"47/1002 gem 657 rule ext-vlan discard vid 20 pri 0
47/1002 gem 657 rule ext-vlan discard vid 20 pri 1
47/1002 gem 657 rule ext-vlan discard vid 20 pri 2
47/1002 gem 657 rule ext-vlan discard vid 20 pri 3
47/1002 gem 657 rule ext-vlan discard vid 20 pri 4
47/1002 gem 657 rule ext-vlan discard vid 20 pri 6
47/1002 gem 657 rule ext-vlan discard vid 20 pri 7
47/1002 gem 657 rule ext-vlan vid 20 pri 5"
sessionx 8100 8100 "$DROP20" "$DROP30P2" "$DEF1" "$DEF2" > /tmp/s171-dr2.txt
run171 ev-drop2 /tmp/s171-dr2.txt
got=$(rebuild /tmp/omcid-171-ev-drop2.log 0 | grep ext-vlan)
check "discards alone: VID 20 of any priority is one rule, VID 30 priority 2 another" "$got" \
"47/1002 gem 657 rule ext-vlan discard vid 20 pri -1
47/1002 gem 657 rule ext-vlan discard vid 30 pri 2"
sessionx 8100 8100 "$PRIONLY3" "$DROP20" "$DEF1" "$DEF2" > /tmp/s171-dr3.txt
run171 ev-drop3 /tmp/s171-dr3.txt
got=$(rebuild /tmp/omcid-171-ev-drop3.log 0)
check "a discard of a VID beside a rule on one priority of any VID: nothing orders them, the table is not applied" "$got" "$TRANSPARENT"
got=$(grep -c 'OLT rule not applied (a discard and a priority-only rule that overlap), transparent' /tmp/omcid-171-ev-drop3.log)
check "and the log says why, once" "$got" "1"

# A line on the manual tag never reads the table: the rules are the same with
# a translation in it.
store 1 1
sessionx 8100 8100 "$TRANS410" "$DEF1" "$DEF2" > /tmp/s171-m.txt
run171 ev-man /tmp/s171-m.txt
got=$(rebuild /tmp/omcid-171-ev-man.log 0)
check "manual tag on (type 1, mode 1): the table is not read" "$got" \
"47/0ffe gem 4094 rule manual-pass vid 10 pri 0
47/1002 gem 657 rule manual-add vid 10 pri 0"
store 0 0

# ---- priorities split over two GEM ports -------------------------------------
#
# A mapper (class 130) that sends priorities 0-3 to one GEM port and 4-7 to
# another, on a bridge port of TPType 3. An entry that keeps the
# priority of the frame has to become a rule per priority, each on the port that carries it.
split_frames() {
	frame 44 010c 0003 "03e8800003800700000008"     # GEM CTP: port 1000
	frame 44 010a 1003 "00030510020000000200"       # GEM IW TP -> CTP 3, the mapper 0x1002
	frame 48 0082 1002 "07801003100310031003"       # priorities 4-7 to IW TP 0x1003
}
{
	sessionx 8100 8100 "$TRANS410" "$DEF1" "$DEF2"
	split_frames
} > /tmp/s171-split.txt
run171 ev-split /tmp/s171-split.txt
got=$(rebuild /tmp/omcid-171-ev-split.log 0 | grep ext-vlan)
check "a priority-keeping rule on a split mapper: one rule per priority, on its GEM port" "$got" \
"47/1002 gem 1000 rule ext-vlan vid 410 pri 4
47/1002 gem 1000 rule ext-vlan vid 410 pri 5
47/1002 gem 1000 rule ext-vlan vid 410 pri 6
47/1002 gem 1000 rule ext-vlan vid 410 pri 7
47/1002 gem 657 rule ext-vlan vid 410 pri 0
47/1002 gem 657 rule ext-vlan vid 410 pri 1
47/1002 gem 657 rule ext-vlan vid 410 pri 2
47/1002 gem 657 rule ext-vlan vid 410 pri 3"
{
	sessionx 8100 8100 "$SPLIT5" "$DEF1" "$DEF2"
	split_frames
} > /tmp/s171-split5.txt
run171 ev-split5 /tmp/s171-split5.txt
got=$(rebuild /tmp/omcid-171-ev-split5.log 0 | grep ext-vlan)
check "a rule that names priority 5 goes up the GEM port that carries 5, and only that" "$got" \
"47/1002 gem 1000 rule ext-vlan vid 410 pri 5"

# The simple add-tag shortcut uses bp_rules, not ev_for_port. Its tagged
# fallback must retain the whole mapper mask, and untagged priority 5
# belongs only to GEM 1000. Parse real emitted descriptors below.
store 0 0
{
	session "$ADD100P5" "$PASS1" "$PASS2"
	split_frames
} > /tmp/s171-fallback-split.txt
run171 fallback-split /tmp/s171-fallback-split.txt
if python3 - /tmp/omcid-171-fallback-split.log <<'PYTEST'
import re, struct, sys
rules = []
current = []
meta = None
words = []
for line in open(sys.argv[1]):
    m = re.search(r'\[dry\] serv \d+ ingress [0-9a-f]+ gem (\d+) dir (\d+)', line)
    if m:
        meta = tuple(map(int, m.groups()))
        words = []
    m = re.match(r'   [0-9a-f]{3}  ([0-9a-f]{32})', line)
    if m and meta:
        words.extend(struct.unpack('>4I', bytes.fromhex(m[1])))
        if len(words) == 40:
            current.append((meta, words))
            meta = None
    if 'bridge connections rebuilt' in line:
        rules, current = current, []
seen = {657: set(), 1000: set()}
untagged = {657: 0, 1000: 0}
inverse = False
for (gem, direction), w in rules:
    if gem == 657 and direction == 2 and w[9] == 7:
        inverse |= w[14] == 100 and w[13] == 5 and w[25] == 2
    if gem not in seen or not direction & 1:
        continue
    # inner_mode is byte 68, inner priority is byte 52.
    mode, pri = w[17], w[13]
    if mode & 4:
        untagged[gem] += 1
    else:
        assert mode & 16, (gem, 'unqualified upstream rule')
        seen[gem].add(pri)
assert seen == {657: {0, 1, 2, 3}, 1000: {4, 5, 6, 7}}, seen
assert untagged == {657: 0, 1000: 1}, untagged
assert inverse, "missing downstream inverse on the non-owner target"
PYTEST
then
	echo "ok    fallback split: tagged priorities stay on their GEM, untagged priority 5 has one owner"
else
	echo "FAIL  fallback split: mapper separation lost"
	fail=$((fail + 1))
fi

# dryblock <log>: the descriptors of the last rebuild, as the dry run prints
# them. The offset is spelled out as three classes: the mawk of the test
# image (1.3.4 20200120) does not match a {3} interval, so with it only
# the header lines were compared.
dryblock() {
	awk '/\[dry\] (serv|47\/)|^   [0-9a-f][0-9a-f][0-9a-f]  / { cur = cur $0 "\n" }
	     /bridge connections rebuilt/ { last = cur; cur = "" }
	     END { printf "%s", last }' "$1"
}

# The other rule kinds on the same split mapper, read from the descriptors
# the dry run prints. fbrules <log>: one line per descriptor of the last
# rebuild on GEM 657 or 1000, "<gem> <us|ds|bi> <filter>", sorted. inner_mode
# is word 17, the inner priority word 13 and the inner VID word 14.
cat > /tmp/fbrules.py <<'PYRULES'
import re, struct, sys
rules, current, meta, words = [], [], None, []
for line in open(sys.argv[1]):
    m = re.search(r'\[dry\] serv \d+ ingress [0-9a-f]+ gem (\d+) dir (\d+)', line)
    if m:
        meta, words = tuple(map(int, m.groups())), []
    m = re.match(r'   [0-9a-f]{3}  ([0-9a-f]{32})', line)
    if m and meta:
        words.extend(struct.unpack('>4I', bytes.fromhex(m[1])))
        if len(words) == 40:
            current.append((meta, words))
            meta = None
    if 'bridge connections rebuilt' in line:
        rules, current = current, []
out = []
for (gem, direction), w in rules:
    if gem not in (657, 1000):
        continue
    mode = w[17]
    if mode & 4:
        f = 'untagged'
    else:
        f = ' '.join(x for x in ('vid %d' % w[14] if mode & 8 else '',
                                 'pri %d' % w[13] if mode & 16 else '') if x) or 'tagged'
    out.append('%d %s %s' % (gem, {1: 'us', 2: 'ds', 3: 'bi'}[direction], f))
print('\n'.join(sorted(out)))
PYRULES
fbrules() { python3 /tmp/fbrules.py "$1"; }

# Three entries that tag alike (odi-oss #560, the bytes that OLT sent): VID 0
# (priority-tagged), VID 1033 and untagged frames all leave with VID 1033 pri 0.
# Their downstream rules all match VID 1033 and the first one sent wins, so
# the VID 0 entry, sent first, gave the router VID 0 frames. It now has no
# downstream rule: VID 1033 frames come back as the VID 1033 entry says, with
# that VID.
PT1033=f800000080005000402f00000000204a
ID1033=f80000008204d000402f00000000204a
UT1033=f8000000f204d000002f00000000204a
# In the order that OLT set them: the defaults and an untagged discard, a
# delete of the VID 0 entry, then the three.
sessionx 8100 8100 f8000000e8005000c00f0000000f8002 e8005000e8000000c00f0000000f8003 \
	f8000000f204d000c00f0000000f204a f800000080005000ffffffffffffffff \
	"$ID1033" "$UT1033" "$PT1033" > /tmp/s171-pt.txt
run171 ev-pt /tmp/s171-pt.txt
got=$(rebuild /tmp/omcid-171-ev-pt.log 0 | grep ext-vlan)
check "VID 0, VID 1033 and untagged all to VID 1033: three upstream rules" "$got" \
"47/1002 gem 657 rule ext-vlan vid -1 pri -1
47/1002 gem 657 rule ext-vlan vid 0 pri -1
47/1002 gem 657 rule ext-vlan vid 1033 pri -1"
got=$(fbrules /tmp/omcid-171-ev-pt.log | grep ' ds ')
check "two downstream rules, both on VID 1033: none for the VID 0 entry" "$got" \
"657 ds vid 1033 pri 0
657 ds vid 1033 pri 0"
# The first downstream descriptor of the port is the one the switch applies:
# the VID 1033 entry, which puts VID 1033 back.
got=$(awk '/ gem 657 rule ext-vlan / { r = $0 }
	   / serv [0-9]+ ingress [0-9a-f]+ gem 657 dir 2/ { print r; exit }' /tmp/omcid-171-ev-pt.log |
	sed 's/^ *\[dry\] //')
check "the first downstream rule of the port is the VID 1033 entry" "$got" \
"47/1002 gem 657 rule ext-vlan vid 1033 pri -1"
got=$(grep -c 'ext vlan 171/0001 entry 0: no downstream rule for priority-tagged frames, entry 1 undoes the same tag' /tmp/omcid-171-ev-pt.log)
check "and the log says so" "$got" "1"

# G.988 orders the table by its filter fields, so the order the OLT sets the
# three entries in must not change what is built. Without the untagged discard
# that the real session sets first (which the untagged entry would replace in
# its place), all six orders of the three entries: in each the first
# downstream rule of the port is the VID 1033 entry (tagged frames come back
# tagged), never the untagged entry (which would strip the tag again).
for ord in "ID UT PT" "ID PT UT" "UT ID PT" "UT PT ID" "PT ID UT" "PT UT ID"; do
	set --
	for k in $ord; do
		case $k in ID) set -- "$@" "$ID1033";; UT) set -- "$@" "$UT1033";; PT) set -- "$@" "$PT1033";; esac
	done
	sessionx 8100 8100 f8000000e8005000c00f0000000f8002 e8005000e8000000c00f0000000f8003 \
		f800000080005000ffffffffffffffff "$@" > /tmp/s171-ord.txt
	tag=$(echo "$ord" | tr -d ' ')
	rm -f /var/run/omcid-mib.snap /var/run/omcid-resume-decision
	run171 "ord-$tag" /tmp/s171-ord.txt
	got=$(awk '/ gem 657 rule ext-vlan / { r = $0 }
		   / serv [0-9]+ ingress [0-9a-f]+ gem 657 dir 2/ { print r; exit }' "/tmp/omcid-171-ord-$tag.log" |
		sed 's/^ *\[dry\] //')
	check "table set in the order $ord: the first downstream rule is the VID 1033 entry" "$got" \
"47/1002 gem 657 rule ext-vlan vid 1033 pri -1"
done

# DsMode (odi-oss #562): the add-tag rule built for the one shape (VID 100
# added to untagged frames) takes the tag off downstream, which only the
# inverse modes say (0, and 2 and 5, which add what is discarded). Any other
# DsMode is left to the rule-by-rule path, which follows it: 1 and 8 have no
# downstream rule, 3 and 4 one that matches less.
store 0 0
for want in "00:manual-add vid 100 pri 0:0" "02:manual-add vid 100 pri 0:0" \
	    "05:manual-add vid 100 pri 0:0" "01:ext-vlan vid -1 pri -1:0" \
	    "03:ext-vlan vid -1 pri -1:1" "04:ext-vlan vid -1 pri -1:1" \
	    "08:ext-vlan vid -1 pri -1:0"; do
	dsm=${want%%:*}; rest=${want#*:}; rule=${rest%%:*}; nds=${rest#*:}
	DSM=$dsm sessionx 8100 8100 "$ADD100" "$DEF1" "$DEF2" > /tmp/s171-dsm.txt
	rm -f /var/run/omcid-mib.snap /var/run/omcid-resume-decision
	run171 "dsm$dsm" /tmp/s171-dsm.txt
	got=$(rebuild "/tmp/omcid-171-dsm$dsm.log" 0 | grep 47/1002 | sed 's/^47.1002 gem 657 rule //')
	check "DsMode $dsm, VID 100 added to untagged frames: the rule is $rule" "$got" "$rule"
	got=$(grep -c 'serv [0-9]* ingress [0-9a-f]* gem 657 dir 2' "/tmp/omcid-171-dsm$dsm.log")
	check "DsMode $dsm: $nds downstream descriptors" "$got" "$nds"
done

# An empty class 84 list (odi-oss #562): a FwdOp that says what happens to
# tagged or untagged frames outright still holds. 0x01 bridges untagged frames
# only, 0x02 and 0x15 tagged frames only; the codes that investigate by the
# list (0x10, 0x03) read as before, everything forwarded.
store 1 0
for want in "00:forward-all" "01:untagged" "02:tagged" "15:tagged" "10:forward-all" "03:forward-all"; do
	fop=${want%%:*}; rule=${want#*:}
	{
		session none
		frame 44 0054 1002 "$(printf '%048d' 0)${fop}00"
	} > /tmp/s-fop.txt
	rm -f /var/run/omcid-mib.snap /var/run/omcid-resume-decision
	run171 "fop$fop" /tmp/s-fop.txt
	got=$(rebuild "/tmp/omcid-171-fop$fop.log" 0 | grep 47/1002 | sed 's/^47.1002 gem 657 rule //')
	check "class 84 FwdOp 0x$fop, empty list: $rule" "$got" "$rule vid -1 pri -1"
done

# The same empty list with a tag in play, manual (VLAN_CFG_TYPE 1, mode 1) or
# the one add-tag shape of class 171: the code still holds. 0x02 and 0x15 bridge
# tagged frames only, as they do over a list with entries; the add-tag rule
# takes untagged frames, which these codes discard.
for tagsrc in manual olt; do
	for want in "00:manual-add vid" "01:manual-add vid" "02:tagged" "15:tagged" "10:manual-add vid"; do
		fop=${want%%:*}; rule=${want#*:}
		if [ $tagsrc = manual ]; then store 1 1; else store 0 0; fi
		{
			if [ $tagsrc = manual ]; then session none; else session "$ADD100" "$DEF1" "$DEF2"; fi
			frame 44 0054 1002 "$(printf '%048d' 0)${fop}00"
		} > /tmp/s-fop.txt
		rm -f /var/run/omcid-mib.snap /var/run/omcid-resume-decision
		run171 "tfop$tagsrc$fop" /tmp/s-fop.txt
		got=$(rebuild "/tmp/omcid-171-tfop$tagsrc$fop.log" 0 | grep 47/1002 | sed 's/^47.1002 gem 657 rule //')
		case $got in "$rule"*) got=$rule ;; esac
		check "$tagsrc tag, class 84 FwdOp 0x$fop, empty list: $rule" "$got" "$rule"
	done
done

# Transparent (forward-all): every tagged priority goes up the GEM port that
# carries it. The first rule of a port keeps the downstream leg, the others
# are upstream only, and untagged frames go up one port: priority 0, since
# this mapper does not name a default priority.
store 1 0
{
	session none
	split_frames
} > /tmp/s-fb-all.txt
run171 fb-all /tmp/s-fb-all.txt
check "split mapper, forward-all: a rule per priority on its port, one downstream leg each, untagged on one" \
"$(fbrules /tmp/omcid-171-fb-all.log)" \
"1000 bi pri 4
1000 us pri 5
1000 us pri 6
1000 us pri 7
657 bi pri 0
657 us pri 1
657 us pri 2
657 us pri 3
657 us untagged"

# The manual tag (VID 10, priority 0): the port that carries priority 0 keeps
# the add-tag rule both ways. The other port has no upstream rule for
# untagged frames and gets the downstream leg alone, on the VID with no
# priority (the manual downstream row ignores the priority).
store 1 1
run171 fb-manual /tmp/s-fb-all.txt
check "split mapper, manual tag: the add-tag rule on the port of its priority, the other downstream only" \
"$(fbrules /tmp/omcid-171-fb-manual.log)" \
"1000 ds vid 10
657 bi untagged"

# A class 84 list on the bridge port (VID 300, FwdOp 0x10): the VID filter
# gains the priority of each lane.
store 1 0
{
	session none
	split_frames
	frame 44 0054 1002 "012c$(printf '%044d' 0)1001"
} > /tmp/s-fb-vid.txt
run171 fb-vid /tmp/s-fb-vid.txt
check "split mapper, VID filter: VID 300 by priority, on the port that carries it" \
"$(fbrules /tmp/omcid-171-fb-vid.log | grep 'vid 300')" \
"1000 bi vid 300 pri 4
1000 us vid 300 pri 5
1000 us vid 300 pri 6
1000 us vid 300 pri 7
657 bi vid 300 pri 0
657 us vid 300 pri 1
657 us vid 300 pri 2
657 us vid 300 pri 3"

# The widest case: a full class 84 list, twelve VIDs, is 96 rules on this
# bridge port. All of them are installed and nothing is reported missing.
{
	session none
	split_frames
	frame 44 0054 1002 "006400650066006700680069006a006b006c006d006e006f100c"
} > /tmp/s-fb-12.txt
run171 fb-12 /tmp/s-fb-12.txt
check "split mapper, twelve VIDs: 96 priority rules" \
"$(fbrules /tmp/omcid-171-fb-12.log | grep -c 'vid 1[01][0-9] pri')" "96"
check "of which one a VID and port keeps the downstream leg" \
"$(fbrules /tmp/omcid-171-fb-12.log | grep -c ' bi vid ')" "24"
check "and no rule is reported as not installed" \
"$(grep -c 'bridge rule not installed' /tmp/omcid-171-fb-12.log)" "0"

# A mapper that names one GEM IW TP and leaves a priority unmapped does not
# split anything: ISP1's first service with priority 7 taken off its mapper
# builds the descriptors it built before, not seven priority rules.
cp "$FIX/omci-store-isp1.xml" /var/config/lastgood.xml
grep -v '^#' "$FIX/omci-session-isp1.txt" > /tmp/s-fb-one.txt
run171 fb-one /tmp/s-fb-one.txt
{
	cat /tmp/s-fb-one.txt
	frame 48 0082 0001 "0080ffff"
} > /tmp/s-fb-one7.txt
run171 fb-one7 /tmp/s-fb-one7.txt
check "one target with a priority unmapped: every descriptor as with all eight" \
"$(dryblock /tmp/omcid-171-fb-one7.log)" "$(dryblock /tmp/omcid-171-fb-one.log)"
store 0 0

# The same split, with the second GEM IW TP given the instance id of the
# mapper, as ISP3 numbers them: the bridge port TPPointer 0x1002 names both
# a mapper and an IW TP. It is the mapper, and both GEM ports carry the rule.
collide_frames() {
	frame 44 010c 0003 "03e8800003800700000008"     # GEM CTP: port 1000
	frame 44 010a 1002 "00030510020000000200"       # GEM IW TP 0x1002 -> CTP 3: the id of the mapper
	frame 48 0082 1002 "07801002100210021002"       # priorities 4-7 to IW TP 0x1002
}
{
	sessionx 8100 8100 "$TRANS410" "$DEF1" "$DEF2"
	collide_frames
} > /tmp/s171-collide.txt
run171 ev-collide /tmp/s171-collide.txt
got=$(rebuild /tmp/omcid-171-ev-collide.log 0 | grep ext-vlan)
check "a mapper and a GEM IW TP of the same id: the mapper, one rule per priority on each GEM port" "$got" \
"47/1002 gem 1000 rule ext-vlan vid 410 pri 4
47/1002 gem 1000 rule ext-vlan vid 410 pri 5
47/1002 gem 1000 rule ext-vlan vid 410 pri 6
47/1002 gem 1000 rule ext-vlan vid 410 pri 7
47/1002 gem 657 rule ext-vlan vid 410 pri 0
47/1002 gem 657 rule ext-vlan vid 410 pri 1
47/1002 gem 657 rule ext-vlan vid 410 pri 2
47/1002 gem 657 rule ext-vlan vid 410 pri 3"

# Untagged frames and the discards follow the mapper, as the class 84 rules
# do. The split mapper above with priority 0 unmapped (0xffff), and its
# unmarked-frame option 1 with default priority 1 (attributes 10 and 12):
# untagged frames go up as priority 1, GEM 657. The table passes untagged
# frames as they are and discards VID 20; both go on GEM 657, and nothing on
# GEM 1000. With the rules held to the port of priority 0, which no port
# carries here, neither was installed.
UNTAGPASS=f8000000f8000000000f8000000f8000
{
	sessionx 8100 8100 "$UNTAGPASS" "$DROP20"
	split_frames
	frame 48 0082 1002 "4050ffff0101"   # priority 0 unmapped; option 1, default priority 1
} > /tmp/s171-unm.txt
run171 ev-unm /tmp/s171-unm.txt
got=$(rebuild /tmp/omcid-171-ev-unm.log 0 | grep ext-vlan)
check "split mapper, priority 0 unmapped, default priority 1: the untagged rule and the discard on its GEM port" "$got" \
"47/1002 gem 657 rule ext-vlan discard vid 20 pri -1
47/1002 gem 657 rule ext-vlan vid -1 pri -1"

# The same mapper with its unmarked-frame option 0: untagged frames are
# priority 0, which the mapper sends nowhere, so no port takes the untagged
# rule (as no port takes the class 84 one). The discard still goes, once,
# with the first GEM port the mapper names.
{
	sessionx 8100 8100 "$UNTAGPASS" "$DROP20"
	split_frames
	frame 48 0082 1002 "4000ffff"       # priority 0 unmapped, option 0
} > /tmp/s171-unm0.txt
run171 ev-unm0 /tmp/s171-unm0.txt
got=$(rebuild /tmp/omcid-171-ev-unm0.log 0 | grep ext-vlan)
check "split mapper, priority 0 unmapped, option 0: no untagged rule, the discard once" "$got" \
"47/1002 gem 657 rule ext-vlan discard vid 20 pri -1"

# One target: the bridge port names a mapper and a GEM IW TP of the same id,
# and the mapper sends priorities 1-7 to that IW TP and priority 0 nowhere.
# It does not split, so it keeps the single rules it always had, as on the
# class 84 path (fb-one7 above): the untagged rule, the discard, and the
# priority-keeping translation as one rule, not seven.
{
	sessionx 8100 8100 "$UNTAGPASS" "$DROP20" "$TRANS410"
	frame 44 010c 0003 "03e8800003800700000008"     # GEM CTP: port 1000
	frame 44 010a 1002 "00030510020000000200"       # GEM IW TP 0x1002 -> CTP 3: the id of the mapper
	frame 48 0082 1002 "7f80ffff1002100210021002100210021002"   # 0 unmapped, 1-7 to 0x1002
} > /tmp/s171-one.txt
run171 ev-one /tmp/s171-one.txt
got=$(rebuild /tmp/omcid-171-ev-one.log 0 | grep ext-vlan)
check "one target, priority 0 unmapped: the untagged rule, the discard and one translation rule" "$got" \
"47/1002 gem 1000 rule ext-vlan discard vid 20 pri -1
47/1002 gem 1000 rule ext-vlan vid -1 pri -1
47/1002 gem 1000 rule ext-vlan vid 410 pri -1"

# ---- a bridge port of TP type 5 (GEM IW TP, no mapper) ----------------------
#
# Some OLTs attach the data GEM to the bridge directly: class 47 TPType 5,
# TPPointer the GEM IW TP. omcid used to walk only TPType 3 (mapper) and 6
# (multicast), so such a line got no service at all. The ISP2 session plus a
# synthetic GEM (port 1000) on its bridge (0x0010) through a type-5 port, and
# a second type-5 port on an IW TP with interworking option 6 (downstream
# broadcast), which stays the broadcast flow and gets no connection.
tp5() {
	session none
	tp5_frames
}
tp5_frames() {
	frame 44 010c 0050 "03e8800003800700000008"   # GEM CTP: port 1000, T-CONT 0x8000
	frame 44 010a 0050 "0050010010"                 # GEM IW TP -> CTP 0x50, MAC bridged LAN
	frame 44 002f 0060 "0010020500500014"           # bridge port, TPType 5 -> IW TP 0x50
	frame 44 010c 0051 "0ffd000002"                 # GEM CTP: port 4093, downstream only
	frame 44 010a 0051 "0051060010"                 # GEM IW TP -> CTP 0x51, broadcast
	frame 44 002f 0061 "0010030500510014"           # bridge port, TPType 5 -> IW TP 0x51
}
tp5 > /tmp/s-tp5.txt
store 1 0
run171 tp5-trans /tmp/s-tp5.txt
got=$(rebuild /tmp/omcid-171-tp5-trans.log 0 | grep -e '47/0060' -e '47/0061')
check "TPType 5: the GEM behind it gets a connection" "$got" "47/0060 gem 1000 rule forward-all vid -1 pri -1"
store 1 1
run171 tp5-man /tmp/s-tp5.txt
got=$(rebuild /tmp/omcid-171-tp5-man.log 0 | grep -e '47/0060' -e '47/0061')
check "TPType 5, manual tag: the GEM behind it carries VID 10" "$got" "47/0060 gem 1000 rule manual-add vid 10 pri 0"

# The same port with a class 84 list of VID 300 (FwdOp 0x10: tagged frames
# by VID, untagged forwarded) and the OLT's class 171 adding VID 300 to
# untagged frames. That table leaves tagged frames on the G.988 default rule
# (forward as they are), so a router that already tags VID 300 still passes:
# both rules, the add-tag one first. The manual tag still replaces the entry.
{
	session "f8000000f8000000000f000300000966" "$DEF1" "$DEF2"
	tp5_frames
	frame 44 0054 0060 "012c$(printf '%044d' 0)1001"   # class 84: VID 300, FwdOp 0x10
} > /tmp/s-tp5-84.txt
store 0 0
run171 tp5-olt /tmp/s-tp5-84.txt
got=$(rebuild /tmp/omcid-171-tp5-olt.log 0 | grep '47/0060')
check "TPType 5, OLT tag VID 300 and class 84 VID 300: untagged gets the tag, tagged passes" "$got" \
"47/0060 gem 1000 rule manual-add vid 300 pri 0
47/0060 gem 1000 rule vid-filter vid 300 pri -1"
store 1 1
sed 's/"VLAN_MANU_TAG_VID" Value="[0-9]*"/"VLAN_MANU_TAG_VID" Value="300"/' /var/config/lastgood.xml > /tmp/lg300.xml
cp /tmp/lg300.xml /var/config/lastgood.xml
run171 tp5-man84 /tmp/s-tp5-84.txt
got=$(rebuild /tmp/omcid-171-tp5-man84.log 0 | grep '47/0060')
check "TPType 5, manual tag VID 300 and class 84 VID 300: the add-tag rule only" "$got" \
"47/0060 gem 1000 rule manual-add vid 300 pri 0"

# ---- VLAN_MANU_TAG_PRI 255 is a priority no tag carries, not "no tag" ----------
#
# A factory store holds VID 30 / priority 255 and the stock stack tags with
# that VID (the priority past 7 is taken as 0). Reading 255 as "no manual tag"
# (v1.4.2 to v1.8.0) left a six-flow line whose OLT wants untagged frames
# tagged with no service for them: DHCP never left the stick.
sed 's/"VLAN_MANU_TAG_PRI" Value="[0-9]*"/"VLAN_MANU_TAG_PRI" Value="255"/' \
	"$FIX/omci-store-isp2.xml" > /var/config/lastgood.xml
grep -q '"VLAN_MANU_TAG_PRI" Value="255"' /var/config/lastgood.xml || { echo "FAIL  the isp2 store has no VLAN_MANU_TAG_PRI"; fail=$((fail + 1)); }
run171 pri255 /tmp/s-tp5.txt
got=$(rebuild /tmp/omcid-171-pri255.log 0 | grep '47/0060')
check "VLAN_MANU_TAG_PRI 255: the manual tag is applied, priority 0" "$got" \
	"47/0060 gem 1000 rule manual-add vid 10 pri 0"

# The same store on the whole six-flow session (isp3, priority 255 in its store):
# the untagged add-tag rule lands on the GEM whose class 84 names the VID, the
# others keep their VID filters.
got=$(rules isp3 manual)
check "ISP3 (six flows), VID 30 priority 255: VID 30 is the add-tag rule" "$got" \
"47/0003 gem 269 rule vid-filter vid 10 pri -1
47/0004 gem 397 rule vid-filter vid 20 pri -1
47/0005 gem 525 rule manual-add vid 30 pri 0
47/0005 gem 525 rule vid-filter vid 32 pri -1
47/0006 gem 653 rule vid-filter vid 40 pri -1
47/0007 gem 781 rule vid-filter vid 50 pri -1
47/0008 gem 909 rule vid-filter vid 60 pri -1
47/ffff gem 4095 rule manual-remove vid 30 pri 0"

# ---- class 309 attribute 16, the downstream multicast tag control -----------
#
# The profile's treatment goes on the VLANs its access control lists name
# (respond/../mcastvlan.h), one rule each on the multicast bridge port and in
# front of the port's own rules; with no VLAN named the rules are the ones
# above. ISP1's OLT provisions 01 00 00 (strip), ISP2's 00 00 00 (pass); the
# fixtures keep only the first 16 bytes of a Create, so the attribute comes
# as a Set here. The subscriber's profile is 0001 on ISP1, 8005 on ISP2.
#
# tci_session <isp> <profile> <attribute 16> [VLAN...]: the session, the
# attribute, then a dynamic ACL row (225.k.0.0/16) per VLAN.
tci_session() {
	_isp=$1; _prof=$2; _tci=$3; shift 3
	grep -v '^#' "$FIX/omci-session-$_isp.txt"
	frame 48 0135 "$_prof" "0001$_tci"
	_k=1
	for _v in "$@"; do
		frame 48 0135 "$_prof" "0200$(printf '%04x0fff%04x00000000e1%02x0000e1%02xffff000000000000' \
			$((0x4000 + _k)) "$_v" "$_k" "$_k")"
		_k=$((_k + 1))
	done
}
# tci_store <isp> <manual mode> [OMCI_CUSTOM_MCAST]
tci_store() {
	sed "s/\"VLAN_MANU_MODE\" Value=\"1\"/\"VLAN_MANU_MODE\" Value=\"$2\"/" \
		"$FIX/omci-store-$1.xml" > /var/config/lastgood.xml
	if [ -n "${3:-}" ]; then
		sed -i "s|</Dir>|\t\t<Value Name=\"OMCI_CUSTOM_MCAST\" Value=\"$3\"/>\n\t</Dir>|" \
			/var/config/lastgood.xml
	fi
}
ISP1_MANUAL="47/0003 gem 1434 rule vid-filter vid 10 pri -1
47/0004 gem 1690 rule vid-filter vid 12 pri 5
47/0005 gem 1818 rule vid-filter vid 13 pri 4
47/0006 gem 1946 rule vid-filter vid 14 pri -1
47/0007 gem 1562 rule manual-add vid 11 pri 0
47/ffff gem 4095 rule manual-remove vid 11 pri 0"
ISP2_MANUAL="47/0ffe gem 4094 rule manual-pass vid 10 pri 0
47/1002 gem 657 rule manual-add vid 10 pri 0"
# The same line when the profile asks for a strip (types 1, and 2 to 7 for
# the VID 0 row, which no tag-writing rule can be meant for).
ISP2_STRIP="47/0ffe gem 4094 rule manual-remove vid 10 pri 0
47/1002 gem 657 rule manual-add vid 10 pri 0"

# 1. The two lines as they are: no VLAN named, the rules of above, and the
#    whole dry-run output of the rebuild (every descriptor, byte for byte) the
#    same as without the attribute.
tci_store isp1 1
grep -v '^#' "$FIX/omci-session-isp1.txt" > /tmp/s-tci-none.txt
run171 tci-isp1-none /tmp/s-tci-none.txt
tci_session isp1 0001 010000 > /tmp/s-tci.txt
run171 tci-isp1 /tmp/s-tci.txt
check "ISP1 01 00 00, no ACL row: the rules are the manual ones" \
	"$(rebuild /tmp/omcid-171-tci-isp1.log 0)" "$ISP1_MANUAL"
check "ISP1 01 00 00: every descriptor as without the attribute" \
	"$(dryblock /tmp/omcid-171-tci-isp1.log)" "$(dryblock /tmp/omcid-171-tci-isp1-none.log)"
check "and it says once why nothing was applied" \
	"$(grep -c 'downstream tag control 1 (309 or 65531 attribute 16) not applied: no access control list row' \
		/tmp/omcid-171-tci-isp1.log)" "1"
tci_store isp2 1
grep -v '^#' "$FIX/omci-session-isp2.txt" > /tmp/s-tci-none.txt
run171 tci-isp2-none /tmp/s-tci-none.txt
tci_session isp2 8005 000000 4000 > /tmp/s-tci.txt
run171 tci-isp2 /tmp/s-tci.txt
check "ISP2 00 00 00, even with VLAN 4000 named: the rules are the manual ones" \
	"$(rebuild /tmp/omcid-171-tci-isp2.log 0)" "$ISP2_MANUAL"
check "ISP2 00 00 00: every descriptor as without the attribute" \
	"$(dryblock /tmp/omcid-171-tci-isp2.log)" "$(dryblock /tmp/omcid-171-tci-isp2-none.log)"
check "and nothing is said about it" "$(grep -c 'downstream tag control' /tmp/omcid-171-tci-isp2.log)" "0"

# 2. ISP1's strip with VLANs named: 4000 gets the rule, 12 is a unicast VLAN of
#    the line (a VID filter) and is left to it, said once.
tci_store isp1 1
tci_session isp1 0001 010000 4000 12 > /tmp/s-tci.txt
run171 tci-isp1-acl /tmp/s-tci.txt
check "ISP1 01 00 00, VLANs 4000 and 12: a strip rule on 4000, in front of the manual ones" \
	"$(rebuild /tmp/omcid-171-tci-isp1-acl.log 0)" "$ISP1_MANUAL
47/ffff gem 4095 rule mcast-strip vid 4000 pri -1"
check "VLAN 12 is said to be left to the unicast rule" \
	"$(grep -c 'downstream tag control 1, VLAN 12 left to the rules of the line: a unicast rule' \
		/tmp/omcid-171-tci-isp1-acl.log)" "1"
# The descriptor after the rule line: dir 2 (downstream) at +32, rule_gen 7 at
# +36, then the filter: C-VID 4000 (0xfa0) with outer untagged (4) and inner
# tagged + VID (0xa) at +64 and +68.
got=$(awk '/ rule mcast-strip vid 4000 / { on = 1; next } on && / rule / { on = 0 }
	   on && /^   0[2-4]0  / { print $2 }' /tmp/omcid-171-tci-isp1-acl.log | head -3)
check "and its descriptor: downstream, rule_gen 7, C-VID 4000 tagged, no S-tag" "$got" \
"00000002000000070000000800001000
000000000000000800000fa000000000
000000040000000a0000000000000004"

# 3. ISP2, replace (03, TCI pri 5 VID 100) on VLAN 4000.
tci_store isp2 1
tci_session isp2 8005 03a064 4000 > /tmp/s-tci.txt
run171 tci-isp2-rep /tmp/s-tci.txt
check "ISP2 03 a0 64, VLAN 4000: a replace rule in front of the manual ones" \
	"$(rebuild /tmp/omcid-171-tci-isp2-rep.log 0)" "47/0ffe gem 4094 rule manual-remove vid 10 pri 0
47/0ffe gem 4094 rule mcast-replace vid 4000 pri -1
47/1002 gem 657 rule manual-add vid 10 pri 0"

# 4. OMCI_CUSTOM_MCAST bit 1 strips whatever the profile says.
tci_store isp2 1 1
tci_session isp2 8005 000000 4000 > /tmp/s-tci.txt
run171 tci-isp2-force /tmp/s-tci.txt
check "ISP2 00 00 00 under OMCI_CUSTOM_MCAST=1, VLAN 4000: stripped" \
	"$(rebuild /tmp/omcid-171-tci-isp2-force.log 0)" "47/0ffe gem 4094 rule manual-remove vid 10 pri 0
47/0ffe gem 4094 rule mcast-strip vid 4000 pri -1
47/1002 gem 657 rule manual-add vid 10 pri 0"
check "and omcid says the override is on" \
	"$(grep -c 'downstream tag stripped whatever the OLT sets' /tmp/omcid-171-tci-isp2-force.log)" "1"
tci_store isp2 1 2
run171 tci-isp2-bit2 /tmp/s-tci.txt
check "OMCI_CUSTOM_MCAST=2 (another plugin's bit): no override" \
	"$(rebuild /tmp/omcid-171-tci-isp2-bit2.log 0)" "$ISP2_MANUAL"

# 5. Transparent (no manual tag): the rule goes in front of forward-all.
tci_store isp2 0
tci_session isp2 8005 010000 4000 > /tmp/s-tci.txt
run171 tci-isp2-tr /tmp/s-tci.txt
check "ISP2 transparent, 01 00 00, VLAN 4000: a strip rule in front of forward-all" \
	"$(rebuild /tmp/omcid-171-tci-isp2-tr.log 0)" "47/0ffe gem 4094 rule forward-all vid -1 pri -1
47/0ffe gem 4094 rule mcast-strip vid 4000 pri -1
47/1002 gem 657 rule forward-all vid -1 pri -1"

# 6. A Set of the attribute alone rebuilds: back to 00 00 00, the rule goes.
tci_store isp2 1
tci_session isp2 8005 010000 4000 > /tmp/s-tci.txt
frame 48 0135 8005 "0001000000" > /tmp/s-tci-back.txt
run171 tci-back /tmp/s-tci.txt /tmp/s-tci-back.txt
check "the strip rule while 01 00 00" "$(rebuild /tmp/omcid-171-tci-back.log 1 | grep -c mcast-strip)" "1"
check "a Set of 00 00 00 alone rebuilds without it" \
	"$(rebuild /tmp/omcid-171-tci-back.log 0)" "$ISP2_MANUAL"

# 7. Types 5 to 7 are not done here, and say so.
tci_store isp2 1
tci_session isp2 8005 050064 4000 > /tmp/s-tci.txt
run171 tci-isp2-pkg /tmp/s-tci.txt
check "ISP2 05 00 64 (service package VID): no rule" \
	"$(rebuild /tmp/omcid-171-tci-isp2-pkg.log 0)" "$ISP2_STRIP"
check "and it says why" \
	"$(grep -c 'downstream tag control 5 (309 or 65531 attribute 16) not applied: types 5 to 7' \
		/tmp/omcid-171-tci-isp2-pkg.log)" "1"

# 8. The VID 0 multicast row of the manual mode follows the profile of the
#    subscriber: type 0 passes the tag, type 1 and the types a VID 0 row cannot
#    use strip it, and with no profile at all the strip stays.
tci_store isp1 1
tci_session isp1 0001 000000 > /tmp/s-tci.txt
run171 tci-isp1-t0 /tmp/s-tci.txt
check "ISP1 provisioned 00 00 00 instead: its multicast tag passes too" \
	"$(rebuild /tmp/omcid-171-tci-isp1-t0.log 0)" "47/0003 gem 1434 rule vid-filter vid 10 pri -1
47/0004 gem 1690 rule vid-filter vid 12 pri 5
47/0005 gem 1818 rule vid-filter vid 13 pri 4
47/0006 gem 1946 rule vid-filter vid 14 pri -1
47/0007 gem 1562 rule manual-add vid 11 pri 0
47/ffff gem 4095 rule manual-pass vid 11 pri 0"
tci_store isp2 1
tci_session isp2 8005 020064 > /tmp/s-tci.txt
run171 tci-isp2-t2 /tmp/s-tci.txt
check "ISP2 02 00 64 (add a tag), no VLAN named: the VID 0 row keeps its strip" \
	"$(rebuild /tmp/omcid-171-tci-isp2-t2.log 0)" "$ISP2_STRIP"
tci_store isp2 1 1
tci_session isp2 8005 000000 > /tmp/s-tci.txt
run171 tci-isp2-t0force /tmp/s-tci.txt
check "ISP2 00 00 00 under OMCI_CUSTOM_MCAST=1: the VID 0 row strips" \
	"$(rebuild /tmp/omcid-171-tci-isp2-t0force.log 0)" "$ISP2_STRIP"

# 9. The private multicast tag ME (65282, 0xff02), attribute 1 TagStrip. A row
#    of 1 strips the downstream tag as OMCI_CUSTOM_MCAST bit 1 does; a row of 0
#    says nothing; the row going away, or going back to 0, takes the strip
#    away. No OLT on file sends the class: what TagStrip means is inferred.
tci_store isp2 1
{ tci_session isp2 8005 000000 4000; frame 44 ff02 0001 "01"; } > /tmp/s-tci.txt
run171 tci-isp2-tagstrip /tmp/s-tci.txt
check "ISP2 00 00 00, VLAN 4000, a 65282 row of TagStrip 1: stripped on 4000" \
	"$(rebuild /tmp/omcid-171-tci-isp2-tagstrip.log 0)" "47/0ffe gem 4094 rule manual-remove vid 10 pri 0
47/0ffe gem 4094 rule mcast-strip vid 4000 pri -1
47/1002 gem 657 rule manual-add vid 10 pri 0"
check "and it is the same descriptors as the OMCI_CUSTOM_MCAST override makes" \
	"$(dryblock /tmp/omcid-171-tci-isp2-tagstrip.log)" "$(dryblock /tmp/omcid-171-tci-isp2-force.log)"
{ tci_session isp2 8005 000000 4000; frame 44 ff02 0001 "00"; } > /tmp/s-tci.txt
run171 tci-isp2-tagstrip0 /tmp/s-tci.txt
check "TagStrip 0: no strip, the manual rules" \
	"$(rebuild /tmp/omcid-171-tci-isp2-tagstrip0.log 0)" "$ISP2_MANUAL"
{ tci_session isp2 8005 000000 4000; frame 44 ff02 0001 "00"; frame 48 ff02 0001 "800001"; } > /tmp/s-tci.txt
run171 tci-isp2-tagstrip-set /tmp/s-tci.txt
check "a Set of TagStrip to 1 alone rebuilds with the strip" \
	"$(rebuild /tmp/omcid-171-tci-isp2-tagstrip-set.log 0 | grep -c mcast-strip)" "1"
{ tci_session isp2 8005 000000 4000; frame 44 ff02 0001 "01"; frame 46 ff02 0001 ""; } > /tmp/s-tci.txt
run171 tci-isp2-tagstrip-del /tmp/s-tci.txt
check "a Delete of the 65282 row rebuilds without it" \
	"$(rebuild /tmp/omcid-171-tci-isp2-tagstrip-del.log 0)" "$ISP2_MANUAL"
{ tci_session isp2 8005 000000; frame 44 ff02 0001 "01"; } > /tmp/s-tci.txt
run171 tci-isp2-tagstrip-v0 /tmp/s-tci.txt
check "TagStrip 1 with no VLAN named: the VID 0 row strips, as under the override" \
	"$(rebuild /tmp/omcid-171-tci-isp2-tagstrip-v0.log 0)" "$ISP2_STRIP"

# 10. ME 310 pointing at a 65531 profile (the extended multicast operations
#     profile) when no 309 has that instance. the subscriber of ISP2 is 310/0005,
#     pointing at 309/8005, which names no VLAN here. Instance 9001 of 65531:
#     strip (01 00 00) and one dynamic row on VLAN 4000 (30-byte rows, row part
#     in bits 13-12 of the control word: part 0 the GEM port and VLAN, part 1
#     the start of the range, part 2 its end).
X12=000000000000000000000000
# r30 <hex> [bytes]: the row padded with zeros to 30 bytes, or to [bytes].
r30() { printf '%s' "$1"; n=${#1}; while [ "$n" -lt $((${2:-30} * 2)) ]; do printf 0; n=$((n + 1)); done; }
ext_session() {
	tci_session isp2 8005 000000
	frame 44 fffb 9001 "020001"
	frame 48 fffb 9001 "0001010000"
	frame 48 fffb 9001 "0200$(r30 40010fff0fa0)"
	frame 48 fffb 9001 "0200$(r30 5001${X12}e1010000)"
	frame 48 fffb 9001 "0200$(r30 6001${X12}e101ffff)"
}
# An OLT that sends row parts reports OMCC 0xB0: with an older version the part
# bits of the table control do not count and the three parts of a row are one.
omcc_b0() {
	: > /var/config/omci-identity.on
	sed -i "s|</Dir>|\t\t<Value Name=\"OMCC_VER\" Value=\"176\"/>\n\t</Dir>|" /var/config/lastgood.xml
}
tci_store isp2 1
omcc_b0
{ ext_session; } > /tmp/s-tci.txt
run171 tci-isp2-ext-nopointer /tmp/s-tci.txt
check "a 65531 profile nobody points at: the manual rules" \
	"$(rebuild /tmp/omcid-171-tci-isp2-ext-nopointer.log 0)" "$ISP2_MANUAL"
{ ext_session; frame 48 0136 0005 "40009001"; } > /tmp/s-tci.txt
run171 tci-isp2-ext /tmp/s-tci.txt
check "310 pointing at 65531: its strip on the VLAN of its row" \
	"$(rebuild /tmp/omcid-171-tci-isp2-ext.log 0)" "47/0ffe gem 4094 rule manual-remove vid 10 pri 0
47/0ffe gem 4094 rule mcast-strip vid 4000 pri -1
47/1002 gem 657 rule manual-add vid 10 pri 0"
check "and it is the descriptors a 309 profile with the same strip and VLAN makes" \
	"$(dryblock /tmp/omcid-171-tci-isp2-ext.log)" "$(dryblock /tmp/omcid-171-tci-isp2-force.log)"
# The service package table (attribute 6) names the profile instead: a row
# for 9001, and the pointer left at 309/8005.
{ ext_session; frame 48 0136 0005 "0400$(r30 400100000000000000009001 20)"; } > /tmp/s-tci.txt
run171 tci-isp2-ext-svc /tmp/s-tci.txt
check "a service package row naming 65531: the same rules" \
	"$(rebuild /tmp/omcid-171-tci-isp2-ext-svc.log 0)" "$(rebuild /tmp/omcid-171-tci-isp2-ext.log 0)"
rm -f /var/config/omci-identity.on

# ---- VLAN_EAPOL_UNTAGGED (odi.conf) -------------------------------------------
# With the manual tag on and the key 1, 802.1X EAPOL crosses untagged: three
# rules beside the manual add-tag rule, on its GEM port, the third of which
# strips the tag of every VID 0 frame from the OLT; the add-tag rule itself is
# unchanged. docs/SETTINGS.md, "VLAN_EAPOL_UNTAGGED".
EAPOL3="eapol-down vid -1 pri -1
eapol-down-vid0 vid -1 pri -1
eapol-up vid -1 pri -1"
eapol_conf() { printf 'VLAN_EAPOL_UNTAGGED=%s\n' "$1" > /var/config/odi.conf; }
# eapol_run <isp> <manual mode> <name> [sed expression]: the ISP session with
# its store, VLAN_MANU_MODE set to <manual mode> and the expression applied,
# logged to /tmp/omcid-171-<name>.log.
eapol_run() {
	sed -e "s/\"VLAN_MANU_MODE\" Value=\"1\"/\"VLAN_MANU_MODE\" Value=\"$2\"/" \
	    -e "${4:-s/^//}" "$FIX/omci-store-$1.xml" > /var/config/lastgood.xml
	grep -v '^#' "$FIX/omci-session-$1.txt" > /tmp/s-eapol-$1.txt
	run171 "$3" /tmp/s-eapol-$1.txt
}

# A. Key off (absent, 0, or anything but 1): every descriptor as without the key.
rm -f /var/config/odi.conf
eapol_run isp2 1 eapol-absent
eapol_conf 0
eapol_run isp2 1 eapol-zero
eapol_conf yes
eapol_run isp2 1 eapol-yes
check "key 0: every descriptor as with no key" \
	"$(dryblock /tmp/omcid-171-eapol-zero.log)" "$(dryblock /tmp/omcid-171-eapol-absent.log)"
check "key not 1: every descriptor as with no key" \
	"$(dryblock /tmp/omcid-171-eapol-yes.log)" "$(dryblock /tmp/omcid-171-eapol-absent.log)"
check "key off, ISP2: the manual rules, no EAPOL rule" \
	"$(rebuild /tmp/omcid-171-eapol-zero.log 0)" "$ISP2_MANUAL"
check "key off: nothing said about it" \
	"$(grep -c 'VLAN_EAPOL_UNTAGGED' /tmp/omcid-171-eapol-zero.log)" "0"

# B. Key on, manual tag on: ISP2, one unicast GEM.
eapol_conf 1
eapol_run isp2 1 eapol-on2
check "key on, ISP2: the manual rule and the three EAPOL rules, on the service GEM port" \
	"$(rebuild /tmp/omcid-171-eapol-on2.log 0)" "47/0ffe gem 4094 rule manual-pass vid 10 pri 0
$(printf '%s\n' "$EAPOL3" | sed 's|^|47/1002 gem 657 rule |')
47/1002 gem 657 rule manual-add vid 10 pri 0"
# The descriptors of the GEM 657 rules, read from the dry run: direction
# (word 8), rule_gen (9), outer and inner filter mode (16, 17), the EtherType
# (18), the C-tag treatment (the tag op of the inner action, word 25: 1 push,
# 2 pop, 4 pass) and the tags the frame leaves with (word 33).
cat > /tmp/eapolrules.py <<'PYRULES'
import re, struct, sys
rules, current, meta, words = [], [], None, []
for line in open(sys.argv[1]):
    m = re.search(r'\[dry\] serv \d+ ingress [0-9a-f]+ gem (\d+) dir (\d+)', line)
    if m:
        meta, words = tuple(map(int, m.groups())), []
    m = re.match(r'   [0-9a-f]{3}  ([0-9a-f]{32})', line)
    if m and meta:
        words.extend(struct.unpack('>4I', bytes.fromhex(m[1])))
        if len(words) == 40:
            current.append((meta, words))
            meta = None
    if 'bridge connections rebuilt' in line:
        rules, current = current, []
out = []
for (gem, d), w in rules:
    if gem != int(sys.argv[2]):
        continue
    et = w[18]
    out.append('dir %d gen %d outer %#x inner %#x vid %d et %s cop %d tags %d' % (
        d, w[9], w[16], w[17], w[14],
        'none' if et == 0 else 'rest' if et == 1 << 17 else '%#x' % (et & 0xffff)
        if et & (1 << 16) else 'code %d' % et, w[25], w[33]))
print('\n'.join(sorted(out)))
PYRULES
got=$(python3 /tmp/eapolrules.py /tmp/omcid-171-eapol-on2.log 657)
check "key on, ISP2, descriptors: EAPOL up and down (untagged, 0x888e, tag passed), VID 0 down (tag popped); the add-tag rule is unchanged" "$got" \
"dir 1 gen 7 outer 0x4 inner 0x4 vid 4096 et 0x888e cop 4 tags 0
dir 2 gen 7 outer 0x4 inner 0x4 vid 4096 et 0x888e cop 4 tags 0
dir 2 gen 7 outer 0x4 inner 0xa vid 0 et none cop 2 tags 0
dir 3 gen 5 outer 0x4 inner 0x4 vid 10 et none cop 1 tags 1"
check "and the multicast GEM has no EAPOL rule" \
	"$(python3 /tmp/eapolrules.py /tmp/omcid-171-eapol-on2.log 4094 | grep -c 'gen 7')" "0"

# C. ISP1: five GEM ports, only the one the manual VID names gets the rules.
eapol_run isp1 1 eapol-on1
check "key on, ISP1: the EAPOL rules only on the port of the manual VID" \
	"$(rebuild /tmp/omcid-171-eapol-on1.log 0)" "47/0003 gem 1434 rule vid-filter vid 10 pri -1
47/0004 gem 1690 rule vid-filter vid 12 pri 5
47/0005 gem 1818 rule vid-filter vid 13 pri 4
47/0006 gem 1946 rule vid-filter vid 14 pri -1
$(printf '%s\n' "$EAPOL3" | sed 's|^|47/0007 gem 1562 rule |')
47/0007 gem 1562 rule manual-add vid 11 pri 0
47/ffff gem 4095 rule manual-remove vid 11 pri 0"

# D. Key on, no manual tag and type 1 (transparent: nothing tags untagged
# frames): no effect, said once; the descriptors are the transparent ones.
eapol_conf 0
eapol_run isp2 0 eapol-tr-off
eapol_conf 1
eapol_run isp2 0 eapol-tr-on
check "key on, transparent: the rules as with the key off" \
	"$(rebuild /tmp/omcid-171-eapol-tr-on.log 0)" "$TRANSPARENT"
check "key on, transparent: every descriptor as with the key off" \
	"$(dryblock /tmp/omcid-171-eapol-tr-on.log)" "$(dryblock /tmp/omcid-171-eapol-tr-off.log)"
check "key on, transparent: said once that it has no effect, and why" \
	"$(grep -c 'VLAN_EAPOL_UNTAGGED has no effect: nothing adds a tag to untagged frames (VLAN_CFG_TYPE 1 without the manual tag' /tmp/omcid-171-eapol-tr-on.log)" "1"
# A line whose tag comes from the one class 171 shape of the OLT (type 0): built as
# the manual add-tag rule, and the EAPOL rules follow it (odi-oss #526; they
# used to need the manual tag itself).
store 0 0
session "$ADD100" "$DEF1" "$DEF2" > /tmp/s171-eapol-olt.txt
run171 eapol-olt /tmp/s171-eapol-olt.txt
check "key on, VLAN from the one OLT shape (type 0): the add-tag rule and the three EAPOL rules" \
	"$(rebuild /tmp/omcid-171-eapol-olt.log 0 | grep 'gem 657 ')" "$(printf '%s\n' "$EAPOL3" | sed 's|^|47/1002 gem 657 rule |')
47/1002 gem 657 rule manual-add vid 100 pri 0"
check "and nothing said about it having no effect" \
	"$(grep -c 'VLAN_EAPOL_UNTAGGED has no effect' /tmp/omcid-171-eapol-olt.log)" "0"
rm -f /var/config/odi.conf
run171 eapol-olt-off /tmp/s171-eapol-olt.txt
check "key off, the same: no EAPOL rule" \
	"$(rebuild /tmp/omcid-171-eapol-olt-off.log 0 | grep -c eapol)" "0"

# F. Two GEM ports with the add-tag rule: ISP1 with the FwdOp of port 0003
# built as 0x03 (RTK_DEVINFO_SPECVER), which bridges untagged frames, so that
# port gets the add-tag rule too, after 0007 (whose list names the manual
# VID). The later add-tag rule takes the untagged frames up (its bottom row is
# lower, test/odi_switch_bdgconn_vlan_test.c), and the EAPOL rules go on its
# GEM port, once.
SPEC03='/"VLAN_MANU_TAG_PRI"/a\
		<Value Name="RTK_DEVINFO_SPECVER" Value="0x0003:0x03"/>'
eapol_conf 1
eapol_run isp1 1 eapol-two "$SPEC03"
check "two add-tag ports: the EAPOL rules once, on the port of the later one" \
	"$(rebuild /tmp/omcid-171-eapol-two.log 0)" "$(printf '%s\n' "$EAPOL3" | sed 's|^|47/0003 gem 1434 rule |')
47/0003 gem 1434 rule manual-add vid 11 pri 0
47/0003 gem 1434 rule vid-filter vid 10 pri -1
47/0004 gem 1690 rule vid-filter vid 12 pri 5
47/0005 gem 1818 rule vid-filter vid 13 pri 4
47/0006 gem 1946 rule vid-filter vid 14 pri -1
47/0007 gem 1562 rule manual-add vid 11 pri 0
47/ffff gem 4095 rule manual-remove vid 11 pri 0"
# The order they went in: the add-tag rules, 0007 first, and the EAPOL rules
# after every unicast rule.
check "and the order: add-tag 0007, add-tag 0003, then the EAPOL rules" \
	"$(awk '/\] 47\/[0-9a-f]+ gem [0-9]+ rule (manual-add|eapol)/ { sub(/.*\] /, ""); cur = cur $1 " " $5 "\n" }
	       /bridge connections rebuilt/ { last = cur; cur = "" }
	       END { printf "%s", last }' /tmp/omcid-171-eapol-two.log)" "47/0007 manual-add
47/0003 manual-add
47/0003 eapol-up
47/0003 eapol-down
47/0003 eapol-down-vid0"
rm -f /var/config/odi.conf
eapol_run isp1 1 eapol-two-off "$SPEC03"
check "two add-tag ports, key off: no EAPOL rule" \
	"$(rebuild /tmp/omcid-171-eapol-two-off.log 0 | grep -c eapol)" "0"

# G. The manual VID 0: the downstream half of the add-tag rule takes the VID 0
# frames of the tag priority and strips them; the VID 0 rule beside it strips
# those of every other priority, so all three EAPOL rules are made here too.
VID0='s/"VLAN_MANU_TAG_VID" Value="10"/"VLAN_MANU_TAG_VID" Value="0"/'
eapol_conf 1
eapol_run isp2 1 eapol-vid0 "$VID0"
check "manual VID 0, key on: the three EAPOL rules beside the add-tag rule" \
	"$(rebuild /tmp/omcid-171-eapol-vid0.log 0 | grep 'gem 657 ')" "$(printf '%s\n' "$EAPOL3" | sed 's|^|47/1002 gem 657 rule |')
47/1002 gem 657 rule manual-add vid 0 pri 0"
check "manual VID 0, key on: the VID 0 rule pops the tag" \
	"$(python3 /tmp/eapolrules.py /tmp/omcid-171-eapol-vid0.log 657 | grep 'inner 0xa')" \
	"dir 2 gen 7 outer 0x4 inner 0xa vid 0 et none cop 2 tags 0"
rm -f /var/config/odi.conf

# E. `omcli vlan` names the setting only when it is on.
eapol_conf 1
: > /tmp/omcid-vlan-cli2.log
$Q respond/build/omcid -w 6 > /tmp/omcid-vlan-cli2.log 2>&1 &
pid=$!
omcid_up /tmp/omcid-vlan-cli2.log
got=$($Q cli/build/omcli vlan "$FIX/omci-store-isp2.xml" 2>&1 | grep eapol)
check "omcli vlan, key on with the manual tag" "$got" "eapol       untagged both ways (VLAN_EAPOL_UNTAGGED)"
got=$($Q cli/build/omcli vlan /tmp/store-transparent.xml 2>&1 | grep eapol)
check "omcli vlan, key on, type 1 without the manual tag" "$got" \
	"eapol       VLAN_EAPOL_UNTAGGED set, no effect: nothing tags untagged frames (type 1 without the manual tag)"
got=$($Q cli/build/omcli vlan /tmp/store-vlan-t0m1.xml 2>&1 | grep eapol)
check "omcli vlan, key on with the OLT rules (type 0)" "$got" \
	"eapol       untagged both ways where an OLT rule tags untagged frames (VLAN_EAPOL_UNTAGGED; the omcid log says when none does)"
rm -f /var/config/odi.conf
check "omcli vlan, key off: no line" \
	"$($Q cli/build/omcli vlan "$FIX/omci-store-isp2.xml" 2>&1 | grep -c eapol)" "0"
omcid_stop "$pid"

# H. The OLT rules (type 0), the whole table (ev_build()): the EAPOL rules follow
# the table rule that adds a tag to the untagged frames of every EtherType no
# entry names (odi-oss #526).
#
# H1. The session of the #526 line (test/fixtures/omci-session-isp4.txt): four
# GEMs behind a mapper that splits the priorities, FwdOp 0x10 on VID 2, and the
# table of priority-tagged to VID 2, untagged to VID 2 priority 0, untagged IPoE
# to VID 2 priority from the DSCP (not applied on a split mapper), and two
# discard defaults. Untagged frames get priority 0, which the mapper sends to
# GEM 259: the EAPOL rules go there, the GEM the stick-tags run of the same
# line put them on.
ISP4_OLT="47/1102 gem 256 rule ext-vlan vid 0 pri 6
47/1102 gem 256 rule ext-vlan vid 0 pri 7
47/1102 gem 257 rule ext-vlan vid 0 pri 5
47/1102 gem 258 rule ext-vlan vid 0 pri 1
47/1102 gem 258 rule ext-vlan vid 0 pri 3
47/1102 gem 258 rule ext-vlan vid 0 pri 4
47/1102 gem 259 rule ext-vlan vid -1 pri -1
47/1102 gem 259 rule ext-vlan vid 0 pri 0
47/1102 gem 259 rule ext-vlan vid 0 pri 2"
isp4_run() { # <name>: the #526 session on the ISP2 store at type 0
	store 0 0
	grep -v '^#' "$FIX/omci-session-isp4.txt" > /tmp/s-isp4.txt
	run171 "$1" /tmp/s-isp4.txt
}
rm -f /var/config/odi.conf
isp4_run isp4-off
check "#526 line, type 0, key off: the table rules, as the bundle logged them" \
	"$(rebuild /tmp/omcid-171-isp4-off.log 0)" "$ISP4_OLT"
check "#526 line, key off: the DSCP entry is not applied on the split mapper, said once" \
	"$(grep -c 'ext vlan 171/0101 entry 4: not applied, its priority comes from the DSCP and the mapper splits the priorities over GEM ports' /tmp/omcid-171-isp4-off.log)" "1"
eapol_conf 1
isp4_run isp4-on
check "#526 line, type 0, key on: the table rules and the three EAPOL rules on GEM 259" \
	"$(rebuild /tmp/omcid-171-isp4-on.log 0)" "$({ printf '%s\n' "$ISP4_OLT"
		printf '%s\n' "$EAPOL3" | sed 's|^|47/1102 gem 259 rule |'; } | sort)"
check "#526 line, key on: nothing said about it having no effect" \
	"$(grep -c 'VLAN_EAPOL_UNTAGGED has no effect' /tmp/omcid-171-isp4-on.log)" "0"
check "#526 line, key on: the EAPOL rules go in after every table rule" \
	"$(awk '/\] 47\/[0-9a-f]+ gem [0-9]+ rule / { sub(/.*\] /, ""); cur = cur $5 "\n" }
	       /bridge connections rebuilt/ { last = cur; cur = "" }
	       END { printf "%s", last }' /tmp/omcid-171-isp4-on.log | tail -3)" "eapol-up
eapol-down
eapol-down-vid0"
# The descriptors on GEM 259: the EAPOL ones as under the manual tag (untagged
# 0x888e passed up and down, VID 0 popped down); the table rule for untagged
# frames is REST (et rest), as the table names an EtherType (IPoE), and its
# downstream half takes VID 2 priority 0 off (inner 0x1a: the VID and the
# priority named, cop 2). The priority-tagged entry at priorities 0 and 2:
# VID 0 rewritten to 2 going up (cop 3), and only at 2 the way back, VID 2
# priority 2 to VID 0 (at 0 the untagged entry undoes the same tag, #560).
got=$(python3 /tmp/eapolrules.py /tmp/omcid-171-isp4-on.log 259)
check "#526 line, key on, GEM 259 descriptors: EAPOL up, down and VID 0 down beside the table rules" "$got" \
"dir 1 gen 7 outer 0x4 inner 0x1a vid 0 et none cop 3 tags 1
dir 1 gen 7 outer 0x4 inner 0x1a vid 0 et none cop 3 tags 1
dir 1 gen 7 outer 0x4 inner 0x4 vid 4096 et 0x888e cop 4 tags 0
dir 1 gen 7 outer 0x4 inner 0x4 vid 4096 et rest cop 1 tags 1
dir 2 gen 7 outer 0x4 inner 0x1a vid 2 et none cop 2 tags 0
dir 2 gen 7 outer 0x4 inner 0x1a vid 2 et none cop 3 tags 1
dir 2 gen 7 outer 0x4 inner 0x4 vid 4096 et 0x888e cop 4 tags 0
dir 2 gen 7 outer 0x4 inner 0xa vid 0 et none cop 2 tags 0"
check "#526 line: with the key off, the same GEM 259 descriptors less the three EAPOL ones" \
	"$(python3 /tmp/eapolrules.py /tmp/omcid-171-isp4-off.log 259)" \
	"$(printf '%s\n' "$got" | grep -v '888e\|inner 0xa vid 0 et none cop 2')"
check "#526 line, key on: no EAPOL descriptor on the other GEMs" \
	"$(for g in 256 257 258; do python3 /tmp/eapolrules.py /tmp/omcid-171-isp4-on.log $g; done | grep -c '888e\|inner 0xa vid 0 et none cop 2')" "0"
# The same line on the stick tags (type 1, mode 1, VID 2 priority 0), as in the
# bundles where the exchange completed: the EAPOL rules on the same GEM.
isp4_man() { # <name>: the #526 session, manual VID 2 priority 0
	sed -e 's/"VLAN_MANU_TAG_VID" Value="10"/"VLAN_MANU_TAG_VID" Value="2"/' \
	    "$FIX/omci-store-isp2.xml" > /var/config/lastgood.xml
	grep -v '^#' "$FIX/omci-session-isp4.txt" > /tmp/s-isp4.txt
	run171 "$1" /tmp/s-isp4.txt
}
isp4_man isp4-man
check "#526 line, stick tags VID 2, key on: the EAPOL rules on GEM 259, as with the OLT rules" \
	"$(rebuild /tmp/omcid-171-isp4-man.log 0 | grep eapol)" "$(printf '%s\n' "$EAPOL3" | sed 's|^|47/1102 gem 259 rule |')"

# H2. A table with no EtherType entry: the untagged add-tag rule is in the
# ordered region with the key off, and there it would take the EAPOL frames
# before the EAPOL row (second layout) could. With the key on it goes as
# REST, to the bottom region, behind the EAPOL row; the frames it matches are
# the same (test/odi_switch_bdgconn_extvlan_test.c).
store 0 0
sessionx 8100 8100 "$TRANS410" "$ADD100" "$DEF1" "$DEF2" > /tmp/s171-eapol-ev.txt
rm -f /var/config/odi.conf
run171 eapol-ev-off /tmp/s171-eapol-ev.txt
eapol_conf 1
run171 eapol-ev-on /tmp/s171-eapol-ev.txt
check "OLT table with no EtherType entry, key off: the untagged rule names no EtherType, no EAPOL rule" \
	"$(python3 /tmp/eapolrules.py /tmp/omcid-171-eapol-ev-off.log 657 | grep -c 'dir 1 gen 7 outer 0x4 inner 0x4 vid 4096 et none cop 1 tags 1')/$(rebuild /tmp/omcid-171-eapol-ev-off.log 0 | grep -c eapol)" "1/0"
check "key on: the same table rules and the three EAPOL rules on its GEM" \
	"$(rebuild /tmp/omcid-171-eapol-ev-on.log 0)" "47/0ffe gem 4094 rule forward-all vid -1 pri -1
$(printf '%s\n' "$EAPOL3" | sed 's|^|47/1002 gem 657 rule |')
47/1002 gem 657 rule ext-vlan vid -1 pri -1
47/1002 gem 657 rule ext-vlan vid 410 pri -1"
check "key on: the untagged rule goes as REST, behind the EAPOL row" \
	"$(python3 /tmp/eapolrules.py /tmp/omcid-171-eapol-ev-on.log 657 | grep 'dir 1 gen 7 outer 0x4 inner 0x4 vid 4096 et')" \
"dir 1 gen 7 outer 0x4 inner 0x4 vid 4096 et 0x888e cop 4 tags 0
dir 1 gen 7 outer 0x4 inner 0x4 vid 4096 et rest cop 1 tags 1"
check "key on: every other descriptor as with the key off" \
	"$(python3 /tmp/eapolrules.py /tmp/omcid-171-eapol-ev-on.log 657 | grep -v '888e\|et rest\|inner 0xa vid 0 et none cop 2')" \
	"$(python3 /tmp/eapolrules.py /tmp/omcid-171-eapol-ev-off.log 657 | grep -v 'dir 1 gen 7 outer 0x4 inner 0x4 vid 4096 et none cop 1 tags 1')"

# H3. Tables with no rule that tags the untagged frames: the key builds
# nothing, and says why once. A translation alone (untagged frames left to the
# class 84 side), and an untagged entry that adds no tag.
UNTAGPASS=f8000000f8000000000f8000000f8000   # untagged: nothing removed, nothing added
# (run171 sets $name, so the loop has a variable of its own.)
for t in notag:"$TRANS410" pass:"$TRANS410 $UNTAGPASS"; do
	tn=${t%%:*}
	# shellcheck disable=SC2086
	sessionx 8100 8100 ${t#*:} "$DEF1" "$DEF2" > /tmp/s171-eapol-$tn.txt
	rm -f /var/config/odi.conf
	run171 eapol-$tn-off /tmp/s171-eapol-$tn.txt
	eapol_conf 1
	run171 eapol-$tn-on /tmp/s171-eapol-$tn.txt
	check "OLT table, $tn: applied, no EAPOL rule with the key on" \
		"$(grep -c 'OLT rule not applied' /tmp/omcid-171-eapol-$tn-on.log) $(rebuild /tmp/omcid-171-eapol-$tn-on.log 0 | grep -c eapol)" "0 0"
	check "OLT table, $tn: key on, every descriptor as with the key off" \
		"$(dryblock /tmp/omcid-171-eapol-$tn-on.log)" "$(dryblock /tmp/omcid-171-eapol-$tn-off.log)"
	check "OLT table, $tn: key on, said once why it has no effect" \
		"$(grep -c 'VLAN_EAPOL_UNTAGGED has no effect: no rule of the line adds a tag to untagged frames' /tmp/omcid-171-eapol-$tn-on.log)" "1"
done
rm -f /var/config/odi.conf

# H4. A table that names EAPOL for untagged frames itself (here: to VID 300,
# the rest to VID 100): the OLT says what EAPOL gets, the key builds nothing,
# and the log says why.
EAPOL300=f8000000f8000005000f800000000964
sessionx 8100 8100 "$EAPOL300" "$ADD100" "$DEF1" "$DEF2" > /tmp/s171-eapol-names.txt
rm -f /var/config/odi.conf
run171 eapol-names-off /tmp/s171-eapol-names.txt
eapol_conf 1
run171 eapol-names-on /tmp/s171-eapol-names.txt
check "OLT table naming EAPOL: key on, no EAPOL rule, every descriptor as with the key off" \
	"$(rebuild /tmp/omcid-171-eapol-names-on.log 0 | grep -c eapol) $(dryblock /tmp/omcid-171-eapol-names-on.log | cksum)" \
	"0 $(dryblock /tmp/omcid-171-eapol-names-off.log | cksum)"
check "OLT table naming EAPOL: said once why" \
	"$(grep -c 'VLAN_EAPOL_UNTAGGED has no effect: an OLT rule (class 171) names EAPOL (EtherType 0x888e) for untagged frames itself' /tmp/omcid-171-eapol-names-on.log)" "1"
rm -f /var/config/odi.conf

# ---- the downstream half of the manual tag at any priority --------------------
# With the manual tag on a VID 1 to 4094 the downstream half of the add-tag
# rule matches the VID at every priority: its out tag priority (word 37 of
# the descriptor, the one the driver matches downstream) is the "any" value 8
# instead of the tag priority. Not with the manual VID 0, beside a class 84
# filter that goes by priority alone, or beside the class 171 rules of an IP
# host (the voice run of drv-test.sh), where the stock row stays and omcid
# says why. Never for a tag from the OLT. Issue 301; the idea and the guards
# follow odi-oss 370.
rm -f /var/config/odi.conf
cat > /tmp/anypri.py <<'PYRULES'
import re, struct, sys
rules, current, meta, words = [], [], None, []
for line in open(sys.argv[1]):
    m = re.search(r'\[dry\] serv \d+ ingress [0-9a-f]+ gem (\d+) dir (\d+)', line)
    if m:
        meta, words = tuple(map(int, m.groups())), []
    m = re.match(r'   [0-9a-f]{3}  ([0-9a-f]{32})', line)
    if m and meta:
        words.extend(struct.unpack('>4I', bytes.fromhex(m[1])))
        if len(words) == 40:
            current.append((meta, words))
            meta = None
    if 'bridge connections rebuilt' in line:
        rules, current = current, []
print('\n'.join(sorted(set('gem %d dir %d gen %d out vid %d pri %d' % (
    gem, d, w[9], w[38], w[37]) for (gem, d), w in rules))))
PYRULES
SAID='manual tag is stripped downstream only at VLAN_MANU_TAG_PRI'

eapol_run isp2 1 anypri-isp2
check "manual VID 10: the add-tag rule matches VID 10 at any priority (8)" \
	"$(python3 /tmp/anypri.py /tmp/omcid-171-anypri-isp2.log)" \
"gem 4094 dir 2 gen 5 out vid 0 pri 0
gem 657 dir 3 gen 5 out vid 10 pri 8"
check "manual VID 10: the rules are the same, nothing is said" \
	"$(rebuild /tmp/omcid-171-anypri-isp2.log 0) $(grep -c "$SAID" /tmp/omcid-171-anypri-isp2.log)" "$ISP2_MANUAL 0"
eapol_run isp1 1 anypri-isp1
check "manual VID 11 on ISP1: the add-tag rule at any priority, the others as before" \
	"$(python3 /tmp/anypri.py /tmp/omcid-171-anypri-isp1.log | grep -c 'out vid 11 pri 8')" "1"

eapol_run isp2 1 anypri-vid0 "$VID0"
check "manual VID 0: the add-tag rule keeps the tag priority" \
	"$(python3 /tmp/anypri.py /tmp/omcid-171-anypri-vid0.log | grep 'gem 657')" \
	"gem 657 dir 3 gen 5 out vid 0 pri 0"
check "manual VID 0: said once why" \
	"$(grep -c "$SAID with the manual VID 0" /tmp/omcid-171-anypri-vid0.log)" "1"

# A tag priority other than 0 shows the difference: the stock row names it.
PRI5='s/"VLAN_MANU_TAG_PRI" Value="0"/"VLAN_MANU_TAG_PRI" Value="5"/'
eapol_run isp2 1 anypri-pri5 "$PRI5"
check "manual VID 10, tag priority 5: any priority downstream, 5 up" \
	"$(python3 /tmp/anypri.py /tmp/omcid-171-anypri-pri5.log | grep 'gem 657') / $(rebuild /tmp/omcid-171-anypri-pri5.log 0 | grep 'gem 657')" \
	"gem 657 dir 3 gen 5 out vid 10 pri 8 / 47/1002 gem 657 rule manual-add vid 10 pri 5"
eapol_run isp2 1 anypri-pri5vid0 "$PRI5;$VID0"
check "manual VID 0, tag priority 5: the downstream row names priority 5" \
	"$(python3 /tmp/anypri.py /tmp/omcid-171-anypri-pri5vid0.log | grep 'gem 657')" \
	"gem 657 dir 3 gen 5 out vid 0 pri 5"

# A class 84 filter that goes by priority (FwdOp 0x08 on port 0004, built so
# by RTK_DEVINFO_SPECVER): the stock row stays, and omcid says why.
SPECPRI='/"VLAN_MANU_TAG_PRI"/a\
		<Value Name="RTK_DEVINFO_SPECVER" Value="0x0004:0x08"/>'
eapol_run isp1 1 anypri-prif "$SPECPRI"
check "a priority filter on ISP1: the add-tag rule keeps the tag priority" \
	"$(python3 /tmp/anypri.py /tmp/omcid-171-anypri-prif.log | grep -c 'out vid 11 pri 8')" "0"
check "a priority filter: said once why" \
	"$(grep -c "$SAID beside a VLAN filter (class 84) that goes by priority" /tmp/omcid-171-anypri-prif.log)" "1"

# A tag from the OLT (class 171, type 0): its downstream half keeps the
# priority, and nothing is said about the manual tag.
store 0 0
session "$ADD100P5" "$PASS1" "$PASS2" > /tmp/s171-anypri-olt.txt
run171 anypri-olt /tmp/s171-anypri-olt.txt
check "VLAN from the OLT: the downstream half keeps priority 5" \
	"$(python3 /tmp/anypri.py /tmp/omcid-171-anypri-olt.log | grep 'out vid 100')" \
	"gem 657 dir 3 gen 5 out vid 100 pri 5"
check "VLAN from the OLT: nothing said about the manual tag" \
	"$(grep -c "$SAID" /tmp/omcid-171-anypri-olt.log)" "0"

# ---- OMCI_MCAST_VID (odi.conf) ------------------------------------------------
# A multicast GEM (class 281) that no bridge port of TP type 6 points to has no
# rule, and its frames are dropped. With the key set it gets one downstream-only
# rule on its VID alone, tag kept (docs/SETTINGS.md, "OMCI_MCAST_VID"). The
# session is ISP2 without the class 47 instance 0ffe, the TP type 6 port that
# bridges its multicast GEM (class 281 instance 8ffe, GEM port 4094).
mcv_session() {
	grep -v '^#' "$FIX/omci-session-isp2.txt" |
		awk 'substr($0, 9, 8) == "002f0ffe" { next } { print }'
}
# mcv_run <name> <unbridged|bridged> [odi.conf line]
mcv_run() {
	if [ -n "${3:-}" ]; then printf '%s\n' "$3" > /var/config/odi.conf; else rm -f /var/config/odi.conf; fi
	if [ "$2" = bridged ]; then grep -v '^#' "$FIX/omci-session-isp2.txt" > /tmp/s-mcv.txt
	else mcv_session > /tmp/s-mcv.txt; fi
	tci_store isp2 1
	run171 "mcv-$1" /tmp/s-mcv.txt
}
# The 281 rule lines of the last rebuild.
mcv_lines() {
	awk '/\] 281\/[0-9a-f]+ gem [0-9]+ rule / { sub(/.*\] /, ""); cur = cur $0 "\n" }
	     /bridge connections rebuilt/ { last = cur; cur = "" }
	     END { printf "%s", last }' "$1"
}
# Every descriptor of the last rebuild, all 160 bytes of each (dryblock keeps
# only the headers on a busybox awk without interval expressions).
mcv_dry() {
	awk '/\[dry\] serv|^   [0-9a-f][0-9a-f][0-9a-f]  / { cur = cur $0 "\n" }
	     /bridge connections rebuilt/ { last = cur; cur = "" }
	     END { printf "%s", last }' "$1"
}
mcv_count() { mcv_dry "$1" | grep -c '\[dry\] serv'; }

# (a) key unset, class 281 unbridged: no extra rule, nothing said.
mcv_run unset unbridged
check "unbridged multicast GEM, key unset: no OMCI_MCAST_VID rule" "$(mcv_lines /tmp/omcid-171-mcv-unset.log)" ""
check "key unset: nothing said about the key" "$(grep -c 'OMCI_MCAST_VID' /tmp/omcid-171-mcv-unset.log)" "0"
mcv_run empty unbridged "OMCI_MCAST_VID="
check "key empty: every descriptor as with no key" \
	"$(mcv_dry /tmp/omcid-171-mcv-empty.log)" "$(mcv_dry /tmp/omcid-171-mcv-unset.log)"
check "key empty: nothing said about the key" "$(grep -c 'OMCI_MCAST_VID' /tmp/omcid-171-mcv-empty.log)" "0"

# (d) invalid values are ignored whole, and said once.
for bad in 0 1 4095 abc 21040 -5 " 2104" 0000 000000002104; do
	mcv_run bad unbridged "OMCI_MCAST_VID=$bad"
	check "OMCI_MCAST_VID='$bad': every descriptor as with no key" \
		"$(mcv_dry /tmp/omcid-171-mcv-bad.log)" "$(mcv_dry /tmp/omcid-171-mcv-unset.log)"
	check "OMCI_MCAST_VID='$bad': no rule" "$(mcv_lines /tmp/omcid-171-mcv-bad.log)" ""
	check "OMCI_MCAST_VID='$bad': said once that it is ignored" \
		"$(grep -c 'OMCI_MCAST_VID is not a VID 2 to 4094, ignored' /tmp/omcid-171-mcv-bad.log)" "1"
done

# (d2) leading zeros are read as the other numeric keys read them: 0210 and
# 02104 are 210 and 2104, whatever their length up to the buffer.
for z in "0210:210" "02104:2104" "002104:2104"; do
	mcv_run zero unbridged "OMCI_MCAST_VID=${z%%:*}"
	check "OMCI_MCAST_VID=${z%%:*}: one rule, VID ${z##*:}" \
		"$(mcv_lines /tmp/omcid-171-mcv-zero.log)" "281/8ffe gem 4094 rule mcast-vid vid ${z##*:} pri -1"
	check "OMCI_MCAST_VID=${z%%:*}: nothing said about the key being ignored" \
		"$(grep -c 'OMCI_MCAST_VID is not a VID' /tmp/omcid-171-mcv-zero.log)" "0"
done

# (e) a VID the OLT table only discards (an upstream ACL row on the UNI ports:
# no downstream row, no VLAN row) is not a VLAN a unicast rule owns: the key
# is applied. A translation that names the same VID is one, and stands it down.
DROP2104=f8000000841c0000c00f8000000f8000
TRANS2104=f8000000841c0000400f800000082c14
mcv_table() { # <name> <entry>...: the unbridged session, type 0, the entries and the default discards
	n=$1; shift
	printf 'OMCI_MCAST_VID=2104\n' > /var/config/odi.conf
	# shellcheck disable=SC2086
	sessionx 8100 8100 "$@" "$DEF1" "$DEF2" | awk 'substr($0, 9, 8) == "002f0ffe" { next } { print }' > "/tmp/s171-$n.txt"
	store 0 0
	run171 "$n" "/tmp/s171-$n.txt"
}
mcv_table mcv-drop "$DROP2104"
check "a discard of VID 2104 is in the table (an ACL rule)" \
	"$(rebuild /tmp/omcid-171-mcv-drop.log 0 | grep -c 'ext-vlan discard vid 2104')" "1"
check "OMCI_MCAST_VID 2104 beside a discard of 2104: the key is applied" \
	"$(mcv_lines /tmp/omcid-171-mcv-drop.log)" "281/8ffe gem 4094 rule mcast-vid vid 2104 pri -1"
check "and nothing is said about a unicast rule owning the VID" \
	"$(grep -c 'is a VLAN of a unicast rule of the line' /tmp/omcid-171-mcv-drop.log)" "0"
mcv_table mcv-trans "$TRANS2104"
check "OMCI_MCAST_VID 2104 beside a translation of 2104: stands down, as before" \
	"$(mcv_lines /tmp/omcid-171-mcv-trans.log)" ""
check "and says so once" \
	"$(grep -c 'OMCI_MCAST_VID 2104 is a VLAN of a unicast rule of the line, not applied' /tmp/omcid-171-mcv-trans.log)" "1"
store 0 0
rm -f /var/config/odi.conf

# (b) key 2104, unbridged: one downstream-only rule per UNI-side ingress.
mcv_run on unbridged "OMCI_MCAST_VID=2104"
check "unbridged multicast GEM, key 2104: one rule, on the multicast GEM, VID 2104 only" \
	"$(mcv_lines /tmp/omcid-171-mcv-on.log)" "281/8ffe gem 4094 rule mcast-vid vid 2104 pri -1"
check "and the unicast rules are the ones of before" \
	"$(rebuild /tmp/omcid-171-mcv-on.log 0)" "$(rebuild /tmp/omcid-171-mcv-unset.log 0)"
check "exactly one descriptor more than with no key" \
	"$(( $(mcv_count /tmp/omcid-171-mcv-on.log) - $(mcv_count /tmp/omcid-171-mcv-unset.log) ))" "1"
check "and nothing else changed: the descriptors before it are byte for byte the same" \
	"$(mcv_dry /tmp/omcid-171-mcv-unset.log)" \
	"$(mcv_dry /tmp/omcid-171-mcv-on.log | head -n $((11 * $(mcv_count /tmp/omcid-171-mcv-unset.log))))"
# The new descriptor (the last): service 1, uni_mask 5 as for every rule of this
# ingress (the driver drops the PON bit and takes the UNI alone), the downstream
# flow, dir 2 at +32, rule_gen 7 at +36, the filter with C-VID 2104 (0x838)
# tagged (inner_mode 0xa: tagged + VID) and no S-tag (outer_mode 4), both tag
# actions pass (4).
got=$(mcv_dry /tmp/omcid-171-mcv-on.log | awk '/\[dry\] serv/ { n++; w = "" } { w = w $0 "\n" } END { printf "%s", w }')
check "its header: downstream, on the multicast GEM, ingress the VEIP" \
	"$(printf '%s' "$got" | head -1 | sed 's/serv [0-9]* //')" "   [dry] ingress 0601 gem 4094 dir 2"
check "its descriptor: downstream, rule_gen 7, C-VID 2104 tagged, no S-tag, tags passed" \
	"$(printf '%s' "$got" | awk '/^   0[0-4]0  / { print $2 }')" \
"00000001000000000000000100000005
00000000000000000000000000000001
00000002000000070000000800001000
00000000000000080000083800000000
000000040000000a0000000000000004"

# (c) the OLT does bridge the multicast GEM (TP type 6): the key does nothing.
mcv_run bridged bridged
mcv_run bridgedon bridged "OMCI_MCAST_VID=2104"
check "bridged multicast GEM, key 2104: no OMCI_MCAST_VID rule" "$(mcv_lines /tmp/omcid-171-mcv-bridgedon.log)" ""
check "bridged multicast GEM, key 2104: every descriptor as with no key" \
	"$(mcv_dry /tmp/omcid-171-mcv-bridgedon.log)" "$(mcv_dry /tmp/omcid-171-mcv-bridged.log)"
rm -f /var/config/odi.conf

# ---- the OLT's class 78 drives the tagging (issue #530) --------------------
#
# An OLT that sends no class 171 on the UNI can name the tag in class 78 (VLAN
# tagging operation configuration data): UsTagOpMode 0x0f (not a G.988 value)
# or 1 with DsTagOpMode 1, UsTagTci the tag, association type 0 (Ethernet
# UNI). It is applied as the manual tag is, so the descriptors must be the
# ones VLAN_MANU_TAG_VID builds. The values here are made up.
#
# The body of a class 78 Create: UsTagOpMode, UsTagTci, DsTagOpMode, type,
# pointer.
rm -f /var/config/odi.conf

# session78 <isp> <class 78 frame body>...: the session of <isp> without its
# class 171 frames, then each class 78 instance given as "<inst> <body>".
session78() {
	isp=$1; shift
	grep -v '^#' "$FIX/omci-session-$isp.txt" |
		awk 'substr($0, 7, 6) == "0a00ab" { next } { print }'
	while [ $# -gt 0 ]; do
		frame 44 004e "$1" "$2"
		shift 2
	done
}
# store78 <isp> <type> <mode>: the store of <isp> with VLAN_CFG_TYPE <type>
store78() {
	sed -e "s/\"VLAN_CFG_TYPE\" Value=\"1\"/\"VLAN_CFG_TYPE\" Value=\"$2\"/" \
	    -e "s/\"VLAN_MANU_MODE\" Value=\"1\"/\"VLAN_MANU_MODE\" Value=\"$3\"/" \
	    "$FIX/omci-store-$1.xml" > /var/config/lastgood.xml
}
SAID78='vlan tag 78'
UNI78=0101
HOST78=0000

# 1. Mode 0x0f on the UNI, VID 100 priority 0: the add-tag rule, the rule
#    downstream, and the log says where the tag came from.
store78 isp2 0 0
session78 isp2 $UNI78 "0f006400000101" > /tmp/s78-0f.txt
run171 m78-0f /tmp/s78-0f.txt
got=$(rebuild /tmp/omcid-171-m78-0f.log 0)
check "class 78 mode 0x0f on the UNI: VLAN 100 is the add-tag rule" "$got" \
"47/0ffe gem 4094 rule manual-pass vid 100 pri 0
47/1002 gem 657 rule manual-add vid 100 pri 0"
got=$(grep -c 'untagged frames get VLAN 100 pri 0 from the OLT' /tmp/omcid-171-m78-0f.log)
check "and the log says where the tag came from" "$got" "1"

# 1b. VLAN_EAPOL_UNTAGGED follows the class 78 tag as it follows the manual
#     tag (odi-oss #526): the three EAPOL rules beside the add-tag rule.
eapol_conf 1
run171 m78-0f-eapol /tmp/s78-0f.txt
rm -f /var/config/odi.conf
check "class 78 tag, VLAN_EAPOL_UNTAGGED on: the add-tag rule and the three EAPOL rules" \
	"$(rebuild /tmp/omcid-171-m78-0f-eapol.log 0 | grep 'gem 657 ')" "$(printf '%s\n' "$EAPOL3" | sed 's|^|47/1002 gem 657 rule |')
47/1002 gem 657 rule manual-add vid 100 pri 0"
check "and nothing said about it having no effect" \
	"$(grep -c 'VLAN_EAPOL_UNTAGGED has no effect' /tmp/omcid-171-m78-0f-eapol.log)" "0"

# 2. Its priority is the TCI's (5 << 13 | 100).
session78 isp2 $UNI78 "0fa06400000101" > /tmp/s78-p5.txt
run171 m78-p5 /tmp/s78-p5.txt
got=$(rebuild /tmp/omcid-171-m78-p5.log 0 | sed -n 2p)
check "class 78 TCI priority 5 is kept" "$got" "47/1002 gem 657 rule manual-add vid 100 pri 5"

# 3. G.988 mode 1 with DsTagOpMode 1: the same rule.
session78 isp2 $UNI78 "01006401000101" > /tmp/s78-m1.txt
run171 m78-m1 /tmp/s78-m1.txt
got=$(rebuild /tmp/omcid-171-m78-m1.log 0)
check "class 78 mode 1, downstream strip: VLAN 100 is the add-tag rule" "$got" \
"47/0ffe gem 4094 rule manual-pass vid 100 pri 0
47/1002 gem 657 rule manual-add vid 100 pri 0"

# 3b. Mode 1 with a downstream mode that keeps the tag is not a rule this
#     builds: transparent, said once.
session78 isp2 $UNI78 "01006400000101" > /tmp/s78-m1d0.txt
run171 m78-m1d0 /tmp/s78-m1d0.txt
check "class 78 mode 1, DsTagOpMode 0: transparent" "$(rebuild /tmp/omcid-171-m78-m1d0.log 0)" "$TRANSPARENT"
check "and said once" \
	"$(grep -c "$SAID78: OLT tag not applied (a downstream mode that does not strip the tag)" /tmp/omcid-171-m78-m1d0.log)" "1"

# 3c. Mode 0 (no tagging), mode 2 (not modelled), and a VID that is not a
#     concrete one: transparent.
for shape in "00006400000101" "02006400000101" "0f000000000101" "0f106400000101"; do
	session78 isp2 $UNI78 "$shape" > /tmp/s78-bad.txt
	run171 m78-bad /tmp/s78-bad.txt
	check "class 78 body $shape: transparent" "$(rebuild /tmp/omcid-171-m78-bad.log 0)" "$TRANSPARENT"
done

# 4. The descriptors are the manual tag's: the manual store (VLAN_MANU_TAG_VID
#    10) against the same session with class 78 naming VLAN 10, on both line
#    shapes (ISP1 has class 84 lists, one of them naming the manual VID).
eapol_run isp2 1 m78-man-isp2
store78 isp2 0 0
session78 isp2 $UNI78 "0f000a00000101" > /tmp/s78-eq2.txt
run171 m78-eq-isp2 /tmp/s78-eq2.txt
check "ISP2: the class 78 tag has the descriptors of the manual tag" \
	"$(dryblock /tmp/omcid-171-m78-eq-isp2.log)" "$(dryblock /tmp/omcid-171-m78-man-isp2.log)"
check "ISP2: and those are not empty" \
	"$(dryblock /tmp/omcid-171-m78-eq-isp2.log | grep -c 'manual-add')" "1"
eapol_run isp1 1 m78-man-isp1
store78 isp1 0 0
session78 isp1 $UNI78 "0f000b00000101" > /tmp/s78-eq1.txt
run171 m78-eq-isp1 /tmp/s78-eq1.txt
check "ISP1: the class 78 tag has the descriptors of the manual tag" \
	"$(dryblock /tmp/omcid-171-m78-eq-isp1.log)" "$(dryblock /tmp/omcid-171-m78-man-isp1.log)"
check "ISP1: and the rules are the manual ones" \
	"$(rebuild /tmp/omcid-171-m78-eq-isp1.log 0)" "$(rebuild /tmp/omcid-171-m78-man-isp1.log 0)"

# 5. Class 171 on the UNI wins: its VLAN 100 stays with a class 78 naming 200.
store 0 0
{ session "$ADD100" "$DEF1" "$DEF2"; frame 44 004e $UNI78 "0f00c800000101"; } > /tmp/s78-171.txt
run171 m78-171 /tmp/s78-171.txt
got=$(rebuild /tmp/omcid-171-m78-171.log 0)
check "class 171 and class 78 on the UNI: the class 171 tag" "$got" \
"47/0ffe gem 4094 rule manual-pass vid 100 pri 0
47/1002 gem 657 rule manual-add vid 100 pri 0"
check "and class 78 is not said" "$(grep -c "$SAID78" /tmp/omcid-171-m78-171.log)" "0"
# A class 171 on the UNI that is not applied is still the class 171: transparent.
{ session "$COPYVID" "$DEF1" "$DEF2"; frame 44 004e $UNI78 "0f00c800000101"; } > /tmp/s78-171b.txt
run171 m78-171b /tmp/s78-171b.txt
check "class 171 on the UNI not applied, class 78 present: still transparent" \
	"$(rebuild /tmp/omcid-171-m78-171b.log 0)" "$TRANSPARENT"

# 6. A class 78 on the IP host (association type 1) is the management path:
#    nothing is built from it, nothing is said.
session78 isp2 $HOST78 "0f006400010000" > /tmp/s78-host.txt
run171 m78-host /tmp/s78-host.txt
check "class 78 on an IP host only: transparent" "$(rebuild /tmp/omcid-171-m78-host.log 0)" "$TRANSPARENT"
check "and nothing is said about it" "$(grep -c "$SAID78" /tmp/omcid-171-m78-host.log)" "0"
# Beside the UNI's, the host's instance changes nothing: the UNI's tag is applied.
session78 isp2 $HOST78 "0f00c800010000" $UNI78 "0f006400000101" > /tmp/s78-both.txt
run171 m78-both /tmp/s78-both.txt
check "class 78 on the IP host and the UNI: the UNI tag" "$(rebuild /tmp/omcid-171-m78-both.log 0 | sed -n 2p)" \
	"47/1002 gem 657 rule manual-add vid 100 pri 0"

# 7. The manual tag wins, and transparent mode reads no class 78 either.
store78 isp2 1 1
session78 isp2 $UNI78 "0f00c800000101" > /tmp/s78-man.txt
run171 m78-man /tmp/s78-man.txt
check "manual tag on: VLAN_MANU_TAG_VID 10 wins over class 78" "$(rebuild /tmp/omcid-171-m78-man.log 0 | sed -n 2p)" \
	"47/1002 gem 657 rule manual-add vid 10 pri 0"
store78 isp2 1 0
run171 m78-trans /tmp/s78-man.txt
check "transparent (type 1, mode 0): class 78 is not applied either" "$(rebuild /tmp/omcid-171-m78-trans.log 0)" "$TRANSPARENT"

# 8. The OLT changes it under a running omcid: a Set of the TCI follows, a
#    Delete goes back to transparent.
store78 isp2 0 0
session78 isp2 $UNI78 "0f006400000101" > /tmp/s78-a.txt
frame 48 004e $UNI78 "400000c8" > /tmp/s78-b.txt
frame 46 004e $UNI78 "" > /tmp/s78-c.txt
run171 m78-live /tmp/s78-a.txt /tmp/s78-b.txt /tmp/s78-c.txt
check "class 78 Create: VLAN 100" "$(rebuild /tmp/omcid-171-m78-live.log 1 | sed -n 2p)" \
	"47/1002 gem 657 rule manual-add vid 100 pri 0"
check "Set of the TCI: the rule follows to VLAN 200" "$(rebuild /tmp/omcid-171-m78-live.log 2 | sed -n 2p)" \
	"47/1002 gem 657 rule manual-add vid 200 pri 0"
check "Delete of the instance: back to transparent" "$(rebuild /tmp/omcid-171-m78-live.log 0 | sed -n 2p)" \
	"47/1002 gem 657 rule forward-all vid -1 pri -1"

# 9. The management VLAN against the VLANs of the OLT (MGMT_VLAN, docs/SWITCH.md).
#    omcid writes the VIDs its rules name to the odi_switch parameter
#    service_vids after every rebuild, and says once, with an event line, when
#    the VID asked for in mgmt_vlan is one of them (the driver keeps the rules
#    out then, host test odi_switch_mgmt_test). The parameters are two files
#    here (omcid -M), and the run is in apply mode, with the driver calls only
#    logged (omcid-drvtrace), as drv-test.sh runs it.
printf 'state 5 (O5)\nonu_id 26\nsn 4f44495400000001\neqd multiframe 0 inframe 0\nploam ds_rx 0 us_tx 0\nalloc_ids 1 348\n' > /tmp/gpon-guard

# guard <name> <want> <phase-file>...: apply mode, the parameter files in
# /tmp/mgmt-<name> with mgmt_vlan holding <want>; <want> 0 is the key off.
guard() {
	name=$1; want=$2; shift 2
	pdir=/tmp/mgmt-$name
	rm -rf "$pdir"; mkdir -p "$pdir"
	echo "$want" > "$pdir/mgmt_vlan"
	: > "$pdir/service_vids"
	log=/tmp/omcid-guard-$name.log
	: > "$log"
	$Q respond/build/omcid-drvtrace -a -w 6 -c "$CAPS" -g /tmp/gpon-guard -M "$pdir" > "$log" 2>&1 &
	pid=$!
	omcid_up "$log"
	for f in "$@"; do
		$Q cli/build/omcli --inject-file "$f" > /dev/null 2>&1
		settled "$log"
	done
	omcid_stop "$pid"
}
# listed <log> <n>: the VIDs said by the n-th "service VIDs" line.
listed() { grep '\] service VIDs: ' "$1" | sed -n "${2}p" | sed 's/.*service VIDs: //'; }

# a. The OLT puts VLAN 100 on the stick's service, then 200, then removes it
#    (the class 78 session of 8): MGMT_VLAN 100 is suspended at the first
#    rebuild and back at the second, once each, and the list follows.
store78 isp2 0 0
guard live 100 /tmp/s78-a.txt /tmp/s78-b.txt /tmp/s78-c.txt
check "service_vids: VLAN 100 after the Create" "$(listed /tmp/omcid-guard-live.log 1)" "100"
check "service_vids: VLAN 200 after the Set" "$(listed /tmp/omcid-guard-live.log 2)" "200"
check "service_vids: none after the Delete" "$(listed /tmp/omcid-guard-live.log 3)" "none"
check "the file holds the last list, empty" "$(cat /tmp/mgmt-live/service_vids)" ""
check "MGMT_VLAN 100 on the OLT's VLAN 100: suspended once, as a warning" \
	"$(grep '^event=mgmt_vlan ' /tmp/omcid-guard-live.log | head -n 1)" \
	"event=mgmt_vlan vid=100 action=suspended reason=olt_service_uses_vid"
check "and resumed once, when the service moves to 200" \
	"$(grep -c '^event=mgmt_vlan vid=100 action=resumed$' /tmp/omcid-guard-live.log)" "1"
check "and no other line of it" "$(grep -c '^event=mgmt_vlan ' /tmp/omcid-guard-live.log)" "2"

# b. A VID the OLT does not use, and the key off: no line.
guard free 50 /tmp/s78-a.txt /tmp/s78-b.txt /tmp/s78-c.txt
check "MGMT_VLAN 50, no service on it: no line" "$(grep -c '^event=mgmt_vlan ' /tmp/omcid-guard-free.log)" "0"
guard off 0 /tmp/s78-a.txt
check "MGMT_VLAN off: no line" "$(grep -c '^event=mgmt_vlan ' /tmp/omcid-guard-off.log)" "0"

# c. The issue: the stick adds the manual VID (10 on ISP2, VLAN_CFG_TYPE 1
#    with the manual tag on) and MGMT_VLAN is 10, so the service VLAN is the
#    management VLAN. The VID also comes from the manual store, not only from
#    class 171 or 78.
store78 isp2 1 1
grep -v '^#' "$FIX/omci-session-isp2.txt" > /tmp/s-guard-isp2.txt
guard manual 10 /tmp/s-guard-isp2.txt
check "manual tag VID 10 is in the list" "$(listed /tmp/omcid-guard-manual.log 1 | tr ',' '\n' | grep -c '^10$')" "1"
check "MGMT_VLAN 10 on the manual VID: suspended" \
	"$(grep -c '^event=mgmt_vlan vid=10 action=suspended ' /tmp/omcid-guard-manual.log)" "1"
check "the file holds the list" "$(grep -c '^10$\|^10,\|,10,\|,10$' /tmp/mgmt-manual/service_vids)" "1"

# d. Dry run: the list is said, nothing is written anywhere.
store78 isp2 0 0
rm -rf /tmp/mgmt-dry; mkdir -p /tmp/mgmt-dry; echo 100 > /tmp/mgmt-dry/mgmt_vlan
log=/tmp/omcid-guard-dry.log; : > "$log"
$Q respond/build/omcid -w 6 -c "$CAPS" -M /tmp/mgmt-dry > "$log" 2>&1 &
pid=$!
omcid_up "$log"
$Q cli/build/omcli --inject-file /tmp/s78-a.txt > /dev/null 2>&1
settled "$log"
omcid_stop "$pid"
check "dry run: the list is logged" "$(listed "$log" 1)" "100"
check "dry run: no file written, no event" "$(ls /tmp/mgmt-dry | tr '\n' ' ')$(grep -c '^event=mgmt_vlan ' "$log")" "mgmt_vlan 0"

# e. omcli vlan says when the driver keeps the management VLAN out.
rm -rf /tmp/mgmt-cli; mkdir -p /tmp/mgmt-cli; echo 100 > /tmp/mgmt-cli/mgmt_vlan_clash
log=/tmp/omcid-guard-cli.log; : > "$log"
$Q respond/build/omcid -w 6 -c "$CAPS" -M /tmp/mgmt-cli > "$log" 2>&1 &
pid=$!
omcid_up "$log"
got=$($Q cli/build/omcli vlan 2>&1 | grep '^mgmt vlan')
check "omcli vlan: the management VLAN is suspended, and why" "$got" \
	"mgmt vlan   100 suspended: the OLT uses VLAN 100 for a service (MGMT_VLAN is kept, and applies again when the OLT stops using it)"
echo 0 > /tmp/mgmt-cli/mgmt_vlan_clash
check "omcli vlan: nothing about it when no service holds it" "$($Q cli/build/omcli vlan 2>&1 | grep -c '^mgmt vlan')" "0"
omcid_stop "$pid"

# f. A multicast replace rule: the profile rewrites VLAN 4000 to 100 (ISP2,
#    type 3, TCI VID 100). The stream reaches the host port on 100, so 100 is
#    a VLAN of the OLT as much as 4000 is, and MGMT_VLAN 100 is suspended.
tci_store isp2 1
tci_session isp2 8005 03a064 4000 > /tmp/s-guard-rep.txt
guard rep 100 /tmp/s-guard-rep.txt
check "multicast replace 4000 -> 100: both VIDs are in the list" \
	"$(listed /tmp/omcid-guard-rep.log 1 | tr ',' '\n' | grep -c '^100$\|^4000$')" "2"
check "MGMT_VLAN 100 on the VID the replace rule writes: suspended" \
	"$(grep -c '^event=mgmt_vlan vid=100 action=suspended ' /tmp/omcid-guard-rep.log)" "1"

# g. OMCI_MCAST_VID: the rule it applies is a VLAN of the OLT as much as the
#    others (the stream reaches the host port on it), so MGMT_VLAN equal to it
#    is suspended. Not listed when the key is unset, invalid, or the GEM is
#    bridged (no rule applied).
tci_store isp2 1
mcv_session > /tmp/s-guard-mcv.txt
grep -v '^#' "$FIX/omci-session-isp2.txt" > /tmp/s-guard-mcvb.txt
echo "OMCI_MCAST_VID=2104" > /var/config/odi.conf
guard mcv 2104 /tmp/s-guard-mcv.txt
check "OMCI_MCAST_VID 2104 applied: the VID is in the list" \
	"$(listed /tmp/omcid-guard-mcv.log 1 | tr ',' '\n' | grep -c '^2104$')" "1"
check "MGMT_VLAN 2104 on the OMCI_MCAST_VID rule: suspended" \
	"$(grep -c '^event=mgmt_vlan vid=2104 action=suspended ' /tmp/omcid-guard-mcv.log)" "1"
guard mcvb 2104 /tmp/s-guard-mcvb.txt
check "OMCI_MCAST_VID 2104, GEM bridged (no rule): not in the list" \
	"$(listed /tmp/omcid-guard-mcvb.log 1 | tr ',' '\n' | grep -c '^2104$')" "0"
check "and MGMT_VLAN 2104 is not suspended" "$(grep -c '^event=mgmt_vlan vid=2104 action=suspended ' /tmp/omcid-guard-mcvb.log)" "0"
echo "OMCI_MCAST_VID=4095" > /var/config/odi.conf
guard mcvbad 4095 /tmp/s-guard-mcv.txt
rm -f /var/config/odi.conf
guard mcvoff 2104 /tmp/s-guard-mcv.txt
check "OMCI_MCAST_VID invalid: the list is the one of the key unset" \
	"$(listed /tmp/omcid-guard-mcvbad.log 1)" "$(listed /tmp/omcid-guard-mcvoff.log 1)"
check "and with the key unset the list holds the unicast VIDs only" \
	"$(listed /tmp/omcid-guard-mcvoff.log 1 | tr ',' '\n' | grep -c '^2104$')" "0"

# ---- the S-VLAN TPID at 0x8100 (SVLAN_TPID_8100) -----------------------------
#
# A line whose S-tag and C-tag both use TPID 0x8100 (odi-oss #586). With the
# "stag8100 1" line of /proc/odi_omci (omcid -o here) omcid plans an outer
# 0x8100 tag as the S-tag, and leaves out the entries that would leave three
# tags instead of refusing the table; without it, or with "stag8100 0", the
# rules are byte for byte what they were.
#
rm -f /var/config/odi.conf

# run171s <name> <0|1|none> <phase-file>...: run171 with omcid -o pointing at
# a /proc/odi_omci holding "stag8100 <0|1>" ("none": no -o, as before).
run171s() {
	name=$1; s8=$2; shift 2
	log=/tmp/omcid-171-$name.log
	: > "$log"
	if [ "$s8" = none ]; then
		$Q respond/build/omcid -w 6 -c "$CAPS" > "$log" 2>&1 &
	else
		printf 'registered: type=1 pid=1\nstag8100 %s\nframes_delivered 0\n' "$s8" > "/tmp/odi_omci-$name"
		$Q respond/build/omcid -w 6 -c "$CAPS" -o "/tmp/odi_omci-$name" > "$log" 2>&1 &
	fi
	pid=$!
	omcid_up "$log"
	for f in "$@"; do
		$Q cli/build/omcli --inject-file "$f" > /dev/null 2>&1
		settled "$log"
	done
	omcid_stop "$pid"
}

# The #586 table (S-VLAN 1001 outside the router C-VLAN, both 0x8100), from
# the issue text, which gives the rows but not their bytes: eight double-tag
# rows (outer priority p, VLAN 1001 added: three tags), eight single-tag rows
# (priority p, VLAN 1001 added at p, 6 written as 5), the untagged row (VLAN
# 1001 priority 0), and the two default discards.
QINQ=""
for p in 0 1 2 3 4 5 6 7; do
	q=$p; [ "$p" = 6 ] && q=5
	QINQ="$QINQ $(printf '%08x88000000000f8000%08x' $(((p << 28) | 0x08000000)) $(((p << 16) | 0x1f4c)))"
	QINQ="$QINQ $(printf 'f8000000%08x000f8000%08x' $(((p << 28) | 0x08000000)) $(((q << 16) | 0x1f4c)))"
done
QINQ="$QINQ f8000000f8000000000f800000001f4c $DEF1 $DEF2"
QINQ_RULES="47/0ffe gem 4094 rule forward-all vid -1 pri -1
47/1002 gem 657 rule ext-vlan vid -1 pri -1
47/1002 gem 657 rule ext-vlan vid -1 pri 0
47/1002 gem 657 rule ext-vlan vid -1 pri 1
47/1002 gem 657 rule ext-vlan vid -1 pri 2
47/1002 gem 657 rule ext-vlan vid -1 pri 3
47/1002 gem 657 rule ext-vlan vid -1 pri 4
47/1002 gem 657 rule ext-vlan vid -1 pri 5
47/1002 gem 657 rule ext-vlan vid -1 pri 6
47/1002 gem 657 rule ext-vlan vid -1 pri 7"
store 0 0
# shellcheck disable=SC2086 # QINQ is one entry a word on purpose
sessionx 8100 8100 $QINQ > /tmp/s171-qinq.txt
run171s qinq1 1 /tmp/s171-qinq.txt
check "stag8100 1, the #586 table: a rule for each single-tag row and the untagged row" \
	"$(rebuild /tmp/omcid-171-qinq1.log 0)" "$QINQ_RULES"
check "and the eight double-tag rows are left out, said once" \
	"$(grep -c 'ext vlan 171/0001 entry [0-9]*: 8 entries left out (a rule that leaves three tags on the frame), the rest applied' \
		/tmp/omcid-171-qinq1.log)" "1"
check "nothing is said about a rule not applied" "$(grep -c 'OLT rule not applied' /tmp/omcid-171-qinq1.log)" "0"
check "and the setting is said once" \
	"$(grep -c 'ext vlan: S-VLAN TPID 0x8100 (stag8100 1): an outer 0x8100 tag is planned as the S-tag' \
		/tmp/omcid-171-qinq1.log)" "1"
# The descriptors of the priority 3 row (struct omci_vlan_oper at +36,
# uapi/omci_bdgconn.h). Upstream (dir 1): +64 outer (S-tag) untagged, +68
# inner tagged with the priority (0x12), +76 outer action push (1), +88/+92
# priority 3 VID 1001 (0x3e9), +100 inner action pass (4), +132 two tags out,
# +148/+152 out tag priority 3 VID 1001. Downstream (dir 2): +40/+44 S-tag
# priority 3 VID 1001, +64 S-tag tagged with VID and priority (0x1a), +68 C-tag
# tagged, +76 outer action pop (2), +100 inner pass.
desc() { # <log> <rule line> <dir>: lines 020 to 090 of that descriptor
	awk -v rl="$2" -v d="dir $3" '
	    index($0, rl) && $0 ~ (rl "$") { on = 1; next }
	    on && / rule / { on = 0 }
	    on && /\[dry\] serv / { want = index($0, d) > 0; next }
	    on && want && /^   0[2-9]0  / { print $1, $2 }' "$1"
}
check "its upstream half: S 1001 priority 3 pushed in front of the C-tag of priority 3, kept" \
	"$(desc /tmp/omcid-171-qinq1.log 'rule ext-vlan vid -1 pri 3' 1 | grep -E '^0(4|5|6|8|9)0 ')" \
"040 00000004000000120000000000000001
050 000000000000000000000003000003e9
060 00000000000000040000000000000000
080 00000000000000020000000000000000
090 0000000000000003000003e900000000"
check "its downstream half: S 1001 priority 3 over a C-tag, the S-tag taken off" \
	"$(desc /tmp/omcid-171-qinq1.log 'rule ext-vlan vid -1 pri 3' 2 | grep -E '^0(2|4|6)0 ')" \
"020 000000020000000700000003000003e9
040 0000001a000000020000000000000002
060 00000000000000040000000000000000"

run171s qinq0 0 /tmp/s171-qinq.txt
run171s qinqn none /tmp/s171-qinq.txt
check "stag8100 0, the same table: transparent, as before" "$(rebuild /tmp/omcid-171-qinq0.log 0)" "$TRANSPARENT"
# The double-tag rows are left out (nothing names an S-tag), but a single-tag
# row that adds a 0x8100 tag in front of a 0x8100 one leaves two tags of one
# kind, which is still a refusal of the table.
check "and refused on a single-tag row (two tags of one kind left), once" \
	"$(grep -c 'ext vlan 171/0001 entry [0-9]*: OLT rule not applied (a rule that leaves two tags of one kind, or a C-tag outside an S-tag), transparent' \
		/tmp/omcid-171-qinq0.log)" "1"
check "and no entry is said to be left out" "$(grep -c 'left out' /tmp/omcid-171-qinq0.log)" "0"
check "stag8100 0: every descriptor and log line as with no stag8100 line" \
	"$(dryblock /tmp/omcid-171-qinq0.log; grep -o 'ext vlan.*' /tmp/omcid-171-qinq0.log)" \
	"$(dryblock /tmp/omcid-171-qinqn.log; grep -o 'ext vlan.*' /tmp/omcid-171-qinqn.log)"
check "stag8100 0: nothing said about the setting" "$(grep -c 'S-VLAN TPID' /tmp/omcid-171-qinq0.log)" "0"

# The same table with the two default rules passing instead of discarding
# (G.988 9.3.13: a default row is the rule of the frames no other row names,
# and "pass" is the state of a table that says nothing about them). A default
# builds no rule of its own, with the setting as without it, so the table
# applies as it did with the discards and nothing is refused or left out for
# them; the tagged frames no row names get the port pass rule, where the
# discards left them none: "tagged", as an entry that names no EtherType
# handles the untagged frames (ev_forward_all()); the explicit single-tag pass below is refused because it NAMES a frame
# and leaves it as a single 0x8100 tag. What the frames no row names do is for
# the class 84 rules, which the settings docs say do not suit such a line.
QINQP="${QINQ% $DEF1 $DEF2} $PASS1 $PASS2"
# shellcheck disable=SC2086
sessionx 8100 8100 $QINQP > /tmp/s171-qinqd.txt
run171s qinqd 1 /tmp/s171-qinqd.txt
check "stag8100 1, the #586 table with passing defaults: the same rules, and a tagged pass for the tagged frames no row names" \
	"$(rebuild /tmp/omcid-171-qinqd.log 0)" "$QINQ_RULES
47/1002 gem 657 rule tagged vid -1 pri -1"
check "and no default rule is refused or left out" \
	"$(grep -c 'a default rule\|OLT rule not applied' /tmp/omcid-171-qinqd.log)" "0"
check "and only the three-tag rows are left out, as with the discards" \
	"$(grep -c 'ext vlan 171/0001 entry [0-9]*: 8 entries left out (a rule that leaves three tags on the frame), the rest applied' \
		/tmp/omcid-171-qinqd.log)" "1"
run171s qinqd0 0 /tmp/s171-qinqd.txt
check "stag8100 0, the same table: refused on a single-tag row, as without defaults" \
	"$(grep -c 'OLT rule not applied (a rule that leaves two tags of one kind, or a C-tag outside an S-tag), transparent' /tmp/omcid-171-qinqd0.log)" "1"

# The #637 table (input and output TPID 0x8100, filter TPID field 5): two
# double-tag rows on two 0x8100 tags (VID 41 and VID 0 outside), two single-tag
# rows (VID 41, VID 0), the untagged row, and the two default discards. The
# double-tag rows are left out, as with the #586 table, the rest applied.
ent() { # <fop fov fot fip fiv fit et rt top tov tot tip tiv tit>: one entry, as build() in test/extvlan_test.c
	printf '%08x%08x%08x%08x' \
		$((($1 << 28) | ($2 << 15) | ($3 << 12))) \
		$((($4 << 28) | ($5 << 15) | ($6 << 12) | $7)) \
		$((($8 << 30) | ($9 << 16) | (${10} << 3) | ${11})) \
		$((((${12}) << 16) | (${13} << 3) | ${14}))
}
T637="$(ent 8 41 5 8 4096 0 0 1 15 4096 0 0 41 3) $(ent 15 4096 0 8 41 5 0 1 15 4096 0 0 41 2)"
T637="$T637 $(ent 8 0 5 8 4096 0 0 1 15 4096 0 0 41 3) $(ent 15 4096 0 8 0 5 0 1 15 4096 0 0 41 2)"
T637="$T637 $(ent 15 4096 0 15 41 5 0 0 15 4096 0 0 41 2) $DEF1 $DEF2"
# shellcheck disable=SC2086 # T637 is one entry a word on purpose
sessionx 8100 8100 $T637 > /tmp/s171-t637.txt
run171s t637 none /tmp/s171-t637.txt
check "the #637 table: the single-tag rows and the untagged row applied (a rule each), the two double-tag rows left out" \
	"$(rebuild /tmp/omcid-171-t637.log 0)" "47/0ffe gem 4094 rule forward-all vid -1 pri -1
47/1002 gem 657 rule ext-vlan vid -1 pri -1
47/1002 gem 657 rule ext-vlan vid 0 pri -1
47/1002 gem 657 rule ext-vlan vid 41 pri -1"
check "and the two are said to be left out, once" \
	"$(grep -c 'ext vlan 171/0001 entry [0-9]*: 2 entries left out (a double-tag rule on two tags of one kind), the rest applied' \
		/tmp/omcid-171-t637.log)" "1"
check "and nothing is said about a rule not applied" "$(grep -c 'OLT rule not applied' /tmp/omcid-171-t637.log)" "0"

# A refusal other than three tags still refuses the table: the #586 table and
# a row that passes C-VID 7 on alone, which would come back as an S-tag.
# shellcheck disable=SC2086
sessionx 8100 8100 $QINQ f800000080038000000f8000000f8000 > /tmp/s171-qinqp.txt
run171s qinqp 1 /tmp/s171-qinqp.txt
check "stag8100 1, the #586 table and a pass of C-VID 7: transparent" "$(rebuild /tmp/omcid-171-qinqp.log 0)" "$TRANSPARENT"
check "and the reason is the pass, not the double-tag rows" \
	"$(grep -c 'OLT rule not applied (a rule that leaves the frame one 0x8100 tag of its own' /tmp/omcid-171-qinqp.log)" "1"
check "and no entry is said to be left out" "$(grep -c 'left out' /tmp/omcid-171-qinqp.log)" "0"

# Three tags and nothing else to apply: the entries are left out, said, and
# the table comes to nothing (transparent).
sessionx 8100 8100 3800000088000000000f800000031f4c "$DEF1" "$DEF2" > /tmp/s171-qinq3.txt
run171s qinq3 1 /tmp/s171-qinq3.txt
check "stag8100 1, only a three-tag row: transparent" "$(rebuild /tmp/omcid-171-qinq3.log 0)" "$TRANSPARENT"
check "and it is said to be left out" "$(grep -c '1 entry left out (a rule that leaves three tags on the frame)' /tmp/omcid-171-qinq3.log)" "1"

# 0x88a8 under the setting: refused (an S-tag pushed with Output TPID 0x88a8).
sessionx 8100 88a8 "$SPUSH" "$DEF1" "$DEF2" > /tmp/s171-qinqs.txt
run171s qinqs 1 /tmp/s171-qinqs.txt
check "stag8100 1, an S-tag with Output TPID 0x88a8: transparent" "$(rebuild /tmp/omcid-171-qinqs.log 0)" "$TRANSPARENT"
check "and the reason names the 0x88a8 tag" \
	"$(grep -c 'OLT rule not applied (a 0x88a8 tag, which the switch does not read while its S-VLAN TPID is 0x8100)' /tmp/omcid-171-qinqs.log)" "1"

# The one shape (an untagged add and the default discards) is planned with
# the table under the setting: its tag is pushed as the S-tag.
session "$ADD100" "$DEF1" "$DEF2" > /tmp/s171-qinq1s.txt
run171s qinq1s 1 /tmp/s171-qinq1s.txt
check "stag8100 1, the #29 table: an ext-vlan rule, not the manual add-tag rule" \
	"$(rebuild /tmp/omcid-171-qinq1s.log 0)" "47/0ffe gem 4094 rule forward-all vid -1 pri -1
47/1002 gem 657 rule ext-vlan vid -1 pri -1"
run171s qinq1s0 0 /tmp/s171-qinq1s.txt
check "stag8100 0, the #29 table: the add-tag rule, as before" \
	"$(rebuild /tmp/omcid-171-qinq1s0.log 0)" "47/0ffe gem 4094 rule manual-pass vid 100 pri 0
47/1002 gem 657 rule manual-add vid 100 pri 0"

# On Router tags (VLAN_CFG_TYPE 1, the manual modes) the class 171 tables are
# not read, so the setting plans nothing there: the log says that, and not that
# an outer 0x8100 tag is planned as the S-tag (omcli vlan says the same).
store 1 1
run171s qinqt1 1 /tmp/s171-qinq1s.txt
check "stag8100 1 on VLAN_CFG_TYPE 1: said once as set and not used" \
	"$(grep -c 'ext vlan: S-VLAN TPID 0x8100 (stag8100 1): set, but no class 171 rule is planned with it: VLAN_CFG_TYPE 1 does not read the OLT rules' \
		/tmp/omcid-171-qinqt1.log)" "1"
check "and it does not say a tag is planned as the S-tag" \
	"$(grep -c 'is planned as the S-tag' /tmp/omcid-171-qinqt1.log)" "0"
store 0 0

# The #520 table, as that OLT sent it at OMCC 160: the double- and single-tag
# default rules add VLAN 1001 (priority and TPID copied), and untagged frames
# get VLAN 101. The double-tag default leaves three tags and is left out under
# the setting; the single-tag default adds a tag, which no default rule may,
# so the table is refused either way, on a different entry.
X520="e8000000e8000000000f000000081f48 f8000000e8000000000f000000081f48 f8000000f8000000000f000000000328"
# shellcheck disable=SC2086
sessionx 8100 8100 $X520 > /tmp/s171-x520.txt
run171s x520 1 /tmp/s171-x520.txt
run171s x5200 0 /tmp/s171-x520.txt
check "stag8100 1, the #520 table: transparent" "$(rebuild /tmp/omcid-171-x520.log 0)" "$TRANSPARENT"
# The entries were set in the order above and new ones go at the head of the
# list, so the single-tag default is entry 1 and the double-tag one entry 2.
check "refused on the single-tag default rule (entry 1), the three-tag one left out before it" \
	"$(grep -c 'ext vlan 171/0001 entry 1: OLT rule not applied (a default rule adds or removes tags), transparent' \
		/tmp/omcid-171-x520.log)" "1"
check "stag8100 0: refused as before, on the first default rule the one-shape check reads" \
	"$(grep -c 'ext vlan: OLT rule not applied (a default rule adds or removes tags), transparent' \
		/tmp/omcid-171-x5200.log)" "1"

# omcli vlan names the setting only when the driver says it is on.
for s8 in 1 0; do
	printf 'registered:\nstag8100 %s\n' "$s8" > "/tmp/odi_omci-vlan$s8"
	: > "/tmp/omcid-vlan-s8-$s8.log"
	$Q respond/build/omcid -w 6 -o "/tmp/odi_omci-vlan$s8" > "/tmp/omcid-vlan-s8-$s8.log" 2>&1 &
	pid=$!
	omcid_up "/tmp/omcid-vlan-s8-$s8.log"
	got0=$($Q cli/build/omcli vlan /tmp/store-vlan-t0m0.xml 2>&1 | grep '^svlan')
	got1=$($Q cli/build/omcli vlan /tmp/store-vlan-t1m1.xml 2>&1 | grep '^svlan')
	omcid_stop "$pid"
	if [ "$s8" = 1 ]; then
		check "omcli vlan, stag8100 1, type 0: the outer 0x8100 tag is the S-tag" "$got0" \
		      "svlan tpid  0x8100 (SVLAN_TPID_8100): an outer 0x8100 tag of the OLT rules is the S-tag"
		check "omcli vlan, stag8100 1, type 1: and no rule is planned with it" "$got1" \
		      "svlan tpid  0x8100 (SVLAN_TPID_8100), no rule planned with it: type 1 does not read the OLT rules"
	else
		check "omcli vlan, stag8100 0: no svlan line" "$got0$got1" ""
	fi
done

if [ "$fail" -eq 0 ]; then echo "all ok"; else echo "FAILED ($fail)"; fi
suite_exit

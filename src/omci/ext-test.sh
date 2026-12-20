#!/bin/sh
# SPDX-FileCopyrightText: 2026 Andre Ziviani
# SPDX-FileCopyrightText: 2026 e3v3se-dev
# SPDX-License-Identifier: GPL-2.0-or-later

# The extended OMCI message set (G.988 Annex A, respond/extmsg.c), which the
# OMCC version reported turns on: what a baseline-only version does (the drop,
# counted), and with 0xb0 every message type this daemon answers, in the format it
# arrived in, with the extended layouts checked byte for byte against the
# shapes of OpenOMCI's omci-lib-go (its *_test.go vectors are frames from
# real OLTs and ONUs). The baseline path runs between the extended ones in
# the same session and stays baseline.
#
# What is checked: an extended Get answers every asked attribute in one
# message where the baseline splits at 25 bytes; Create/Set/Delete,
# MIB reset/upload/upload-next (several entities packed per answer),
# Get all alarms (+next), Sync time, Reboot, Test, the software download
# (one long, unpadded section), malformed lengths and a bad
# CRC (dropped and counted), a repeated extended Set (answered from the
# retransmission cache), and the frames export of a whole extended frame
# (masked and --full).
#
# Run from src/omci, inside the toolchain image (make test-omci-ext):
#   docker run --rm -v "$PWD/../..":/src -w /src/src/omci "$(../../toolchain/image.sh diag)" \
#          sh ext-test.sh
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

wait_count() {
	i=0
	while [ "$i" -lt $(( $4 * 10 )) ]; do
		[ "$(grep -c -F -- "$2" "$1")" -ge "$3" ] && return 0
		sleep 0.1
		i=$((i + 1))
	done
	return 1
}

mkdir -p /var/config /var/run
rm -f /var/run/omcid-swimage /var/run/omcid-mib.snap /var/run/omcid-resume-decision

log=/tmp/omcid-ext.log
run() {
	rm -f "$log"
	: > "$log"
	$Q respond/build/omcid -d > "$log" 2>&1 &
	pid=$!
	wait_count "$log" "answering as" 1 20
}
stop() { kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; }

# omcc <decimal>: OMCC_VER in the config store, reported (omci-identity.on).
SW=/var/config/omci-identity.on
omcc() {
	sed "s/Value=\"176\"/Value=\"$1\"/" test/cfg_omcc_b0.xml > /var/config/lastgood.xml
	: > "$SW"
}

# answer <tci>: the logged answer to a transaction id, from the byte after
# the time column: omcid logs `-> ` and then the whole frame.
answer() {
	grep -- "^-> $1" "$log" | tail -1 | cut -c4-
}

# inj <frame hex>: inject one frame and wait for omcid to have handled it
# (inject_wait in testlib.sh: the answer, when one is asked for, and the
# omcli reply behind it). An extended frame is header and contents, the CRC
# is filled in by omcli --inject.
inj() {
	inject_wait "$log" "$1"
}

# inj_drop <frame hex>: inject a frame omcid must drop and wait for it to be
# handled: there is no answer to wait for, so a baseline Get of ONT data is
# sent behind it, and omcid takes the queue in order.
SYNC=0
inj_drop() {
	$Q cli/build/omcli --inject "$1" > /dev/null 2>&1
	SYNC=$((SYNC + 1))
	inject_wait "$log" "$(printf 'e%03x490a%s%s%s%060d00000028%08d' "$SYNC" 0100 0000 8000 0 0)"
}

# -------------------------------------------------- a baseline-only version
# No OMCC_VER reported: 0x80.
rm -f /var/config/odi.conf /var/config/lastgood.xml "$SW"
run
# Extended Get of ONU2-G, the vector from omci-lib-go's own tests. It is 16
# bytes: shorter than a baseline frame, so it is the length check that drops
# it, in the order the daemon has always used.
inj_drop 035e490b010100000002fffc
# A 48-byte frame with the extended device id reaches the identifier check,
# as it always has (omcli fills the trailer and CRC in).
inj_drop "$(printf '035e490b01010000fffc%060d00000028%08d' 0 0 | sed 's/^\(....49\)0b/\10b/')"
check "0x80: the extended frames are answered nothing" \
      "$(grep -c '^-> 035e' "$log")" "0"
check "0x80: and counted as a device-identifier drop" \
      "$(grep -c 'event=rx_reject reason=devid .* devid=11' "$log")" "1"
check "0x80: omcli state shows a length drop and the devid drop" \
      "$($Q cli/build/omcli state 2>&1 | grep -a '^rx dropped')" \
      "rx dropped : length 1  devid 1  crc 0  (trailer odd, answered: 0)"
check "0x80: no extended startup line" \
      "$(grep -c 'extended message set: accepted' "$log")" "0"
# A baseline Get asking the same attributes still splits at 25 bytes.
inj "$(printf '035e490a01010000fffc%060d00000028%08d' 0 0)"
check "0x80: the baseline Get is answered, and splits at 25 bytes" \
      "$(answer 035e | cut -c17-18)/$(answer 035e | cut -c19-22)/$(printf '%s' "$(answer 035e)" | wc -c)" \
      "09/f800/96"
stop

# Which versions offer the extended set: G.988 9.1.2 has 0x96 and 0xb0 to 0xb4
# with it, and 0x86 and 0xa0 to 0xa3 without. 176 stored but not reported (no
# omci-identity.on) is 0x80 on the wire, so it stays off too.
for v in 134:0 150:1 160:0 163:0 176:1 180:1; do
	omcc "${v%:*}"
	run
	inj_drop 035e490b010100000002fffc
	check "OMCC_VER ${v%:*}: extended Get answered ${v#*:} time(s)" \
	      "$(grep -c '^-> 035e290b' "$log")/$(grep -c 'extended message set: accepted' "$log")" "${v#*:}/${v#*:}"
	stop
done
omcc 176
rm -f "$SW"
run
inj_drop 035e490b010100000002fffc
check "OMCC_VER 176 stored, identity switch off: dropped, as 0x80 is reported" \
      "$(grep -c '^-> 035e' "$log")/$(grep -c 'extended message set: accepted' "$log")" "0/0"
stop

# -------------------------------------------------------- 0xb0, the full set
omcc 176
run
check "0xb0: the startup says so" \
      "$(grep -c 'extended message set: accepted (OMCC_VER 176,' "$log")" "1"

# ------------------------------------------------------- Get, long in one
# ONU2-G (257) attributes 1-14, 42 bytes: the baseline answer is result 9
# with the first 25 and the rest named in the failed mask; the extended one
# carries all of them.
inj 035e490b010100000002fffc
a=$(answer 035e)
check "ext Get: the answer is extended, AK set, device id 0x0b" \
      "$(printf '%s' "$a" | cut -c5-8)" "290b"
check "ext Get: class and instance echoed" \
      "$(printf '%s' "$a" | cut -c9-16)" "01010000"
check "ext Get: the contents length is 49 (result, mask, two masks, 42 values)" \
      "$(printf '%s' "$a" | cut -c17-20)" "0031"
check "ext Get: result 0, the asked mask answered, no masks set" \
      "$(printf '%s' "$a" | cut -c21-34)" "00fffc00000000"
check "ext Get: 42 bytes of values follow, the frame is 63 bytes" \
      "$(printf '%s' "$a" | wc -c)" "126"
check "ext Get: the request is logged as extended" \
      "$(grep -c '^<- get .*\[ext\]$' "$log")" "1"

# -------------------------------------------------------------- Get next
# Class 309 (ACL) instance 1, two 24-byte rows written by ONE extended Set
# (a baseline Set carries one row: 30 bytes of contents). Its attribute 2 is
# a table: the Get reports the length, the Get-Next walks it, and the
# extended chunk is the whole table in one answer.
padrow() {
	_r=$1
	while [ "${#_r}" -lt 48 ]; do _r="${_r}0"; done
	printf '%s' "$_r"
}
# The stored row (control word 00: what a Get reads back), and the same row
# as a Set writes it: control word 4000 says "write", the key and the data
# follow (tables-test.sh builds its rows the same way).
R1=$(padrow 000100fa0064e0000001e00000ff)
R2=$(padrow 000200fa0064e0000002e00000ff)
W1="4001${R1#????}"
W2="4002${R2#????}"
inj "0101440b013501000000"                      # Create 309/1, no values
check "ext Create: result 0 in a one-byte answer" \
      "$(answer 0101 | cut -c17-22)" "000100"
inj "0102480b0135010000320200$(printf '%s%s' "$W1" "$W2")"
check "ext Set: both rows stored by one message" \
      "$(answer 0102 | cut -c17-22)" "000100"
check "ext Set: the log names the mask" \
      "$(grep -c '^-> set mask 0200' "$log")" "1"
inj "0103490b0135010000020200"
check "ext Get of the table: result 0, mask 0200, no error masks, 48 bytes of table" \
      "$(answer 0103 | cut -c17-42)" "000b0002000000000000000030"
inj "01045a0b01350100000402000000"
check "ext Get-Next: one chunk carries the whole 48-byte table" \
      "$(answer 0104 | cut -c17-22)/$(answer 0104 | cut -c23-122)" \
      "003300/0200${R2}${R1}"

# ------------------------------------------------------ the baseline frame
# A baseline Get in the same session is still baseline: 48 bytes, no [ext].
inj "$(printf '0105490a01010000fffc%060d00000028%08d' 0 0)"
a=$(answer 0105)
check "baseline Get in the same session: 48 bytes, device id 0x0a" \
      "$(printf '%s' "$a" | cut -c5-8)/$(printf '%s' "$a" | wc -c)" "290a/96"
check "baseline Get: result 9, split at 25 bytes (as under 0x80)" \
      "$(printf '%s' "$a" | cut -c17-22)" "09f800"
check "baseline Get: not logged as extended" \
      "$(grep -c '^<- get .*tci 261 ' "$log")" "1"

# --------------------------------------------------------------- Set, long
# Large string (157) instance 1: a Create with nothing, then one extended
# Set carrying all four 26-byte parts (104 bytes; a baseline Set carries
# one).
inj 0110440b009d01000000
inj "0111480b009d0100006a7800$(printf '%052d%052d%052d%052d' 0 0 0 0)"
check "ext Set of 104 bytes in one message: stored" \
      "$(answer 0111 | cut -c17-22)" "000100"
inj "0112490b009d010000027800"
check "ext Get: the four parts come back in one answer, 100 value bytes" \
      "$(answer 0112 | cut -c17-20)/$(answer 0112 | cut -c35-38)" "006b/0000"

# ------------------------------------------------------- MIB reset/upload
inj 01134f0b000200000000
check "ext MIB reset: result 0" "$(answer 0113 | cut -c17-22)" "000100"
inj 01144d0b000200000000
n=$(grep '^-> [0-9]* upload records' "$log" | tail -1 | sed 's/^-> \([0-9]*\) upload records.*/\1/')
check "ext MIB upload: the stock 399 records" "$n" "399"
# The count announced is of the Next commands, and each takes one packed
# answer: the OLT asks for 0, 1, 2 ... up to it.
cmds=$((0x$(answer 0114 | cut -c21-24)))
check "ext MIB upload: the count announced is of packed answers" \
      "$(test "$cmds" -gt 1 && test "$cmds" -lt 20 && echo yes)" "yes"

# records <contents hex>: the entity blocks of a packed answer, walked by
# their own lengths (the values alone: class, instance and mask are not
# counted), one line each in the 32 bytes a baseline Next answers with.
records() {
	awk -v s="$1" '
	function hex(h,   i, v) {
		for (i = 1; i <= length(h); i++)
			v = v * 16 + index("123456789abcdef", substr(h, i, 1))
		return v
	}
	BEGIN {
		while (length(s) >= 16) {
			n = 12 + 2 * hex(substr(s, 1, 4))
			if (length(s) < 4 + n || n > 64) { print "bad length"; exit }
			r = substr(s, 5, n)
			while (length(r) < 64) r = r "00"
			print r
			s = substr(s, 5 + n)
		}
		if (length(s)) print "left over"
	}'
}
: > /tmp/ext-records
i=0
while [ "$i" -lt "$cmds" ] && [ "$i" -lt 40 ]; do
	tci=$(printf '1e%02x' "$i")
	inj "${tci}4e0b000200000002$(printf %04x "$i")"
	a=$(answer "$tci")
	records "$(printf '%s' "$a" | cut -c21-$((20 + 2 * 0x$(printf '%s' "$a" | cut -c17-20))))" \
		>> /tmp/ext-records
	i=$((i + 1))
done
inj "1eff4e0b000200000002$(printf %04x "$cmds")"
check "ext upload-next: past the last answer is a one-byte refusal" \
      "$(answer 1eff | cut -c17-22)" "000103"
check "ext upload-next: the last answer closes the upload" \
      "$(grep -c 'event=mib_upload_end entities=399 ' "$log")" "1"
# The same upload read with baseline Nexts: the same records, in order. ONU2-G
# holds the uptime, which moves between the two, so it is left out.
i=0
while [ "$i" -lt "$n" ]; do
	printf '%04x4e0a00020000%04x%060d0000002800000000\n' $((0x2000 + i)) "$i" 0
	i=$((i + 1))
done > /tmp/ext-baseline
$Q cli/build/omcli --inject-file /tmp/ext-baseline > /dev/null 2>&1
sync_send "$log"
sed -n 's/^-> 2[01]..2e0a00020000\(.\{64\}\).*/\1/p' "$log" > /tmp/ext-baseline
sed -i 's/^\(0101000007fc.\{12\}\).\{8\}/\1--------/' /tmp/ext-records /tmp/ext-baseline
check "a baseline upload of the same MIB is one record a command" \
      "$(wc -l < /tmp/ext-baseline | tr -d ' ')" "$n"
check "ext upload-next: the packed answers hold the same records, each once, in order" \
      "$(cmp /tmp/ext-records /tmp/ext-baseline 2>&1 && echo same)" "same"

# ------------------------------------------------- refusals, whole answers
# A refused Get still has its three masks and a refused Get next its one: an
# extended answer is not padded like a baseline one, so a lone result code
# would be a truncated frame to the OLT.
inj 0118490bfff0000000028000
check "ext Get of an unknown class: result 4 and three empty masks" \
      "$(answer 0118 | cut -c17-34)" "000704000000000000"
inj 01195a0b01000000000480000000
check "ext Get next for a table no Get asked for: result 3 and an empty mask" \
      "$(answer 0119 | cut -c17-26)" "0003030000"

# ---------------------------------------------- alarms, sync time, reboot
inj 01204b0b00020000000100
check "ext Get all alarms: count in a two-byte answer" \
      "$(answer 0120 | cut -c17-22)" "000200"
inj 01214c0b0002000000020001
check "ext Get all alarms next with no alarms: refused" \
      "$(answer 0121 | cut -c17-22)" "000103"
inj "0122580b01000000000707e20c0101301b"
check "ext Sync time: result 0, no offset" "$(answer 0122 | cut -c17-24)" "00020000"
inj 0123590b01000000000100
check "ext Reboot of ONU-G (not accepted by policy): result 2" \
      "$(answer 0123 | cut -c17-22)" "000102"
check "ext Reboot: the daemon is still there" \
      "$($Q cli/build/omcli state 2>&1 | grep -c '^onu state')" "1"

# ------------------------------------------------------------------- Test
inj "0124520b01078001000100"
check "ext Test of ANI-G: the response is extended, result 0" \
      "$(answer 0124 | cut -c5-8)/$(answer 0124 | cut -c17-22)" "320b/000100"
check "ext Test: the Test Result is still baseline (autonomous, by policy)" \
      "$(grep -c '^-> test result: ' "$log")/$(grep -c '^-> [0-9a-f]*1b0b' "$log")" "1/0"

# ------------------------------------------------------- software download
# A 100-byte image (0x00 to 0x63), its CRC-32 the same the swdl suite uses
# (ITC-T I.363.5: f2653e82), in ONE extended window of ONE 100-byte section:
# an extended section is not padded to a fixed width.
inj "0130530b0007000100080000000064010001"
check "ext Start: result 0, the window granted, zero instances" \
      "$(answer 0130 | cut -c17-24)" "00030000"
data=$(python3 -c "print(''.join('%02x' % i for i in range(100)))")
inj "0131540b00070001006500$data"
check "ext Download section: 100 bytes accepted, result 0" \
      "$(answer 0131 | cut -c17-24)" "00020000"
inj "0132550b00070001000bf2653e8200000064010001"
check "ext End: CRC matches, result 0" "$(answer 0132 | cut -c17-24)" "00020000"
check "ext End: the log says the image is discarded" \
      "$(grep -c 'crc olt f2653e82 ours f2653e82: ok; the image is discarded' "$log")" "1"
inj 0133560b00070001000100
check "ext Activate image 0: reported only" "$(answer 0133 | cut -c17-22)" "000100"

# ------------------------------------------------- a repeat, from the cache
inj "0134480b010000000003020080"
inj "0134480b010000000003020080"
check "a repeated extended Set: answered twice, with the same frame" \
      "$(grep -c '^-> 0134280b' "$log")/$(grep '^-> 0134280b' "$log" | sort -u | wc -l)" "2/1"
check "the repeat is logged as one" \
      "$(grep -c 'retransmission, answer repeated' "$log")" "1"

# ------------------------------------------------------------- malformed
# A good frame with its CRC broken: dropped, counted as crc.
inj_drop_raw() {
	$Q cli/build/omcli --inject-raw "$1" > /dev/null 2>&1
	SYNC=$((SYNC + 1))
	inject_wait "$log" "$(printf 'e%03x490a%s%s%s%060d00000028%08d' "$SYNC" 0100 0000 8000 0 0)"
}
inj_drop_raw 035e490b010100000002fffcdeadbeef
# Declared length past the frame.
inj_drop_raw 035e490b01010000ffff00000000
# A device id that is neither format (short, so the length check comes first,
# as it always has).
inj_drop_raw 035e490c010100000002fffc00000000
check "the malformed frames are counted per reason: two lengths, one CRC" \
      "$($Q cli/build/omcli state 2>&1 | grep -a '^rx dropped')" \
      "rx dropped : length 2  devid 0  crc 1  (trailer odd, answered: 0)"

# --------------------------------------------------------------- the export
inj 0203490b010100000002fffc
a=$(answer 0203)
full=$($Q cli/build/omcli frames --full 2>&1 | grep -- '-> 0203290b' | tail -1)
check "omcli frames --full carries the whole extended answer" \
      "$(printf '%s' "$full" | sed 's/^[0-9.]* -> //' | wc -c)" \
      "$(printf '%s' "$a" | wc -c)"
# ONU-G (256) attributes 10 and 11 are masked by identity (the logical ONU id
# and password): an extended Get of them shows eeee in the masked list and
# the stored bytes under --full.
inj "0204490b0100000000020060"
masked=$($Q cli/build/omcli frames 2>&1 | grep -- '-> 0204290b' | tail -1 | sed 's/^[0-9.]* -> //')
check "omcli frames masks the identity attributes of an extended answer" \
      "$(printf '%s' "$masked" | cut -c35-42)" "eeeeeeee"
check "and the masked answer's CRC is removed" \
      "$(printf '%s' "$masked" | rev | cut -c1-8 | rev)" "00000000"
full2=$($Q cli/build/omcli frames --full 2>&1 | grep -- '-> 0204290b' | tail -1 | sed 's/^[0-9.]* -> //')
check "omcli frames --full keeps the values and the CRC" \
      "$(printf '%s' "$full2" | cut -c35-42)" "00000000"
check "omcli frames --full: the CRC is there" \
      "$(test "$(printf '%s' "$full2" | rev | cut -c1-8 | rev)" != "00000000" && echo yes)" "yes"

# ------------------------------------------------ SIGHUP: the version changed
# OMCC_VER is an identity key: SIGHUP re-reads it and re-registers, so the OLT
# learns the new version, and the extended set goes off and on with it.
omcc 160
kill -HUP "$pid"
wait_count "$log" 'event=reload changed=identity' 1 10
check "SIGHUP: OMCC_VER 160 re-registers" \
      "$(grep -c 'event=reload changed=identity action=reregister keys=OMCC_VER' "$log")" "1"
inj_drop 0205490b010100000002fffc
check "SIGHUP: under a 0xa_ version the extended frame is dropped" \
      "$(grep -c '^-> 0205' "$log")" "0"
omcc 176
kill -HUP "$pid"
wait_count "$log" 'event=reload changed=identity' 2 10
inj 0206490b010100000002fffc
check "SIGHUP: back under 0xb0, the extended Get is answered" \
      "$(answer 0206 | cut -c17-20)" "0031"

stop

# ------------------------------------------------------ alarms, two in one
# The host link down and the received power low (omcid-drvtrace, as in
# alarms-test.sh): two entities with an alarm, one packed answer. The count
# announced is 1, the Next commands to come, not 2.
CAPS=020000ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00000000000000010000000300000002ffffffff000000000000001000000040000000800000000800000000000000100000000f00000440
printf 'state 5 (O5)\nonu_id 1\nsn 4f44495400000001\nalloc_ids 0\n' > /tmp/ext-gpon
printf '0\n' > /tmp/ext-link
printf '5 5000\n' > /tmp/omcid-ddm
rm -f /var/run/omcid-mib.snap
mv "$log" "$log.1"
: > "$log"
$Q respond/build/omcid-drvtrace -a -d -c "$CAPS" -g /tmp/ext-gpon -l /tmp/ext-link > "$log" 2>&1 &
pid=$!
omcid_up "$log"
need "$log" '^=> 0000100a000b010180' 10
need "$log" '^=> 0000100a0107800180' 10
inj 03014b0b00020000000100
check "ext Get all alarms: two entities, one answer to ask for" \
      "$(answer 0301 | cut -c17-24)/$(grep -c '^-> 2 entities with alarms' "$log")" "00020001/1"
inj 03024c0b0002000000020000
check "ext Get all alarms next 0: both records, 32 bytes each" \
      "$(answer 0302 | cut -c17-20)/$(answer 0302 | cut -c21-148 | fold -w 64 | cut -c1-10 | sort | tr '\n' ' ')" \
      "0040/000b010180 0107800180 "
inj 03034c0b0002000000020001
check "ext Get all alarms next 1: past the end" \
      "$(answer 0303 | cut -c17-22)" "000103"
stop
rm -f /tmp/omcid-ddm
cat "$log.1" "$log" > "$log.2" && mv "$log.2" "$log"
rm -f /var/config/lastgood.xml "$SW"
[ "$fail" -eq 0 ] || keep_log "$log" ext-test.log
if [ "$fail" -eq 0 ]; then echo "ext-test.sh: all checks passed"; else echo "FAILED ($fail)"; fi
suite_exit

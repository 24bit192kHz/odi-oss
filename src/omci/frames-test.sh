#!/bin/sh
# SPDX-FileCopyrightText: 2026 Andre Ziviani
# SPDX-License-Identifier: GPL-2.0-or-later

# omcli frames: the last OMCI frames as bytes, as text or as a pcap
# (respond/frames.c). What a frame from the OLT and an answer to it look
# like there, what the sharing mask hides (the values of the classes omcid
# keeps out of its log, the serial number and the MACs of the stick, the
# MACs learned on the LAN side, the contents of a frame that is not
# baseline) and what it leaves (headers, masks, result codes, every other
# attribute), --full, the pcap layout, and the ring wrapping at its size.
#
# Run from src/omci, inside the toolchain image (make test-omci-frames):
#   docker run --rm -v "$PWD/../..":/src -w /src/src/omci "$(../../toolchain/image.sh diag)" \
#          sh frames-test.sh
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

# frame <tci> <type> <class> <inst> <contents hex>: one baseline frame, the
# contents padded with zeros to 32 bytes; trailer, zero CRC (omcli --inject
# fills it in).
frame() {
	_c=$5
	while [ "${#_c}" -lt 64 ]; do _c="${_c}0"; done
	printf '%s%s0a%s%s%s0000002800000000' "$1" "$2" "$3" "$4" "$_c"
}

send() {
	inject_wait "$1" "$(frame "$2" "$3" "$4" "$5" "$6")"
}

# frames [--full]: the frame lines of omcli frames, without the time.
frames() {
	$Q cli/build/omcli frames "$@" 2>&1 | sed -n 's/^[0-9]*\.[0-9]\{6\} //p'
}

# line <dir> <tci+type>: the hex of the last frame with that direction and
# that start, in the output of frames (from stdin).
line() {
	grep -- "^$1 $2" | tail -1 | cut -c4-
}

mkdir -p /var/config /var/run /var/log
rm -f /var/config/odi.conf /var/config/lastgood.xml /var/config/lastgood_hs.xml \
      /var/config/omci-identity.on /var/run/omcid-mib.snap /var/run/omcid-resume-decision
printf 'state 5 (O5)\nonu_id 1\nsn 4f44495400000001\nalloc_ids 0\n' > /tmp/frames-gpon

log=/tmp/omcid-frames.log
: > "$log"
$Q respond/build/omcid -d -g /tmp/frames-gpon > "$log" 2>&1 &
pid=$!
omcid_up "$log"

got=$($Q cli/build/omcli frames 2>&1)
check "with no frame yet, an empty list" "$got" "0 frames, masked, 0 since start"

send "$log" 0001 4f 0002 0000 ""                         # MIB reset

# ------------------------------------------------ a request and its answer
out=$(frames --full)
check "the request from the OLT, as it came, CRC included" \
      "$(printf '%s\n' "$out" | line '<-' 00014f | cut -c1-16)" "00014f0a00020000"
check "the answer to it, with AK" \
      "$(printf '%s\n' "$out" | line '->' 00012f | cut -c1-16)" "00012f0a00020000"
check "48 bytes each" \
      "$(printf '%s\n' "$out" | line '<-' 00014f | wc -c)" "97"
crc=$(printf '%s\n' "$out" | line '<-' 00014f | cut -c81-96)
check "the CRC is the one the frame carried, not zero" \
      "$(test "$crc" != 0000000000000000 && echo set)" "set"

# ------------------------------------------- ONU-G: the serial number only
# A Get of ONU-G (256) attributes 1 (vendor id) and 3 (serial number).
send "$log" 0002 49 0100 0000 a000
full=$(frames --full | line '->' 0002290a)
masked=$(frames | line '->' 0002290a)
check "--full: vendor id and serial number in the answer" \
      "$(printf '%s' "$full" | cut -c17-46)" "00a0004f4449544f44495400000001"
check "masked: the vendor id stays, the serial number does not" \
      "$(printf '%s' "$masked" | cut -c17-46)" "00a0004f444954eeeeeeeeeeeeeeee"
check "masked: header and trailer unchanged, original CRC removed" \
      "$(printf '%s' "$masked" | cut -c1-16):$(printf '%s' "$masked" | cut -c81-96)" \
      "$(printf '%s' "$full" | cut -c1-16):0000002800000000"
check "masking leaves the captured frame intact for --full" \
      "$(frames --full | line '->' 0002290a)" "$full"
onug_full_frame=$full
onug_masked_frame=$masked

# --------------------------------- large string: a class kept out of the log
# Create large string (157) instance 1, then Set part 1 (attribute 2) to a
# URL with a login in it, then Get it back.
URL=687474703a2f2f757365723a7365637265744061637300000000   # http://user:secret@acs
send "$log" 0003 44 009d 0001 01
send "$log" 0004 48 009d 0001 "4000$URL"
send "$log" 0005 49 009d 0001 4000
full=$(frames --full)
masked=$(frames)
check "--full: the Set carries the URL" \
      "$(printf '%s\n' "$full" | line '<-' 0004480a | cut -c21-42)" "687474703a2f2f75736572"
check "masked: the Set keeps its attribute mask and nothing after it" \
      "$(printf '%s\n' "$masked" | line '<-' 0004480a | cut -c17-80)" \
      "4000eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
check "masked: the Create of the class is masked whole" \
      "$(printf '%s\n' "$masked" | line '<-' 0003440a | cut -c17-80)" \
      "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
check "masked: the Get answer keeps result and mask, not the value" \
      "$(printf '%s\n' "$masked" | line '->' 0005290a | cut -c17-30)" "004000eeeeeeee"
check "the secret is nowhere in the masked list" \
      "$(printf '%s\n' "$masked" | grep -c 7365637265)" "0"

for spec in '<- 0003440a' '<- 0004480a' '-> 0005290a'; do
	set -- $spec
	check "masked: CRC removed from $spec" \
	      "$(printf '%s\n' "$masked" | line "$1" "$2" | cut -c89-96)" "00000000"
done

# ------------------------- private WAN connection: credentials of the line
# Create class 249 instance 1 (its two set-by-create attributes), then Set
# the PPP user name (attribute 11) and Get it back: kept out of the log, and
# the dump shows the name as ** while the address mode stays readable.
PPP=6c696e65757365720000000000000000000000000000000000   # "lineuser", 25 bytes
send "$log" 0f01 44 00f9 0001 0201
send "$log" 0f02 48 00f9 0001 "0020${PPP}"
send "$log" 0f03 49 00f9 0001 0020
masked=$(frames)
check "249 masked: the Set keeps its attribute mask and nothing after it" \
      "$(printf '%s\n' "$masked" | line '<-' 0f02480a | cut -c17-24)" "0020eeee"
check "249: the user name is nowhere in the masked list" \
      "$(printf '%s\n' "$masked" | grep -c 6c696e6575736572)" "0"
check "249: the user name is in the --full list" \
      "$(frames --full | grep -c 6c696e6575736572)" "2"
dump=$($Q cli/build/omcli mib 249 1 2>&1)
check "249 dump: the user name is masked" \
      "$(printf '%s\n' "$dump" | grep -c -i -e 6c696e6575736572 -e lineuser)" "0"
check "249 dump: the address mode stays readable" \
      "$(printf '%s\n' "$dump" | grep -c 'ip_pMode *02')" "1"

# ------------------------------------- the bridge table: learned LAN MACs
# A Create of MAC bridge port config data (47) instance 1 brings its bridge
# table data (50) with it. A Get-Next of that table (attribute 1) answers
# the MACs the switch learned on the port, the router's among them: none
# here, without a switch, but the answer is masked by class, not by what it
# holds.
send "$log" 0010 44 002f 0001 ""
send "$log" 0011 5a 0032 0001 80000000
full=$(frames --full | line '->' 00113a0a)
masked=$(frames | line '->' 00113a0a)
check "--full: the Get-Next answer of the bridge table, as sent" \
      "$(printf '%s' "$full" | cut -c1-16)" "00113a0a00320001"
check "masked: header and result stay, the table contents do not" \
      "$(printf '%s' "$masked" | cut -c1-18):$(printf '%s' "$masked" | cut -c23-80)" \
      "$(printf '%s' "$full" | cut -c1-18):eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"

# ------------------------------------------------------ MIB upload next
send "$log" 0006 4d 0002 0000 ""                         # MIB upload
n=$(frames --full | line '->' 00062d0a | cut -c17-20)
i=0
while [ "$i" -lt "$((0x$n))" ]; do
	send "$log" "$(printf '%04x' $((0x100 + i)))" 4e 0002 0000 "$(printf '%04x' "$i")"
	i=$((i + 1))
done
# The upload-next answers that describe ONU-G (class 0100 in bytes 8-9) and
# carry its serial number (attribute 3, in mask bytes 12-13).
onug_full=$(frames --full | grep -- '^-> ....2e0a00020000' | cut -c4- |
	    grep '^.\{16\}0100' | grep -c 4f44495400000001)
onug_masked=$(frames | grep -- '^-> ....2e0a00020000' | cut -c4- |
	      grep '^.\{16\}0100' | grep -c 4f44495400000001)
check "--full: an upload-next answer for ONU-G carries the serial" \
      "$(test "$onug_full" -ge 1 && echo yes)" "yes"
check "masked: no upload-next answer carries it" "$onug_masked" "0"
# The circuit packs carry the same serial number (attribute 3).
check "masked: no frame at all carries it" \
      "$(frames | grep -c 4f44495400000001)" "0"

# ------------------------------------------- a frame that is not baseline
raw=$(frame 0007 49 0100 0000 a000 | sed 's/^\(......\)0a/\10b/')
$Q cli/build/omcli --inject-raw "$raw" > /dev/null 2>&1
sync_send "$log"
check "a dropped frame is kept too, extended device id and all" \
      "$(frames --full | line '<-' 0007490b | cut -c1-20)" "0007490b01000000a000"
check "masked: everything after its header" \
      "$(frames | line '<-' 0007490b | cut -c17-24)" "eeeeeeee"

# ------------------------------------------------------------------ pcap
pc=/tmp/frames.pcap
rm -f "$pc"
$Q cli/build/omcli frames --pcap "$pc" > /tmp/frames-pcap.out 2>&1
check "omcli frames --pcap FILE prints nothing, status 0" \
      "$?:$(cat /tmp/frames-pcap.out)" "0:"
nf=$($Q cli/build/omcli frames | tail -1 | cut -d' ' -f1)
check "the file is a header and one 78-byte record per frame" \
      "$(wc -c < "$pc" | tr -d ' ')" "$((24 + nf * 78))"
hex=$(od -An -v -tx1 "$pc" | tr -d ' \n')
check "big-endian magic, version 2.4, snaplen 65535, Ethernet" \
      "$(printf '%s' "$hex" | cut -c1-48)" "a1b2c3d40002000400000000000000000000ffff00000001"
check "first record: 62 bytes, OLT to ONU, EtherType 0x88b5, then the frame" \
      "$(printf '%s' "$hex" | cut -c65-124)" \
      "0000003e0000003e020000000002020000000001""88b5""00014f0a00020000"
check "second record: ONU to OLT" \
      "$(printf '%s' "$hex" | cut -c237-260)" "020000000001020000000002"
check "masked like the text: no serial, no secret" \
      "$(printf '%s' "$hex" | grep -c -e 4f44495400000001 -e 7365637265)" "0"
check "pcap carries the masked serial frame with its CRC removed" \
      "$(printf '%s' "$hex" | grep -F -c "$onug_masked_frame")" "1"
$Q cli/build/omcli frames --pcap "$pc" --full > /dev/null 2>&1
hex=$(od -An -v -tx1 "$pc" | tr -d ' \n')
check "--pcap with --full: the serial is there" \
      "$(printf '%s' "$hex" | grep -c 4f44495400000001)" "1"
check "--full pcap preserves the original serial frame and CRC" \
      "$(printf '%s' "$hex" | grep -F -c "$onug_full_frame")" "1"
got=$($Q cli/build/omcli frames --pcap 2>&1); rc=$?
check "--pcap without a file is refused" "$rc:$got" "1:% --pcap needs a file"
$Q cli/build/omcli frames --pcap /nonexistent/dir/x.pcap > /dev/null 2>&1
check "a file that cannot be written: status 1" "$?" "1"
$Q cli/build/omcli frames --bogus > /dev/null 2>&1
check "an unknown argument: status 1" "$?" "1"

# --------------------------------------------------------- the ring wraps
# 1100 Gets of ONT data, answered: 2200 more frames, over the 2048 kept. In
# two files: omcli --inject-file reads at most 64 KB of one.
i=0
for f in /tmp/frames-batch1 /tmp/frames-batch2; do
	: > "$f"
	n=$((i + 550))
	while [ "$i" -lt "$n" ]; do
		frame "$(printf '%04x' $((0x2000 + i)))" 49 0002 0000 8000 >> "$f"
		echo >> "$f"
		i=$((i + 1))
	done
	$Q cli/build/omcli --inject-file "$f" > /dev/null 2>&1
done
sync_send "$log"
last=$($Q cli/build/omcli frames | tail -1)
# 2048 baseline frames in the main ring, and the extended-device-id frame of
# the case above still whole in the extended ring: it is older than every
# baseline frame here and was never evicted.
check "the ring keeps the last 2048, and the extended frame whole" \
      "$(printf '%s' "$last" | cut -d' ' -f1-3)" "2049 frames, masked,"
check "and counts every one" \
      "$(test "$(printf '%s' "$last" | cut -d' ' -f4)" -gt 2048 && echo yes)" "yes"
check "the newest is the last line" \
      "$(frames | tail -1 | cut -c1-13)" "-> ff02290a01"
check "oldest first" \
      "$($Q cli/build/omcli frames | head -1 | sed 's/^[0-9]*\.[0-9]* //' | cut -c1-3)" "<- "

# ------------------------------------------- extended frames, whole
# An extended frame (device id 0b) is kept whole and masked by its own
# layout (G.988 A.3, as OpenOMCI omci-lib-go builds it): the contents length
# at bytes 8-9, the contents, then the 4-byte CRC that omcli --inject adds.
# omcid drops the format, so these frames are only recorded.
ext_hdr_get="0010290b010000000013"
ext_get="00a00000000000"
ext_vals="4f4449544f44495400000001"
ext_vals_masked="4f444954eeeeeeeeeeeeeeee"
# Get answer of ONU-G: result, mask, two error masks, then the values.
$Q cli/build/omcli --inject "$ext_hdr_get$ext_get$ext_vals" > /dev/null 2>&1
sync_send "$log"
full=$(frames --full | line '<-' 0010290b)
masked=$(frames | line '<-' 0010290b)
check "an extended frame is kept whole, CRC appended" \
      "$(printf '%s' "$full" | cut -c1-58):$(printf '%s' "$full" | wc -c)" \
      "$ext_hdr_get$ext_get$ext_vals:66"
check "its CRC is not zero" \
      "$(test "$(printf '%s' "$full" | cut -c59-66)" != 00000000 && echo set)" "set"
check "masked by the extended Get layout: serial hidden, CRC removed" \
      "$(printf '%s' "$masked" | cut -c1-66)" \
      "$ext_hdr_get$ext_get${ext_vals_masked}00000000"

# MIB upload next, two entity blocks: a two-byte length of the values, then
# class, instance, mask, values. The length counts the values only.
blk0="000c01000000a000$ext_vals"
blk1="000c01000001a000$ext_vals"
$Q cli/build/omcli --inject "00112e0b000200000028$blk0$blk1" > /dev/null 2>&1
sync_send "$log"
masked=$(frames | line '<-' 00112e0b)
check "extended MIB upload next: both blocks masked by their own layout" \
      "$(printf '%s' "$masked" | cut -c21-100)" \
      "000c01000000a000${ext_vals_masked}000c01000001a000${ext_vals_masked}"

# Bytes after the declared trailer are not part of any layout: masked.
$Q cli/build/omcli --inject-raw "0012290b010000000000000000001122334455667788" \
	> /dev/null 2>&1
sync_send "$log"
check "bytes past the trailer of an extended frame are masked" \
      "$(frames | line '<-' 0012290b | cut -c29-)" "eeeeeeeeeeeeeeee"

# The two rings are printed merged, oldest first.
send "$log" 5001 49 0100 0000 8000
$Q cli/build/omcli --inject "5002290b010000000000" > /dev/null 2>&1
sync_send "$log"
send "$log" 5003 49 0100 0000 8000
check "an extended frame sits between the baseline frames around it" \
      "$(frames --full | grep '^<- 500[123]' | cut -c4-7 | tr '\n' ' ')" \
      "5001 5002 5003 "

# The largest one: 1966 bytes of contents, 1980 on the line, through the
# queue, the ring, the text list and the pcap; and one byte more is refused.
zeros=$(printf '%03932d' 0)
$Q cli/build/omcli --inject "6001290b01000000""07ae$zeros" > /dev/null 2>&1
sync_send "$log"
big=$(frames --full | line '<-' 6001290b)
check "the largest extended frame is kept whole: 1980 bytes" \
      "$(printf '%s' "$big" | wc -c | tr -d ' ')" "3960"
check "and its CRC is the last four bytes, not zero" \
      "$(test "$(printf '%s' "$big" | cut -c3953-3960)" != 00000000 && echo set)" "set"
$Q cli/build/omcli frames --pcap "$pc" --full > /dev/null 2>&1
check "its pcap record holds all 1980 bytes and the 14 of Ethernet" \
      "$(od -An -v -tx1 "$pc" | tr -d ' \n' | grep -c 000007ca000007ca)" "1"
$Q cli/build/omcli --inject "6002290b01000000""07af${zeros}00" > /dev/null 2>&1
check "one byte more than an extended frame holds is refused" "$?" "1"

# 70 more extended frames: the extended ring keeps the last 64 of them.
: > /tmp/frames-ext
i=0
while [ "$i" -lt 70 ]; do
	printf '%04x290b010000000000\n' $((0x4000 + i)) >> /tmp/frames-ext
	i=$((i + 1))
done
$Q cli/build/omcli --inject-file /tmp/frames-ext > /dev/null 2>&1
sync_send "$log"
check "the extended ring keeps the last 64, oldest first" \
      "$(frames --full | grep -c '^<- ....290b'):$(frames --full | grep '^<- ....290b' | sed -n '1p;$p' | cut -c4-7 | tr '\n' ' ')" \
      "64:4006 4045 "

# ------------------------------------------- a file with CR LF line ends
# A blank line of such a file is a lone CR, and an indented comment is still a
# comment: neither ends the file.
{ printf '%s\r\n\r\n' "$(frame 3001 49 0002 0000 8000)"
  printf '  # a comment\r\n'
  printf '%s\r\n' "$(frame 3002 49 0002 0000 8000)"; } > /tmp/frames-crlf
got=$($Q cli/build/omcli --inject-file /tmp/frames-crlf 2>&1)
check "a blank CR LF line does not end the file" "$got" "injected 2 frames"
sync_send "$log"
check "and the frame behind it was answered" \
      "$(grep -c -e '^-> 3001' -e '^-> 3002' "$log")" "2"

# ----------------------------------------------------------- diag bundle
B=../../rootfs/skeleton/etc/scripts/diag-bundle.sh
check "diag-bundle.sh asks for the pcap" \
      "$(grep -v '^[[:space:]]*#' "$B" | grep -c 'omcli frames --pcap')" "1"
check "and never for the unmasked one" \
      "$(grep -v '^[[:space:]]*#' "$B" | grep 'omcli frames' | grep -c -e '--full')" "0"
# The text scrub never runs over it: it is captured outside the bundle
# and one place moves it in, after the scrub and before tar
# (test/diag_summary_test.sh checks the bytes).
check "and captures it outside the bundle" \
      "$(grep -v '^[[:space:]]*#' "$B" | grep -c 'omcli frames --pcap "\$work/omci.pcap"')" "1"
check "and one place puts it into the bundle" \
      "$(grep -v '^[[:space:]]*#' "$B" | grep -c '"\$b/pon/omci.pcap"')" "1"
check "after the text scrub and before tar" \
      "$(awk '/sed -f "\$script" "\$f"/ { s = NR } /mv "\$pcap" "\$b\/pon\/omci.pcap"/ { m = NR } /tar -czf/ { t = NR }
	      END { print (s && s < m && m < t) ? "yes" : "no" }' "$B")" "yes"

omcid_stop "$pid"
[ "$fail" -eq 0 ] || keep_log "$log" frames-test.log
if [ "$fail" -eq 0 ]; then echo "frames-test.sh: all checks passed"; else echo "FAILED ($fail)"; fi
suite_exit

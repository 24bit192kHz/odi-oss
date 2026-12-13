#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Andre Ziviani
# SPDX-License-Identifier: GPL-2.0-or-later

#
# rootfs/skeleton/etc/scripts/tz.sh, its apply.sh verb, its call from
# network.sh and the /etc/TZ link in the skeleton, off the device
# (POSIX_TZ_STRING).
#
# POSIX_TZ_STRING is a stock key, so the real flash wrapper edits a temporary
# copy of the stock-shaped lastgood.xml, and the zone file goes to a temporary
# directory through TZ_FILE.
#
# What is checked: the writer (a plain zone, a zone with daylight saving rules,
# a replaced value leaving no temporary, an empty key and an absent file, the
# values it refuses, each of them removing the file and exiting 1 on apply),
# a store that cannot be read, a slow one and a failed open, write or rename,
# each leaving the old file, the apply.sh verb, the call in network.sh, the
# link in the skeleton, and that the key reaches the file byte for byte
# through flash with a trailing newline.
set -u
cd "$(dirname "$0")/.." || exit 1
# shellcheck source=test/host-flock.sh disable=SC1091
. test/host-flock.sh
D=$PWD/rootfs/skeleton/etc/scripts
S=$D/tz.sh
F=$D/flash
A=$D/apply.sh
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
pass=0 fail=0
ok() { echo "ok    $1"; pass=$((pass + 1)); }
no() { echo "FAIL  $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/        /'; fail=$((fail + 1)); }
t() { if [[ $3 =~ $2 ]]; then ok "$1"; else no "$1" "wanted /$2/, got: $3"; fi; }
n() { if [[ $3 =~ $2 ]]; then no "$1" "did not want /$2/, got: $3"; else ok "$1"; fi; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1" "wanted [$2], got [$3]"; fi; }

mkdir -p "$T/bin" "$T/config" "$T/run"
cat > "$T/bin/timeout" <<'STUB'
#!/bin/sh
shift
exec "$@"
STUB
chmod +x "$T/bin/timeout"
# The stock store shape, with the key empty as the image template has it.
cat > "$T/config/lastgood.xml" <<'XML'
<Config_Information_File_8671B>
	<Dir Name="MIB_TABLE">
		<Value Name="POSIX_TZ_STRING" Value=""/>
	</Dir>
</Config_Information_File_8671B>
XML
: > "$T/config/lastgood_hs.xml"

export PATH="$T/bin:$PATH"
export FLASH=$F TZ_FILE=$T/run/TZ KMSG=$T/kmsg TIMEOUT=$T/bin/timeout TZ_SH=$S
export ODI_CONF=$T/config/odi.conf CS=$T/config/lastgood.xml HS=$T/config/lastgood_hs.xml TMPDIR_=$T

setkey() { "$F" set POSIX_TZ_STRING "$1" > /dev/null; }
file() { cat "$TZ_FILE" 2>/dev/null | tr '\n' '|'; }
fresh() { rm -f "$TZ_FILE" "$TZ_FILE".new.* "$T/kmsg"; : > "$T/kmsg"; }
# run MODE: tz.sh MODE; sets out and rc.
run() { out=$(sh "$S" "$1"); rc=$?; }

# ---- the key is one flash stores
t "flash stores POSIX_TZ_STRING" "^POSIX_TZ_STRING=CET-1CEST,M3.5.0,M10.5.0/3$" "$("$F" set POSIX_TZ_STRING 'CET-1CEST,M3.5.0,M10.5.0/3')"
t "and reads it back" "^POSIX_TZ_STRING=CET-1CEST,M3.5.0,M10.5.0/3$" "$("$F" get POSIX_TZ_STRING)"
t "an empty value is stored (the key stays, empty)" "^POSIX_TZ_STRING=$" "$("$F" set POSIX_TZ_STRING '')"
n "flash refuses angle brackets, so the quoted form cannot be stored" "^POSIX_TZ_STRING=" "$("$F" set POSIX_TZ_STRING '<-03>3' 2>&1)"

# ---- the writer
for v in 'ICT-7' 'CET-1CEST,M3.5.0,M10.5.0/3' 'BRT3' 'EST5EDT' 'NZST-12NZDT,M9.5.0,M4.1.0/3' 'IST-5:30' 'AEST-10AEDT,J60/2,J300/3'; do
	fresh; setkey "$v"
	run apply
	eq "apply $v: exit 0" 0 "$rc"
	eq "apply $v: the file is the value and a newline" "$v|" "$(file)"
	t "apply $v: event=written" "event=written time zone $v" "$out"
	t "apply $v: logged at notice" "^<5>tz: event=written " "$(cat "$T/kmsg")"
done

fresh; setkey "ICT-7"; run boot
eq "boot: the file is written" "ICT-7|" "$(file)"
eq "boot: exit 0" 0 "$rc"
# the file ends in exactly one newline: the library refuses a line without it
eq "the file ends with a newline" "0a" "$(tail -c 1 "$TZ_FILE" | od -An -tx1 | tr -d ' ')"
eq "the file is one line" 1 "$(wc -l < "$TZ_FILE" | tr -d ' ')"

fresh; setkey "ICT-7"; sh "$S" apply > /dev/null; setkey "CET-1CEST,M3.5.0,M10.5.0/3"; sh "$S" apply > /dev/null
eq "a second value replaces the first" "CET-1CEST,M3.5.0,M10.5.0/3|" "$(file)"
eq "no temporary is left beside the file" "" "$(find "$T/run" -type f ! -name TZ)"

# ---- empty key: no file, UTC
fresh; setkey "ICT-7"; sh "$S" apply > /dev/null; setkey ""
run apply
eq "empty key: exit 0" 0 "$rc"
[ ! -e "$TZ_FILE" ] && ok "empty key: the file is removed" || no "empty key: the file is removed" "$(file)"
t "empty key: event=none" "event=none" "$out"
fresh; setkey ""; run boot
[ ! -e "$TZ_FILE" ] && ok "empty key at boot: no file" || no "empty key at boot: no file" "$(file)"
eq "empty key at boot: exit 0" 0 "$rc"

# ---- values it refuses: no file, one line why, apply exits 1, boot exits 0
long=$(printf 'A%.0s' $(seq 1 70))
# A value that holds a quote, < or & never reaches the store through flash;
# a hand-edited store can, so write the XML straight in for those.
rawset() { sed "s/\(Name=\"POSIX_TZ_STRING\" Value=\"\)[^\"]*\"/\1$1\"/" "$CS" > "$CS.n" && mv "$CS.n" "$CS"; }
bad() {
	name=$1 val=$2 want=$3
	fresh; setkey "ICT-7"; sh "$S" apply > /dev/null
	rawset "$val"
	run apply
	eq "refused ($name): apply exits 1" 1 "$rc"
	[ ! -e "$TZ_FILE" ] && ok "refused ($name): the file is removed" || no "refused ($name): the file is removed" "$(file)"
	t "refused ($name): event=invalid with the reason" "event=invalid .*$want" "$out"
	run boot
	eq "refused ($name): boot exits 0" 0 "$rc"
	[ ! -e "$TZ_FILE" ] && ok "refused ($name): boot writes nothing" || no "refused ($name): boot writes nothing" "$(file)"
}
bad "space" "ICT -7" "only letters"
bad "angle brackets" "\&lt;-03\&gt;3" "only letters"
bad "a semicolon" "ICT-7;reboot" "only letters"
bad "a backtick" 'ICT-7`id`' "only letters"
bad "a dollar sign" 'ICT-7$x' "only letters"
bad "a backslash" 'ICT-7\\\\n' "only letters"
bad "too long" "${long}3" "longer than 64"
bad "no zone name" "-7" "three or more letters"
bad "a short name" "IC-7" "three or more letters"
bad "no offset" "ICT" "three or more letters"
bad "a leading colon" ":ICT-7" "three or more letters"
bad "digits first" "7ICT" "three or more letters"
# the longest value that is accepted
fresh; rawset "$(printf 'A%.0s' $(seq 1 61))-7"; run apply
eq "64 characters: accepted" 0 "$rc"
setkey ""

# ---- a store that cannot be read leaves the file as it was
printf '#!/bin/sh\nexit 1\n' > "$T/flash-fail"; chmod +x "$T/flash-fail"
printf '#!/bin/sh\necho "GET fail." >&2\nexit 1\n' > "$T/flash-nokey"; chmod +x "$T/flash-nokey"
printf '#!/bin/sh\nexec sleep 30\n' > "$T/flash-slow"; chmod +x "$T/flash-slow"
for f in flash-fail flash-nokey; do
	fresh; setkey "ICT-7"; sh "$S" apply > /dev/null
	out=$(FLASH=$T/$f sh "$S" apply); rc=$?
	eq "$f: apply exits 1" 1 "$rc"
	eq "$f: the file is left as it was" "ICT-7|" "$(file)"
	t "$f: event=read_failed" "event=read_failed" "$out"
	out=$(FLASH=$T/$f sh "$S" boot); rc=$?
	eq "$f: boot exits 0" 0 "$rc"
done
# a slow store: the read is bounded by the real timeout, when there is one
realpath_=${PATH#"$T/bin:"}
rt=$(PATH=$realpath_ command -v timeout || PATH=$realpath_ command -v gtimeout)
if [ -n "$rt" ]; then
	fresh; setkey "ICT-7"; sh "$S" apply > /dev/null
	start=$(date +%s)
	out=$(FLASH=$T/flash-slow TIMEOUT=$rt IO_S=1 sh "$S" apply); rc=$?
	elapsed=$(( $(date +%s) - start ))
	eq "a slow store: apply exits 1" 1 "$rc"
	[ "$elapsed" -le 5 ] && ok "a slow store: bounded by IO_S ($elapsed s)" || no "a slow store: bounded by IO_S" "$elapsed s"
	eq "a slow store: the file is left as it was" "ICT-7|" "$(file)"
else
	ok "a slow store: skipped, no timeout on this host"
fi

# ---- write failures: each against the real file. The three ways in: the
# temporary file cannot be opened (a read-only directory), the write fails
# after the open (file size limit 0, SIGXFSZ ignored: printf gets EFBIG), and
# the rename fails (a mv that exits 1). The old file must stay, with no
# temporary beside it.
mkdir -p "$T/failmv"
printf '#!/bin/sh\nexit 1\n' > "$T/failmv/mv"
chmod +x "$T/failmv/mv"
leftover() {
	left=
	for f in "$T"/run/*; do [ -e "$f" ] || continue; [ "${f##*/}" = TZ ] || left="$left ${f##*/}"; done
	printf '%s' "$left"
}
for how in open write rename; do
	if [ "$how" = open ] && [ "$(id -u)" = 0 ]; then
		ok "open failure: skipped, root opens a file in a read-only directory"
		continue
	fi
	for verb in apply boot; do
		fresh; setkey "ICT-7"; sh "$S" apply > /dev/null
		setkey "CET-1"
		case $how in
		open) chmod 555 "$T/run"; out=$(sh "$S" "$verb"); rc=$?; chmod 755 "$T/run" ;;
		write) out=$( (trap '' XFSZ; ulimit -f 0; exec sh "$S" "$verb") ); rc=$? ;;
		rename) out=$(PATH="$T/failmv:$PATH" sh "$S" "$verb"); rc=$? ;;
		esac
		if [ "$verb" = apply ]; then eq "$how failure, $verb: exits 1" 1 "$rc"; else eq "$how failure, $verb: exits 0" 0 "$rc"; fi
		t "$how failure, $verb: event=write_failed" "event=write_failed" "$out"
		eq "$how failure, $verb: the old file is kept" "ICT-7|" "$(file)"
		eq "$how failure, $verb: no temporary left" "" "$(leftover)"
	done
done

# ---- status
fresh; setkey "ICT-7"; sh "$S" apply > /dev/null
eq "status" "key=ICT-7 file=ICT-7" "$(sh "$S" status | tr '\n' ' ' | sed 's/ $//')"
sh "$S" bogus > /dev/null 2>&1; eq "an unknown verb exits 2" 2 "$?"

# ---- apply.sh tz: the writer, nothing signalled
cat > "$T/runapply.sh" <<'RUN'
pidof() { echo 111; }
pgrep() { :; }
kill() { printf 'signal %s\n' "$*"; return 0; }
. "$APPLY_SCRIPT" tz
RUN
fresh; setkey "ICT-7"
out=$(APPLY_SCRIPT=$A bash "$T/runapply.sh"); rc=$?
eq "apply.sh tz: exit 0" 0 "$rc"
eq "apply.sh tz: the file is written" "ICT-7|" "$(file)"
n "apply.sh tz: nothing is signalled" "signal" "$out"
setkey "bad value"
out=$(APPLY_SCRIPT=$A bash "$T/runapply.sh"); rc=$?
eq "apply.sh tz: a refused value exits 1" 1 "$rc"
setkey ""
out=$(sh "$A" bogus 2>&1)
t "the usage line names tz" "dns\|tz\|igmp" "$out"
t "the usage line lists tz as a word" "\|tz\|" "$out"

# ---- where it is called
line() { grep -n "$2" "$1" | head -n 1 | cut -d: -f1; }
tl=$(line "$D/network.sh" 'TZ_SH" boot')
dl=$(line "$D/network.sh" 'DNS_SH" boot')
if [ -n "$tl" ] && [ -n "$dl" ] && [ "$tl" -gt "$dl" ]; then ok "network.sh writes the zone at boot, after the resolver"
else no "network.sh writes the zone at boot" "tz line [$tl], dns line [$dl]"; fi

# ---- the link in the image, and the key left to the stock store
eq "skeleton: /etc/TZ points into /var/run" "/var/run/TZ" "$(readlink rootfs/skeleton/etc/TZ)"
n "POSIX_TZ_STRING is a stock key: not in the odi-only list of flash" "POSIX_TZ_STRING" "$(grep '^ODI_KEYS=' "$F")"
t "the image template carries the key, empty" 'Name="POSIX_TZ_STRING" Value=""' "$(cat rootfs/skeleton/etc/config-template/lastgood.xml)"

echo
echo "tz_test: $pass passed, $fail failed"
[ "$fail" = 0 ]

#!/bin/sh
# SPDX-FileCopyrightText: 2026 Andre Ziviani
# SPDX-License-Identifier: GPL-2.0-or-later

#
# tz.sh -- the time zone of the stick, from the stock key POSIX_TZ_STRING
# (docs/SETTINGS.md). The C library reads /etc/TZ, a symlink in the image
# (read-only squashfs) to /var/run/TZ in RAM, the same way /etc/resolv.conf
# points into /var/run. This script is the only writer of that file.
#
#     tz.sh boot      network.sh, once the store is readable: writes the file
#                     from the key (removes it when the key is empty or not
#                     usable). Returns at once, exit 0.
#     tz.sh apply     the same, live (apply.sh tz). Exit 1 when the key is not
#                     usable, when the file could not be written or removed,
#                     or when the key could not be read (event=read_failed;
#                     the file is left as it was).
#     tz.sh status    key= (as stored) and file= (what is written)
#
# The key holds a POSIX TZ string such as ICT-7 (UTC+7, the sign is inverted:
# the value is what to add to local time to get UTC), or
# CET-1CEST,M3.5.0,M10.5.0/3 (with daylight saving). The zone name is three
# or more letters, then the offset. The quoted form with angle brackets
# (<-03>3) is not accepted: the store refuses a < in a value. Any three
# letters name the zone, so BRT3 is the same offset.
# This script checks the value again whatever the web UI did: only letters,
# digits and + - , . / : are allowed, at most 64 characters, starting with
# three letters and a number. A value that fails is not written, the file is
# removed (UTC) and the reason is logged.
#
# With no file the C library has no zone and uses UTC, which is how this image
# has always run. An empty file would do the same, but no file is the plain
# state. The file is built beside the target and renamed over it, so a reader
# never sees a half-written file. The library wants the line to end in a
# newline.
#
# Every outcome is one line to the kernel log (notice) and to stdout:
#     tz: event=NAME TEXT
set -u

# confd starts its children with no environment; export a PATH so that
# commands started through busybox timeout find /sbin and /usr/sbin too.
PATH=${PATH:+$PATH:}/sbin:/usr/sbin:/bin:/usr/bin
export PATH

FLASH=${FLASH:-/etc/scripts/flash}
TZ_FILE=${TZ_FILE:-/var/run/TZ}
KMSG=${KMSG:-/dev/kmsg}
TIMEOUT=${TIMEOUT:-timeout}
IO_S=${IO_S:-5}              # one flash get
MAX_LEN=64

say() { echo "tz: $*"; }

# event NAME TEXT: one line to the kernel log and to stdout.
event() {
	name=$1
	shift
	printf '<5>tz: event=%s %s\n' "$name" "$*" 2>/dev/null >> "$KMSG"
	say "event=$name $*"
}

# read_key: sets RAW to the stored value. flash get prints
# POSIX_TZ_STRING=value for a key the store has (empty value when unset), so an
# answer with no such line means the read failed, timed out or the store has no
# such key: returns 1 then, and RAW is empty.
read_key() {
	RAW=
	_out=$("$TIMEOUT" "$IO_S" "$FLASH" get POSIX_TZ_STRING 2>/dev/null)
	case "
$_out" in
	*"
POSIX_TZ_STRING="*) ;;
	*) return 1 ;;
	esac
	RAW=$(printf '%s\n' "$_out" | sed -n '/^POSIX_TZ_STRING=/{s///p;q;}')
}

key_raw() {
	read_key || true
	printf '%s\n' "$RAW"
}

# check VALUE: returns 0 when usable, else 1 with the reason in WHY.
check() {
	WHY=
	case $1 in
	*[!A-Za-z0-9+,./:-]*)
		WHY="only letters, digits and + - , . / : are allowed (no spaces, no < >: use letters for the zone name, for example BRT3)"
		return 1 ;;
	esac
	if [ "${#1}" -gt "$MAX_LEN" ]; then
		WHY="longer than $MAX_LEN characters"
		return 1
	fi
	if [ -z "$(printf '%s\n' "$1" | sed -n '/^[A-Za-z][A-Za-z][A-Za-z][A-Za-z]*[-+]\{0,1\}[0-9]/p')" ]; then
		WHY="must start with a zone name of three or more letters and an offset, for example ICT-7"
		return 1
	fi
	return 0
}

# write_file: the file from the key, or no file when the key is empty.
write_file() {
	if ! read_key; then
		event read_failed "could not read POSIX_TZ_STRING from the store; $TZ_FILE is left as it is"
		return 1
	fi
	if [ -z "$RAW" ]; then
		if ! rm -f "$TZ_FILE"; then
			event remove_failed "could not remove $TZ_FILE"
			return 1
		fi
		event none "no time zone configured; the clock shows UTC"
		return 0
	fi
	if ! check "$RAW"; then
		rm -f "$TZ_FILE" || true
		event invalid "POSIX_TZ_STRING is not used: $WHY; the clock shows UTC"
		return 1
	fi
	tmp=$TZ_FILE.new.$$
	if ! printf '%s\n' "$RAW" 2>/dev/null > "$tmp"; then
		rm -f "$tmp"
		event write_failed "could not write $TZ_FILE"
		return 1
	fi
	if ! mv "$tmp" "$TZ_FILE" 2>/dev/null; then
		rm -f "$tmp"
		event write_failed "could not replace $TZ_FILE"
		return 1
	fi
	event written "time zone $RAW"
	return 0
}

status() {
	echo "key=$(key_raw)"
	if [ -f "$TZ_FILE" ]; then
		echo "file=$(sed -n '1p' "$TZ_FILE")"
	else
		echo "file="
	fi
}

case ${1:-} in
boot)   write_file || true ;;
apply)  write_file || exit 1 ;;
status) status ;;
*)      echo "usage: $0 boot|apply|status" >&2; exit 2 ;;
esac
exit 0

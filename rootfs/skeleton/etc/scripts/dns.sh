#!/bin/sh
# SPDX-FileCopyrightText: 2026 Andre Ziviani
# SPDX-License-Identifier: GPL-2.0-or-later

#
# dns.sh -- the resolver of the stick, from the odi-only key DNS_SERVERS
# (docs/SETTINGS.md). The C library reads /etc/resolv.conf, a symlink in the
# image (read-only squashfs) to /var/run/resolv.conf in RAM, the same way
# /etc/motd points into /var/run. This script is the only writer of that
# file.
#
#     dns.sh boot             network.sh, once the management network is up:
#                             writes the file from the key (removes it when
#                             the key is empty). Returns at once, exit 0.
#     dns.sh apply            the same, live (apply.sh dns). Exit 1 when the
#                             file could not be written or removed, or when
#                             the key could not be read (event=read_failed;
#                             the file is left as it was).
#     dns.sh status           key= (as stored) and file= (what is written)
#     dns.sh route-check HOST the service scripts, before they start ntpd or
#                             syslogd: when HOST (host or host:port) is an
#                             IPv4 literal the stick has no route to, say so
#                             in one line. Starts nothing, blocks nothing,
#                             exit 0.
#
# The key holds 1 to 3 IPv4 literals separated by spaces. This script checks
# it again whatever the web UI did: an entry that is not a dotted quad (each
# field 0 to 255, no leading zeros), is the unspecified, loopback, multicast
# or reserved range (0.x, 127.x, 224 and up), repeats an earlier entry or is
# the fourth or later is dropped with one line and never written. With
# nothing left the file is removed.
#
# The file is built beside the target and renamed over it, so a lookup never
# reads a half-written file. With no file at all the library falls back to a
# nameserver on 127.0.0.1, where nothing listens: a lookup fails at once.
#
# Every outcome is one line to the kernel log (notice) and to stdout:
#     dns: event=NAME TEXT
set -u

# confd starts its children with no environment; export a PATH so that
# commands started through busybox timeout find /sbin and /usr/sbin too.
PATH=${PATH:+$PATH:}/sbin:/usr/sbin:/bin:/usr/bin
export PATH

FLASH=${FLASH:-/etc/scripts/flash}
RESOLV_FILE=${RESOLV_FILE:-/var/run/resolv.conf}
KMSG=${KMSG:-/dev/kmsg}
TIMEOUT=${TIMEOUT:-timeout}
IO_S=${IO_S:-5}              # one flash get, one ip route get

say() { echo "dns: $*"; }

# event NAME TEXT: one line to the kernel log and to stdout.
event() {
	name=$1
	shift
	printf '<5>dns: event=%s %s\n' "$name" "$*" 2>/dev/null >> "$KMSG"
	say "event=$name $*"
}

# read_key: sets RAW to the stored value. flash get always prints
# DNS_SERVERS=value for an odi key (empty value when unset), so an answer with
# no such line means the read failed or timed out: returns 1 then, and RAW is
# empty. An unset key is not a failure.
read_key() {
	RAW=
	_out=$("$TIMEOUT" "$IO_S" "$FLASH" get DNS_SERVERS 2>/dev/null)
	case "
$_out" in
	*"
DNS_SERVERS="*) ;;
	*) return 1 ;;
	esac
	RAW=$(printf '%s\n' "$_out" | sed -n '/^DNS_SERVERS=/{s///p;q;}')
}

key_raw() {
	read_key || true
	printf '%s\n' "$RAW"
}

# field_ok N: a decimal 0 to 255 with no leading zero.
field_ok() {
	case $1 in
	0) return 0 ;;
	[1-9] | [1-9][0-9] | [1-9][0-9][0-9]) [ "$1" -le 255 ] ;;
	*) return 1 ;;
	esac
}

# quad_ok ADDR: a dotted quad of four valid fields.
quad_ok() {
	case $1 in
	*[!0-9.]* | .* | *. | *..*) return 1 ;;
	esac
	oldifs=$IFS
	IFS=.
	# shellcheck disable=SC2086 # split on the dots, on purpose
	set -- $1
	IFS=$oldifs
	[ $# -eq 4 ] || return 1
	field_ok "$1" && field_ok "$2" && field_ok "$3" && field_ok "$4"
}

# unicast_ok ADDR: a valid quad outside 0.x, 127.x and 224 and up.
unicast_ok() {
	quad_ok "$1" || return 1
	first=${1%%.*}
	[ "$first" -ne 0 ] && [ "$first" -ne 127 ] && [ "$first" -lt 224 ]
}

# build: sets LIST (the valid entries, one per line) from the key; logs every
# entry it drops.
build() {
	LIST=
	n=0
	if ! read_key; then
		event read_failed "could not read DNS_SERVERS from the store; $RESOLV_FILE is left as it is"
		return 1
	fi
	set -f
	for w in $RAW; do
		if ! unicast_ok "$w"; then
			event dropped "$w is not a usable IPv4 server address"
			continue
		fi
		case "
$LIST
" in
		*"
$w
"*) event dropped "$w is listed twice"; continue ;;
		esac
		if [ "$n" -ge 3 ]; then
			event dropped "$w is past the third server; the resolver takes three"
			continue
		fi
		n=$((n + 1))
		LIST=${LIST:+$LIST
}$w
	done
	set +f
}

# write_file: the file from LIST, or no file when LIST is empty.
write_file() {
	build || return 1
	if [ -z "$LIST" ]; then
		if ! rm -f "$RESOLV_FILE"; then
			event remove_failed "could not remove $RESOLV_FILE"
			return 1
		fi
		event none "no DNS server configured; names do not resolve"
		return 0
	fi
	tmp=$RESOLV_FILE.new.$$
	# shellcheck disable=SC2086 # LIST holds validated addresses only, one per word
	if ! printf 'nameserver %s\n' $LIST 2>/dev/null > "$tmp"; then
		rm -f "$tmp"
		event write_failed "could not write $RESOLV_FILE"
		return 1
	fi
	if ! mv "$tmp" "$RESOLV_FILE" 2>/dev/null; then
		rm -f "$tmp"
		event write_failed "could not replace $RESOLV_FILE"
		return 1
	fi
	event written "$n server(s): $(printf '%s' "$LIST" | tr '\n' ' ' | sed 's/ $//')"
	return 0
}

# route_check HOST[:PORT]: names are skipped (resolved later, by the name
# service); a literal with no route gets one line.
route_check() {
	h=${1%%:*}
	case $h in
	"" | *[!0-9.]*) return 0 ;;
	esac
	quad_ok "$h" || return 0
	if ! "$TIMEOUT" "$IO_S" ip route get "$h" > /dev/null 2>&1; then
		event no_route "no route to $h: add a LAN_ROUTES entry for it, or use an address on the stick subnet"
	fi
	return 0
}

status() {
	echo "key=$(key_raw)"
	if [ -f "$RESOLV_FILE" ]; then
		echo "file=$(sed -n 's/^nameserver //p' "$RESOLV_FILE" | tr '\n' ' ' | sed 's/ $//')"
	else
		echo "file="
	fi
}

case ${1:-} in
boot)        write_file || true ;;
apply)       write_file || exit 1 ;;
status)      status ;;
route-check) route_check "${2:-}" ;;
*)           echo "usage: $0 boot|apply|status|route-check HOST" >&2; exit 2 ;;
esac
exit 0

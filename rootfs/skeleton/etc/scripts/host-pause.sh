#!/bin/sh
# SPDX-FileCopyrightText: 2026 Andre Ziviani
# SPDX-License-Identifier: GPL-2.0-or-later

#
# host-pause.sh -- PAUSE frames toward the host, from the odi-only key
# HOST_PAUSE (docs/SETTINGS.md, docs/SWITCH.md "Host port PAUSE"). The
# kernel does the work; this only writes its parameter,
# odi_switch.host_pause, which is applied at once, in both directions, and
# is idempotent.
#
#     host-pause.sh boot     network.sh, after the host SerDes mode is set:
#                            writes Y when the key is 1, and nothing in any
#                            other case (the kernel default is N). A
#                            safe-mode boot leaves it at N. Returns at once.
#     host-pause.sh apply    the key again, live (apply.sh pause): writes Y
#                            for 1 and N for anything else. Exit 1 on a
#                            failure.
#     host-pause.sh status   setting= (the key) param= (the parameter)
#
# The key: 1 means Y, the port goes back to the negotiated PAUSE as the
# stock image ran it (in HiSGMII, where nothing negotiates it, the kernel
# forces it on instead, docs/SWITCH.md); empty, absent, 0 or anything else means N, the
# default. A host that honours PAUSE can be paused by a stick whose upstream
# stops draining, see docs/SWITCH.md.
#
# The mode scripts (host-serdes.sh, host-autoneg.sh) never write this
# parameter, and the kernel keeps it across a mode change, so the setting
# survives one.
#
# Every outcome is one line to the kernel log (notice) and to stdout:
#     host-pause: event=NAME setting=on|off TEXT
set -u

# confd starts its children with no environment; export a PATH so that
# commands started through busybox timeout find /sbin and /usr/sbin too.
PATH=${PATH:+$PATH:}/sbin:/usr/sbin:/bin:/usr/bin
export PATH

FLASH=${FLASH:-/etc/scripts/flash}
PARAM_DIR=${PARAM_DIR:-/sys/module/odi_switch/parameters}
KMSG=${KMSG:-/dev/kmsg}
SAFE_FLAG=${SAFE_FLAG:-/var/run/safe-mode}
TIMEOUT=${TIMEOUT:-timeout}
IO_S=${IO_S:-5}              # one flash get, one parameter write or read

setting=off

say() { echo "host-pause: $*"; }

# event NAME TEXT: one line to the kernel log and to stdout.
event() {
	name=$1
	shift
	line="event=$name setting=$setting $*"
	printf '<5>host-pause: %s\n' "$line" 2>/dev/null >> "$KMSG"
	say "$line"
}

key_raw() {
	"$TIMEOUT" "$IO_S" "$FLASH" get HOST_PAUSE 2>/dev/null | sed -n 's/^HOST_PAUSE=//p' | head -n 1
}

# parse VALUE: only 1 is on.
parse() {
	case $1 in
	1) echo on ;;
	*) echo off ;;
	esac
}

param_ok() { [ -w "$PARAM_DIR/host_pause" ]; }

param_write() {
	# shellcheck disable=SC2016 # the inner shell expands them
	"$TIMEOUT" "$IO_S" sh -c 'echo "$1" > "$2"' _ "$1" "$PARAM_DIR/host_pause" 2>/dev/null
}

param_read() {
	"$TIMEOUT" "$IO_S" cat "$PARAM_DIR/host_pause" 2>/dev/null | head -n 1
}

# read_key: raw and setting; a value that is neither 0 nor 1 is logged.
read_key() {
	raw=$(key_raw)
	setting=$(parse "$raw")
	if [ -n "$raw" ] && [ "$raw" != 0 ] && [ "$raw" != 1 ]; then
		event bad_value "HOST_PAUSE=$raw is neither 0 nor 1; PAUSE toward the host stays off"
	fi
}

boot() {
	read_key
	if [ "$setting" = off ]; then
		return 0
	fi
	if [ -f "$SAFE_FLAG" ]; then
		event safe_mode_boot "a safe-mode boot: PAUSE toward the host left off (HOST_PAUSE=$raw)"
		return 0
	fi
	if ! param_ok; then
		event no_kernel "this kernel has no odi_switch.host_pause"
		return 0
	fi
	if param_write Y; then
		event applied "PAUSE toward the host on"
	else
		event apply_failed "could not write odi_switch.host_pause"
	fi
	return 0
}

apply() {
	read_key
	if ! param_ok; then
		event no_kernel "this kernel has no odi_switch.host_pause"
		return 1
	fi
	if [ "$setting" = on ]; then
		v=Y
		text="PAUSE toward the host on"
	else
		v=N
		text="PAUSE toward the host off"
	fi
	if ! param_write "$v"; then
		event apply_failed "could not write odi_switch.host_pause"
		return 1
	fi
	event applied "$text"
	return 0
}

status() {
	raw=$(key_raw)
	setting=$(parse "$raw")
	echo "setting=$setting"
	echo "param=$(param_read)"
}

case ${1:-} in
boot)   boot ;;
apply)  apply || exit 1 ;;
status) status ;;
*)      echo "usage: $0 boot|apply|status" >&2; exit 2 ;;
esac
exit 0
